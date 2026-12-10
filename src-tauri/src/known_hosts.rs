use anyhow::{anyhow, Result};
use russh::keys::{HashAlg, PublicKey, PublicKeyBase64};
use serde::Serialize;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

static KNOWN_HOSTS_LOCK: Mutex<()> = Mutex::new(());

#[cfg(test)]
static TEST_KNOWN_HOSTS_PATH: Mutex<Option<PathBuf>> = Mutex::new(None);

pub const UNKNOWN_HOST_KEY_PREFIX: &str = "UNKNOWN_HOST_KEY:";
pub const HOST_KEY_MISMATCH_PREFIX: &str = "HOST_KEY_MISMATCH:";

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(tag = "type")]
pub enum VerifyResult {
    Known,
    Unknown {
        fingerprint: String,
        key_type: String,
    },
    Mismatch {
        fingerprint: String,
        expected_fingerprint: String,
    },
}

pub fn known_hosts_path() -> Result<PathBuf> {
    #[cfg(test)]
    if let Ok(guard) = TEST_KNOWN_HOSTS_PATH.lock() {
        if let Some(path) = guard.as_ref() {
            return Ok(path.clone());
        }
    }
    let base =
        dirs::data_local_dir().ok_or_else(|| anyhow!("Could not resolve app data directory"))?;
    Ok(base.join("com.spo.skd").join("known_hosts"))
}

fn host_port_label(host: &str, port: u16) -> String {
    if port == 22 {
        host.to_string()
    } else {
        format!("[{host}]:{port}")
    }
}

fn parse_line(line: &str) -> Option<(String, String, String)> {
    let line = line.split('#').next()?.trim();
    if line.is_empty() {
        return None;
    }
    let mut parts = line.split_whitespace();
    let hostnames = parts.next()?;
    let key_type = parts.next()?;
    let key_data = parts.next()?;
    Some((
        hostnames.to_string(),
        key_type.to_string(),
        key_data.to_string(),
    ))
}

fn read_entries(path: &Path) -> Result<Vec<(String, String, String)>> {
    if !path.exists() {
        return Ok(Vec::new());
    }
    let content = fs::read_to_string(path)?;
    Ok(content.lines().filter_map(parse_line).collect())
}

fn write_entries(path: &Path, entries: &[(String, String, String)]) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut file = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(path)?;
    for (host, key_type, key_data) in entries {
        writeln!(file, "{host} {key_type} {key_data}")?;
    }
    Ok(())
}

pub fn verify_host_key(host: &str, port: u16, public_key: &PublicKey) -> Result<VerifyResult> {
    verify_host_key_at(&known_hosts_path()?, host, port, public_key)
}

pub(crate) fn verify_host_key_at(
    path: &Path,
    host: &str,
    port: u16,
    public_key: &PublicKey,
) -> Result<VerifyResult> {
    let _guard = KNOWN_HOSTS_LOCK
        .lock()
        .map_err(|_| anyhow!("Lock poisoned"))?;
    let label = host_port_label(host, port);
    let key_type = public_key.algorithm().as_str().to_string();
    let key_data = public_key.public_key_base64();
    let fingerprint = public_key.fingerprint(HashAlg::Sha256).to_string();

    let entries = read_entries(path)?;
    for (hostnames, stored_type, stored_data) in &entries {
        if !hostnames.split(',').any(|h| h == label) {
            continue;
        }
        if stored_type == &key_type && stored_data == &key_data {
            return Ok(VerifyResult::Known);
        }
        let expected_fp = format!("{stored_type} {stored_data}");
        return Ok(VerifyResult::Mismatch {
            fingerprint,
            expected_fingerprint: expected_fp,
        });
    }

    Ok(VerifyResult::Unknown {
        fingerprint,
        key_type,
    })
}

/// Store a trusted host key using the exact algorithm name and base64 blob
/// reported by the server (matches `verify_host_key` comparison fields).
pub fn trust_host_key_entry(host: &str, port: u16, key_type: &str, key_data: &str) -> Result<()> {
    let _guard = KNOWN_HOSTS_LOCK
        .lock()
        .map_err(|_| anyhow!("Lock poisoned"))?;
    let label = host_port_label(host, port);

    let path = known_hosts_path()?;
    let mut entries = read_entries(&path)?;
    entries.retain(|(hostnames, _, _)| !hostnames.split(',').any(|h| h == label));
    entries.push((label, key_type.to_string(), key_data.to_string()));
    write_entries(&path, &entries)
}

#[cfg(feature = "native-prototype")]
pub(crate) fn trust_new_host_key(
    path: &Path,
    host: &str,
    port: u16,
    key_type: &str,
    key_data: &str,
) -> Result<()> {
    let _guard = KNOWN_HOSTS_LOCK
        .lock()
        .map_err(|_| anyhow!("Lock poisoned"))?;
    let label = host_port_label(host, port);
    let mut entries = read_entries(path)?;
    if let Some((_, saved_type, saved_key)) = entries
        .iter()
        .find(|(hosts, _, _)| hosts.split(',').any(|name| name == label))
    {
        anyhow::ensure!(
            saved_type == key_type && saved_key == key_data,
            "The saved host key has changed."
        );
        return Ok(());
    }
    entries.push((label, key_type.to_owned(), key_data.to_owned()));

    let parent = path
        .parent()
        .ok_or_else(|| anyhow!("Invalid known_hosts path"))?;
    fs::create_dir_all(parent)?;
    let mut file = tempfile::NamedTempFile::new_in(parent)?;
    for (host, key_type, key_data) in entries {
        writeln!(file, "{host} {key_type} {key_data}")?;
    }
    file.as_file().sync_all()?;
    file.persist(path)?;
    Ok(())
}

/// Replace the saved entry for a host after the user accepted a changed key.
/// Mirrors `trust_host_key_entry`, which the Tauri `trust_host_key` command
/// uses, but writes to the path the native session owns.
#[cfg(feature = "native-prototype")]
pub(crate) fn replace_host_key(
    path: &Path,
    host: &str,
    port: u16,
    key_type: &str,
    key_data: &str,
) -> Result<()> {
    let _guard = KNOWN_HOSTS_LOCK
        .lock()
        .map_err(|_| anyhow!("Lock poisoned"))?;
    let label = host_port_label(host, port);
    let mut entries = read_entries(path)?;
    entries.retain(|(hostnames, _, _)| !hostnames.split(',').any(|name| name == label));
    entries.push((label, key_type.to_owned(), key_data.to_owned()));

    let parent = path
        .parent()
        .ok_or_else(|| anyhow!("Invalid known_hosts path"))?;
    fs::create_dir_all(parent)?;
    let mut file = tempfile::NamedTempFile::new_in(parent)?;
    for (host, key_type, key_data) in entries {
        writeln!(file, "{host} {key_type} {key_data}")?;
    }
    file.as_file().sync_all()?;
    file.persist(path)?;
    Ok(())
}

pub fn format_unknown_host_error(host: &str, port: u16, public_key: &PublicKey) -> String {
    format!(
        "{UNKNOWN_HOST_KEY_PREFIX}{}",
        serde_json::json!({
            "host": host,
            "port": port,
            "fingerprint": public_key.fingerprint(HashAlg::Sha256).to_string(),
            "keyType": public_key.algorithm().as_str(),
            "keyData": public_key.public_key_base64(),
        })
    )
}

fn displayed_expected_fingerprint(stored_line: &str) -> String {
    PublicKey::from_openssh(stored_line)
        .map(|key| key.fingerprint(HashAlg::Sha256).to_string())
        .unwrap_or_else(|_| stored_line.to_string())
}

/// Structured prompt so the UI can replace a saved host key after the user agrees.
/// `expected_fingerprint` on [`VerifyResult::Mismatch`] is `key_type` plus key data.
pub fn format_mismatch_host_error(
    host: &str,
    port: u16,
    public_key: &PublicKey,
    result: &VerifyResult,
) -> String {
    match result {
        VerifyResult::Mismatch {
            expected_fingerprint,
            ..
        } => format!(
            "{HOST_KEY_MISMATCH_PREFIX}{}",
            serde_json::json!({
                "host": host,
                "port": port,
                "fingerprint": public_key.fingerprint(HashAlg::Sha256).to_string(),
                "keyType": public_key.algorithm().as_str(),
                "keyData": public_key.public_key_base64(),
                "expectedFingerprint": displayed_expected_fingerprint(expected_fingerprint),
            })
        ),
        _ => format!("Host key verification failed for {host}:{port}."),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use russh::keys::{key::safe_rng, Algorithm, PrivateKey};
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[cfg(feature = "native-prototype")]
    #[test]
    fn replace_host_key_overwrites_the_saved_entry() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("known_hosts");
        replace_host_key(&path, "example.com", 22, "ssh-ed25519", "AAA").unwrap();
        replace_host_key(&path, "example.com", 22, "ssh-ed25519", "BBB").unwrap();

        let content = fs::read_to_string(&path).unwrap();
        assert_eq!(content.lines().count(), 1);
        assert!(content.starts_with("example.com ssh-ed25519 BBB"));
    }

    static TEST_COUNTER: AtomicUsize = AtomicUsize::new(0);
    static TEST_SERIAL: Mutex<()> = Mutex::new(());

    fn temp_known_hosts() -> PathBuf {
        let n = TEST_COUNTER.fetch_add(1, Ordering::SeqCst);
        std::env::temp_dir().join(format!("skd-known-hosts-test-{n}"))
    }

    fn with_temp_store<F: FnOnce()>(f: F) {
        let _serial = TEST_SERIAL.lock().expect("known_hosts test serial lock");
        let path = temp_known_hosts();
        let _ = fs::remove_file(&path);
        {
            let mut guard = TEST_KNOWN_HOSTS_PATH.lock().expect("test path lock");
            *guard = Some(path.clone());
        }
        f();
        let _ = fs::remove_file(&path);
        let mut guard = TEST_KNOWN_HOSTS_PATH.lock().expect("test path lock");
        *guard = None;
    }

    #[test]
    fn trust_and_verify_round_trip() {
        with_temp_store(|| {
            let keypair = PrivateKey::random(&mut safe_rng(), Algorithm::Ed25519).unwrap();
            let public = keypair.public_key().clone();
            trust_host_key_entry(
                "example.com",
                22,
                public.algorithm().as_str(),
                &public.public_key_base64(),
            )
            .unwrap();
            let result = verify_host_key("example.com", 22, &public).unwrap();
            assert_eq!(result, VerifyResult::Known);
        });
    }

    #[test]
    fn unknown_host_returns_unknown() {
        with_temp_store(|| {
            let keypair = PrivateKey::random(&mut safe_rng(), Algorithm::Ed25519).unwrap();
            let public = keypair.public_key().clone();
            let result = verify_host_key("new.host", 22, &public).unwrap();
            assert!(matches!(result, VerifyResult::Unknown { .. }));
        });
    }

    #[test]
    fn changed_host_key_formats_replaceable_mismatch() {
        with_temp_store(|| {
            let stored = PrivateKey::random(&mut safe_rng(), Algorithm::Ed25519).unwrap();
            let presented = PrivateKey::random(&mut safe_rng(), Algorithm::Ed25519).unwrap();
            let stored_public = stored.public_key().clone();
            let presented_public = presented.public_key().clone();
            trust_host_key_entry(
                "172.93.221.146",
                22,
                stored_public.algorithm().as_str(),
                &stored_public.public_key_base64(),
            )
            .unwrap();

            let result = verify_host_key("172.93.221.146", 22, &presented_public).unwrap();
            let message =
                format_mismatch_host_error("172.93.221.146", 22, &presented_public, &result);
            assert!(message.starts_with(HOST_KEY_MISMATCH_PREFIX));
            let payload: serde_json::Value =
                serde_json::from_str(&message[HOST_KEY_MISMATCH_PREFIX.len()..]).unwrap();
            assert_eq!(payload["keyData"], presented_public.public_key_base64());
            assert_eq!(
                payload["fingerprint"],
                presented_public.fingerprint(HashAlg::Sha256).to_string()
            );
            assert_eq!(
                payload["expectedFingerprint"],
                stored_public.fingerprint(HashAlg::Sha256).to_string()
            );
            assert_ne!(payload["fingerprint"], payload["expectedFingerprint"]);

            trust_host_key_entry(
                "172.93.221.146",
                22,
                presented_public.algorithm().as_str(),
                &presented_public.public_key_base64(),
            )
            .unwrap();
            assert_eq!(
                verify_host_key("172.93.221.146", 22, &presented_public).unwrap(),
                VerifyResult::Known
            );
        });
    }

    #[test]
    fn mismatch_error_keeps_unparsed_expected_key() {
        let keypair = PrivateKey::random(&mut safe_rng(), Algorithm::Ed25519).unwrap();
        let public = keypair.public_key().clone();
        let result = VerifyResult::Mismatch {
            fingerprint: "ignored".to_string(),
            expected_fingerprint: "not-a-key".to_string(),
        };
        let message = format_mismatch_host_error("h", 22, &public, &result);
        let payload: serde_json::Value =
            serde_json::from_str(&message[HOST_KEY_MISMATCH_PREFIX.len()..]).unwrap();
        assert_eq!(payload["expectedFingerprint"], "not-a-key");
        assert_eq!(payload["keyData"], public.public_key_base64());
    }
}
