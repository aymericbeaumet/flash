//! Process primitives: bounded subprocess capture under
//! [`run_command`](crate::run_command). The capture layer stays public for
//! plugins whose invocation shape the high-level runner cannot express — tmux
//! builds its own `Command` with a deliberately unsandboxed environment and
//! custom output budgets. A process tree comes from
//! [`sys::process_parents`](crate::sys::process_parents), so plugins never
//! fork `/bin/ps`.
//!
//! For capture, both output streams are drained concurrently. A timeout, a
//! read failure, or either stream exceeding its byte budget kills the
//! subprocess's entire process group so descendants cannot retain the pipes
//! and strand the plugin.

use std::collections::BTreeMap;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::ExitStatus;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use tokio::process::{Child, Command};
use tokio::sync::watch;
use tokio::task::JoinHandle;

pub const TIMEOUT_STATUS: i32 = 124;
pub const OUTPUT_LIMIT_STATUS: i32 = 125;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Stream {
    Stdout,
    Stderr,
}

impl Stream {
    fn label(self) -> &'static str {
        match self {
            Self::Stdout => "stdout",
            Self::Stderr => "stderr",
        }
    }
}

#[derive(Debug)]
pub enum CaptureError {
    Spawn(io::Error),
    Stdin(io::Error),
    Wait(io::Error),
    Read { stream: Stream, source: io::Error },
    Task { name: &'static str },
    Timeout { timeout: Duration },
    OutputLimit { stream: Stream, limit: usize },
}

impl CaptureError {
    /// A content-free diagnostic: it identifies only the failure class, stream,
    /// configured budget, and OS error number. It never includes argv, output,
    /// stdin, paths, tokens, or other command-owned text.
    pub fn diagnostic(&self) -> String {
        match self {
            Self::Spawn(error) => {
                format!("subprocess spawn failed os_error={}", os_error_code(error))
            }
            Self::Stdin(error) => format!(
                "subprocess stdin write failed os_error={}",
                os_error_code(error)
            ),
            Self::Wait(error) => {
                format!("subprocess wait failed os_error={}", os_error_code(error))
            }
            Self::Read { stream, source } => format!(
                "subprocess {} read failed os_error={}",
                stream.label(),
                os_error_code(source)
            ),
            Self::Task { name } => format!("subprocess {name} task failed"),
            Self::Timeout { timeout } => {
                format!("subprocess timed out timeout_ms={}", timeout.as_millis())
            }
            Self::OutputLimit { stream, limit } => {
                format!("subprocess {} exceeded limit_bytes={limit}", stream.label())
            }
        }
    }

    pub fn status(&self) -> i32 {
        match self {
            Self::Timeout { .. } => TIMEOUT_STATUS,
            Self::OutputLimit { .. } => OUTPUT_LIMIT_STATUS,
            _ => -1,
        }
    }
}

fn os_error_code(error: &io::Error) -> String {
    error
        .raw_os_error()
        .map(|code| code.to_string())
        .unwrap_or_else(|| "none".to_string())
}

#[derive(Debug)]
pub struct CaptureOutput {
    pub status: ExitStatus,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}

/// Spawn and capture `command` under a single wall-clock budget.
///
/// `stdin` is owned so its write can run concurrently with both output
/// readers. Callers must bound it before invoking this function.
pub async fn capture(
    command: &mut Command,
    stdin: Option<Vec<u8>>,
    timeout: Duration,
    stdout_limit: usize,
    stderr_limit: usize,
) -> Result<CaptureOutput, CaptureError> {
    command
        .stdin(if stdin.is_some() {
            std::process::Stdio::piped()
        } else {
            std::process::Stdio::null()
        })
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true)
        // A dedicated group lets timeout/overflow termination include any
        // descendants that inherited stdout/stderr.
        .process_group(0);

    let mut child = command.spawn().map_err(CaptureError::Spawn)?;
    let stdout = child
        .stdout
        .take()
        .expect("bounded capture configured stdout as piped");
    let stderr = child
        .stderr
        .take()
        .expect("bounded capture configured stderr as piped");
    let mut stdout_task = tokio::spawn(read_bounded(stdout, Stream::Stdout, stdout_limit));
    let mut stderr_task = tokio::spawn(read_bounded(stderr, Stream::Stderr, stderr_limit));
    let mut stdin_task = stdin.map(|input| {
        let mut pipe = child
            .stdin
            .take()
            .expect("bounded capture configured stdin as piped");
        tokio::spawn(async move {
            pipe.write_all(&input).await?;
            pipe.shutdown().await
        })
    });

    let result = tokio::time::timeout(timeout, async {
        let stdout = await_reader(&mut stdout_task, Stream::Stdout);
        let stderr = await_reader(&mut stderr_task, Stream::Stderr);
        let stdin = await_stdin(&mut stdin_task);
        let (stdout, stderr, ()) = tokio::try_join!(stdout, stderr, stdin)?;
        // Reap only after both pipes close. Until then the unreaped child keeps
        // its pid/process-group id reserved, so an overflow cannot race pid
        // reuse before `terminate` targets the group.
        let status = child.wait().await.map_err(CaptureError::Wait)?;
        Ok(CaptureOutput {
            status,
            stdout,
            stderr,
        })
    })
    .await;

    match result {
        Ok(Ok(output)) => Ok(output),
        Ok(Err(error)) => {
            terminate(&mut child).await;
            stdout_task.abort();
            stderr_task.abort();
            if let Some(task) = stdin_task {
                task.abort();
            }
            Err(error)
        }
        Err(_) => {
            terminate(&mut child).await;
            stdout_task.abort();
            stderr_task.abort();
            if let Some(task) = stdin_task {
                task.abort();
            }
            Err(CaptureError::Timeout { timeout })
        }
    }
}

async fn await_reader(
    task: &mut JoinHandle<Result<Vec<u8>, CaptureError>>,
    stream: Stream,
) -> Result<Vec<u8>, CaptureError> {
    task.await.map_err(|_| CaptureError::Task {
        name: stream.label(),
    })?
}

async fn await_stdin(
    task: &mut Option<JoinHandle<Result<(), io::Error>>>,
) -> Result<(), CaptureError> {
    let Some(task) = task else {
        return Ok(());
    };
    task.await
        .map_err(|_| CaptureError::Task { name: "stdin" })?
        .map_err(CaptureError::Stdin)
}

async fn read_bounded<R>(
    mut reader: R,
    stream: Stream,
    limit: usize,
) -> Result<Vec<u8>, CaptureError>
where
    R: AsyncRead + Unpin,
{
    let mut output = Vec::with_capacity(limit.min(64 * 1024));
    let mut buffer = [0_u8; 16 * 1024];
    loop {
        // Read at most one byte beyond the remaining budget. That detects an
        // overflow without temporarily allocating an attacker-controlled tail.
        let read_limit = limit.saturating_sub(output.len()).saturating_add(1);
        let size = read_limit.min(buffer.len());
        let read = reader
            .read(&mut buffer[..size])
            .await
            .map_err(|source| CaptureError::Read { stream, source })?;
        if read == 0 {
            return Ok(output);
        }
        let remaining = limit.saturating_sub(output.len());
        if read > remaining {
            return Err(CaptureError::OutputLimit { stream, limit });
        }
        output.extend_from_slice(&buffer[..read]);
    }
}

async fn terminate(child: &mut Child) {
    if let Some(group) = child.id().and_then(|pid| i32::try_from(pid).ok()) {
        let _ = nix::sys::signal::killpg(
            nix::unistd::Pid::from_raw(group),
            nix::sys::signal::Signal::SIGKILL,
        );
    }
    let _ = child.start_kill();
    let _ = tokio::time::timeout(Duration::from_secs(1), child.wait()).await;
}

/// Default output tail budget (16 KiB) shared by monitor and startup steps.
pub const STEP_OUTPUT_LIMIT: usize = 16 * 1024;
/// Default SIGTERM-to-SIGKILL grace period when stopping a step's process group.
pub const STEP_KILL_GRACE: Duration = Duration::from_secs(5);
/// Default output drain grace period after a step leader exits normally.
pub const STEP_DRAIN_GRACE: Duration = Duration::from_secs(1);

/// The last `limit` bytes written by a step (stdout and stderr combined),
/// trimmed to whole lines after overflowing.
#[derive(Clone, Debug)]
pub struct StepOutputTail {
    limit: usize,
    bytes: Vec<u8>,
    overflowed: bool,
}

impl StepOutputTail {
    pub fn new(limit: usize) -> Self {
        Self {
            limit,
            bytes: Vec::new(),
            overflowed: false,
        }
    }

    pub fn byte_count(&self) -> usize {
        self.bytes.len()
    }

    pub fn append(&mut self, data: &[u8]) {
        if self.limit == 0 {
            if !data.is_empty() {
                self.overflowed = true;
            }
            return;
        }
        self.bytes.extend_from_slice(data);
        if self.bytes.len() > self.limit {
            let excess = self.bytes.len() - self.limit;
            self.bytes.drain(..excess);
            self.overflowed = true;
        }
    }

    /// The decoded UTF-8 tail, dropping a leading partial line if the buffer
    /// overflowed and trimming leading/trailing whitespace.
    pub fn text(&self) -> String {
        let mut kept: &[u8] = &self.bytes;
        if self.overflowed
            && let Some(pos) = kept.iter().position(|&b| b == b'\n')
        {
            kept = &kept[pos + 1..];
        }
        String::from_utf8_lossy(kept).trim().to_owned()
    }
}

/// How one monitor or startup step ended.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StepResult {
    Succeeded,
    Exited(i32),
    Killed(i32),
    TimedOut,
    NotStarted(String),
    CommandFailed,
    Cancelled(String),
}

impl StepResult {
    /// Human-readable failure reason matching Flash's canonical wording;
    /// `None` when the step succeeded.
    pub fn failure(&self, timeout_seconds: u64) -> Option<String> {
        match self {
            Self::Succeeded => None,
            Self::Exited(status) => Some(format!("exited {status}")),
            Self::Killed(signal) => Some(format!("was killed by signal {signal}")),
            Self::TimedOut => Some(format!("timed out after {timeout_seconds} s")),
            Self::NotStarted(reason) => Some(format!("did not start: {reason}")),
            Self::CommandFailed => Some("failed".to_owned()),
            Self::Cancelled(reason) => Some(format!("was stopped: {reason}")),
        }
    }
}

/// Configuration for running one executable step in its own process group.
#[derive(Clone, Debug)]
pub struct StepOptions {
    pub timeout: Duration,
    pub kill_grace: Duration,
    pub drain_grace: Duration,
    pub output_limit: usize,
    pub working_dir: Option<PathBuf>,
}

impl Default for StepOptions {
    fn default() -> Self {
        Self {
            timeout: Duration::from_secs(600),
            kill_grace: STEP_KILL_GRACE,
            drain_grace: STEP_DRAIN_GRACE,
            output_limit: STEP_OUTPUT_LIMIT,
            working_dir: std::env::var_os("HOME").map(PathBuf::from),
        }
    }
}

async fn is_executable_file(path: &Path) -> bool {
    tokio::fs::metadata(path)
        .await
        .map(|meta| meta.is_file() && (meta.permissions().mode() & 0o111) != 0)
        .unwrap_or(false)
}

/// Resolve an executable name against `PATH` (from `env` or ambient fallback),
/// returning `None` when no executable file exists.
pub async fn resolve_step_executable(
    program: &str,
    env: &BTreeMap<String, String>,
) -> Option<PathBuf> {
    if program.is_empty() {
        return None;
    }
    if program.contains('/') {
        let candidate = PathBuf::from(program);
        return is_executable_file(&candidate).await.then_some(candidate);
    }
    let path_var = env
        .get("PATH")
        .cloned()
        .or_else(|| std::env::var("PATH").ok())
        .unwrap_or_else(|| "/usr/bin:/bin:/usr/sbin:/sbin".into());
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(program);
        if is_executable_file(&candidate).await {
            return Some(candidate);
        }
    }
    None
}

/// Run an executable step in its own process group (`process_group(0)`),
/// reading `/dev/null` on stdin, collecting a line-bounded tail of combined
/// stdout and stderr, and stopping the whole process group (SIGTERM then
/// SIGKILL after `kill_grace`) on timeout or cancellation.
///
/// When the leader exits on its own, any detached background descendants have
/// `drain_grace` to release output pipes before being detached cleanly.
pub async fn run_step(
    argv: &[String],
    env: &BTreeMap<String, String>,
    options: StepOptions,
    mut cancel_rx: Option<watch::Receiver<Option<String>>>,
) -> (StepResult, String) {
    let Some((program, args)) = argv.split_first() else {
        return (
            StepResult::NotStarted("no executable".to_owned()),
            String::new(),
        );
    };
    let Some(executable) = resolve_step_executable(program, env).await else {
        return (
            StepResult::NotStarted("no executable".to_owned()),
            String::new(),
        );
    };

    if let Some(rx) = cancel_rx.as_ref()
        && let Some(reason) = rx.borrow().clone()
    {
        return (StepResult::Cancelled(reason), String::new());
    }

    let mut command = Command::new(&executable);
    command
        .args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true)
        .process_group(0);
    if !env.is_empty() {
        command.env_clear().envs(env);
    }
    if let Some(dir) = options.working_dir.as_deref()
        && tokio::fs::metadata(dir)
            .await
            .map(|m| m.is_dir())
            .unwrap_or(false)
    {
        command.current_dir(dir);
    }

    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(err) => return (StepResult::NotStarted(err.to_string()), String::new()),
    };

    let tail = Arc::new(Mutex::new(StepOutputTail::new(options.output_limit)));
    let stdout = child.stdout.take().expect("step stdout piped");
    let stderr = child.stderr.take().expect("step stderr piped");
    let stdout_task = tokio::spawn(drain_tail(stdout, Arc::clone(&tail)));
    let stderr_task = tokio::spawn(drain_tail(stderr, Arc::clone(&tail)));

    let outcome = tokio::select! {
        status = child.wait() => {
            // Leader exited normally: give any background descendant a brief
            // drain window to release stdout/stderr, then detach cleanly.
            let _ = tokio::time::timeout(options.drain_grace, async {
                let _ = stdout_task.await;
                let _ = stderr_task.await;
            })
            .await;
            match status {
                Ok(status) => classify_exit(status),
                Err(err) => StepResult::NotStarted(err.to_string()),
            }
        }
        _ = tokio::time::timeout(options.timeout, std::future::pending::<()>()) => {
            terminate_group_gracefully(&mut child, options.kill_grace).await;
            let _ = tokio::time::timeout(Duration::from_millis(100), async {
                let _ = stdout_task.await;
                let _ = stderr_task.await;
            })
            .await;
            StepResult::TimedOut
        }
        reason = wait_for_cancel(&mut cancel_rx) => {
            terminate_group_gracefully(&mut child, options.kill_grace).await;
            let _ = tokio::time::timeout(Duration::from_millis(100), async {
                let _ = stdout_task.await;
                let _ = stderr_task.await;
            })
            .await;
            StepResult::Cancelled(reason)
        }
    };

    let output = tail.lock().map(|guard| guard.text()).unwrap_or_default();
    (outcome, output)
}

async fn wait_for_cancel(cancel_rx: &mut Option<watch::Receiver<Option<String>>>) -> String {
    match cancel_rx {
        Some(rx) => loop {
            if let Some(reason) = rx.borrow().clone() {
                return reason;
            }
            if rx.changed().await.is_err() {
                std::future::pending::<()>().await;
            }
        },
        None => std::future::pending().await,
    }
}

async fn drain_tail<R: AsyncRead + Unpin>(mut reader: R, tail: Arc<Mutex<StepOutputTail>>) {
    let mut buf = [0_u8; 4096];
    loop {
        match reader.read(&mut buf).await {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                if let Ok(mut guard) = tail.lock() {
                    guard.append(&buf[..n]);
                }
            }
        }
    }
}

async fn terminate_group_gracefully(child: &mut Child, kill_grace: Duration) {
    let pgid = child.id().and_then(|pid| i32::try_from(pid).ok());
    if let Some(group) = pgid {
        let _ = nix::sys::signal::killpg(
            nix::unistd::Pid::from_raw(group),
            nix::sys::signal::Signal::SIGTERM,
        );
    }
    if tokio::time::timeout(kill_grace, child.wait())
        .await
        .is_err()
    {
        if let Some(group) = pgid {
            let _ = nix::sys::signal::killpg(
                nix::unistd::Pid::from_raw(group),
                nix::sys::signal::Signal::SIGKILL,
            );
        }
        let _ = child.start_kill();
        let _ = tokio::time::timeout(Duration::from_secs(1), child.wait()).await;
    } else if let Some(group) = pgid {
        // Leader exited after SIGTERM; ensure any lingering group members receive SIGKILL.
        let _ = nix::sys::signal::killpg(
            nix::unistd::Pid::from_raw(group),
            nix::sys::signal::Signal::SIGKILL,
        );
    }
}

fn classify_exit(status: ExitStatus) -> StepResult {
    if let Some(signal) = status.signal() {
        return StepResult::Killed(signal);
    }
    match status.code() {
        Some(0) => StepResult::Succeeded,
        Some(code) => StepResult::Exited(code),
        None => StepResult::Exited(-1),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn shell(source: &str) -> Command {
        let mut command = Command::new("/bin/sh");
        command.arg("-c").arg(source);
        command
    }

    #[tokio::test]
    async fn accepts_exact_stream_limits_and_drains_both_pipes() {
        let mut command = shell("printf 12345678; printf abcdefgh >&2");
        let output = capture(&mut command, None, Duration::from_secs(1), 8, 8)
            .await
            .expect("capture");
        assert!(output.status.success());
        assert_eq!(output.stdout, b"12345678");
        assert_eq!(output.stderr, b"abcdefgh");
    }

    #[tokio::test]
    async fn rejects_first_byte_beyond_stdout_limit() {
        let mut command = shell("printf 123456789; sleep 5");
        let started = tokio::time::Instant::now();
        let error = capture(&mut command, None, Duration::from_secs(3), 8, 8)
            .await
            .expect_err("stdout overflow");
        assert!(matches!(
            error,
            CaptureError::OutputLimit {
                stream: Stream::Stdout,
                limit: 8
            }
        ));
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    #[tokio::test]
    async fn rejects_first_byte_beyond_stderr_limit() {
        let mut command = shell("printf abcdefghi >&2; sleep 5");
        let error = capture(&mut command, None, Duration::from_secs(3), 8, 8)
            .await
            .expect_err("stderr overflow");
        assert_eq!(
            error.diagnostic(),
            "subprocess stderr exceeded limit_bytes=8"
        );
        assert!(matches!(
            error,
            CaptureError::OutputLimit {
                stream: Stream::Stderr,
                limit: 8
            }
        ));
    }

    #[tokio::test]
    async fn timeout_covers_descendants_that_keep_pipes_open() {
        let mut command = shell("(sleep 5) & exit 0");
        let started = tokio::time::Instant::now();
        let error = capture(&mut command, None, Duration::from_millis(100), 8, 8)
            .await
            .expect_err("pipe-holding descendant must hit deadline");
        assert!(matches!(error, CaptureError::Timeout { .. }));
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    #[tokio::test]
    async fn writes_stdin_while_draining_output() {
        let mut command = shell("cat; printf err >&2");
        let output = capture(
            &mut command,
            Some(b"input".to_vec()),
            Duration::from_secs(1),
            5,
            3,
        )
        .await
        .expect("capture");
        assert_eq!(output.stdout, b"input");
        assert_eq!(output.stderr, b"err");
    }

    #[test]
    fn step_output_tail_drops_partial_leading_line_after_overflow() {
        let mut tail = StepOutputTail::new(10);
        tail.append(b"first\nsecond\nthird\n");
        assert_eq!(tail.text(), "third");
    }

    #[tokio::test]
    async fn run_step_captures_exit_timeout_and_cancel_without_hanging() {
        let env = BTreeMap::new();
        let (res, out) = run_step(
            &[
                "/bin/sh".into(),
                "-c".into(),
                "echo hello; echo oops >&2".into(),
            ],
            &env,
            StepOptions {
                timeout: Duration::from_secs(5),
                ..StepOptions::default()
            },
            None,
        )
        .await;
        assert_eq!(res, StepResult::Succeeded);
        assert!(out.contains("hello") && out.contains("oops"), "out={out}");

        let (res, _) = run_step(
            &["/bin/sh".into(), "-c".into(), "(sleep 5) & sleep 5".into()],
            &env,
            StepOptions {
                timeout: Duration::from_millis(120),
                kill_grace: Duration::from_millis(100),
                ..StepOptions::default()
            },
            None,
        )
        .await;
        assert_eq!(res, StepResult::TimedOut);

        let (tx, rx) = watch::channel(None);
        let handle = tokio::spawn(async move {
            let argv = vec!["/bin/sh".into(), "-c".into(), "sleep 5".into()];
            let env = BTreeMap::new();
            run_step(
                &argv,
                &env,
                StepOptions {
                    timeout: Duration::from_secs(5),
                    kill_grace: Duration::from_millis(100),
                    ..StepOptions::default()
                },
                Some(rx),
            )
            .await
        });
        let _ = tx.send(Some("the monitor changed".into()));
        let (res, _) = handle.await.unwrap();
        assert_eq!(res, StepResult::Cancelled("the monitor changed".into()));
    }
}
