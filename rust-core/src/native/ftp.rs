use crate::connection_diagnostics::ConnectStage;
use crate::ftp_client::{FtpClient, FtpConfig};
use crate::native::sftp::NativeFileEntry;
use crate::native_ssh::{NativeConnectObserver, NativeSshError};
use std::sync::Arc;
use tokio::sync::Mutex as AsyncMutex;

#[derive(uniffi::Record)]
pub struct NativeFtpConfig {
    pub host: String,
    pub port: u16,
    pub username: String,
    pub password: String,
    pub ftps_enabled: bool,
    pub anonymous: bool,
    /// Verify the FTPS certificate. Leave it on unless the host is one you
    /// control and cannot present a valid chain.
    pub tls_verify: bool,
}

/// An FTP/FTPS connection.
///
/// FTP is a single command stream, so every call serialises on the object's own
/// async mutex rather than a shared map lock; holding a lock across an await on
/// a shared map would block unrelated connections.
#[derive(uniffi::Object)]
pub struct NativeFtp {
    client: AsyncMutex<FtpClient>,
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn native_ftp_connect(
    config: NativeFtpConfig,
    observer: Option<Arc<dyn NativeConnectObserver>>,
) -> Result<Arc<NativeFtp>, NativeSshError> {
    let on_stage = move |stage: ConnectStage| {
        if let Some(observer) = &observer {
            observer.stage(stage.as_str().to_string());
        }
    };
    let client = FtpClient::connect_with_progress(
        &FtpConfig {
            host: config.host,
            port: config.port,
            username: config.username,
            password: config.password,
            ftps_enabled: config.ftps_enabled,
            anonymous: config.anonymous,
            tls_verify: config.tls_verify,
        },
        on_stage,
    )
    .await
    .map_err(NativeSshError::failed)?;

    Ok(Arc::new(NativeFtp {
        client: AsyncMutex::new(client),
    }))
}

#[uniffi::export(async_runtime = "tokio")]
impl NativeFtp {
    pub async fn disconnect(&self) -> Result<(), NativeSshError> {
        self.client
            .lock()
            .await
            .disconnect()
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn list_dir(&self, path: String) -> Result<Vec<NativeFileEntry>, NativeSshError> {
        self.client
            .lock()
            .await
            .list_dir(&path)
            .await
            .map(|entries| entries.into_iter().map(Into::into).collect())
            .map_err(NativeSshError::failed)
    }

    pub async fn download_file(
        &self,
        remote_path: String,
        local_path: String,
    ) -> Result<u64, NativeSshError> {
        self.client
            .lock()
            .await
            .download_file(&remote_path, &local_path)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn upload_file(
        &self,
        local_path: String,
        remote_path: String,
    ) -> Result<u64, NativeSshError> {
        self.client
            .lock()
            .await
            .upload_file(&local_path, &remote_path)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn create_dir(&self, path: String) -> Result<(), NativeSshError> {
        self.client
            .lock()
            .await
            .create_dir(&path)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn rename(&self, old_path: String, new_path: String) -> Result<(), NativeSshError> {
        self.client
            .lock()
            .await
            .rename(&old_path, &new_path)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn delete_file(&self, path: String) -> Result<(), NativeSshError> {
        self.client
            .lock()
            .await
            .delete_file(&path)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn delete_dir(&self, path: String) -> Result<(), NativeSshError> {
        self.client
            .lock()
            .await
            .delete_dir(&path)
            .await
            .map_err(NativeSshError::failed)
    }
}
