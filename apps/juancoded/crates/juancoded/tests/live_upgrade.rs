//! A live upgrade, end to end, against real processes.
//!
//! Boots a daemon of its own (its own port, socket and data dir, never the user's)
//! with a fake CLI in a real pty, then runs the real trigger, `juancoded upgrade`, from
//! a second copy of the binary. The questions are the ones a person who just upgraded
//! would ask: is it the same daemon, is it the new code, is my session still running,
//! does it still answer, and is its history intact. Then the safety half: an upgrade
//! onto something that is not a juancoded is refused before a pty is handed over, and
//! the session goes on answering on the old code.

#![cfg(unix)]

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use futures::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tokio_tungstenite::tungstenite::Message;

/// Generous: one fork+exec costs a quarter second on a quiet machine here and several
/// on a loaded one, and the fake CLI is a shell script.
const PATIENCE: Duration = Duration::from_secs(60);

/// Echoes, and says "esc to interrupt" so the activity classifier has something to
/// see. `read` blocks, so it is a bounded workload that ends when its pty does.
const FAKE_CLI: &str = r#"#!/bin/sh
printf 'FAKE-CLI-READY\r\n'
printf 'esc to interrupt\r\n'
while IFS= read -r line; do
  printf 'echo:%s\r\n' "$line"
  printf 'esc to interrupt\r\n'
done
"#;

/// Everything this test starts, ended on every exit path including a panic.
struct Rig {
    dir: PathBuf,
    port: u16,
    /// The daemon, or the launcher shell it runs under.
    daemon: Child,
    /// The daemon's own pid, which is `daemon`'s unless a launcher started it.
    pid: u32,
}

impl Drop for Rig {
    fn drop(&mut self) {
        let pid = self.pid as i32;
        // SAFETY: the daemon this test started, by its own run file's pid.
        unsafe {
            libc::kill(pid, libc::SIGTERM);
        }
        let deadline = Instant::now() + Duration::from_secs(10);
        while Instant::now() < deadline {
            // SAFETY: signal 0 delivers nothing; it only asks whether the pid exists.
            let gone = unsafe { libc::kill(pid, 0) } != 0;
            if matches!(self.daemon.try_wait(), Ok(Some(_))) && gone {
                break;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        // SAFETY: as above; a pid that is already gone answers ESRCH.
        unsafe {
            libc::kill(pid, libc::SIGKILL);
        }
        let _ = self.daemon.kill();
        let _ = self.daemon.wait();
        if std::thread::panicking() {
            if let Ok(log) = std::fs::read_to_string(self.dir.join("daemon.log")) {
                let tail: Vec<&str> = log.lines().rev().take(40).collect();
                eprintln!("--- daemon log tail ---");
                for line in tail.into_iter().rev() {
                    eprintln!("{line}");
                }
            }
        }
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

impl Rig {
    fn data(&self) -> PathBuf {
        self.dir.join("data")
    }

    fn env(&self, cmd: &mut Command) {
        Self::env_for(&self.dir, self.port)(cmd);
    }

    /// The daemon's whole world, and the trigger's: both must agree on the data dir,
    /// because that is where the run file and the request file live.
    fn env_for(dir: &Path, port: u16) -> impl Fn(&mut Command) {
        let dir = dir.to_path_buf();
        move |cmd: &mut Command| {
            cmd.env("JUANCODED_PORT", port.to_string())
                .env("JUANCODED_SOCKET", dir.join("d.sock"))
                .env("JUANCODED_DATA_DIR", dir.join("data"))
                .env("JUANCODE_ORACLE_DIR", dir.join("oracle"))
                .env("JUANCODE_CLAUDE_BIN", dir.join("fake-claude"))
                .env("JUANCODE_OWNER_GRACE_SECONDS", "0")
                .env_remove("JUANCODE_OWNER_PID")
                .env_remove("JUANCODED_REEXEC")
                .env_remove("JUANCODE_DATA_DIR");
        }
    }

    fn run_file(&self) -> HashMap<String, String> {
        std::fs::read_to_string(self.data().join("juancoded.run"))
            .unwrap_or_default()
            .lines()
            .filter_map(|l| l.split_once('='))
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect()
    }

    fn upgrade(&self, binary: &Path, args: &[&str]) -> std::process::Output {
        let mut cmd = Command::new(binary);
        cmd.arg("upgrade").args(args).stdin(Stdio::null());
        self.env(&mut cmd);
        cmd.output().expect("run juancoded upgrade")
    }
}

fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

fn boot() -> Rig {
    boot_with(false)
}

impl Rig {
    /// Kill the daemon the way a crash does, no shutdown path, and start one over the
    /// same data dir.
    fn crash_and_restart(&mut self) {
        self.daemon.kill().unwrap();
        self.daemon.wait().unwrap();
        self.start("juancoded-v1");
    }

    /// Start `binary` (a name in the rig's dir) and wait until it is listening.
    fn start(&mut self, binary: &str) {
        let log = std::fs::OpenOptions::new()
            .append(true)
            .open(self.dir.join("daemon.log"))
            .unwrap();
        let mut cmd = Command::new(self.dir.join(binary));
        cmd.stdin(Stdio::null())
            .stdout(log.try_clone().unwrap())
            .stderr(log);
        self.env(&mut cmd);
        self.daemon = cmd.spawn().expect("spawn daemon");
        self.pid = self.daemon.id();
        let deadline = Instant::now() + PATIENCE;
        while self.run_file().get("pid") != Some(&self.pid.to_string()) {
            assert!(Instant::now() < deadline, "the daemon never came back");
            std::thread::sleep(Duration::from_millis(50));
        }
    }
}

/// `under_launcher` starts the daemon the way `juancoded.sh persist` does: a
/// background job of a non-interactive shell, so it begins in that shell's process
/// group rather than as a group of its own.
fn boot_with(under_launcher: bool) -> Rig {
    boot_tagged(if under_launcher { "grp" } else { "upg" }, under_launcher)
}

fn boot_tagged(tag: &str, under_launcher: bool) -> Rig {
    // Short on purpose: `sun_path` is 104 bytes on macOS.
    // Tagged per test: the tests in this file run in parallel in one process.
    let dir = std::env::temp_dir().join(format!("jcd-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(dir.join("data")).unwrap();
    let dir = std::fs::canonicalize(&dir).unwrap();
    let cli = dir.join("fake-claude");
    std::fs::write(&cli, FAKE_CLI).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
    // The first image, under a name of its own, so "running the new code" is a path
    // that changed rather than an assertion.
    let v1 = dir.join("juancoded-v1");
    std::fs::copy(env!("CARGO_BIN_EXE_juancoded"), &v1).unwrap();

    let log = std::fs::File::create(dir.join("daemon.log")).unwrap();
    let port = free_port();
    let mut cmd = if under_launcher {
        let mut sh = Command::new("/bin/sh");
        sh.args(["-c", r#""$0" & wait"#]).arg(&v1);
        // A group of the launcher's own, standing in for the terminal's foreground job,
        // so signalling it cannot reach the test runner.
        std::os::unix::process::CommandExt::process_group(&mut sh, 0);
        sh
    } else {
        Command::new(&v1)
    };
    cmd.stdin(Stdio::null())
        .stdout(log.try_clone().unwrap())
        .stderr(log)
        .env("JUANCODE_BUILD_ID", "upgrade-test-v1")
        .env("JUANCODED_LOG", "info");
    let env_of = Rig::env_for(&dir, port);
    env_of(&mut cmd);
    let daemon = cmd.spawn().expect("spawn daemon");
    let pid = daemon.id();
    let mut rig = Rig {
        dir,
        port,
        daemon,
        pid,
    };

    let deadline = Instant::now() + PATIENCE;
    loop {
        let written = rig
            .run_file()
            .get("pid")
            .and_then(|p| p.parse::<u32>().ok());
        match written {
            Some(p) if !under_launcher && p == rig.daemon.id() => break,
            Some(p) if under_launcher && children_of(rig.daemon.id()).contains(&p) => {
                rig.pid = p;
                break;
            }
            _ => {}
        }
        assert!(
            Instant::now() < deadline,
            "the daemon never wrote its run file"
        );
        assert!(
            rig.daemon.try_wait().unwrap().is_none(),
            "the daemon exited while starting"
        );
        std::thread::sleep(Duration::from_millis(100));
    }
    rig
}

type Ws =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn connect(port: u16) -> Ws {
    let deadline = Instant::now() + PATIENCE;
    loop {
        match tokio_tungstenite::connect_async(format!("ws://127.0.0.1:{port}/ws")).await {
            Ok((ws, _)) => return ws,
            Err(e) if Instant::now() < deadline => {
                let _ = e;
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            Err(e) => panic!("could not connect to :{port}: {e}"),
        }
    }
}

async fn send(ws: &mut Ws, v: Value) {
    ws.send(Message::Text(v.to_string().into())).await.unwrap();
}

/// Read frames until `done` says so, accumulating every `output` and `attached`
/// scrollback for the session into one transcript. Returns the frame that satisfied it.
async fn until(
    ws: &mut Ws,
    seen: &mut String,
    mut done: impl FnMut(&Value, &str) -> bool,
) -> Value {
    let deadline = Instant::now() + PATIENCE;
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        assert!(!left.is_zero(), "timed out; transcript so far: {seen:?}");
        let Ok(Some(Ok(msg))) = tokio::time::timeout(left, ws.next()).await else {
            panic!("the socket closed or timed out; transcript so far: {seen:?}");
        };
        let Message::Text(text) = msg else { continue };
        let v: Value = serde_json::from_str(&text).unwrap();
        match v["type"].as_str() {
            Some("output") => seen.push_str(v["data"].as_str().unwrap_or_default()),
            Some("attached") => seen.push_str(v["scrollback"].as_str().unwrap_or_default()),
            _ => {}
        }
        if done(&v, seen) {
            return v;
        }
    }
}

async fn type_and_wait(ws: &mut Ws, session: &str, text: &str) {
    send(
        ws,
        json!({ "type": "input", "sessionId": session, "data": format!("{text}\r") }),
    )
    .await;
    let mut seen = String::new();
    let marker = format!("echo:{text}");
    until(ws, &mut seen, |_, s| s.contains(&marker)).await;
}

fn children_of(pid: u32) -> Vec<u32> {
    let out = Command::new("pgrep")
        .arg("-P")
        .arg(pid.to_string())
        .output()
        .expect("pgrep");
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|l| l.trim().parse().ok())
        .collect()
}

fn running_image(pid: u32) -> String {
    // Not `ps -o comm=`: an exec that keeps argv keeps argv[0], so ps still names the
    // binary the process started as. lsof's first `txt` entry is the mapped image.
    let out = Command::new("lsof")
        .args(["-p", &pid.to_string(), "-a", "-d", "txt", "-Fn"])
        .output()
        .expect("lsof");
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .find_map(|l| l.strip_prefix('n').map(str::to_string))
        .unwrap_or_default()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_upgrade_keeps_the_session_its_child_and_its_scrollback() {
    let rig = boot();
    let daemon_pid = rig.daemon.id();
    assert_eq!(
        rig.run_file()["upgrade"],
        "sigusr2",
        "the trigger must be advertised"
    );

    // A session, typed into before the swap.
    let mut ws = connect(rig.port).await;
    let cwd = rig.dir.to_string_lossy().into_owned();
    send(
        &mut ws,
        json!({ "type": "create", "provider": "claude", "cwd": cwd, "cols": 100, "rows": 30 }),
    )
    .await;
    let mut seen = String::new();
    let created = until(&mut ws, &mut seen, |v, _| v["type"] == "created").await;
    let session = created["session"]["id"].as_str().unwrap().to_string();
    until(&mut ws, &mut seen, |_, s| s.contains("FAKE-CLI-READY")).await;
    type_and_wait(&mut ws, &session, "before-swap").await;
    drop(ws);

    let kids = children_of(daemon_pid);
    assert_eq!(kids.len(), 1, "one CLI under the daemon, got {kids:?}");
    let cli_pid = kids[0];
    let started_before = rig.run_file()["started_at_ms"].clone();

    // The real trigger, run from the NEW binary: it names itself as the target.
    let v2 = rig.dir.join("juancoded-v2");
    std::fs::copy(env!("CARGO_BIN_EXE_juancoded"), &v2).unwrap();
    let out = rig.upgrade(&v2, &["--build-id", "upgrade-test-v2"]);
    assert!(
        out.status.success(),
        "upgrade failed: {}{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );

    // Same daemon, new code, new build stamp.
    assert!(rig.daemon.id() == daemon_pid);
    let run = rig.run_file();
    assert_eq!(run["pid"], daemon_pid.to_string(), "an exec keeps the pid");
    assert_ne!(
        run["started_at_ms"], started_before,
        "the new image wrote its own run file"
    );
    assert_eq!(
        run["build_id"], "upgrade-test-v2",
        "the badge must see the new build"
    );
    assert_eq!(
        running_image(daemon_pid),
        v2.to_string_lossy(),
        "pid is running the new binary"
    );

    // Same CLI, still the daemon's child: nothing was signalled.
    assert_eq!(
        children_of(daemon_pid),
        vec![cli_pid],
        "the CLI survived as the same pid"
    );

    // Still running, still answering, and the history spans the swap.
    let mut ws = connect(rig.port).await;
    send(
        &mut ws,
        json!({ "type": "attach", "sessionId": session, "cols": 100, "rows": 30 }),
    )
    .await;
    let mut history = String::new();
    let attached = until(&mut ws, &mut history, |v, _| v["type"] == "attached").await;
    assert_eq!(attached["session"]["status"], "running", "{attached}");
    assert!(
        history.contains("FAKE-CLI-READY"),
        "lost the first line: {history:?}"
    );
    assert!(
        history.contains("echo:before-swap"),
        "lost pre-swap output: {history:?}"
    );
    type_and_wait(&mut ws, &session, "after-swap").await;

    // The safety half. Not a juancoded: the probe refuses it before any pty is handed
    // over, the trigger reports the daemon's own reason, and nothing changed.
    let impostor = rig.dir.join("not-juancoded");
    std::fs::write(&impostor, "#!/bin/sh\necho hello\n").unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&impostor, std::fs::Permissions::from_mode(0o755)).unwrap();
    let started_mid = rig.run_file()["started_at_ms"].clone();
    let out = rig.upgrade(
        &v2,
        &["--binary", impostor.to_str().unwrap(), "--timeout", "60"],
    );
    let said = format!(
        "{}{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(!out.status.success(), "an impostor must be refused: {said}");
    assert!(
        said.contains("cannot adopt"),
        "the daemon's reason reaches the trigger: {said}"
    );
    assert_eq!(
        rig.run_file()["started_at_ms"],
        started_mid,
        "no exec happened"
    );
    assert_eq!(children_of(daemon_pid), vec![cli_pid]);
    type_and_wait(&mut ws, &session, "after-refusal").await;
}

/// Everything the CLI was typed, one line per Enter.
fn typed(rig: &Rig) -> Vec<String> {
    std::fs::read_to_string(rig.dir.join("typed.log"))
        .unwrap_or_default()
        .lines()
        .map(str::to_string)
        .collect()
}

/// juancode-2jso.7: a crash while one message is being typed and another waits behind
/// it. The first may already be in the box, so it is reported and never typed again;
/// the second is typed once the session wakes, once.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_crash_mid_delivery_reports_that_message_and_types_only_the_one_behind_it() {
    let mut rig = boot_tagged("crash", false);
    // Takes what it is typed and never answers, which keeps a delivery in flight.
    let cli = rig.dir.join("fake-claude");
    std::fs::write(
        &cli,
        "#!/bin/sh\nprintf 'FAKE-CLI-READY\\r\\n'\nexec sleep 300\n",
    )
    .unwrap();

    let mut ws = connect(rig.port).await;
    let cwd = rig.dir.to_string_lossy().into_owned();
    send(
        &mut ws,
        json!({ "type": "create", "provider": "claude", "cwd": cwd, "cols": 100, "rows": 30 }),
    )
    .await;
    let mut seen = String::new();
    let created = until(&mut ws, &mut seen, |v, _| v["type"] == "created").await;
    let session = created["session"]["id"].as_str().unwrap().to_string();
    send(
        &mut ws,
        json!({ "type": "subscribeQueue", "sessionId": session }),
    )
    .await;
    for text in ["in the box", "still waiting"] {
        send(
            &mut ws,
            json!({ "type": "queueMessage", "sessionId": session, "text": text }),
        )
        .await;
    }
    until(&mut ws, &mut seen, |v, seen| {
        v["type"] == "output" && seen.contains("in the box")
    })
    .await;
    drop(ws);

    let log = rig.dir.join("typed.log");
    std::fs::write(
        &cli,
        format!(
            "#!/bin/sh\nprintf 'FAKE-CLI-READY\\r\\n'\nwhile IFS= read -r line; do\n  \
             printf '%s\\n' \"$line\" >> '{}'\n  \
             printf '\\033[2J\\033[Hanswered\\r\\nesc to interrupt\\r\\n'\ndone\n",
            log.display()
        ),
    )
    .unwrap();
    rig.crash_and_restart();

    // Both the app and the sidecar behind it hear about the first message.
    for _ in 0..2 {
        let mut ws = connect(rig.port).await;
        let stuck = until(&mut ws, &mut seen, |v, _| v["type"] == "stuck").await;
        assert_eq!(stuck["kind"], "undelivered");
        assert_eq!(stuck["sessionId"], session.as_str());
        assert!(stuck["advice"].as_str().unwrap().contains("in the box"));
    }
    let mut ws = connect(rig.port).await;
    send(
        &mut ws,
        json!({ "type": "reactivate", "sessionId": session, "cols": 100, "rows": 30 }),
    )
    .await;
    let deadline = Instant::now() + PATIENCE;
    while typed(&rig).is_empty() {
        assert!(Instant::now() < deadline, "the waiting message never came");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    // Long enough for a second delivery, had anything been left to deliver.
    tokio::time::sleep(Duration::from_secs(3)).await;
    let typed = typed(&rig);
    assert_eq!(typed.len(), 1, "{typed:?}");
    assert!(typed[0].contains("still waiting"), "{typed:?}");
}

/// juancode-epp0: the daemon forgot an Assistant chat's picked model with its memory.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_assistant_chat_keeps_its_picked_model_across_a_restart() {
    let mut rig = boot_tagged("model", false);
    let argv = rig.dir.join("typed.log");
    std::fs::write(
        rig.dir.join("fake-claude"),
        format!(
            "#!/bin/sh\necho \"$*\" >> '{}'\nprintf 'FAKE-CLI-READY\\r\\n'\nexec sleep 300\n",
            argv.display()
        ),
    )
    .unwrap();
    std::fs::create_dir_all(rig.dir.join("oracle")).unwrap();

    let mut ws = connect(rig.port).await;
    let mut seen = String::new();
    let mut ids = Vec::new();
    for cwd in [rig.dir.join("oracle"), rig.dir.clone()] {
        send(
            &mut ws,
            json!({ "type": "create", "provider": "claude", "cwd": cwd, "model": "sonnet",
                    "cols": 100, "rows": 30 }),
        )
        .await;
        let created = until(&mut ws, &mut seen, |v, _| v["type"] == "created").await;
        ids.push(created["session"]["id"].as_str().unwrap().to_string());
    }
    drop(ws);
    rig.crash_and_restart();
    std::fs::write(&argv, "").unwrap();

    let mut ws = connect(rig.port).await;
    for (id, model) in ids.iter().zip([true, false]) {
        send(
            &mut ws,
            json!({ "type": "reactivate", "sessionId": id, "cols": 100, "rows": 30 }),
        )
        .await;
        let deadline = Instant::now() + PATIENCE;
        let line = loop {
            if let Some(line) = typed(&rig).into_iter().find(|l| l.contains(id.as_str())) {
                break line;
            }
            assert!(Instant::now() < deadline, "the CLI never started");
            tokio::time::sleep(Duration::from_millis(50)).await;
        };
        assert!(line.contains("--resume"), "{line}");
        assert_eq!(line.contains("--model sonnet"), model, "{line}");
    }
}

/// juancode-wz3m: `juancode.sh watch` started a persistent daemon inside the watcher's
/// process group, so a ctrl-c on the watcher (SIGINT to the group) or its `kill 0`
/// teardown (SIGTERM to the group) ended the daemon and every session it carried.
/// A daemon launched to outlive the app leaves that group at boot.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_signal_to_the_launchers_process_group_does_not_end_a_persistent_daemon() {
    let rig = boot_with(true);
    let launcher = rig.daemon.id();
    assert_ne!(
        rig.pid, launcher,
        "the daemon runs under the launcher shell"
    );

    let mut ws = connect(rig.port).await;
    let cwd = rig.dir.to_string_lossy().into_owned();
    send(
        &mut ws,
        json!({ "type": "create", "provider": "claude", "cwd": cwd, "cols": 100, "rows": 30 }),
    )
    .await;
    let mut seen = String::new();
    let created = until(&mut ws, &mut seen, |v, _| v["type"] == "created").await;
    let session = created["session"]["id"].as_str().unwrap().to_string();
    until(&mut ws, &mut seen, |_, s| s.contains("FAKE-CLI-READY")).await;
    type_and_wait(&mut ws, &session, "before-signal").await;
    drop(ws);
    let cli = children_of(rig.pid);
    assert_eq!(cli.len(), 1, "one CLI under the daemon, got {cli:?}");

    // What a ctrl-c on the launching terminal and the watcher's teardown send.
    for sig in [libc::SIGINT, libc::SIGTERM] {
        // SAFETY: the launcher's own group, which `process_group(0)` made for it.
        unsafe {
            libc::killpg(launcher as libc::pid_t, sig);
        }
    }
    // The shutdown it would have started takes well under this.
    tokio::time::sleep(Duration::from_secs(3)).await;

    // SAFETY: signal 0 delivers nothing; it only asks whether the pid exists.
    assert_eq!(
        unsafe { libc::kill(rig.pid as libc::pid_t, 0) },
        0,
        "the daemon died with its launcher's group"
    );
    assert_eq!(children_of(rig.pid), cli, "the CLI is the same live child");
    let mut ws = connect(rig.port).await;
    send(
        &mut ws,
        json!({ "type": "attach", "sessionId": session, "cols": 100, "rows": 30 }),
    )
    .await;
    let mut history = String::new();
    let attached = until(&mut ws, &mut history, |v, _| v["type"] == "attached").await;
    assert_eq!(attached["session"]["status"], "running", "{attached}");
    type_and_wait(&mut ws, &session, "after-signal").await;
}
