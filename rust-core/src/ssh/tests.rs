// Regression adapted from upstream PR #187 / russh's compressor fix: an Ok
// result with a full output buffer must not truncate incompressible packets.
#[test]
fn incompressible_packets_survive_compression_roundtrip() {
    use russh::compression::{Compress, Compression, Decompress, ZLIB};
    let mut seed = 0x9e37_79b9_7f4a_7c15u64;
    for len in [65_536, 200_000] {
        let input: Vec<u8> = (0..len)
            .map(|_| {
                seed ^= seed << 13;
                seed ^= seed >> 7;
                seed ^= seed << 17;
                (seed >> 24) as u8
            })
            .collect();
        let mut compressor = Compress::None;
        Compression::new(&ZLIB).init_compress(&mut compressor);
        let mut compressed = Vec::new();
        let bytes = compressor
            .compress(&input, &mut compressed)
            .unwrap()
            .to_vec();
        let mut decompressor = Decompress::None;
        Compression::new(&ZLIB).init_decompress(&mut decompressor);
        let mut output = Vec::new();
        assert_eq!(decompressor.decompress(&bytes, &mut output).unwrap(), input);
    }
}

mod pty_request_tests {
    use crate::ssh::{await_channel_success, MAX_PTY_STARTUP_OUTPUT};
    use futures::stream;
    use russh::ChannelMsg;
    use std::time::Duration;

    #[tokio::test]
    async fn waits_through_flow_control_and_preserves_early_output() {
        let mut messages = [
            ChannelMsg::WindowAdjusted { new_size: 4096 },
            ChannelMsg::Data {
                data: b"first ".to_vec().into(),
            },
            ChannelMsg::ExtendedData {
                ext: 1,
                data: b"second ".to_vec().into(),
            },
            ChannelMsg::Success,
            ChannelMsg::Data {
                data: b"third".to_vec().into(),
            },
        ]
        .into_iter();
        let mut output = Vec::new();
        await_channel_success(
            stream::iter(&mut messages),
            "the shell request",
            &mut output,
            Duration::from_secs(1),
        )
        .await
        .unwrap();
        assert_eq!(output, b"first second ");
        assert!(matches!(messages.next(), Some(ChannelMsg::Data { .. })));
    }

    #[tokio::test]
    async fn distinguishes_explicit_rejection_from_channel_closure() {
        for (reply, expected) in [
            (
                Some(ChannelMsg::Failure),
                "The SSH server rejected the PTY request.",
            ),
            (
                Some(ChannelMsg::Close),
                "The SSH channel closed before the server confirmed the PTY request.",
            ),
            (
                Some(ChannelMsg::Eof),
                "The SSH channel closed before the server confirmed the PTY request.",
            ),
            (
                None,
                "The SSH channel closed before the server confirmed the PTY request.",
            ),
        ] {
            let error = await_channel_success(
                stream::iter(reply),
                "the PTY request",
                &mut Vec::new(),
                Duration::from_secs(1),
            )
            .await
            .unwrap_err();
            assert_eq!(error.to_string(), expected);
        }
    }

    #[tokio::test]
    async fn times_out_waiting_for_a_reply() {
        let error = await_channel_success(
            stream::pending(),
            "the shell request",
            &mut Vec::new(),
            Duration::from_millis(1),
        )
        .await
        .unwrap_err();
        assert_eq!(
            error.to_string(),
            "Timed out waiting for the SSH server to confirm the shell request."
        );
    }

    #[tokio::test]
    async fn limits_buffered_output_across_both_requests() {
        let mut output = vec![b'a'; MAX_PTY_STARTUP_OUTPUT];
        let reply = ChannelMsg::Data {
            data: vec![b'b'].into(),
        };
        let error = await_channel_success(
            stream::iter([reply]),
            "the shell request",
            &mut output,
            Duration::from_secs(1),
        )
        .await
        .unwrap_err();
        assert_eq!(
            error.to_string(),
            "Too much terminal output arrived before the server confirmed the shell request."
        );
        assert_eq!(output.len(), MAX_PTY_STARTUP_OUTPUT);
    }
}

mod local_network_retry_tests {
    use crate::ssh::{connect_with_local_network_retry, is_local_network_address};
    use std::{future::ready, io::ErrorKind, time::Duration};

    #[test]
    fn identifies_private_and_link_local_addresses() {
        for addr in [
            "10.0.0.10:22",
            "169.254.2.1:22",
            "[::ffff:192.168.0.1]:22",
            "[fd00::1]:22",
            "[fe80::1%1]:22",
        ] {
            assert!(is_local_network_address(addr.parse().unwrap()), "{addr}");
        }
        for addr in ["127.0.0.1:22", "8.8.8.8:22", "[::1]:22", "[2001:db8::1]:22"] {
            assert!(!is_local_network_address(addr.parse().unwrap()), "{addr}");
        }
    }

    #[tokio::test]
    async fn retries_host_unreachable_once_when_enabled() {
        for second_result in [Ok(42), Err(ErrorKind::HostUnreachable)] {
            let mut attempts = [Err(ErrorKind::HostUnreachable), second_result].into_iter();
            let result = connect_with_local_network_retry(
                || ready(attempts.next().unwrap().map_err(Into::into)),
                true,
                Duration::ZERO,
            )
            .await;
            assert_eq!(result.map_err(|error| error.kind()), second_result);
            assert!(attempts.next().is_none());
        }
    }

    #[tokio::test]
    async fn returns_other_errors_and_skips_retry_when_disabled() {
        for (retry, kind) in [
            (true, ErrorKind::ConnectionRefused),
            (true, ErrorKind::NetworkUnreachable),
            (false, ErrorKind::HostUnreachable),
        ] {
            let mut attempts = [Err::<(), _>(kind)].into_iter();
            let error = connect_with_local_network_retry(
                || ready(attempts.next().unwrap().map_err(Into::into)),
                retry,
                Duration::ZERO,
            )
            .await
            .unwrap_err();
            assert_eq!(error.kind(), kind);
        }
    }
}

mod keyboard_interactive_tests {
    use crate::ssh::{AuthMethod, KeyboardInteractiveResponder, SshClient, SshConfig};
    use russh::server::{Auth, Response, Session};
    use std::borrow::Cow;
    use std::sync::{Arc, Mutex};
    use std::time::Duration;

    #[derive(Clone)]
    struct KeyboardInteractiveServer;

    impl russh::server::Handler for KeyboardInteractiveServer {
        type Error = anyhow::Error;

        async fn auth_keyboard_interactive(
            &mut self,
            _user: &str,
            _submethods: &str,
            response: Option<Response<'_>>,
        ) -> Result<Auth, Self::Error> {
            let Some(response) = response else {
                return Ok(Auth::Partial {
                    name: Cow::Borrowed("Password authentication"),
                    instructions: Cow::Borrowed("Enter your account password"),
                    prompts: Cow::Owned(vec![(Cow::Borrowed("Password:"), false)]),
                });
            };

            let values = response
                .map(|value| String::from_utf8_lossy(&value).into_owned())
                .collect::<Vec<_>>();
            match values.as_slice() {
                [password] if password == "secret" => Ok(Auth::Partial {
                    name: Cow::Borrowed("Two-factor authentication"),
                    instructions: Cow::Borrowed("Enter the current OTP"),
                    prompts: Cow::Owned(vec![(Cow::Borrowed("Verification code:"), true)]),
                }),
                [otp] if otp == "123456" => Ok(Auth::Accept),
                _ => Ok(Auth::Reject {
                    proceed_with_methods: None,
                    partial_success: false,
                }),
            }
        }

        async fn auth_succeeded(&mut self, _session: &mut Session) -> Result<(), Self::Error> {
            Ok(())
        }
    }

    #[tokio::test]
    async fn completes_two_round_keyboard_interactive_authentication() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let mut server_config = russh::server::Config {
            auth_rejection_time: Duration::ZERO,
            ..Default::default()
        };
        server_config.keys.push(
            russh::keys::PrivateKey::random(
                &mut russh::keys::key::safe_rng(),
                russh::keys::Algorithm::Ed25519,
            )
            .unwrap(),
        );
        let server_config = Arc::new(server_config);

        let server_task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            russh::server::run_stream(server_config, socket, KeyboardInteractiveServer)
                .await
                .unwrap();
        });

        let observed = Arc::new(Mutex::new(Vec::<(String, bool)>::new()));
        let responder_observed = observed.clone();
        let responder: KeyboardInteractiveResponder = Arc::new(move |challenge| {
            let observed = responder_observed.clone();
            Box::pin(async move {
                let prompt = challenge.prompts.first().unwrap();
                observed
                    .lock()
                    .unwrap()
                    .push((prompt.prompt.clone(), prompt.echo));
                if prompt.prompt == "Password:" {
                    Ok(vec!["secret".to_string()])
                } else {
                    Ok(vec!["123456".to_string()])
                }
            })
        });

        let config = SshConfig {
            host: address.ip().to_string(),
            port: address.port(),
            username: "testuser".to_string(),
            auth_method: AuthMethod::KeyboardInteractive,
            host_key_verification: false,
            keepalive_interval_secs: 60,
        };
        let mut client = SshClient::new();
        client
            .connect_with_progress(&config, Duration::from_secs(5), |_| {}, Some(responder))
            .await
            .unwrap();

        assert_eq!(
            *observed.lock().unwrap(),
            vec![
                ("Password:".to_string(), false),
                ("Verification code:".to_string(), true),
            ]
        );
        client.disconnect().await.unwrap();
        server_task.await.unwrap();
    }
}

mod rsa_host_key_compatibility_tests {
    use crate::ssh::{AuthMethod, SshClient, SshConfig};
    use russh::keys::{
        encode_pkcs8_pem, key::safe_rng, ssh_key::private::RsaKeypair, Algorithm, HashAlg,
        PrivateKey, PublicKey,
    };
    use russh::server::Auth;
    use std::borrow::Cow;
    use std::sync::Arc;
    use std::time::Duration;

    #[derive(Clone)]
    struct PublicKeyServer;

    impl russh::server::Handler for PublicKeyServer {
        type Error = anyhow::Error;

        async fn auth_publickey(
            &mut self,
            _user: &str,
            _public_key: &PublicKey,
        ) -> Result<Auth, Self::Error> {
            Ok(Auth::Accept)
        }
    }

    async fn connects_with_rsa_algorithm(
        host_key: PrivateKey,
        key_content: String,
        algorithm: Algorithm,
    ) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let mut server_config = russh::server::Config {
            auth_rejection_time: Duration::ZERO,
            preferred: russh::Preferred {
                key: Cow::Owned(vec![algorithm]),
                ..Default::default()
            },
            ..Default::default()
        };
        server_config.keys.push(host_key);
        let server_config = Arc::new(server_config);

        let server_task = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            russh::server::run_stream(server_config, socket, PublicKeyServer)
                .await
                .unwrap();
        });

        let config = SshConfig {
            host: address.ip().to_string(),
            port: address.port(),
            username: "testuser".to_string(),
            auth_method: AuthMethod::PublicKey {
                key_content,
                passphrase: None,
            },
            host_key_verification: false,
            keepalive_interval_secs: 60,
        };
        let mut client = SshClient::new();
        client
            .connect_with_progress(&config, Duration::from_secs(5), |_| {}, None)
            .await
            .unwrap();
        client.disconnect().await.unwrap();
        server_task.await.unwrap();
    }

    #[tokio::test]
    async fn supports_modern_and_legacy_rsa_signatures() {
        let rsa = RsaKeypair::random(&mut safe_rng(), 2048).unwrap();
        let host_key = PrivateKey::new(rsa.into(), "test-rsa-host").unwrap();
        let mut key_content = Vec::new();
        encode_pkcs8_pem(&host_key, &mut key_content).unwrap();
        let key_content = String::from_utf8(key_content).unwrap();

        connects_with_rsa_algorithm(
            host_key.clone(),
            key_content.clone(),
            Algorithm::Rsa {
                hash: Some(HashAlg::Sha512),
            },
        )
        .await;
        connects_with_rsa_algorithm(host_key, key_content, Algorithm::Rsa { hash: None }).await;
    }
}
