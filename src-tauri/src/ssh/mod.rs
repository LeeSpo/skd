pub(crate) mod key_loader;

use crate::connection_diagnostics::{
    classify_handshake_error, classify_tcp_io_error, ConnectDiagnosticError, ConnectErrorKind,
    ConnectStage,
};
use crate::known_hosts::{
    format_mismatch_host_error, format_unknown_host_error, verify_host_key, verify_host_key_at,
    VerifyResult,
};
use crate::pty_session::PtySession;
use crate::shell_integration::{
    build_remote_launch, parse_remote_shell_probe, parse_remote_temp_dir, remote_cleanup_command,
    remote_prepare_command, RemoteShellLaunch, REMOTE_SHELL_PROBE_COMMAND,
};
use anyhow::Result;
use futures::{stream, Stream, StreamExt};
pub use key_loader::load_private_key_from_content;
#[cfg(feature = "tauri-app")]
pub use key_loader::{key_file_permission_warning, read_private_key_file};
use russh::keys::*;
use russh::*;
use russh_sftp::client::SftpSession;
use serde::{Deserialize, Serialize};
use std::future::Future;
use std::io;
use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{lookup_host, TcpStream};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

/// Preferred host-key algorithms advertised to the server, ordered from most to
/// least preferred.  RSA variants (including the legacy `ssh-rsa` / SHA-1) are
/// included so that older servers that only offer RSA host keys are still
/// reachable. Modern RSA signatures are preferred; legacy `ssh-rsa` is kept
/// only as the final compatibility fallback.
pub static PREFERRED_HOST_KEY_ALGOS: &[Algorithm] = &[
    Algorithm::Ed25519,
    Algorithm::Ecdsa {
        curve: EcdsaCurve::NistP256,
    },
    Algorithm::Ecdsa {
        curve: EcdsaCurve::NistP384,
    },
    Algorithm::Ecdsa {
        curve: EcdsaCurve::NistP521,
    },
    Algorithm::Rsa {
        hash: Some(HashAlg::Sha512),
    },
    Algorithm::Rsa {
        hash: Some(HashAlg::Sha256),
    },
    Algorithm::Rsa { hash: None },
];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SshConfig {
    pub host: String,
    pub port: u16,
    pub username: String,
    pub auth_method: AuthMethod,
    pub host_key_verification: bool,
    /// Seconds between SSH keepalive packets. `0` disables them.
    #[serde(default = "default_keepalive_interval_secs")]
    pub keepalive_interval_secs: u64,
}

fn default_keepalive_interval_secs() -> u64 {
    crate::connection_diagnostics::DEFAULT_KEEPALIVE_INTERVAL_SECS
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum AuthMethod {
    Password {
        password: String,
    },
    PublicKey {
        key_content: String,
        passphrase: Option<String>,
    },
    KeyboardInteractive,
}

#[derive(Debug, Clone)]
pub struct KeyboardInteractivePrompt {
    pub prompt: String,
    pub echo: bool,
}

#[derive(Debug, Clone)]
pub struct KeyboardInteractiveChallenge {
    pub name: String,
    pub instructions: String,
    pub prompts: Vec<KeyboardInteractivePrompt>,
}

pub type KeyboardInteractiveResponder = Arc<
    dyn Fn(
            KeyboardInteractiveChallenge,
        ) -> Pin<Box<dyn Future<Output = Result<Vec<String>>> + Send>>
        + Send
        + Sync,
>;

#[derive(Clone)]
pub struct SshClient {
    session: Option<Arc<client::Handle<Client>>>,
    command_timeout: Option<Duration>,
}

/// SSH client handler with optional host-key verification.
pub struct SshHandler {
    pub host: String,
    pub port: u16,
    pub verify_host_key: bool,
    stage_reporter: Option<StageReporter>,
    known_hosts_path: Option<PathBuf>,
}

impl SshHandler {
    pub fn new(
        host: String,
        port: u16,
        verify_host_key: bool,
        stage_reporter: Option<StageReporter>,
    ) -> Self {
        Self {
            host,
            port,
            verify_host_key,
            stage_reporter,
            known_hosts_path: None,
        }
    }
}

/// Thread-safe stage reporter shared with russh's host-key callback.
pub type StageReporter = Arc<dyn Fn(ConnectStage) + Send + Sync>;

/// Receive credit shared by the single-connection SFTP read pipeline.
pub(crate) const CHANNEL_WINDOW_SIZE: u32 = 32 * 1024 * 1024;

impl client::Handler for SshHandler {
    type Error = anyhow::Error;

    async fn check_server_key(
        &mut self,
        presented: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        if let Some(report) = &self.stage_reporter {
            report(ConnectStage::VerifyingHostKey);
        }
        let server_public_key = match presented {
            PublicKeyOrCertificate::PublicKey { key, .. } => key,
            PublicKeyOrCertificate::Certificate(_) => {
                return Err(anyhow::anyhow!(
                    "SSH host certificates are not supported; configure a plain host key."
                ));
            }
        };
        if !self.verify_host_key {
            return Ok(true);
        }

        let result = match &self.known_hosts_path {
            Some(path) => verify_host_key_at(path, &self.host, self.port, server_public_key),
            None => verify_host_key(&self.host, self.port, server_public_key),
        }?;
        match result {
            VerifyResult::Known => Ok(true),
            VerifyResult::Unknown { .. } => Err(anyhow::anyhow!(format_unknown_host_error(
                &self.host,
                self.port,
                server_public_key,
            ))),
            result @ VerifyResult::Mismatch { .. } => Err(anyhow::anyhow!(
                format_mismatch_host_error(&self.host, self.port, server_public_key, &result)
            )),
        }
    }
}

/// Backward-compatible alias used by SFTP client.
pub type Client = SshHandler;

impl SshClient {
    pub fn new() -> Self {
        Self {
            session: None,
            command_timeout: None,
        }
    }

    #[cfg(feature = "native-prototype")]
    pub(crate) fn with_command_timeout(mut self, timeout: Duration) -> Self {
        self.command_timeout = Some(timeout);
        self
    }

    /// Staged SSH connect with progress callbacks for diagnostics UI.
    pub async fn connect_with_progress(
        &mut self,
        config: &SshConfig,
        tcp_timeout: Duration,
        on_stage: impl Fn(ConnectStage) + Send + Sync + 'static,
        keyboard_interactive_responder: Option<KeyboardInteractiveResponder>,
    ) -> Result<()> {
        let session = establish_authenticated_session(
            config,
            tcp_timeout,
            Arc::new(on_stage),
            keyboard_interactive_responder,
        )
        .await?;
        self.session = Some(Arc::new(session));
        Ok(())
    }
}

/// Establish an authenticated SSH session with staged progress reporting.
///
/// Stages: DNS → TCP → host key / handshake → authenticate.
pub async fn establish_authenticated_session(
    config: &SshConfig,
    tcp_timeout: Duration,
    on_stage: StageReporter,
    keyboard_interactive_responder: Option<KeyboardInteractiveResponder>,
) -> Result<client::Handle<SshHandler>> {
    establish_session(
        config,
        tcp_timeout,
        on_stage,
        keyboard_interactive_responder,
        None,
        false,
    )
    .await
}

fn is_local_network_address(addr: SocketAddr) -> bool {
    match addr.ip().to_canonical() {
        IpAddr::V4(ip) => ip.is_private() || ip.is_link_local(),
        IpAddr::V6(ip) => ip.is_unique_local() || ip.is_unicast_link_local(),
    }
}

async fn connect_with_local_network_retry<T, F: Future<Output = io::Result<T>>>(
    mut connect: impl FnMut() -> F,
    retry: bool,
    retry_delay: Duration,
) -> io::Result<T> {
    match connect().await {
        Err(error) if retry && error.kind() == io::ErrorKind::HostUnreachable => {
            // macOS may briefly block a rebuilt app while refreshing its local-network identity.
            tokio::time::sleep(retry_delay).await;
            connect().await
        }
        result => result,
    }
}

async fn establish_session(
    config: &SshConfig,
    tcp_timeout: Duration,
    on_stage: StageReporter,
    keyboard_interactive_responder: Option<KeyboardInteractiveResponder>,
    known_hosts_path: Option<PathBuf>,
    retry_local_network: bool,
) -> Result<client::Handle<SshHandler>> {
    // ── 1. DNS ──────────────────────────────────────────────────────────────
    on_stage(ConnectStage::ResolvingDns);
    let addrs: Vec<SocketAddr> = match lookup_host((config.host.as_str(), config.port)).await {
        Ok(iter) => iter.collect(),
        Err(e) => {
            return Err(ConnectDiagnosticError::new(
                ConnectErrorKind::DnsFailure,
                ConnectStage::ResolvingDns,
                format!(
                    "Failed to resolve hostname '{}': {}. Check the host name and DNS settings.",
                    config.host, e
                ),
            )
            .into());
        }
    };

    if addrs.is_empty() {
        return Err(ConnectDiagnosticError::new(
            ConnectErrorKind::DnsFailure,
            ConnectStage::ResolvingDns,
            format!(
                "No addresses found for hostname '{}'. Check the host name and DNS settings.",
                config.host
            ),
        )
        .into());
    }

    // ── 2. TCP ──────────────────────────────────────────────────────────────
    on_stage(ConnectStage::EstablishingTcp);
    let mut last_tcp_error: Option<ConnectDiagnosticError> = None;
    let mut stream: Option<TcpStream> = None;

    for addr in addrs {
        let connect = connect_with_local_network_retry(
            || TcpStream::connect(addr),
            retry_local_network && is_local_network_address(addr),
            Duration::from_millis(1250),
        );
        match tokio::time::timeout(tcp_timeout, connect).await {
            Ok(Ok(s)) => {
                stream = Some(s);
                break;
            }
            Ok(Err(e)) => {
                last_tcp_error = Some(classify_tcp_io_error(&e, &config.host, config.port));
            }
            Err(_) => {
                last_tcp_error = Some(ConnectDiagnosticError::new(
                    ConnectErrorKind::TcpTimeout,
                    ConnectStage::EstablishingTcp,
                    format!(
                        "Connection timed out after {} seconds while reaching {}:{} ({}). Check the host address and network connectivity.",
                        tcp_timeout.as_secs(),
                        config.host,
                        config.port,
                        addr
                    ),
                ));
            }
        }
    }

    let stream = match stream {
        Some(s) => s,
        None => {
            return Err(last_tcp_error
                .unwrap_or_else(|| {
                    ConnectDiagnosticError::new(
                        ConnectErrorKind::Unknown,
                        ConnectStage::EstablishingTcp,
                        format!("Failed to connect to {}:{}", config.host, config.port),
                    )
                })
                .into());
        }
    };

    // ── 3. SSH handshake + host-key verification ────────────────────────────
    // Host-key verification is reported from SshHandler::check_server_key so
    // the UI sees the real protocol order instead of two immediate events.
    on_stage(ConnectStage::SshHandshake);

    let ssh_config = client::Config {
        window_size: CHANNEL_WINDOW_SIZE,
        preferred: russh::Preferred {
            key: std::borrow::Cow::Borrowed(PREFERRED_HOST_KEY_ALGOS),
            ..russh::Preferred::DEFAULT
        },
        // After 3 missed replies russh closes the connection, so an idle
        // session does not sit open until the server drops it.
        keepalive_interval: (config.keepalive_interval_secs > 0)
            .then(|| Duration::from_secs(config.keepalive_interval_secs)),
        keepalive_max: 3,
        ..client::Config::default()
    };

    let mut handler = SshHandler::new(
        config.host.clone(),
        config.port,
        config.host_key_verification,
        Some(on_stage.clone()),
    );

    handler.known_hosts_path = known_hosts_path;

    let mut ssh_session = match client::connect_stream(Arc::new(ssh_config), stream, handler).await
    {
        Ok(session) => session,
        Err(e) => {
            let err = anyhow::anyhow!(e);
            return Err(classify_handshake_error(&err, &config.host, config.port).into());
        }
    };

    // ── 4. Authenticate ─────────────────────────────────────────────────────
    on_stage(ConnectStage::Authenticating);

    let authenticated = match &config.auth_method {
        AuthMethod::Password { password } => match ssh_session
            .authenticate_password(&config.username, password)
            .await
        {
            Ok(result) => result.success(),
            Err(e) => {
                return Err(ConnectDiagnosticError::new(
                    ConnectErrorKind::PasswordIncorrect,
                    ConnectStage::Authenticating,
                    format!("Password authentication failed: {e}"),
                )
                .into());
            }
        },
        AuthMethod::PublicKey {
            key_content,
            passphrase,
        } => {
            let key = match load_private_key_from_content(key_content, passphrase.as_deref()) {
                Ok(k) => k,
                Err(e) => {
                    let message = e.to_string();
                    let kind = if message.to_lowercase().contains("passphrase")
                        || message.to_lowercase().contains("decrypt")
                    {
                        ConnectErrorKind::PrivateKeyPassphraseIncorrect
                    } else {
                        ConnectErrorKind::PrivateKeyFormatUnsupported
                    };
                    return Err(ConnectDiagnosticError::new(
                        kind,
                        ConnectStage::Authenticating,
                        message,
                    )
                    .into());
                }
            };

            let hash_alg = if key.algorithm().is_rsa() {
                ssh_session
                    .best_supported_rsa_hash()
                    .await
                    .map_err(|e| {
                        ConnectDiagnosticError::new(
                            ConnectErrorKind::PublicKeyUnauthorized,
                            ConnectStage::Authenticating,
                            format!("Failed to negotiate an RSA signature algorithm: {e}"),
                        )
                    })?
                    .flatten()
            } else {
                None
            };
            let key = PrivateKeyWithHashAlg::new(Arc::new(key), hash_alg);

            match ssh_session
                .authenticate_publickey(&config.username, key)
                .await
            {
                Ok(result) => result.success(),
                Err(e) => {
                    return Err(ConnectDiagnosticError::new(
                        ConnectErrorKind::PublicKeyUnauthorized,
                        ConnectStage::Authenticating,
                        format!(
                            "Public key authentication failed: {e}. The key may not be authorized on the server."
                        ),
                    )
                    .into());
                }
            }
        }
        AuthMethod::KeyboardInteractive => {
            let responder = keyboard_interactive_responder.ok_or_else(|| {
                ConnectDiagnosticError::new(
                    ConnectErrorKind::AuthenticationFailed,
                    ConnectStage::Authenticating,
                    "Keyboard-interactive authentication is unavailable in this context.",
                )
            })?;

            let mut response = ssh_session
                .authenticate_keyboard_interactive_start(&config.username, None::<String>)
                .await
                .map_err(|e| {
                    ConnectDiagnosticError::new(
                        ConnectErrorKind::AuthenticationFailed,
                        ConnectStage::Authenticating,
                        format!("Keyboard-interactive authentication failed: {e}"),
                    )
                })?;

            loop {
                match response {
                    client::KeyboardInteractiveAuthResponse::Success => break true,
                    client::KeyboardInteractiveAuthResponse::Failure { .. } => {
                        return Err(ConnectDiagnosticError::new(
                            ConnectErrorKind::KeyboardInteractiveRejected,
                            ConnectStage::Authenticating,
                            "Keyboard-interactive authentication was rejected by the server.",
                        )
                        .into());
                    }
                    client::KeyboardInteractiveAuthResponse::InfoRequest {
                        name,
                        instructions,
                        prompts,
                    } => {
                        let expected_responses = prompts.len();
                        let challenge = KeyboardInteractiveChallenge {
                            name,
                            instructions,
                            prompts: prompts
                                .into_iter()
                                .map(|prompt| KeyboardInteractivePrompt {
                                    prompt: prompt.prompt,
                                    echo: prompt.echo,
                                })
                                .collect(),
                        };
                        let responses = responder(challenge).await?;
                        if responses.len() != expected_responses {
                            return Err(ConnectDiagnosticError::new(
                                ConnectErrorKind::AuthenticationFailed,
                                ConnectStage::Authenticating,
                                format!(
                                    "Keyboard-interactive response count mismatch: expected {expected_responses}, received {}.",
                                    responses.len()
                                ),
                            )
                            .into());
                        }
                        response = ssh_session
                            .authenticate_keyboard_interactive_respond(responses)
                            .await
                            .map_err(|e| {
                                ConnectDiagnosticError::new(
                                    ConnectErrorKind::AuthenticationFailed,
                                    ConnectStage::Authenticating,
                                    format!("Keyboard-interactive authentication failed: {e}"),
                                )
                            })?;
                    }
                }
            }
        }
    };

    if !authenticated {
        let (kind, message) = match &config.auth_method {
            AuthMethod::Password { .. } => (
                ConnectErrorKind::PasswordIncorrect,
                "Password authentication failed. Please check your password and try again."
                    .to_string(),
            ),
            AuthMethod::PublicKey { .. } => (
                ConnectErrorKind::PublicKeyUnauthorized,
                "Public key authentication failed. The key may not be authorized on the server."
                    .to_string(),
            ),
            AuthMethod::KeyboardInteractive => (
                ConnectErrorKind::KeyboardInteractiveRejected,
                "Keyboard-interactive authentication was rejected by the server.".to_string(),
            ),
        };
        return Err(
            ConnectDiagnosticError::new(kind, ConnectStage::Authenticating, message).into(),
        );
    }

    Ok(ssh_session)
}

/// Everything one remote command produced. `execute_command` keeps its old
/// contract of returning stdout only; this keeps stderr and the exit code too.
#[derive(Debug, Clone)]
pub struct ExecOutput {
    pub stdout: String,
    pub stderr: String,
    pub exit_code: Option<u32>,
}

async fn exec_on_session(
    session: &Arc<client::Handle<Client>>,
    command: &str,
) -> Result<ExecOutput> {
    let mut channel = session.channel_open_session().await?;
    collect_command(&mut channel, command, None).await
}

async fn collect_command(
    channel: &mut Channel<client::Msg>,
    command: &str,
    output_limit: Option<usize>,
) -> Result<ExecOutput> {
    channel.exec(true, command).await?;

    let mut stdout = Vec::new();
    let mut stderr = Vec::new();
    let mut code = None;
    let mut eof_received = false;
    let mut server_closed = false;

    loop {
        let captured = stdout.len() + stderr.len();
        let (buffer, data) = match channel.wait().await {
            Some(ChannelMsg::Data { data }) => (&mut stdout, data),
            Some(ChannelMsg::ExtendedData { data, ext: 1 }) => (&mut stderr, data),
            Some(ChannelMsg::ExitStatus { exit_status }) => {
                code = Some(exit_status);
                if eof_received {
                    break;
                }
                continue;
            }
            Some(ChannelMsg::Eof) => {
                eof_received = true;
                if code.is_some() {
                    break;
                }
                continue;
            }
            Some(ChannelMsg::Failure) => {
                let _ = channel.close().await;
                anyhow::bail!("The SSH server rejected the exec request.");
            }
            Some(ChannelMsg::Close) | None => {
                server_closed = true;
                break;
            }
            _ => continue,
        };
        if let Some(limit) = output_limit {
            if data.len() > limit.saturating_sub(captured) {
                anyhow::bail!(
                    "Remote output exceeds {limit} bytes. Select fewer lines and try again."
                );
            }
        }
        buffer.extend_from_slice(&data);
    }

    if !server_closed {
        let _ = channel.close().await;
    }

    Ok(ExecOutput {
        stdout: String::from_utf8_lossy(&stdout).into_owned(),
        stderr: String::from_utf8_lossy(&stderr).into_owned(),
        exit_code: code,
    })
}

/// Runs `command` on an existing session and gives up after `timeout`, so a
/// remote command that never exits cannot pin the caller forever.
pub async fn exec_capture(
    session: &Arc<client::Handle<Client>>,
    command: &str,
    timeout: Duration,
) -> Result<ExecOutput> {
    exec_capture_with_limit(session, command, timeout, None).await
}

pub(crate) async fn exec_capture_with_limit(
    session: &Arc<client::Handle<Client>>,
    command: &str,
    timeout: Duration,
    output_limit: Option<usize>,
) -> Result<ExecOutput> {
    let deadline = tokio::time::Instant::now() + timeout;
    let timed_out = || anyhow::anyhow!("The command timed out after {timeout:?}.");
    let mut channel = tokio::time::timeout_at(deadline, session.channel_open_session())
        .await
        .map_err(|_| timed_out())??;
    let result = tokio::time::timeout_at(
        deadline,
        collect_command(&mut channel, command, output_limit),
    )
    .await
    .map_err(|_| timed_out())
    .and_then(|output| output);
    if result.is_err() {
        let _ = tokio::time::timeout(Duration::from_secs(1), channel.close()).await;
    }
    result
}

async fn request_pty(channel: &Channel<client::Msg>, cols: u32, rows: u32) -> Result<()> {
    channel
        .request_pty(true, "xterm-256color", cols, rows, 0, 0, &[])
        .await
        .map_err(|error| {
            ConnectDiagnosticError::pty_failed(format!("Failed to request PTY: {error}")).into()
        })
}

const MAX_PTY_STARTUP_OUTPUT: usize = 1024 * 1024;

async fn await_channel_success(
    messages: impl Stream<Item = ChannelMsg>,
    operation: &str,
    startup_output: &mut Vec<u8>,
    timeout: Duration,
) -> Result<()> {
    let mut messages = std::pin::pin!(messages);
    let confirm = async {
        loop {
            match messages.next().await {
                Some(ChannelMsg::Success) => return Ok(()),
                Some(ChannelMsg::Failure) => {
                    return Err(ConnectDiagnosticError::pty_failed(format!(
                        "The SSH server rejected {operation}."
                    )));
                }
                Some(ChannelMsg::Close | ChannelMsg::Eof) | None => {
                    return Err(ConnectDiagnosticError::pty_failed(format!(
                        "The SSH channel closed before the server confirmed {operation}."
                    )));
                }
                Some(ChannelMsg::Data { data } | ChannelMsg::ExtendedData { data, .. }) => {
                    if startup_output.len() + data.len() > MAX_PTY_STARTUP_OUTPUT {
                        return Err(ConnectDiagnosticError::pty_failed(format!(
                            "Too much terminal output arrived before the server confirmed {operation}."
                        )));
                    }
                    startup_output.extend_from_slice(&data);
                }
                _ => {}
            }
        }
    };
    tokio::time::timeout(timeout, confirm).await.map_err(|_| {
        ConnectDiagnosticError::pty_failed(format!(
            "Timed out waiting for the SSH server to confirm {operation}."
        ))
    })??;
    Ok(())
}

async fn confirm_pty_request(
    channel: &mut Channel<client::Msg>,
    operation: &str,
    startup_output: &mut Vec<u8>,
) -> Result<()> {
    let messages = stream::unfold(&mut *channel, |channel| async move {
        let message = channel.wait().await?;
        Some((message, channel))
    });
    let result =
        await_channel_success(messages, operation, startup_output, Duration::from_secs(10)).await;
    if result.is_err() {
        let _ = tokio::time::timeout(Duration::from_secs(1), channel.close()).await;
    }
    result
}

async fn open_pty_channel(
    session: &client::Handle<Client>,
    cols: u32,
    rows: u32,
    confirm_startup: bool,
    startup_output: &mut Vec<u8>,
) -> Result<Channel<client::Msg>> {
    let mut channel = session.channel_open_session().await.map_err(|e| {
        ConnectDiagnosticError::pty_failed(format!("Failed to open SSH channel for PTY: {e}"))
    })?;
    request_pty(&channel, cols, rows).await?;
    if confirm_startup {
        confirm_pty_request(&mut channel, "the PTY request", startup_output).await?;
    }
    Ok(channel)
}

impl SshClient {
    pub async fn execute_command(&self, command: &str) -> Result<String> {
        self.execute_command_with_timeout(command, self.command_timeout)
            .await
    }

    async fn execute_command_with_timeout(
        &self,
        command: &str,
        timeout: Option<Duration>,
    ) -> Result<String> {
        let Some(session) = &self.session else {
            return Err(anyhow::anyhow!("Not connected"));
        };
        let output = match timeout {
            Some(timeout) => exec_capture(session, command, timeout).await?,
            None => exec_on_session(session, command).await?,
        };
        match output.exit_code {
            Some(0) => Ok(output.stdout),
            None if !output.stdout.is_empty() => Ok(output.stdout),
            code => Err(anyhow::anyhow!("Command failed with code: {:?}", code)),
        }
    }

    pub async fn disconnect(&mut self) -> Result<()> {
        if let Some(session) = self.session.take() {
            session
                .disconnect(Disconnect::ByApplication, "", "English")
                .await?;
        }
        Ok(())
    }

    /// Clone of the authenticated session handle for concurrent channels
    /// (PTY, SFTP, local port forwarding, etc.).
    pub fn session_handle(&self) -> Option<Arc<client::Handle<Client>>> {
        self.session.clone()
    }

    /// Create a persistent PTY shell session (like ttyd)
    /// This enables interactive commands like vim, less, more, top, etc.
    pub async fn create_pty_session(&self, cols: u32, rows: u32) -> Result<PtySession> {
        self.open_pty(cols, rows, false).await
    }

    #[cfg(feature = "native-prototype")]
    pub(crate) async fn connect_native(
        &mut self,
        config: &SshConfig,
        known_hosts_path: PathBuf,
        on_stage: StageReporter,
        keyboard_interactive_responder: Option<KeyboardInteractiveResponder>,
    ) -> Result<()> {
        self.session = Some(Arc::new(
            establish_session(
                config,
                crate::connection_diagnostics::default_tcp_timeout(),
                on_stage,
                keyboard_interactive_responder,
                Some(known_hosts_path),
                cfg!(target_os = "macos"),
            )
            .await?,
        ));
        Ok(())
    }

    pub(crate) async fn open_pty(
        &self,
        cols: u32,
        rows: u32,
        confirm_startup: bool,
    ) -> Result<PtySession> {
        if let Some(session) = &self.session {
            // Integration setup is best-effort. Unsupported or restricted
            // hosts retain the original request_shell behavior.
            let integration_timeout = self
                .command_timeout
                .or_else(|| confirm_startup.then_some(Duration::from_secs(3)));
            let remote_launch = self
                .prepare_remote_shell_integration(integration_timeout)
                .await;
            let mut startup_output = Vec::new();
            let mut channel =
                match open_pty_channel(session, cols, rows, confirm_startup, &mut startup_output)
                    .await
                {
                    Ok(channel) => channel,
                    Err(error) => {
                        if let Some(launch) = remote_launch {
                            self.cleanup_remote_shell_integration(
                                &launch.temp_dir,
                                integration_timeout,
                            )
                            .await;
                        }
                        return Err(error);
                    }
                };

            // Start through the temporary startup config. Servers that reject
            // exec requests get a fresh channel with the standard shell flow.
            let mut active_remote_temp_dir = None;
            if let Some(launch) = remote_launch {
                let exec = async {
                    channel.exec(true, launch.command.as_str()).await?;
                    if confirm_startup {
                        confirm_pty_request(
                            &mut channel,
                            "the shell exec request",
                            &mut startup_output,
                        )
                        .await?;
                    }
                    Ok::<(), anyhow::Error>(())
                }
                .await;
                match exec {
                    Ok(()) => active_remote_temp_dir = Some(launch.temp_dir),
                    Err(error) => {
                        tracing::warn!(
                            "Remote shell integration launch failed: {}. Falling back to request_shell.",
                            error
                        );
                        let _ = channel.close().await;
                        self.cleanup_remote_shell_integration(
                            &launch.temp_dir,
                            integration_timeout,
                        )
                        .await;
                        startup_output.clear();
                        channel = open_pty_channel(
                            session,
                            cols,
                            rows,
                            confirm_startup,
                            &mut startup_output,
                        )
                        .await?;
                    }
                }
            }
            if active_remote_temp_dir.is_none() {
                channel.request_shell(true).await.map_err(|e| {
                    ConnectDiagnosticError::pty_failed(format!("Failed to start shell on PTY: {e}"))
                })?;
                if confirm_startup {
                    confirm_pty_request(&mut channel, "the shell request", &mut startup_output)
                        .await?;
                }
            }

            // Create channels for bidirectional communication (like ttyd's pty_buf)
            // Increased capacity for better buffering during fast input
            let (input_tx, mut input_rx) = mpsc::channel::<Vec<u8>>(1000); // Increased from 100
            let (output_tx, output_rx) = mpsc::channel::<Vec<u8>>(128); // Bounded: back-pressure to SSH window
            if !startup_output.is_empty() {
                output_tx.send(startup_output).await?;
            }

            let cancel = CancellationToken::new();

            // Clone channel for input task
            let input_channel = channel.make_writer();

            // Create a channel for resize requests
            let (resize_tx, mut resize_rx) = mpsc::channel::<(u32, u32)>(16);

            // Spawn task to handle input (frontend → SSH)
            // This is similar to ttyd's pty_write and INPUT command handling
            // Key: immediate write + flush for responsiveness
            let cancel_input = cancel.clone();
            tokio::spawn(async move {
                let mut writer = input_channel;
                while let Some(data) = input_rx.recv().await {
                    // Write data immediately
                    let written = tokio::select! {
                        _ = cancel_input.cancelled() => break,
                        written = writer.write_all(&data) => written,
                    };
                    if let Err(e) = written {
                        eprintln!("[PTY] Failed to send data to SSH: {}", e);
                        break;
                    }
                    // Critical: flush immediately after write (like ttyd)
                    // This ensures data is sent to PTY without buffering delay
                    if let Err(e) = writer.flush().await {
                        eprintln!("[PTY] Failed to flush data to SSH: {}", e);
                        break;
                    }
                }
            });

            // Spawn task to handle output (SSH → frontend) AND resize requests.
            // The channel must stay in this task because `wait()` requires `&mut self`,
            // but we also need `window_change()` which only requires `&self`.
            // We use `tokio::select!` to multiplex between output reading and resize.
            let session_for_cleanup = session.clone();
            let cancel_output = cancel.clone();
            tokio::spawn(async move {
                loop {
                    tokio::select! {
                        _ = cancel_output.cancelled() => break,
                        msg = channel.wait() => {
                            match msg {
                                Some(ChannelMsg::Data { data }) => {
                                    tokio::select! {
                                        _ = cancel_output.cancelled() => break,
                                        result = output_tx.send(data.to_vec()) => {
                                            if result.is_err() { break; }
                                        }
                                    }
                                }
                                Some(ChannelMsg::ExtendedData { data, .. }) => {
                                    // stderr data (also send to output)
                                    tokio::select! {
                                        _ = cancel_output.cancelled() => break,
                                        result = output_tx.send(data.to_vec()) => {
                                            if result.is_err() { break; }
                                        }
                                    }
                                }
                                Some(ChannelMsg::Eof) | Some(ChannelMsg::Close) | None => {
                                    eprintln!("[PTY] Channel closed");
                                    break;
                                }
                                Some(ChannelMsg::ExitStatus { exit_status }) => {
                                    eprintln!("[PTY] Process exited with status: {}", exit_status);
                                }
                                _ => {}
                            }
                        }
                        resize = resize_rx.recv() => {
                            match resize {
                                Some((cols, rows)) => {
                                    if let Err(e) = channel.window_change(cols, rows, 0, 0).await {
                                        eprintln!("[PTY] Failed to send window change: {}", e);
                                    } else {
                                        eprintln!("[PTY] Window changed to {}x{}", cols, rows);
                                    }
                                }
                                None => {
                                    // resize channel closed, session is being torn down
                                    break;
                                }
                            }
                        }
                    }
                }

                let _ = channel.close().await;
                if let Some(temp_dir) = active_remote_temp_dir {
                    if let Some(command) = remote_cleanup_command(&temp_dir) {
                        let result = match integration_timeout {
                            Some(timeout) => {
                                exec_capture(&session_for_cleanup, &command, timeout).await
                            }
                            None => exec_on_session(&session_for_cleanup, &command).await,
                        };
                        if let Err(error) = result {
                            tracing::warn!(
                                "Failed to clean remote shell integration directory {}: {}",
                                temp_dir,
                                error
                            );
                        }
                    }
                }
            });

            Ok(PtySession {
                input_tx,
                output_rx: Arc::new(tokio::sync::Mutex::new(output_rx)),
                resize_tx,
                cancel,
                _shell_integration_dir: None,
            })
        } else {
            Err(anyhow::anyhow!("Not connected"))
        }
    }

    async fn prepare_remote_shell_integration(
        &self,
        timeout: Option<Duration>,
    ) -> Option<RemoteShellLaunch> {
        let probe = match self
            .execute_command_with_timeout(REMOTE_SHELL_PROBE_COMMAND, timeout)
            .await
        {
            Ok(output) => output,
            Err(error) => {
                tracing::debug!("Remote shell integration probe failed: {}", error);
                return None;
            }
        };
        let info = match parse_remote_shell_probe(&probe) {
            Some(info) => info,
            None => {
                tracing::debug!("Remote shell is unsupported or returned unsafe startup paths");
                return None;
            }
        };
        let prepare_output = match self
            .execute_command_with_timeout(&remote_prepare_command(info.kind), timeout)
            .await
        {
            Ok(output) => output,
            Err(error) => {
                tracing::warn!("Failed to create remote shell integration files: {}", error);
                return None;
            }
        };
        let Some(temp_dir) = parse_remote_temp_dir(&prepare_output).map(str::to_string) else {
            tracing::warn!("Remote shell integration returned no safe temporary path");
            return None;
        };
        match build_remote_launch(&info, &temp_dir) {
            Some(launch) => Some(launch),
            None => {
                tracing::warn!("Remote shell integration returned an unsafe temporary path");
                self.cleanup_remote_shell_integration(&temp_dir, timeout)
                    .await;
                None
            }
        }
    }

    async fn cleanup_remote_shell_integration(&self, temp_dir: &str, timeout: Option<Duration>) {
        if let Some(command) = remote_cleanup_command(temp_dir) {
            if let Err(error) = self.execute_command_with_timeout(&command, timeout).await {
                tracing::warn!(
                    "Failed to clean remote shell integration directory {}: {}",
                    temp_dir,
                    error
                );
            }
        }
    }

    #[allow(dead_code)] // Compatibility wrapper; IPC paths use the application queue.
    pub async fn download_file(&self, remote_path: &str, local_path: &str) -> Result<u64> {
        self.download_file_with_progress(remote_path, local_path, None)
            .await
    }

    #[allow(dead_code)] // Compatibility wrapper; IPC paths use the application queue.
    pub async fn download_file_with_progress(
        &self,
        remote_path: &str,
        local_path: &str,
        progress: Option<&crate::sftp_transfer::ProgressCallback>,
    ) -> Result<u64> {
        let session = self
            .session
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("Not connected"))?;
        crate::sftp_transfer::transfer(
            session,
            false,
            local_path,
            remote_path,
            progress,
            &tokio_util::sync::CancellationToken::new(),
        )
        .await
    }

    pub async fn download_file_to_memory(&self, remote_path: &str) -> Result<Vec<u8>> {
        if let Some(session) = &self.session {
            // Open SFTP subsystem
            let channel = session.channel_open_session().await?;
            channel.request_subsystem(true, "sftp").await?;
            let sftp = SftpSession::new(channel.into_stream()).await?;

            // Open remote file for reading
            let mut remote_file = sftp.open(remote_path).await?;

            // Read file content
            let mut buffer = Vec::new();
            let mut temp_buf = vec![0u8; 8192];

            loop {
                let n = remote_file.read(&mut temp_buf).await?;
                if n == 0 {
                    break;
                }
                buffer.extend_from_slice(&temp_buf[..n]);
            }

            Ok(buffer)
        } else {
            Err(anyhow::anyhow!("Not connected"))
        }
    }

    #[allow(dead_code)] // Compatibility wrapper; IPC paths use the application queue.
    pub async fn upload_file(&self, local_path: &str, remote_path: &str) -> Result<u64> {
        self.upload_file_with_progress(local_path, remote_path, None)
            .await
    }

    #[allow(dead_code)] // Compatibility wrapper; IPC paths use the application queue.
    pub async fn upload_file_with_progress(
        &self,
        local_path: &str,
        remote_path: &str,
        progress: Option<&crate::sftp_transfer::ProgressCallback>,
    ) -> Result<u64> {
        let session = self
            .session
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("Not connected"))?;
        crate::sftp_transfer::transfer(
            session,
            true,
            local_path,
            remote_path,
            progress,
            &tokio_util::sync::CancellationToken::new(),
        )
        .await
    }

    pub async fn upload_file_from_bytes(&self, data: &[u8], remote_path: &str) -> Result<u64> {
        if let Some(session) = &self.session {
            let total_bytes = data.len() as u64;

            // Open SFTP subsystem
            let channel = session.channel_open_session().await?;
            channel.request_subsystem(true, "sftp").await?;
            let sftp = SftpSession::new(channel.into_stream()).await?;

            // Create remote file for writing
            let mut remote_file = sftp.create(remote_path).await?;

            // Write data in chunks
            let mut offset = 0;
            let chunk_size = 8192;

            while offset < data.len() {
                let end = std::cmp::min(offset + chunk_size, data.len());
                remote_file.write_all(&data[offset..end]).await?;
                offset = end;
            }

            remote_file.flush().await?;

            Ok(total_bytes)
        } else {
            Err(anyhow::anyhow!("Not connected"))
        }
    }
}

#[cfg(test)]
mod tests;
