//! Firefox (Gecko) tab catalogs, tab commands, and lazy on-demand history and
//! bookmarks. Gecko has no tab scripting dictionary, so tabs come from the
//! Accessibility tab strip completed by the profile session store
//! ([`firefox`]), and every tab row carries a stable unique `id` and a
//! `flash-firefox://` route that movement history restores through
//! `perform navigate`.

mod ax;
mod firefox;
mod history;
mod lz4;
mod session_store;

use std::collections::BTreeSet;
use std::sync::LazyLock;

use flash_browser_common::catalog::{
    BrowserScheduler, BrowserSpec, CatalogState, TabPayload, ax_change_touches_browser,
    browser_for as find_browser, event_filter, refresh_catalog, running_browsers, timed,
};
use flash_browser_common::route::TabRoute;
use flash_plugin::{
    CallCtx, CommandView, Context, Event, Item, ItemExt, ItemsQueryParams, LogLevel,
    PerformOutcome, PerformParams, Plugin, RefreshGate,
};

pub const PLUGIN_ID: &str = "firefox";
pub const NAVIGATION_SCHEME: &str = "flash-firefox";

const fn gecko(bundle_id: &'static str) -> BrowserSpec {
    BrowserSpec {
        bundle_id,
        // Release, Developer Edition and Nightly filter together.
        source: "firefox.tabs",
        scheme: NAVIGATION_SCHEME,
    }
}

#[rustfmt::skip]
const BROWSERS: &[BrowserSpec] = &[
    gecko("org.mozilla.firefox"),
    gecko("org.mozilla.firefoxdeveloperedition"),
    gecko("org.mozilla.nightly"),
];

pub(crate) fn browser_for(bundle_id: &str) -> Option<&'static BrowserSpec> {
    find_browser(BROWSERS, bundle_id)
}

static REFRESH_GATE: LazyLock<RefreshGate> = LazyLock::new(RefreshGate::default);
static SCHEDULER: BrowserScheduler = BrowserScheduler::new();
static STATE: LazyLock<CatalogState> = LazyLock::new(CatalogState::default);

pub struct Firefox;

pub fn plugin() -> Firefox {
    Firefox
}

impl Plugin for Firefox {
    fn id(&self) -> &'static str {
        PLUGIN_ID
    }

    async fn on_start(&self, ctx: Context) {
        ctx.subscribe(event_filter(BROWSERS));

        // Runs after the handshake reply; a failed first cycle publishes
        // nothing (the host keeps last-good) and retries in the background.
        // History/bookmarks stay completely lazy (queried via `items.query`).
        if !refresh_locations(&ctx).await {
            ctx.log(
                LogLevel::Warn,
                "[firefox] initial warm catalog degraded outcome=unpublished_failure items=0 retry=immediate_background",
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
                .touches(&event, &running, |bundle| browser_for(bundle).is_some())
            {
                SCHEDULER.schedule_refresh(&ctx, |ctx| async move {
                    refresh_locations(&ctx).await;
                });
            }
        }
    }

    async fn query(&self, call: CallCtx, params: ItemsQueryParams) -> Result<Vec<Item>, String> {
        let Some(source) = params.source.as_deref() else {
            return Ok(Vec::new());
        };
        history::query(&call, source, &params.query).await
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        match &params {
            PerformParams::Resolve { item, .. } => resolve(&call, item).await,
            PerformParams::Navigate { url } => restore_navigation(&call, url).await,
            PerformParams::Command { .. } => {
                let Some(command) = CommandView::from_params(&params) else {
                    return PerformOutcome::unhandled();
                };
                if command.command == PLUGIN_ID {
                    return history::bang_command(&command);
                }
                perform_command(&call, &command).await
            }
            PerformParams::RowAction { .. } => PerformOutcome::unhandled(),
        }
    }
}

async fn refresh_locations(ctx: &Context) -> bool {
    REFRESH_GATE
        .run(ctx, |ctx, running| async move {
            refresh_firefox_catalog(&ctx, running_browsers(BROWSERS, &running, false), None).await
        })
        .await
}

async fn refresh_locations_for_pids(ctx: &Context, pids: BTreeSet<i32>) -> bool {
    REFRESH_GATE
        .run(ctx, |ctx, running| async move {
            refresh_firefox_catalog(
                &ctx,
                running_browsers(BROWSERS, &running, false),
                Some(&pids),
            )
            .await
        })
        .await
}

async fn refresh_firefox_catalog(
    ctx: &Context,
    apps: Vec<flash_browser_common::catalog::RunningBrowser>,
    only_pids: Option<&BTreeSet<i32>>,
) -> bool {
    refresh_catalog(
        ctx,
        PLUGIN_ID,
        &STATE,
        apps,
        only_pids,
        |ctx, targets, listings| {
            let firefoxes: Vec<(&'static BrowserSpec, i32)> =
                targets.iter().map(|app| (app.browser, app.pid)).collect();
            if !firefoxes.is_empty() {
                listings.spawn(timed(firefox::list_tabs(ctx.clone(), firefoxes)));
            }
        },
    )
    .await
}

async fn resolve(ctx: &Context, row: &Item) -> PerformOutcome {
    let Some(pid) = row.pid_value() else {
        return PerformOutcome::unhandled();
    };
    let Some(tab) = row
        .payload_as::<TabPayload>()
        .filter(|tab| browser_for(&tab.bundle_id).is_some())
    else {
        let _ = ctx.host().activate(pid).await;
        return PerformOutcome::ok().target_pid(pid);
    };
    firefox::resolve(ctx, pid, row, &tab).await
}

/// Restore a `flash-firefox` route in the Firefox process it names.
async fn restore_navigation(ctx: &Context, raw_url: &str) -> PerformOutcome {
    let Some(route) = TabRoute::parse(NAVIGATION_SCHEME, raw_url) else {
        return PerformOutcome::unhandled();
    };
    let still_running = running_browsers(BROWSERS, &ctx.running_applications(), false)
        .into_iter()
        .any(|app| app.pid == route.pid);
    if !still_running {
        return PerformOutcome::fail("the route's browser is no longer running");
    }
    firefox::restore(ctx, &route).await
}

async fn perform_command(ctx: &Context, command: &CommandView<'_>) -> PerformOutcome {
    let Some(context) = command.context else {
        return PerformOutcome::unhandled();
    };
    let pid = context.pid;
    if pid <= 0 || browser_for(&context.bundle_id).is_none() {
        return PerformOutcome::unhandled();
    }
    firefox::perform_command(ctx, pid, command).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::testing::TestHarness;
    use flash_plugin::{
        Frame, PerformContext, StateSetPayload, ax_notifications, constants, host_events,
    };

    /// Startup subscribes to host-filtered events, registers no polling
    /// cadence, and never eagerly copies Firefox's SQLite database.
    #[tokio::test]
    async fn startup_subscribes_registers_no_cadence_and_stays_lazy_on_history() {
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

        // No SQLite database copied into cache_dir on startup.
        assert!(
            tokio::fs::metadata(harness.context().cache_dir())
                .await
                .is_err(),
            "startup must not eagerly copy Firefox SQLite stores"
        );
    }

    #[test]
    fn engine_table_distinguishes_firefox_editions() {
        let source = |bundle_id| browser_for(bundle_id).map(|browser| browser.source);
        for edition in [
            "org.mozilla.firefox",
            "org.mozilla.firefoxdeveloperedition",
            "org.mozilla.nightly",
        ] {
            assert_eq!(source(edition), Some("firefox.tabs"), "{edition}");
        }
        assert_eq!(source("org.mozilla.thunderbird"), None);
        assert_eq!(source("com.google.Chrome"), None);
        assert_eq!(source("com.apple.Safari"), None);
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
    async fn firefox_leaves_tab_creation_closing_and_moves_to_its_chords() {
        let harness = TestHarness::new(PLUGIN_ID);
        let ctx = harness.context();
        for subcommand in ["new", "close", "move_next", "move_previous", "select"] {
            let params = core_command("org.mozilla.firefox", subcommand);
            let cmd = CommandView::from_params(&params).unwrap();
            assert!(
                perform_command(&ctx, &cmd).await.is_unhandled(),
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
            perform_command(&ctx, &CommandView::from_params(&bare).unwrap())
                .await
                .is_unhandled()
        );
        let finder = core_command("com.apple.finder", "select");
        assert!(
            perform_command(&ctx, &CommandView::from_params(&finder).unwrap())
                .await
                .is_unhandled()
        );
    }

    #[test]
    fn manifest_scopes_exactly_the_firefox_table() {
        let manifest: serde_json::Value =
            serde_json::from_str(include_str!("../manifest.json")).unwrap();
        assert_eq!(manifest["id"], serde_json::json!(PLUGIN_ID));
        assert_eq!(
            manifest["binary"],
            serde_json::json!("flash-plugin-firefox")
        );
        assert!(manifest.get("worker").is_none());
        assert!(manifest.get("exec").is_none());
        assert!(manifest.get("apple_events_targets").is_none());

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
        let mut table_sources: Vec<String> =
            BROWSERS.iter().map(|b| b.source.to_string()).collect();
        table_sources.dedup();
        let tab_sources = table_sources.len();
        table_sources.extend(history::SOURCES.iter().map(|source| source.to_string()));
        let sources = manifest["sources"].as_array().unwrap();
        assert_eq!(
            sources
                .iter()
                .map(|source| source["name"].as_str().unwrap().to_string())
                .collect::<Vec<_>>(),
            table_sources
        );
        for (index, source) in sources.iter().enumerate() {
            if index < tab_sources {
                assert_eq!(
                    source["kind"],
                    serde_json::json!("locations"),
                    "{}",
                    source["name"]
                );
                assert!(source.get("live").is_none(), "{}", source["name"]);
            } else {
                assert_eq!(
                    source["kind"],
                    serde_json::Value::Null,
                    "{}",
                    source["name"]
                );
                assert_eq!(
                    source["live"],
                    serde_json::json!("per_query"),
                    "{}",
                    source["name"]
                );
            }
        }
        let bangs: Vec<(&str, &str)> = manifest["bangs"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| {
                (
                    item["token"].as_str().unwrap(),
                    item["source"].as_str().unwrap(),
                )
            })
            .collect();
        assert_eq!(
            bangs,
            [("fh", "firefox.history"), ("fb", "firefox.bookmarks")]
        );
        assert!(
            bangs
                .iter()
                .all(|(_, source)| history::SOURCES.contains(source))
        );
        assert_eq!(
            strings(&manifest["capabilities"]),
            ["accessibility", "app_control"]
        );
        assert!(manifest["sandbox"].is_object());
        assert_eq!(
            strings(&manifest["sandbox"]["fs_read"]),
            ["~/Library/Application Support/Firefox"]
        );
        assert_eq!(strings(&manifest["navigation"]), [NAVIGATION_SCHEME]);
    }

    #[tokio::test]
    async fn plugin_query_and_bang_perform_handle_unknown_and_evaluator_requests() {
        let harness = TestHarness::new(PLUGIN_ID);
        let p = plugin();
        assert_eq!(p.id(), PLUGIN_ID);

        assert!(
            p.query(
                harness.call_ctx(),
                ItemsQueryParams {
                    source: None,
                    query: "rust".into(),
                    scoped: None,
                },
            )
            .await
            .unwrap()
            .is_empty()
        );
        assert!(
            p.query(
                harness.call_ctx(),
                ItemsQueryParams {
                    source: Some("unknown.source".into()),
                    query: "rust".into(),
                    scoped: None,
                },
            )
            .await
            .unwrap()
            .is_empty()
        );

        let ok = p
            .perform(
                harness.call_ctx(),
                PerformParams::Command {
                    command: PLUGIN_ID.into(),
                    subcommand: "fh".into(),
                    args: vec![],
                    context: None,
                    count: None,
                    confirmed: None,
                    variant: None,
                    target_pid: None,
                },
            )
            .await;
        assert!(ok.is_ok());
        assert!(ok.message_str().unwrap().contains("@firefox.history"));

        let bad = p
            .perform(
                harness.call_ctx(),
                PerformParams::Command {
                    command: PLUGIN_ID.into(),
                    subcommand: "nope".into(),
                    args: vec![],
                    context: None,
                    count: None,
                    confirmed: None,
                    variant: None,
                    target_pid: None,
                },
            )
            .await;
        assert!(bad.error_message().is_some());
    }
}
