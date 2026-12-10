use crate::connection_diagnostics::{diagnostic_from_anyhow, DEFAULT_KEEPALIVE_INTERVAL_SECS};
use crate::known_hosts::{trust_new_host_key, HOST_KEY_MISMATCH_PREFIX, UNKNOWN_HOST_KEY_PREFIX};
use crate::pty_session::PtySession;
use crate::ssh::{AuthMethod, SshClient, SshConfig};
use serde::Deserialize;
use std::{path::PathBuf, sync::Mutex, time::Duration};
use tokio::sync::Mutex as AsyncMutex;
use tokio_util::sync::CancellationToken;

const CHUNK_BYTES: usize = 64 * 1024;

#[derive(uniffi::Record)]
pub struct NativeConnection {
    pub host: String,
    pub port: u16,
    pub username: String,
    pub password: String,
}

#[derive(uniffi::Enum)]
pub enum NativeConnectResult {
    Connected,
    UnknownHost { fingerprint: String },
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum NativeSshError {
    #[error("{message}")]
    Failed { message: String },
    #[error("The SSH session has closed.")]
    Closed,
}

impl NativeSshError {
    fn failed(message: impl ToString) -> Self {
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
}

#[derive(Default)]
struct State {
    active: Option<(SshClient, PtySession)>,
    connecting: bool,
    challenge: Option<HostKey>,
}

#[derive(uniffi::Object)]
pub struct NativeSshSession {
    path: PathBuf,
    closed: CancellationToken,
    state: Mutex<State>,
    pending_output: AsyncMutex<Vec<u8>>,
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
            closed: CancellationToken::new(),
            state: Mutex::new(State::default()),
            pending_output: AsyncMutex::new(Vec::new()),
        })
    }

    pub async fn connect(
        &self,
        request: NativeConnection,
        columns: u32,
        rows: u32,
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
            if self.closed.is_cancelled() {
                return Err(NativeSshError::Closed);
            }
            if state.connecting || state.active.is_some() {
                return Err(NativeSshError::failed("A connection already exists."));
            }
            state.connecting = true;
            state.challenge = None;
        }
        let config = SshConfig {
            host: request.host,
            port: request.port,
            username: request.username,
            auth_method: AuthMethod::Password {
                password: request.password,
            },
            host_key_verification: true,
            keepalive_interval_secs: DEFAULT_KEEPALIVE_INTERVAL_SECS,
        };
        let mut client = SshClient::new();
        let attempt = async {
            client.connect_native(&config, self.path.clone()).await?;
            client.open_pty(columns.max(1), rows.max(1), false).await
        };
        let result = tokio::select! {
            biased;
            _ = self.closed.cancelled() => Err(NativeSshError::Closed.into()),
            result = tokio::time::timeout(Duration::from_secs(20), attempt) => {
                match result {
                    Ok(result) => result,
                    Err(_) => Err(anyhow::anyhow!("The connection timed out.")),
                }
            }
        };
        let outcome = {
            let mut state = self.state.lock().unwrap();
            state.connecting = false;
            if self.closed.is_cancelled() {
                if let Ok(pty) = result {
                    pty.cancel.cancel();
                }
                Err(NativeSshError::Closed)
            } else {
                match result {
                    Ok(pty) => {
                        state.active = Some((client, pty));
                        return Ok(NativeConnectResult::Connected);
                    }
                    Err(error) => connect_error(&mut state, error),
                }
            }
        };
        let _ = client.disconnect().await;
        outcome
    }

    pub async fn trust_host(&self) -> Result<(), NativeSshError> {
        let mut state = self.state.lock().unwrap();
        if self.closed.is_cancelled() {
            return Err(NativeSshError::Closed);
        }
        let key = state
            .challenge
            .take()
            .ok_or_else(|| NativeSshError::failed("There is no pending host key."))?;
        trust_new_host_key(
            &self.path,
            &key.host,
            key.port,
            &key.key_type,
            &key.key_data,
        )
        .map_err(NativeSshError::failed)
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
            .output_rx
            .clone();
        let mut pending = self.pending_output.lock().await;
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

    pub async fn write(&self, bytes: Vec<u8>) -> Result<(), NativeSshError> {
        let sender = self
            .state
            .lock()
            .unwrap()
            .active
            .as_ref()
            .ok_or(NativeSshError::Closed)?
            .1
            .input_tx
            .clone();
        for chunk in bytes.chunks(CHUNK_BYTES) {
            tokio::select! {
                biased;
                _ = self.closed.cancelled() => return Err(NativeSshError::Closed),
                result = sender.send(chunk.to_vec()) => result.map_err(|_| NativeSshError::Closed)?,
            }
        }
        Ok(())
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
            .resize_tx
            .clone();
        tokio::select! {
            biased;
            _ = self.closed.cancelled() => Err(NativeSshError::Closed),
            result = sender.send((columns.max(1), rows.max(1))) => result.map_err(|_| NativeSshError::Closed),
        }
    }

    pub async fn close(&self) {
        self.closed.cancel();
        let active = self.state.lock().unwrap().active.take();
        if let Some((mut client, pty)) = active {
            pty.cancel.cancel();
            drop(pty);
            let _ = tokio::time::timeout(Duration::from_secs(2), client.disconnect()).await;
        }
    }
}

impl Drop for NativeSshSession {
    fn drop(&mut self) {
        self.closed.cancel();
        if let Some((_, pty)) = self.state.get_mut().unwrap().active.take() {
            pty.cancel.cancel();
        }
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
    if message.contains(HOST_KEY_MISMATCH_PREFIX) {
        return Err(NativeSshError::failed(
            "The SSH host key has changed. Connection refused.",
        ));
    }
    Err(NativeSshError::failed(message))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use tokio::io::AsyncReadExt;
    use tokio::net::TcpListener;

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
}
