//! Safari and Safari Technology Preview tab catalogs and AppleScript tab
//! actions (`tab select`, `tab move_previous`, `tab move_next`). Every tab row
//! carries a stable unique `id` (for `CatalogTable` `state.patch` deltas) and a
//! `flash-safari://` route that movement history restores through
//! `perform navigate`.

use std::collections::BTreeSet;
use std::sync::LazyLock;

use flash_browser_common::applescript::SAFARI;
use flash_browser_common::catalog::{
    BrowserScheduler, BrowserSpec, CatalogState, ax_change_touches_browser, browser_for,
    event_filter, perform_scripted_command, refresh_scripted_catalog, resolve_scripted,
    restore_scripted_navigation, running_browsers,
};
use flash_plugin::{
    CallCtx, CommandView, Context, Event, LogLevel, PerformOutcome, PerformParams, Plugin,
    RefreshGate,
};

pub const PLUGIN_ID: &str = "safari";
pub const NAVIGATION_SCHEME: &str = "flash-safari";

const fn safari(bundle_id: &'static str) -> BrowserSpec {
    BrowserSpec {
        bundle_id,
        source: "safari.tabs",
        scheme: NAVIGATION_SCHEME,
    }
}

#[rustfmt::skip]
const BROWSERS: &[BrowserSpec] = &[
    safari("com.apple.Safari"),
    safari("com.apple.SafariTechnologyPreview"),
];

static REFRESH_GATE: LazyLock<RefreshGate> = LazyLock::new(RefreshGate::default);
static SCHEDULER: BrowserScheduler = BrowserScheduler::new();
static STATE: LazyLock<CatalogState> = LazyLock::new(CatalogState::default);

pub struct Safari;

pub fn plugin() -> Safari {
    Safari
}

impl Plugin for Safari {
    fn id(&self) -> &'static str {
        PLUGIN_ID
    }

    async fn on_start(&self, ctx: Context) {
        ctx.subscribe(event_filter(BROWSERS));

        // Runs after the handshake reply; a failed first cycle publishes
        // nothing (the host keeps last-good) and retries in the background.
        if !refresh_locations(&ctx).await {
            ctx.log(
                LogLevel::Warn,
                "[safari] initial warm catalog degraded outcome=unpublished_failure items=0 retry=immediate_background",
            );
            let retry_ctx = ctx.clone();
            tokio::spawn(async move {
                refresh_locations(&retry_ctx).await;
            });
        }
    }

    async fn on_event(&self, ctx: Context, event: Event) {
        if ax_change_touches_browser(BROWSERS, &event) {
            SCHEDULER.schedule_ax_refresh(
                &ctx,
                event.pid.unwrap_or_default(),
                event.notification.as_deref(),
                |ctx, pids| async move {
                    refresh_locations_for_pids(&ctx, pids).await;
                },
            );
        } else {
            let running = ctx.running_applications();
            if SCHEDULER
                .browser_events
                .touches(&event, &running, |bundle| {
                    browser_for(BROWSERS, bundle).is_some()
                })
            {
                SCHEDULER.schedule_refresh(&ctx, |ctx| async move {
                    refresh_locations(&ctx).await;
                });
            }
        }
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        match &params {
            PerformParams::Resolve { item, .. } => {
                resolve_scripted(&call, PLUGIN_ID, BROWSERS, &SAFARI, item).await
            }
            PerformParams::Navigate { url } => {
                restore_scripted_navigation(
                    &call,
                    PLUGIN_ID,
                    NAVIGATION_SCHEME,
                    BROWSERS,
                    &SAFARI,
                    url,
                )
                .await
            }
            PerformParams::Command { .. } => {
                let Some(command) = CommandView::from_params(&params) else {
                    return PerformOutcome::unhandled();
                };
                perform_scripted_command(&call, BROWSERS, &SAFARI, &command).await
            }
            PerformParams::RowAction { .. } => PerformOutcome::unhandled(),
        }
    }
}

async fn refresh_locations(ctx: &Context) -> bool {
    REFRESH_GATE
        .run(ctx, |ctx, running| async move {
            refresh_scripted_catalog(
                &ctx,
                PLUGIN_ID,
                &SAFARI,
                &STATE,
                running_browsers(BROWSERS, &running, true),
                None,
            )
            .await
        })
        .await
}

async fn refresh_locations_for_pids(ctx: &Context, pids: BTreeSet<i32>) -> bool {
    REFRESH_GATE
        .run(ctx, |ctx, running| async move {
            refresh_scripted_catalog(
                &ctx,
                PLUGIN_ID,
                &SAFARI,
                &STATE,
                running_browsers(BROWSERS, &running, true),
                Some(&pids),
            )
            .await
        })
        .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    use flash_plugin::testing::TestHarness;
    use flash_plugin::{
        BinaryDecode, Frame, HostAeParams, HostAeReply, MethodTag, PerformContext, StateSetPayload,
        ax_notifications, constants, host_events,
    };

    /// Startup subscribes to host-filtered events and registers no polling
    /// cadence.
    #[tokio::test]
    async fn startup_subscribes_and_registers_no_cadence() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        plugin().on_start(harness.context()).await;
        let frames = harness.drain();

        let subs: Vec<_> = frames
            .iter()
            .filter_map(|frame| match frame {
                Frame::Sub { rules, .. } => Some(rules),
                _ => None,
            })
            .collect();
        assert_eq!(subs.len(), 1, "expected one sub frame: {frames:?}");
        let rules = subs[0];
        assert!(rules.len() <= constants::quotas::SUB_MAX_RULES);
        for ev in [
            "core:apps.*",
            host_events::FOCUS_CHANGED,
            host_events::WINDOW_FOCUS_CHANGED,
            host_events::SESSION_OPENED,
        ] {
            assert!(
                rules.iter().any(|r| r.event == ev && r.bundle_id.is_none()),
                "missing subscription for {ev}"
            );
        }
        for browser in BROWSERS {
            assert!(
                rules.iter().any(|r| {
                    r.event == host_events::AX_CHANGED
                        && r.bundle_id.as_deref() == Some(browser.bundle_id)
                        && r.notifications.as_deref()
                            == Some(
                                &[
                                    ax_notifications::TITLE_CHANGED.to_owned(),
                                    ax_notifications::WINDOW_CREATED.to_owned(),
                                ][..],
                            )
                }),
                "missing filtered AX subscription for {}",
                browser.bundle_id
            );
        }

        // No timers registered.
        assert!(
            !frames
                .iter()
                .any(|frame| matches!(frame, Frame::StateSet(StateSetPayload::Timers { .. }))),
            "{frames:?}"
        );
    }

    #[test]
    fn engine_table_distinguishes_safari_editions() {
        let source = |bundle_id| browser_for(BROWSERS, bundle_id).map(|b| b.source);
        assert_eq!(source("com.apple.Safari"), Some("safari.tabs"));
        assert_eq!(
            source("com.apple.SafariTechnologyPreview"),
            Some("safari.tabs")
        );
        assert_eq!(source("com.google.Chrome"), None);
        assert_eq!(source("org.mozilla.firefox"), None);
    }

    fn core_command(bundle_id: &str, subcommand: &str) -> PerformParams {
        PerformParams::Command {
            command: "tab".into(),
            subcommand: subcommand.into(),
            args: vec![],
            context: Some(PerformContext {
                bundle_id: bundle_id.into(),
                pid: 4242,
                front_window_frame: None,
            }),
            count: Some(1),
            confirmed: Some(false),
            variant: None,
            target_pid: None,
        }
    }

    #[tokio::test]
    async fn safari_leaves_tab_creation_and_closing_to_its_chords() {
        let harness = TestHarness::new(PLUGIN_ID);
        let ctx = harness.context();
        for subcommand in ["new", "close", "next", "previous", "first", "last"] {
            let params = core_command("com.apple.Safari", subcommand);
            let cmd = CommandView::from_params(&params).unwrap();
            assert!(
                perform_scripted_command(&ctx, BROWSERS, &SAFARI, &cmd)
                    .await
                    .is_unhandled(),
                "{subcommand}"
            );
        }
        let bare = PerformParams::Command {
            command: "tab".into(),
            subcommand: "select".into(),
            args: vec![],
            context: None,
            count: Some(1),
            confirmed: Some(false),
            variant: None,
            target_pid: None,
        };
        assert!(
            perform_scripted_command(
                &ctx,
                BROWSERS,
                &SAFARI,
                &CommandView::from_params(&bare).unwrap()
            )
            .await
            .is_unhandled()
        );
        for other in [
            "com.apple.finder",
            "com.google.Chrome",
            "org.mozilla.firefox",
        ] {
            let params = core_command(other, "select");
            assert!(
                perform_scripted_command(
                    &ctx,
                    BROWSERS,
                    &SAFARI,
                    &CommandView::from_params(&params).unwrap()
                )
                .await
                .is_unhandled(),
                "{other}"
            );
        }
    }

    #[tokio::test]
    async fn safari_scripts_tab_moves_over_host_ae() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        let call = harness.call_ctx();
        let params = core_command("com.apple.Safari", "move_next");
        let task = tokio::spawn(async move { plugin().perform(call, params).await });

        let (id, method, raw) = harness.next_host_call().await.expect("host.ae");
        assert_eq!(method, MethodTag::HostAe);
        match HostAeParams::decode_binary(&raw).unwrap() {
            HostAeParams::BrowserTabMove {
                bundle_id, forward, ..
            } => {
                assert_eq!(bundle_id, "com.apple.Safari");
                assert!(forward);
            }
            other => panic!("unexpected ae params: {other:?}"),
        }
        harness.reply_host_ok(
            id,
            &HostAeReply {
                result: "ok\n".to_owned(),
            },
        );
        let outcome = task.await.unwrap();
        assert!(outcome.is_ok());
    }

    #[test]
    fn manifest_scopes_exactly_the_safari_table() {
        let manifest: serde_json::Value =
            serde_json::from_str(include_str!("../manifest.json")).unwrap();
        assert_eq!(manifest["id"], serde_json::json!(PLUGIN_ID));
        assert_eq!(manifest["binary"], serde_json::json!("flash-plugin-safari"));
        assert!(manifest.get("worker").is_none());
        assert!(manifest.get("exec").is_none());
        assert!(manifest.get("sandbox").is_none());
        assert!(manifest.get("bangs").is_none());

        let strings = |values: &serde_json::Value| -> Vec<String> {
            values
                .as_array()
                .unwrap()
                .iter()
                .map(|value| value.as_str().unwrap().to_string())
                .collect()
        };
        let table_bundle_ids: Vec<String> =
            BROWSERS.iter().map(|b| b.bundle_id.to_string()).collect();
        assert_eq!(strings(&manifest["only_bundle_ids"]), table_bundle_ids);
        let sources = manifest["sources"].as_array().unwrap();
        assert_eq!(sources.len(), 1);
        assert_eq!(sources[0]["name"], serde_json::json!("safari.tabs"));
        assert_eq!(sources[0]["kind"], serde_json::json!("locations"));
        assert!(sources[0].get("live").is_none());
        assert_eq!(
            strings(&manifest["capabilities"]),
            ["app_control", "apple_events"]
        );
        let expected_ae: HashSet<_> = BROWSERS.iter().map(|b| b.bundle_id.to_string()).collect();
        assert_eq!(
            strings(&manifest["apple_events_targets"])
                .into_iter()
                .collect::<HashSet<_>>(),
            expected_ae
        );
        assert_eq!(strings(&manifest["navigation"]), [NAVIGATION_SCHEME]);
    }
}
