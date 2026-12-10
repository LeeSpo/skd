//! UniFFI objects layered over the shared library modules, so the native app
//! reaches SFTP, FTP, transfers and port forwarding without the Tauri-only
//! `connection_manager`.
//!
//! The types here mirror the Rust ones rather than deriving `uniffi::Record` on
//! them directly, because `uniffi` is only available under `native-prototype`
//! and those modules must keep compiling for the Tauri build.

pub(crate) mod ftp;
pub(crate) mod port_forward;
pub(crate) mod sftp;
pub(crate) mod transfer;
