//! Standalone Seatbelt-sandboxed Rust plugin implementing AeroSpace-style
//! tiling trees, emulated workspaces across monitors, layout persistence,
//! `tile` / `workspace` commands, and the public `tiling.v1` service.

pub mod command;
pub mod engine;
pub mod geometry;
pub mod persistence;
pub mod settings;
pub mod solver;
pub mod tree;
pub mod workspaces;

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use flash_plugin::{
    BinaryValue, CallCtx, CommandView, Context, Deadline, DoctorCheckEntry, DoctorCheckReply,
    DoctorStatus, Event, HostWindowBatchOp, HostWindowEntry, Markup, PerformOutcome, PerformParams,
    Plugin, ServiceCallParams, ServiceCallReply, StatusValue, TimerPriority, constants,
    host_events,
};
use serde::{Deserialize, Serialize};
use tokio::sync::Mutex;

use crate::command::{ParsedCommand, TilingOutcome, parse_command};
use crate::engine::{Candidate, TilingEngine, TilingStatus, TilingWindowDriver};
use crate::geometry::{
    AX_WINDOW_ROLE, Frame, Point, WindowFocusDirection, WindowRule, WindowScreenLayout,
};
use crate::persistence::{
    STATE_FILE_NAME, TilingPersistedState, load_persisted, prepare_directory, remove_persisted,
    save_persisted,
};
use crate::settings::TilingSettings;

pub const PLUGIN_ID: &str = "tiling";
pub const EVENT_WORKSPACE_CHANGED: &str = "tiling:workspace.changed";
pub const SERVICE_INTERFACE: &str = "tiling.v1";
pub const SERVICE_INTERFACE_QUALIFIED: &str = "tiling/tiling.v1";
pub const SAVE_DEBOUNCE_MS: u64 = 150;
const MAX_APPLY_BATCH_OPS: usize = 512;
const MAX_SET_MANAGED_IDS: usize = 2048;

// ---------------------------------------------------------------------------
// HostBatchDriver — synchronous collector flushed over host.windows RPCs
// ---------------------------------------------------------------------------

#[derive(Debug, Default)]
pub struct HostBatchDriver {
    window_numbers: HashMap<u64, u32>,
    titles: HashMap<u64, String>,
    frames: HashMap<u64, Frame>,
    pending_ops: Vec<HostWindowBatchOp>,
    pending_raises: Vec<u64>,
}

impl HostBatchDriver {
    pub fn upsert_entry(&mut self, entry: &HostWindowEntry, is_managed: bool) {
        if let Some(num) = entry.window_number {
            self.window_numbers.insert(entry.window_id, num);
        }
        if let Some(title) = entry.title.as_deref()
            && !title.is_empty()
        {
            self.titles.insert(entry.window_id, title.to_owned());
        }
        if !is_managed || !self.frames.contains_key(&entry.window_id) {
            self.frames
                .insert(entry.window_id, Frame::from(entry.frame.clone()));
        }
    }

    pub fn update_frame(&mut self, window_id: u64, frame: Frame) {
        self.frames.insert(window_id, frame);
    }

    pub fn update_title(&mut self, window_id: u64, title: Option<&str>) {
        if let Some(title) = title
            && !title.is_empty()
        {
            self.titles.insert(window_id, title.to_owned());
        }
    }

    pub fn forget_window(&mut self, window_id: u64) {
        self.window_numbers.remove(&window_id);
        self.titles.remove(&window_id);
        self.frames.remove(&window_id);
    }

    pub fn take_pending(&mut self) -> (Vec<HostWindowBatchOp>, Vec<u64>) {
        (
            std::mem::take(&mut self.pending_ops),
            std::mem::take(&mut self.pending_raises),
        )
    }
}

impl TilingWindowDriver<u64> for HostBatchDriver {
    fn tiling_window_number(&self, key: &u64) -> Option<u32> {
        self.window_numbers.get(key).copied()
    }

    fn tiling_title(&self, key: &u64) -> Option<String> {
        self.titles.get(key).cloned()
    }

    fn tiling_frame(&self, key: &u64) -> Option<Frame> {
        self.frames.get(key).copied()
    }

    fn tiling_apply(&mut self, frame: Frame, key: &u64, bounds: Frame) {
        if *key == 0 || !frame.is_finite_positive() {
            return;
        }
        self.frames.insert(*key, frame);
        self.pending_ops.push(HostWindowBatchOp {
            window_id: *key,
            park: false,
            frame: Some(frame.into()),
            bounds: bounds.is_finite_positive().then(|| bounds.into()),
            park_x: None,
            park_y: None,
        });
    }

    fn tiling_park(&mut self, key: &u64, top_left: Point) {
        if *key == 0 || !top_left.x.is_finite() || !top_left.y.is_finite() {
            return;
        }
        if let Some(frame) = self.frames.get(key).copied() {
            self.frames.insert(
                *key,
                Frame::new(
                    top_left.x,
                    top_left.y - frame.height,
                    frame.width,
                    frame.height,
                ),
            );
        }
        self.pending_ops.push(HostWindowBatchOp {
            window_id: *key,
            park: true,
            frame: None,
            bounds: None,
            park_x: Some(top_left.x),
            park_y: Some(top_left.y),
        });
    }

    fn tiling_raise(&mut self, key: &u64) {
        if *key == 0 {
            return;
        }
        self.pending_raises.push(*key);
    }
}

// ---------------------------------------------------------------------------
// Service call schemas (`tiling.v1`)
// ---------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
struct FloatScratchpadRequest {
    window_id: u64,
    pid: i32,
    #[serde(default)]
    bundle_id: Option<String>,
    #[serde(default)]
    app_name: Option<String>,
    frame: Frame,
    #[serde(default)]
    role: Option<String>,
    #[serde(default)]
    subrole: Option<String>,
    #[serde(default)]
    title: Option<String>,
    display_id: String,
}

#[derive(Debug, Serialize)]
struct OkResponse {
    ok: bool,
}

#[derive(Debug, Deserialize)]
struct RouteWindowMoveRequest {
    window_id: u64,
    position: String,
}

#[derive(Debug, Serialize)]
struct HandledResponse {
    handled: bool,
}

#[derive(Debug, Deserialize)]
struct FocusDirectionalRequest {
    window_id: u64,
    direction: String,
}

#[derive(Debug, Serialize)]
struct FocusDirectionalResponse {
    handled: bool,
    target_window_id: Option<u64>,
}

// ---------------------------------------------------------------------------
// Plugin state & flush pipeline
// ---------------------------------------------------------------------------

struct PluginState {
    initialized: bool,
    pending_reload_snapshot: Option<TilingPersistedState>,
    engine: TilingEngine<u64, HostBatchDriver>,
    last_managed_ids: Option<Vec<u64>>,
    last_focused_window_id: Option<u64>,
    last_emitted_status: Option<TilingStatus>,
    save_deadline: Option<Deadline>,
}

impl Default for PluginState {
    fn default() -> Self {
        Self {
            initialized: false,
            pending_reload_snapshot: None,
            engine: TilingEngine::new(
                HostBatchDriver::default(),
                TilingSettings::default(),
                Vec::new(),
            ),
            last_managed_ids: None,
            last_focused_window_id: None,
            last_emitted_status: None,
            save_deadline: None,
        }
    }
}

struct FlushPlan {
    set_managed: Option<Vec<u64>>,
    batch_ops: Vec<HostWindowBatchOp>,
    raises: Vec<u64>,
    status: Option<TilingStatus>,
    workspace_event: Option<BinaryValue>,
    remove_persisted: bool,
}

impl PluginState {
    fn build_flush_plan(
        &mut self,
        shared: &Arc<Mutex<PluginState>>,
        ctx: &Context,
        force_status: bool,
        remove_persisted: bool,
    ) -> FlushPlan {
        let mut managed_ids = self.engine.managed_keys();
        managed_ids.sort_unstable();
        managed_ids.truncate(MAX_SET_MANAGED_IDS);
        let set_managed = if self.last_managed_ids.as_ref() != Some(&managed_ids) {
            self.last_managed_ids = Some(managed_ids.clone());
            Some(managed_ids)
        } else {
            None
        };

        let (batch_ops, raises) = self.engine.driver_mut().take_pending();
        let layout_dirty = self.engine.take_layout_dirty();
        let status_changes = self.engine.take_status_changes();

        let status = if let Some(last) = status_changes.into_iter().last() {
            Some(last)
        } else if force_status {
            Some(self.engine.status())
        } else {
            None
        };

        let workspace_event = status.as_ref().and_then(|current| {
            let payload = current.workspace_change_payload(self.last_emitted_status.as_ref());
            if payload.is_some() {
                self.last_emitted_status = Some(current.clone());
            }
            payload
        });

        if remove_persisted {
            if let Some(prev) = self.save_deadline.take() {
                prev.cancel();
            }
        } else if layout_dirty && self.engine.settings().persist {
            if let Some(prev) = self.save_deadline.take() {
                prev.cancel();
            }
            let state = Arc::clone(shared);
            self.save_deadline = Some(ctx.after(
                Duration::from_millis(SAVE_DEBOUNCE_MS),
                TimerPriority::Low,
                move |tick_ctx| async move {
                    persist_snapshot(&state, &tick_ctx).await;
                },
            ));
        }

        FlushPlan {
            set_managed,
            batch_ops,
            raises,
            status,
            workspace_event,
            remove_persisted,
        }
    }
}

async fn execute_flush(ctx: &Context, plan: FlushPlan) {
    if let Some(window_ids) = plan.set_managed
        && let Err(err) = ctx.host().windows_set_managed(true, window_ids).await
    {
        ctx.debug(format!("[tiling] host.windows set_managed failed: {err}"));
    }

    for chunk in plan.batch_ops.chunks(MAX_APPLY_BATCH_OPS) {
        if let Err(err) = ctx.host().windows_apply_batch(chunk.to_vec()).await {
            ctx.debug(format!("[tiling] host.windows apply_batch failed: {err}"));
        }
    }

    for window_id in plan.raises {
        if let Err(err) = ctx.host().windows_raise(window_id, None).await {
            ctx.debug(format!(
                "[tiling] host.windows raise({window_id}) failed: {err}"
            ));
        }
    }

    if let Some(status) = plan.status {
        let focused = status.focused.as_deref().unwrap_or("");
        let listed = status.listed.join(" ");
        ctx.status([
            ("workspace", StatusValue::text(Markup::text(focused))),
            ("workspaces", StatusValue::text(Markup::text(listed))),
        ]);
    }

    if let Some(payload) = plan.workspace_event
        && let Err(err) = ctx.host().emit(EVENT_WORKSPACE_CHANGED, payload).await
    {
        ctx.debug(format!(
            "[tiling] emit {EVENT_WORKSPACE_CHANGED} failed: {err}"
        ));
    }

    if plan.remove_persisted {
        let path = ctx.data_dir().join(STATE_FILE_NAME);
        if let Err(err) = remove_persisted(&path).await {
            ctx.warn(format!("[tiling] remove persisted state failed: {err}"));
        }
    }
}

async fn persist_snapshot(shared: &Arc<Mutex<PluginState>>, ctx: &Context) {
    let snapshot = {
        let guard = shared.lock().await;
        if !guard.initialized || !guard.engine.settings().persist {
            return;
        }
        guard.engine.snapshot()
    };
    let path = ctx.data_dir().join(STATE_FILE_NAME);
    if let Err(err) = save_persisted(&path, &snapshot).await {
        ctx.warn(format!("[tiling] layout_save_failed: {err}"));
    }
}

// ---------------------------------------------------------------------------
// Payload & window conversion helpers
// ---------------------------------------------------------------------------

fn is_tiling_service(service: &str) -> bool {
    service == SERVICE_INTERFACE || service == SERVICE_INTERFACE_QUALIFIED
}

fn is_active_on_screens(entry: &HostWindowEntry, screens: &[WindowScreenLayout]) -> bool {
    let frame = Frame::from(entry.frame.clone());
    !entry.minimized
        && entry.on_active_space
        && frame.is_finite_positive()
        && (screens.is_empty() || screens.iter().any(|s| s.frame.intersects(frame)))
}

fn candidate_from_entry(entry: &HostWindowEntry) -> Candidate<u64> {
    Candidate {
        key: entry.window_id,
        pid: entry.pid,
        bundle_id: entry.bundle_id.clone(),
        app_name: entry.app_name.clone(),
        frame: Frame::from(entry.frame.clone()),
        role: entry
            .role
            .clone()
            .or_else(|| Some(AX_WINDOW_ROLE.to_owned())),
        subrole: entry.subrole.clone(),
        title: entry.title.clone().filter(|t| !t.is_empty()),
    }
}

fn parse_rect(value: &BinaryValue) -> Option<Frame> {
    let x = value.get("x")?.as_f64()?;
    let y = value.get("y")?.as_f64()?;
    let width = value.get("width")?.as_f64()?;
    let height = value.get("height")?.as_f64()?;
    Some(Frame::new(x, y, width, height))
}

fn parse_point(value: &BinaryValue) -> Option<Point> {
    let x = value.get("x")?.as_f64()?;
    let y = value.get("y")?.as_f64()?;
    Some(Point::new(x, y))
}

fn parse_screen(value: &BinaryValue) -> Option<WindowScreenLayout> {
    let identity = value.get("identity")?.as_str()?.to_owned();
    let frame = parse_rect(value.get("frame")?)?;
    let usable_frame = parse_rect(value.get("usable_frame")?)?;
    let is_main = value
        .get("is_main")
        .and_then(BinaryValue::as_bool)
        .unwrap_or(frame.x == 0.0 && frame.y == 0.0);
    let is_active = value
        .get("is_active")
        .and_then(BinaryValue::as_bool)
        .unwrap_or(false);
    Some(WindowScreenLayout {
        identity,
        frame,
        usable_frame,
        is_main,
        is_active,
    })
}

fn parse_window_entry(value: &BinaryValue) -> Option<HostWindowEntry> {
    let window_id = value.get("window_id")?.as_u64()?;
    let pid = i32::try_from(value.get("pid")?.as_i64()?).ok()?;
    let frame = parse_rect(value.get("frame")?)?;
    let bundle_id = value
        .get("bundle_id")
        .and_then(BinaryValue::as_str)
        .map(ToOwned::to_owned);
    let app_name = value
        .get("app_name")
        .and_then(BinaryValue::as_str)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);
    let title = value
        .get("title")
        .and_then(BinaryValue::as_str)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned);
    let window_number = value
        .get("window_number")
        .and_then(BinaryValue::as_u64)
        .and_then(|n| u32::try_from(n).ok());
    let role = value
        .get("role")
        .and_then(BinaryValue::as_str)
        .map(ToOwned::to_owned);
    let subrole = value
        .get("subrole")
        .and_then(BinaryValue::as_str)
        .map(ToOwned::to_owned);
    let minimized = value
        .get("minimized")
        .and_then(BinaryValue::as_bool)
        .unwrap_or(false);
    let on_active_space = value
        .get("on_active_space")
        .and_then(BinaryValue::as_bool)
        .unwrap_or(true);
    Some(HostWindowEntry {
        window_id,
        pid,
        bundle_id,
        app_name,
        title,
        window_number,
        frame: frame.into(),
        role,
        subrole,
        minimized,
        on_active_space,
    })
}

// ---------------------------------------------------------------------------
// TilingPlugin
// ---------------------------------------------------------------------------

#[derive(Default)]
pub struct TilingPlugin {
    state: Arc<Mutex<PluginState>>,
}

pub fn plugin() -> TilingPlugin {
    TilingPlugin::default()
}

impl TilingPlugin {
    async fn ensure_initialized(&self, ctx: &Context) {
        {
            let guard = self.state.lock().await;
            if guard.initialized {
                return;
            }
        }

        let settings = TilingSettings::from_config(&ctx.config_all());

        let disk_saved = {
            let has_reload = self.state.lock().await.pending_reload_snapshot.is_some();
            if !has_reload && settings.persist {
                let path = ctx.data_dir().join(STATE_FILE_NAME);
                match load_persisted(&path).await {
                    Ok(state) => state,
                    Err(err) => {
                        ctx.warn(format!("[tiling] layout_unreadable: {err}"));
                        None
                    }
                }
            } else {
                None
            }
        };

        let rules: Vec<WindowRule> = match ctx.host().windows_rules().await {
            Ok(reply) => reply.rules.into_iter().map(WindowRule::from_host).collect(),
            Err(err) => {
                ctx.warn(format!("[tiling] host.windows window_rules failed: {err}"));
                Vec::new()
            }
        };

        let screens: Vec<WindowScreenLayout> = match ctx.host().windows_screens().await {
            Ok(reply) => reply
                .screens
                .into_iter()
                .map(WindowScreenLayout::from)
                .collect(),
            Err(err) => {
                ctx.warn(format!("[tiling] host.windows screens failed: {err}"));
                Vec::new()
            }
        };

        let list = match ctx.host().windows_list().await {
            Ok(reply) => Some(reply),
            Err(err) => {
                ctx.warn(format!("[tiling] host.windows list failed: {err}"));
                None
            }
        };

        let plan = {
            let mut guard = self.state.lock().await;
            if guard.initialized {
                return;
            }
            let saved = guard.pending_reload_snapshot.take().or(disk_saved);
            guard.engine = TilingEngine::new(HostBatchDriver::default(), settings, rules);
            if let Some(saved) = saved {
                guard.engine.restore(saved);
            }
            if !screens.is_empty() {
                guard.engine.set_screens(screens);
            }
            if let Some(list) = list {
                let current_screens = guard.engine.screens().to_vec();
                let mut candidates = Vec::new();
                for entry in &list.windows {
                    if !is_active_on_screens(entry, &current_screens) {
                        continue;
                    }
                    let managed = guard.engine.manages(&entry.window_id);
                    guard.engine.driver_mut().upsert_entry(entry, managed);
                    candidates.push(candidate_from_entry(entry));
                }
                guard.engine.adopt(candidates);
                if let Some(focused_id) = list.focused_window_id {
                    guard.last_focused_window_id = Some(focused_id);
                    guard.engine.focus(focused_id);
                }
            }
            guard.initialized = true;
            guard.build_flush_plan(&self.state, ctx, true, false)
        };

        execute_flush(ctx, plan).await;
    }
}

impl Plugin for TilingPlugin {
    fn id(&self) -> &'static str {
        PLUGIN_ID
    }

    async fn on_restore(&self, ctx: Context, snapshot: Vec<u8>) {
        match TilingPersistedState::decode(&snapshot) {
            Ok(saved) => {
                let mut guard = self.state.lock().await;
                guard.pending_reload_snapshot = Some(saved);
            }
            Err(err) => {
                ctx.warn(format!("[tiling] reload snapshot unreadable: {err}"));
            }
        }
    }

    async fn on_start(&self, ctx: Context) {
        self.ensure_initialized(&ctx).await;
    }

    async fn on_snapshot(&self, _ctx: Context) -> Option<Vec<u8>> {
        let state = {
            let guard = self.state.lock().await;
            if guard.initialized {
                guard.engine.snapshot()
            } else if let Some(saved) = &guard.pending_reload_snapshot {
                saved.clone()
            } else {
                return None;
            }
        };
        let bytes = state.encode_compact().ok()?;
        (bytes.len() <= constants::quotas::SNAPSHOT_BYTES).then_some(bytes)
    }

    async fn on_event(&self, ctx: Context, event: Event) {
        self.ensure_initialized(&ctx).await;

        match event.name.as_str() {
            host_events::CONFIG_CHANGED => {
                let map = event
                    .payload
                    .as_map()
                    .cloned()
                    .unwrap_or_else(|| ctx.config_all());
                let new_settings = TilingSettings::from_config(&map);
                let plan = {
                    let mut guard = self.state.lock().await;
                    let remove_file = !new_settings.persist;
                    guard.engine.update_settings(new_settings);
                    guard.build_flush_plan(&self.state, &ctx, false, remove_file)
                };
                execute_flush(&ctx, plan).await;
            }

            host_events::WINDOWS_RULES_CHANGED => {
                let rules: Vec<WindowRule> = if let Some(arr) =
                    event.payload.get("rules").and_then(BinaryValue::as_array)
                {
                    arr.iter()
                        .filter_map(WindowRule::from_binary_value)
                        .collect()
                } else {
                    match ctx.host().windows_rules().await {
                        Ok(reply) => reply.rules.into_iter().map(WindowRule::from_host).collect(),
                        Err(err) => {
                            ctx.warn(format!("[tiling] host.windows window_rules failed: {err}"));
                            return;
                        }
                    }
                };
                let mut guard = self.state.lock().await;
                guard.engine.update_window_rules(rules);
            }

            host_events::SCREENS_CHANGED => {
                let screens: Vec<WindowScreenLayout> = if let Some(arr) =
                    event.payload.get("screens").and_then(BinaryValue::as_array)
                {
                    arr.iter().filter_map(parse_screen).collect()
                } else {
                    match ctx.host().windows_screens().await {
                        Ok(reply) => reply
                            .screens
                            .into_iter()
                            .map(WindowScreenLayout::from)
                            .collect(),
                        Err(err) => {
                            ctx.warn(format!("[tiling] host.windows screens failed: {err}"));
                            return;
                        }
                    }
                };
                if screens.is_empty() {
                    return;
                }
                let plan = {
                    let mut guard = self.state.lock().await;
                    guard.engine.set_screens(screens);
                    guard.build_flush_plan(&self.state, &ctx, false, false)
                };
                execute_flush(&ctx, plan).await;
            }

            host_events::WINDOWS_CATALOG => {
                let Some(arr) = event.payload.get("windows").and_then(BinaryValue::as_array) else {
                    return;
                };
                let entries: Vec<HostWindowEntry> =
                    arr.iter().filter_map(parse_window_entry).collect();
                let focused_hint = event
                    .payload
                    .get("focused_window_id")
                    .and_then(BinaryValue::as_u64);
                let plan = {
                    let mut guard = self.state.lock().await;
                    if let Some(fid) = focused_hint {
                        guard.last_focused_window_id = Some(fid);
                    }
                    let current_screens = guard.engine.screens().to_vec();
                    let mut new_ids = Vec::new();
                    let mut candidates = Vec::new();
                    for entry in &entries {
                        let managed = guard.engine.manages(&entry.window_id);
                        guard.engine.driver_mut().upsert_entry(entry, managed);
                        if !managed && is_active_on_screens(entry, &current_screens) {
                            new_ids.push(entry.window_id);
                            candidates.push(candidate_from_entry(entry));
                        }
                    }
                    if !candidates.is_empty() {
                        guard.engine.adopt(candidates);
                        if let Some(fid) = focused_hint.or(guard.last_focused_window_id)
                            && new_ids.contains(&fid)
                        {
                            guard.engine.focus(fid);
                        }
                    }
                    guard.build_flush_plan(&self.state, &ctx, false, false)
                };
                execute_flush(&ctx, plan).await;
            }

            host_events::WINDOWS_FOCUSED => {
                let window_node = event.payload.get("window").unwrap_or(&event.payload);
                let Some(window_id) = event
                    .payload
                    .get("window_id")
                    .and_then(BinaryValue::as_u64)
                    .or_else(|| window_node.get("window_id").and_then(BinaryValue::as_u64))
                else {
                    return;
                };
                let parsed_entry = parse_window_entry(window_node);
                let plan = {
                    let mut guard = self.state.lock().await;
                    guard.last_focused_window_id = Some(window_id);
                    if let Some(entry) = parsed_entry {
                        let managed = guard.engine.manages(&entry.window_id);
                        guard.engine.driver_mut().upsert_entry(&entry, managed);
                        let current_screens = guard.engine.screens().to_vec();
                        if !managed && is_active_on_screens(&entry, &current_screens) {
                            guard.engine.adopt(vec![candidate_from_entry(&entry)]);
                        }
                    }
                    guard.engine.focus(window_id);
                    guard.build_flush_plan(&self.state, &ctx, false, false)
                };
                execute_flush(&ctx, plan).await;
            }

            host_events::WINDOWS_REMOVED => {
                let Some(window_id) = event.payload.get("window_id").and_then(BinaryValue::as_u64)
                else {
                    return;
                };
                let plan = {
                    let mut guard = self.state.lock().await;
                    guard.engine.forget(&window_id);
                    guard.engine.driver_mut().forget_window(window_id);
                    if guard.last_focused_window_id == Some(window_id) {
                        guard.last_focused_window_id = None;
                    }
                    guard.build_flush_plan(&self.state, &ctx, false, false)
                };
                execute_flush(&ctx, plan).await;
            }

            host_events::WINDOWS_DRAG_SETTLED => {
                let Some(window_id) = event.payload.get("window_id").and_then(BinaryValue::as_u64)
                else {
                    return;
                };
                let Some(frame) = event.payload.get("frame").and_then(parse_rect) else {
                    return;
                };
                let pointer = event
                    .payload
                    .get("pointer")
                    .and_then(parse_point)
                    .or_else(|| {
                        let x = event.payload.get("pointer_x")?.as_f64()?;
                        let y = event.payload.get("pointer_y")?.as_f64()?;
                        Some(Point::new(x, y))
                    });
                let resized = event
                    .payload
                    .get("resized")
                    .and_then(BinaryValue::as_bool)
                    .unwrap_or(false);
                let plan = {
                    let mut guard = self.state.lock().await;
                    guard.engine.driver_mut().update_frame(window_id, frame);
                    if resized {
                        guard.engine.user_resized(&window_id, frame);
                    } else {
                        guard.engine.user_moved(&window_id, frame, pointer);
                    }
                    guard.build_flush_plan(&self.state, &ctx, false, false)
                };
                execute_flush(&ctx, plan).await;
            }

            host_events::APPS_TERMINATED => {
                let Some(pid) = event.pid else { return };
                let plan = {
                    let mut guard = self.state.lock().await;
                    let removed = guard.engine.forget_pid(pid);
                    for id in removed {
                        guard.engine.driver_mut().forget_window(id);
                        if guard.last_focused_window_id == Some(id) {
                            guard.last_focused_window_id = None;
                        }
                    }
                    guard.build_flush_plan(&self.state, &ctx, false, false)
                };
                execute_flush(&ctx, plan).await;
            }

            "core:poll:save" => {
                persist_snapshot(&self.state, &ctx).await;
            }

            _ => {}
        }
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        let Some(view) = CommandView::from_params(&params) else {
            return PerformOutcome::unhandled();
        };
        let command = match parse_command(view) {
            Ok(Some(cmd)) => cmd,
            Ok(None) => return PerformOutcome::unhandled(),
            Err(reason) => return PerformOutcome::fail(reason),
        };

        self.ensure_initialized(&call).await;

        let (outcome, plan) = {
            let mut guard = self.state.lock().await;
            let outcome = match command {
                ParsedCommand::Tile(cmd) => guard.engine.perform_tile(cmd),
                ParsedCommand::Workspace(cmd) => guard.engine.perform_workspace(cmd),
            };
            let plan = guard.build_flush_plan(&self.state, &call, false, false);
            (outcome, plan)
        };

        execute_flush(&call, plan).await;

        match outcome {
            TilingOutcome::Done => PerformOutcome::ok(),
            TilingOutcome::Output(text) => PerformOutcome::ok().message(text),
            TilingOutcome::Failed(reason) => PerformOutcome::fail(reason),
        }
    }

    async fn on_service_call(
        &self,
        call: CallCtx,
        params: ServiceCallParams,
    ) -> Option<Result<ServiceCallReply, String>> {
        if !is_tiling_service(&params.service) {
            return None;
        }
        self.ensure_initialized(&call).await;

        match params.method.as_str() {
            "float_scratchpad" => {
                let req: FloatScratchpadRequest = match serde_json::from_slice(&params.payload) {
                    Ok(req) => req,
                    Err(err) => {
                        return Some(Err(format!("invalid float_scratchpad request: {err}")));
                    }
                };
                let plan = {
                    let mut guard = self.state.lock().await;
                    guard
                        .engine
                        .driver_mut()
                        .update_frame(req.window_id, req.frame);
                    guard
                        .engine
                        .driver_mut()
                        .update_title(req.window_id, req.title.as_deref());
                    let candidate = Candidate {
                        key: req.window_id,
                        pid: req.pid,
                        bundle_id: req.bundle_id,
                        app_name: req.app_name,
                        frame: req.frame,
                        role: req.role.or_else(|| Some(AX_WINDOW_ROLE.to_owned())),
                        subrole: req.subrole,
                        title: req.title.filter(|t| !t.is_empty()),
                    };
                    guard
                        .engine
                        .float_scratchpad(candidate, req.frame, &req.display_id);
                    guard.last_focused_window_id = Some(req.window_id);
                    guard.build_flush_plan(&self.state, &call, false, false)
                };
                execute_flush(&call, plan).await;
                Some(
                    serde_json::to_vec(&OkResponse { ok: true })
                        .map(|payload| ServiceCallReply { payload })
                        .map_err(|err| format!("encode_failed: {err}")),
                )
            }

            "route_window_move" => {
                let req: RouteWindowMoveRequest = match serde_json::from_slice(&params.payload) {
                    Ok(req) => req,
                    Err(err) => {
                        return Some(Err(format!("invalid route_window_move request: {err}")));
                    }
                };
                let (handled, plan) = {
                    let mut guard = self.state.lock().await;
                    let handled = guard
                        .engine
                        .route_window_move(&req.window_id, &req.position);
                    let plan = if handled {
                        Some(guard.build_flush_plan(&self.state, &call, false, false))
                    } else {
                        None
                    };
                    (handled, plan)
                };
                if let Some(plan) = plan {
                    execute_flush(&call, plan).await;
                }
                Some(
                    serde_json::to_vec(&HandledResponse { handled })
                        .map(|payload| ServiceCallReply { payload })
                        .map_err(|err| format!("encode_failed: {err}")),
                )
            }

            "focus_directional" => {
                let req: FocusDirectionalRequest = match serde_json::from_slice(&params.payload) {
                    Ok(req) => req,
                    Err(err) => {
                        return Some(Err(format!("invalid focus_directional request: {err}")));
                    }
                };
                let Some(direction) = WindowFocusDirection::parse(&req.direction) else {
                    return Some(Err(format!(
                        "invalid direction {:?} (expected left, right, up, or down)",
                        req.direction
                    )));
                };
                let (target, plan) = {
                    let mut guard = self.state.lock().await;
                    if !guard.engine.manages(&req.window_id) {
                        (None, None)
                    } else {
                        guard.engine.focus(req.window_id);
                        let target = guard.engine.focus_directional(direction);
                        if let Some(tid) = target {
                            guard.last_focused_window_id = Some(tid);
                        }
                        let plan = guard.build_flush_plan(&self.state, &call, false, false);
                        (target, Some(plan))
                    }
                };
                if let Some(plan) = plan {
                    execute_flush(&call, plan).await;
                }
                let response = FocusDirectionalResponse {
                    handled: target.is_some(),
                    target_window_id: target,
                };
                Some(
                    serde_json::to_vec(&response)
                        .map(|payload| ServiceCallReply { payload })
                        .map_err(|err| format!("encode_failed: {err}")),
                )
            }

            other => Some(Err(format!("unknown tiling.v1 method: {other}"))),
        }
    }

    async fn on_shutdown(&self, ctx: Context) {
        let snapshot = {
            let mut guard = self.state.lock().await;
            if let Some(prev) = guard.save_deadline.take() {
                prev.cancel();
            }
            if guard.initialized && guard.engine.settings().persist {
                Some(guard.engine.snapshot())
            } else {
                None
            }
        };
        if let Some(snapshot) = snapshot {
            let path = ctx.data_dir().join(STATE_FILE_NAME);
            if let Err(err) = save_persisted(&path, &snapshot).await {
                ctx.warn(format!("[tiling] shutdown layout_save_failed: {err}"));
            }
        }
    }

    async fn doctor_check(&self, call: CallCtx) -> DoctorCheckReply {
        if let Err(err) = prepare_directory(call.data_dir()).await {
            return DoctorCheckReply {
                status: DoctorStatus::Warn,
                checks: vec![DoctorCheckEntry {
                    name: "storage".to_owned(),
                    status: DoctorStatus::Warn,
                    detail: Some(format!("Tiling data directory unavailable: {err}")),
                }],
            };
        }
        let guard = self.state.lock().await;
        let detail = if guard.initialized {
            let ws_count = guard.engine.workspaces().listed().len();
            let win_count = guard.engine.managed_keys().len();
            let focused = guard.engine.workspaces().focused().unwrap_or("-");
            format!(
                "{ws_count} workspaces, {win_count} managed windows, focused {focused}, persist={}",
                guard.engine.settings().persist
            )
        } else {
            "not initialized yet".to_owned()
        };
        DoctorCheckReply {
            status: DoctorStatus::Ok,
            checks: vec![DoctorCheckEntry {
                name: "tiling".to_owned(),
                status: DoctorStatus::Ok,
                detail: Some(detail),
            }],
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    use flash_plugin::{
        BinaryDecode, HostEmitParams, HostWindowScreen, HostWindowsListReply, HostWindowsParams,
        HostWindowsRulesReply, HostWindowsScreensReply, MethodTag, OkReply, Rect as WireRect,
        ServiceCallContext, testing::TestHarness,
    };
    use serde_json::{Value, json};

    use crate::geometry::AX_STANDARD_WINDOW_SUBROLE;
    use crate::settings::{TilingGaps, TilingLayoutKind, TilingMonitorPattern, TilingOrientation};

    fn service_context(origin: &str) -> ServiceCallContext {
        ServiceCallContext {
            origin: origin.to_owned(),
            call_chain: vec![origin.to_owned()],
            depth: 1,
            deadline_ns: 0,
            confirmed_token: None,
            taint: Vec::new(),
        }
    }

    fn main_wire_screen() -> HostWindowScreen {
        HostWindowScreen {
            identity: "MAIN".to_owned(),
            frame: WireRect::new(0.0, 0.0, 1000.0, 600.0),
            usable_frame: WireRect::new(0.0, 0.0, 1000.0, 600.0),
            is_main: true,
            is_active: true,
        }
    }

    fn side_wire_screen() -> HostWindowScreen {
        HostWindowScreen {
            identity: "SIDE".to_owned(),
            frame: WireRect::new(1000.0, 0.0, 800.0, 600.0),
            usable_frame: WireRect::new(1000.0, 0.0, 800.0, 600.0),
            is_main: false,
            is_active: false,
        }
    }

    fn wire_window(id: u64, pid: i32, bundle: &str, title: &str) -> HostWindowEntry {
        HostWindowEntry {
            window_id: id,
            pid,
            bundle_id: Some(bundle.to_owned()),
            app_name: Some("App".to_owned()),
            title: Some(title.to_owned()),
            window_number: Some(id as u32),
            frame: WireRect::new(100.0, 100.0, 300.0, 200.0),
            role: Some(AX_WINDOW_ROLE.to_owned()),
            subrole: Some(AX_STANDARD_WINDOW_SUBROLE.to_owned()),
            minimized: false,
            on_active_space: true,
        }
    }

    async fn respond_host_calls(
        harness: &mut TestHarness,
        screens: Vec<HostWindowScreen>,
        windows: Vec<HostWindowEntry>,
        focused_window_id: Option<u64>,
        expect_calls: usize,
    ) -> (Vec<Vec<HostWindowBatchOp>>, Vec<u64>, Vec<HostEmitParams>) {
        let mut batches = Vec::new();
        let mut raises = Vec::new();
        let mut emits = Vec::new();
        for _ in 0..expect_calls {
            let Some((id, method, payload)) = harness.next_host_call().await else {
                break;
            };
            match method {
                MethodTag::HostWindows => {
                    let params = HostWindowsParams::decode_binary(&payload).unwrap();
                    match params {
                        HostWindowsParams::WindowRules => {
                            harness.reply_host_ok(id, &HostWindowsRulesReply { rules: Vec::new() });
                        }
                        HostWindowsParams::Screens => {
                            harness.reply_host_ok(
                                id,
                                &HostWindowsScreensReply {
                                    screens: screens.clone(),
                                },
                            );
                        }
                        HostWindowsParams::List => {
                            harness.reply_host_ok(
                                id,
                                &HostWindowsListReply {
                                    windows: windows.clone(),
                                    focused_window_id,
                                },
                            );
                        }
                        HostWindowsParams::SetManaged { .. } => {
                            harness.reply_host_ok(id, &OkReply { ok: true });
                        }
                        HostWindowsParams::ApplyBatch { ops } => {
                            batches.push(ops);
                            harness.reply_host_ok(id, &OkReply { ok: true });
                        }
                        HostWindowsParams::Raise { window_id, .. } => {
                            raises.push(window_id);
                            harness.reply_host_ok(id, &OkReply { ok: true });
                        }
                        _ => {
                            harness.reply_host_ok(id, &OkReply { ok: true });
                        }
                    }
                }
                MethodTag::HostEmit => {
                    let emit = HostEmitParams::decode_binary(&payload).unwrap();
                    emits.push(emit);
                    harness.reply_host_ok(id, &OkReply { ok: true });
                }
                other => panic!("unexpected host call: {other:?}"),
            }
        }
        (batches, raises, emits)
    }

    #[test]
    fn manifest_matches_plugin_contract() {
        let manifest: Value = serde_json::from_str(include_str!("../manifest.json")).unwrap();
        assert_eq!(manifest["id"], "tiling");
        assert_eq!(manifest["detect"], "opt_in");
        assert_eq!(manifest["binary"], "flash-plugin-tiling");
        assert!(manifest.get("activation").is_none());
        assert_eq!(manifest["capabilities"], json!(["windows", "app_control"]));
        assert_eq!(manifest["emits"], json!(["tiling:workspace.changed"]));
        assert_eq!(manifest["status"], json!(["workspace", "workspaces"]));
        assert_eq!(manifest["services"][0]["interface"], "tiling.v1");
        assert_eq!(manifest["services"][0]["effect"], "local_write");
        assert_eq!(manifest["services"][0]["visibility"], "public");
        assert!(
            manifest["settings"]["gap_inner_horizontal"]
                .get("default")
                .is_none()
        );
        assert!(
            manifest["settings"]["gap_outer_left"]
                .get("default")
                .is_none()
        );
        assert_eq!(manifest["settings"]["persist"]["default"], true);
        assert_eq!(manifest["commands"].as_array().unwrap().len(), 16);
    }

    #[test]
    fn settings_parse_flat_gaps_and_monitor_pins() {
        let raw = BinaryValue::from_json_value(json!({
            "persist": false,
            "layout": "accordion",
            "orientation": "vertical",
            "accordion_padding": 45,
            "workspaces": ["1", "2", "bad name", "2", "web"],
            "gap_inner": 8,
            "gap_inner_vertical": 12,
            "gap_outer": 10,
            "gap_outer_top": 24,
            "monitors": ["1=main", "9 = secondary", "2=2", "bad = 0"]
        }));
        let settings = TilingSettings::from_config(raw.as_map().unwrap());
        assert!(!settings.persist);
        assert_eq!(settings.layout, TilingLayoutKind::Accordion);
        assert_eq!(settings.orientation, Some(TilingOrientation::Vertical));
        assert_eq!(settings.accordion_padding, 45.0);
        assert_eq!(settings.workspaces, vec!["1", "2", "web"]);
        assert_eq!(
            settings.gaps,
            TilingGaps {
                inner_horizontal: 8.0,
                inner_vertical: 12.0,
                outer_left: 10.0,
                outer_right: 10.0,
                outer_top: 24.0,
                outer_bottom: 10.0,
            }
        );
        assert_eq!(settings.pinned.get("1"), Some(&TilingMonitorPattern::Main));
        assert_eq!(
            settings.pinned.get("9"),
            Some(&TilingMonitorPattern::Secondary)
        );
        assert_eq!(
            settings.pinned.get("2"),
            Some(&TilingMonitorPattern::Index(2))
        );
        assert!(!settings.pinned.contains_key("bad"));
    }

    #[tokio::test]
    async fn mount_commands_services_and_debounced_persistence() {
        let mut harness = TestHarness::with_json_config(
            PLUGIN_ID,
            json!({
                "persist": true,
                "workspaces": ["1", "2", "3"]
            }),
        );
        let plugin = Arc::new(plugin());
        let ctx = harness.context();

        // 1. Mount / on_start: rules, screens, list -> set_managed, apply_batch, emit workspace.changed.
        let p = Arc::clone(&plugin);
        let start_ctx = ctx.clone();
        let start_task = tokio::spawn(async move {
            p.on_start(start_ctx).await;
        });
        let (batches, _, emits) = respond_host_calls(
            &mut harness,
            vec![main_wire_screen(), side_wire_screen()],
            vec![
                wire_window(10, 100, "com.example.A", "Alpha"),
                wire_window(11, 100, "com.example.B", "Beta"),
            ],
            Some(10),
            6,
        )
        .await;
        start_task.await.unwrap();

        assert_eq!(batches.len(), 1);
        assert_eq!(batches[0].len(), 2);
        assert_eq!(batches[0][0].window_id, 10);
        assert_eq!(
            batches[0][0].frame,
            Some(WireRect::new(0.0, 0.0, 500.0, 600.0))
        );
        assert_eq!(batches[0][1].window_id, 11);
        assert_eq!(
            batches[0][1].frame,
            Some(WireRect::new(500.0, 0.0, 500.0, 600.0))
        );
        assert_eq!(emits.len(), 1);
        assert_eq!(emits[0].event, EVENT_WORKSPACE_CHANGED);
        assert_eq!(
            emits[0]
                .payload
                .get("workspace")
                .and_then(BinaryValue::as_str),
            Some("1")
        );

        let frames = harness.drain();
        let statuses: Vec<_> = frames
            .iter()
            .filter_map(|frame| match frame {
                flash_plugin::Frame::StateSet(flash_plugin::StateSetPayload::Status {
                    segments,
                }) => Some(segments),
                _ => None,
            })
            .collect();
        assert!(!statuses.is_empty());
        let last_status = statuses.last().unwrap();
        assert_eq!(
            last_status.get("workspace"),
            Some(&flash_plugin::generated::StatusValue::Text {
                value: "1".to_owned()
            })
        );
        assert_eq!(
            last_status.get("workspaces"),
            Some(&flash_plugin::generated::StatusValue::Text {
                value: "1 2 3".to_owned()
            })
        );

        // 2. Verify debounced save timer was armed on the host clock and writes 0600 tiling.json.
        let timers: Vec<_> = frames
            .iter()
            .filter_map(|frame| match frame {
                flash_plugin::Frame::StateSet(flash_plugin::StateSetPayload::Timers {
                    registrations,
                }) => Some(registrations),
                _ => None,
            })
            .collect();
        let last_timers = timers.last().expect("save timer registered");
        let (timer_name, _) = last_timers.iter().next().expect("save timer entry");
        assert!(harness.deliver_timer_tick(timer_name));
        // Yield so spawned timer callback finishes disk write.
        let path = harness.data_dir().join(STATE_FILE_NAME);
        for _ in 0..50 {
            if tokio::fs::try_exists(&path).await.unwrap_or(false) {
                break;
            }
            tokio::task::yield_now().await;
        }
        let persisted = load_persisted(&path)
            .await
            .unwrap()
            .expect("saved tiling.json");
        assert_eq!(persisted.windows.len(), 2);
        let mode = tokio::fs::metadata(&path)
            .await
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);

        // 3. `workspace list` command returns formatted listing.
        let outcome = plugin
            .perform(
                harness.call_ctx(),
                PerformParams::Command {
                    command: "workspace".to_owned(),
                    subcommand: "list".to_owned(),
                    args: Vec::new(),
                    context: None,
                    count: None,
                    confirmed: None,
                    variant: None,
                    target_pid: None,
                },
            )
            .await;
        assert_eq!(
            outcome.message_str(),
            Some("1\t2 windows\tdisplay 1\t*\n2\t0 windows\tdisplay 2\n3\t0 windows")
        );

        // 4. `tiling.v1` `focus_directional` moves focus from window 10 -> 11 and raises 11.
        let p = Arc::clone(&plugin);
        let call_ctx = harness.call_ctx();
        let focus_task = tokio::spawn(async move {
            p.on_service_call(
                call_ctx,
                ServiceCallParams {
                    service: SERVICE_INTERFACE.to_owned(),
                    method: "focus_directional".to_owned(),
                    payload: serde_json::to_vec(&json!({
                        "window_id": 10,
                        "direction": "right"
                    }))
                    .unwrap(),
                    context: service_context("host"),
                },
            )
            .await
        });
        let (_, raises, _) = respond_host_calls(&mut harness, vec![], vec![], None, 1).await;
        let reply = focus_task.await.unwrap().unwrap().unwrap();
        let body: Value = serde_json::from_slice(&reply.payload).unwrap();
        assert_eq!(body, json!({"handled": true, "target_window_id": 11}));
        assert_eq!(raises, vec![11]);

        // 5. `tiling.v1` `route_window_move` routes `maximized` on tiled window 11.
        let p = Arc::clone(&plugin);
        let call_ctx = harness.call_ctx();
        let route_task = tokio::spawn(async move {
            p.on_service_call(
                call_ctx,
                ServiceCallParams {
                    service: SERVICE_INTERFACE.to_owned(),
                    method: "route_window_move".to_owned(),
                    payload: serde_json::to_vec(&json!({
                        "window_id": 11,
                        "position": "maximized"
                    }))
                    .unwrap(),
                    context: service_context("host"),
                },
            )
            .await
        });
        let (batches, raises, _) = respond_host_calls(&mut harness, vec![], vec![], None, 2).await;
        let reply = route_task.await.unwrap().unwrap().unwrap();
        let body: Value = serde_json::from_slice(&reply.payload).unwrap();
        assert_eq!(body, json!({"handled": true}));
        assert_eq!(
            batches[0][0].frame,
            Some(WireRect::new(0.0, 0.0, 1000.0, 600.0))
        );
        assert_eq!(raises, vec![11]);

        // 6. `tiling.v1` `float_scratchpad` adopts & floats window 50 on MAIN.
        let p = Arc::clone(&plugin);
        let call_ctx = harness.call_ctx();
        let scratch_task = tokio::spawn(async move {
            p.on_service_call(
                call_ctx,
                ServiceCallParams {
                    service: SERVICE_INTERFACE.to_owned(),
                    method: "float_scratchpad".to_owned(),
                    payload: serde_json::to_vec(&json!({
                        "window_id": 50,
                        "pid": 500,
                        "bundle_id": "com.example.Term",
                        "app_name": "Term",
                        "frame": {"x": 150.0, "y": 100.0, "width": 700.0, "height": 400.0},
                        "role": "AXWindow",
                        "subrole": "AXStandardWindow",
                        "title": "Scratch",
                        "display_id": "MAIN"
                    }))
                    .unwrap(),
                    context: service_context("scratchpad"),
                },
            )
            .await
        });
        let _ = respond_host_calls(&mut harness, vec![], vec![], None, 1).await;
        let reply = scratch_task.await.unwrap().unwrap().unwrap();
        let body: Value = serde_json::from_slice(&reply.payload).unwrap();
        assert_eq!(body, json!({"ok": true}));

        // 7. `on_snapshot` exports bounded JSON state.
        let snap_bytes = plugin
            .on_snapshot(ctx.clone())
            .await
            .expect("snapshot bytes");
        assert!(snap_bytes.len() <= constants::quotas::SNAPSHOT_BYTES);
        let decoded = TilingPersistedState::decode(&snap_bytes).unwrap();
        assert_eq!(decoded.displays.get("MAIN").map(String::as_str), Some("1"));

        // 8. Disabling `persist` via `core:config.changed` removes `tiling.json`.
        plugin
            .on_event(
                ctx.clone(),
                Event::from_wire(
                    host_events::CONFIG_CHANGED.to_owned(),
                    BinaryValue::from_json_value(json!({
                        "persist": false,
                        "workspaces": ["1", "2", "3"]
                    })),
                ),
            )
            .await;
        assert!(!tokio::fs::try_exists(&path).await.unwrap());
    }

    #[tokio::test]
    async fn events_catalog_drag_settled_removed_terminated_and_reload_restore() {
        let mut harness = TestHarness::with_json_config(
            PLUGIN_ID,
            json!({
                "persist": true,
                "workspaces": ["1", "2"]
            }),
        );
        let p1 = Arc::new(plugin());
        let ctx = harness.context();

        // Mount with one window on workspace 1, switch to workspace 2, snapshot.
        let p = Arc::clone(&p1);
        let start_ctx = ctx.clone();
        let start_task = tokio::spawn(async move { p.on_start(start_ctx).await });
        let _ = respond_host_calls(
            &mut harness,
            vec![main_wire_screen()],
            vec![wire_window(1, 10, "com.example.App", "Alpha")],
            Some(1),
            6,
        )
        .await;
        start_task.await.unwrap();

        let p = Arc::clone(&p1);
        let call_ctx = harness.call_ctx();
        let switch_task = tokio::spawn(async move {
            p.perform(
                call_ctx,
                PerformParams::Command {
                    command: "workspace".to_owned(),
                    subcommand: "switch".to_owned(),
                    args: vec!["--name=2".to_owned()],
                    context: None,
                    count: None,
                    confirmed: None,
                    variant: None,
                    target_pid: None,
                },
            )
            .await
        });
        let (batches, _, emits) = respond_host_calls(&mut harness, vec![], vec![], None, 2).await;
        assert!(switch_task.await.unwrap().is_ok());
        assert_eq!(batches.len(), 1);
        assert!(batches[0][0].park);
        assert_eq!(
            emits[0]
                .payload
                .get("workspace")
                .and_then(BinaryValue::as_str),
            Some("2")
        );

        let snap_bytes = p1.on_snapshot(ctx.clone()).await.expect("snapshot");

        // Fresh plugin restores via `on_restore` before `on_start`, keeping workspace 2 focused.
        let mut harness2 = TestHarness::with_json_config(
            PLUGIN_ID,
            json!({
                "persist": true,
                "workspaces": ["1", "2"]
            }),
        );
        let p2 = Arc::new(plugin());
        let ctx2 = harness2.context();
        p2.on_restore(ctx2.clone(), snap_bytes).await;

        let p = Arc::clone(&p2);
        let start_ctx = ctx2.clone();
        let start_task = tokio::spawn(async move { p.on_start(start_ctx).await });
        let (batches, _, _) = respond_host_calls(
            &mut harness2,
            vec![main_wire_screen()],
            vec![wire_window(1, 10, "com.example.App", "Alpha")],
            None,
            6,
        )
        .await;
        start_task.await.unwrap();
        assert_eq!(batches.len(), 1);
        assert!(
            batches[0][0].park,
            "restored window 1 stays parked on hidden workspace 1"
        );

        // `core:windows.rules_changed` installs a rule sending com.example.Chat to workspace 1.
        p2.on_event(
            ctx2.clone(),
            Event::from_wire(
                host_events::WINDOWS_RULES_CHANGED.to_owned(),
                BinaryValue::from_json_value(json!({
                    "rules": [{"bundle_id": "com.example.Chat", "workspace": "1"}]
                })),
            ),
        )
        .await;

        // `core:windows.catalog` adopts two new windows: window 2 on workspace 2, window 3 on 1.
        let p = Arc::clone(&p2);
        let ev_ctx = ctx2.clone();
        let catalog_task = tokio::spawn(async move {
            p.on_event(
                ev_ctx,
                Event::from_wire(
                    host_events::WINDOWS_CATALOG.to_owned(),
                    BinaryValue::from_json_value(json!({
                        "windows": [
                            {
                                "window_id": 2,
                                "pid": 20,
                                "bundle_id": "com.example.Editor",
                                "frame": {"x": 100.0, "y": 100.0, "width": 300.0, "height": 200.0},
                                "role": "AXWindow",
                                "subrole": "AXStandardWindow",
                                "title": "Code",
                                "minimized": false,
                                "on_active_space": true
                            },
                            {
                                "window_id": 3,
                                "pid": 30,
                                "bundle_id": "com.example.Chat",
                                "frame": {"x": 100.0, "y": 100.0, "width": 300.0, "height": 200.0},
                                "role": "AXWindow",
                                "subrole": "AXStandardWindow",
                                "title": "Chat",
                                "minimized": false,
                                "on_active_space": true
                            }
                        ],
                        "focused_window_id": 2
                    })),
                ),
            )
            .await;
        });
        let (batches, _, _) = respond_host_calls(&mut harness2, vec![], vec![], None, 2).await;
        catalog_task.await.unwrap();
        assert_eq!(batches.len(), 1);
        assert_eq!(batches[0].len(), 2);
        assert_eq!(batches[0][0].window_id, 2);
        assert!(!batches[0][0].park);
        assert_eq!(batches[0][1].window_id, 3);
        assert!(batches[0][1].park);

        // `core:windows.drag_settled` with resized=false snaps back window 2.
        let p = Arc::clone(&p2);
        let ev_ctx = ctx2.clone();
        let drag_task = tokio::spawn(async move {
            p.on_event(
                ev_ctx,
                Event::from_wire(
                    host_events::WINDOWS_DRAG_SETTLED.to_owned(),
                    BinaryValue::from_json_value(json!({
                        "window_id": 2,
                        "frame": {"x": 50.0, "y": 50.0, "width": 1000.0, "height": 600.0},
                        "pointer": {"x": 200.0, "y": 200.0},
                        "resized": false
                    })),
                ),
            )
            .await;
        });
        let (batches, _, _) = respond_host_calls(&mut harness2, vec![], vec![], None, 1).await;
        drag_task.await.unwrap();
        assert_eq!(
            batches[0][0].frame,
            Some(WireRect::new(0.0, 0.0, 1000.0, 600.0))
        );

        // `core:windows.removed` drops window 2; `core:apps.terminated` drops pid 30.
        let p = Arc::clone(&p2);
        let ev_ctx = ctx2.clone();
        let rem_task = tokio::spawn(async move {
            p.on_event(
                ev_ctx,
                Event::from_wire(
                    host_events::WINDOWS_REMOVED.to_owned(),
                    BinaryValue::from_json_value(json!({"window_id": 2})),
                ),
            )
            .await;
        });
        let _ = respond_host_calls(&mut harness2, vec![], vec![], None, 1).await;
        rem_task.await.unwrap();

        let p = Arc::clone(&p2);
        let ev_ctx = ctx2.clone();
        let term_task = tokio::spawn(async move {
            p.on_event(
                ev_ctx,
                Event::from_wire(
                    host_events::APPS_TERMINATED.to_owned(),
                    BinaryValue::from_json_value(json!({"pid": 30})),
                ),
            )
            .await;
        });
        let _ = respond_host_calls(&mut harness2, vec![], vec![], None, 1).await;
        term_task.await.unwrap();

        // `core:poll:save` and `on_shutdown` persist atomically.
        p2.on_event(
            ctx2.clone(),
            Event::from_wire("core:poll:save".to_owned(), BinaryValue::empty_map()),
        )
        .await;
        let saved = load_persisted(&harness2.data_dir().join(STATE_FILE_NAME))
            .await
            .unwrap()
            .expect("saved after core:poll:save");
        assert_eq!(saved.windows.len(), 1);

        let doctor = p2.doctor_check(harness2.call_ctx()).await;
        assert_eq!(doctor.status, DoctorStatus::Ok);
        p2.on_shutdown(ctx2).await;
    }

    #[test]
    fn command_parser_validates_tile_and_workspace_args() {
        use crate::command::{
            ParsedCommand, TilingCommand, TilingLayoutRequest, TilingResizeDimension,
            WorkspaceCommand, parse_command,
        };

        let make = |cmd: &str, sub: &str, args: &[&str]| PerformParams::Command {
            command: cmd.to_owned(),
            subcommand: sub.to_owned(),
            args: args.iter().map(|s| (*s).to_owned()).collect(),
            context: None,
            count: None,
            confirmed: None,
            variant: None,
            target_pid: None,
        };

        let p = make("tile", "resize", &["--dimension=smart", "--amount=+80"]);
        assert_eq!(
            parse_command(CommandView::from_params(&p).unwrap()),
            Ok(Some(ParsedCommand::Tile(TilingCommand::Resize {
                dimension: TilingResizeDimension::Smart,
                amount: 80
            })))
        );

        let p = make("tile", "resize", &["--dimension=width", "--amount=0"]);
        assert!(parse_command(CommandView::from_params(&p).unwrap()).is_err());

        let p = make("tile", "resize", &["--dimension=width", "--amount=10001"]);
        assert!(parse_command(CommandView::from_params(&p).unwrap()).is_err());

        let p = make("tile", "layout", &["--type=toggle"]);
        assert_eq!(
            parse_command(CommandView::from_params(&p).unwrap()),
            Ok(Some(ParsedCommand::Tile(TilingCommand::Layout(
                TilingLayoutRequest::Toggle
            ))))
        );

        let p = make("workspace", "move_to_monitor", &["--direction=previous"]);
        assert_eq!(
            parse_command(CommandView::from_params(&p).unwrap()),
            Ok(Some(ParsedCommand::Workspace(
                WorkspaceCommand::MoveToMonitor(-1)
            )))
        );

        let p = make("tile", "balance", &["--extra=1"]);
        assert!(parse_command(CommandView::from_params(&p).unwrap()).is_err());

        let p = make("other", "sub", &[]);
        assert_eq!(
            parse_command(CommandView::from_params(&p).unwrap()),
            Ok(None)
        );
    }
}
