use keyring::Entry;
use keyring::Error as KeyringError;

const SERVICE: &str = "com.spo.skd";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SecretKind {
    Password,
    PublicKeyCredentials,
    Passphrase,
    PrivateKey,
}

impl SecretKind {
    pub fn from_str(value: &str) -> Result<Self, String> {
        match value {
            "password" => Ok(Self::Password),
            "public_key_credentials" => Ok(Self::PublicKeyCredentials),
            "passphrase" => Ok(Self::Passphrase),
            "private_key" => Ok(Self::PrivateKey),
            _ => Err(format!("Unknown secret kind: {value}")),
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Password => "password",
            Self::PublicKeyCredentials => "public_key_credentials",
            Self::Passphrase => "passphrase",
            Self::PrivateKey => "private_key",
        }
    }
}

pub fn account_key(connection_id: &str, kind: SecretKind) -> String {
    format!("connection/{connection_id}/{}", kind.as_str())
}

pub fn store_secret(account: &str, secret: &str) -> Result<(), String> {
    let entry = Entry::new(SERVICE, account).map_err(|e| e.to_string())?;
    entry.set_password(secret).map_err(|e| e.to_string())
}

pub fn get_secret(account: &str) -> Result<Option<String>, String> {
    let entry = Entry::new(SERVICE, account).map_err(|e| e.to_string())?;
    match entry.get_password() {
        Ok(secret) => Ok(Some(secret)),
        Err(KeyringError::NoEntry) => Ok(None),
        Err(err) => Err(err.to_string()),
    }
}

pub fn delete_secret(account: &str) -> Result<(), String> {
    let entry = Entry::new(SERVICE, account).map_err(|e| e.to_string())?;
    match entry.delete_credential() {
        Ok(()) | Err(KeyringError::NoEntry) => Ok(()),
        Err(err) => Err(err.to_string()),
    }
}

pub fn store_connection_secret(
    connection_id: &str,
    secret_type: &str,
    secret: &str,
) -> Result<(), String> {
    let kind = SecretKind::from_str(secret_type)?;
    let account = account_key(connection_id, kind);
    store_secret(&account, secret)
}

pub fn get_connection_secret(
    connection_id: &str,
    secret_type: &str,
) -> Result<Option<String>, String> {
    let kind = SecretKind::from_str(secret_type)?;
    let account = account_key(connection_id, kind);
    get_secret(&account)
}

pub fn delete_connection_secret(connection_id: &str, secret_type: &str) -> Result<(), String> {
    let kind = SecretKind::from_str(secret_type)?;
    delete_secret(&account_key(connection_id, kind))
}

pub fn delete_connection_secrets(connection_id: &str) -> Result<(), String> {
    delete_secret(&account_key(connection_id, SecretKind::Password))?;
    delete_secret(&account_key(
        connection_id,
        SecretKind::PublicKeyCredentials,
    ))?;
    delete_secret(&account_key(connection_id, SecretKind::Passphrase))?;
    delete_secret(&account_key(connection_id, SecretKind::PrivateKey))
}

#[cfg(test)]
mod tests {
    use super::*;
    use keyring::credential::{
        Credential, CredentialApi, CredentialBuilderApi, CredentialPersistence,
    };
    use std::collections::HashMap;
    use std::sync::{Mutex, OnceLock};

    type Secrets = Mutex<HashMap<(String, String), Vec<u8>>>;

    /// keyring's own mock keeps a secret inside the entry that wrote it, so a
    /// store/get pair that builds a fresh entry can never round-trip.
    fn secrets() -> &'static Secrets {
        static SECRETS: OnceLock<Secrets> = OnceLock::new();
        SECRETS.get_or_init(|| Mutex::new(HashMap::new()))
    }

    struct MemoryCredential {
        key: (String, String),
    }

    impl CredentialApi for MemoryCredential {
        fn set_secret(&self, secret: &[u8]) -> keyring::Result<()> {
            secrets()
                .lock()
                .unwrap()
                .insert(self.key.clone(), secret.to_vec());
            Ok(())
        }

        fn get_secret(&self) -> keyring::Result<Vec<u8>> {
            secrets()
                .lock()
                .unwrap()
                .get(&self.key)
                .cloned()
                .ok_or(keyring::Error::NoEntry)
        }

        fn delete_credential(&self) -> keyring::Result<()> {
            match secrets().lock().unwrap().remove(&self.key) {
                Some(_) => Ok(()),
                None => Err(keyring::Error::NoEntry),
            }
        }

        fn as_any(&self) -> &dyn std::any::Any {
            self
        }
    }

    struct MemoryCredentialBuilder;

    impl CredentialBuilderApi for MemoryCredentialBuilder {
        fn build(
            &self,
            _target: Option<&str>,
            service: &str,
            user: &str,
        ) -> keyring::Result<Box<Credential>> {
            Ok(Box::new(MemoryCredential {
                key: (service.to_string(), user.to_string()),
            }))
        }

        fn as_any(&self) -> &dyn std::any::Any {
            self
        }

        fn persistence(&self) -> CredentialPersistence {
            CredentialPersistence::ProcessOnly
        }
    }

    fn use_mock_keyring() {
        keyring::set_default_credential_builder(Box::new(MemoryCredentialBuilder));
    }

    #[test]
    fn test_account_key_format() {
        assert_eq!(
            account_key("abc-123", SecretKind::Password),
            "connection/abc-123/password"
        );
        assert_eq!(
            account_key("abc-123", SecretKind::Passphrase),
            "connection/abc-123/passphrase"
        );
        assert_eq!(
            account_key("abc-123", SecretKind::PublicKeyCredentials),
            "connection/abc-123/public_key_credentials"
        );
    }

    #[test]
    fn test_connection_secret_round_trip_and_delete_with_mock() {
        use_mock_keyring();

        let connection_id = "conn-42";
        store_connection_secret(connection_id, "password", "pw").expect("store password");
        store_connection_secret(connection_id, "passphrase", "pp").expect("store passphrase");
        store_connection_secret(connection_id, "private_key", "key-pem")
            .expect("store private key");
        store_connection_secret(
            connection_id,
            "public_key_credentials",
            r#"{"version":1,"privateKey":"key-pem","passphrase":"pp"}"#,
        )
        .expect("store public-key credentials");

        let password = get_connection_secret(connection_id, "password").expect("get password");
        let passphrase =
            get_connection_secret(connection_id, "passphrase").expect("get passphrase");
        let private_key =
            get_connection_secret(connection_id, "private_key").expect("get private key");
        let public_key_credentials = get_connection_secret(connection_id, "public_key_credentials")
            .expect("get public-key credentials");

        assert_eq!(password.as_deref(), Some("pw"));
        assert_eq!(passphrase.as_deref(), Some("pp"));
        assert_eq!(private_key.as_deref(), Some("key-pem"));
        assert_eq!(
            public_key_credentials.as_deref(),
            Some(r#"{"version":1,"privateKey":"key-pem","passphrase":"pp"}"#)
        );

        delete_connection_secrets(connection_id).expect("delete all");

        assert!(get_connection_secret(connection_id, "password")
            .expect("get password after delete")
            .is_none());
        assert!(get_connection_secret(connection_id, "passphrase")
            .expect("get passphrase after delete")
            .is_none());
        assert!(get_connection_secret(connection_id, "private_key")
            .expect("get private key after delete")
            .is_none());
        assert!(
            get_connection_secret(connection_id, "public_key_credentials")
                .expect("get public-key credentials after delete")
                .is_none()
        );
    }

    #[test]
    fn test_delete_single_secret_type_leaves_others() {
        use_mock_keyring();

        let connection_id = "conn-single-delete";
        store_connection_secret(connection_id, "password", "pw").expect("store password");
        store_connection_secret(connection_id, "passphrase", "pp").expect("store passphrase");
        store_connection_secret(connection_id, "private_key", "key-pem")
            .expect("store private key");

        delete_connection_secret(connection_id, "password").expect("delete password only");

        assert!(get_connection_secret(connection_id, "password")
            .expect("get password after single delete")
            .is_none());

        let passphrase =
            get_connection_secret(connection_id, "passphrase").expect("get passphrase");
        let private_key =
            get_connection_secret(connection_id, "private_key").expect("get private key");

        assert_eq!(passphrase.as_deref(), Some("pp"));
        assert_eq!(private_key.as_deref(), Some("key-pem"));

        delete_connection_secrets(connection_id).expect("cleanup");
    }
}
