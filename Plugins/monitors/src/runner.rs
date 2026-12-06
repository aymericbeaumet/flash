//! Bounded sequential monitor runs, cooldown gating, atomic private cooldown
//! persistence (`0600`), and generation-scoped cancellation.

use std::collections::{BTreeMap, HashMap};
use std::future::Future;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::{Duration, Instant};

use flash_plugin::Context;
use flash_plugin::process::{StepOptions, StepResult, run_step};
use serde::{Deserialize, Serialize};
use tokio::io::AsyncWriteExt;
use tokio::sync::{Mutex as AsyncMutex, watch};
use tokio::task::JoinHandle;

use crate::tracker::display_name;

pub const LEDGER_FILE_NAME: &str = "monitor-runs.json";
const CANCEL_REAP_TIMEOUT: Duration = Duration::from_secs(2);

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// Decision returned by [`MonitorRunGate::decide`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MonitorRunDecision {
    Start,
    SkipRunning,
    SkipCooldown(u64),
}

/// Pure gate deciding whether a monitor fire may start a new run.
pub struct MonitorRunGate;

impl MonitorRunGate {
    pub fn decide(
        running: bool,
        last_start_ms: Option<i64>,
        cooldown_s: u64,
        now_ms: i64,
    ) -> MonitorRunDecision {
        if running {
            return MonitorRunDecision::SkipRunning;
        }
        if cooldown_s > 0
            && let Some(last) = last_start_ms
        {
            let cooldown_ms = i64::try_from(cooldown_s)
                .unwrap_or(i64::MAX / 1000)
                .saturating_mul(1000);
            let elapsed = now_ms.saturating_sub(last);
            let remaining_ms = cooldown_ms.saturating_sub(elapsed);
            if remaining_ms > 0 {
                let remaining_s = (remaining_ms as u64).div_ceil(1000);
                return MonitorRunDecision::SkipCooldown(remaining_s);
            }
        }
        MonitorRunDecision::Start
    }
}

/// Lifecycle state of one monitor run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MonitorRunStatus {
    Running,
    Succeeded,
    Failed,
}

/// Schema-matching run record exposed in `monitors:snapshot` and `snapshot`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MonitorRunRecord {
    pub status: MonitorRunStatus,
    pub started_ms: i64,
    pub ended_ms: Option<i64>,
    pub duration_ms: Option<i64>,
    pub steps: usize,
    pub failed_step: Option<usize>,
    pub failed_command: Option<String>,
    pub reason: Option<String>,
    pub output: String,
}

impl MonitorRunRecord {
    pub fn running(started_ms: i64, steps: usize) -> Self {
        Self {
            status: MonitorRunStatus::Running,
            started_ms,
            ended_ms: None,
            duration_ms: None,
            steps,
            failed_step: None,
            failed_command: None,
            reason: None,
            output: String::new(),
        }
    }
}

/// On-disk cooldown ledger (`monitor-runs.json`) written atomically with
/// owner-only (`0600`) permissions via `tokio::fs`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RunLedger {
    #[serde(default)]
    pub last_start_ms: BTreeMap<String, i64>,
}

impl RunLedger {
    pub async fn load(path: &Path) -> Self {
        let bytes = match tokio::fs::read(path).await {
            Ok(bytes) => bytes,
            Err(_) => return Self::default(),
        };
        serde_json::from_slice(&bytes).unwrap_or_default()
    }

    pub async fn save(&self, path: &Path) -> io::Result<()> {
        let bytes = serde_json::to_vec(self)
            .map_err(|err| io::Error::new(io::ErrorKind::InvalidData, err))?;
        write_private_atomic(path, &bytes).await
    }
}

async fn prepare_private_dir(dir: &Path) -> io::Result<()> {
    tokio::fs::create_dir_all(dir).await?;
    tokio::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).await?;
    Ok(())
}

async fn write_private_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "path has no parent"))?;
    prepare_private_dir(parent).await?;

    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(LEDGER_FILE_NAME);
    let pid = std::process::id();

    let (tmp_path, mut file) = loop {
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let candidate = parent.join(format!(".{file_name}.{pid}.{seq}.tmp"));
        match tokio::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&candidate)
            .await
        {
            Ok(file) => break (candidate, file),
            Err(err) if err.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(err) => return Err(err),
        }
    };

    let write_res: io::Result<()> = async {
        file.set_permissions(std::fs::Permissions::from_mode(0o600))
            .await?;
        file.write_all(bytes).await?;
        file.flush().await?;
        Ok(())
    }
    .await;
    drop(file);

    if let Err(err) = write_res {
        let _ = tokio::fs::remove_file(&tmp_path).await;
        return Err(err);
    }

    if let Err(err) = tokio::fs::rename(&tmp_path, path).await {
        let _ = tokio::fs::remove_file(&tmp_path).await;
        return Err(err);
    }

    Ok(())
}

pub type SnapshotCallback =
    Arc<dyn Fn(Context) -> Pin<Box<dyn Future<Output = ()> + Send>> + Send + Sync>;
pub type WallClockFn = Arc<dyn Fn() -> i64 + Send + Sync>;

struct ActiveRun {
    generation: u64,
    steps: Vec<Vec<String>>,
    timeout_s: u64,
    current_step_index: usize,
    cancel_tx: watch::Sender<Option<String>>,
    task: JoinHandle<()>,
}

#[derive(Default)]
struct RunnerState {
    records: HashMap<String, MonitorRunRecord>,
    counts: HashMap<String, usize>,
    last_start_ms: BTreeMap<String, i64>,
    generations: HashMap<String, u64>,
    active: HashMap<String, ActiveRun>,
    ledger_path: Option<PathBuf>,
    pending_ledger_save: Option<JoinHandle<()>>,
}

/// Cancelled run returned from [`MonitorRunner::reconcile`] or
/// [`MonitorRunner::cancel_all`].
pub struct CancelledRun {
    pub name: String,
    pub record: MonitorRunRecord,
    pub task: JoinHandle<()>,
}

/// Snapshot of run metadata for a single monitor, used when building
/// `monitors:snapshot`.
#[derive(Debug, Clone)]
pub struct RunView {
    pub runs: usize,
    pub last_run_ms: Option<i64>,
    pub last_run: Option<MonitorRunRecord>,
}

/// Per-monitor bounded sequential runner with generation-scoped cancellation
/// and persistent cooldowns.
#[derive(Clone)]
pub struct MonitorRunner {
    state: Arc<StdMutex<RunnerState>>,
    ledger_lock: Arc<AsyncMutex<()>>,
    wall_clock: WallClockFn,
}

impl MonitorRunner {
    pub fn new(wall_clock: WallClockFn) -> Self {
        Self {
            state: Arc::new(StdMutex::new(RunnerState::default())),
            ledger_lock: Arc::new(AsyncMutex::new(())),
            wall_clock,
        }
    }

    /// Load persisted cooldown timestamps from `path` and bind future saves to
    /// `path`. Existing newer timestamps (e.g. from a reload snapshot) are kept.
    pub async fn bind_ledger(&self, path: PathBuf) {
        let loaded = RunLedger::load(&path).await;
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.ledger_path = Some(path);
        for (name, ts) in loaded.last_start_ms {
            st.last_start_ms
                .entry(name)
                .and_modify(|existing| *existing = (*existing).max(ts))
                .or_insert(ts);
        }
    }

    pub fn restore_state(
        &self,
        counts: BTreeMap<String, usize>,
        last_start_ms: BTreeMap<String, i64>,
        records: BTreeMap<String, MonitorRunRecord>,
    ) {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        for (name, count) in counts {
            st.counts
                .entry(name)
                .and_modify(|existing| *existing = (*existing).max(count))
                .or_insert(count);
        }
        for (name, ts) in last_start_ms {
            st.last_start_ms
                .entry(name)
                .and_modify(|existing| *existing = (*existing).max(ts))
                .or_insert(ts);
        }
        for (name, record) in records {
            if record.status != MonitorRunStatus::Running {
                st.records.entry(name).or_insert(record);
            }
        }
    }

    pub fn export_reload_state(
        &self,
    ) -> (
        BTreeMap<String, usize>,
        BTreeMap<String, i64>,
        BTreeMap<String, MonitorRunRecord>,
    ) {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let counts = st.counts.iter().map(|(k, &v)| (k.clone(), v)).collect();
        let last_start_ms = st.last_start_ms.clone();
        let records = st
            .records
            .iter()
            .filter(|(_, r)| r.status != MonitorRunStatus::Running)
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        (counts, last_start_ms, records)
    }

    pub fn view(&self, name: &str) -> RunView {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        RunView {
            runs: st.counts.get(name).copied().unwrap_or(0),
            last_run_ms: st.last_start_ms.get(name).copied(),
            last_run: st.records.get(name).cloned(),
        }
    }

    pub fn active_count(&self) -> usize {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .active
            .len()
    }

    /// Attempt to start a sequential run for `name`.
    #[allow(clippy::too_many_arguments)]
    pub fn start(
        &self,
        ctx: Context,
        name: String,
        steps: Vec<Vec<String>>,
        login_env: BTreeMap<String, String>,
        extra_env: BTreeMap<String, String>,
        timeout_s: u64,
        cooldown_s: u64,
        on_change: SnapshotCallback,
    ) -> MonitorRunDecision {
        if steps.is_empty() {
            return MonitorRunDecision::SkipRunning;
        }
        let now_ms = (self.wall_clock)();
        let effective_timeout_s = timeout_s.max(1);

        let ledger_path = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let running = st
                .records
                .get(&name)
                .is_some_and(|r| r.status == MonitorRunStatus::Running);
            let decision = MonitorRunGate::decide(
                running,
                st.last_start_ms.get(&name).copied(),
                cooldown_s,
                now_ms,
            );
            if decision != MonitorRunDecision::Start {
                match decision {
                    MonitorRunDecision::SkipRunning => {
                        ctx.info(format!("[monitors] skipped name={name} reason=running"));
                    }
                    MonitorRunDecision::SkipCooldown(remaining_s) => {
                        ctx.info(format!(
                            "[monitors] skipped name={name} reason=cooldown remaining_s={remaining_s}"
                        ));
                    }
                    MonitorRunDecision::Start => {}
                }
                return decision;
            }

            *st.counts.entry(name.clone()).or_insert(0) += 1;
            st.last_start_ms.insert(name.clone(), now_ms);
            let next_gen = st
                .generations
                .entry(name.clone())
                .and_modify(|g| *g = g.wrapping_add(1))
                .or_insert(1);
            let generation = *next_gen;
            st.records
                .insert(name.clone(), MonitorRunRecord::running(now_ms, steps.len()));

            let (cancel_tx, cancel_rx) = watch::channel(None);
            let task = self.spawn_run_task(
                ctx.clone(),
                name.clone(),
                generation,
                steps.clone(),
                login_env,
                extra_env,
                effective_timeout_s,
                cancel_rx,
                on_change,
            );
            st.active.insert(
                name.clone(),
                ActiveRun {
                    generation,
                    steps: steps.clone(),
                    timeout_s: effective_timeout_s,
                    current_step_index: 0,
                    cancel_tx,
                    task,
                },
            );
            st.ledger_path.clone()
        };

        ctx.info(format!(
            "[monitors] run name={name} steps={} timeout_s={effective_timeout_s}",
            steps.len()
        ));

        if let Some(path) = ledger_path {
            let state = Arc::clone(&self.state);
            let ledger_lock = Arc::clone(&self.ledger_lock);
            let log_ctx = ctx;
            let save_task = tokio::spawn(async move {
                let _guard = ledger_lock.lock().await;
                let ledger = {
                    let st = state.lock().unwrap_or_else(|e| e.into_inner());
                    RunLedger {
                        last_start_ms: st.last_start_ms.clone(),
                    }
                };
                if let Err(err) = ledger.save(&path).await {
                    log_ctx.warn(format!("[monitors] could not record run starts: {err}"));
                }
            });
            self.state
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .pending_ledger_save = Some(save_task);
        }

        MonitorRunDecision::Start
    }

    /// Await any in-flight `monitor-runs.json` ledger write before shutdown or restart.
    pub async fn flush_ledger(&self) {
        let task = self
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .pending_ledger_save
            .take();
        if let Some(handle) = task {
            let _ = tokio::time::timeout(CANCEL_REAP_TIMEOUT, handle).await;
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn spawn_run_task(
        &self,
        ctx: Context,
        name: String,
        generation: u64,
        steps: Vec<Vec<String>>,
        login_env: BTreeMap<String, String>,
        extra_env: BTreeMap<String, String>,
        timeout_s: u64,
        mut cancel_rx: watch::Receiver<Option<String>>,
        on_change: SnapshotCallback,
    ) -> JoinHandle<()> {
        let state = Arc::clone(&self.state);
        let wall_clock = Arc::clone(&self.wall_clock);

        tokio::spawn(async move {
            let deadline = Instant::now() + Duration::from_secs(timeout_s);
            let mut merged_env = login_env;
            for (k, v) in extra_env {
                merged_env.insert(k, v);
            }

            let mut last_output = String::new();

            for (idx, step) in steps.iter().enumerate() {
                let cancelled_reason = cancel_rx.borrow().clone();
                if let Some(reason) = cancelled_reason {
                    let finalized = finalize_run(
                        &state,
                        &name,
                        generation,
                        Some((idx, describe_step(step), StepResult::Cancelled(reason))),
                        String::new(),
                        timeout_s,
                        wall_clock(),
                    );
                    if let Some(record) = finalized {
                        report_failed_run(&ctx, &name, &record, steps.len()).await;
                        on_change(ctx).await;
                    }
                    return;
                }

                {
                    let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                    if st.generations.get(&name).copied() != Some(generation) {
                        return;
                    }
                    if let Some(active) = st.active.get_mut(&name) {
                        active.current_step_index = idx;
                    }
                }

                let remaining = deadline.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    let finalized = finalize_run(
                        &state,
                        &name,
                        generation,
                        Some((idx, describe_step(step), StepResult::TimedOut)),
                        String::new(),
                        timeout_s,
                        wall_clock(),
                    );
                    if let Some(record) = finalized {
                        report_failed_run(&ctx, &name, &record, steps.len()).await;
                        on_change(ctx).await;
                    }
                    return;
                }

                let command_desc = describe_step(step);
                ctx.info(format!(
                    "[monitors] step name={name} step={}/{} command={command_desc}",
                    idx + 1,
                    steps.len()
                ));
                let step_started = Instant::now();

                let (result, output) = if step.first().map(String::as_str) == Some("flash") {
                    run_flash_command_step(&ctx, step, remaining, &mut cancel_rx).await
                } else {
                    run_step(
                        step,
                        &merged_env,
                        StepOptions {
                            timeout: remaining,
                            ..StepOptions::default()
                        },
                        Some(cancel_rx.clone()),
                    )
                    .await
                };

                let elapsed_ms = step_started.elapsed().as_millis();
                let result_label = result.failure(timeout_s).unwrap_or_else(|| "ok".to_owned());
                ctx.info(format!(
                    "[monitors] step_done name={name} step={}/{} result={result_label} duration_ms={elapsed_ms}",
                    idx + 1,
                    steps.len()
                ));

                if result != StepResult::Succeeded {
                    let finalized = finalize_run(
                        &state,
                        &name,
                        generation,
                        Some((idx, command_desc, result)),
                        output,
                        timeout_s,
                        wall_clock(),
                    );
                    if let Some(record) = finalized {
                        report_failed_run(&ctx, &name, &record, steps.len()).await;
                        on_change(ctx).await;
                    }
                    return;
                }

                last_output = output;
            }

            let finalized = finalize_run(
                &state,
                &name,
                generation,
                None,
                last_output,
                timeout_s,
                wall_clock(),
            );
            if let Some(record) = finalized {
                let duration_ms = record.duration_ms.unwrap_or(0);
                ctx.info(format!(
                    "[monitors] run_done name={name} steps={} duration_ms={duration_ms}",
                    steps.len()
                ));
                on_change(ctx).await;
            }
        })
    }

    /// Cancel active runs whose monitor disappeared, became disabled, or
    /// changed its `run` steps (`enabled_runs` maps enabled monitor id -> steps).
    pub fn reconcile(
        &self,
        enabled_runs: &HashMap<String, Vec<Vec<String>>>,
        reason: &str,
    ) -> Vec<CancelledRun> {
        let now_ms = (self.wall_clock)();
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut to_cancel: Vec<String> = st
            .active
            .iter()
            .filter(|(name, active)| enabled_runs.get(*name) != Some(&active.steps))
            .map(|(name, _)| name.clone())
            .collect();
        to_cancel.sort();

        let mut cancelled = Vec::new();
        for name in to_cancel {
            if let Some(entry) = cancel_active_locked(&mut st, &name, reason, now_ms) {
                cancelled.push(entry);
            }
        }
        cancelled
    }

    /// Cancel every active run and wait briefly for child process groups to
    /// terminate.
    pub async fn cancel_all(&self, reason: &str) -> Vec<MonitorRunRecord> {
        let now_ms = (self.wall_clock)();
        let cancelled = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let mut names: Vec<String> = st.active.keys().cloned().collect();
            names.sort();
            let mut out = Vec::new();
            for name in names {
                if let Some(entry) = cancel_active_locked(&mut st, &name, reason, now_ms) {
                    out.push(entry);
                }
            }
            out
        };

        let mut records = Vec::with_capacity(cancelled.len());
        for entry in cancelled {
            let _ = tokio::time::timeout(CANCEL_REAP_TIMEOUT, entry.task).await;
            records.push(entry.record);
        }
        records
    }
}

pub fn describe_step(step: &[String]) -> String {
    step.join(" ")
}

fn cancel_active_locked(
    st: &mut RunnerState,
    name: &str,
    reason: &str,
    now_ms: i64,
) -> Option<CancelledRun> {
    let active = st.active.remove(name)?;
    if st.generations.get(name).copied() != Some(active.generation) {
        return None;
    }
    st.generations
        .insert(name.to_owned(), active.generation.wrapping_add(1));
    let _ = active.cancel_tx.send(Some(reason.to_owned()));

    let failed_idx = active.current_step_index;
    let failed_cmd = active
        .steps
        .get(failed_idx)
        .map(|s| describe_step(s))
        .unwrap_or_default();
    let reason_text = StepResult::Cancelled(reason.to_owned()).failure(active.timeout_s);

    let record = match st.records.get_mut(name) {
        Some(rec) => {
            rec.status = MonitorRunStatus::Failed;
            rec.ended_ms = Some(now_ms);
            rec.duration_ms = Some(now_ms - rec.started_ms);
            rec.failed_step = Some(failed_idx + 1);
            rec.failed_command = Some(failed_cmd);
            rec.reason = reason_text;
            rec.output = String::new();
            rec.clone()
        }
        None => MonitorRunRecord {
            status: MonitorRunStatus::Failed,
            started_ms: now_ms,
            ended_ms: Some(now_ms),
            duration_ms: Some(0),
            steps: active.steps.len(),
            failed_step: Some(failed_idx + 1),
            failed_command: Some(failed_cmd),
            reason: reason_text,
            output: String::new(),
        },
    };

    Some(CancelledRun {
        name: name.to_owned(),
        record,
        task: active.task,
    })
}

fn finalize_run(
    state: &Arc<StdMutex<RunnerState>>,
    name: &str,
    generation: u64,
    failure: Option<(usize, String, StepResult)>,
    output: String,
    timeout_s: u64,
    ended_ms: i64,
) -> Option<MonitorRunRecord> {
    let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
    if st.generations.get(name).copied() != Some(generation) {
        return None;
    }
    st.generations
        .insert(name.to_owned(), generation.wrapping_add(1));
    st.active.remove(name);

    let record = st.records.get_mut(name)?;
    record.ended_ms = Some(ended_ms);
    record.duration_ms = Some(ended_ms - record.started_ms);
    record.output = output;
    if let Some((idx, command, result)) = failure {
        record.status = MonitorRunStatus::Failed;
        record.failed_step = Some(idx + 1);
        record.failed_command = Some(command);
        record.reason = result.failure(timeout_s);
    } else {
        record.status = MonitorRunStatus::Succeeded;
    }
    Some(record.clone())
}

pub async fn report_failed_run(
    ctx: &Context,
    name: &str,
    record: &MonitorRunRecord,
    total_steps: usize,
) {
    let failed_cmd = record.failed_command.as_deref().unwrap_or("");
    let reason = record.reason.as_deref().unwrap_or("");
    let duration_ms = record.duration_ms.unwrap_or(0);
    ctx.warn(format!(
        "[monitors] run_failed name={name} step={}/{} command={failed_cmd} reason={reason} duration_ms={duration_ms} output={}",
        record.failed_step.unwrap_or(0),
        total_steps,
        record.output
    ));
    let title = format!("{} run failed", display_name(name));
    let detail = format!("{failed_cmd} {reason}");
    let _ = ctx
        .host()
        .alert(&title, Some(&detail), Some("warning"))
        .await;
}

async fn run_flash_command_step(
    ctx: &Context,
    step: &[String],
    remaining: Duration,
    cancel_rx: &mut watch::Receiver<Option<String>>,
) -> (StepResult, String) {
    let host = ctx.host();
    let cmd_fut = host.command(step.to_vec(), remaining);
    tokio::select! {
        res = tokio::time::timeout(remaining, cmd_fut) => {
            match res {
                Ok(Ok(reply)) => {
                    if reply.ok {
                        (StepResult::Succeeded, String::new())
                    } else {
                        (StepResult::CommandFailed, String::new())
                    }
                }
                Ok(Err(_)) => (StepResult::CommandFailed, String::new()),
                Err(_) => (StepResult::TimedOut, String::new()),
            }
        }
        reason = await_cancel(cancel_rx) => {
            (StepResult::Cancelled(reason), String::new())
        }
    }
}

async fn await_cancel(rx: &mut watch::Receiver<Option<String>>) -> String {
    loop {
        if let Some(reason) = rx.borrow().clone() {
            return reason;
        }
        if rx.changed().await.is_err() {
            std::future::pending::<()>().await;
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::AtomicI64;

    use flash_plugin::{
        BinaryDecode, HostAlertParams, HostCommandParams, HostCommandReply, MethodTag, OkReply,
        testing::TestHarness,
    };
    use tokio::sync::Notify;

    use super::*;

    fn test_clock(initial: i64) -> (Arc<AtomicI64>, WallClockFn) {
        let now = Arc::new(AtomicI64::new(initial));
        let now_clone = Arc::clone(&now);
        let clock: WallClockFn = Arc::new(move || now_clone.load(Ordering::SeqCst));
        (now, clock)
    }

    fn notify_callback(notify: Arc<Notify>) -> SnapshotCallback {
        Arc::new(move |_ctx| {
            let notify = Arc::clone(&notify);
            Box::pin(async move {
                notify.notify_one();
            })
        })
    }

    #[test]
    fn gate_enforces_single_flight_and_rounded_cooldown() {
        assert_eq!(
            MonitorRunGate::decide(false, None, 60, 0),
            MonitorRunDecision::Start
        );
        assert_eq!(
            MonitorRunGate::decide(true, None, 0, 0),
            MonitorRunDecision::SkipRunning
        );
        assert_eq!(
            MonitorRunGate::decide(false, Some(1_000), 60, 31_000),
            MonitorRunDecision::SkipCooldown(30)
        );
        assert_eq!(
            MonitorRunGate::decide(false, Some(1_000), 60, 31_001),
            MonitorRunDecision::SkipCooldown(30),
            "29_999 ms rounds up to 30 s"
        );
        assert_eq!(
            MonitorRunGate::decide(false, Some(1_000), 60, 60_999),
            MonitorRunDecision::SkipCooldown(1),
            "1 ms rounds up to 1 s"
        );
        assert_eq!(
            MonitorRunGate::decide(false, Some(1_000), 60, 61_000),
            MonitorRunDecision::Start
        );
        assert_eq!(
            MonitorRunGate::decide(false, Some(1_000), 0, 1_001),
            MonitorRunDecision::Start
        );
    }

    #[tokio::test]
    async fn run_ledger_persists_with_0600_permissions() {
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "flash-monitors-ledger-test-{}-{seq}",
            std::process::id()
        ));
        let path = dir.join(LEDGER_FILE_NAME);

        let empty = RunLedger::load(&path).await;
        assert!(empty.last_start_ms.is_empty());

        let mut ledger = RunLedger::default();
        ledger
            .last_start_ms
            .insert("cleanup".to_owned(), 1_700_000_000_000);
        ledger
            .last_start_ms
            .insert("backup".to_owned(), 1_700_000_123_000);
        ledger.save(&path).await.expect("save ledger");

        let mode = tokio::fs::metadata(&path)
            .await
            .expect("stat ledger")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);

        let reloaded = RunLedger::load(&path).await;
        assert_eq!(reloaded, ledger);

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn sequential_steps_run_in_order_and_stop_on_first_failure() {
        let mut harness = TestHarness::new("monitors-runner-fail");
        let (now, clock) = test_clock(5_000);
        let runner = MonitorRunner::new(clock);
        let done = Arc::new(Notify::new());

        let decision = runner.start(
            harness.context(),
            "cleanup".to_owned(),
            vec![
                vec!["/bin/sh".into(), "-c".into(), "echo step1".into()],
                vec![
                    "/bin/sh".into(),
                    "-c".into(),
                    "echo err-out >&2; exit 3".into(),
                ],
                vec!["/bin/sh".into(), "-c".into(), "echo never-runs".into()],
            ],
            BTreeMap::new(),
            BTreeMap::new(),
            30,
            0,
            notify_callback(Arc::clone(&done)),
        );
        assert_eq!(decision, MonitorRunDecision::Start);
        assert_eq!(
            runner.view("cleanup").last_run.map(|r| r.status),
            Some(MonitorRunStatus::Running)
        );

        now.store(7_500, Ordering::SeqCst);

        // Expect failure alert host RPC before callback fires.
        let (id, method, payload) = harness.next_host_call().await.expect("host.alert");
        assert_eq!(method, MethodTag::HostAlert);
        let alert = HostAlertParams::decode_binary(&payload).expect("decode alert");
        assert_eq!(alert.title, "Cleanup run failed");
        assert_eq!(
            alert.value.as_deref(),
            Some("/bin/sh -c echo err-out >&2; exit 3 exited 3")
        );
        assert_eq!(alert.style.as_deref(), Some("warning"));
        harness.reply_host_ok(id, &OkReply { ok: true });

        tokio::time::timeout(Duration::from_secs(5), done.notified())
            .await
            .expect("run finished");

        let view = runner.view("cleanup");
        assert_eq!(view.runs, 1);
        let record = view.last_run.expect("run record");
        assert_eq!(record.status, MonitorRunStatus::Failed);
        assert_eq!(record.started_ms, 5_000);
        assert_eq!(record.ended_ms, Some(7_500));
        assert_eq!(record.duration_ms, Some(2_500));
        assert_eq!(record.steps, 3);
        assert_eq!(record.failed_step, Some(2));
        assert_eq!(record.reason.as_deref(), Some("exited 3"));
        assert_eq!(record.output, "err-out");
    }

    #[tokio::test]
    async fn flash_command_step_routes_through_host_command_and_succeeds() {
        let mut harness = TestHarness::new("monitors-runner-flash-cmd");
        let (_now, clock) = test_clock(1_000);
        let runner = MonitorRunner::new(clock);
        let done = Arc::new(Notify::new());

        let decision = runner.start(
            harness.context(),
            "wake".to_owned(),
            vec![
                vec!["flash".into(), "caffeinate".into(), "off".into()],
                vec!["/bin/sh".into(), "-c".into(), "echo $FLASH_MONITOR".into()],
            ],
            BTreeMap::new(),
            BTreeMap::from([("FLASH_MONITOR".to_owned(), "wake".to_owned())]),
            30,
            0,
            notify_callback(Arc::clone(&done)),
        );
        assert_eq!(decision, MonitorRunDecision::Start);

        let (id, method, payload) = harness.next_host_call().await.expect("host.command");
        assert_eq!(method, MethodTag::HostCommand);
        let cmd = HostCommandParams::decode_binary(&payload).expect("decode command");
        assert_eq!(cmd.argv, vec!["flash", "caffeinate", "off"]);
        harness.reply_host_ok(
            id,
            &HostCommandReply {
                ok: true,
                outcome: "performed".to_owned(),
            },
        );

        tokio::time::timeout(Duration::from_secs(5), done.notified())
            .await
            .expect("run finished");

        let record = runner.view("wake").last_run.expect("record");
        assert_eq!(record.status, MonitorRunStatus::Succeeded);
        assert_eq!(record.failed_step, None);
        assert_eq!(record.output, "wake");
    }

    #[tokio::test]
    async fn timeout_stops_slow_step_and_records_timeout_reason() {
        let mut harness = TestHarness::new("monitors-runner-timeout");
        let (_now, clock) = test_clock(10_000);
        let runner = MonitorRunner::new(clock);
        let done = Arc::new(Notify::new());

        runner.start(
            harness.context(),
            "slow".to_owned(),
            vec![vec!["/bin/sleep".into(), "30".into()]],
            BTreeMap::new(),
            BTreeMap::new(),
            1,
            0,
            notify_callback(Arc::clone(&done)),
        );

        let (id, method, payload) = harness.next_host_call().await.expect("host.alert");
        assert_eq!(method, MethodTag::HostAlert);
        let alert = HostAlertParams::decode_binary(&payload).expect("decode alert");
        assert_eq!(alert.title, "Slow run failed");
        assert_eq!(
            alert.value.as_deref(),
            Some("/bin/sleep 30 timed out after 1 s")
        );
        harness.reply_host_ok(id, &OkReply { ok: true });

        tokio::time::timeout(Duration::from_secs(5), done.notified())
            .await
            .expect("run finished");

        let record = runner.view("slow").last_run.expect("record");
        assert_eq!(record.status, MonitorRunStatus::Failed);
        assert_eq!(record.failed_step, Some(1));
        assert_eq!(record.reason.as_deref(), Some("timed out after 1 s"));
    }

    #[tokio::test]
    async fn reconcile_and_cancel_all_stop_active_runs_cleanly() {
        let harness = TestHarness::new("monitors-runner-cancel");
        let (_now, clock) = test_clock(2_000);
        let runner = MonitorRunner::new(clock);
        let done = Arc::new(Notify::new());

        let step_a = vec!["/bin/sleep".into(), "30".into()];
        let step_b = vec!["/bin/sleep".into(), "25".into()];

        runner.start(
            harness.context(),
            "changed".to_owned(),
            vec![step_a.clone()],
            BTreeMap::new(),
            BTreeMap::new(),
            60,
            0,
            notify_callback(Arc::clone(&done)),
        );
        runner.start(
            harness.context(),
            "kept".to_owned(),
            vec![step_b.clone()],
            BTreeMap::new(),
            BTreeMap::new(),
            60,
            0,
            notify_callback(Arc::clone(&done)),
        );

        let mut next_runs = HashMap::new();
        next_runs.insert("changed".to_owned(), vec![vec!["/usr/bin/true".into()]]);
        next_runs.insert("kept".to_owned(), vec![step_b]);

        let cancelled = runner.reconcile(&next_runs, "the monitor changed");
        assert_eq!(cancelled.len(), 1);
        assert_eq!(cancelled[0].name, "changed");
        assert_eq!(cancelled[0].record.status, MonitorRunStatus::Failed);
        assert_eq!(
            cancelled[0].record.reason.as_deref(),
            Some("was stopped: the monitor changed")
        );
        assert_eq!(
            runner.view("kept").last_run.map(|r| r.status),
            Some(MonitorRunStatus::Running)
        );
        for entry in cancelled {
            let _ = tokio::time::timeout(Duration::from_secs(3), entry.task).await;
        }

        let all = runner.cancel_all("Flash quit").await;
        assert_eq!(all.len(), 1);
        assert_eq!(all[0].reason.as_deref(), Some("was stopped: Flash quit"));
        assert_eq!(runner.active_count(), 0);
    }

    #[tokio::test]
    async fn cooldown_persists_across_runner_restart() {
        let harness = TestHarness::new("monitors-runner-cooldown");
        let ledger_path = harness.data_dir().join(LEDGER_FILE_NAME);

        let (now1, clock1) = test_clock(1_000);
        let runner1 = MonitorRunner::new(clock1);
        runner1.bind_ledger(ledger_path.clone()).await;
        let done = Arc::new(Notify::new());

        assert_eq!(
            runner1.start(
                harness.context(),
                "cleanup".to_owned(),
                vec![vec!["/usr/bin/true".into()]],
                BTreeMap::new(),
                BTreeMap::new(),
                30,
                600,
                notify_callback(Arc::clone(&done)),
            ),
            MonitorRunDecision::Start
        );
        tokio::time::timeout(Duration::from_secs(5), done.notified())
            .await
            .expect("first run finished");
        // Ensure background ledger write completed before creating runner2.
        runner1.flush_ledger().await;
        drop(now1);

        // Simulate restart 300s later.
        let (now2, clock2) = test_clock(301_000);
        let runner2 = MonitorRunner::new(clock2);
        runner2.bind_ledger(ledger_path).await;

        assert_eq!(
            runner2.start(
                harness.context(),
                "cleanup".to_owned(),
                vec![vec!["/usr/bin/true".into()]],
                BTreeMap::new(),
                BTreeMap::new(),
                30,
                600,
                notify_callback(Arc::clone(&done)),
            ),
            MonitorRunDecision::SkipCooldown(300)
        );

        now2.store(601_000, Ordering::SeqCst);
        assert_eq!(
            runner2.start(
                harness.context(),
                "cleanup".to_owned(),
                vec![vec!["/usr/bin/true".into()]],
                BTreeMap::new(),
                BTreeMap::new(),
                30,
                600,
                notify_callback(Arc::clone(&done)),
            ),
            MonitorRunDecision::Start
        );
        tokio::time::timeout(Duration::from_secs(5), done.notified())
            .await
            .expect("second run finished");
    }
}
