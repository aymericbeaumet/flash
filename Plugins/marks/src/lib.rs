//! Standalone Seatbelt-sandboxed zero-unsafe Location Marks plugin:
//! `mark set --letter=<x>` and `mark jump --letter=<x>` save and restore exact
//! window locations (app, window, tab URL, tmux pane) under slots `a-z` / `0-9`.

pub mod matching;
pub mod store;

use flash_plugin::{
    CallCtx, CommandView, Context, DoctorCheckEntry, DoctorCheckReply, DoctorStatus,
    PerformOutcome, PerformParams, Plugin,
};
use tokio::sync::Mutex;

use crate::matching::{match_window, resolve_target_pid};
use crate::store::{LocationMark, MarkSlot, MarkStore, prepare_directory};

pub const PLUGIN_ID: &str = "marks";

#[derive(Default)]
pub struct MarksPlugin {
    store: Mutex<Option<MarkStore>>,
}

pub fn plugin() -> MarksPlugin {
    MarksPlugin::default()
}

impl MarksPlugin {
    async fn ensure_store<'a>(
        guard: &'a mut Option<MarkStore>,
        ctx: &Context,
    ) -> &'a mut MarkStore {
        if guard.is_none() {
            let mut store = MarkStore::new(ctx.data_dir().to_path_buf());
            if let Err(err) = store.load().await {
                ctx.warn(format!("[marks] load failed: {err}"));
            }
            *guard = Some(store);
        }
        guard.as_mut().expect("marks store initialized")
    }

    async fn rewrite_location(
        &self,
        ctx: &Context,
        slot: MarkSlot,
        expected: &LocationMark,
        pid: i32,
        window_number: Option<u32>,
    ) {
        let mut guard = self.store.lock().await;
        let store = Self::ensure_store(&mut guard, ctx).await;
        if let Err(err) = store
            .rewrite_location(slot, expected, pid, window_number)
            .await
        {
            ctx.warn(format!("[marks] rewrite mark {slot} failed: {err}"));
        }
    }
}

#[flash_plugin::commands]
impl MarksPlugin {
    #[command("mark set")]
    async fn cmd_set(&self, call: CallCtx, cmd: CommandView<'_>) -> PerformOutcome {
        let slot = match parse_slot(&cmd) {
            Ok(slot) => slot,
            Err(message) => return PerformOutcome::fail(message),
        };

        let focused = match call.host().windows_focused().await {
            Ok(reply) => reply,
            Err(err) => {
                call.warn(format!("[marks] host.windows focused failed: {err}"));
                return PerformOutcome::fail("no focused app to mark");
            }
        };

        let Some(pid) = focused.pid.filter(|&pid| pid > 0) else {
            return PerformOutcome::fail("no focused app to mark");
        };

        let mark = LocationMark {
            pid,
            bundle_id: focused.bundle_id.unwrap_or_default(),
            window_number: focused.window_number.filter(|&n| n > 0),
            window_title: non_empty(focused.window_title),
            tab_url: non_empty(focused.tab_url),
            tmux_target: non_empty(focused.tmux_target),
        };

        let save_result = {
            let mut guard = self.store.lock().await;
            let store = Self::ensure_store(&mut guard, &call).await;
            store.set(slot, mark.clone()).await
        };

        match save_result {
            Ok(()) => {
                call.debug_lazy(|| {
                    let window = mark
                        .window_number
                        .map_or_else(|| "-".to_owned(), |n| n.to_string());
                    format!(
                        "[marks] set letter={slot} pid={} bundle={} window={window}",
                        mark.pid, mark.bundle_id
                    )
                });
                PerformOutcome::ok()
            }
            Err(err) => {
                call.error(format!("[marks] could not save mark {slot}: {err}"));
                PerformOutcome::fail(format!("could not save mark {slot}"))
            }
        }
    }

    #[command("mark jump")]
    async fn cmd_jump(&self, call: CallCtx, cmd: CommandView<'_>) -> PerformOutcome {
        let slot = match parse_slot(&cmd) {
            Ok(slot) => slot,
            Err(message) => return PerformOutcome::fail(message),
        };

        let mark = {
            let mut guard = self.store.lock().await;
            let store = Self::ensure_store(&mut guard, &call).await;
            store.get(slot).cloned()
        };

        let Some(mark) = mark else {
            return PerformOutcome::fail(format!("no mark {slot}"));
        };

        let running = match call.host().app_running_all().await {
            Ok(reply) => reply.apps,
            Err(err) => {
                call.warn(format!("[marks] host.app running_all failed: {err}"));
                Vec::new()
            }
        };
        let target_pid = resolve_target_pid(&mark, &running);

        let windows = match call.host().windows_list().await {
            Ok(reply) => reply.windows,
            Err(err) => {
                call.warn(format!("[marks] host.windows list failed: {err}"));
                Vec::new()
            }
        };

        let preferred_pid = target_pid.or_else(|| (mark.pid > 0).then_some(mark.pid));
        if let Some(matched) = match_window(
            &windows,
            &mark.bundle_id,
            preferred_pid,
            mark.window_number,
            mark.window_title.as_deref(),
        ) {
            match call
                .host()
                .windows_raise(matched.window_id, Some(true))
                .await
            {
                Ok(true) => {
                    let matched_window_number = matched.window_number.filter(|&n| n > 0);
                    if matched.pid != mark.pid
                        || (matched_window_number.is_some()
                            && matched_window_number != mark.window_number)
                    {
                        self.rewrite_location(
                            &call,
                            slot,
                            &mark,
                            matched.pid,
                            matched_window_number,
                        )
                        .await;
                    }
                    restore_route(&call, &mark).await;
                    return PerformOutcome::ok();
                }
                Ok(false) => {
                    call.debug_lazy(|| {
                        format!(
                            "[marks] raise window_id={} for mark {slot} returned false; falling back",
                            matched.window_id
                        )
                    });
                }
                Err(err) => {
                    call.warn(format!(
                        "[marks] raise window_id={} for mark {slot} failed: {err}",
                        matched.window_id
                    ));
                }
            }
        }

        if let Some(pid) = target_pid {
            match call.host().activate(pid).await {
                Ok(()) => {
                    if pid != mark.pid {
                        self.rewrite_location(&call, slot, &mark, pid, None).await;
                    }
                    restore_route(&call, &mark).await;
                    return PerformOutcome::ok();
                }
                Err(err) => {
                    call.warn(format!(
                        "[marks] activate pid={pid} for mark {slot} failed: {err}"
                    ));
                }
            }
        }

        if !mark.bundle_id.is_empty() {
            match call.host().open_app(&mark.bundle_id).await {
                Ok(reply) if reply.opened => return PerformOutcome::ok(),
                Ok(_) => return PerformOutcome::fail(format!("could not open mark {slot}")),
                Err(err) => {
                    call.warn(format!(
                        "[marks] open {} for mark {slot} failed: {err}",
                        mark.bundle_id
                    ));
                    return PerformOutcome::fail(format!("could not open mark {slot}"));
                }
            }
        }

        PerformOutcome::fail(format!("mark {slot} is no longer running"))
    }
}

fn parse_slot(cmd: &CommandView<'_>) -> Result<MarkSlot, String> {
    let Some(raw) = cmd.value("letter") else {
        return Err(format!("usage: {} --letter=<a-z|0-9>", cmd.name()));
    };
    MarkSlot::parse(raw).ok_or_else(|| {
        format!("invalid mark slot {raw:?}: expected one ASCII letter or digit (a-z or 0-9)")
    })
}

fn non_empty(value: Option<String>) -> Option<String> {
    value.filter(|s| !s.is_empty())
}

async fn restore_route(ctx: &Context, mark: &LocationMark) {
    for url in [mark.tmux_target.as_deref(), mark.tab_url.as_deref()]
        .into_iter()
        .flatten()
        .filter(|s| !s.is_empty())
    {
        match ctx.host().navigate(url).await {
            Ok(true) => return,
            Ok(false) => continue,
            Err(err) => {
                ctx.debug(format!("[marks] navigate {url} failed: {err}"));
            }
        }
    }
}

impl Plugin for MarksPlugin {
    fn id(&self) -> &'static str {
        PLUGIN_ID
    }

    async fn on_start(&self, ctx: Context) {
        let mut guard = self.store.lock().await;
        let _ = Self::ensure_store(&mut guard, &ctx).await;
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        self.perform_command(call, params).await
    }

    async fn doctor_check(&self, call: CallCtx) -> DoctorCheckReply {
        if let Err(err) = prepare_directory(call.data_dir()).await {
            return DoctorCheckReply {
                status: DoctorStatus::Warn,
                checks: vec![DoctorCheckEntry {
                    name: "storage".to_owned(),
                    status: DoctorStatus::Warn,
                    detail: Some(format!("Marks data directory unavailable: {err}")),
                }],
            };
        }
        let count = {
            let mut guard = self.store.lock().await;
            let store = Self::ensure_store(&mut guard, &call).await;
            store.len()
        };
        DoctorCheckReply {
            status: DoctorStatus::Ok,
            checks: vec![DoctorCheckEntry {
                name: "marks".to_owned(),
                status: DoctorStatus::Ok,
                detail: Some(format!("{count} marks saved")),
            }],
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    use std::path::PathBuf;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicU64, Ordering};

    use flash_plugin::{
        BinaryDecode, HostAppParams, HostAppRunningAllReply, HostNavigateParams, HostNavigateReply,
        HostOpenParams, HostOpenReply, HostRunningAppEntry, HostWindowEntry,
        HostWindowsFocusedReply, HostWindowsListReply, HostWindowsParams, MethodTag, OkReply, Rect,
        testing::TestHarness,
    };
    use serde_json::{Value, json};

    static TEST_DIR_SEQ: AtomicU64 = AtomicU64::new(0);

    async fn temp_dir(label: &str) -> PathBuf {
        let seq = TEST_DIR_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "flash-marks-test-{label}-{}-{seq}",
            std::process::id()
        ));
        tokio::fs::create_dir_all(&dir).await.unwrap();
        dir
    }

    fn cmd_params(subcommand: &str, args: &[&str]) -> PerformParams {
        PerformParams::Command {
            command: "mark".to_owned(),
            subcommand: subcommand.to_owned(),
            args: args.iter().map(|s| (*s).to_owned()).collect(),
            context: None,
            count: None,
            confirmed: None,
            variant: None,
            target_pid: None,
        }
    }

    fn running_app(pid: i32, bundle_id: Option<&str>) -> HostRunningAppEntry {
        HostRunningAppEntry {
            pid,
            bundle_id: bundle_id.map(str::to_owned),
            localized_name: None,
            is_hidden: false,
        }
    }

    fn window_entry(
        window_id: u64,
        pid: i32,
        bundle_id: Option<&str>,
        window_number: Option<u32>,
        title: Option<&str>,
    ) -> HostWindowEntry {
        HostWindowEntry {
            window_id,
            pid,
            bundle_id: bundle_id.map(str::to_owned),
            app_name: None,
            title: title.map(str::to_owned),
            window_number,
            frame: Rect::new(0.0, 0.0, 800.0, 600.0),
            role: None,
            subrole: None,
            minimized: false,
            on_active_space: true,
        }
    }

    // -- Slot validation -----------------------------------------------------

    #[test]
    fn slot_validation_accepts_single_ascii_alnum_lowercased_and_rejects_rest() {
        assert_eq!(
            MarkSlot::parse("a").map(|s| s.to_string()),
            Some("a".into())
        );
        assert_eq!(
            MarkSlot::parse("Z").map(|s| s.to_string()),
            Some("z".into())
        );
        assert_eq!(
            MarkSlot::parse("5").map(|s| s.to_string()),
            Some("5".into())
        );
        assert_eq!(MarkSlot::parse("A"), MarkSlot::parse("a"));

        for rejected in ["é", "٢", "ab", "", " a", "a ", "-", "_", "!", "\n"] {
            assert_eq!(MarkSlot::parse(rejected), None, "rejected={rejected:?}");
        }
    }

    // -- JSON schema & round-trip --------------------------------------------

    #[tokio::test]
    async fn json_round_trip_full_and_minimal_app_only_entries() {
        let dir = temp_dir("round-trip").await;
        let slot_a = MarkSlot::parse("a").unwrap();
        let slot_7 = MarkSlot::parse("7").unwrap();
        let slot_m = MarkSlot::parse("m").unwrap();

        let editor = LocationMark {
            pid: 17,
            bundle_id: "com.example.editor".to_owned(),
            window_number: Some(402),
            window_title: Some("main.rs — flash".to_owned()),
            tab_url: Some("https://example.com/pr/1".to_owned()),
            tmux_target: None,
        };
        let terminal = LocationMark {
            pid: 41,
            bundle_id: "org.alacritty".to_owned(),
            window_number: Some(88),
            window_title: Some("dev".to_owned()),
            tab_url: None,
            tmux_target: Some("tmux://window/local%7Cdev:%401".to_owned()),
        };
        let minimal = LocationMark {
            pid: 9,
            bundle_id: "com.example.minimal".to_owned(),
            window_number: None,
            window_title: None,
            tab_url: None,
            tmux_target: None,
        };

        let mut first = MarkStore::new(dir.clone());
        first.set(slot_a, editor.clone()).await.unwrap();
        first.set(slot_7, terminal.clone()).await.unwrap();
        first.set(slot_m, minimal.clone()).await.unwrap();

        // Check exact JSON shape and omitted null optional fields.
        let raw = tokio::fs::read_to_string(dir.join("marks.json"))
            .await
            .unwrap();
        let parsed: Value = serde_json::from_str(&raw).unwrap();
        assert_eq!(
            parsed["entries"]["a"],
            json!({
                "pid": 17,
                "bundle_id": "com.example.editor",
                "window_number": 402,
                "window_title": "main.rs — flash",
                "tab_url": "https://example.com/pr/1"
            })
        );
        assert_eq!(
            parsed["entries"]["7"],
            json!({
                "pid": 41,
                "bundle_id": "org.alacritty",
                "window_number": 88,
                "window_title": "dev",
                "tmux_target": "tmux://window/local%7Cdev:%401"
            })
        );
        assert_eq!(
            parsed["entries"]["m"],
            json!({
                "pid": 9,
                "bundle_id": "com.example.minimal"
            })
        );

        let mut second = MarkStore::new(dir.clone());
        second.load().await.unwrap();
        assert_eq!(second.get(slot_a), Some(&editor));
        assert_eq!(second.get(slot_7), Some(&terminal));
        assert_eq!(second.get(slot_m), Some(&minimal));

        // Decode minimal app-only entry with missing pid or null pid -> defaults to 0.
        let legacy = json!({
            "entries": {
                "a": { "bundle_id": "com.example.nopid" },
                "b": { "pid": null, "bundle_id": "com.example.nullpid" },
                "C": { "pid": 17, "bundle_id": "com.example.upper" },
                "ab": { "pid": 1, "bundle_id": "com.example.invalid" },
                "é": { "pid": 2, "bundle_id": "com.example.invalid2" }
            }
        });
        tokio::fs::write(dir.join("marks.json"), serde_json::to_vec(&legacy).unwrap())
            .await
            .unwrap();

        let mut third = MarkStore::new(dir.clone());
        third.load().await.unwrap();
        assert_eq!(third.len(), 3);
        assert_eq!(
            third.get(MarkSlot::parse("a").unwrap()),
            Some(&LocationMark {
                pid: 0,
                bundle_id: "com.example.nopid".to_owned(),
                window_number: None,
                window_title: None,
                tab_url: None,
                tmux_target: None,
            })
        );
        assert_eq!(
            third.get(MarkSlot::parse("b").unwrap()),
            Some(&LocationMark {
                pid: 0,
                bundle_id: "com.example.nullpid".to_owned(),
                window_number: None,
                window_title: None,
                tab_url: None,
                tmux_target: None,
            })
        );
        assert_eq!(
            third.get(MarkSlot::parse("c").unwrap()).map(|m| m.pid),
            Some(17)
        );

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    // -- Write-first persistence & 0600 permissions --------------------------

    #[tokio::test]
    async fn persistence_enforces_0600_permissions_and_write_first_semantics() {
        let dir = temp_dir("permissions").await;
        let slot = MarkSlot::parse("a").unwrap();
        let mark = LocationMark {
            pid: 17,
            bundle_id: "com.example.editor".to_owned(),
            window_number: Some(42),
            window_title: Some("README.md".to_owned()),
            tab_url: None,
            tmux_target: None,
        };

        let mut store = MarkStore::new(dir.clone());
        store.set(slot, mark.clone()).await.unwrap();

        let dir_mode = tokio::fs::metadata(&dir)
            .await
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(dir_mode, 0o700);

        let file_mode = tokio::fs::metadata(dir.join("marks.json"))
            .await
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(file_mode, 0o600);

        // Rewrite updates PID + window_number only when slot still holds expected mark.
        assert!(
            store
                .rewrite_location(slot, &mark, 29, Some(202))
                .await
                .unwrap()
        );
        let updated = store.get(slot).unwrap().clone();
        assert_eq!(updated.pid, 29);
        assert_eq!(updated.window_number, Some(202));
        assert_eq!(updated.window_title.as_deref(), Some("README.md"));
        // Stale expectation is ignored.
        assert!(!store.rewrite_location(slot, &mark, 99, None).await.unwrap());
        assert_eq!(store.get(slot).map(|m| m.pid), Some(29));

        // Write-first failure: parent path occupied by regular file leaves memory untouched.
        let blocker = dir.join("blocker");
        tokio::fs::write(&blocker, b"x").await.unwrap();
        let mut blocked_store = MarkStore::new(blocker);
        assert!(blocked_store.set(slot, mark).await.is_err());
        assert_eq!(blocked_store.get(slot), None);
        assert!(blocked_store.is_empty());

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn unreadable_marks_file_loads_empty() {
        let dir = temp_dir("corrupt").await;
        tokio::fs::write(dir.join("marks.json"), b"not json")
            .await
            .unwrap();
        let mut store = MarkStore::new(dir.clone());
        assert!(store.load().await.is_err());
        assert!(store.is_empty());

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    // -- Pure target PID & window matching precedence ------------------------

    #[test]
    fn target_pid_prefers_saved_process_then_matching_bundle() {
        let mark = LocationMark {
            pid: 17,
            bundle_id: "com.example.editor".to_owned(),
            window_number: None,
            window_title: None,
            tab_url: None,
            tmux_target: None,
        };

        assert_eq!(
            resolve_target_pid(
                &mark,
                &[
                    running_app(29, Some("com.example.editor")),
                    running_app(17, Some("com.example.editor")),
                ]
            ),
            Some(17)
        );
        // Saved PID recycled by another app: another instance of the bundle wins.
        assert_eq!(
            resolve_target_pid(
                &mark,
                &[
                    running_app(17, Some("com.example.other")),
                    running_app(29, Some("com.example.editor")),
                ]
            ),
            Some(29)
        );
        assert_eq!(
            resolve_target_pid(&mark, &[running_app(17, Some("com.example.other"))]),
            None
        );
        assert_eq!(resolve_target_pid(&mark, &[]), None);

        // Unbundled app only comes back as its own PID.
        let unbundled = LocationMark {
            pid: 17,
            bundle_id: String::new(),
            window_number: None,
            window_title: None,
            tab_url: None,
            tmux_target: None,
        };
        assert_eq!(
            resolve_target_pid(&unbundled, &[running_app(17, None)]),
            Some(17)
        );
        assert_eq!(
            resolve_target_pid(&unbundled, &[running_app(29, None)]),
            None
        );
    }

    #[test]
    fn window_matching_precedence_prefers_window_number_then_title_and_pid() {
        let windows = vec![
            window_entry(1, 10, Some("com.example.other"), Some(42), Some("Docs")),
            window_entry(2, 20, Some("com.example.editor"), Some(99), Some("Docs")),
            window_entry(3, 30, Some("com.example.editor"), Some(42), Some("Other")),
            window_entry(4, 20, Some("com.example.editor"), Some(42), Some("Other")),
            window_entry(5, 30, Some("com.example.editor"), Some(77), Some("Docs")),
        ];

        // Exact window_number + preferred pid beats window_number on another pid and title match.
        let matched = match_window(
            &windows,
            "com.example.editor",
            Some(20),
            Some(42),
            Some("Docs"),
        );
        assert_eq!(matched.map(|w| w.window_id), Some(4));

        // Window number on another pid of same bundle still beats title match on preferred pid.
        let matched = match_window(
            &windows,
            "com.example.editor",
            Some(20),
            Some(77),
            Some("Docs"),
        );
        assert_eq!(matched.map(|w| w.window_id), Some(5));

        // When window_number doesn't match, title + preferred pid wins over title on another pid.
        let matched = match_window(
            &windows,
            "com.example.editor",
            Some(30),
            Some(999),
            Some("Docs"),
        );
        assert_eq!(matched.map(|w| w.window_id), Some(5));

        // Title on another pid of the same bundle matches if preferred pid has no matching title.
        let matched = match_window(
            &windows,
            "com.example.editor",
            Some(999),
            Some(999),
            Some("Docs"),
        );
        assert_eq!(matched.map(|w| w.window_id), Some(2));

        // Window belonging to another bundle is never matched.
        let matched = match_window(
            &windows,
            "com.example.missing",
            Some(10),
            Some(42),
            Some("Docs"),
        );
        assert_eq!(matched, None);

        // Unbundled mark scopes strictly by PID.
        let unbundled_windows = vec![
            window_entry(10, 50, None, Some(12), Some("Shell")),
            window_entry(11, 51, None, Some(12), Some("Shell")),
        ];
        let matched = match_window(&unbundled_windows, "", Some(51), Some(12), Some("Shell"));
        assert_eq!(matched.map(|w| w.window_id), Some(11));

        // App-only mark (no window_number, no window_title) returns None so app fallback runs.
        assert_eq!(
            match_window(&windows, "com.example.editor", Some(20), None, None),
            None
        );
    }

    // -- End-to-end TestHarness tests ----------------------------------------

    #[tokio::test]
    async fn mark_set_and_jump_raises_window_rewrites_location_and_navigates() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        let plugin = Arc::new(MarksPlugin::default());

        // 1. `mark set --letter=A` (lowercased to `a`).
        let p = Arc::clone(&plugin);
        let call = harness.call_ctx();
        let set_task =
            tokio::spawn(async move { p.perform(call, cmd_params("set", &["--letter=A"])).await });

        let (id, method, raw) = harness.next_host_call().await.expect("windows_focused");
        assert_eq!(method, MethodTag::HostWindows);
        assert_eq!(
            HostWindowsParams::decode_binary(&raw).unwrap(),
            HostWindowsParams::Focused
        );
        harness.reply_host_ok(
            id,
            &HostWindowsFocusedReply {
                pid: Some(17),
                bundle_id: Some("com.example.term".to_owned()),
                window_id: Some(500),
                window_number: Some(101),
                window_title: Some("dev".to_owned()),
                tab_url: Some("https://example.com/fallback".to_owned()),
                tmux_target: Some("tmux://window/local%7Cdev:%401".to_owned()),
            },
        );

        let outcome = set_task.await.unwrap();
        assert!(outcome.is_ok(), "unexpected outcome: {outcome:?}");

        // 2. `mark jump --letter=a` after app restarted on pid=29 with new window_number=202.
        let p = Arc::clone(&plugin);
        let call = harness.call_ctx();
        let jump_task =
            tokio::spawn(async move { p.perform(call, cmd_params("jump", &["--letter=a"])).await });

        // Expect host.app running_all.
        let (id, method, raw) = harness.next_host_call().await.expect("app_running_all");
        assert_eq!(method, MethodTag::HostApp);
        assert_eq!(
            HostAppParams::decode_binary(&raw).unwrap(),
            HostAppParams::RunningAll
        );
        harness.reply_host_ok(
            id,
            &HostAppRunningAllReply {
                flash_pid: 1,
                frontmost_pid: Some(99),
                apps: vec![running_app(29, Some("com.example.term"))],
            },
        );

        // Expect host.windows list.
        let (id, method, raw) = harness.next_host_call().await.expect("windows_list");
        assert_eq!(method, MethodTag::HostWindows);
        assert_eq!(
            HostWindowsParams::decode_binary(&raw).unwrap(),
            HostWindowsParams::List
        );
        harness.reply_host_ok(
            id,
            &HostWindowsListReply {
                windows: vec![window_entry(
                    9001,
                    29,
                    Some("com.example.term"),
                    Some(202),
                    Some("dev"),
                )],
                focused_window_id: None,
            },
        );

        // Expect host.windows raise(9001, switcher=Some(true)).
        let (id, method, raw) = harness.next_host_call().await.expect("windows_raise");
        assert_eq!(method, MethodTag::HostWindows);
        assert_eq!(
            HostWindowsParams::decode_binary(&raw).unwrap(),
            HostWindowsParams::Raise {
                window_id: 9001,
                switcher: Some(true),
            }
        );
        harness.reply_host_ok(id, &OkReply { ok: true });

        // Expect host.navigate for tmux_target first; returning handled=true stops before tab_url.
        let (id, method, raw) = harness.next_host_call().await.expect("navigate tmux");
        assert_eq!(method, MethodTag::HostNavigate);
        assert_eq!(
            HostNavigateParams::decode_binary(&raw).unwrap(),
            HostNavigateParams {
                url: "tmux://window/local%7Cdev:%401".to_owned(),
            }
        );
        harness.reply_host_ok(id, &HostNavigateReply { handled: true });

        let outcome = jump_task.await.unwrap();
        assert!(outcome.is_ok(), "unexpected jump outcome: {outcome:?}");

        // Verify persisted mark was rewritten with pid=29 and window_number=202.
        let persisted = tokio::fs::read_to_string(harness.data_dir().join("marks.json"))
            .await
            .unwrap();
        let json: Value = serde_json::from_str(&persisted).unwrap();
        assert_eq!(json["entries"]["a"]["pid"], 29);
        assert_eq!(json["entries"]["a"]["window_number"], 202);
        assert_eq!(json["entries"]["a"]["window_title"], "dev");
        assert_eq!(
            json["entries"]["a"]["tmux_target"],
            "tmux://window/local%7Cdev:%401"
        );
    }

    #[tokio::test]
    async fn mark_jump_activates_app_and_falls_back_to_tab_url_when_window_missing() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        let plugin = Arc::new(MarksPlugin::default());

        // Pre-populate marks.json on disk so cold-start lazy load is exercised.
        tokio::fs::create_dir_all(harness.data_dir()).await.unwrap();
        let initial = json!({
            "entries": {
                "b": {
                    "pid": 17,
                    "bundle_id": "com.apple.Safari",
                    "window_number": 55,
                    "window_title": "Docs",
                    "tmux_target": "tmux://window/stale",
                    "tab_url": "https://example.com/docs"
                }
            }
        });
        tokio::fs::write(
            harness.data_dir().join("marks.json"),
            serde_json::to_vec(&initial).unwrap(),
        )
        .await
        .unwrap();

        let p = Arc::clone(&plugin);
        let call = harness.call_ctx();
        let jump_task =
            tokio::spawn(async move { p.perform(call, cmd_params("jump", &["--letter=b"])).await });

        // 1. app_running_all -> new pid 42 for Safari.
        let (id, method, _) = harness.next_host_call().await.expect("app_running_all");
        assert_eq!(method, MethodTag::HostApp);
        harness.reply_host_ok(
            id,
            &HostAppRunningAllReply {
                flash_pid: 1,
                frontmost_pid: None,
                apps: vec![running_app(42, Some("com.apple.Safari"))],
            },
        );

        // 2. windows_list -> no matching window.
        let (id, method, _) = harness.next_host_call().await.expect("windows_list");
        assert_eq!(method, MethodTag::HostWindows);
        harness.reply_host_ok(
            id,
            &HostWindowsListReply {
                windows: Vec::new(),
                focused_window_id: None,
            },
        );

        // 3. Fallback: host.app activate(42).
        let (id, method, raw) = harness.next_host_call().await.expect("activate");
        assert_eq!(method, MethodTag::HostApp);
        assert_eq!(
            HostAppParams::decode_binary(&raw).unwrap(),
            HostAppParams::Activate {
                pid: 42,
                all_windows: None,
                restore_minimized: None,
            }
        );
        harness.reply_host_ok(id, &OkReply { ok: true });

        // 4. restore_route tries tmux_target (handled=false), then falls through to tab_url.
        let (id, method, raw) = harness.next_host_call().await.expect("navigate tmux");
        assert_eq!(method, MethodTag::HostNavigate);
        assert_eq!(
            HostNavigateParams::decode_binary(&raw).unwrap().url,
            "tmux://window/stale"
        );
        harness.reply_host_ok(id, &HostNavigateReply { handled: false });

        let (id, method, raw) = harness.next_host_call().await.expect("navigate tab_url");
        assert_eq!(method, MethodTag::HostNavigate);
        assert_eq!(
            HostNavigateParams::decode_binary(&raw).unwrap().url,
            "https://example.com/docs"
        );
        harness.reply_host_ok(id, &HostNavigateReply { handled: true });

        let outcome = jump_task.await.unwrap();
        assert!(outcome.is_ok(), "unexpected outcome: {outcome:?}");

        // PID was updated to 42 while window_number remained 55.
        let persisted = tokio::fs::read_to_string(harness.data_dir().join("marks.json"))
            .await
            .unwrap();
        let json: Value = serde_json::from_str(&persisted).unwrap();
        assert_eq!(json["entries"]["b"]["pid"], 42);
        assert_eq!(json["entries"]["b"]["window_number"], 55);
    }

    #[tokio::test]
    async fn mark_jump_launches_app_when_not_running_and_fails_when_open_fails() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        let plugin = Arc::new(MarksPlugin::default());

        tokio::fs::create_dir_all(harness.data_dir()).await.unwrap();
        let initial = json!({
            "entries": {
                "c": { "pid": 17, "bundle_id": "com.example.notes" },
                "u": { "pid": 88, "bundle_id": "" }
            }
        });
        tokio::fs::write(
            harness.data_dir().join("marks.json"),
            serde_json::to_vec(&initial).unwrap(),
        )
        .await
        .unwrap();

        // Successful launch fallback.
        let p = Arc::clone(&plugin);
        let call = harness.call_ctx();
        let jump_task =
            tokio::spawn(async move { p.perform(call, cmd_params("jump", &["--letter=c"])).await });

        let (id, _, _) = harness.next_host_call().await.expect("app_running_all");
        harness.reply_host_ok(
            id,
            &HostAppRunningAllReply {
                flash_pid: 1,
                frontmost_pid: None,
                apps: Vec::new(),
            },
        );
        let (id, _, _) = harness.next_host_call().await.expect("windows_list");
        harness.reply_host_ok(
            id,
            &HostWindowsListReply {
                windows: Vec::new(),
                focused_window_id: None,
            },
        );
        let (id, method, raw) = harness.next_host_call().await.expect("open_app");
        assert_eq!(method, MethodTag::HostOpen);
        assert_eq!(
            HostOpenParams::decode_binary(&raw).unwrap(),
            HostOpenParams {
                url: None,
                bundle_id: Some("com.example.notes".to_owned()),
                if_handled: None,
            }
        );
        harness.reply_host_ok(
            id,
            &HostOpenReply {
                opened: true,
                bundle_id: Some("com.example.notes".to_owned()),
            },
        );
        assert!(jump_task.await.unwrap().is_ok());

        // Failed launch returns "could not open mark c".
        let p = Arc::clone(&plugin);
        let call = harness.call_ctx();
        let fail_open_task =
            tokio::spawn(async move { p.perform(call, cmd_params("jump", &["--letter=c"])).await });

        let (id, _, _) = harness.next_host_call().await.expect("app_running_all");
        harness.reply_host_ok(
            id,
            &HostAppRunningAllReply {
                flash_pid: 1,
                frontmost_pid: None,
                apps: Vec::new(),
            },
        );
        let (id, _, _) = harness.next_host_call().await.expect("windows_list");
        harness.reply_host_ok(
            id,
            &HostWindowsListReply {
                windows: Vec::new(),
                focused_window_id: None,
            },
        );
        let (id, _, _) = harness.next_host_call().await.expect("open_app");
        harness.reply_host_err(id, "application not found");
        assert_eq!(
            fail_open_task.await.unwrap().error_message(),
            Some("could not open mark c")
        );

        // Unbundled app no longer running fails cleanly.
        let p = Arc::clone(&plugin);
        let call = harness.call_ctx();
        let unbundled_task =
            tokio::spawn(async move { p.perform(call, cmd_params("jump", &["--letter=u"])).await });

        let (id, _, _) = harness.next_host_call().await.expect("app_running_all");
        harness.reply_host_ok(
            id,
            &HostAppRunningAllReply {
                flash_pid: 1,
                frontmost_pid: None,
                apps: Vec::new(),
            },
        );
        let (id, _, _) = harness.next_host_call().await.expect("windows_list");
        harness.reply_host_ok(
            id,
            &HostWindowsListReply {
                windows: Vec::new(),
                focused_window_id: None,
            },
        );
        assert_eq!(
            unbundled_task.await.unwrap().error_message(),
            Some("mark u is no longer running")
        );
    }

    #[tokio::test]
    async fn mark_set_and_jump_error_paths() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        let plugin = Arc::new(MarksPlugin::default());

        // Missing slot -> "no mark z".
        let outcome = plugin
            .perform(harness.call_ctx(), cmd_params("jump", &["--letter=z"]))
            .await;
        assert_eq!(outcome.error_message(), Some("no mark z"));

        // Invalid slot fails cleanly without host RPCs.
        let outcome = plugin
            .perform(harness.call_ctx(), cmd_params("set", &["--letter=ab"]))
            .await;
        assert!(outcome.error_message().is_some());

        // No focused app (pid=None) -> "no focused app to mark".
        let p = Arc::clone(&plugin);
        let call = harness.call_ctx();
        let task =
            tokio::spawn(async move { p.perform(call, cmd_params("set", &["--letter=a"])).await });
        let (id, _, _) = harness.next_host_call().await.expect("windows_focused");
        harness.reply_host_ok(
            id,
            &HostWindowsFocusedReply {
                pid: None,
                bundle_id: None,
                window_id: None,
                window_number: None,
                window_title: None,
                tab_url: None,
                tmux_target: None,
            },
        );
        assert_eq!(
            task.await.unwrap().error_message(),
            Some("no focused app to mark")
        );

        // Raise returns false -> falls back to app activate.
        tokio::fs::create_dir_all(harness.data_dir()).await.unwrap();
        let initial = json!({
            "entries": {
                "d": {
                    "pid": 17,
                    "bundle_id": "com.example.editor",
                    "window_number": 10
                }
            }
        });
        tokio::fs::write(
            harness.data_dir().join("marks.json"),
            serde_json::to_vec(&initial).unwrap(),
        )
        .await
        .unwrap();
        let fresh_plugin = Arc::new(MarksPlugin::default());
        let p = Arc::clone(&fresh_plugin);
        let call = harness.call_ctx();
        let raise_fail_task =
            tokio::spawn(async move { p.perform(call, cmd_params("jump", &["--letter=d"])).await });

        let (id, _, _) = harness.next_host_call().await.expect("app_running_all");
        harness.reply_host_ok(
            id,
            &HostAppRunningAllReply {
                flash_pid: 1,
                frontmost_pid: None,
                apps: vec![running_app(17, Some("com.example.editor"))],
            },
        );
        let (id, _, _) = harness.next_host_call().await.expect("windows_list");
        harness.reply_host_ok(
            id,
            &HostWindowsListReply {
                windows: vec![window_entry(
                    777,
                    17,
                    Some("com.example.editor"),
                    Some(10),
                    Some("File"),
                )],
                focused_window_id: None,
            },
        );
        let (id, _, _) = harness.next_host_call().await.expect("windows_raise");
        harness.reply_host_ok(id, &OkReply { ok: false });
        let (id, method, raw) = harness.next_host_call().await.expect("activate fallback");
        assert_eq!(method, MethodTag::HostApp);
        assert_eq!(
            HostAppParams::decode_binary(&raw).unwrap(),
            HostAppParams::Activate {
                pid: 17,
                all_windows: None,
                restore_minimized: None,
            }
        );
        harness.reply_host_ok(id, &OkReply { ok: true });
        assert!(raise_fail_task.await.unwrap().is_ok());
    }

    #[tokio::test]
    async fn mark_set_disk_write_failure_returns_expected_error() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        // Occupy data_dir with a regular file so write fails.
        tokio::fs::write(harness.data_dir(), b"blocker")
            .await
            .unwrap();
        let plugin = Arc::new(MarksPlugin::default());
        let p = Arc::clone(&plugin);
        let call = harness.call_ctx();
        let task =
            tokio::spawn(async move { p.perform(call, cmd_params("set", &["--letter=k"])).await });

        let (id, _, _) = harness.next_host_call().await.expect("windows_focused");
        harness.reply_host_ok(
            id,
            &HostWindowsFocusedReply {
                pid: 17.into(),
                bundle_id: Some("com.example.editor".to_owned()),
                window_id: Some(1),
                window_number: Some(10),
                window_title: Some("Doc".to_owned()),
                tab_url: None,
                tmux_target: None,
            },
        );
        assert_eq!(
            task.await.unwrap().error_message(),
            Some("could not save mark k")
        );

        // Clean up the blocker file so TestHarness::drop can remove it cleanly.
        let _ = tokio::fs::remove_file(harness.data_dir()).await;
    }
}
