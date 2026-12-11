//! Local acceptance fixture. Uses ephemeral credentials and a real zsh PTY per SSH connection.
use anyhow::Result;
use portable_pty::{native_pty_system, Child, CommandBuilder, MasterPty, PtySize};
use russh::keys::{key::safe_rng, Algorithm, HashAlg, PrivateKey};
use russh::server::{Auth, ChannelOpenHandle, Handler, Msg, Session};
use russh::{Channel, ChannelId, Pty};
use russh_sftp::protocol::{
    Attrs, Data, File as SftpFile, FileAttributes, Handle as SftpHandle, Name, OpenFlags, Status,
    StatusCode,
};
use russh_sftp::server::{Handler as SftpHandler, StatusReply};
use std::collections::{HashMap, VecDeque};
use std::io::{Read, SeekFrom, Write};
use std::pin::Pin;
use std::process::Stdio;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncSeekExt, AsyncWrite, AsyncWriteExt, ReadBuf};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc;

mod test_ftp;

struct Shell {
    child: Box<dyn Child + Send + Sync>,
    master: Box<dyn MasterPty + Send>,
    writer: Box<dyn Write + Send>,
}

impl Drop for Shell {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

struct Fixture {
    password: Arc<String>,
    sftp_delay: Duration,
    sftp_only: bool,
    forward_target: Option<u16>,
    pty: Option<ChannelId>,
    size: Option<PtySize>,
    shell: Option<Shell>,
    sftp: HashMap<ChannelId, mpsc::UnboundedSender<Vec<u8>>>,
}

fn size(columns: u32, rows: u32) -> PtySize {
    PtySize {
        rows: rows.clamp(1, u16::MAX.into()) as u16,
        cols: columns.clamp(1, u16::MAX.into()) as u16,
        pixel_width: 0,
        pixel_height: 0,
    }
}

impl Fixture {
    fn start_shell(
        &mut self,
        channel: ChannelId,
        session: &mut Session,
        mut command: CommandBuilder,
    ) -> Result<()> {
        let Some(size) = self.size.filter(|_| self.pty == Some(channel)) else {
            session.channel_failure(channel)?;
            return Ok(());
        };
        if self.shell.is_some() {
            session.channel_failure(channel)?;
            return Ok(());
        }
        let pair = native_pty_system().openpty(size)?;
        command.env("TERM", "xterm-256color");
        command.env("LC_ALL", "en_US.UTF-8");
        command.cwd(std::env::temp_dir());
        let mut reader = pair.master.try_clone_reader()?;
        self.shell = Some(Shell {
            writer: pair.master.take_writer()?,
            child: pair.slave.spawn_command(command)?,
            master: pair.master,
        });
        session.channel_success(channel)?;
        let handle = session.handle();
        let runtime = tokio::runtime::Handle::current();
        tokio::task::spawn_blocking(move || {
            let mut bytes = [0; 8192];
            while let Ok(count) = reader.read(&mut bytes) {
                if count == 0
                    || runtime
                        .block_on(handle.data(channel, bytes[..count].to_vec()))
                        .is_err()
                {
                    break;
                }
            }
            let _ = runtime.block_on(handle.eof(channel));
            let _ = runtime.block_on(handle.close(channel));
        });
        Ok(())
    }
}

impl Handler for Fixture {
    type Error = anyhow::Error;

    async fn auth_password(&mut self, user: &str, password: &str) -> Result<Auth> {
        Ok(
            if user == "skd-test" && password == self.password.as_str() {
                Auth::Accept
            } else {
                Auth::Reject {
                    proceed_with_methods: None,
                    partial_success: false,
                }
            },
        )
    }

    /// Every session channel is accepted; the PTY, `exec` and SFTP channels are
    /// told apart by the request that arrives on them.
    async fn channel_open_session(
        &mut self,
        _: Channel<Msg>,
        reply: ChannelOpenHandle,
        _: &mut Session,
    ) -> Result<()> {
        reply.accept().await;
        Ok(())
    }

    async fn channel_open_direct_tcpip(
        &mut self,
        channel: Channel<Msg>,
        host: &str,
        port: u32,
        _: &str,
        _: u32,
        reply: ChannelOpenHandle,
        _: &mut Session,
    ) -> Result<()> {
        // Only the test HTTP service is exposed by the forwarding fixture.
        let Some(target) = self.forward_target else {
            return Ok(());
        };
        if host != "127.0.0.1" || port != u32::from(target) {
            return Ok(());
        }
        let mut socket = TcpStream::connect(("127.0.0.1", target)).await?;
        reply.accept().await;
        tokio::spawn(async move {
            let mut stream = channel.into_stream();
            let _ = tokio::io::copy_bidirectional(&mut stream, &mut socket).await;
        });
        Ok(())
    }

    async fn pty_request(
        &mut self,
        channel: ChannelId,
        _: &str,
        columns: u32,
        rows: u32,
        _: u32,
        _: u32,
        _: &[(Pty, u32)],
        session: &mut Session,
    ) -> Result<()> {
        if self.sftp_only {
            session.channel_failure(channel)?;
            return Ok(());
        }
        self.pty = Some(channel);
        self.size = Some(size(columns, rows));
        session.channel_success(channel)?;
        Ok(())
    }

    async fn shell_request(&mut self, channel: ChannelId, session: &mut Session) -> Result<()> {
        let mut command = CommandBuilder::new("/bin/zsh");
        command.args(["-f", "-i"]);
        self.start_shell(channel, session, command)
    }

    /// Runs the command under `/bin/sh`, streaming stdout as channel data and
    /// stderr as `SSH_EXTENDED_DATA_STDERR`, then reporting the exit status.
    async fn exec_request(
        &mut self,
        channel: ChannelId,
        data: &[u8],
        session: &mut Session,
    ) -> Result<()> {
        if self.sftp_only {
            session.channel_failure(channel)?;
            return Ok(());
        }
        let command = String::from_utf8_lossy(data);
        if self.pty == Some(channel) {
            if std::env::var_os("SKD_FIXTURE_SHELL_INTEGRATION").is_none() {
                session.channel_failure(channel)?;
                return Ok(());
            }
            let mut shell = CommandBuilder::new("/bin/sh");
            shell.args(["-c", command.as_ref()]);
            return self.start_shell(channel, session, shell);
        }
        session.channel_success(channel)?;
        let handle = session.handle();
        let command = command.into_owned();
        tokio::spawn(async move {
            let spawned = tokio::process::Command::new("/bin/sh")
                .arg("-c")
                .arg(&command)
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .spawn();
            let mut child = match spawned {
                Ok(child) => child,
                Err(error) => {
                    let _ = handle
                        .extended_data(channel, 1, format!("{error}\n").into_bytes())
                        .await;
                    let _ = handle.exit_status_request(channel, 127).await;
                    let _ = handle.eof(channel).await;
                    let _ = handle.close(channel).await;
                    return;
                }
            };
            let mut stdout = child.stdout.take().expect("stdout is piped");
            let mut stderr = child.stderr.take().expect("stderr is piped");
            let out_handle = handle.clone();
            let err_handle = handle.clone();
            let pump_out = async move {
                let mut bytes = [0; 8192];
                loop {
                    match stdout.read(&mut bytes).await {
                        Ok(0) | Err(_) => break,
                        Ok(count) => {
                            if out_handle
                                .data(channel, bytes[..count].to_vec())
                                .await
                                .is_err()
                            {
                                break;
                            }
                        }
                    }
                }
            };
            let pump_err = async move {
                let mut bytes = [0; 8192];
                loop {
                    match stderr.read(&mut bytes).await {
                        Ok(0) | Err(_) => break,
                        Ok(count) => {
                            if err_handle
                                .extended_data(channel, 1, bytes[..count].to_vec())
                                .await
                                .is_err()
                            {
                                break;
                            }
                        }
                    }
                }
            };
            tokio::join!(pump_out, pump_err);
            let code = child
                .wait()
                .await
                .ok()
                .and_then(|status| status.code())
                .unwrap_or(255);
            let _ = handle.exit_status_request(channel, code as u32).await;
            let _ = handle.eof(channel).await;
            let _ = handle.close(channel).await;
        });
        Ok(())
    }

    /// Hands the channel to `russh-sftp`'s server over a stream adapter, since a
    /// russh channel is only readable through its handler.
    async fn subsystem_request(
        &mut self,
        channel: ChannelId,
        name: &str,
        session: &mut Session,
    ) -> Result<()> {
        if name != "sftp" {
            session.channel_failure(channel)?;
            return Ok(());
        }
        let (incoming_tx, incoming_rx) = mpsc::unbounded_channel();
        let (outgoing_tx, mut outgoing_rx) = mpsc::unbounded_channel::<Vec<u8>>();
        self.sftp.insert(channel, incoming_tx);
        session.channel_success(channel)?;
        let handle = session.handle();
        tokio::spawn(async move {
            while let Some(bytes) = outgoing_rx.recv().await {
                if handle.data(channel, bytes).await.is_err() {
                    break;
                }
            }
        });
        let stream = SftpStream {
            incoming: incoming_rx,
            pending: Vec::new(),
            offset: 0,
            outgoing: outgoing_tx,
        };
        let handler = FsHandler {
            io_delay: self.sftp_delay,
            ..Default::default()
        };
        russh_sftp::server::run(stream, handler).await;
        Ok(())
    }

    async fn data(&mut self, channel: ChannelId, bytes: &[u8], _: &mut Session) -> Result<()> {
        if self.pty == Some(channel) {
            if let Some(shell) = self.shell.as_mut() {
                shell.writer.write_all(bytes)?;
            }
        } else if let Some(sender) = self.sftp.get(&channel) {
            let _ = sender.send(bytes.to_vec());
        }
        Ok(())
    }

    async fn window_change_request(
        &mut self,
        channel: ChannelId,
        columns: u32,
        rows: u32,
        _: u32,
        _: u32,
        _: &mut Session,
    ) -> Result<()> {
        if self.pty == Some(channel) {
            if let Some(shell) = self.shell.as_mut() {
                shell.master.resize(size(columns, rows))?;
            }
        }
        Ok(())
    }

    async fn channel_close(&mut self, channel: ChannelId, _: &mut Session) -> Result<()> {
        self.sftp.remove(&channel);
        if self.pty == Some(channel) {
            self.shell.take();
            self.pty = None;
            self.size = None;
        }
        Ok(())
    }
}

/// Bridges a russh server channel to the `AsyncRead + AsyncWrite` pair the SFTP
/// server loop expects. Writes go through a forwarder task so they stay ordered.
struct SftpStream {
    incoming: mpsc::UnboundedReceiver<Vec<u8>>,
    pending: Vec<u8>,
    offset: usize,
    outgoing: mpsc::UnboundedSender<Vec<u8>>,
}

impl AsyncRead for SftpStream {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        let this = self.get_mut();
        while this.offset == this.pending.len() {
            match this.incoming.poll_recv(cx) {
                Poll::Ready(Some(bytes)) => {
                    this.pending = bytes;
                    this.offset = 0;
                }
                Poll::Ready(None) => return Poll::Ready(Ok(())),
                Poll::Pending => return Poll::Pending,
            }
        }
        let available = &this.pending[this.offset..];
        let count = available.len().min(buf.remaining());
        buf.put_slice(&available[..count]);
        this.offset += count;
        Poll::Ready(Ok(()))
    }
}

impl AsyncWrite for SftpStream {
    fn poll_write(
        self: Pin<&mut Self>,
        _: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        let this = self.get_mut();
        match this.outgoing.send(buf.to_vec()) {
            Ok(()) => Poll::Ready(Ok(buf.len())),
            Err(_) => Poll::Ready(Err(std::io::Error::new(
                std::io::ErrorKind::BrokenPipe,
                "the SFTP channel is closed",
            ))),
        }
    }

    fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Poll::Ready(Ok(()))
    }

    fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}

enum OpenHandle {
    File(tokio::fs::File),
    Dir(VecDeque<SftpFile>),
}

/// Serves the real filesystem, so the checks can round-trip files they created
/// themselves in a temporary directory.
#[derive(Default)]
struct FsHandler {
    handles: HashMap<String, OpenHandle>,
    next: u64,
    io_delay: Duration,
}

impl FsHandler {
    fn insert(&mut self, handle: OpenHandle) -> String {
        self.next += 1;
        let name = format!("handle-{}", self.next);
        self.handles.insert(name.clone(), handle);
        name
    }
}

fn io_status(error: &std::io::Error) -> StatusReply {
    let code = match error.kind() {
        std::io::ErrorKind::NotFound => StatusCode::NoSuchFile,
        std::io::ErrorKind::PermissionDenied => StatusCode::PermissionDenied,
        _ => StatusCode::Failure,
    };
    code.with_message(error.to_string())
}

fn ok_status(id: u32) -> Status {
    Status {
        id,
        status_code: StatusCode::Ok,
        error_message: "Ok".to_string(),
        language_tag: "en-US".to_string(),
    }
}

impl SftpHandler for FsHandler {
    type Error = StatusReply;

    fn unimplemented(&self) -> StatusReply {
        StatusCode::OpUnsupported.into()
    }

    async fn open(
        &mut self,
        id: u32,
        filename: String,
        pflags: OpenFlags,
        attrs: FileAttributes,
    ) -> Result<SftpHandle, StatusReply> {
        let mut options = tokio::fs::OpenOptions::new();
        options.read(pflags.contains(OpenFlags::READ));
        options.write(pflags.contains(OpenFlags::WRITE));
        options.append(pflags.contains(OpenFlags::APPEND));
        if pflags.contains(OpenFlags::CREATE) {
            if pflags.contains(OpenFlags::EXCLUDE) {
                options.create_new(true);
            } else {
                options.create(true);
            }
        }
        options.truncate(pflags.contains(OpenFlags::TRUNCATE));
        if let Some(mode) = attrs.permissions {
            options.mode(mode & 0o7777);
        }
        let file = options.open(&filename).await.map_err(|e| io_status(&e))?;
        let handle = self.insert(OpenHandle::File(file));
        Ok(SftpHandle { id, handle })
    }

    async fn close(&mut self, id: u32, handle: String) -> Result<Status, StatusReply> {
        self.handles.remove(&handle);
        Ok(ok_status(id))
    }

    async fn read(
        &mut self,
        id: u32,
        handle: String,
        offset: u64,
        len: u32,
    ) -> Result<Data, StatusReply> {
        if !self.io_delay.is_zero() {
            tokio::time::sleep(self.io_delay).await;
        }
        let Some(OpenHandle::File(file)) = self.handles.get_mut(&handle) else {
            return Err(StatusCode::Failure.with_message("Unknown handle"));
        };
        file.seek(SeekFrom::Start(offset))
            .await
            .map_err(|e| io_status(&e))?;
        let mut buffer = vec![0u8; len as usize];
        let mut filled = 0;
        while filled < buffer.len() {
            let count = file
                .read(&mut buffer[filled..])
                .await
                .map_err(|e| io_status(&e))?;
            if count == 0 {
                break;
            }
            filled += count;
        }
        if filled == 0 {
            return Err(StatusCode::Eof.into());
        }
        buffer.truncate(filled);
        Ok(Data { id, data: buffer })
    }

    async fn write(
        &mut self,
        id: u32,
        handle: String,
        offset: u64,
        data: Vec<u8>,
    ) -> Result<Status, StatusReply> {
        if !self.io_delay.is_zero() {
            tokio::time::sleep(self.io_delay).await;
        }
        let Some(OpenHandle::File(file)) = self.handles.get_mut(&handle) else {
            return Err(StatusCode::Failure.with_message("Unknown handle"));
        };
        file.seek(SeekFrom::Start(offset))
            .await
            .map_err(|e| io_status(&e))?;
        file.write_all(&data).await.map_err(|e| io_status(&e))?;
        Ok(ok_status(id))
    }

    async fn lstat(&mut self, id: u32, path: String) -> Result<Attrs, StatusReply> {
        let metadata = tokio::fs::symlink_metadata(&path)
            .await
            .map_err(|e| io_status(&e))?;
        Ok(Attrs {
            id,
            attrs: FileAttributes::from(&metadata),
        })
    }

    async fn stat(&mut self, id: u32, path: String) -> Result<Attrs, StatusReply> {
        let metadata = tokio::fs::metadata(&path)
            .await
            .map_err(|e| io_status(&e))?;
        Ok(Attrs {
            id,
            attrs: FileAttributes::from(&metadata),
        })
    }

    async fn fstat(&mut self, id: u32, handle: String) -> Result<Attrs, StatusReply> {
        let Some(OpenHandle::File(file)) = self.handles.get_mut(&handle) else {
            return Err(StatusCode::Failure.with_message("Unknown handle"));
        };
        let metadata = file.metadata().await.map_err(|e| io_status(&e))?;
        Ok(Attrs {
            id,
            attrs: FileAttributes::from(&metadata),
        })
    }

    async fn opendir(&mut self, id: u32, path: String) -> Result<SftpHandle, StatusReply> {
        let mut entries = VecDeque::new();
        let mut reader = tokio::fs::read_dir(&path)
            .await
            .map_err(|e| io_status(&e))?;
        while let Some(entry) = reader.next_entry().await.map_err(|e| io_status(&e))? {
            let metadata = tokio::fs::symlink_metadata(entry.path())
                .await
                .map_err(|e| io_status(&e))?;
            let name = entry.file_name().to_string_lossy().to_string();
            entries.push_back(SftpFile::new(name, FileAttributes::from(&metadata)));
        }
        let handle = self.insert(OpenHandle::Dir(entries));
        Ok(SftpHandle { id, handle })
    }

    async fn readdir(&mut self, id: u32, handle: String) -> Result<Name, StatusReply> {
        let Some(OpenHandle::Dir(entries)) = self.handles.get_mut(&handle) else {
            return Err(StatusCode::Failure.with_message("Unknown handle"));
        };
        if entries.is_empty() {
            return Err(StatusCode::Eof.into());
        }
        Ok(Name {
            id,
            files: entries.drain(..).collect(),
        })
    }

    async fn remove(&mut self, id: u32, filename: String) -> Result<Status, StatusReply> {
        tokio::fs::remove_file(&filename)
            .await
            .map_err(|e| io_status(&e))?;
        Ok(ok_status(id))
    }

    async fn mkdir(
        &mut self,
        id: u32,
        path: String,
        _: FileAttributes,
    ) -> Result<Status, StatusReply> {
        tokio::fs::create_dir(&path)
            .await
            .map_err(|e| io_status(&e))?;
        Ok(ok_status(id))
    }

    async fn rmdir(&mut self, id: u32, path: String) -> Result<Status, StatusReply> {
        tokio::fs::remove_dir(&path)
            .await
            .map_err(|e| io_status(&e))?;
        Ok(ok_status(id))
    }

    async fn setstat(
        &mut self,
        id: u32,
        path: String,
        attrs: FileAttributes,
    ) -> Result<Status, StatusReply> {
        use std::os::unix::fs::PermissionsExt;
        if let Some(mode) = attrs.permissions {
            tokio::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode & 0o7777))
                .await
                .map_err(|error| io_status(&error))?;
        }
        if let Some(seconds) = attrs.mtime {
            let modified = std::time::UNIX_EPOCH + Duration::from_secs(seconds.into());
            let file = tokio::fs::File::open(&path)
                .await
                .map_err(|error| io_status(&error))?;
            file.into_std()
                .await
                .set_times(std::fs::FileTimes::new().set_modified(modified))
                .map_err(|error| io_status(&error))?;
        }
        Ok(ok_status(id))
    }

    async fn realpath(&mut self, id: u32, path: String) -> Result<Name, StatusReply> {
        let resolved = tokio::fs::canonicalize(&path)
            .await
            .map_err(|e| io_status(&e))?;
        Ok(Name {
            id,
            files: vec![SftpFile::dummy(resolved.to_string_lossy())],
        })
    }

    async fn rename(
        &mut self,
        id: u32,
        oldpath: String,
        newpath: String,
    ) -> Result<Status, StatusReply> {
        tokio::fs::rename(&oldpath, &newpath)
            .await
            .map_err(|e| io_status(&e))?;
        Ok(ok_status(id))
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    if std::env::args().nth(1).as_deref() == Some("--ftp") {
        let root = std::env::args_os()
            .nth(2)
            .ok_or_else(|| anyhow::anyhow!("Pass a temporary FTP fixture root."))?;
        return test_ftp::serve(root.into()).await;
    }
    let port = std::env::args()
        .nth(1)
        .map(|value| value.parse::<u16>())
        .transpose()?
        .unwrap_or(0);
    let listener = TcpListener::bind(("127.0.0.1", port)).await?;
    // Let the acceptance suite observe bytes in flight before loopback I/O finishes.
    let sftp_delay = std::env::var("SKD_FIXTURE_SFTP_DELAY_MS")
        .ok()
        .map(|value| value.parse::<u64>())
        .transpose()?
        .map(Duration::from_millis)
        .unwrap_or_default();
    let sftp_only = std::env::var_os("SKD_FIXTURE_SFTP_ONLY").is_some();
    let mut random = [0; 16];
    getrandom::fill(&mut random).map_err(|error| anyhow::anyhow!("{error}"))?;
    let password = Arc::new(
        random
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect::<String>(),
    );
    let key = PrivateKey::random(&mut safe_rng(), Algorithm::Ed25519)?;
    println!(
        "Host: {}\nUsername: skd-test\nPassword: {}\nHost key: {}",
        listener.local_addr()?,
        password,
        key.public_key().fingerprint(HashAlg::Sha256)
    );
    let forward_target = if std::env::var_os("SKD_FIXTURE_PORT_FORWARD").is_some() {
        let http = TcpListener::bind(("127.0.0.1", 0)).await?;
        let port = http.local_addr()?.port();
        println!("Forward target: {port}");
        tokio::spawn(async move {
            while let Ok((mut socket, _)) = http.accept().await {
                tokio::spawn(async move {
                    let mut request = [0; 1024];
                    if socket.read(&mut request).await.is_ok_and(|bytes| bytes > 0) {
                        let _ = socket.write_all(
                            b"HTTP/1.1 200 OK\r\nContent-Length: 13\r\nConnection: close\r\n\r\nskd forwarded"
                        ).await;
                    }
                });
            }
        });
        Some(port)
    } else {
        None
    };
    let config = Arc::new(russh::server::Config {
        auth_rejection_time: Duration::from_millis(100),
        keys: vec![key],
        ..Default::default()
    });
    loop {
        let (socket, _) = listener.accept().await?;
        let config = config.clone();
        let fixture = Fixture {
            password: password.clone(),
            sftp_delay,
            sftp_only,
            forward_target,
            pty: None,
            size: None,
            shell: None,
            sftp: HashMap::new(),
        };
        tokio::spawn(async move {
            match russh::server::run_stream(config, socket, fixture).await {
                Ok(session) => {
                    let _ = session.await;
                }
                Err(error) => eprintln!("SSH fixture: {error}"),
            }
        });
    }
}
