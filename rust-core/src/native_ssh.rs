use crate::connection_diagnostics::{
    diagnostic_from_anyhow, ConnectStage, DEFAULT_KEEPALIVE_INTERVAL_SECS,
};
use crate::known_hosts::{
    replace_host_key, trust_new_host_key, HOST_KEY_MISMATCH_PREFIX, UNKNOWN_HOST_KEY_PREFIX,
};
use crate::monitoring::GpuDetectionResult;
use crate::os_detect::{self, OsFamily, OsInfo, OsInfoCache};
use crate::pty_session::PtySession;
use crate::ssh::key_loader::{expand_tilde, read_private_key_file};
use crate::ssh::{
    load_private_key_from_content, AuthMethod, KeyboardInteractiveChallenge,
    KeyboardInteractiveResponder, SshClient, SshConfig, StageReporter,
};
use serde::Deserialize;
use std::{
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::sync::{mpsc, Mutex as AsyncMutex};
use tokio_util::sync::CancellationToken;

const CHUNK_BYTES: usize = 64 * 1024;
const OS_CACHE_KEY: &str = "native-session";

#[derive(uniffi::Record)]
pub struct NativeConnection {
    pub host: String,
    pub port: u16,
    pub username: String,
    pub password: String,
}

/// Authentication material chosen in the connection dialog.
#[derive(Debug, Clone, uniffi::Enum)]
pub enum NativeAuthMethod {
    Password {
        password: String,
    },
    PublicKeyFile {
        path: String,
        passphrase: Option<String>,
    },
    PublicKeyContent {
        content: String,
        passphrase: Option<String>,
    },
    KeyboardInteractive,
}

#[derive(uniffi::Record)]
pub struct NativeSshOptions {
    pub timeout_seconds: u64,
    pub keep_alive_seconds: u64,
    pub auth_method: NativeAuthMethod,
    pub host_key_verification: bool,
}

/// One prompt of a keyboard-interactive challenge. `echo` is false for
/// password-style prompts, which the UI must mask.
#[derive(Debug, Clone, uniffi::Record)]
pub struct NativeKeyboardInteractivePrompt {
    pub prompt: String,
    pub echo: bool,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum NativeOsFamily {
    Debian,
    RedHat,
    Alpine,
    Suse,
    Arch,
    GenericLinux,
    MacOs,
    Bsd,
    Unknown,
}

#[derive(uniffi::Record)]
pub struct NativeOsInfo {
    pub family: NativeOsFamily,
    pub id: String,
    pub pretty_name: String,
    pub has_ss: bool,
    pub has_procps_top: bool,
    pub has_gnu_coreutils: bool,
}

impl From<OsInfo> for NativeOsInfo {
    fn from(value: OsInfo) -> Self {
        Self {
            family: match value.family {
                OsFamily::Debian => NativeOsFamily::Debian,
                OsFamily::RedHat => NativeOsFamily::RedHat,
                OsFamily::Alpine => NativeOsFamily::Alpine,
                OsFamily::Suse => NativeOsFamily::Suse,
                OsFamily::Arch => NativeOsFamily::Arch,
                OsFamily::GenericLinux => NativeOsFamily::GenericLinux,
                OsFamily::MacOS => NativeOsFamily::MacOs,
                OsFamily::Bsd => NativeOsFamily::Bsd,
                OsFamily::Unknown => NativeOsFamily::Unknown,
            },
            id: value.id,
            pretty_name: value.pretty_name,
            has_ss: value.has_ss,
            has_procps_top: value.has_procps_top,
            has_gnu_coreutils: value.has_gnu_coreutils,
        }
    }
}

/// Receives `ConnectStage::as_str()` values while a connection is established.
#[uniffi::export(with_foreign)]
pub trait NativeConnectObserver: Send + Sync {
    fn stage(&self, stage: String);
}

/// Receives keyboard-interactive challenges while a connection authenticates.
///
/// The callback only delivers the challenge; the answers come back through
/// `NativeSshSession::respond_keyboard_interactive`, so the foreign side can
/// show a dialog without the bridge needing an async foreign trait.
#[uniffi::export(with_foreign)]
pub trait NativeKeyboardInteractiveObserver: Send + Sync {
    fn challenge(
        &self,
        name: String,
        instructions: String,
        prompts: Vec<NativeKeyboardInteractivePrompt>,
    );
}

#[derive(uniffi::Enum)]
pub enum NativeConnectResult {
    Connected,
    UnknownHost {
        fingerprint: String,
    },
    /// The server presented a key that differs from the saved one; trusting it
    /// replaces the saved entry.
    HostKeyChanged {
        fingerprint: String,
        expected_fingerprint: String,
    },
}

/// Everything one remote command produced, including the stderr and exit code
/// that `execute_command` discards.
#[derive(uniffi::Record)]
pub struct NativeExecOutput {
    pub stdout: String,
    pub stderr: String,
    pub exit_code: Option<u32>,
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum NativeSshError {
    #[error("{message}")]
    Failed { message: String },
    #[error("The terminal session has closed.")]
    Closed,
}

impl NativeSshError {
    pub(crate) fn failed(message: impl ToString) -> Self {
        Self::Failed {
            message: message.to_string(),
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HostKey {
    host: String,
    port: u16,
    fingerprint: String,
    key_type: String,
    key_data: String,
    /// Present only when the server's key differs from the saved one.
    #[serde(default)]
    expected_fingerprint: Option<String>,
}

#[derive(Default)]
struct State {
    active: Option<(SshClient, Option<PtySession>)>,
    connecting: bool,
    challenge: Option<HostKey>,
    /// Delivers the answers for the keyboard-interactive challenge the bridge is
    /// currently waiting on, if any.
    keyboard_interactive: Option<mpsc::UnboundedSender<Vec<String>>>,
}

#[derive(uniffi::Object)]
pub struct NativeSshSession {
    path: PathBuf,
    state: Mutex<State>,
    io: TerminalIo,
    /// One entry, keyed by [`OS_CACHE_KEY`]; cleared whenever a new connection
    /// starts, because the same session object can be pointed at another host.
    os_info: OsInfoCache,
    pub(crate) monitor_gpu: tokio::sync::OnceCell<GpuDetectionResult>,
}

#[uniffi::export(async_runtime = "tokio")]
impl NativeSshSession {
    #[uniffi::constructor]
    pub fn new(known_hosts_directory: Option<String>) -> Result<Self, NativeSshError> {
        let directory = match known_hosts_directory {
            Some(path) => PathBuf::from(path),
            None => dirs::data_local_dir()
                .ok_or_else(|| NativeSshError::failed("Application Support is unavailable."))?
                .join("com.spo.skd.native-prototype"),
        };
        let path = directory.join("known_hosts");
        Ok(Self {
            path,
            state: Mutex::new(State::default()),
            io: TerminalIo::default(),
            os_info: OsInfoCache::new(),
            monitor_gpu: tokio::sync::OnceCell::new(),
        })
    }

    pub async fn connect(
        &self,
        request: NativeConnection,
        columns: u32,
        rows: u32,
    ) -> Result<NativeConnectResult, NativeSshError> {
        let password = request.password.clone();
        self.connect_with_observer(
            request,
            columns,
            rows,
            NativeSshOptions {
                timeout_seconds: 20,
                keep_alive_seconds: DEFAULT_KEEPALIVE_INTERVAL_SECS,
                auth_method: NativeAuthMethod::Password { password },
                host_key_verification: true,
            },
            None,
            None,
        )
        .await
    }

    pub async fn connect_with_options(
        &self,
        request: NativeConnection,
        columns: u32,
        rows: u32,
        options: NativeSshOptions,
    ) -> Result<NativeConnectResult, NativeSshError> {
        self.connect_with_observer(request, columns, rows, options, None, None)
            .await
    }

    /// Connects with explicit authentication and host-key settings.
    ///
    /// The observer receives every SSH stage in order: `resolvingDns`,
    /// `establishingTcp`, `sshHandshake`, `verifyingHostKey`, `authenticating`,
    /// then `requestingPty` and `connected` from this bridge.
    ///
    /// `keyboard_interactive` is only consulted for
    /// [`NativeAuthMethod::KeyboardInteractive`]. It receives each challenge and
    /// the answers must arrive through [`Self::respond_keyboard_interactive`].
    pub async fn connect_with_observer(
        &self,
        request: NativeConnection,
        columns: u32,
        rows: u32,
        options: NativeSshOptions,
        observer: Option<Arc<dyn NativeConnectObserver>>,
        keyboard_interactive: Option<Arc<dyn NativeKeyboardInteractiveObserver>>,
    ) -> Result<NativeConnectResult, NativeSshError> {
        self.connect_session(
            request,
            Some((columns, rows)),
            options,
            observer,
            keyboard_interactive,
        )
        .await
    }

    /// Authenticate an SFTP-only tab without requesting a PTY or starting a shell.
    pub async fn connect_files_with_observer(
        &self,
        request: NativeConnection,
        options: NativeSshOptions,
        observer: Option<Arc<dyn NativeConnectObserver>>,
        keyboard_interactive: Option<Arc<dyn NativeKeyboardInteractiveObserver>>,
    ) -> Result<NativeConnectResult, NativeSshError> {
        self.connect_session(request, None, options, observer, keyboard_interactive)
            .await
    }
}

impl NativeSshSession {
    async fn connect_session(
        &self,
        request: NativeConnection,
        terminal_size: Option<(u32, u32)>,
        options: NativeSshOptions,
        observer: Option<Arc<dyn NativeConnectObserver>>,
        keyboard_interactive: Option<Arc<dyn NativeKeyboardInteractiveObserver>>,
    ) -> Result<NativeConnectResult, NativeSshError> {
        if request.host.is_empty()
            || request
                .host
                .contains(|c: char| c.is_whitespace() || c.is_control() || c == ',')
            || request.port == 0
            || request.username.is_empty()
        {
            return Err(NativeSshError::failed("Enter a host, port and username."));
        }
        {
            let mut state = self.state.lock().unwrap();
            if self.io.closed.is_cancelled() {
                return Err(NativeSshError::Closed);
            }
            if state.connecting || state.active.is_some() {
                return Err(NativeSshError::failed("A connection already exists."));
            }
            state.connecting = true;
            state.challenge = None;
        }
        self.os_info.remove(OS_CACHE_KEY).await;
        let NativeSshOptions {
            timeout_seconds,
            keep_alive_seconds,
            auth_method,
            host_key_verification,
        } = options;
        // The shared client reports every stage up to and including
        // `authenticating`; this bridge adds `requestingPty` and `connected`.
        let stage_reporter: StageReporter = {
            let observer = observer.clone();
            Arc::new(move |stage: ConnectStage| {
                if let Some(observer) = &observer {
                    observer.stage(stage.as_str().to_string());
                }
            })
        };
        let (answers, pending_answers) = mpsc::unbounded_channel::<Vec<String>>();
        if matches!(auth_method, NativeAuthMethod::KeyboardInteractive) {
            self.state.lock().unwrap().keyboard_interactive = Some(answers);
        }
        let pending_answers = Arc::new(AsyncMutex::new(pending_answers));
        let responder: Option<KeyboardInteractiveResponder> =
            keyboard_interactive.map(|observer| {
                let pending_answers = pending_answers.clone();
                let responder: KeyboardInteractiveResponder =
                    Arc::new(move |challenge: KeyboardInteractiveChallenge| {
                        let observer = observer.clone();
                        let pending_answers = pending_answers.clone();
                        Box::pin(async move {
                            observer.challenge(
                                challenge.name,
                                challenge.instructions,
                                challenge
                                    .prompts
                                    .into_iter()
                                    .map(|prompt| NativeKeyboardInteractivePrompt {
                                        prompt: prompt.prompt,
                                        echo: prompt.echo,
                                    })
                                    .collect(),
                            );
                            pending_answers.lock().await.recv().await.ok_or_else(|| {
                                anyhow::anyhow!("The keyboard-interactive prompt was cancelled.")
                            })
                        })
                    });
                responder
            });
        let mut client = Some(SshClient::new());
        let attempt = async {
            // Key material is resolved first so unusable keys fail before any
            // network I/O and travel through `connect_error` as a normal failure.
            let auth_method = resolve_auth_method(auth_method)?;
            let config = SshConfig {
                host: request.host,
                port: request.port,
                username: request.username,
                auth_method,
                host_key_verification,
                keepalive_interval_secs: keep_alive_seconds.clamp(30, 300),
            };
            let Some(client) = client.as_mut() else {
                return Err(anyhow::anyhow!("The connection was already closed."));
            };
            client
                .connect_native(&config, self.path.clone(), stage_reporter, responder)
                .await?;
            if let Some((columns, rows)) = terminal_size {
                report_stage(&observer, ConnectStage::RequestingPty);
                return client
                    .open_pty(columns.max(1), rows.max(1), true)
                    .await
                    .map(Some);
            }
            Ok(None)
        };
        let result = tokio::select! {
            biased;
            _ = self.io.closed.cancelled() => Err(NativeSshError::Closed.into()),
            result = tokio::time::timeout(Duration::from_secs(timeout_seconds.clamp(5, 120)), attempt) => {
                match result {
                    Ok(result) => result,
                    Err(_) => Err(anyhow::anyhow!("The connection timed out.")),
                }
            }
        };
        // `None` means the session is live and owns the client.
        let outcome = {
            let mut state = self.state.lock().unwrap();
            state.connecting = false;
            state.keyboard_interactive = None;
            if self.io.closed.is_cancelled() {
                if let Ok(Some(pty)) = result {
                    pty.cancel.cancel();
                }
                Some(Err(NativeSshError::Closed))
            } else {
                match result {
                    Ok(pty) => match client.take() {
                        Some(client) => {
                            state.active = Some((client, pty));
                            None
                        }
                        None => {
                            if let Some(pty) = pty {
                                pty.cancel.cancel();
                            }
                            Some(Err(NativeSshError::failed(
                                "The connection was already closed.",
                            )))
                        }
                    },
                    Err(error) => Some(connect_error(&mut state, error)),
                }
            }
        };
        match outcome {
            None => {
                report_stage(&observer, ConnectStage::Connected);
                Ok(NativeConnectResult::Connected)
            }
            Some(outcome) => {
                if let Some(mut client) = client {
                    let _ = client.disconnect().await;
                }
                outcome
            }
        }
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl NativeSshSession {
    pub async fn trust_host(&self) -> Result<(), NativeSshError> {
        let mut state = self.state.lock().unwrap();
        if self.io.closed.is_cancelled() {
            return Err(NativeSshError::Closed);
        }
        let key = state
            .challenge
            .take()
            .ok_or_else(|| NativeSshError::failed("There is no pending host key."))?;
        let stored = if key.expected_fingerprint.is_some() {
            replace_host_key(
                &self.path,
                &key.host,
                key.port,
                &key.key_type,
                &key.key_data,
            )
        } else {
            trust_new_host_key(
                &self.path,
                &key.host,
                key.port,
                &key.key_type,
                &key.key_data,
            )
        };
        stored.map_err(NativeSshError::failed)
    }

    /// Answers the keyboard-interactive challenge the bridge is waiting on.
    /// Every challenge accepts exactly one response, so a second call fails.
    pub fn respond_keyboard_interactive(
        &self,
        responses: Vec<String>,
    ) -> Result<(), NativeSshError> {
        let sender = self
            .state
            .lock()
            .unwrap()
            .keyboard_interactive
            .take()
            .ok_or_else(|| {
                NativeSshError::failed("There is no pending keyboard-interactive prompt.")
            })?;
        sender.send(responses).map_err(|_| {
            NativeSshError::failed("The connection is no longer waiting for a response.")
        })
    }

    /// Runs one command on the session's existing connection and returns
    /// everything it produced. The timeout keeps a command that never exits from
    /// pinning the caller.
    pub async fn exec(
        &self,
        command: String,
        timeout_seconds: u64,
    ) -> Result<NativeExecOutput, NativeSshError> {
        let handle = self
            .session_handle()
            .ok_or_else(|| NativeSshError::failed("The SSH session is not connected."))?;
        let output = crate::ssh::exec_capture(
            &handle,
            &command,
            Duration::from_secs(timeout_seconds.clamp(1, 600)),
        )
        .await
        .map_err(NativeSshError::failed)?;
        Ok(NativeExecOutput {
            stdout: output.stdout,
            stderr: output.stderr,
            exit_code: output.exit_code,
        })
    }

    /// Opens an SFTP subsystem channel on this session's connection, so file
    /// operations reuse the terminal's authentication.
    pub async fn sftp(&self) -> Result<Arc<crate::native::sftp::NativeSftp>, NativeSshError> {
        crate::native::sftp::NativeSftp::attach(self).await
    }

    /// Returns nil only after queued output is drained or the caller closes the session.
    pub async fn read(&self) -> Option<Vec<u8>> {
        let receiver = self
            .state
            .lock()
            .unwrap()
            .active
            .as_ref()?
            .1
            .as_ref()?
            .output_rx
            .clone();
        self.io.read(&receiver).await
    }

    pub async fn write(&self, bytes: Vec<u8>) -> Result<(), NativeSshError> {
        let sender = self
            .state
            .lock()
            .unwrap()
            .active
            .as_ref()
            .ok_or(NativeSshError::Closed)?
            .1
            .as_ref()
            .ok_or(NativeSshError::Closed)?
            .input_tx
            .clone();
        self.io.write(&sender, bytes).await
    }

    pub async fn resize(&self, columns: u32, rows: u32) -> Result<(), NativeSshError> {
        let sender = self
            .state
            .lock()
            .unwrap()
            .active
            .as_ref()
            .ok_or(NativeSshError::Closed)?
            .1
            .as_ref()
            .ok_or(NativeSshError::Closed)?
            .resize_tx
            .clone();
        self.io.resize(&sender, columns, rows).await
    }

    /// Detects the remote OS once per connection and caches the result.
    pub async fn host_info(&self) -> Result<NativeOsInfo, NativeSshError> {
        let client = self
            .client()
            .ok_or_else(|| NativeSshError::failed("The SSH session is not connected."))?;
        Ok(self.cached_os_info(&client).await.into())
    }

    pub async fn close(&self) {
        self.os_info.remove(OS_CACHE_KEY).await;
        self.io.closed.cancel();
        let active = self.state.lock().unwrap().active.take();
        if let Some((mut client, pty)) = active {
            if let Some(pty) = &pty {
                pty.cancel.cancel();
            }
            drop(pty);
            let _ = tokio::time::timeout(Duration::from_secs(2), client.disconnect()).await;
        }
    }
}

impl Drop for NativeSshSession {
    fn drop(&mut self) {
        self.io.closed.cancel();
        if let Some((_, Some(pty))) = self.state.get_mut().unwrap().active.take() {
            pty.cancel.cancel();
        }
    }
}

impl NativeSshSession {
    pub(crate) async fn cached_os_info(&self, client: &SshClient) -> OsInfo {
        self.os_info
            .get_or_init(OS_CACHE_KEY, || os_detect::detect_os(client))
            .await
    }

    /// A handle to the live connection, cloned out so callers can await without
    /// holding the state lock.
    pub(crate) fn client(&self) -> Option<SshClient> {
        self.state
            .lock()
            .unwrap()
            .active
            .as_ref()
            .map(|(client, _)| client.clone())
    }

    /// The live SSH handle, so the transfer queue and port forwarding multiplex
    /// over the same authenticated connection as the terminal.
    pub(crate) fn session_handle(&self) -> Option<Arc<russh::client::Handle<crate::ssh::Client>>> {
        self.state
            .lock()
            .unwrap()
            .active
            .as_ref()
            .and_then(|(client, _)| client.session_handle())
    }
}

#[derive(uniffi::Object)]
pub struct NativeLocalSession {
    pty: PtySession,
    io: TerminalIo,
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn start_native_local_session(
    columns: u32,
    rows: u32,
    initial_directory: Option<String>,
) -> Result<Arc<NativeLocalSession>, NativeSshError> {
    let (columns, rows) = local_grid(columns, rows);
    let directory = initial_directory.as_deref().map(std::path::Path::new);
    let pty = crate::local_shell::create_local_pty_session(columns, rows, directory)
        .map_err(NativeSshError::failed)?;
    Ok(Arc::new(NativeLocalSession {
        pty,
        io: TerminalIo::default(),
    }))
}

#[uniffi::export(async_runtime = "tokio")]
impl NativeLocalSession {
    pub async fn read(&self) -> Option<Vec<u8>> {
        self.io.read(&self.pty.output_rx).await
    }

    pub async fn write(&self, bytes: Vec<u8>) -> Result<(), NativeSshError> {
        self.io.write(&self.pty.input_tx, bytes).await
    }

    pub async fn resize(&self, columns: u32, rows: u32) -> Result<(), NativeSshError> {
        let (columns, rows) = local_grid(columns, rows);
        self.io.resize(&self.pty.resize_tx, columns, rows).await
    }

    pub fn close(&self) {
        self.io.closed.cancel();
        self.pty.cancel.cancel();
    }
}

impl Drop for NativeLocalSession {
    fn drop(&mut self) {
        self.close();
    }
}

fn local_grid(columns: u32, rows: u32) -> (u32, u32) {
    let maximum = u32::from(u16::MAX);
    (columns.clamp(1, maximum), rows.clamp(1, maximum))
}

#[derive(Default)]
struct TerminalIo {
    closed: CancellationToken,
    pending_output: AsyncMutex<Vec<u8>>,
}

impl TerminalIo {
    async fn read(&self, receiver: &AsyncMutex<mpsc::Receiver<Vec<u8>>>) -> Option<Vec<u8>> {
        let mut pending = self.pending_output.lock().await;
        if self.closed.is_cancelled() {
            return None;
        }
        let mut receiver = receiver.lock().await;
        let mut bytes = std::mem::take(&mut *pending);
        if bytes.is_empty() {
            bytes = tokio::select! {
                biased;
                _ = self.closed.cancelled() => return None,
                bytes = receiver.recv() => bytes?,
            };
        }
        while bytes.len() < CHUNK_BYTES {
            match receiver.try_recv() {
                Ok(chunk) => bytes.extend(chunk),
                Err(_) => break,
            }
        }
        if bytes.len() > CHUNK_BYTES {
            *pending = bytes.split_off(CHUNK_BYTES);
        }
        Some(bytes)
    }

    async fn write(
        &self,
        sender: &mpsc::Sender<Vec<u8>>,
        bytes: Vec<u8>,
    ) -> Result<(), NativeSshError> {
        for chunk in bytes.chunks(CHUNK_BYTES) {
            tokio::select! {
                biased;
                _ = self.closed.cancelled() => return Err(NativeSshError::Closed),
                result = sender.send(chunk.to_vec()) => result.map_err(|_| NativeSshError::Closed)?,
            }
        }
        Ok(())
    }

    async fn resize(
        &self,
        sender: &mpsc::Sender<(u32, u32)>,
        columns: u32,
        rows: u32,
    ) -> Result<(), NativeSshError> {
        tokio::select! {
            biased;
            _ = self.closed.cancelled() => Err(NativeSshError::Closed),
            result = sender.send((columns.max(1), rows.max(1))) => result.map_err(|_| NativeSshError::Closed),
        }
    }
}

/// Maps the dialog's authentication choice onto the shared SSH client's
/// [`AuthMethod`].
///
/// Key material is read and decoded here, before any network I/O, so an
/// unreadable path or a malformed key surfaces through `connect_error` as a
/// normal [`NativeSshError::Failed`] instead of failing halfway through a
/// connection.
fn resolve_auth_method(method: NativeAuthMethod) -> Result<AuthMethod, anyhow::Error> {
    match method {
        NativeAuthMethod::Password { password } => Ok(AuthMethod::Password { password }),
        NativeAuthMethod::PublicKeyFile { path, passphrase } => {
            let key_content = read_private_key_file(&expand_tilde(&path))?;
            load_private_key_from_content(&key_content, passphrase.as_deref())?;
            Ok(AuthMethod::PublicKey {
                key_content,
                passphrase,
            })
        }
        NativeAuthMethod::PublicKeyContent {
            content,
            passphrase,
        } => {
            load_private_key_from_content(&content, passphrase.as_deref())?;
            Ok(AuthMethod::PublicKey {
                key_content: content,
                passphrase,
            })
        }
        NativeAuthMethod::KeyboardInteractive => Ok(AuthMethod::KeyboardInteractive),
    }
}

/// Forwards a stage to the optional observer, if the caller supplied one.
fn report_stage(observer: &Option<Arc<dyn NativeConnectObserver>>, stage: ConnectStage) {
    if let Some(observer) = observer {
        observer.stage(stage.as_str().to_string());
    }
}

fn connect_error(
    state: &mut State,
    error: anyhow::Error,
) -> Result<NativeConnectResult, NativeSshError> {
    let message = diagnostic_from_anyhow(&error)
        .map(|diagnostic| diagnostic.message.clone())
        .unwrap_or_else(|| error.to_string());
    if let Some((_, json)) = message.split_once(UNKNOWN_HOST_KEY_PREFIX) {
        let key: HostKey = serde_json::from_str(json).map_err(NativeSshError::failed)?;
        let fingerprint = key.fingerprint.clone();
        state.challenge = Some(key);
        return Ok(NativeConnectResult::UnknownHost { fingerprint });
    }
    if let Some((_, json)) = message.split_once(HOST_KEY_MISMATCH_PREFIX) {
        let key: HostKey = serde_json::from_str(json).map_err(NativeSshError::failed)?;
        let fingerprint = key.fingerprint.clone();
        let expected_fingerprint = key
            .expected_fingerprint
            .clone()
            .unwrap_or_else(|| "unknown".to_string());
        state.challenge = Some(key);
        return Ok(NativeConnectResult::HostKeyChanged {
            fingerprint,
            expected_fingerprint,
        });
    }
    Err(NativeSshError::failed(message))
}

/// Failure surface for the credential-store and font exports below.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum NativeSupportError {
    #[error("{message}")]
    Failed { message: String },
}

impl NativeSupportError {
    fn failed(message: impl ToString) -> Self {
        Self::Failed {
            message: message.to_string(),
        }
    }
}

fn support<T>(result: Result<T, String>) -> Result<T, NativeSupportError> {
    result.map_err(NativeSupportError::failed)
}

/// Stores a secret for a connection in the shared macOS Keychain (service
/// `com.spo.skd`, account `connection/{id}/{kind}`) used by both app releases.
#[uniffi::export]
pub fn native_store_connection_secret(
    connection_id: String,
    secret_type: String,
    secret: String,
) -> Result<(), NativeSupportError> {
    support(crate::credential_store::store_connection_secret(
        &connection_id,
        &secret_type,
        &secret,
    ))
}

/// Reads a stored connection secret, or `None` when no entry exists.
#[uniffi::export]
pub fn native_get_connection_secret(
    connection_id: String,
    secret_type: String,
) -> Result<Option<String>, NativeSupportError> {
    support(crate::credential_store::get_connection_secret(
        &connection_id,
        &secret_type,
    ))
}

/// Deletes a single stored connection secret; missing entries are not an error.
#[uniffi::export]
pub fn native_delete_connection_secret(
    connection_id: String,
    secret_type: String,
) -> Result<(), NativeSupportError> {
    support(crate::credential_store::delete_connection_secret(
        &connection_id,
        &secret_type,
    ))
}

/// Deletes every stored secret belonging to a connection.
#[uniffi::export]
pub fn native_delete_connection_secrets(connection_id: String) -> Result<(), NativeSupportError> {
    support(crate::credential_store::delete_connection_secrets(
        &connection_id,
    ))
}

/// Lists the installed monospace font families.
///
/// This calls AppKit directly and therefore **must be invoked on the macOS main
/// thread**. It is deliberately synchronous: it spawns no thread and uses no
/// async runtime, so the caller stays responsible for the main-thread hop.
#[uniffi::export]
pub fn native_monospace_families() -> Result<Vec<String>, NativeSupportError> {
    support(crate::installed_fonts::monospace_families())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ssh::key_loader::normalise_key_content;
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

        async fn auth_password(
            &mut self,
            _user: &str,
            _password: &str,
        ) -> Result<Auth, Self::Error> {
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
}
