//! Standalone sandboxed zero-unsafe `processes` plugin:
//! - `@processes` / `!pkill` / `!kill` 3-tier process catalog
//! - `process kill --pid=<pid>` and row resolve (TERM, ⇧ SIGKILL, ⌥ tree, groups)
//! - `flash.processes.top_cpu`, `top_mem`, and `focused_app_details` status segments.

pub mod format;

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use flash_plugin::{
    BinaryValue, CallCtx, Context, Deadline, Event, HostProcessEntry, HostProcessSignalTarget,
    HostProcessSnapshotReply, Item, ItemsQueryParams, PerformOutcome, PerformParams, Plugin,
    RunningApplication, StatusValue, SubmitVariant, TimerHandle, TimerPriority, host_events,
};
use format::{
    AppMetadata, MAX_TOP_COUNT, MIN_TOP_COUNT, ProcessTreeMetrics, SOURCE_NAME, SampledProcess,
    TopKind, build_candidate_rows, focused_placeholder, format_focused_details, format_top_table,
};
use tokio::sync::{Mutex, broadcast};

const TOP_POLL_MS: u64 = 2_000;
const FOCUSED_POLL_MS: u64 = 10_000;
const FOCUS_SETTLE_MS: u64 = 300;
const SAMPLE_WINDOW_MS: u64 = 150;
const ROWS_TTL_MS: u64 = 2_000;
const PARENT_CACHE_TTL_MS: u64 = 5_000;

#[derive(Clone, Copy)]
struct CpuSample {
    at_ns: u64,
    cpu_ns: u64,
    start_abstime: u64,
}

#[derive(Clone, Debug, Default)]
struct FocusedApp {
    pid: i32,
    bundle_id: String,
    localized_name: String,
}

#[derive(Default)]
struct State {
    host_pid: i32,
    top_count: usize,
    observed: HashSet<String>,
    prev_cpu: HashMap<i32, CpuSample>,
    cached_rows: Vec<Item>,
    cached_rows_at: Option<Instant>,
    parent_app_cache: HashMap<i32, RunningApplication>,
    parent_app_cache_at: Option<Instant>,
    focused: Option<FocusedApp>,
    top_timer: Option<TimerHandle>,
    focused_timer: Option<TimerHandle>,
    focus_settle: Option<Deadline>,
    in_flight_scoped: Option<broadcast::Sender<Arc<Vec<Item>>>>,
}

pub struct ProcessesPlugin {
    state: Arc<Mutex<State>>,
}

impl Default for ProcessesPlugin {
    fn default() -> Self {
        Self {
            state: Arc::new(Mutex::new(State {
                top_count: 5,
                ..State::default()
            })),
        }
    }
}

fn cpu_percent_delta(prev: Option<CpuSample>, entry: &HostProcessEntry, at_ns: u64) -> f64 {
    let Some(prev) = prev else {
        return 0.0;
    };
    if prev.start_abstime != entry.start_abstime || at_ns <= prev.at_ns {
        return 0.0;
    }
    let dt = (at_ns - prev.at_ns) as f64;
    let dcpu = entry.cpu_ns.saturating_sub(prev.cpu_ns) as f64;
    (dcpu / dt * 100.0).max(0.0)
}

fn update_samples(
    prev_cpu: &mut HashMap<i32, CpuSample>,
    snap: &HostProcessSnapshotReply,
) -> Vec<SampledProcess> {
    let mut out = Vec::with_capacity(snap.processes.len());
    for entry in &snap.processes {
        let pct = cpu_percent_delta(prev_cpu.get(&entry.pid).copied(), entry, snap.at_ns);
        prev_cpu.insert(
            entry.pid,
            CpuSample {
                at_ns: snap.at_ns,
                cpu_ns: entry.cpu_ns,
                start_abstime: entry.start_abstime,
            },
        );
        out.push(SampledProcess {
            pid: entry.pid,
            name: entry.name.clone().unwrap_or_default(),
            cpu_percent: pct,
            resident_bytes: entry.resident_bytes,
            start_abstime: entry.start_abstime,
        });
    }
    out
}

async fn sample_all_processes(
    ctx: &Context,
    state: &Mutex<State>,
    allow_bracket: bool,
) -> Option<Vec<SampledProcess>> {
    let first = ctx.host().process_list_with_names(None, true).await.ok()?;
    let needs_bracket = if allow_bracket {
        let guard = state.lock().await;
        first.processes.iter().any(|p| {
            guard
                .prev_cpu
                .get(&p.pid)
                .is_none_or(|prev| prev.start_abstime != p.start_abstime)
        })
    } else {
        false
    };

    if needs_bracket {
        {
            let mut guard = state.lock().await;
            let _ = update_samples(&mut guard.prev_cpu, &first);
        }
        ctx.wait(Duration::from_millis(SAMPLE_WINDOW_MS), TimerPriority::High)
            .await;
        if let Ok(second) = ctx.host().process_list_with_names(None, true).await {
            let mut guard = state.lock().await;
            return Some(update_samples(&mut guard.prev_cpu, &second));
        }
    }

    let mut guard = state.lock().await;
    Some(update_samples(&mut guard.prev_cpu, &first))
}

async fn parent_apps(ctx: &Context, state: &Mutex<State>) -> HashMap<i32, RunningApplication> {
    {
        let guard = state.lock().await;
        if let Some(at) = guard.parent_app_cache_at
            && at.elapsed() < Duration::from_millis(PARENT_CACHE_TTL_MS)
        {
            return guard.parent_app_cache.clone();
        }
    }
    let running = ctx.running_applications();
    let app_by_pid: HashMap<i32, RunningApplication> =
        running.into_iter().map(|a| (a.pid, a)).collect();
    let Ok(pairs) = ctx.host().process_parents().await else {
        return HashMap::new();
    };
    let ppid_map: HashMap<i32, i32> = pairs.into_iter().collect();
    let mut resolved = HashMap::new();
    for &pid in ppid_map.keys() {
        let mut cursor = pid;
        let mut hops = 0;
        while let Some(&parent) = ppid_map.get(&cursor) {
            if parent <= 1 || parent == cursor || hops > 32 {
                break;
            }
            if let Some(app) = app_by_pid.get(&parent) {
                resolved.insert(pid, app.clone());
                break;
            }
            cursor = parent;
            hops += 1;
        }
    }
    let mut guard = state.lock().await;
    guard.parent_app_cache = resolved.clone();
    guard.parent_app_cache_at = Some(Instant::now());
    resolved
}

async fn refresh_top_segments(ctx: &Context, state: &Mutex<State>) {
    let (want_cpu, want_mem, top_count) = {
        let guard = state.lock().await;
        (
            guard.observed.contains("top_cpu"),
            guard.observed.contains("top_mem"),
            guard.top_count,
        )
    };
    if !want_cpu && !want_mem {
        return;
    }
    let Some(sampled) = sample_all_processes(ctx, state, true).await else {
        return;
    };
    let mut updates = Vec::new();
    if want_cpu {
        updates.push((
            "top_cpu",
            StatusValue::text(format_top_table(TopKind::Cpu, &sampled, top_count)),
        ));
    }
    if want_mem {
        updates.push((
            "top_mem",
            StatusValue::text(format_top_table(TopKind::Memory, &sampled, top_count)),
        ));
    }
    if !updates.is_empty() {
        ctx.status(updates);
    }
}

async fn resolve_focused_app(ctx: &Context, state: &Mutex<State>) -> Option<FocusedApp> {
    if let Some(existing) = state.lock().await.focused.clone()
        && existing.pid > 0
    {
        return Some(existing);
    }
    let focused = ctx.host().focused().await.ok()?;
    let pid = focused.pid?;
    if pid <= 0 {
        return None;
    }
    let bundle_id = focused.bundle_id.unwrap_or_default();
    let localized_name = ctx
        .running_applications()
        .into_iter()
        .find(|a| a.pid == pid)
        .map(|a| a.localized_name)
        .unwrap_or_default();
    let app = FocusedApp {
        pid,
        bundle_id,
        localized_name,
    };
    state.lock().await.focused = Some(app.clone());
    Some(app)
}

async fn refresh_focused_details(ctx: &Context, state: &Mutex<State>, show_placeholder: bool) {
    let observed = { state.lock().await.observed.contains("focused_app_details") };
    if !observed {
        return;
    }
    let Some(app) = resolve_focused_app(ctx, state).await else {
        ctx.status([("focused_app_details", StatusValue::text(""))]);
        return;
    };
    if show_placeholder {
        ctx.status([(
            "focused_app_details",
            StatusValue::text(focused_placeholder(
                app.pid,
                &app.bundle_id,
                "Collecting metrics…",
            )),
        )]);
    }

    let Ok(first) = ctx.host().process_tree(app.pid).await else {
        ctx.status([(
            "focused_app_details",
            StatusValue::text(focused_placeholder(
                app.pid,
                &app.bundle_id,
                "Metrics unavailable",
            )),
        )]);
        return;
    };
    if first.processes.is_empty() {
        ctx.status([(
            "focused_app_details",
            StatusValue::text(focused_placeholder(
                app.pid,
                &app.bundle_id,
                "Metrics unavailable",
            )),
        )]);
        return;
    }

    let needs_bracket = {
        let guard = state.lock().await;
        first.processes.iter().any(|p| {
            guard
                .prev_cpu
                .get(&p.pid)
                .is_none_or(|prev| prev.start_abstime != p.start_abstime)
        })
    };

    let snap = if needs_bracket {
        {
            let mut guard = state.lock().await;
            let _ = update_samples(&mut guard.prev_cpu, &first);
        }
        ctx.wait(Duration::from_millis(SAMPLE_WINDOW_MS), TimerPriority::High)
            .await;
        ctx.host().process_tree(app.pid).await.unwrap_or(first)
    } else {
        first
    };

    if snap.processes.is_empty() {
        ctx.status([(
            "focused_app_details",
            StatusValue::text(focused_placeholder(
                app.pid,
                &app.bundle_id,
                "Metrics unavailable",
            )),
        )]);
        return;
    }

    let sampled = {
        let mut guard = state.lock().await;
        update_samples(&mut guard.prev_cpu, &snap)
    };

    let total_cpu: f64 = sampled.iter().map(|p| p.cpu_percent).sum();
    let total_mem: u64 = snap.processes.iter().map(|p| p.resident_bytes).sum();
    let total_threads: i64 = snap
        .processes
        .iter()
        .map(|p| i64::from(p.threads.unwrap_or(0)))
        .sum();
    let total_sockets: i64 = snap
        .processes
        .iter()
        .map(|p| i64::from(p.sockets.unwrap_or(0)))
        .sum();
    let total_read: u64 = snap.processes.iter().map(|p| p.disk_read_bytes).sum();
    let total_write: u64 = snap.processes.iter().map(|p| p.disk_write_bytes).sum();
    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let uptime_seconds = snap
        .started_at
        .and_then(|s| u64::try_from(s).ok())
        .map(|s| now_secs.saturating_sub(s))
        .unwrap_or(0);

    let root_name = snap
        .processes
        .iter()
        .find(|p| p.pid == app.pid)
        .and_then(|p| p.name.clone())
        .unwrap_or_else(|| format!("[{}]", app.pid));
    let descendants: Vec<SampledProcess> =
        sampled.into_iter().filter(|p| p.pid != app.pid).collect();

    let tree = ProcessTreeMetrics {
        name: root_name,
        cpu_percent: total_cpu,
        resident_bytes: total_mem,
        process_count: snap.processes.len(),
        thread_count: total_threads,
        socket_count: total_sockets,
        uptime_seconds,
        disk_read_bytes: total_read,
        disk_write_bytes: total_write,
        descendants,
    };

    let mut metadata = AppMetadata {
        name: app.localized_name.clone(),
        executable_path: snap.path.clone().unwrap_or_default(),
        ..AppMetadata::default()
    };
    let bundle_matches = match (app.bundle_id.trim(), snap.bundle_id.as_deref()) {
        ("", _) | (_, None) => true,
        (a, Some(b)) => a == b,
    };
    if bundle_matches {
        if let Some(bp) = snap.bundle_path.clone() {
            metadata.bundle_path = bp;
        }
        if let Some(ver) = snap.bundle_version.clone() {
            metadata.version = ver;
        }
    } else {
        metadata = AppMetadata::default();
    }

    let physical_memory = snap.total_memory_bytes.unwrap_or(1);
    let rendered =
        format_focused_details(app.pid, &app.bundle_id, &tree, &metadata, physical_memory);
    ctx.status([("focused_app_details", StatusValue::text(rendered))]);
}

async fn build_rows_fresh(ctx: &Context, state: &Mutex<State>, allow_bracket: bool) -> Vec<Item> {
    let Some(sampled) = sample_all_processes(ctx, state, allow_bracket).await else {
        return Vec::new();
    };
    let parents = parent_apps(ctx, state).await;
    let running = ctx.running_applications();
    let host_pid = { state.lock().await.host_pid };
    let rows = build_candidate_rows(&sampled, &running, &parents, host_pid);
    {
        let mut guard = state.lock().await;
        guard.cached_rows = rows.clone();
        guard.cached_rows_at = Some(Instant::now());
    }
    rows
}

fn parse_pid_start(raw: &str) -> Option<(i32, u64)> {
    let (pid_str, start_str) = raw.split_once(':')?;
    let pid = pid_str.parse::<i32>().ok()?;
    let start = start_str.parse::<u64>().ok()?;
    Some((pid, start))
}

impl Plugin for ProcessesPlugin {
    fn id(&self) -> &'static str {
        "processes"
    }

    async fn on_start(&self, ctx: Context) {
        let host_pid = ctx
            .host_context_value("host_pid")
            .and_then(|v| v.as_i64())
            .and_then(|v| i32::try_from(v).ok())
            .unwrap_or(0);
        let top_count = ctx
            .config_i64("top_count")
            .and_then(|v| usize::try_from(v).ok())
            .unwrap_or(5)
            .clamp(MIN_TOP_COUNT, MAX_TOP_COUNT);
        let mut guard = self.state.lock().await;
        guard.host_pid = host_pid;
        guard.top_count = top_count;
    }

    async fn on_config(&self, ctx: Context, config: BTreeMap<String, BinaryValue>) {
        let top_count = config
            .get("top_count")
            .and_then(BinaryValue::as_i64)
            .and_then(|v| usize::try_from(v).ok())
            .unwrap_or(5)
            .clamp(MIN_TOP_COUNT, MAX_TOP_COUNT);
        let want_top = {
            let mut guard = self.state.lock().await;
            guard.top_count = top_count;
            guard.observed.contains("top_cpu") || guard.observed.contains("top_mem")
        };
        if want_top {
            refresh_top_segments(&ctx, &self.state).await;
        }
    }

    async fn on_observed(&self, ctx: Context, segments: Vec<String>) {
        let next: HashSet<String> = segments.into_iter().collect();
        let (want_top, had_top, want_focused, had_focused, dropped) = {
            let mut guard = self.state.lock().await;
            let had_top = guard.observed.contains("top_cpu") || guard.observed.contains("top_mem");
            let had_focused = guard.observed.contains("focused_app_details");
            let dropped: Vec<String> = guard.observed.difference(&next).cloned().collect();
            guard.observed = next;
            let want_top = guard.observed.contains("top_cpu") || guard.observed.contains("top_mem");
            let want_focused = guard.observed.contains("focused_app_details");

            if !want_top {
                guard.top_timer = None;
            } else if guard.top_timer.is_none() {
                let state = Arc::clone(&self.state);
                guard.top_timer = Some(ctx.every(
                    Duration::from_millis(TOP_POLL_MS),
                    TimerPriority::High,
                    move |ctx| {
                        let state = Arc::clone(&state);
                        async move {
                            refresh_top_segments(&ctx, &state).await;
                        }
                    },
                ));
            }

            if !want_focused {
                guard.focused_timer = None;
                guard.focus_settle = None;
            } else if guard.focused_timer.is_none() {
                let state = Arc::clone(&self.state);
                guard.focused_timer = Some(ctx.every(
                    Duration::from_millis(FOCUSED_POLL_MS),
                    TimerPriority::Normal,
                    move |ctx| {
                        let state = Arc::clone(&state);
                        async move {
                            refresh_focused_details(&ctx, &state, false).await;
                        }
                    },
                ));
            }

            (want_top, had_top, want_focused, had_focused, dropped)
        };

        if !dropped.is_empty() {
            let clears: Vec<(String, StatusValue)> = dropped
                .into_iter()
                .map(|name| (name, StatusValue::text("")))
                .collect();
            ctx.status(clears);
        }

        if want_top && !had_top {
            refresh_top_segments(&ctx, &self.state).await;
        }
        if want_focused && !had_focused {
            refresh_focused_details(&ctx, &self.state, true).await;
        }
    }

    async fn on_event(&self, ctx: Context, event: Event) {
        match event.name.as_str() {
            host_events::APPS_CHANGED => {
                let mut guard = self.state.lock().await;
                guard.parent_app_cache_at = None;
            }
            host_events::FOCUS_CHANGED => {
                let pid = event.pid.unwrap_or(0);
                let bundle_id = event.bundle_id.unwrap_or_default();
                let localized_name = ctx
                    .running_applications()
                    .into_iter()
                    .find(|a| a.pid == pid)
                    .map(|a| a.localized_name)
                    .unwrap_or_default();
                let mut guard = self.state.lock().await;
                if pid > 0 {
                    guard.focused = Some(FocusedApp {
                        pid,
                        bundle_id: bundle_id.clone(),
                        localized_name,
                    });
                } else {
                    guard.focused = None;
                }
                if guard.observed.contains("focused_app_details") {
                    if pid > 0 {
                        ctx.status([(
                            "focused_app_details",
                            StatusValue::text(focused_placeholder(
                                pid,
                                &bundle_id,
                                "Collecting metrics…",
                            )),
                        )]);
                        let state = Arc::clone(&self.state);
                        guard.focus_settle = Some(ctx.after(
                            Duration::from_millis(FOCUS_SETTLE_MS),
                            TimerPriority::High,
                            move |ctx| async move {
                                refresh_focused_details(&ctx, &state, false).await;
                            },
                        ));
                    } else {
                        guard.focus_settle = None;
                        ctx.status([("focused_app_details", StatusValue::text(""))]);
                    }
                }
            }
            _ => {}
        }
    }

    async fn query(&self, call: CallCtx, params: ItemsQueryParams) -> Result<Vec<Item>, String> {
        if params.source.as_deref() != Some(SOURCE_NAME) {
            return Ok(Vec::new());
        }
        let ctx = call.ctx();
        let scoped = params.scoped.unwrap_or(false);

        if !scoped {
            {
                let guard = self.state.lock().await;
                if let Some(at) = guard.cached_rows_at
                    && at.elapsed() < Duration::from_millis(ROWS_TTL_MS)
                {
                    return Ok(guard.cached_rows.clone());
                }
            }
            // Bare flashlight open MUST skip the 150 ms CPU bracket wait!
            return Ok(build_rows_fresh(ctx, &self.state, false).await);
        }

        // Coalesce concurrent scoped @processes / !pkill / !kill queries.
        let mut maybe_rx = None;
        let tx = {
            let mut guard = self.state.lock().await;
            if let Some(existing) = guard.in_flight_scoped.as_ref() {
                maybe_rx = Some(existing.subscribe());
                None
            } else {
                let (tx, _) = broadcast::channel(1);
                guard.in_flight_scoped = Some(tx.clone());
                Some(tx)
            }
        };
        if let Some(mut rx) = maybe_rx {
            return Ok(rx
                .recv()
                .await
                .map(|rows| (*rows).clone())
                .unwrap_or_default());
        }
        let tx = tx.expect("leader owns sender");
        let rows = build_rows_fresh(ctx, &self.state, true).await;
        {
            let mut guard = self.state.lock().await;
            guard.in_flight_scoped = None;
        }
        let _ = tx.send(Arc::new(rows.clone()));
        Ok(rows)
    }

    async fn perform(&self, call: CallCtx, req: PerformParams) -> PerformOutcome {
        let ctx = call.ctx();
        match req {
            PerformParams::Command {
                command,
                subcommand,
                args,
                ..
            } => {
                if command != "process" || subcommand != "kill" {
                    return PerformOutcome::fail(format!(
                        "unknown command: {command} {subcommand}"
                    ));
                }
                let pid = args
                    .iter()
                    .find_map(|a| a.strip_prefix("--pid="))
                    .and_then(|v| v.parse::<i32>().ok());
                let Some(pid) = pid else {
                    return PerformOutcome::fail("process kill requires --pid=<pid>");
                };
                match ctx
                    .host()
                    .process_signal(
                        "term",
                        vec![HostProcessSignalTarget {
                            pid,
                            expected_start_abstime: None,
                        }],
                    )
                    .await
                {
                    Ok(reply) => match reply.results.first() {
                        Some(res) if res.ok => PerformOutcome::ok(),
                        Some(res) if res.not_found => {
                            PerformOutcome::fail(format!("no process with pid {pid}"))
                        }
                        Some(res) => PerformOutcome::fail(format!(
                            "process kill failed: {}",
                            res.error.as_deref().unwrap_or("unknown error")
                        )),
                        None => PerformOutcome::fail("process kill failed"),
                    },
                    Err(error) => PerformOutcome::fail(format!("process kill failed: {}", error.0)),
                }
            }
            PerformParams::Resolve { item, variant, .. } => {
                resolve_process_row(ctx, &item, variant).await
            }
            PerformParams::Navigate { .. } | PerformParams::RowAction { .. } => {
                PerformOutcome::unhandled()
            }
        }
    }
}

async fn resolve_process_row(
    ctx: &Context,
    item: &Item,
    variant: Option<SubmitVariant>,
) -> PerformOutcome {
    let meta = item.metadata.as_ref();
    let Some(payload) = meta.and_then(|m| m.get("payload")).map(String::as_str) else {
        return PerformOutcome::fail("unknown process row");
    };
    let explicit_signal = meta.and_then(|m| m.get("signal")).map(String::as_str);
    let signal = match (explicit_signal, variant) {
        (Some("kill"), _) | (None, Some(SubmitVariant::Shift)) => "kill",
        _ => "term",
    };
    let verb = if signal == "kill" {
        "Force killed"
    } else {
        "Killed"
    };
    let kill_tree = meta
        .and_then(|m| m.get("kill_scope"))
        .is_some_and(|s| s == "tree")
        || matches!(variant, Some(SubmitVariant::Option));

    if let Some(group_raw) = payload.strip_prefix("group:") {
        let targets: Vec<HostProcessSignalTarget> = group_raw
            .split(',')
            .filter_map(parse_pid_start)
            .map(|(pid, start)| HostProcessSignalTarget {
                pid,
                expected_start_abstime: Some(start),
            })
            .collect();
        if targets.is_empty() {
            return PerformOutcome::fail("unknown process row");
        }
        let total = targets.len();
        let group_name = item
            .title
            .split(" (all ")
            .next()
            .unwrap_or(item.title.as_str());
        let reply = match ctx.host().process_signal(signal, targets).await {
            Ok(r) => r,
            Err(error) => return PerformOutcome::fail(format!("process kill failed: {}", error.0)),
        };
        let killed = reply.results.iter().filter(|r| r.ok).count();
        let exited = reply.results.iter().filter(|r| r.not_found).count();
        if killed == 0 {
            if exited == total {
                return PerformOutcome::fail("no matching processes still running");
            }
            let first_err = reply
                .results
                .iter()
                .find_map(|r| r.error.as_deref())
                .unwrap_or("kill failed");
            return PerformOutcome::fail(format!("process kill failed: {first_err}"));
        }
        if killed == total {
            return PerformOutcome::ok()
                .message(format!("{verb} all {total} {group_name} processes"));
        }
        return PerformOutcome::ok().message(format!(
            "{verb} {killed} of {total} {group_name} processes ({exited} already exited)"
        ));
    }

    let Some((pid, start_abstime)) = parse_pid_start(payload) else {
        return PerformOutcome::fail("unknown process row");
    };

    let mut targets = vec![HostProcessSignalTarget {
        pid,
        expected_start_abstime: Some(start_abstime),
    }];
    let mut child_count = 0usize;
    if kill_tree && let Ok(tree) = ctx.host().process_tree(pid).await {
        for proc in tree.processes {
            if proc.pid != pid && proc.pid > 1 {
                targets.push(HostProcessSignalTarget {
                    pid: proc.pid,
                    expected_start_abstime: Some(proc.start_abstime),
                });
                child_count += 1;
            }
        }
    }

    let reply = match ctx.host().process_signal(signal, targets).await {
        Ok(r) => r,
        Err(error) => return PerformOutcome::fail(format!("process kill failed: {}", error.0)),
    };
    let Some(root_res) = reply.results.first() else {
        return PerformOutcome::fail("process kill failed");
    };
    if !root_res.ok {
        if root_res.not_found {
            return PerformOutcome::fail(format!("no process with pid {pid}"));
        }
        return PerformOutcome::fail(format!(
            "process kill failed: {}",
            root_res.error.as_deref().unwrap_or("unknown error")
        ));
    }
    let children_killed = reply.results.iter().skip(1).filter(|r| r.ok).count();
    let label = item.title.trim();
    if kill_tree && child_count > 0 && children_killed > 0 {
        let suffix = if children_killed == 1 {
            " and 1 child process".to_owned()
        } else {
            format!(" and {children_killed} child processes")
        };
        PerformOutcome::ok().message(format!("{verb} {label} (pid {pid}){suffix}"))
    } else {
        PerformOutcome::ok().message(format!("{verb} {label} (pid {pid})"))
    }
}
