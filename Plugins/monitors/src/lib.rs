//! Standalone zero-unsafe Rust plugin implementing threshold and host-event
//! monitors (`monitors.v1`) with rise-only alerts, macOS notifications,
//! bounded sequential runs, and persistent cooldowns.

pub mod matcher;
pub mod runner;
pub mod tracker;

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use flash_plugin::{
    BinaryValue, CallCtx, Context, DoctorCheckEntry, DoctorCheckReply, DoctorStatus, Event, Plugin,
    ServiceCallParams, ServiceCallReply, TimerHandle, TimerPriority, constants,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::Mutex as AsyncMutex;

use crate::matcher::{
    DEFAULT_INTERVAL_S, MonitorConfig, event_environment, event_matches, value_environment,
};
use crate::runner::{
    LEDGER_FILE_NAME, MonitorRunDecision, MonitorRunRecord, MonitorRunner, SnapshotCallback,
    WallClockFn, report_failed_run,
};
use crate::tracker::{
    MonitorFireMode, MonitorLevel, MonitorTracker, MonitorTrackerSnapshot, derived_message,
    display_name, leading_number, level_of,
};

pub const PLUGIN_ID: &str = "monitors";
pub const SERVICE_INTERFACE: &str = "monitors.v1";
pub const SERVICE_INTERFACE_QUALIFIED: &str = "monitors/monitors.v1";
pub const EVENT_SNAPSHOT: &str = "monitors:snapshot";
pub const EVENT_TRIGGERED: &str = "monitors:triggered";

fn is_monitors_service(service: &str) -> bool {
    service == SERVICE_INTERFACE || service == SERVICE_INTERFACE_QUALIFIED
}

// ---------------------------------------------------------------------------
// Clock abstraction (monotonic uptime + wall-clock milliseconds)
// ---------------------------------------------------------------------------

pub trait MonitorClock: Send + Sync + 'static {
    fn uptime_secs(&self) -> f64;
    fn wall_ms(&self) -> i64;
}

struct SystemClock {
    started_at: Instant,
}

impl SystemClock {
    fn new() -> Self {
        Self {
            started_at: Instant::now(),
        }
    }
}

impl MonitorClock for SystemClock {
    fn uptime_secs(&self) -> f64 {
        self.started_at.elapsed().as_secs_f64()
    }

    fn wall_ms(&self) -> i64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
            .unwrap_or(0)
    }
}

// ---------------------------------------------------------------------------
// Service RPC schemas (`monitors.v1`)
// ---------------------------------------------------------------------------

#[derive(Debug, Default, Deserialize)]
struct ConfigureRequest {
    #[serde(default)]
    monitors: Vec<MonitorConfig>,
    #[serde(default)]
    login_env: BTreeMap<String, String>,
}

#[derive(Debug, Deserialize)]
struct EventRequest {
    name: String,
    #[serde(default)]
    bundle_id: Option<String>,
    #[serde(default)]
    payload: Value,
}

#[derive(Debug, Default, Deserialize)]
struct CancelAllRequest {
    #[serde(default)]
    reason: Option<String>,
}

// ---------------------------------------------------------------------------
// Blue-green reload snapshot schema
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
struct SavedValueMonitor {
    value_template: String,
    enabled: bool,
    tracker: MonitorTrackerSnapshot,
    value: Option<f64>,
    display: String,
    message: String,
    detail: String,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct ReloadSnapshot {
    #[serde(default)]
    trackers: BTreeMap<String, SavedValueMonitor>,
    #[serde(default)]
    run_counts: BTreeMap<String, usize>,
    #[serde(default)]
    last_start_ms: BTreeMap<String, i64>,
    #[serde(default)]
    run_records: BTreeMap<String, MonitorRunRecord>,
}

// ---------------------------------------------------------------------------
// Internal state
// ---------------------------------------------------------------------------

struct ValueMonitorEntry {
    spec: MonitorConfig,
    tracker: MonitorTracker,
    value: Option<f64>,
    display: String,
    message: String,
    detail: String,
}

impl ValueMonitorEntry {
    fn new(spec: MonitorConfig, since_ms: i64) -> Self {
        let tracker = MonitorTracker::new(since_ms);
        let message = spec
            .message_template()
            .map(ToOwned::to_owned)
            .unwrap_or_else(|| {
                derived_message(
                    &spec.id,
                    tracker.level(),
                    spec.direction,
                    spec.warning,
                    spec.error,
                )
            });
        Self {
            spec,
            tracker,
            value: None,
            display: String::new(),
            message,
            detail: String::new(),
        }
    }

    fn from_saved(spec: MonitorConfig, saved: SavedValueMonitor, now_secs: f64) -> Self {
        Self {
            spec,
            tracker: MonitorTracker::from_snapshot(&saved.tracker, now_secs),
            value: saved.value,
            display: saved.display,
            message: saved.message,
            detail: saved.detail,
        }
    }
}

#[derive(Default)]
struct PluginState {
    initialized: bool,
    value_monitors: BTreeMap<String, ValueMonitorEntry>,
    event_monitors: BTreeMap<String, MonitorConfig>,
    login_env: BTreeMap<String, String>,
    tick_timer: Option<TimerHandle>,
    pending_restore: BTreeMap<String, SavedValueMonitor>,
    last_emitted_snapshot: Option<Value>,
}

struct PendingValueEffects {
    triggers: Vec<(String, MonitorLevel)>,
    alerts: Vec<(String, Option<String>, &'static str)>,
    notifications: Vec<(String, String, String, bool)>,
    runs: Vec<PendingRun>,
}

struct PendingRun {
    name: String,
    steps: Vec<Vec<String>>,
    login_env: BTreeMap<String, String>,
    extra_env: BTreeMap<String, String>,
    timeout_s: u64,
    cooldown_s: u64,
}

struct SharedState {
    clock: Arc<dyn MonitorClock>,
    runner: MonitorRunner,
    init_lock: AsyncMutex<()>,
    eval_lock: AsyncMutex<()>,
    inner: StdMutex<PluginState>,
}

impl SharedState {
    fn new(clock: Arc<dyn MonitorClock>) -> Arc<Self> {
        let clock_for_runner = Arc::clone(&clock);
        let wall_clock: WallClockFn = Arc::new(move || clock_for_runner.wall_ms());
        Arc::new(Self {
            clock,
            runner: MonitorRunner::new(wall_clock),
            init_lock: AsyncMutex::new(()),
            eval_lock: AsyncMutex::new(()),
            inner: StdMutex::new(PluginState::default()),
        })
    }

    fn snapshot_callback(self: &Arc<Self>) -> SnapshotCallback {
        let shared = Arc::clone(self);
        Arc::new(move |ctx| {
            let shared = Arc::clone(&shared);
            Box::pin(async move {
                shared.emit_snapshot_if_changed(&ctx, false).await;
            })
        })
    }

    async fn ensure_initialized(self: &Arc<Self>, ctx: &Context) {
        if self
            .inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .initialized
        {
            return;
        }
        let _init_guard = self.init_lock.lock().await;
        if self
            .inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .initialized
        {
            return;
        }

        let ledger_path = ctx.data_dir().join(LEDGER_FILE_NAME);
        self.runner.bind_ledger(ledger_path).await;

        let initial_config = parse_initial_monitors_config(ctx);
        {
            let mut st = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            st.initialized = true;
        }

        if let Some(req) = initial_config {
            let _ = self.configure(ctx, req).await;
        }
    }

    fn build_monitors_json(&self) -> Vec<Value> {
        let st = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let mut out = Vec::with_capacity(st.value_monitors.len() + st.event_monitors.len());

        for entry in st.value_monitors.values() {
            let run_view = self.runner.view(&entry.spec.id);
            let run_field = if entry.spec.run.is_empty() {
                Value::Null
            } else {
                json!(entry.spec.run)
            };
            out.push(json!({
                "id": entry.spec.id,
                "name": display_name(&entry.spec.id),
                "origin": entry.spec.origin,
                "kind": "value",
                "enabled": entry.spec.enabled,
                "value": entry.value,
                "display": entry.display,
                "state": entry.tracker.level().as_str(),
                "direction": entry.spec.direction.as_str(),
                "warning": entry.spec.warning,
                "error": entry.spec.error,
                "interval_s": entry.spec.interval_s,
                "message": entry.message,
                "detail": entry.detail,
                "since_ms": entry.tracker.since_ms(),
                "last_alert_ms": entry.tracker.last_alert_ms(),
                "expression": entry.spec.value_template(),
                "run": run_field,
                "timeout_s": entry.spec.timeout_s,
                "cooldown_s": entry.spec.cooldown_s,
                "runs": run_view.runs,
                "last_run_ms": run_view.last_run_ms,
                "last_run": run_view.last_run,
            }));
        }

        for spec in st.event_monitors.values() {
            let run_view = self.runner.view(&spec.id);
            let run_field = if spec.run.is_empty() {
                Value::Null
            } else {
                json!(spec.run)
            };
            out.push(json!({
                "id": spec.id,
                "name": display_name(&spec.id),
                "origin": spec.origin,
                "kind": "event",
                "enabled": spec.enabled,
                "event": spec.event,
                "app": spec.app_filter(),
                "usb": spec.usb,
                "message": spec.message.as_deref().unwrap_or(""),
                "state": "ok",
                "run": run_field,
                "timeout_s": spec.timeout_s,
                "cooldown_s": spec.cooldown_s,
                "runs": run_view.runs,
                "last_run_ms": run_view.last_run_ms,
                "last_run": run_view.last_run,
            }));
        }

        out
    }

    fn build_metrics_json(&self) -> Vec<Value> {
        let st = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        st.value_monitors
            .values()
            .filter(|entry| entry.spec.enabled)
            .map(|entry| {
                json!({
                    "monitor": entry.spec.id,
                    "value": entry.value,
                    "level": entry.tracker.level().as_str(),
                })
            })
            .collect()
    }

    fn build_snapshot_event_payload(&self) -> Value {
        json!({
            "monitors": self.build_monitors_json(),
            "metrics": self.build_metrics_json(),
        })
    }

    async fn emit_snapshot_if_changed(&self, ctx: &Context, force: bool) -> Vec<Value> {
        let payload = self.build_snapshot_event_payload();
        let should_emit = {
            let mut st = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            let changed = force || st.last_emitted_snapshot.as_ref() != Some(&payload);
            if changed {
                st.last_emitted_snapshot = Some(payload.clone());
            }
            changed
        };
        let monitors = payload
            .get("monitors")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        if should_emit {
            let _ = ctx
                .host()
                .emit(EVENT_SNAPSHOT, BinaryValue::from_json_value(payload))
                .await;
        }
        monitors
    }

    async fn configure(self: &Arc<Self>, ctx: &Context, req: ConfigureRequest) -> Vec<Value> {
        let _eval_guard = self.eval_lock.lock().await;
        let now_secs = self.clock.uptime_secs();
        let wall_ms = self.clock.wall_ms();

        let mut enabled_runs: HashMap<String, Vec<Vec<String>>> = HashMap::new();
        for spec in &req.monitors {
            if spec.enabled && !spec.run.is_empty() {
                enabled_runs.insert(spec.id.clone(), spec.run.clone());
            }
        }

        {
            let mut st = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            let mut old_values = std::mem::take(&mut st.value_monitors);
            let mut next_values = BTreeMap::new();
            let mut next_events = BTreeMap::new();

            for spec in req.monitors {
                if spec.is_event() {
                    next_events.insert(spec.id.clone(), spec);
                    continue;
                }
                let id = spec.id.clone();
                let entry = if let Some(mut existing) = old_values.remove(&id)
                    && existing.spec.value_template() == spec.value_template()
                    && existing.spec.enabled == spec.enabled
                {
                    if existing.spec != spec {
                        existing.spec = spec;
                        existing.message = existing
                            .spec
                            .message_template()
                            .map(ToOwned::to_owned)
                            .unwrap_or_else(|| {
                                derived_message(
                                    &existing.spec.id,
                                    existing.tracker.level(),
                                    existing.spec.direction,
                                    existing.spec.warning,
                                    existing.spec.error,
                                )
                            });
                    }
                    existing
                } else if let Some(saved) = st.pending_restore.remove(&id)
                    && saved.value_template == spec.value_template()
                    && saved.enabled == spec.enabled
                {
                    ValueMonitorEntry::from_saved(spec, saved, now_secs)
                } else {
                    ValueMonitorEntry::new(spec, wall_ms)
                };
                next_values.insert(id, entry);
            }

            st.value_monitors = next_values;
            st.event_monitors = next_events;
            st.login_env = req.login_env;
            st.pending_restore.clear();

            // Arm, update, or cancel the host-clock polling timer.
            match min_enabled_interval_ms(&st.value_monitors) {
                Some(ms) => {
                    let period = Duration::from_millis(ms);
                    if let Some(ref handle) = st.tick_timer {
                        handle.set_period(period);
                    } else {
                        let shared = Arc::clone(self);
                        let handle = ctx.every(period, TimerPriority::Low, move |ctx| {
                            let shared = Arc::clone(&shared);
                            async move {
                                let _ = shared.evaluate_all(&ctx, false).await;
                            }
                        });
                        st.tick_timer = Some(handle);
                    }
                }
                None => {
                    if let Some(ref handle) = st.tick_timer {
                        handle.cancel();
                    }
                }
            }
        }

        let cancelled = self.runner.reconcile(&enabled_runs, "the monitor changed");
        for entry in cancelled {
            report_failed_run(ctx, &entry.name, &entry.record, entry.record.steps).await;
        }

        self.evaluate_locked(ctx, true).await
    }

    async fn evaluate_all(self: &Arc<Self>, ctx: &Context, force_emit: bool) -> Vec<Value> {
        let _eval_guard = self.eval_lock.lock().await;
        self.evaluate_locked(ctx, force_emit).await
    }

    async fn evaluate_locked(self: &Arc<Self>, ctx: &Context, force_emit: bool) -> Vec<Value> {
        struct EvalSlot {
            id: String,
            value_idx: usize,
            message_idx: Option<usize>,
            detail_idx: Option<usize>,
        }

        let (slots, templates) = {
            let st = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            let mut slots = Vec::new();
            let mut templates = Vec::new();
            for entry in st.value_monitors.values() {
                if !entry.spec.enabled {
                    continue;
                }
                let value_idx = templates.len();
                templates.push(entry.spec.value_template().to_owned());
                let message_idx = entry.spec.message_template().map(|tpl| {
                    let idx = templates.len();
                    templates.push(tpl.to_owned());
                    idx
                });
                let detail_idx = entry.spec.detail_template().map(|tpl| {
                    let idx = templates.len();
                    templates.push(tpl.to_owned());
                    idx
                });
                slots.push(EvalSlot {
                    id: entry.spec.id.clone(),
                    value_idx,
                    message_idx,
                    detail_idx,
                });
            }
            (slots, templates)
        };

        if !templates.is_empty() {
            let evaluated = match ctx.host().status_eval(templates).await {
                Ok(values) => values,
                Err(err) => {
                    ctx.warn(format!("[monitors] status_eval failed: {err}"));
                    return self.emit_snapshot_if_changed(ctx, force_emit).await;
                }
            };

            let now_secs = self.clock.uptime_secs();
            let wall_ms = self.clock.wall_ms();

            let effects = {
                let mut st = self.inner.lock().unwrap_or_else(|e| e.into_inner());
                let login_env = st.login_env.clone();
                let mut effects = PendingValueEffects {
                    triggers: Vec::new(),
                    alerts: Vec::new(),
                    notifications: Vec::new(),
                    runs: Vec::new(),
                };

                for slot in slots {
                    let Some(entry) = st.value_monitors.get_mut(&slot.id) else {
                        continue;
                    };
                    if !entry.spec.enabled {
                        continue;
                    }
                    let display = evaluated
                        .get(slot.value_idx)
                        .map_or("", |s| s.trim())
                        .to_owned();
                    let number = leading_number(&display);
                    let level = level_of(
                        number,
                        entry.spec.direction,
                        entry.spec.warning,
                        entry.spec.error,
                    );
                    let authored_message = slot
                        .message_idx
                        .and_then(|i| evaluated.get(i))
                        .map_or("", |s| s.trim());
                    let message = if authored_message.is_empty() {
                        derived_message(
                            &entry.spec.id,
                            level,
                            entry.spec.direction,
                            entry.spec.warning,
                            entry.spec.error,
                        )
                    } else {
                        authored_message.to_owned()
                    };
                    let detail = slot
                        .detail_idx
                        .and_then(|i| evaluated.get(i))
                        .map_or("", |s| s.trim())
                        .to_owned();

                    let previous_level = entry.tracker.level();
                    let previous_display = entry.display.clone();
                    let alert_level = entry.tracker.observe(level, now_secs, wall_ms);

                    entry.value = number;
                    entry.display = display.clone();
                    entry.message = message.clone();
                    entry.detail = detail.clone();

                    if previous_level != level {
                        ctx.debug(format!(
                            "[monitors] state name={} from={} to={} value={}",
                            entry.spec.id,
                            previous_level.as_str(),
                            level.as_str(),
                            number
                                .map(crate::tracker::format_number)
                                .unwrap_or_else(|| "none".to_owned())
                        ));
                    }

                    let fire_mode = entry.spec.effective_fire_mode();
                    if fire_mode == MonitorFireMode::OnChange
                        && !previous_display.is_empty()
                        && previous_display != display
                        && !display.is_empty()
                    {
                        ctx.info(format!(
                            "[monitors] changed name={} display={display}",
                            entry.spec.id
                        ));
                        effects.runs.push(PendingRun {
                            name: entry.spec.id.clone(),
                            steps: entry.spec.run.clone(),
                            login_env: login_env.clone(),
                            extra_env: value_environment(&entry.spec.id, &display, level),
                            timeout_s: entry.spec.timeout_s,
                            cooldown_s: entry.spec.cooldown_s,
                        });
                    }

                    if let Some(alert_lvl) = alert_level {
                        effects.triggers.push((entry.spec.id.clone(), alert_lvl));

                        if fire_mode == MonitorFireMode::OnRise {
                            effects.runs.push(PendingRun {
                                name: entry.spec.id.clone(),
                                steps: entry.spec.run.clone(),
                                login_env: login_env.clone(),
                                extra_env: value_environment(&entry.spec.id, &display, alert_lvl),
                                timeout_s: entry.spec.timeout_s,
                                cooldown_s: entry.spec.cooldown_s,
                            });
                        }

                        if entry.spec.alert || entry.spec.notify {
                            let shown = if detail.is_empty() {
                                display.clone()
                            } else {
                                detail.clone()
                            };
                            let style = if alert_lvl == MonitorLevel::Error {
                                "error"
                            } else {
                                "warning"
                            };
                            ctx.info(format!(
                                "[monitors] alert name={} level={} display={display} detail={detail}",
                                entry.spec.id,
                                alert_lvl.as_str()
                            ));
                            if entry.spec.alert {
                                let shown_opt = (!shown.is_empty()).then_some(shown.clone());
                                effects.alerts.push((message.clone(), shown_opt, style));
                            }
                            if entry.spec.notify {
                                effects.notifications.push((
                                    entry.spec.id.clone(),
                                    message,
                                    shown,
                                    alert_lvl == MonitorLevel::Error,
                                ));
                            }
                        }
                    }
                }

                effects
            };

            for (monitor_id, level) in effects.triggers {
                let _ = ctx
                    .host()
                    .emit(
                        EVENT_TRIGGERED,
                        BinaryValue::from_json_value(json!({
                            "monitor": monitor_id,
                            "level": level.as_str(),
                        })),
                    )
                    .await;
            }
            for (title, value, style) in effects.alerts {
                let _ = ctx
                    .host()
                    .alert(&title, value.as_deref(), Some(style))
                    .await;
            }
            for (monitor_id, title, body, is_error) in effects.notifications {
                let notif_id = format!("monitor.{monitor_id}");
                let _ = ctx
                    .host()
                    .notify_send(&title, None, Some(&body), Some(is_error), Some(&notif_id))
                    .await;
            }
            let cb = self.snapshot_callback();
            for run in effects.runs {
                self.runner.start(
                    ctx.clone(),
                    run.name,
                    run.steps,
                    run.login_env,
                    run.extra_env,
                    run.timeout_s,
                    run.cooldown_s,
                    Arc::clone(&cb),
                );
            }
        }

        self.emit_snapshot_if_changed(ctx, force_emit).await
    }

    async fn handle_event_rpc(self: &Arc<Self>, ctx: &Context, req: EventRequest) -> Vec<String> {
        let payload = if req.payload.is_null() {
            json!({})
        } else {
            req.payload
        };

        let (matched_specs, login_env) = {
            let st = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            let matched: Vec<MonitorConfig> = st
                .event_monitors
                .values()
                .filter(|spec| {
                    spec.enabled
                        && event_matches(spec, &req.name, req.bundle_id.as_deref(), &payload)
                })
                .cloned()
                .collect();
            (matched, st.login_env.clone())
        };

        let mut matched_ids = Vec::with_capacity(matched_specs.len());
        let mut any_run_started = false;
        let cb = self.snapshot_callback();

        for spec in matched_specs {
            matched_ids.push(spec.id.clone());
            ctx.info(format!(
                "[monitors] event name={} event={}",
                spec.id, req.name
            ));

            if let Some(message) = spec.message_template() {
                if spec.alert {
                    let _ = ctx.host().alert(message, None, None).await;
                }
                if spec.notify {
                    let title = display_name(&spec.id);
                    let notif_id = format!("monitor.{}", spec.id);
                    let _ = ctx
                        .host()
                        .notify_send(&title, None, Some(message), Some(false), Some(&notif_id))
                        .await;
                }
            }

            if !spec.run.is_empty() {
                let extra_env = event_environment(&spec.id, &req.name, &payload);
                let decision = self.runner.start(
                    ctx.clone(),
                    spec.id.clone(),
                    spec.run.clone(),
                    login_env.clone(),
                    extra_env,
                    spec.timeout_s,
                    spec.cooldown_s,
                    Arc::clone(&cb),
                );
                if decision == MonitorRunDecision::Start {
                    any_run_started = true;
                }
            }
        }

        if any_run_started {
            let _ = self.emit_snapshot_if_changed(ctx, false).await;
        }

        matched_ids
    }
}

fn min_enabled_interval_ms(monitors: &BTreeMap<String, ValueMonitorEntry>) -> Option<u64> {
    monitors
        .values()
        .filter(|entry| entry.spec.enabled)
        .map(|entry| {
            let secs = if entry.spec.interval_s.is_finite() && entry.spec.interval_s > 0.0 {
                entry.spec.interval_s
            } else {
                DEFAULT_INTERVAL_S
            };
            ((secs * 1000.0).round() as u64).max(1000)
        })
        .min()
}

fn parse_initial_monitors_config(ctx: &Context) -> Option<ConfigureRequest> {
    let raw = ctx.config_value("monitors_config")?;
    let json_val = raw.to_json_value();
    if json_val.is_array() {
        let monitors: Vec<MonitorConfig> = serde_json::from_value(json_val).ok()?;
        Some(ConfigureRequest {
            monitors,
            login_env: BTreeMap::new(),
        })
    } else {
        serde_json::from_value::<ConfigureRequest>(json_val).ok()
    }
}

// ---------------------------------------------------------------------------
// MonitorsPlugin (`flash_plugin::Plugin` implementation)
// ---------------------------------------------------------------------------

pub struct MonitorsPlugin {
    shared: Arc<SharedState>,
}

impl Default for MonitorsPlugin {
    fn default() -> Self {
        Self::new()
    }
}

impl MonitorsPlugin {
    pub fn new() -> Self {
        Self::with_clock(Arc::new(SystemClock::new()))
    }

    pub fn with_clock(clock: Arc<dyn MonitorClock>) -> Self {
        Self {
            shared: SharedState::new(clock),
        }
    }
}

impl Plugin for MonitorsPlugin {
    fn id(&self) -> &'static str {
        PLUGIN_ID
    }

    async fn on_restore(&self, ctx: Context, snapshot: Vec<u8>) {
        let parsed: ReloadSnapshot = match serde_json::from_slice(&snapshot) {
            Ok(snap) => snap,
            Err(err) => {
                ctx.warn(format!(
                    "[monitors] ignored malformed reload snapshot: {err}"
                ));
                return;
            }
        };
        self.shared.runner.restore_state(
            parsed.run_counts,
            parsed.last_start_ms,
            parsed.run_records,
        );
        let mut st = self.shared.inner.lock().unwrap_or_else(|e| e.into_inner());
        st.pending_restore = parsed.trackers;
    }

    async fn on_snapshot(&self, _ctx: Context) -> Option<Vec<u8>> {
        let now_secs = self.shared.clock.uptime_secs();
        let trackers = {
            let st = self.shared.inner.lock().unwrap_or_else(|e| e.into_inner());
            let mut map = BTreeMap::new();
            for (id, entry) in &st.value_monitors {
                map.insert(
                    id.clone(),
                    SavedValueMonitor {
                        value_template: entry.spec.value_template().to_owned(),
                        enabled: entry.spec.enabled,
                        tracker: entry.tracker.to_snapshot(now_secs),
                        value: entry.value,
                        display: entry.display.clone(),
                        message: entry.message.clone(),
                        detail: entry.detail.clone(),
                    },
                );
            }
            map
        };
        let (run_counts, last_start_ms, run_records) = self.shared.runner.export_reload_state();
        let snap = ReloadSnapshot {
            trackers,
            run_counts,
            last_start_ms,
            run_records,
        };
        let bytes = serde_json::to_vec(&snap).ok()?;
        (bytes.len() <= constants::quotas::SNAPSHOT_BYTES).then_some(bytes)
    }

    async fn on_start(&self, ctx: Context) {
        self.shared.ensure_initialized(&ctx).await;
    }

    async fn on_event(&self, ctx: Context, event: Event) {
        self.shared.ensure_initialized(&ctx).await;
        if event.name.starts_with("core:poll:") {
            let _ = self.shared.evaluate_all(&ctx, false).await;
        }
    }

    async fn on_service_call(
        &self,
        call: CallCtx,
        params: ServiceCallParams,
    ) -> Option<Result<ServiceCallReply, String>> {
        if !is_monitors_service(&params.service) {
            return None;
        }
        self.shared.ensure_initialized(&call).await;

        match params.method.as_str() {
            "configure" => {
                let req: ConfigureRequest = if params.payload.is_empty() {
                    ConfigureRequest::default()
                } else {
                    match serde_json::from_slice(&params.payload) {
                        Ok(req) => req,
                        Err(err) => {
                            return Some(Err(format!("invalid configure request: {err}")));
                        }
                    }
                };
                let monitors = self.shared.configure(&call, req).await;
                Some(encode_json_reply(&json!({
                    "ok": true,
                    "monitors": monitors,
                })))
            }

            "evaluate" => {
                let monitors = self.shared.evaluate_all(&call, false).await;
                Some(encode_json_reply(&json!({
                    "ok": true,
                    "monitors": monitors,
                })))
            }

            "event" => {
                let req: EventRequest = match serde_json::from_slice(&params.payload) {
                    Ok(req) => req,
                    Err(err) => return Some(Err(format!("invalid event request: {err}"))),
                };
                let matched = self.shared.handle_event_rpc(&call, req).await;
                Some(encode_json_reply(&json!({
                    "ok": true,
                    "matched": matched,
                })))
            }

            "snapshot" => {
                let monitors = self.shared.build_monitors_json();
                Some(encode_json_reply(&json!({
                    "monitors": monitors,
                })))
            }

            "cancel_all" => {
                let req: CancelAllRequest = if params.payload.is_empty() {
                    CancelAllRequest::default()
                } else {
                    match serde_json::from_slice(&params.payload) {
                        Ok(req) => req,
                        Err(err) => {
                            return Some(Err(format!("invalid cancel_all request: {err}")));
                        }
                    }
                };
                let reason = req.reason.as_deref().unwrap_or("Flash quit");
                let cancelled = self.shared.runner.cancel_all(reason).await;
                if !cancelled.is_empty() {
                    let _ = self.shared.emit_snapshot_if_changed(&call, false).await;
                }
                Some(encode_json_reply(&json!({ "ok": true })))
            }

            other => Some(Err(format!("unknown monitors.v1 method: {other}"))),
        }
    }

    async fn on_shutdown(&self, _ctx: Context) {
        {
            let mut st = self.shared.inner.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(handle) = st.tick_timer.take() {
                handle.cancel();
            }
        }
        let _ = self.shared.runner.cancel_all("Flash quit").await;
        self.shared.runner.flush_ledger().await;
    }

    async fn doctor_check(&self, call: CallCtx) -> DoctorCheckReply {
        self.shared.ensure_initialized(&call).await;
        let (val_count, evt_count) = {
            let st = self.shared.inner.lock().unwrap_or_else(|e| e.into_inner());
            (st.value_monitors.len(), st.event_monitors.len())
        };
        let active_runs = self.shared.runner.active_count();
        DoctorCheckReply {
            status: DoctorStatus::Ok,
            checks: vec![DoctorCheckEntry {
                name: "monitors".to_owned(),
                status: DoctorStatus::Ok,
                detail: Some(format!(
                    "{val_count} value monitors, {evt_count} event monitors, {active_runs} active runs"
                )),
            }],
        }
    }
}

fn encode_json_reply(value: &Value) -> Result<ServiceCallReply, String> {
    serde_json::to_vec(value)
        .map(|payload| ServiceCallReply { payload })
        .map_err(|err| format!("encode_failed: {err}"))
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;
    use std::sync::atomic::{AtomicI64, AtomicU64, Ordering};

    use flash_plugin::{
        BinaryDecode, HostAlertParams, HostEmitParams, HostNotifyParams, HostStatusEvalParams,
        HostStatusEvalReply, MethodTag, OkReply, ServiceCallContext, TimerSpec,
        testing::TestHarness,
    };

    use super::*;

    struct FakeClock {
        uptime_ms: AtomicU64,
        wall_ms: AtomicI64,
    }

    impl FakeClock {
        fn new(uptime_ms: u64, wall_ms: i64) -> Arc<Self> {
            Arc::new(Self {
                uptime_ms: AtomicU64::new(uptime_ms),
                wall_ms: AtomicI64::new(wall_ms),
            })
        }

        fn advance_ms(&self, delta_ms: u64) {
            self.uptime_ms.fetch_add(delta_ms, Ordering::SeqCst);
            self.wall_ms.fetch_add(delta_ms as i64, Ordering::SeqCst);
        }
    }

    impl MonitorClock for FakeClock {
        fn uptime_secs(&self) -> f64 {
            self.uptime_ms.load(Ordering::SeqCst) as f64 / 1000.0
        }

        fn wall_ms(&self) -> i64 {
            self.wall_ms.load(Ordering::SeqCst)
        }
    }

    fn service_params(method: &str, body: Value) -> ServiceCallParams {
        ServiceCallParams {
            service: SERVICE_INTERFACE.to_owned(),
            method: method.to_owned(),
            payload: serde_json::to_vec(&body).expect("encode body"),
            context: ServiceCallContext {
                origin: "host".to_owned(),
                call_chain: vec!["host".to_owned()],
                depth: 1,
                deadline_ns: 0,
                confirmed_token: None,
                taint: Vec::new(),
            },
        }
    }

    #[tokio::test]
    async fn snapshot_json_schema_matches_value_and_event_contracts() {
        let clock = FakeClock::new(10_000, 1_800_000_020_000);
        let plugin = Arc::new(MonitorsPlugin::with_clock(clock));
        let mut harness = TestHarness::new("monitors-schema");
        let call = harness.call_ctx();

        let cfg = json!({
            "monitors": [
                {
                    "id": "wake",
                    "origin": "config",
                    "enabled": true,
                    "event": ["core:system.woke"],
                    "app": null,
                    "usb": {"vendor_id": 1452, "name": "Studio"},
                    "message": "Mac woke",
                    "run": [["flash", "caffeinate", "off"]],
                    "timeout_s": 600,
                    "cooldown_s": 10
                },
                {
                    "id": "battery",
                    "origin": "default",
                    "enabled": true,
                    "value": "#{flash.sysinfo.power_percent}%%",
                    "message": "Battery low",
                    "detail": "",
                    "warning": 20.0,
                    "error": 10.0,
                    "direction": "below",
                    "interval_s": 60.0,
                    "alert": true,
                    "notify": true
                },
                {
                    "id": "disk",
                    "origin": "default",
                    "enabled": false,
                    "value": "#{flash.sysinfo.disks_percent}%%",
                    "warning": 90.0,
                    "error": 97.0,
                    "direction": "above",
                    "interval_s": 60.0
                }
            ],
            "login_env": {"PATH": "/usr/bin:/bin"}
        });

        let plugin_task = Arc::clone(&plugin);
        let req_task = tokio::spawn(async move {
            plugin_task
                .on_service_call(call, service_params("configure", cfg))
                .await
        });

        // 1) Batched status_eval for enabled value monitor ("battery": value + message).
        let (id, method, payload) = harness.next_host_call().await.expect("status_eval");
        assert_eq!(method, MethodTag::HostStatusEval);
        let eval_req = HostStatusEvalParams::decode_binary(&payload).expect("decode eval");
        assert_eq!(
            eval_req.templates,
            vec!["#{flash.sysinfo.power_percent}%%", "Battery low"]
        );
        harness.reply_host_ok(
            id,
            &HostStatusEvalReply {
                values: vec!["18%".to_owned(), "Battery low".to_owned()],
            },
        );

        // 2) monitors:triggered event.
        let (id, method, payload) = harness.next_host_call().await.expect("emit triggered");
        assert_eq!(method, MethodTag::HostEmit);
        let emit_trig = HostEmitParams::decode_binary(&payload).expect("decode emit");
        assert_eq!(emit_trig.event, EVENT_TRIGGERED);
        assert_eq!(
            emit_trig.payload.to_json_value(),
            json!({"monitor": "battery", "level": "warning"})
        );
        harness.reply_host_ok(id, &OkReply { ok: true });

        // 3) host.alert for warning.
        let (id, method, payload) = harness.next_host_call().await.expect("host.alert");
        assert_eq!(method, MethodTag::HostAlert);
        let alert = HostAlertParams::decode_binary(&payload).expect("decode alert");
        assert_eq!(alert.title, "Battery low");
        assert_eq!(alert.value.as_deref(), Some("18%"));
        assert_eq!(alert.style.as_deref(), Some("warning"));
        harness.reply_host_ok(id, &OkReply { ok: true });

        // 4) host.notify_send for battery.
        let (id, method, payload) = harness.next_host_call().await.expect("host.notify");
        assert_eq!(method, MethodTag::HostNotify);
        let notify = HostNotifyParams::decode_binary(&payload).expect("decode notify");
        assert_eq!(
            notify,
            HostNotifyParams::Send {
                title: "Battery low".to_owned(),
                subtitle: None,
                body: Some("18%".to_owned()),
                sound: Some(false),
                id: Some("monitor.battery".to_owned()),
            }
        );
        harness.reply_host_ok(id, &OkReply { ok: true });

        // 5) monitors:snapshot event carrying monitors + metrics.
        let (id, method, payload) = harness.next_host_call().await.expect("emit snapshot");
        assert_eq!(method, MethodTag::HostEmit);
        let emit_snap = HostEmitParams::decode_binary(&payload).expect("decode snap emit");
        assert_eq!(emit_snap.event, EVENT_SNAPSHOT);
        let snap_val = emit_snap.payload.to_json_value();
        assert_eq!(
            snap_val["metrics"],
            json!([{"monitor": "battery", "value": 18.0, "level": "warning"}])
        );
        harness.reply_host_ok(id, &OkReply { ok: true });

        let reply = req_task.await.unwrap().expect("handled").expect("ok");
        let resp: Value = serde_json::from_slice(&reply.payload).expect("json");
        assert_eq!(resp["ok"], true);
        let monitors = resp["monitors"].as_array().expect("monitors array");
        assert_eq!(monitors.len(), 3);

        // Value monitors first (sorted: battery, disk), then event monitors (wake).
        assert_eq!(monitors[0]["id"], "battery");
        assert_eq!(monitors[1]["id"], "disk");
        assert_eq!(monitors[2]["id"], "wake");

        let value_keys: BTreeSet<&str> = monitors[0]
            .as_object()
            .unwrap()
            .keys()
            .map(String::as_str)
            .collect();
        let expected_value_keys: BTreeSet<&str> = [
            "id",
            "name",
            "origin",
            "kind",
            "enabled",
            "value",
            "display",
            "state",
            "direction",
            "warning",
            "error",
            "interval_s",
            "message",
            "detail",
            "since_ms",
            "last_alert_ms",
            "expression",
            "run",
            "timeout_s",
            "cooldown_s",
            "runs",
            "last_run_ms",
            "last_run",
        ]
        .into_iter()
        .collect();
        assert_eq!(value_keys, expected_value_keys);
        assert_eq!(monitors[0]["kind"], "value");
        assert_eq!(monitors[0]["name"], "Battery");
        assert_eq!(monitors[0]["origin"], "default");
        assert_eq!(monitors[0]["state"], "warning");
        assert_eq!(monitors[0]["value"], 18.0);
        assert_eq!(monitors[0]["last_alert_ms"], 1_800_000_020_000_i64);
        assert!(monitors[0]["run"].is_null());

        // Disabled disk monitor was never evaluated.
        assert_eq!(monitors[1]["enabled"], false);
        assert_eq!(monitors[1]["state"], "unknown");
        assert!(monitors[1]["value"].is_null());

        let event_keys: BTreeSet<&str> = monitors[2]
            .as_object()
            .unwrap()
            .keys()
            .map(String::as_str)
            .collect();
        let expected_event_keys: BTreeSet<&str> = [
            "id",
            "name",
            "origin",
            "kind",
            "enabled",
            "event",
            "app",
            "usb",
            "message",
            "state",
            "run",
            "timeout_s",
            "cooldown_s",
            "runs",
            "last_run_ms",
            "last_run",
        ]
        .into_iter()
        .collect();
        assert_eq!(event_keys, expected_event_keys);
        assert_eq!(monitors[2]["kind"], "event");
        assert_eq!(monitors[2]["state"], "ok");
        assert_eq!(monitors[2]["event"], json!(["core:system.woke"]));
        assert_eq!(
            monitors[2]["usb"],
            json!({"vendor_id": 1452, "name": "Studio"})
        );
        assert_eq!(monitors[2]["run"], json!([["flash", "caffeinate", "off"]]));

        // Host timer should be armed at 60s with TimerPriority::Low.
        let timers = harness.drain_timers();
        let last_timers = timers.last().expect("timer registered");
        assert_eq!(last_timers.len(), 1);
        assert_eq!(
            last_timers.values().next(),
            Some(&TimerSpec::Every {
                seconds: 60.0,
                priority: TimerPriority::Low,
            })
        );
    }

    #[tokio::test]
    async fn event_rpc_matches_and_fires_alert_and_notify() {
        let clock = FakeClock::new(0, 10_000);
        let plugin = Arc::new(MonitorsPlugin::with_clock(clock));
        let mut harness = TestHarness::new("monitors-event-rpc");

        let cfg = json!({
            "monitors": [
                {
                    "id": "safari_launch",
                    "enabled": true,
                    "event": ["core:apps.*"],
                    "app": "com.apple.Safari",
                    "message": "Safari started",
                    "alert": true,
                    "notify": true
                },
                {
                    "id": "disabled_hook",
                    "enabled": false,
                    "event": ["core:apps.*"],
                    "message": "Ignored"
                }
            ]
        });

        let p1 = Arc::clone(&plugin);
        let c1 = harness.call_ctx();
        let t1 = tokio::spawn(async move {
            p1.on_service_call(c1, service_params("configure", cfg))
                .await
        });
        let (id, method, _) = harness.next_host_call().await.expect("emit snapshot");
        assert_eq!(method, MethodTag::HostEmit);
        harness.reply_host_ok(id, &OkReply { ok: true });
        t1.await.unwrap().unwrap().unwrap();

        let p2 = Arc::clone(&plugin);
        let c2 = harness.call_ctx();
        let t2 = tokio::spawn(async move {
            p2.on_service_call(
                c2,
                service_params(
                    "event",
                    json!({
                        "name": "core:apps.launched",
                        "bundle_id": "com.apple.Safari",
                        "payload": {"pid": 42}
                    }),
                ),
            )
            .await
        });

        let (id, method, payload) = harness.next_host_call().await.expect("host.alert");
        assert_eq!(method, MethodTag::HostAlert);
        let alert = HostAlertParams::decode_binary(&payload).unwrap();
        assert_eq!(alert.title, "Safari started");
        assert_eq!(alert.value, None);
        assert_eq!(alert.style, None);
        harness.reply_host_ok(id, &OkReply { ok: true });

        let (id, method, payload) = harness.next_host_call().await.expect("host.notify");
        assert_eq!(method, MethodTag::HostNotify);
        let notify = HostNotifyParams::decode_binary(&payload).unwrap();
        assert_eq!(
            notify,
            HostNotifyParams::Send {
                title: "Safari launch".to_owned(),
                subtitle: None,
                body: Some("Safari started".to_owned()),
                sound: Some(false),
                id: Some("monitor.safari_launch".to_owned()),
            }
        );
        harness.reply_host_ok(id, &OkReply { ok: true });

        let reply = t2.await.unwrap().unwrap().unwrap();
        let resp: Value = serde_json::from_slice(&reply.payload).unwrap();
        assert_eq!(resp, json!({"ok": true, "matched": ["safari_launch"]}));
    }

    #[tokio::test]
    async fn reload_snapshot_preserves_tracker_across_reconfigure() {
        let clock = FakeClock::new(0, 1_000);
        let plugin_a = Arc::new(MonitorsPlugin::with_clock(
            Arc::clone(&clock) as Arc<dyn MonitorClock>
        ));
        let mut harness_a = TestHarness::new("monitors-reload-a");

        let cfg = json!({
            "monitors": [{
                "id": "disk",
                "value": "#{flash.sysinfo.disks_percent}%%",
                "warning": 90.0,
                "error": 97.0,
                "interval_s": 30.0
            }]
        });

        let pa = Arc::clone(&plugin_a);
        let ca = harness_a.call_ctx();
        let cfg_clone = cfg.clone();
        let ta = tokio::spawn(async move {
            pa.on_service_call(ca, service_params("configure", cfg_clone))
                .await
        });
        let (id, _, _) = harness_a.next_host_call().await.unwrap();
        harness_a.reply_host_ok(
            id,
            &HostStatusEvalReply {
                values: vec!["93%".to_owned()],
            },
        );
        // triggered, alert, snapshot
        for _ in 0..3 {
            let (id, _, _) = harness_a.next_host_call().await.unwrap();
            harness_a.reply_host_ok(id, &OkReply { ok: true });
        }
        ta.await.unwrap().unwrap().unwrap();

        let bytes = plugin_a
            .on_snapshot(harness_a.context())
            .await
            .expect("snapshot bytes");

        // Restore into plugin_b and reconfigure with same value expression:
        // observing 93% again must NOT alert a second time.
        clock.advance_ms(10_000);
        let plugin_b = Arc::new(MonitorsPlugin::with_clock(clock));
        let mut harness_b = TestHarness::new("monitors-reload-b");
        plugin_b.on_restore(harness_b.context(), bytes).await;

        let pb = Arc::clone(&plugin_b);
        let cb = harness_b.call_ctx();
        let tb = tokio::spawn(async move {
            pb.on_service_call(cb, service_params("configure", cfg))
                .await
        });
        let (id, method, _) = harness_b.next_host_call().await.unwrap();
        assert_eq!(method, MethodTag::HostStatusEval);
        harness_b.reply_host_ok(
            id,
            &HostStatusEvalReply {
                values: vec!["93%".to_owned()],
            },
        );
        // Only monitors:snapshot should be emitted — no duplicate triggered/alert!
        let (id, method, payload) = harness_b.next_host_call().await.unwrap();
        assert_eq!(method, MethodTag::HostEmit);
        let emitted = HostEmitParams::decode_binary(&payload).unwrap();
        assert_eq!(emitted.event, EVENT_SNAPSHOT);
        harness_b.reply_host_ok(id, &OkReply { ok: true });

        let reply = tb.await.unwrap().unwrap().unwrap();
        let resp: Value = serde_json::from_slice(&reply.payload).unwrap();
        assert_eq!(resp["monitors"][0]["state"], "warning");
        assert_eq!(resp["monitors"][0]["last_alert_ms"], 1_000);
    }

    #[tokio::test]
    async fn on_change_monitor_fires_from_second_distinct_display_onward() {
        let clock = FakeClock::new(0, 1_000);
        let plugin = Arc::new(MonitorsPlugin::with_clock(clock));
        let mut harness = TestHarness::new("monitors-onchange");

        let cfg = json!({
            "monitors": [{
                "id": "wifi",
                "value": "#{flash.network.ssid}",
                "run": [["/usr/bin/true"]],
                "alert": false
            }]
        });

        let p = Arc::clone(&plugin);
        let c = harness.call_ctx();
        let t =
            tokio::spawn(
                async move { p.on_service_call(c, service_params("configure", cfg)).await },
            );
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostStatusEvalReply {
                values: vec!["HomeWiFi".to_owned()],
            },
        );
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(id, &OkReply { ok: true });
        let reply = t.await.unwrap().unwrap().unwrap();
        let resp: Value = serde_json::from_slice(&reply.payload).unwrap();
        assert_eq!(resp["monitors"][0]["runs"], 0, "first reading never fires");

        // Second evaluation with a new display fires the run!
        let p2 = Arc::clone(&plugin);
        let c2 = harness.call_ctx();
        let t2 = tokio::spawn(async move {
            p2.on_service_call(c2, service_params("evaluate", json!({})))
                .await
        });
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostStatusEvalReply {
                values: vec!["OfficeWiFi".to_owned()],
            },
        );
        // Answer every HostEmit (evaluate + run completion) until t2 finishes.
        let mut t2 = t2;
        let reply2 = loop {
            tokio::select! {
                res = &mut t2 => break res.unwrap().unwrap().unwrap(),
                call = harness.next_host_call() => {
                    let (id, method, _) = call.expect("host emit");
                    assert_eq!(method, MethodTag::HostEmit);
                    harness.reply_host_ok(id, &OkReply { ok: true });
                }
            }
        };
        let resp2: Value = serde_json::from_slice(&reply2.payload).unwrap();
        assert_eq!(resp2["monitors"][0]["runs"], 1);
    }

    #[tokio::test]
    async fn removing_all_value_monitors_cancels_host_timer() {
        let clock = FakeClock::new(0, 1_000);
        let plugin = Arc::new(MonitorsPlugin::with_clock(clock));
        let mut harness = TestHarness::new("monitors-timer-cancel");

        let cfg1 = json!({
            "monitors": [{
                "id": "disk",
                "value": "50",
                "warning": 90.0,
                "interval_s": 15.0
            }]
        });
        let p = Arc::clone(&plugin);
        let c = harness.call_ctx();
        let t = tokio::spawn(async move {
            p.on_service_call(c, service_params("configure", cfg1))
                .await
        });
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostStatusEvalReply {
                values: vec!["50".to_owned()],
            },
        );
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(id, &OkReply { ok: true });
        t.await.unwrap().unwrap().unwrap();
        let armed = harness.drain_timers();
        assert_eq!(armed.last().unwrap().len(), 1);

        let p2 = Arc::clone(&plugin);
        let c2 = harness.call_ctx();
        let t2 = tokio::spawn(async move {
            p2.on_service_call(c2, service_params("configure", json!({"monitors": []})))
                .await
        });
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(id, &OkReply { ok: true });
        t2.await.unwrap().unwrap().unwrap();
        let cleared = harness.drain_timers();
        assert!(cleared.last().unwrap().is_empty());
    }
}
