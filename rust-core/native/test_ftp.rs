//! Loopback FTP fixture for native acceptance checks. Files live under the caller's temporary root.
use anyhow::{anyhow, Result};
use std::path::{Component, Path, PathBuf};
use tokio::fs;
use tokio::io::{self, AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};

pub async fn serve(root: PathBuf) -> Result<()> {
    let root = fs::canonicalize(root).await?;
    let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
    println!("Host: {}", listener.local_addr()?);
    loop {
        let (stream, _) = listener.accept().await?;
        let root = root.clone();
        tokio::spawn(async move {
            if let Err(error) = session(stream, &root).await {
                eprintln!("FTP fixture: {error}");
            }
        });
    }
}

async fn session(stream: TcpStream, root: &Path) -> Result<()> {
    let (read, mut write) = stream.into_split();
    let mut lines = BufReader::new(read).lines();
    let mut listener: Option<TcpListener> = None;
    let mut rename = None;
    write.write_all(b"220 skd FTP fixture\r\n").await?;
    while let Some(line) = lines.next_line().await? {
        let (command, argument) = line.split_once(' ').unwrap_or((&line, ""));
        let response = match command {
            "USER" => "331 Password required",
            "PASS" => "230 Logged in",
            "TYPE" => "200 Binary",
            "QUIT" => {
                write.write_all(b"221 Bye\r\n").await?;
                return Ok(());
            }
            "PASV" | "EPSV" => {
                let data = TcpListener::bind(("127.0.0.1", 0)).await?;
                let port = data.local_addr()?.port();
                listener = Some(data);
                let reply = if command == "PASV" {
                    format!(
                        "227 Entering Passive Mode (127,0,0,1,{},{})\r\n",
                        port / 256,
                        port % 256
                    )
                } else {
                    format!("229 Entering Extended Passive Mode (|||{port}|)\r\n")
                };
                write.write_all(reply.as_bytes()).await?;
                continue;
            }
            "LIST" | "STOR" | "RETR" => {
                let Some(data) = listener.take() else {
                    write
                        .write_all(b"425 Open a data connection first\r\n")
                        .await?;
                    continue;
                };
                let path = fixture_path(root, argument)?;
                write.write_all(b"150 Data connection ready\r\n").await?;
                let (mut data, _) = data.accept().await?;
                let result = transfer(command, &path, &mut data).await;
                drop(data);
                if result.is_ok() {
                    "226 Transfer complete"
                } else {
                    "550 File unavailable"
                }
            }
            "MKD" => {
                if fs::create_dir(fixture_path(root, argument)?).await.is_ok() {
                    "257 Directory created"
                } else {
                    "550 Cannot create directory"
                }
            }
            "RNFR" => {
                rename = Some(fixture_path(root, argument)?);
                "350 Supply new name"
            }
            "RNTO" => {
                if let Some(from) = rename.take() {
                    if fs::rename(from, fixture_path(root, argument)?)
                        .await
                        .is_ok()
                    {
                        "250 Renamed"
                    } else {
                        "550 Cannot rename"
                    }
                } else {
                    "503 Supply old name first"
                }
            }
            "DELE" => {
                if fs::remove_file(fixture_path(root, argument)?).await.is_ok() {
                    "250 Deleted"
                } else {
                    "550 Cannot delete file"
                }
            }
            "RMD" => {
                if fs::remove_dir(fixture_path(root, argument)?).await.is_ok() {
                    "250 Deleted"
                } else {
                    "550 Cannot delete directory"
                }
            }
            _ => "502 Command not supported",
        };
        write
            .write_all(format!("{response}\r\n").as_bytes())
            .await?;
    }
    Ok(())
}

fn fixture_path(root: &Path, path: &str) -> Result<PathBuf> {
    let mut result = root.to_path_buf();
    for part in Path::new(path).components() {
        match part {
            Component::RootDir | Component::CurDir => {}
            Component::Normal(name) => result.push(name),
            _ => return Err(anyhow!("FTP fixture path must stay under its root")),
        }
    }
    Ok(result)
}

async fn transfer(command: &str, path: &Path, data: &mut TcpStream) -> io::Result<()> {
    match command {
        "LIST" => {
            let mut entries = fs::read_dir(path).await?;
            while let Some(entry) = entries.next_entry().await? {
                let metadata = entry.metadata().await?;
                let kind = if metadata.is_dir() { 'd' } else { '-' };
                let size = metadata.len();
                let name = entry.file_name();
                let name = name.to_string_lossy();
                data.write_all(
                    format!("{kind}rwxr-xr-x 1 owner group {size} Jan 01 2026 {name}\r\n")
                        .as_bytes(),
                )
                .await?;
            }
        }
        "STOR" => {
            let mut file = fs::File::create(path).await?;
            io::copy(data, &mut file).await?;
        }
        "RETR" => {
            let mut file = fs::File::open(path).await?;
            io::copy(&mut file, data).await?;
        }
        _ => unreachable!(),
    }
    Ok(())
}
