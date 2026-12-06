//! Standalone, Seatbelt-sandboxed, zero-unsafe scratchpad plugin.
//!
//! Toggles any macOS application as a centered floating drop-down window on the
//! active screen via `scratchpad toggle --app=<name|bundle> [--width=78%] [--height=78%]`,
//! remembering the previously focused application per scratchpad key and coordinating
//! best-effort with the `tiling.v1` service when enabled.

pub mod state;

use std::collections::BTreeMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use flash_plugin::{
    CallCtx, CommandView, Context, Deadline, HostError, HostWindowEntry, PerformOutcome,
    PerformParams, Plugin, Rect, TimerPriority,
};
use serde::{Deserialize, Serialize};

pub use state::{
    DEFAULT_HEIGHT_PERCENT, DEFAULT_WIDTH_PERCENT, ScratchpadAction, ScratchpadParams,
    ScratchpadState, parse_percent, parse_toggle_params, pick_active_screen,
};

pub const PLUGIN_ID: &str = "scratchpad";
pub const TILING_SERVICE: &str = "tiling.v1";
pub const TILING_FLOAT_METHOD: &str = "float_scratchpad";
pub const TILING_TIMEOUT_MS: u32 = 1_000;
pub const PLACE_RETRY_DELAY_MS: u64 = 120;
pub const SHOW_PLACE_ATTEMPTS: u8 = 3;
pub const LAUNCH_PLACE_ATTEMPTS: u8 = 6;

/// JSON-serializable rectangle in global NSScreen coordinates for `tiling.v1`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct JsonRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl From<&Rect> for JsonRect {
    fn from(rect: &Rect) -> Self {
        Self {
            x: rect.x,
            y: rect.y,
            width: rect.width,
            height: rect.height,
        }
    }
}

/// Request payload sent to `tiling.v1` `float_scratchpad` after placement succeeds.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FloatScratchpadRequest {
    pub window_id: u64,
    pub pid: i32,
    pub bundle_id: Option<String>,
    pub app_name: Option<String>,
    pub frame: JsonRect,
    pub role: Option<String>,
    pub subrole: Option<String>,
    pub title: Option<String>,
    pub display_id: String,
}

impl FloatScratchpadRequest {
    pub fn from_window(window: &HostWindowEntry, frame: &Rect, display_id: &str) -> Self {
        Self {
            window_id: window.window_id,
            pid: window.pid,
            bundle_id: window.bundle_id.clone(),
            app_name: window.app_name.clone(),
            frame: JsonRect::from(frame),
            role: window.role.clone(),
            subrole: window.subrole.clone(),
            title: window.title.clone(),
            display_id: display_id.to_owned(),
        }
    }
}

#[derive(Default)]
struct ScratchpadInner {
    state: ScratchpadState,
    placement_generation: u64,
    pending_deadline: Option<Deadline>,
}

/// Standalone `scratchpad` plugin implementing `scratchpad toggle`.
#[derive(Clone, Default)]
pub struct ScratchpadPlugin {
    inner: Arc<Mutex<ScratchpadInner>>,
}

impl ScratchpadPlugin {
    pub fn new() -> Self {
        Self::default()
    }

    fn cancel_pending_placement(&self) -> u64 {
        let (generation, previous) = {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            guard.placement_generation = guard.placement_generation.wrapping_add(1);
            (guard.placement_generation, guard.pending_deadline.take())
        };
        if let Some(deadline) = previous {
            deadline.cancel();
        }
        generation
    }
}

#[flash_plugin::commands]
impl ScratchpadPlugin {
    #[command("scratchpad toggle")]
    async fn cmd_toggle(&self, call: CallCtx, cmd: CommandView<'_>) -> PerformOutcome {
        let params = match parse_toggle_params(&cmd) {
            Ok(params) => params,
            Err(message) => return PerformOutcome::fail(message),
        };

        let screens_reply = match call.host().windows_screens().await {
            Ok(reply) => reply,
            Err(err) => return PerformOutcome::fail(format!("failed to list screens: {err}")),
        };
        let Some(active_screen) = pick_active_screen(&screens_reply.screens) else {
            call.warn("[scratchpad] no active screen");
            return PerformOutcome::fail("no active screen");
        };

        let running_reply = match call.host().app_running_all().await {
            Ok(reply) => reply,
            Err(err) => {
                return PerformOutcome::fail(format!("failed to list running apps: {err}"));
            }
        };

        let action = {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            guard.state.decide(
                &params,
                running_reply.frontmost_pid,
                &running_reply.apps,
                active_screen,
                running_reply.flash_pid,
            )
        };

        match action {
            ScratchpadAction::HideAndRestore {
                target_pid,
                restore_pid,
            } => {
                self.cancel_pending_placement();
                if let Err(err) = call.host().app_hide(target_pid).await {
                    return PerformOutcome::fail(format!(
                        "failed to hide scratchpad app (pid {target_pid}): {err}"
                    ));
                }
                if let Some(prev_pid) = restore_pid
                    && let Err(err) = call
                        .host()
                        .activate_with_options(prev_pid, Some(false), Some(false))
                        .await
                {
                    call.debug_lazy(|| {
                        format!("[scratchpad] restore activate skipped pid={prev_pid}: {err}")
                    });
                }
                call.debug_lazy(|| {
                    format!(
                        "[scratchpad] hide pid={target_pid} restore={}",
                        restore_pid
                            .map(|pid| pid.to_string())
                            .unwrap_or_else(|| "-".to_owned())
                    )
                });
                PerformOutcome::ok()
            }

            ScratchpadAction::ShowRunning {
                target_pid,
                frame,
                screen_identity,
            } => {
                if let Err(err) = call.host().app_unhide(target_pid, Some(true)).await {
                    return PerformOutcome::fail(format!(
                        "failed to show scratchpad app (pid {target_pid}): {err}"
                    ));
                }
                let generation = self.cancel_pending_placement();
                if let Err(err) = attempt_place(
                    Arc::clone(&self.inner),
                    call.ctx(),
                    generation,
                    target_pid,
                    frame,
                    screen_identity,
                    SHOW_PLACE_ATTEMPTS,
                )
                .await
                {
                    return PerformOutcome::fail(format!(
                        "failed to place scratchpad window: {err}"
                    ));
                }
                call.debug_lazy(|| {
                    format!("[scratchpad] show pid={target_pid} app={}", params.app)
                });
                PerformOutcome::ok()
            }

            ScratchpadAction::LaunchAndShow {
                app_query,
                frame,
                screen_identity,
            } => {
                let launch_reply = match call.host().app_launch_query(&app_query).await {
                    Ok(reply) => reply,
                    Err(err) => {
                        return PerformOutcome::fail(format!(
                            "failed to launch scratchpad app {app_query}: {err}"
                        ));
                    }
                };
                let Some(pid) = launch_reply.pid.filter(|&pid| pid > 0) else {
                    return PerformOutcome::fail(format!("scratchpad app not found: {app_query}"));
                };
                let generation = self.cancel_pending_placement();
                if let Err(err) = attempt_place(
                    Arc::clone(&self.inner),
                    call.ctx(),
                    generation,
                    pid,
                    frame,
                    screen_identity,
                    LAUNCH_PLACE_ATTEMPTS,
                )
                .await
                {
                    return PerformOutcome::fail(format!(
                        "failed to place launched scratchpad window: {err}"
                    ));
                }
                call.debug_lazy(|| format!("[scratchpad] launch pid={pid} app={app_query}"));
                PerformOutcome::ok()
            }
        }
    }
}

fn is_current_generation(inner: &Arc<Mutex<ScratchpadInner>>, generation: u64) -> bool {
    inner
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .placement_generation
        == generation
}

async fn attempt_place(
    inner: Arc<Mutex<ScratchpadInner>>,
    ctx: &Context,
    generation: u64,
    pid: i32,
    frame: Rect,
    screen_identity: String,
    remaining: u8,
) -> Result<(), HostError> {
    if !is_current_generation(&inner, generation) {
        return Ok(());
    }

    let reply = ctx
        .host()
        .windows_place_app_window(pid, frame.clone(), &screen_identity)
        .await?;

    if !is_current_generation(&inner, generation) {
        return Ok(());
    }

    if reply.placed {
        if let Some(window) = reply.window {
            notify_tiling_float(ctx, &window, &frame, &screen_identity).await;
        }
        return Ok(());
    }

    if remaining > 1 {
        schedule_retry(
            inner,
            ctx,
            generation,
            pid,
            frame,
            screen_identity,
            remaining - 1,
        );
    }
    Ok(())
}

fn schedule_retry(
    inner: Arc<Mutex<ScratchpadInner>>,
    ctx: &Context,
    generation: u64,
    pid: i32,
    frame: Rect,
    screen_identity: String,
    remaining: u8,
) {
    if !is_current_generation(&inner, generation) {
        return;
    }

    let retry_inner = Arc::clone(&inner);
    let deadline = ctx.after(
        Duration::from_millis(PLACE_RETRY_DELAY_MS),
        TimerPriority::High,
        move |tick_ctx| {
            retry_placement(
                retry_inner,
                tick_ctx,
                generation,
                pid,
                frame,
                screen_identity,
                remaining,
            )
        },
    );

    let to_cancel = {
        let mut guard = inner.lock().unwrap_or_else(|e| e.into_inner());
        if guard.placement_generation == generation {
            guard.pending_deadline.replace(deadline)
        } else {
            Some(deadline)
        }
    };
    if let Some(stale_deadline) = to_cancel {
        stale_deadline.cancel();
    }
}

fn retry_placement(
    inner: Arc<Mutex<ScratchpadInner>>,
    ctx: Context,
    generation: u64,
    pid: i32,
    frame: Rect,
    screen_identity: String,
    remaining: u8,
) -> Pin<Box<dyn Future<Output = ()> + Send + 'static>> {
    Box::pin(async move {
        {
            let mut guard = inner.lock().unwrap_or_else(|e| e.into_inner());
            if guard.placement_generation != generation {
                return;
            }
            guard.pending_deadline = None;
        }
        if let Err(err) = attempt_place(
            inner,
            &ctx,
            generation,
            pid,
            frame,
            screen_identity,
            remaining,
        )
        .await
        {
            ctx.warn(format!("[scratchpad] retry placement failed: {err}"));
        }
    })
}

async fn notify_tiling_float(
    ctx: &Context,
    window: &HostWindowEntry,
    frame: &Rect,
    screen_identity: &str,
) {
    let request = FloatScratchpadRequest::from_window(window, frame, screen_identity);
    let Ok(payload) = serde_json::to_vec(&request) else {
        return;
    };
    let _ = ctx
        .host()
        .service_call(
            TILING_SERVICE,
            TILING_FLOAT_METHOD,
            payload,
            Some(TILING_TIMEOUT_MS),
        )
        .await;
}

impl Plugin for ScratchpadPlugin {
    fn id(&self) -> &'static str {
        PLUGIN_ID
    }

    async fn on_restore(&self, _ctx: Context, snapshot: Vec<u8>) {
        if let Ok(previous) = serde_json::from_slice::<BTreeMap<String, i32>>(&snapshot) {
            self.inner
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .state
                .restore_previous_apps(previous);
        }
    }

    async fn on_snapshot(&self, _ctx: Context) -> Option<Vec<u8>> {
        let previous = self
            .inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .state
            .previous_app_by_key()
            .clone();
        if previous.is_empty() {
            return None;
        }
        serde_json::to_vec(&previous).ok()
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        self.perform_command(call, params).await
    }

    async fn on_shutdown(&self, _ctx: Context) {
        self.cancel_pending_placement();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::{
        BinaryDecode, HostAppLookupReply, HostAppParams, HostAppRunningAllReply,
        HostRunningAppEntry, HostServiceCallParams, HostWindowScreen, HostWindowsParams,
        HostWindowsPlaceReply, HostWindowsScreensReply, MethodTag, OkReply, ServiceCallReply,
        TimerSpec, testing::TestHarness,
    };

    fn toggle_cmd(args: &[&str]) -> PerformParams {
        PerformParams::Command {
            command: "scratchpad".to_owned(),
            subcommand: "toggle".to_owned(),
            args: args.iter().map(|s| (*s).to_owned()).collect(),
            context: None,
            count: None,
            confirmed: None,
            variant: None,
            target_pid: None,
        }
    }

    fn main_screen() -> HostWindowScreen {
        HostWindowScreen {
            identity: "MAIN".to_owned(),
            frame: Rect::new(0.0, 0.0, 1000.0, 800.0),
            usable_frame: Rect::new(0.0, 0.0, 1000.0, 760.0),
            is_main: true,
            is_active: true,
        }
    }

    fn sample_window(pid: i32, frame: Rect) -> HostWindowEntry {
        HostWindowEntry {
            window_id: 99,
            pid,
            bundle_id: Some("com.mitchellh.ghostty".to_owned()),
            app_name: Some("Ghostty".to_owned()),
            title: Some("Scratch".to_owned()),
            window_number: Some(404),
            frame,
            role: Some("AXWindow".to_owned()),
            subrole: Some("AXStandardWindow".to_owned()),
            minimized: false,
            on_active_space: true,
        }
    }

    fn running_app(pid: i32, bundle: &str, name: &str, hidden: bool) -> HostRunningAppEntry {
        HostRunningAppEntry {
            pid,
            bundle_id: Some(bundle.to_owned()),
            localized_name: Some(name.to_owned()),
            is_hidden: hidden,
        }
    }

    #[tokio::test]
    async fn show_running_places_window_and_floats_in_tiling() {
        let plugin = ScratchpadPlugin::new();
        let mut harness = TestHarness::new(PLUGIN_ID);
        let call = harness.call_ctx();
        let p = plugin.clone();

        let task = tokio::spawn(async move {
            p.perform(
                call,
                toggle_cmd(&["--app=Ghostty", "--width=78%", "--height=78%"]),
            )
            .await
        });

        // 1. windows.screens
        let (id, method, payload) = harness.next_host_call().await.expect("windows.screens");
        assert_eq!(method, MethodTag::HostWindows);
        assert_eq!(
            HostWindowsParams::decode_binary(&payload).unwrap(),
            HostWindowsParams::Screens
        );
        harness.reply_host_ok(
            id,
            &HostWindowsScreensReply {
                screens: vec![main_screen()],
            },
        );

        // 2. app.running_all
        let (id, method, payload) = harness.next_host_call().await.expect("app.running_all");
        assert_eq!(method, MethodTag::HostApp);
        assert_eq!(
            HostAppParams::decode_binary(&payload).unwrap(),
            HostAppParams::RunningAll
        );
        harness.reply_host_ok(
            id,
            &HostAppRunningAllReply {
                flash_pid: 1,
                frontmost_pid: Some(10),
                apps: vec![
                    running_app(10, "com.editor.app", "Editor", false),
                    running_app(20, "com.mitchellh.ghostty", "Ghostty", true),
                ],
            },
        );

        // 3. app.unhide(20, Some(true))
        let (id, method, payload) = harness.next_host_call().await.expect("app.unhide");
        assert_eq!(method, MethodTag::HostApp);
        assert_eq!(
            HostAppParams::decode_binary(&payload).unwrap(),
            HostAppParams::Unhide {
                pid: 20,
                all_windows: Some(true),
            }
        );
        harness.reply_host_ok(id, &OkReply { ok: true });

        // 4. windows.place_app_window
        let expected_frame = Rect::new(110.0, 84.0, 780.0, 593.0);
        let (id, method, payload) = harness
            .next_host_call()
            .await
            .expect("windows.place_app_window");
        assert_eq!(method, MethodTag::HostWindows);
        assert_eq!(
            HostWindowsParams::decode_binary(&payload).unwrap(),
            HostWindowsParams::PlaceAppWindow {
                pid: 20,
                frame: expected_frame.clone(),
                screen_identity: "MAIN".to_owned(),
            }
        );
        harness.reply_host_ok(
            id,
            &HostWindowsPlaceReply {
                placed: true,
                window: Some(sample_window(20, expected_frame.clone())),
            },
        );

        // 5. service_call tiling.v1 float_scratchpad
        let (id, method, payload) = harness.next_host_call().await.expect("service_call");
        assert_eq!(method, MethodTag::HostServiceCall);
        let svc = HostServiceCallParams::decode_binary(&payload).unwrap();
        assert_eq!(svc.service, TILING_SERVICE);
        assert_eq!(svc.method, TILING_FLOAT_METHOD);
        let req: FloatScratchpadRequest = serde_json::from_slice(&svc.payload).unwrap();
        assert_eq!(
            req,
            FloatScratchpadRequest {
                window_id: 99,
                pid: 20,
                bundle_id: Some("com.mitchellh.ghostty".to_owned()),
                app_name: Some("Ghostty".to_owned()),
                frame: JsonRect::from(&expected_frame),
                role: Some("AXWindow".to_owned()),
                subrole: Some("AXStandardWindow".to_owned()),
                title: Some("Scratch".to_owned()),
                display_id: "MAIN".to_owned(),
            }
        );
        harness.reply_host_ok(
            id,
            &ServiceCallReply {
                payload: Vec::new(),
            },
        );

        let outcome = task.await.unwrap();
        assert!(outcome.is_ok());
        assert!(harness.drain_timers().is_empty());
    }

    #[tokio::test]
    async fn tiling_service_unavailable_error_is_ignored() {
        let plugin = ScratchpadPlugin::new();
        let mut harness = TestHarness::new(PLUGIN_ID);
        let call = harness.call_ctx();
        let p = plugin.clone();

        let task =
            tokio::spawn(async move { p.perform(call, toggle_cmd(&["--app=Ghostty"])).await });

        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostWindowsScreensReply {
                screens: vec![main_screen()],
            },
        );
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostAppRunningAllReply {
                flash_pid: 1,
                frontmost_pid: Some(10),
                apps: vec![running_app(20, "com.mitchellh.ghostty", "Ghostty", true)],
            },
        );
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(id, &OkReply { ok: true });
        let (id, _, _) = harness.next_host_call().await.unwrap();
        let frame = Rect::new(110.0, 84.0, 780.0, 593.0);
        harness.reply_host_ok(
            id,
            &HostWindowsPlaceReply {
                placed: true,
                window: Some(sample_window(20, frame)),
            },
        );

        let (id, method, _) = harness.next_host_call().await.unwrap();
        assert_eq!(method, MethodTag::HostServiceCall);
        harness.reply_host_err(id, "service not found: tiling.v1");

        let outcome = task.await.unwrap();
        assert!(outcome.is_ok());
    }

    #[tokio::test]
    async fn launch_retries_placement_via_host_clock_and_floats_when_ready() {
        let plugin = ScratchpadPlugin::new();
        let mut harness = TestHarness::new(PLUGIN_ID);
        let call = harness.call_ctx();
        let p = plugin.clone();

        let task =
            tokio::spawn(async move { p.perform(call, toggle_cmd(&["--app=Ghostty"])).await });

        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostWindowsScreensReply {
                screens: vec![main_screen()],
            },
        );
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostAppRunningAllReply {
                flash_pid: 1,
                frontmost_pid: Some(10),
                apps: vec![running_app(10, "com.editor.app", "Editor", false)],
            },
        );

        // app.launch_query("Ghostty")
        let (id, method, payload) = harness.next_host_call().await.expect("app.launch_query");
        assert_eq!(method, MethodTag::HostApp);
        assert_eq!(
            HostAppParams::decode_binary(&payload).unwrap(),
            HostAppParams::LaunchQuery {
                query: "Ghostty".to_owned(),
            }
        );
        harness.reply_host_ok(
            id,
            &HostAppLookupReply {
                pid: Some(55),
                bundle_id: Some("com.mitchellh.ghostty".to_owned()),
                active: Some(true),
            },
        );

        // Attempt 1: window not ready yet -> placed: false.
        let (id, method, _) = harness.next_host_call().await.expect("place attempt 1");
        assert_eq!(method, MethodTag::HostWindows);
        harness.reply_host_ok(
            id,
            &HostWindowsPlaceReply {
                placed: false,
                window: None,
            },
        );

        let outcome = task.await.unwrap();
        assert!(outcome.is_ok());

        // Host clock armed with 120ms High priority timer.
        let timers = harness.drain_timers();
        assert_eq!(timers.len(), 1);
        let (timer_name, spec) = timers[0].iter().next().expect("retry timer");
        assert_eq!(
            *spec,
            TimerSpec::After {
                seconds: 0.12,
                priority: TimerPriority::High,
            }
        );

        // Fire tick 1 -> Attempt 2 still not ready -> re-arms timer.
        assert!(harness.deliver_timer_tick(timer_name));
        let (id, method, _) = harness.next_host_call().await.expect("place attempt 2");
        assert_eq!(method, MethodTag::HostWindows);
        harness.reply_host_ok(
            id,
            &HostWindowsPlaceReply {
                placed: false,
                window: None,
            },
        );

        let mut next_timer_name = None;
        for _ in 0..10 {
            let batches = harness.drain_timers();
            if let Some((name, spec)) = batches.last().and_then(|m| m.iter().next()) {
                assert_eq!(
                    *spec,
                    TimerSpec::After {
                        seconds: 0.12,
                        priority: TimerPriority::High,
                    }
                );
                next_timer_name = Some(name.clone());
                break;
            }
            tokio::task::yield_now().await;
        }
        let next_timer_name = next_timer_name.expect("re-armed retry timer");

        // Fire tick 2 -> Attempt 3 succeeds -> calls tiling.v1 float_scratchpad.
        assert!(harness.deliver_timer_tick(&next_timer_name));
        let (id, method, _) = harness.next_host_call().await.expect("place attempt 3");
        assert_eq!(method, MethodTag::HostWindows);
        let frame = Rect::new(110.0, 84.0, 780.0, 593.0);
        harness.reply_host_ok(
            id,
            &HostWindowsPlaceReply {
                placed: true,
                window: Some(sample_window(55, frame)),
            },
        );

        let (id, method, payload) = harness.next_host_call().await.expect("tiling service call");
        assert_eq!(method, MethodTag::HostServiceCall);
        let svc = HostServiceCallParams::decode_binary(&payload).unwrap();
        assert_eq!(svc.service, TILING_SERVICE);
        assert_eq!(svc.method, TILING_FLOAT_METHOD);
        harness.reply_host_ok(
            id,
            &ServiceCallReply {
                payload: Vec::new(),
            },
        );

        tokio::task::yield_now().await;
        assert!(harness.drain_timers().is_empty());
    }

    #[tokio::test]
    async fn hide_cancels_pending_retry_and_restores_previous_app() {
        let plugin = ScratchpadPlugin::new();
        let mut harness = TestHarness::new(PLUGIN_ID);

        // 1. Show Ghostty, placement returns placed=false so retry timer is armed.
        let call = harness.call_ctx();
        let p = plugin.clone();
        let show_task =
            tokio::spawn(async move { p.perform(call, toggle_cmd(&["--app=Ghostty"])).await });

        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostWindowsScreensReply {
                screens: vec![main_screen()],
            },
        );
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostAppRunningAllReply {
                flash_pid: 1,
                frontmost_pid: Some(10),
                apps: vec![
                    running_app(10, "com.editor.app", "Editor", false),
                    running_app(20, "com.mitchellh.ghostty", "Ghostty", true),
                ],
            },
        );
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(id, &OkReply { ok: true });
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostWindowsPlaceReply {
                placed: false,
                window: None,
            },
        );
        assert!(show_task.await.unwrap().is_ok());

        let armed = harness.drain_timers();
        assert_eq!(armed.len(), 1);
        let timer_name = armed[0].keys().next().unwrap().clone();

        // 2. Toggle again while Ghostty is frontmost -> hides Ghostty, cancels timer, restores Editor.
        let call = harness.call_ctx();
        let p = plugin.clone();
        let hide_task =
            tokio::spawn(async move { p.perform(call, toggle_cmd(&["--app=Ghostty"])).await });

        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostWindowsScreensReply {
                screens: vec![main_screen()],
            },
        );
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostAppRunningAllReply {
                flash_pid: 1,
                frontmost_pid: Some(20),
                apps: vec![
                    running_app(10, "com.editor.app", "Editor", false),
                    running_app(20, "com.mitchellh.ghostty", "Ghostty", false),
                ],
            },
        );

        let (id, method, payload) = harness.next_host_call().await.expect("app.hide");
        assert_eq!(method, MethodTag::HostApp);
        assert_eq!(
            HostAppParams::decode_binary(&payload).unwrap(),
            HostAppParams::Hide { pid: 20 }
        );
        harness.reply_host_ok(id, &OkReply { ok: true });

        let (id, method, payload) = harness.next_host_call().await.expect("app.activate");
        assert_eq!(method, MethodTag::HostApp);
        assert_eq!(
            HostAppParams::decode_binary(&payload).unwrap(),
            HostAppParams::Activate {
                pid: 10,
                all_windows: Some(false),
                restore_minimized: Some(false),
            }
        );
        harness.reply_host_ok(id, &OkReply { ok: true });

        assert!(hide_task.await.unwrap().is_ok());

        // The pending retry timer was canceled on hide, so delivering it returns false.
        let cleared = harness.drain_timers();
        assert!(cleared.last().is_some_and(BTreeMap::is_empty));
        assert!(!harness.deliver_timer_tick(&timer_name));
    }

    #[tokio::test]
    async fn launch_not_found_and_invalid_inputs_fail_cleanly() {
        let plugin = ScratchpadPlugin::new();
        let mut harness = TestHarness::new(PLUGIN_ID);

        // Invalid percentage fails before any host RPC.
        let bad = plugin
            .perform(
                harness.call_ctx(),
                toggle_cmd(&["--app=Ghostty", "--width=0%"]),
            )
            .await;
        assert!(bad.error_message().is_some());

        // Unknown command fails cleanly; non-command perform returns Unhandled.
        let unknown = plugin
            .perform(
                harness.call_ctx(),
                PerformParams::Command {
                    command: "scratchpad".to_owned(),
                    subcommand: "unknown".to_owned(),
                    args: Vec::new(),
                    context: None,
                    count: None,
                    confirmed: None,
                    variant: None,
                    target_pid: None,
                },
            )
            .await;
        assert!(unknown.error_message().is_some());

        let nav = plugin
            .perform(
                harness.call_ctx(),
                PerformParams::Navigate {
                    url: "https://example.com".to_owned(),
                },
            )
            .await;
        assert!(nav.is_unhandled());

        // No screens fails cleanly.
        let call = harness.call_ctx();
        let p = plugin.clone();
        let no_screens =
            tokio::spawn(async move { p.perform(call, toggle_cmd(&["--app=Ghostty"])).await });
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostWindowsScreensReply {
                screens: Vec::new(),
            },
        );
        let outcome = no_screens.await.unwrap();
        assert_eq!(outcome.error_message(), Some("no active screen"));

        // App not found fails with descriptive error.
        let call = harness.call_ctx();
        let p = plugin.clone();
        let missing =
            tokio::spawn(async move { p.perform(call, toggle_cmd(&["--app=DoesNotExist"])).await });
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostWindowsScreensReply {
                screens: vec![main_screen()],
            },
        );
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostAppRunningAllReply {
                flash_pid: 1,
                frontmost_pid: Some(10),
                apps: Vec::new(),
            },
        );
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostAppLookupReply {
                pid: None,
                bundle_id: None,
                active: None,
            },
        );
        let outcome = missing.await.unwrap();
        assert_eq!(
            outcome.error_message(),
            Some("scratchpad app not found: DoesNotExist")
        );
    }

    #[tokio::test]
    async fn snapshot_and_restore_preserve_previous_apps() {
        let plugin = ScratchpadPlugin::new();
        let harness = TestHarness::new(PLUGIN_ID);
        assert!(plugin.on_snapshot(harness.context()).await.is_none());

        {
            let mut guard = plugin.inner.lock().unwrap();
            guard.state.restore_previous_apps(BTreeMap::from([
                ("ghostty".to_owned(), 10),
                ("notes".to_owned(), 25),
            ]));
        }

        let snapshot = plugin
            .on_snapshot(harness.context())
            .await
            .expect("non-empty snapshot");
        let restored = ScratchpadPlugin::new();
        restored.on_restore(harness.context(), snapshot).await;
        assert_eq!(
            restored
                .inner
                .lock()
                .unwrap()
                .state
                .previous_app_by_key()
                .get("ghostty"),
            Some(&10)
        );
        assert_eq!(
            restored
                .inner
                .lock()
                .unwrap()
                .state
                .previous_app_by_key()
                .get("notes"),
            Some(&25)
        );
    }

    #[tokio::test]
    async fn show_exhausts_retry_budget_after_three_attempts() {
        let plugin = ScratchpadPlugin::new();
        let mut harness = TestHarness::new(PLUGIN_ID);
        let call = harness.call_ctx();
        let p = plugin.clone();

        let task =
            tokio::spawn(async move { p.perform(call, toggle_cmd(&["--app=Ghostty"])).await });

        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostWindowsScreensReply {
                screens: vec![main_screen()],
            },
        );
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostAppRunningAllReply {
                flash_pid: 1,
                frontmost_pid: Some(10),
                apps: vec![running_app(20, "com.mitchellh.ghostty", "Ghostty", true)],
            },
        );
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(id, &OkReply { ok: true });

        // Attempt 1 (initial) -> not placed -> arms retry 1
        let (id, _, _) = harness.next_host_call().await.unwrap();
        harness.reply_host_ok(
            id,
            &HostWindowsPlaceReply {
                placed: false,
                window: None,
            },
        );
        assert!(task.await.unwrap().is_ok());

        for attempt in 2..=SHOW_PLACE_ATTEMPTS {
            let mut timer_name = None;
            for _ in 0..10 {
                let batches = harness.drain_timers();
                if let Some(name) = batches.last().and_then(|m| m.keys().next()) {
                    timer_name = Some(name.clone());
                    break;
                }
                tokio::task::yield_now().await;
            }
            let timer_name = timer_name
                .unwrap_or_else(|| panic!("expected retry timer before attempt {attempt}"));
            assert!(harness.deliver_timer_tick(&timer_name));
            let (id, method, _) = harness.next_host_call().await.expect("retry place call");
            assert_eq!(method, MethodTag::HostWindows);
            harness.reply_host_ok(
                id,
                &HostWindowsPlaceReply {
                    placed: false,
                    window: None,
                },
            );
        }

        // After attempt 3, no further retry timers are armed.
        for _ in 0..5 {
            tokio::task::yield_now().await;
        }
        assert!(harness.drain_timers().is_empty());
    }
}
