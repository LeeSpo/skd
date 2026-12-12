use super::types::{NativeAuthMethod, NativeConnectObserver, NativeConnectResult, NativeSshError};
use super::{HostKey, State};
use crate::connection_diagnostics::{diagnostic_from_anyhow, ConnectStage};
use crate::known_hosts::{HOST_KEY_MISMATCH_PREFIX, UNKNOWN_HOST_KEY_PREFIX};
use crate::ssh::key_loader::{expand_tilde, read_private_key_file};
use crate::ssh::{load_private_key_from_content, AuthMethod};
use std::sync::Arc;

/// Maps the dialog's authentication choice onto the shared SSH client's
/// [`AuthMethod`].
///
/// Key material is read and decoded here, before any network I/O, so an
/// unreadable path or a malformed key surfaces through `connect_error` as a
/// normal [`NativeSshError::Failed`] instead of failing halfway through a
/// connection.
pub(super) fn resolve_auth_method(method: NativeAuthMethod) -> Result<AuthMethod, anyhow::Error> {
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
pub(super) fn report_stage(observer: &Option<Arc<dyn NativeConnectObserver>>, stage: ConnectStage) {
    if let Some(observer) = observer {
        observer.stage(stage.as_str().to_string());
    }
}

pub(super) fn connect_error(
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
