use crate::native_ssh::{NativeSshError, NativeSshSession};
use crate::transfer_queue::{
    Direction, Input, Item, Outcome, Snapshot, Source, Status, TransferQueue,
};
use std::sync::{Arc, OnceLock};

#[derive(uniffi::Enum)]
pub enum NativeDirection {
    Upload,
    Download,
}

#[derive(uniffi::Enum)]
pub enum NativeTransferSource {
    Browser,
    Directory,
    Sync,
    Editor,
    Finder,
    Legacy,
}

#[derive(uniffi::Enum)]
pub enum NativeTransferStatus {
    Queued,
    Transferring,
    Cancelling,
    Completed,
    Failed,
    Cancelled,
}

#[derive(uniffi::Record)]
pub struct NativeTransferInput {
    pub id: Option<String>,
    pub connection_id: String,
    pub connection_name: Option<String>,
    pub file_name: String,
    pub direction: NativeDirection,
    pub source_path: String,
    pub destination_path: String,
    pub total_bytes: Option<u64>,
    pub source: NativeTransferSource,
    pub owner_id: Option<String>,
}

#[derive(uniffi::Record)]
pub struct NativeTransferOutcome {
    pub status: NativeTransferStatus,
    pub bytes_transferred: Option<u64>,
    pub error: Option<String>,
}

#[derive(uniffi::Record)]
pub struct NativeTransferItem {
    pub id: String,
    pub connection_id: String,
    pub connection_name: Option<String>,
    pub file_name: String,
    pub direction: NativeDirection,
    pub source_path: String,
    pub destination_path: String,
    pub source: NativeTransferSource,
    pub owner_id: Option<String>,
    pub status: NativeTransferStatus,
    pub bytes_transferred: u64,
    pub total_bytes: Option<u64>,
    pub progress: u64,
    pub speed: u64,
    pub error: Option<String>,
    pub started_at: Option<u64>,
    pub completed_at: Option<u64>,
}

#[derive(uniffi::Record)]
pub struct NativeTransferSnapshot {
    pub revision: u64,
    pub items: Vec<NativeTransferItem>,
}

/// Receives job state changes. `outcome` is present only after a job finishes;
/// callers poll `snapshot` for byte-level progress.
#[uniffi::export(with_foreign)]
pub trait NativeJobObserver: Send + Sync {
    fn event(&self, item: NativeTransferItem, outcome: Option<NativeTransferOutcome>);
}

impl From<Direction> for NativeDirection {
    fn from(value: Direction) -> Self {
        match value {
            Direction::Upload => Self::Upload,
            Direction::Download => Self::Download,
        }
    }
}

impl From<NativeDirection> for Direction {
    fn from(value: NativeDirection) -> Self {
        match value {
            NativeDirection::Upload => Self::Upload,
            NativeDirection::Download => Self::Download,
        }
    }
}

impl From<Source> for NativeTransferSource {
    fn from(value: Source) -> Self {
        match value {
            Source::Browser => Self::Browser,
            Source::Directory => Self::Directory,
            Source::Sync => Self::Sync,
            Source::Editor => Self::Editor,
            Source::Finder => Self::Finder,
            Source::Legacy => Self::Legacy,
        }
    }
}

impl From<NativeTransferSource> for Source {
    fn from(value: NativeTransferSource) -> Self {
        match value {
            NativeTransferSource::Browser => Self::Browser,
            NativeTransferSource::Directory => Self::Directory,
            NativeTransferSource::Sync => Self::Sync,
            NativeTransferSource::Editor => Self::Editor,
            NativeTransferSource::Finder => Self::Finder,
            NativeTransferSource::Legacy => Self::Legacy,
        }
    }
}

impl From<Status> for NativeTransferStatus {
    fn from(value: Status) -> Self {
        match value {
            Status::Queued => Self::Queued,
            Status::Transferring => Self::Transferring,
            Status::Cancelling => Self::Cancelling,
            Status::Completed => Self::Completed,
            Status::Failed => Self::Failed,
            Status::Cancelled => Self::Cancelled,
        }
    }
}

impl From<NativeTransferInput> for Input {
    fn from(value: NativeTransferInput) -> Self {
        Self {
            id: value.id,
            connection_id: value.connection_id,
            connection_name: value.connection_name,
            file_name: value.file_name,
            direction: value.direction.into(),
            source_path: value.source_path,
            destination_path: value.destination_path,
            total_bytes: value.total_bytes,
            source: value.source.into(),
            owner_id: value.owner_id,
        }
    }
}

impl From<Item> for NativeTransferItem {
    fn from(value: Item) -> Self {
        Self {
            id: value.input.id,
            connection_id: value.input.connection_id,
            connection_name: value.input.connection_name,
            file_name: value.input.file_name,
            direction: value.input.direction.into(),
            source_path: value.input.source_path,
            destination_path: value.input.destination_path,
            source: value.input.source.into(),
            owner_id: value.input.owner_id,
            status: value.status.into(),
            bytes_transferred: value.bytes_transferred,
            total_bytes: value.total_bytes,
            progress: value.progress,
            speed: value.speed,
            error: value.error,
            started_at: value.started_at,
            completed_at: value.completed_at,
        }
    }
}

impl From<Outcome> for NativeTransferOutcome {
    fn from(value: Outcome) -> Self {
        Self {
            status: value.status.into(),
            bytes_transferred: value.bytes_transferred,
            error: value.error,
        }
    }
}

impl From<Snapshot> for NativeTransferSnapshot {
    fn from(value: Snapshot) -> Self {
        Self {
            revision: value.revision,
            items: value.items.into_iter().map(Into::into).collect(),
        }
    }
}

/// The app-wide queue. It is genuinely global, so it is the one object the
/// bridge exposes through a free function rather than a constructor.
#[derive(uniffi::Object)]
pub struct NativeTransferQueue {
    inner: Arc<TransferQueue>,
}

#[uniffi::export]
pub fn native_transfer_queue() -> Arc<NativeTransferQueue> {
    static QUEUE: OnceLock<Arc<NativeTransferQueue>> = OnceLock::new();
    QUEUE
        .get_or_init(|| {
            Arc::new(NativeTransferQueue {
                inner: Arc::new(TransferQueue::native()),
            })
        })
        .clone()
}

#[uniffi::export]
impl NativeTransferQueue {
    pub fn unbind(&self, connection_id: String) {
        self.inner.unbind(&connection_id);
    }

    pub fn snapshot(&self) -> NativeTransferSnapshot {
        self.inner.snapshot().into()
    }

    pub fn cancel(&self, id: String) -> bool {
        self.inner.cancel(&id)
    }

    pub fn clear_completed(&self) {
        self.inner.clear_completed();
    }
}

/// `bind`, `enqueue` and `retry` spawn the watcher and the transfer tasks, so
/// they have to run on the Tokio runtime rather than on the caller's thread.
#[uniffi::export(async_runtime = "tokio")]
impl NativeTransferQueue {
    /// Attaches the queue to a live SSH session, so transfers reuse its
    /// authenticated handle instead of connecting again.
    pub async fn bind(
        &self,
        connection_id: String,
        session: Arc<NativeSshSession>,
    ) -> Result<(), NativeSshError> {
        let handle = session
            .session_handle()
            .ok_or_else(|| NativeSshError::failed("The SSH session is not connected."))?;
        self.inner.clone().bind(connection_id, handle);
        Ok(())
    }

    /// Returns the ID of every accepted transfer. `events` receives progress,
    /// state changes, and one terminal outcome per job.
    pub async fn enqueue(
        &self,
        inputs: Vec<NativeTransferInput>,
        events: Option<Arc<dyn NativeJobObserver>>,
    ) -> Result<Vec<String>, NativeSshError> {
        let callback = events.map(|observer| {
            Arc::new(move |event: crate::transfer_queue::JobEvent| {
                observer.event(event.item.into(), event.result.map(Into::into));
            }) as crate::transfer_queue::EventCallback
        });
        let tickets = self
            .inner
            .clone()
            .enqueue(inputs.into_iter().map(Into::into).collect(), callback)
            .map_err(NativeSshError::failed)?;
        Ok(tickets
            .into_iter()
            .map(crate::transfer_queue::Ticket::into_id)
            .collect())
    }

    pub async fn retry(&self, id: String) -> Result<String, NativeSshError> {
        self.inner
            .clone()
            .retry(&id)
            .map_err(NativeSshError::failed)
    }
}
