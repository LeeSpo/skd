mod auth;
mod support;
mod terminal_io;
mod types;

#[cfg(test)]
mod tests;

use crate::connection_diagnostics::{ConnectStage, DEFAULT_KEEPALIVE_INTERVAL_SECS};
use crate::known_hosts::{replace_host_key, trust_new_host_key};
use crate::monitoring::GpuDetectionResult;
use crate::os_detect::{self, OsInfo, OsInfoCache};
use crate::pty_session::PtySession;
use crate::ssh::{
    KeyboardInteractiveChallenge, KeyboardInteractiveResponder, SshClient, SshConfig, StageReporter,
};
use serde::Deserialize;
use std::{
    path::PathBuf,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::sync::{mpsc, Mutex as AsyncMutex};

use auth::{connect_error, report_stage, resolve_auth_method};
use terminal_io::TerminalIo;

pub use types::{
    NativeAuthMethod, NativeConnectObserver, NativeConnectResult, NativeConnection,
    NativeExecOutput, NativeKeyboardInteractiveObserver, NativeKeyboardInteractivePrompt,
    NativeOsInfo, NativeSshError, NativeSshOptions,
};

const CHUNK_BYTES: usize = 64 * 1024;
const OS_CACHE_KEY: &str = "native-session";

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
