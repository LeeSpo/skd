use crate::os_detect::{OsFamily, OsInfo};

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
