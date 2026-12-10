//! Local acceptance fixture. Uses ephemeral credentials and a real zsh PTY per SSH connection.
use anyhow::Result;
use portable_pty::{native_pty_system, Child, CommandBuilder, MasterPty, PtySize};
use russh::keys::{key::safe_rng, Algorithm, HashAlg, PrivateKey};
use russh::server::{Auth, ChannelOpenHandle, Handler, Msg, Session};
use russh::{Channel, ChannelId, Pty};
use std::io::{Read, Write};
use std::sync::Arc;
use std::time::Duration;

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
    channel: Option<ChannelId>,
    size: Option<PtySize>,
    shell: Option<Shell>,
}

fn size(columns: u32, rows: u32) -> PtySize {
    PtySize {
        rows: rows.clamp(1, u16::MAX.into()) as u16,
        cols: columns.clamp(1, u16::MAX.into()) as u16,
        pixel_width: 0,
        pixel_height: 0,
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

    async fn channel_open_session(
        &mut self,
        channel: Channel<Msg>,
        reply: ChannelOpenHandle,
        _: &mut Session,
    ) -> Result<()> {
        if self.channel.is_none() {
            self.channel = Some(channel.id());
            reply.accept().await;
        }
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
        self.size = Some(size(columns, rows));
        session.channel_success(channel)?;
        Ok(())
    }

    async fn shell_request(&mut self, channel: ChannelId, session: &mut Session) -> Result<()> {
        let Some(size) = self.size else {
            session.channel_failure(channel)?;
            return Ok(());
        };
        if self.shell.is_some() {
            session.channel_failure(channel)?;
            return Ok(());
        }
        let pair = native_pty_system().openpty(size)?;
        let mut command = CommandBuilder::new("/bin/zsh");
        command.args(["-f", "-i"]);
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

    async fn data(&mut self, _: ChannelId, bytes: &[u8], _: &mut Session) -> Result<()> {
        if let Some(shell) = self.shell.as_mut() {
            shell.writer.write_all(bytes)?;
        }
        Ok(())
    }

    async fn window_change_request(
        &mut self,
        _: ChannelId,
        columns: u32,
        rows: u32,
        _: u32,
        _: u32,
        _: &mut Session,
    ) -> Result<()> {
        if let Some(shell) = self.shell.as_mut() {
            shell.master.resize(size(columns, rows))?;
        }
        Ok(())
    }

    async fn channel_close(&mut self, _: ChannelId, _: &mut Session) -> Result<()> {
        self.shell.take();
        self.channel = None;
        self.size = None;
        Ok(())
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    let port = std::env::args()
        .nth(1)
        .map(|value| value.parse::<u16>())
        .transpose()?
        .unwrap_or(0);
    let listener = tokio::net::TcpListener::bind(("127.0.0.1", port)).await?;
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
            channel: None,
            size: None,
            shell: None,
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
