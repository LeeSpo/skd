use super::types::NativeSshError;
use super::CHUNK_BYTES;
use crate::pty_session::PtySession;
use std::sync::Arc;
use tokio::sync::{mpsc, Mutex as AsyncMutex};
use tokio_util::sync::CancellationToken;

#[derive(uniffi::Object)]
pub struct NativeLocalSession {
    pty: PtySession,
    io: TerminalIo,
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn start_native_local_session(
    columns: u32,
    rows: u32,
    initial_directory: Option<String>,
) -> Result<Arc<NativeLocalSession>, NativeSshError> {
    let (columns, rows) = local_grid(columns, rows);
    let directory = initial_directory.as_deref().map(std::path::Path::new);
    let pty = crate::local_shell::create_local_pty_session(columns, rows, directory)
        .map_err(NativeSshError::failed)?;
    Ok(Arc::new(NativeLocalSession {
        pty,
        io: TerminalIo::default(),
    }))
}

#[uniffi::export(async_runtime = "tokio")]
impl NativeLocalSession {
    pub async fn read(&self) -> Option<Vec<u8>> {
        self.io.read(&self.pty.output_rx).await
    }

    pub async fn write(&self, bytes: Vec<u8>) -> Result<(), NativeSshError> {
        self.io.write(&self.pty.input_tx, bytes).await
    }

    pub async fn resize(&self, columns: u32, rows: u32) -> Result<(), NativeSshError> {
        let (columns, rows) = local_grid(columns, rows);
        self.io.resize(&self.pty.resize_tx, columns, rows).await
    }

    pub fn close(&self) {
        self.io.closed.cancel();
        self.pty.cancel.cancel();
    }
}

impl Drop for NativeLocalSession {
    fn drop(&mut self) {
        self.close();
    }
}

fn local_grid(columns: u32, rows: u32) -> (u32, u32) {
    let maximum = u32::from(u16::MAX);
    (columns.clamp(1, maximum), rows.clamp(1, maximum))
}

#[derive(Default)]
pub(super) struct TerminalIo {
    pub(super) closed: CancellationToken,
    pending_output: AsyncMutex<Vec<u8>>,
}

impl TerminalIo {
    pub(super) async fn read(
        &self,
        receiver: &AsyncMutex<mpsc::Receiver<Vec<u8>>>,
    ) -> Option<Vec<u8>> {
        let mut pending = self.pending_output.lock().await;
        if self.closed.is_cancelled() {
            return None;
        }
        let mut receiver = receiver.lock().await;
        let mut bytes = std::mem::take(&mut *pending);
        if bytes.is_empty() {
            bytes = tokio::select! {
                biased;
                _ = self.closed.cancelled() => return None,
                bytes = receiver.recv() => bytes?,
            };
        }
        while bytes.len() < CHUNK_BYTES {
            match receiver.try_recv() {
                Ok(chunk) => bytes.extend(chunk),
                Err(_) => break,
            }
        }
        if bytes.len() > CHUNK_BYTES {
            *pending = bytes.split_off(CHUNK_BYTES);
        }
        Some(bytes)
    }

    pub(super) async fn write(
        &self,
        sender: &mpsc::Sender<Vec<u8>>,
        bytes: Vec<u8>,
    ) -> Result<(), NativeSshError> {
        for chunk in bytes.chunks(CHUNK_BYTES) {
            tokio::select! {
                biased;
                _ = self.closed.cancelled() => return Err(NativeSshError::Closed),
                result = sender.send(chunk.to_vec()) => result.map_err(|_| NativeSshError::Closed)?,
            }
        }
        Ok(())
    }

    pub(super) async fn resize(
        &self,
        sender: &mpsc::Sender<(u32, u32)>,
        columns: u32,
        rows: u32,
    ) -> Result<(), NativeSshError> {
        tokio::select! {
            biased;
            _ = self.closed.cancelled() => Err(NativeSshError::Closed),
            result = sender.send((columns.max(1), rows.max(1))) => result.map_err(|_| NativeSshError::Closed),
        }
    }
}
