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
