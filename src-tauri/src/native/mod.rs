//! UniFFI objects layered over the shared library modules, so the native app
//! reaches SFTP, FTP, transfers and port forwarding without the Tauri-only
//! `connection_manager`.
//!
//! The bridge uses the shared types where the contracts match and converts
//! records where the native and Tauri representations differ.

pub(crate) mod ftp;
mod monitor;
pub(crate) mod port_forward;
pub(crate) mod sftp;
pub(crate) mod transfer;
