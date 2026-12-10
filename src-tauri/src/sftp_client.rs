use anyhow::Result;
use russh::*;

use russh_sftp::client::SftpSession;
use russh_sftp::protocol::FileAttributes;
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::connection_diagnostics::{
    ConnectDiagnosticError, ConnectErrorKind, ConnectStage, DEFAULT_KEEPALIVE_INTERVAL_SECS,
    DEFAULT_TCP_TIMEOUT_SECS,
};
use crate::ssh::{establish_authenticated_session, AuthMethod, SshConfig, SshHandler};

/// Configuration for a standalone SFTP connection (SSH transport, no PTY).
#[derive(Debug, Clone, Deserialize)]
pub struct SftpConfig {
    pub host: String,
    pub port: u16,
    pub username: String,
    pub auth_method: SftpAuthMethod,
    #[serde(default = "default_host_key_verification")]
    pub host_key_verification: bool,
    #[serde(default = "default_tcp_timeout_secs")]
    pub tcp_timeout_secs: u64,
    #[serde(default = "default_keepalive_interval_secs")]
    pub keepalive_interval_secs: u64,
}

fn default_tcp_timeout_secs() -> u64 {
    DEFAULT_TCP_TIMEOUT_SECS
}

fn default_keepalive_interval_secs() -> u64 {
    DEFAULT_KEEPALIVE_INTERVAL_SECS
}

fn default_host_key_verification() -> bool {
    true
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "type")]
pub enum SftpAuthMethod {
    Password {
        password: String,
    },
    PublicKey {
        key_content: String,
        passphrase: Option<String>,
    },
}

/// A single file/directory entry returned from directory listings.
/// Used by both local and remote (SFTP/FTP) file operations.
#[derive(Debug, Clone, Serialize)]
pub struct FileEntry {
    pub name: String,
    pub size: u64,
    pub modified: Option<String>,
    /// `modified` as a Unix timestamp, for callers that compare or sort by time.
    /// FTP listings carry no year, so the parser infers one; it stays `None` when
    /// the listing could not be dated at all.
    pub modified_unix: Option<i64>,
    pub permissions: Option<String>,
    pub file_type: FileEntryType,
}

/// Backward-compatible alias for code that still references RemoteFileEntry.
pub type RemoteFileEntry = FileEntry;

/// One entry of a recursive listing, with its path relative to the walk root.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RecursiveEntry {
    pub relative_path: String,
    pub size: u64,
    pub mtime_unix: Option<i64>,
    pub is_dir: bool,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub enum FileEntryType {
    File,
    Directory,
    Symlink,
}

/// Standalone SFTP client — opens an SSH connection and SFTP subsystem
/// channel without allocating a PTY.
pub struct StandaloneSftpClient {
    session: Option<Arc<client::Handle<SshHandler>>>,
    sftp: Option<SftpSession>,
}

impl StandaloneSftpClient {
    /// Staged SFTP connect (SSH transport stages + SFTP subsystem).
    pub async fn connect_with_progress(
        config: &SftpConfig,
        on_stage: impl Fn(ConnectStage) + Send + Sync + 'static,
    ) -> Result<Self> {
        let ssh_config = SshConfig {
            host: config.host.clone(),
            port: config.port,
            username: config.username.clone(),
            auth_method: match &config.auth_method {
                SftpAuthMethod::Password { password } => AuthMethod::Password {
                    password: password.clone(),
                },
                SftpAuthMethod::PublicKey {
                    key_content,
                    passphrase,
                } => AuthMethod::PublicKey {
                    key_content: key_content.clone(),
                    passphrase: passphrase.clone(),
                },
            },
            host_key_verification: config.host_key_verification,
            keepalive_interval_secs: config.keepalive_interval_secs,
        };

        let on_stage = Arc::new(on_stage);
        let ssh_session = establish_authenticated_session(
            &ssh_config,
            Duration::from_secs(config.tcp_timeout_secs),
            on_stage.clone(),
            None,
        )
        .await?;

        let session = Arc::new(ssh_session);

        // Open an SFTP subsystem channel (no PTY)
        on_stage(ConnectStage::OpeningSftp);
        let sftp_result = async {
            let channel = session.channel_open_session().await?;
            channel.request_subsystem(true, "sftp").await?;
            Ok::<_, anyhow::Error>(SftpSession::new(channel.into_stream()).await?)
        }
        .await;
        let sftp = match sftp_result {
            Ok(sftp) => sftp,
            Err(error) => {
                let _ = session
                    .disconnect(Disconnect::ByApplication, "", "English")
                    .await;
                return Err(ConnectDiagnosticError::new(
                    ConnectErrorKind::Unknown,
                    ConnectStage::OpeningSftp,
                    format!("Failed to initialize SFTP: {error}"),
                )
                .into());
            }
        };

        Ok(Self {
            session: Some(session),
            sftp: Some(sftp),
        })
    }

    pub async fn disconnect(&mut self) -> Result<()> {
        // Drop SFTP session first
        self.sftp.take();
        // Disconnect SSH session
        if let Some(session) = self.session.take() {
            session
                .disconnect(Disconnect::ByApplication, "", "English")
                .await?;
        }
        Ok(())
    }

    pub fn session_handle(&self) -> Option<Arc<client::Handle<SshHandler>>> {
        self.session.clone()
    }

    /// Opens the SFTP subsystem on an already-authenticated SSH handle, with no
    /// authentication and no PTY. One tab can then share a single connection
    /// between its terminal, SFTP, exec and port forwards.
    ///
    /// The result must not call [`Self::disconnect`], which would tear down the
    /// shared SSH session; dropping it closes only the SFTP channel.
    pub async fn attach(session: Arc<client::Handle<SshHandler>>) -> Result<Self> {
        let channel = session.channel_open_session().await?;
        channel.request_subsystem(true, "sftp").await?;
        let sftp = SftpSession::new(channel.into_stream()).await?;
        Ok(Self {
            session: Some(session),
            sftp: Some(sftp),
        })
    }

    pub async fn home_path(&self) -> Result<String> {
        let sftp = self
            .sftp
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("SFTP session not connected"))?;
        Ok(sftp.canonicalize(".").await?)
    }

    /// Metadata for one path, without listing its parent directory.
    pub async fn stat(&self, path: &str) -> Result<FileEntry> {
        let sftp = self
            .sftp
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("SFTP session not connected"))?;
        let attrs = sftp
            .metadata(path)
            .await
            .map_err(|e| anyhow::anyhow!("Failed to stat '{}': {}", path, e))?;
        Ok(Self::entry_from_metadata(path, attrs))
    }

    #[cfg(feature = "native-prototype")]
    pub(crate) async fn lstat(&self, path: &str) -> Result<Option<FileEntry>> {
        use russh_sftp::{client::error::Error, protocol::StatusCode};
        let sftp = self
            .sftp
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("SFTP session not connected"))?;
        match sftp.symlink_metadata(path).await {
            Ok(attrs) => Ok(Some(Self::entry_from_metadata(path, attrs))),
            Err(Error::Status(status)) if status.status_code == StatusCode::NoSuchFile => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    fn entry_from_metadata(path: &str, attrs: FileAttributes) -> FileEntry {
        FileEntry {
            name: path.rsplit('/').next().unwrap_or(path).to_string(),
            size: attrs.size.unwrap_or(0),
            modified: attrs.mtime.map(|t| chrono_from_unix_timestamp(t as u64)),
            modified_unix: attrs.mtime.map(|t| t as i64),
            permissions: attrs.permissions.map(format_permissions),
            file_type: if attrs.is_dir() {
                FileEntryType::Directory
            } else if attrs.is_symlink() {
                FileEntryType::Symlink
            } else {
                FileEntryType::File
            },
        }
    }

    /// Every entry under `path`, breadth-first, with paths relative to `path`.
    /// Direct children are depth 1; nothing deeper than `max_depth` is returned,
    /// so `max_depth` of 0 yields nothing and 1 yields only the children.
    pub async fn list_recursive(
        &self,
        path: &str,
        max_depth: usize,
    ) -> Result<Vec<RecursiveEntry>> {
        let mut results = Vec::new();
        let mut pending: VecDeque<(String, usize)> = VecDeque::from([(path.to_string(), 0)]);
        while let Some((current, depth)) = pending.pop_front() {
            if depth >= max_depth {
                continue;
            }
            for entry in self.list_dir(&current).await? {
                let full_path = if current == "/" {
                    format!("/{}", entry.name)
                } else {
                    format!("{}/{}", current, entry.name)
                };
                let is_dir = matches!(entry.file_type, FileEntryType::Directory);
                results.push(RecursiveEntry {
                    relative_path: full_path
                        .strip_prefix(path)
                        .unwrap_or(&full_path)
                        .trim_start_matches('/')
                        .to_string(),
                    size: entry.size,
                    mtime_unix: entry.modified_unix,
                    is_dir,
                });
                if is_dir {
                    pending.push_back((full_path, depth + 1));
                }
            }
        }
        Ok(results)
    }

    // ===== File Operations =====

    /// List directory contents at `path`.
    pub async fn list_dir(&self, path: &str) -> Result<Vec<RemoteFileEntry>> {
        let sftp = self
            .sftp
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("SFTP session not connected"))?;

        let entries = sftp
            .read_dir(path)
            .await
            .map_err(|e| anyhow::anyhow!("Failed to list directory '{}': {}", path, e))?;

        let mut result = Vec::new();
        for entry in entries {
            let name = entry.file_name();
            // Skip . and .. entries
            if name == "." || name == ".." {
                continue;
            }

            let attrs = entry.metadata();
            let size = attrs.size.unwrap_or(0);
            let modified = attrs.mtime.map(|t| chrono_from_unix_timestamp(t as u64));

            let permissions = attrs.permissions.map(format_permissions);

            let file_type = if attrs.is_dir() {
                FileEntryType::Directory
            } else if attrs.is_symlink() {
                FileEntryType::Symlink
            } else {
                FileEntryType::File
            };

            result.push(RemoteFileEntry {
                name,
                size,
                modified,
                modified_unix: attrs.mtime.map(|t| t as i64),
                permissions,
                file_type,
            });
        }

        // Sort: directories first, then by name
        result.sort_by(|a, b| {
            let a_is_dir = matches!(a.file_type, FileEntryType::Directory);
            let b_is_dir = matches!(b.file_type, FileEntryType::Directory);
            b_is_dir
                .cmp(&a_is_dir)
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
        });

        Ok(result)
    }

    /// Read a remote file into memory.
    pub async fn read_file_bytes(&self, remote_path: &str) -> Result<Vec<u8>> {
        let sftp = self
            .sftp
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("SFTP session not connected"))?;

        let mut remote_file = sftp
            .open(remote_path)
            .await
            .map_err(|e| anyhow::anyhow!("Failed to open remote file '{}': {}", remote_path, e))?;

        let mut buffer = Vec::new();
        let mut temp_buf = vec![0u8; 32768];

        loop {
            let n = remote_file.read(&mut temp_buf).await?;
            if n == 0 {
                break;
            }
            buffer.extend_from_slice(&temp_buf[..n]);
        }

        Ok(buffer)
    }

    /// Write bytes to a remote file (creates or truncates). Returns bytes written.
    pub async fn write_file_bytes(&self, remote_path: &str, data: &[u8]) -> Result<u64> {
        let sftp = self
            .sftp
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("SFTP session not connected"))?;

        let total_bytes = data.len() as u64;

        let mut remote_file = sftp.create(remote_path).await.map_err(|e| {
            anyhow::anyhow!("Failed to create remote file '{}': {}", remote_path, e)
        })?;

        let chunk_size = 32768;
        let mut offset = 0;
        while offset < data.len() {
            let end = std::cmp::min(offset + chunk_size, data.len());
            remote_file.write_all(&data[offset..end]).await?;
            offset = end;
        }
        remote_file.flush().await?;

        Ok(total_bytes)
    }

    #[cfg(feature = "native-prototype")]
    pub(crate) async fn editor_file(
        &self,
        path: &str,
        max_bytes: u64,
    ) -> Result<(String, Vec<u8>)> {
        anyhow::ensure!(max_bytes <= 20 * 1024 * 1024, "Invalid preview limit");
        let sftp = self
            .sftp
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("SFTP session not connected"))?;
        let target = sftp.canonicalize(path).await?;
        let attrs = sftp.metadata(&target).await?;
        anyhow::ensure!(
            attrs.permissions.is_none() || attrs.is_regular(),
            "The remote path is not a regular file"
        );
        anyhow::ensure!(
            attrs.size.unwrap_or(0) <= max_bytes,
            "The file is too large for the editor. Download it to open locally."
        );
        let mut reader = sftp.open(&target).await?.take(max_bytes + 1);
        let mut bytes = Vec::new();
        reader.read_to_end(&mut bytes).await?;
        anyhow::ensure!(
            bytes.len() as u64 <= max_bytes,
            "The file is too large for the editor. Download it to open locally."
        );
        Ok((target, bytes))
    }

    #[cfg(feature = "native-prototype")]
    pub(crate) async fn save_editor_file(
        &self,
        path: &str,
        target: &str,
        expected: &[u8],
        contents: &[u8],
    ) -> Result<()> {
        use russh_sftp::protocol::{FileAttributes, OpenFlags};

        const LIMIT: u64 = 2 * 1024 * 1024;
        anyhow::ensure!(
            contents.len() as u64 <= LIMIT,
            "The edited text exceeds the 2 MiB editor limit"
        );
        let sftp = self
            .sftp
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("SFTP session not connected"))?;
        let handle = self
            .session
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("SSH session not connected"))?;
        let directory = target
            .rsplit_once('/')
            .map(|(parent, _)| parent)
            .ok_or_else(|| anyhow::anyhow!("The server did not return an absolute path"))?;
        anyhow::ensure!(
            target.starts_with('/'),
            "The server did not return an absolute path"
        );
        let mut random = [0; 16];
        getrandom::fill(&mut random).map_err(|error| anyhow::anyhow!("{error}"))?;
        let unique: String = random.iter().map(|byte| format!("{byte:02x}")).collect();
        let staged = format!("{directory}/.skd-edit-{unique}");
        let mut created = false;

        let result = tokio::time::timeout(Duration::from_secs(30), async {
            let (resolved, original) = self.editor_file(path, LIMIT).await?;
            anyhow::ensure!(
                resolved == target && original == expected,
                "The remote file changed since it was opened. Reload it before saving."
            );
            let original_attrs = sftp.metadata(target).await?;
            // Verify that the same user can write the target before staging a
            // replacement using the directory's permissions.
            sftp.open_with_flags(target, OpenFlags::WRITE)
                .await?
                .close()
                .await?;
            let mut file = sftp
                .open_with_flags_and_attributes(
                    &staged,
                    OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::EXCLUDE,
                    FileAttributes {
                        permissions: Some(0o600),
                        ..Default::default()
                    },
                )
                .await?;
            created = true;
            file.write_all(contents).await?;
            file.flush().await?;
            file.close().await?;
            let staged_attrs = sftp.metadata(&staged).await?;
            if staged_attrs.permissions != original_attrs.permissions
                || staged_attrs.uid != original_attrs.uid
                || staged_attrs.gid != original_attrs.gid
            {
                sftp.set_metadata(
                    &staged,
                    FileAttributes {
                        permissions: original_attrs.permissions.map(|mode| mode & 0o7777),
                        uid: original_attrs.uid,
                        gid: original_attrs.gid,
                        ..Default::default()
                    },
                )
                .await?;
            }
            let (resolved, original) = self.editor_file(path, LIMIT).await?;
            anyhow::ensure!(
                resolved == target && original == expected,
                "The remote file changed while saving. Reload it before saving again."
            );
            crate::sftp_transfer::replace_existing(handle, &staged, target).await
        })
        .await;

        if created && !matches!(&result, Ok(Ok(()))) {
            let _ = tokio::time::timeout(Duration::from_secs(2), sftp.remove_file(&staged)).await;
        }
        result.map_err(|_| {
            anyhow::anyhow!(
                "Save timed out. Reload the remote file to check its last saved contents."
            )
        })?
    }

    /// Download a remote file to a local path. Returns bytes downloaded.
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

    /// Upload a local file to a remote path. Returns bytes uploaded.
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

    /// Create a directory on the remote server.
    pub async fn create_dir(&self, path: &str) -> Result<()> {
        let sftp = self
            .sftp
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("SFTP session not connected"))?;

        sftp.create_dir(path)
            .await
            .map_err(|e| anyhow::anyhow!("Failed to create directory '{}': {}", path, e))?;
        Ok(())
    }

    /// Rename a file or directory.
    pub async fn rename(&self, old_path: &str, new_path: &str) -> Result<()> {
        let sftp = self
            .sftp
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("SFTP session not connected"))?;

        sftp.rename(old_path, new_path).await.map_err(|e| {
            anyhow::anyhow!("Failed to rename '{}' to '{}': {}", old_path, new_path, e)
        })?;
        Ok(())
    }

    /// Delete a file on the remote server.
    pub async fn delete_file(&self, path: &str) -> Result<()> {
        let sftp = self
            .sftp
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("SFTP session not connected"))?;

        sftp.remove_file(path)
            .await
            .map_err(|e| anyhow::anyhow!("Failed to delete file '{}': {}", path, e))?;
        Ok(())
    }

    /// Delete a directory on the remote server.
    pub async fn delete_dir(&self, path: &str) -> Result<()> {
        let sftp = self
            .sftp
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("SFTP session not connected"))?;

        sftp.remove_dir(path)
            .await
            .map_err(|e| anyhow::anyhow!("Failed to delete directory '{}': {}", path, e))?;
        Ok(())
    }
}

/// Convert a Unix timestamp (seconds since epoch) to ISO 8601 string.
fn chrono_from_unix_timestamp(secs: u64) -> String {
    use std::time::UNIX_EPOCH;
    let time = UNIX_EPOCH + Duration::from_secs(secs);
    // Format as ISO 8601
    let datetime: std::time::SystemTime = time;
    let since_epoch = datetime.duration_since(UNIX_EPOCH).unwrap_or_default();
    let secs = since_epoch.as_secs();
    // Simple manual formatting: YYYY-MM-DD HH:MM:SS
    let days = secs / 86400;
    let remaining = secs % 86400;
    let hours = remaining / 3600;
    let minutes = (remaining % 3600) / 60;
    let seconds = remaining % 60;

    // Calculate year/month/day from days since epoch (1970-01-01)
    let (year, month, day) = days_to_ymd(days as i64);
    format!(
        "{:04}-{:02}-{:02} {:02}:{:02}:{:02}",
        year, month, day, hours, minutes, seconds
    )
}

fn days_to_ymd(mut days: i64) -> (i64, u32, u32) {
    // Algorithm to convert days since 1970-01-01 to y/m/d
    days += 719468; // shift to 0000-03-01
    let era = if days >= 0 { days } else { days - 146096 } / 146097;
    let doe = (days - era * 146097) as u32;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    (y, m, d)
}

/// Format Unix file permissions (mode bits) as a string like `rwxr-xr-x`.
fn format_permissions(mode: u32) -> String {
    let mut s = String::with_capacity(9);
    let flags = [
        (0o400, 'r'),
        (0o200, 'w'),
        (0o100, 'x'),
        (0o040, 'r'),
        (0o020, 'w'),
        (0o010, 'x'),
        (0o004, 'r'),
        (0o002, 'w'),
        (0o001, 'x'),
    ];
    for (bit, ch) in flags.iter() {
        if mode & bit != 0 {
            s.push(*ch);
        } else {
            s.push('-');
        }
    }
    s
}

// =============================================================================
// Unit tests — Task 4.3
// =============================================================================
#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn rejected_sftp_channel_reports_initialization_stage() {
        #[derive(Clone)]
        struct RejectChannel;
        impl russh::server::Handler for RejectChannel {
            type Error = anyhow::Error;
            async fn auth_password(&mut self, _: &str, _: &str) -> Result<russh::server::Auth> {
                Ok(russh::server::Auth::Accept)
            }
        }
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let mut server_config = russh::server::Config::default();
        server_config.keys.push(
            russh::keys::PrivateKey::random(
                &mut russh::keys::key::safe_rng(),
                russh::keys::Algorithm::Ed25519,
            )
            .unwrap(),
        );
        let server = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let running = russh::server::run_stream(Arc::new(server_config), socket, RejectChannel)
                .await
                .unwrap();
            let _ = running.await;
        });
        let stages = Arc::new(std::sync::Mutex::new(Vec::new()));
        let observed = stages.clone();
        let result = tokio::time::timeout(
            Duration::from_secs(5),
            StandaloneSftpClient::connect_with_progress(
                &SftpConfig {
                    host: address.ip().to_string(),
                    port: address.port(),
                    username: "test".into(),
                    auth_method: SftpAuthMethod::Password {
                        password: "test".into(),
                    },
                    host_key_verification: false,
                    tcp_timeout_secs: 5,
                    keepalive_interval_secs: 60,
                },
                move |stage| {
                    observed.lock().unwrap().push(stage);
                },
            ),
        )
        .await
        .unwrap();
        let error = result.err().unwrap();
        assert_eq!(
            crate::connection_diagnostics::diagnostic_from_anyhow(&error)
                .unwrap()
                .stage,
            ConnectStage::OpeningSftp
        );
        assert_eq!(
            stages.lock().unwrap().last(),
            Some(&ConnectStage::OpeningSftp)
        );
        assert!(!stages
            .lock()
            .unwrap()
            .contains(&ConnectStage::RequestingPty));
        tokio::time::timeout(Duration::from_secs(5), server)
            .await
            .unwrap()
            .unwrap();
    }

    // ---- Helper function tests ----

    #[test]
    fn formats_sftp_permission_bits() {
        for (mode, expected) in [
            (0o777, "rwxrwxrwx"),
            (0o000, "---------"),
            (0o644, "rw-r--r--"),
            (0o755, "rwxr-xr-x"),
            (0o200, "-w-------"),
        ] {
            assert_eq!(format_permissions(mode), expected, "mode {mode:o}");
        }
    }

    #[test]
    fn formats_sftp_timestamps_as_utc() {
        for (secs, expected) in [
            (0, "1970-01-01 00:00:00"),
            (1_704_067_200, "2024-01-01 00:00:00"),
            (961_068_645, "2000-06-15 11:30:45"),
        ] {
            assert_eq!(
                chrono_from_unix_timestamp(secs),
                expected,
                "timestamp {secs}"
            );
        }
    }

    #[test]
    fn file_entries_serialize_with_the_ipc_field_names_and_types() {
        for (file_type, expected, modified, permissions) in [
            (
                FileEntryType::File,
                "File",
                Some("2024-01-01 00:00:00"),
                Some("rw-r--r--"),
            ),
            (
                FileEntryType::Directory,
                "Directory",
                None,
                Some("rwxr-xr-x"),
            ),
            (FileEntryType::Symlink, "Symlink", None, None),
        ] {
            let entry = FileEntry {
                name: "entry".into(),
                size: 1024,
                modified: modified.map(str::to_owned),
                modified_unix: None,
                permissions: permissions.map(str::to_owned),
                file_type,
            };
            assert_eq!(
                serde_json::to_value(&entry).unwrap(),
                serde_json::json!({
                    "name": "entry",
                    "size": 1024,
                    "modified": modified,
                    "modified_unix": null,
                    "permissions": permissions,
                    "file_type": expected,
                })
            );
        }
    }
}
