use super::terminal_io::start_native_local_session;
use super::*;
use crate::known_hosts::HOST_KEY_MISMATCH_PREFIX;
use crate::ssh::key_loader::normalise_key_content;
use crate::ssh::{load_private_key_from_content, AuthMethod};
use russh::keys::{encode_pkcs8_pem, key::safe_rng, Algorithm, PrivateKey};
use russh::server::{Auth, ChannelOpenHandle, Handler, Msg, Session};
use russh::{Channel, ChannelId, Pty};
use std::sync::Arc;
use tokio::io::AsyncReadExt;
use tokio::net::TcpListener;

fn sample_key_pem() -> String {
    let key = PrivateKey::random(&mut safe_rng(), Algorithm::Ed25519).unwrap();
    let mut pem = Vec::new();
    encode_pkcs8_pem(&key, &mut pem).unwrap();
    String::from_utf8(pem).unwrap()
}

fn options(auth_method: NativeAuthMethod, host_key_verification: bool) -> NativeSshOptions {
    NativeSshOptions {
        timeout_seconds: 10,
        keep_alive_seconds: DEFAULT_KEEPALIVE_INTERVAL_SECS,
        auth_method,
        host_key_verification,
    }
}

#[test]
fn a_changed_host_key_becomes_a_trustable_challenge() {
    let mut state = State::default();
    let payload = serde_json::json!({
        "host": "example.com",
        "port": 22,
        "fingerprint": "SHA256:new",
        "keyType": "ssh-ed25519",
        "keyData": "AAAAB3Nz",
        "expectedFingerprint": "ssh-ed25519 old-key",
    });
    let error = anyhow::anyhow!("{HOST_KEY_MISMATCH_PREFIX}{payload}");

    let result = connect_error(&mut state, error).unwrap();

    assert!(matches!(
        result,
        NativeConnectResult::HostKeyChanged { ref fingerprint, ref expected_fingerprint }
            if fingerprint == "SHA256:new" && expected_fingerprint == "ssh-ed25519 old-key"
    ));
    assert!(state.challenge.is_some());
}

#[test]
fn password_option_maps_onto_password_auth() {
    let method = resolve_auth_method(NativeAuthMethod::Password {
        password: "secret".into(),
    })
    .unwrap();
    match method {
        AuthMethod::Password { password } => assert_eq!(password, "secret"),
        other => panic!("unexpected auth method: {other:?}"),
    }
}

#[test]
fn key_file_option_maps_onto_public_key_auth() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("id_ed25519");
    let pem = sample_key_pem();
    std::fs::write(&path, &pem).unwrap();

    let method = resolve_auth_method(NativeAuthMethod::PublicKeyFile {
        path: path.to_string_lossy().into_owned(),
        passphrase: None,
    })
    .unwrap();
    match method {
        AuthMethod::PublicKey {
            key_content,
            passphrase,
        } => {
            assert_eq!(key_content, normalise_key_content(&pem));
            assert!(passphrase.is_none());
            assert!(load_private_key_from_content(&key_content, None).is_ok());
        }
        other => panic!("unexpected auth method: {other:?}"),
    }
}

#[test]
fn key_content_option_maps_onto_public_key_auth() {
    let pem = sample_key_pem();
    let method = resolve_auth_method(NativeAuthMethod::PublicKeyContent {
        content: pem.clone(),
        passphrase: None,
    })
    .unwrap();
    match method {
        AuthMethod::PublicKey {
            key_content,
            passphrase,
        } => {
            assert_eq!(key_content, pem);
            assert!(passphrase.is_none());
        }
        other => panic!("unexpected auth method: {other:?}"),
    }
}

#[test]
fn unreadable_key_path_fails_with_a_helpful_message() {
    let error = resolve_auth_method(NativeAuthMethod::PublicKeyFile {
        path: "/nonexistent/skd-missing-key".into(),
        passphrase: None,
    })
    .unwrap_err();
    let mut state = State::default();
    match connect_error(&mut state, error) {
        Err(NativeSshError::Failed { message }) => {
            assert!(message.contains("SSH key file not found"), "{message}");
        }
        _ => panic!("an unreadable key path must fail with NativeSshError::Failed"),
    }
}

#[test]
fn malformed_pasted_key_fails_with_a_helpful_message() {
    let error = resolve_auth_method(NativeAuthMethod::PublicKeyContent {
        content: "not a private key".into(),
        passphrase: None,
    })
    .unwrap_err();
    let mut state = State::default();
    match connect_error(&mut state, error) {
        Err(NativeSshError::Failed { message }) => {
            assert!(
                message.contains("Failed to load SSH private key"),
                "{message}"
            );
        }
        _ => panic!("a malformed pasted key must fail with NativeSshError::Failed"),
    }
}

#[tokio::test]
async fn key_material_failures_surface_before_any_connection() {
    let directory = tempfile::tempdir().unwrap();
    let session =
        NativeSshSession::new(Some(directory.path().to_string_lossy().into_owned())).unwrap();
    let request = NativeConnection {
        host: "127.0.0.1".into(),
        port: 1,
        username: "test".into(),
        password: String::new(),
    };

    let missing = session
        .connect_with_options(
            request,
            80,
            24,
            options(
                NativeAuthMethod::PublicKeyFile {
                    path: "/nonexistent/skd-missing-key".into(),
                    passphrase: None,
                },
                true,
            ),
        )
        .await;
    assert!(matches!(
        missing,
        Err(NativeSshError::Failed { ref message }) if message.contains("SSH key file not found")
    ));

    let malformed = session
        .connect_with_options(
            NativeConnection {
                host: "127.0.0.1".into(),
                port: 1,
                username: "test".into(),
                password: String::new(),
            },
            80,
            24,
            options(
                NativeAuthMethod::PublicKeyContent {
                    content: "not a private key".into(),
                    passphrase: None,
                },
                true,
            ),
        )
        .await;
    assert!(matches!(
        malformed,
        Err(NativeSshError::Failed { ref message })
            if message.contains("Failed to load SSH private key")
    ));

    session.close().await;
}

struct LoopbackServer;

struct RecordingObserver {
    stages: Arc<Mutex<Vec<String>>>,
}

impl NativeConnectObserver for RecordingObserver {
    fn stage(&self, stage: String) {
        self.stages.lock().unwrap().push(stage);
    }
}

impl Handler for LoopbackServer {
    type Error = anyhow::Error;

    async fn auth_password(&mut self, _user: &str, _password: &str) -> Result<Auth, Self::Error> {
        Ok(Auth::Accept)
    }

    async fn channel_open_session(
        &mut self,
        _channel: Channel<Msg>,
        reply: ChannelOpenHandle,
        _session: &mut Session,
    ) -> Result<(), Self::Error> {
        reply.accept().await;
        Ok(())
    }

    async fn pty_request(
        &mut self,
        channel: ChannelId,
        _term: &str,
        _columns: u32,
        _rows: u32,
        _pixel_width: u32,
        _pixel_height: u32,
        _modes: &[(Pty, u32)],
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        session.channel_success(channel)?;
        Ok(())
    }

    async fn shell_request(
        &mut self,
        channel: ChannelId,
        session: &mut Session,
    ) -> Result<(), Self::Error> {
        session.channel_success(channel)?;
        Ok(())
    }
}

/// Loopback SSH fixture: accepts any password and answers the PTY / shell
/// requests the bridge makes. No external network, no Keychain.
async fn loopback_ssh_server() -> u16 {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let mut config = russh::server::Config {
        auth_rejection_time: Duration::ZERO,
        ..Default::default()
    };
    config
        .keys
        .push(PrivateKey::random(&mut safe_rng(), Algorithm::Ed25519).unwrap());
    let config = Arc::new(config);
    tokio::spawn(async move {
        let Ok((socket, _)) = listener.accept().await else {
            return;
        };
        if let Ok(session) = russh::server::run_stream(config, socket, LoopbackServer).await {
            let _ = session.await;
        }
    });
    port
}

#[tokio::test]
async fn disabled_host_key_verification_connects_without_a_trust_prompt() {
    let port = loopback_ssh_server().await;
    let directory = tempfile::tempdir().unwrap();
    let session =
        NativeSshSession::new(Some(directory.path().to_string_lossy().into_owned())).unwrap();
    let stages = Arc::new(Mutex::new(Vec::<String>::new()));
    let observer: Arc<dyn NativeConnectObserver> = Arc::new(RecordingObserver {
        stages: stages.clone(),
    });

    let result = session
        .connect_with_observer(
            NativeConnection {
                host: "127.0.0.1".into(),
                port,
                username: "test".into(),
                password: "test".into(),
            },
            80,
            24,
            options(
                NativeAuthMethod::Password {
                    password: "test".into(),
                },
                false,
            ),
            Some(observer),
            None,
        )
        .await;

    assert!(matches!(result, Ok(NativeConnectResult::Connected)));
    assert_eq!(
        *stages.lock().unwrap(),
        vec![
            ConnectStage::ResolvingDns.as_str().to_string(),
            ConnectStage::EstablishingTcp.as_str().to_string(),
            ConnectStage::SshHandshake.as_str().to_string(),
            ConnectStage::VerifyingHostKey.as_str().to_string(),
            ConnectStage::Authenticating.as_str().to_string(),
            ConnectStage::RequestingPty.as_str().to_string(),
            ConnectStage::Connected.as_str().to_string(),
        ]
    );
    session.close().await;
}

#[tokio::test]
async fn enabled_host_key_verification_still_reports_an_unknown_host() {
    let port = loopback_ssh_server().await;
    let directory = tempfile::tempdir().unwrap();
    let session =
        NativeSshSession::new(Some(directory.path().to_string_lossy().into_owned())).unwrap();

    let result = session
        .connect_with_options(
            NativeConnection {
                host: "127.0.0.1".into(),
                port,
                username: "test".into(),
                password: "test".into(),
            },
            80,
            24,
            options(
                NativeAuthMethod::Password {
                    password: "test".into(),
                },
                true,
            ),
        )
        .await;

    assert!(matches!(
        result,
        Ok(NativeConnectResult::UnknownHost { .. })
    ));
    session.close().await;
}

#[tokio::test]
async fn close_cancels_an_in_progress_handshake() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let directory = tempfile::tempdir().unwrap();
    let session = Arc::new(
        NativeSshSession::new(Some(directory.path().to_string_lossy().into_owned())).unwrap(),
    );
    let request = NativeConnection {
        host: "127.0.0.1".into(),
        port: listener.local_addr().unwrap().port(),
        username: "test".into(),
        password: "test".into(),
    };
    let pending = {
        let session = session.clone();
        tokio::spawn(async move { session.connect(request, 80, 24).await })
    };
    let (mut socket, _) = tokio::time::timeout(Duration::from_secs(3), listener.accept())
        .await
        .unwrap()
        .unwrap();
    // The server never sends its SSH identification, so connect remains in flight.
    session.close().await;
    let result = tokio::time::timeout(Duration::from_secs(3), pending)
        .await
        .unwrap()
        .unwrap();
    assert!(matches!(result, Err(NativeSshError::Closed)));
    let mut client_banner = Vec::new();
    tokio::time::timeout(
        Duration::from_secs(3),
        socket.read_to_end(&mut client_banner),
    )
    .await
    .unwrap()
    .unwrap();
}

fn payload(len: usize) -> Vec<u8> {
    (0..len).map(|index| (index % 251) as u8).collect()
}

#[tokio::test]
async fn terminal_io_write_and_read_preserve_order_and_length() {
    let io = TerminalIo::default();
    let (input_tx, mut input_rx) = mpsc::channel::<Vec<u8>>(8);
    let (output_tx, output_rx) = mpsc::channel::<Vec<u8>>(8);
    let output_rx = AsyncMutex::new(output_rx);

    let bytes = payload(CHUNK_BYTES * 2 + 1234);
    io.write(&input_tx, bytes.clone()).await.unwrap();
    while let Ok(chunk) = input_rx.try_recv() {
        output_tx.send(chunk).await.unwrap();
    }
    drop(output_tx);

    let mut received = Vec::new();
    while let Some(chunk) = io.read(&output_rx).await {
        assert!(chunk.len() <= CHUNK_BYTES);
        received.extend_from_slice(&chunk);
    }
    assert_eq!(received.len(), bytes.len());
    assert_eq!(received, bytes);
}

#[tokio::test]
async fn terminal_io_read_keeps_the_remainder_for_the_next_call() {
    let io = TerminalIo::default();
    let (output_tx, output_rx) = mpsc::channel::<Vec<u8>>(4);
    let output_rx = AsyncMutex::new(output_rx);

    let bytes = payload(CHUNK_BYTES + 10);
    output_tx.send(bytes.clone()).await.unwrap();
    drop(output_tx);

    let first = io.read(&output_rx).await.unwrap();
    assert_eq!(first.len(), CHUNK_BYTES);
    assert_eq!(first, bytes[..CHUNK_BYTES]);
    let second = io.read(&output_rx).await.unwrap();
    assert_eq!(second, bytes[CHUNK_BYTES..]);
    assert!(io.read(&output_rx).await.is_none());
}

#[tokio::test]
async fn terminal_io_rejects_everything_once_closed() {
    let io = TerminalIo::default();
    let (input_tx, _input_rx) = mpsc::channel::<Vec<u8>>(1);
    let (resize_tx, _resize_rx) = mpsc::channel::<(u32, u32)>(1);
    let (_output_tx, output_rx) = mpsc::channel::<Vec<u8>>(1);
    let output_rx = AsyncMutex::new(output_rx);

    io.closed.cancel();

    assert!(io.read(&output_rx).await.is_none());
    assert!(matches!(
        io.write(&input_tx, vec![1, 2, 3]).await,
        Err(NativeSshError::Closed)
    ));
    assert!(matches!(
        io.resize(&resize_tx, 80, 24).await,
        Err(NativeSshError::Closed)
    ));
}

#[tokio::test]
async fn local_session_round_trip() {
    let session = start_native_local_session(80, 24, None).await.unwrap();
    session.write(b"echo skd-native\n".to_vec()).await.unwrap();

    let seen = tokio::time::timeout(Duration::from_secs(15), async {
        let mut seen = Vec::new();
        loop {
            let chunk = session.read().await?;
            seen.extend_from_slice(&chunk);
            if String::from_utf8_lossy(&seen).contains("skd-native") {
                return Some(seen);
            }
        }
    })
    .await
    .expect("the local shell never echoed the command")
    .expect("the local session closed before echoing the command");
    assert!(String::from_utf8_lossy(&seen).contains("skd-native"));

    session.close();
    assert!(session.read().await.is_none());
}
