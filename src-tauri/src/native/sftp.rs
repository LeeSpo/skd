use crate::native_ssh::{NativeSshError, NativeSshSession};
use crate::sftp_client::{FileEntry, FileEntryType, RecursiveEntry, StandaloneSftpClient};
use std::sync::Arc;

#[derive(uniffi::Record)]
pub struct NativeFileEntry {
    pub name: String,
    pub size: u64,
    pub modified: Option<String>,
    pub modified_unix: Option<i64>,
    pub permissions: Option<String>,
    pub is_dir: bool,
    pub is_symlink: bool,
}

#[derive(uniffi::Record)]
pub struct NativeEditorFile {
    pub path: String,
    pub data: Vec<u8>,
}

#[derive(uniffi::Record)]
pub struct NativeRecursiveEntry {
    pub relative_path: String,
    pub size: u64,
    pub mtime_unix: Option<i64>,
    pub is_dir: bool,
}

impl From<FileEntry> for NativeFileEntry {
    fn from(value: FileEntry) -> Self {
        Self {
            name: value.name,
            size: value.size,
            modified: value.modified,
            modified_unix: value.modified_unix,
            permissions: value.permissions,
            is_dir: matches!(value.file_type, FileEntryType::Directory),
            is_symlink: matches!(value.file_type, FileEntryType::Symlink),
        }
    }
}

impl From<RecursiveEntry> for NativeRecursiveEntry {
    fn from(value: RecursiveEntry) -> Self {
        Self {
            relative_path: value.relative_path,
            size: value.size,
            mtime_unix: value.mtime_unix,
            is_dir: value.is_dir,
        }
    }
}

/// An SFTP subsystem channel on a session's existing SSH connection.
///
/// Every method takes `&self`, because russh multiplexes concurrent SFTP
/// requests over the one channel; no lock is needed. Dropping the object closes
/// only the SFTP channel, never the shared SSH session.
#[derive(uniffi::Object)]
pub struct NativeSftp {
    inner: StandaloneSftpClient,
}

impl NativeSftp {
    pub(crate) async fn attach(session: &NativeSshSession) -> Result<Arc<Self>, NativeSshError> {
        let handle = session
            .session_handle()
            .ok_or_else(|| NativeSshError::failed("The SSH session is not connected."))?;
        StandaloneSftpClient::attach(handle)
            .await
            .map(|inner| Arc::new(Self { inner }))
            .map_err(NativeSshError::failed)
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl NativeSftp {
    pub async fn home_path(&self) -> Result<String, NativeSshError> {
        self.inner.home_path().await.map_err(NativeSshError::failed)
    }

    pub async fn list_dir(&self, path: String) -> Result<Vec<NativeFileEntry>, NativeSshError> {
        self.inner
            .list_dir(&path)
            .await
            .map(|entries| entries.into_iter().map(Into::into).collect())
            .map_err(NativeSshError::failed)
    }

    pub async fn stat(&self, path: String) -> Result<NativeFileEntry, NativeSshError> {
        self.inner
            .stat(&path)
            .await
            .map(Into::into)
            .map_err(NativeSshError::failed)
    }

    pub async fn lstat(&self, path: String) -> Result<Option<NativeFileEntry>, NativeSshError> {
        self.inner
            .lstat(&path)
            .await
            .map(|entry| entry.map(Into::into))
            .map_err(NativeSshError::failed)
    }

    pub async fn list_recursive(
        &self,
        path: String,
        max_depth: u32,
    ) -> Result<Vec<NativeRecursiveEntry>, NativeSshError> {
        self.inner
            .list_recursive(&path, max_depth as usize)
            .await
            .map(|entries| entries.into_iter().map(Into::into).collect())
            .map_err(NativeSshError::failed)
    }

    pub async fn read_file(&self, path: String) -> Result<Vec<u8>, NativeSshError> {
        self.inner
            .read_file_bytes(&path)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn editor_file(
        &self,
        path: String,
        max_bytes: u64,
    ) -> Result<NativeEditorFile, NativeSshError> {
        let (path, data) = tokio::time::timeout(
            std::time::Duration::from_secs(20),
            self.inner.editor_file(&path, max_bytes),
        )
        .await
        .map_err(|_| NativeSshError::failed("Reading the remote file timed out."))?
        .map_err(NativeSshError::failed)?;
        Ok(NativeEditorFile { path, data })
    }

    pub async fn save_editor_file(
        &self,
        path: String,
        target: String,
        expected: Vec<u8>,
        contents: Vec<u8>,
    ) -> Result<(), NativeSshError> {
        self.inner
            .save_editor_file(&path, &target, &expected, &contents)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn write_file(&self, path: String, data: Vec<u8>) -> Result<u64, NativeSshError> {
        self.inner
            .write_file_bytes(&path, &data)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn create_dir(&self, path: String) -> Result<(), NativeSshError> {
        self.inner
            .create_dir(&path)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn rename(&self, old_path: String, new_path: String) -> Result<(), NativeSshError> {
        self.inner
            .rename(&old_path, &new_path)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn delete_file(&self, path: String) -> Result<(), NativeSshError> {
        self.inner
            .delete_file(&path)
            .await
            .map_err(NativeSshError::failed)
    }

    pub async fn delete_dir(&self, path: String) -> Result<(), NativeSshError> {
        self.inner
            .delete_dir(&path)
            .await
            .map_err(NativeSshError::failed)
    }
}
