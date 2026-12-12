use super::*;
use std::path::PathBuf;
use std::time::Duration;

const PTY_TEST_TIMEOUT: Duration = Duration::from_secs(5);

struct IsolatedPty {
    session: PtySession,
    histfile: PathBuf,
    _dir: tempfile::TempDir,
}

impl Drop for IsolatedPty {
    fn drop(&mut self) {
        self.session.cancel.cancel();
    }
}

fn isolated_local_pty(shell: &str) -> IsolatedPty {
    isolated_local_pty_in(shell, None)
}

fn isolated_local_pty_in(shell: &str, initial_directory: Option<&Path>) -> IsolatedPty {
    let dir = tempfile::tempdir().expect("isolated shell home");
    let histfile = dir.path().join(".zsh_history");
    std::fs::write(&histfile, "").expect("isolated histfile");
    let hist = histfile.to_string_lossy().to_string();
    let home = dir.path().to_string_lossy().to_string();
    let session = spawn_local_pty_session(
        shell.to_string(),
        80,
        24,
        initial_directory,
        &[
            // Exercise skd's real startup wrappers without loading personal
            // shell plugins, startup commands, or history from this Mac.
            ("HOME".to_string(), home.clone()),
            ("SKD_USER_HOME".to_string(), home.clone()),
            ("SKD_USER_ZDOTDIR".to_string(), home),
            ("HISTFILE".to_string(), hist.clone()),
            ("SKD_USER_HISTFILE".to_string(), hist),
        ],
    )
    .expect("failed to create isolated local PTY");
    IsolatedPty {
        session,
        histfile,
        _dir: dir,
    }
}

async fn collect_until(session: &PtySession, expected: &str, timeout: Duration) -> String {
    let deadline = tokio::time::Instant::now() + timeout;
    let mut output = String::new();
    while tokio::time::Instant::now() < deadline {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        let data = {
            let mut rx = session.output_rx.lock().await;
            tokio::time::timeout(remaining, rx.recv()).await
        };
        match data {
            Ok(Some(bytes)) => {
                output.push_str(&String::from_utf8_lossy(&bytes));
                if output.contains(expected) {
                    break;
                }
            }
            _ => break,
        }
    }
    output
}

async fn wait_for_shell_prompt(session: &PtySession) {
    let output = collect_until(session, "\x1b]633;A\x07", PTY_TEST_TIMEOUT).await;
    assert!(
        output.contains("\x1b]633;A\x07"),
        "shell did not finish starting: {output:?}"
    );
}

async fn wait_for_output_backpressure(session: &PtySession) {
    tokio::time::timeout(PTY_TEST_TIMEOUT, async {
        loop {
            let full = {
                let rx = session.output_rx.lock().await;
                rx.len() == rx.max_capacity()
            };
            if full {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("bulk output did not fill the PTY output channel");
}

#[tokio::test]
async fn create_local_pty_session_produces_output() {
    let isolated = isolated_local_pty("/bin/zsh");
    let session = &isolated.session;

    wait_for_shell_prompt(session).await;

    // The echoed input does not contain the assembled result, so only
    // actual command execution can satisfy the assertion.
    session
        .input_tx
        .send(b"printf 'LOCAL_%s\\n' 'PTY_TEST'\n".to_vec())
        .await
        .expect("failed to send input");

    let output = collect_until(session, "LOCAL_PTY_TEST", PTY_TEST_TIMEOUT).await;
    session.cancel.cancel();
    assert!(
        output.contains("LOCAL_PTY_TEST"),
        "expected command output LOCAL_PTY_TEST, got: {output:?}"
    );
}

#[tokio::test]
async fn local_pty_starts_in_the_requested_directory() {
    let temp = tempfile::tempdir().unwrap();
    let directory = temp.path().join("项目 'one' #100%");
    std::fs::create_dir(&directory).unwrap();
    let isolated = isolated_local_pty_in("/bin/zsh", Some(&directory));
    let session = &isolated.session;
    wait_for_shell_prompt(session).await;

    session
        .input_tx
        .send(b"printf '\\036'; pwd -P; printf '\\037'\n".to_vec())
        .await
        .unwrap();
    let output = collect_until(session, "\x1f", PTY_TEST_TIMEOUT).await;
    let expected = format!(
        "\x1e{}\r\n\x1f",
        directory.canonicalize().unwrap().display()
    );
    assert!(
        output.contains(&expected),
        "unexpected shell output: {output:?}"
    );
}

#[test]
fn missing_starting_directory_does_not_fall_back_to_home() {
    let temp = tempfile::tempdir().unwrap();
    let error = create_local_pty_session(80, 24, Some(&temp.path().join("missing")))
        .err()
        .expect("a missing directory should fail PTY creation");
    assert_eq!(error.to_string(), "Starting directory is unavailable");
}

#[tokio::test]
async fn cancelling_local_pty_session_closes_output_channel() {
    let isolated = isolated_local_pty("/bin/zsh");
    let session = &isolated.session;

    session.cancel.cancel();
    let closed = tokio::time::timeout(PTY_TEST_TIMEOUT, async {
        let mut output_rx = session.output_rx.lock().await;
        while output_rx.recv().await.is_some() {}
    })
    .await;

    assert!(
        closed.is_ok(),
        "local PTY reader did not exit after session cancellation"
    );
}

#[tokio::test]
async fn local_pty_reader_recovers_from_output_backpressure() {
    const OUTPUT_BYTES: usize = 3 * 1024 * 1024;

    let isolated = isolated_local_pty("/bin/zsh");
    let session = &isolated.session;
    wait_for_shell_prompt(session).await;
    session
        .input_tx
        .send(
            format!(
                "printf '\\036'; head -c {OUTPUT_BYTES} /dev/zero | tr '\\000' x; printf '\\037'\n"
            )
            .into_bytes(),
        )
        .await
        .expect("failed to start bulk-output command");

    wait_for_output_backpressure(session).await;
    let output = collect_until(session, "\x1f", PTY_TEST_TIMEOUT).await;
    session.cancel.cancel();

    // Frame the payload so input echo, prompt escapes, and terminal newline
    // conversion cannot disguise lost or duplicated output bytes.
    let payload = output
        .split_once('\x1e')
        .and_then(|(_, rest)| rest.split_once('\x1f'))
        .map(|(payload, _)| payload)
        .expect("bulk command did not finish its framed output after backpressure");
    assert_eq!(payload.len(), OUTPUT_BYTES);
    assert!(payload.bytes().all(|byte| byte == b'x'));
}

#[tokio::test]
async fn cancelling_local_pty_reader_releases_output_backpressure() {
    const OUTPUT_BYTES: usize = 3 * 1024 * 1024;

    let isolated = isolated_local_pty("/bin/zsh");
    let session = &isolated.session;
    wait_for_shell_prompt(session).await;
    session
        .input_tx
        .send(format!("yes x | head -c {OUTPUT_BYTES}\n").into_bytes())
        .await
        .expect("failed to start bulk-output command");

    wait_for_output_backpressure(session).await;
    session.cancel.cancel();

    let closed = tokio::time::timeout(PTY_TEST_TIMEOUT, async {
        let mut output_rx = session.output_rx.lock().await;
        while output_rx.recv().await.is_some() {}
    })
    .await;

    assert!(
        closed.is_ok(),
        "local PTY reader remained blocked by a full output channel"
    );
}

#[tokio::test]
async fn exiting_local_shell_closes_output_without_masking_eof() {
    let isolated = isolated_local_pty("/bin/zsh");
    let session = &isolated.session;
    wait_for_shell_prompt(session).await;
    session
        .input_tx
        .send(b"exit\n".to_vec())
        .await
        .expect("failed to exit local shell");

    // Measure shutdown after startup has completed, rather than charging
    // shell initialization and machine load against a one-second deadline.
    tokio::time::timeout(PTY_TEST_TIMEOUT, async {
        let mut output_rx = session.output_rx.lock().await;
        while output_rx.recv().await.is_some() {}
    })
    .await
    .expect("local shell exit did not close its output channel");

    assert!(
        !session.cancel.is_cancelled(),
        "natural EOF must remain distinguishable from an explicit session close"
    );
}

async fn assert_shell_reports_changed_cwd(shell: &str) {
    if !std::path::Path::new(shell).exists() {
        return;
    }
    let target = tempfile::Builder::new()
        .prefix("skd cwd 100%;项目.")
        .tempdir()
        .expect("failed to create cwd test directory");
    let target_path = target.path().to_string_lossy().to_string();
    let escaped_target = target_path.replace('\\', "\\\\").replace(';', "\\x3b");
    let expected = format!("\x1b]633;P;Cwd={escaped_target}\x07");
    let isolated = isolated_local_pty(shell);
    let session = &isolated.session;

    let initial = collect_until(session, "\x1b]633;P;Cwd=", Duration::from_secs(5)).await;
    assert!(
        initial.contains("\x1b]633;P;Cwd="),
        "expected initial cwd report from {shell}, got: {initial:?}"
    );

    let quoted = target_path.replace('\'', "'\\''");
    session
        .input_tx
        .send(format!("cd -- '{quoted}'\n").into_bytes())
        .await
        .expect("failed to send cd command");
    let output = collect_until(session, &expected, Duration::from_secs(5)).await;
    assert!(
        output.contains(&expected),
        "expected cwd report {expected:?} from {shell}, got: {output:?}"
    );

    session
        .input_tx
        .send(b"cd -- '/definitely/missing/skd-cwd-test'\n".to_vec())
        .await
        .expect("failed to send failing cd command");
    let failed_cd_output = collect_until(session, &expected, Duration::from_secs(5)).await;
    session.cancel.cancel();
    assert!(
        failed_cd_output.contains(&expected),
        "failed cd should keep the previous cwd in {shell}, got: {failed_cd_output:?}"
    );
}

#[tokio::test]
async fn bash_shell_integration_reports_changed_cwd() {
    assert_shell_reports_changed_cwd("/bin/bash").await;
}

#[tokio::test]
async fn zsh_shell_integration_reports_changed_cwd() {
    assert_shell_reports_changed_cwd("/bin/zsh").await;
}

async fn assert_shell_reports_command_lifecycle(shell: &str) {
    if !std::path::Path::new(shell).exists() {
        return;
    }
    let isolated = isolated_local_pty(shell);
    let session = &isolated.session;

    let initial = collect_until(session, "\x1b]633;P;Cwd=", Duration::from_secs(5)).await;
    assert!(
        initial.contains("\x1b]633;P;Cwd="),
        "expected initial cwd report from {shell}, got: {initial:?}"
    );

    session
        .input_tx
        .send(b"true\n".to_vec())
        .await
        .expect("failed to send true command");

    let started = "\x1b]633;C\x07";
    let mut output = collect_until(session, started, Duration::from_secs(5)).await;
    assert!(
        output.contains(started),
        "expected command-start OSC 633;C from {shell}, got: {output:?}"
    );

    if !output.contains("\x1b]633;D") && !output.contains("\x1b]633;A\x07") {
        output.push_str(&collect_until(session, "\x1b]633;D", Duration::from_secs(5)).await);
    }
    session.cancel.cancel();
    assert!(
        output.contains("\x1b]633;D") || output.contains("\x1b]633;A\x07"),
        "expected command-finish OSC 633;D or 633;A from {shell}, got: {output:?}"
    );
}

#[tokio::test]
async fn bash_shell_integration_reports_command_lifecycle() {
    assert_shell_reports_command_lifecycle("/bin/bash").await;
}

#[tokio::test]
async fn zsh_shell_integration_reports_command_lifecycle() {
    assert_shell_reports_command_lifecycle("/bin/zsh").await;
}

#[tokio::test]
async fn zsh_pty_histfile_is_not_integration_dir() {
    if !std::path::Path::new("/bin/zsh").exists() {
        return;
    }
    let isolated = isolated_local_pty("/bin/zsh");
    let expected_histfile = isolated.histfile.to_string_lossy().to_string();
    let session = &isolated.session;
    let _ = collect_until(session, "\x1b]633;P;Cwd=", Duration::from_secs(5)).await;
    session
        .input_tx
        .send(b"print -r -- \"$HISTFILE\"\n".to_vec())
        .await
        .unwrap();
    let output = collect_until(session, ".zsh_history", Duration::from_secs(5)).await;
    session.cancel.cancel();
    assert!(
        output.contains(&expected_histfile),
        "expected HISTFILE {expected_histfile}, got: {output:?}"
    );
    assert!(
        !output.contains("skd-shell."),
        "HISTFILE must not be inside the integration temp dir, got: {output:?}"
    );
}
