use crate::native_ssh::{NativeSshError, NativeSshSession};
use crate::port_forward::{LocalForwardConfig, LocalForwardInfo, PortForwardManager};
use std::sync::Arc;

#[derive(uniffi::Record)]
pub struct NativeLocalForwardConfig {
    pub bookmark_id: Option<String>,
    pub name: Option<String>,
    pub local_bind_host: String,
    pub local_port: u16,
    pub remote_host: String,
    pub remote_port: u16,
}

#[derive(uniffi::Record)]
pub struct NativeLocalForwardInfo {
    pub id: String,
    pub connection_id: String,
    pub bookmark_id: Option<String>,
    pub name: Option<String>,
    pub local_bind_host: String,
    pub local_port: u16,
    pub remote_host: String,
    pub remote_port: u16,
    pub local_status: String,
    pub target_status: String,
    pub last_error: Option<String>,
    pub last_checked_at: Option<u64>,
}

impl From<NativeLocalForwardConfig> for LocalForwardConfig {
    fn from(value: NativeLocalForwardConfig) -> Self {
        Self {
            bookmark_id: value.bookmark_id,
            name: value.name,
            local_bind_host: value.local_bind_host,
            local_port: value.local_port,
            remote_host: value.remote_host,
            remote_port: value.remote_port,
        }
    }
}

impl From<LocalForwardInfo> for NativeLocalForwardInfo {
    fn from(value: LocalForwardInfo) -> Self {
        Self {
            id: value.id,
            connection_id: value.connection_id,
            bookmark_id: value.bookmark_id,
            name: value.name,
            local_bind_host: value.local_bind_host,
            local_port: value.local_port,
            remote_host: value.remote_host,
            remote_port: value.remote_port,
            local_status: value.local_status,
            target_status: value.target_status,
            last_error: value.last_error,
            last_checked_at: value.last_checked_at,
        }
    }
}

/// Local port forwards keyed by the caller's connection id. One instance is
/// enough for the whole app, but unlike the transfer queue it holds no global
/// state, so the caller owns its lifetime.
#[derive(uniffi::Object)]
pub struct NativePortForwards {
    inner: PortForwardManager,
}

#[uniffi::export(async_runtime = "tokio")]
impl NativePortForwards {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self {
            inner: PortForwardManager::new(),
        }
    }

    /// Opens the forward over the session's existing SSH handle. The returned
    /// info already reflects the reachability probe `start_local` runs.
    pub async fn start(
        &self,
        session: Arc<NativeSshSession>,
        connection_id: String,
        config: NativeLocalForwardConfig,
    ) -> Result<NativeLocalForwardInfo, NativeSshError> {
        let handle = session
            .session_handle()
            .ok_or_else(|| NativeSshError::failed("The SSH session is not connected."))?;
        self.inner
            .start_local(connection_id, handle, config.into())
            .await
            .map(Into::into)
            .map_err(NativeSshError::failed)
    }

    pub async fn stop(
        &self,
        connection_id: String,
        forward_id: String,
    ) -> Result<(), NativeSshError> {
        self.inner
            .stop(&connection_id, &forward_id)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn stop_all(&self, connection_id: String) {
        self.inner.stop_all_for_connection(&connection_id).await;
    }

    pub async fn list(&self, connection_id: String) -> Vec<NativeLocalForwardInfo> {
        self.inner
            .list(&connection_id)
            .await
            .into_iter()
            .map(Into::into)
            .collect()
    }

    pub async fn test(
        &self,
        connection_id: String,
        forward_id: String,
    ) -> Result<NativeLocalForwardInfo, NativeSshError> {
        self.inner
            .test(&connection_id, &forward_id)
            .await
            .map(Into::into)
            .map_err(NativeSshError::failed)
    }
}
