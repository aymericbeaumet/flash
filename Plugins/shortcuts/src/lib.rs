//! Run macOS Shortcuts from the flashlight (`@shortcuts`), plus `:shortcuts open|refresh`.

use std::collections::{BTreeMap, HashSet};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

use flash_plugin::{
    BinaryValue, CallCtx, Context, Event, EventFilter, HostAeParams, Item, ItemBuilder, ItemExt,
    LogLevel, PerformOutcome, PerformParams, Plugin, RefreshGate, host_events,
};

const SOURCE_ENTRIES: &str = "shortcuts.entries";
const SHORTCUTS_BUNDLE_ID: &str = "com.apple.shortcuts";
const FALLBACK_TTL: Duration = Duration::from_secs(300);
const DATABASE_FILES: [&str; 2] = [
    "Library/Shortcuts/Shortcuts.sqlite",
    "Library/Shortcuts/Shortcuts.sqlite-wal",
];
const SLOW_REFRESH_MS: u128 = 1_000;

type Stamp = [Option<(u64, SystemTime)>; DATABASE_FILES.len()];

#[derive(Clone, Copy)]
struct Listed {
    at: Instant,
    stamp: Stamp,
}

#[derive(Default)]
struct SharedState {
    gate: RefreshGate,
    last_listed: Mutex<Option<Listed>>,
    focused: Mutex<Option<String>>,
}

#[derive(Default)]
pub struct Shortcuts {
    state: Arc<SharedState>,
}

pub fn plugin() -> Shortcuts {
    Shortcuts::default()
}

#[flash_plugin::commands]
impl Shortcuts {
    #[command("shortcuts open")]
    async fn cmd_open(&self, call: CallCtx) -> PerformOutcome {
        match call.host().open_app(SHORTCUTS_BUNDLE_ID).await {
            Ok(reply) if reply.opened => PerformOutcome::ok(),
            _ => PerformOutcome::fail("host.open failed"),
        }
    }

    #[command("shortcuts refresh")]
    async fn cmd_refresh(&self, call: CallCtx) -> PerformOutcome {
        if refresh_items(&self.state, &call).await {
            PerformOutcome::ok().message("shortcuts refreshed")
        } else {
            PerformOutcome::fail("shortcuts refresh failed")
        }
    }
}

async fn database_stamp() -> Stamp {
    let mut stamp: Stamp = [None; DATABASE_FILES.len()];
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else {
        return stamp;
    };
    for (slot, file) in stamp.iter_mut().zip(DATABASE_FILES) {
        *slot = tokio::fs::metadata(home.join(file))
            .await
            .ok()
            .and_then(|metadata| Some((metadata.len(), metadata.modified().ok()?)));
    }
    stamp
}

fn refresh_due(last: Option<&Listed>, stamp: &Stamp, now: Instant) -> bool {
    let Some(last) = last else {
        return true;
    };
    if stamp.iter().any(Option::is_some) {
        last.stamp != *stamp
    } else {
        now.saturating_duration_since(last.at) >= FALLBACK_TTL
    }
}

fn triggers(focused: &mut Option<String>, event: &Event) -> bool {
    match event.name.as_str() {
        host_events::SESSION_OPENED => true,
        host_events::FOCUS_CHANGED => {
            let previous = std::mem::replace(focused, event.bundle_id.clone());
            previous.as_deref() == Some(SHORTCUTS_BUNDLE_ID) && *focused != previous
        }
        _ => false,
    }
}

impl Plugin for Shortcuts {
    fn id(&self) -> &'static str {
        "shortcuts"
    }

    async fn on_start(&self, ctx: Context) {
        ctx.subscribe(
            EventFilter::new()
                .event(host_events::CONFIG_CHANGED)
                .event(host_events::FOCUS_CHANGED)
                .event(host_events::SESSION_OPENED),
        );
        if !refresh_items(&self.state, &ctx).await {
            log_degraded_initial(&ctx);
            let retry_ctx = ctx.clone();
            let state = Arc::clone(&self.state);
            tokio::spawn(async move {
                refresh_items(&state, &retry_ctx).await;
            });
        }
    }

    async fn on_config(&self, ctx: Context, _config: BTreeMap<String, BinaryValue>) {
        refresh_items(&self.state, &ctx).await;
    }

    async fn on_event(&self, ctx: Context, event: Event) {
        if triggers(
            &mut self.state.focused.lock().unwrap_or_else(|e| e.into_inner()),
            &event,
        ) {
            let state = Arc::clone(&self.state);
            tokio::spawn(async move {
                let inner = Arc::clone(&state);
                state
                    .gate
                    .try_run(&ctx, |ctx, _running| async move {
                        let stamp = database_stamp().await;
                        let last = *inner.last_listed.lock().unwrap_or_else(|e| e.into_inner());
                        if refresh_due(last.as_ref(), &stamp, Instant::now()) {
                            list(&inner, &ctx, stamp).await;
                        }
                    })
                    .await;
            });
        }
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        match params {
            PerformParams::Resolve { item, .. } => resolve(&call, &item).await,
            PerformParams::Command { .. } => self.perform_command(call, params).await,
            PerformParams::Navigate { .. } | PerformParams::RowAction { .. } => {
                PerformOutcome::unhandled()
            }
        }
    }
}

async fn refresh_items(state: &Arc<SharedState>, ctx: &Context) -> bool {
    let st = Arc::clone(state);
    state
        .gate
        .run(ctx, |ctx, _running| async move {
            let stamp = database_stamp().await;
            list(&st, &ctx, stamp).await
        })
        .await
}

async fn list(state: &SharedState, ctx: &Context, stamp: Stamp) -> bool {
    let started_at = Instant::now();
    let output = match ctx
        .host()
        .ae(HostAeParams::ShortcutsList {
            timeout_ms: Some(30_000),
        })
        .await
    {
        Ok(output) => output,
        Err(_) => {
            ctx.warn("[shortcuts] list failed");
            log_refresh(ctx, "failed", 0, started_at);
            return false;
        }
    };
    *state.last_listed.lock().unwrap_or_else(|e| e.into_inner()) = Some(Listed {
        at: started_at,
        stamp,
    });

    let names = names_from_output(&output);
    ctx.catalog_publish(SOURCE_ENTRIES, items_from_names(&names));
    log_refresh(
        ctx,
        if names.is_empty() { "empty" } else { "ok" },
        names.len(),
        started_at,
    );
    true
}

fn names_from_output(output: &str) -> Vec<String> {
    let mut names = Vec::new();
    let mut seen = HashSet::new();
    for line in output.lines() {
        let name = line.trim();
        if !name.is_empty() && seen.insert(name.to_string()) {
            names.push(name.to_string());
        }
    }
    names
}

fn items_from_names(names: &[String]) -> Vec<Item> {
    names
        .iter()
        .map(|name| {
            ItemBuilder::new(name, name)
                .source(SOURCE_ENTRIES)
                .kind("shortcut")
                .subtitle("Shortcut")
                .bundle_id("com.apple.shortcuts")
                .payload(name)
                .build()
        })
        .collect()
}

fn log_refresh(ctx: &Context, outcome: &str, count: usize, started_at: Instant) {
    let elapsed_ms = started_at.elapsed().as_millis();
    let fields = BTreeMap::from([
        ("outcome".to_string(), outcome.to_string()),
        ("rows".to_string(), count.to_string()),
        ("elapsed_ms".to_string(), elapsed_ms.to_string()),
    ]);
    ctx.log_fields(LogLevel::Debug, "[shortcuts] refresh", fields.clone());
    if elapsed_ms >= SLOW_REFRESH_MS {
        ctx.log_fields(LogLevel::Warn, "[shortcuts] refresh slow", fields);
    }
}

fn log_degraded_initial(ctx: &Context) {
    ctx.log_fields(
        LogLevel::Warn,
        "[shortcuts] initial catalog degraded",
        BTreeMap::from([
            ("outcome".to_string(), "unpublished_failure".to_string()),
            ("rows".to_string(), "0".to_string()),
            ("retry".to_string(), "immediate_background".to_string()),
        ]),
    );
}

async fn resolve(ctx: &Context, row: &Item) -> PerformOutcome {
    let Some(name) = row.payload_str().filter(|name| !name.is_empty()) else {
        return PerformOutcome::fail("row payload carries no shortcut name");
    };
    let result = ctx
        .host()
        .ae(HostAeParams::ShortcutRun {
            name: name.to_string(),
            timeout_ms: Some(30_000),
        })
        .await;
    if result.is_ok() {
        PerformOutcome::ok()
    } else {
        PerformOutcome::fail("shortcut run failed")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn listing_trims_deduplicates_and_preserves_order() {
        assert_eq!(
            names_from_output("Morning\n Work \nMorning\n\nEvening\n"),
            ["Morning", "Work", "Evening"]
        );
    }

    #[test]
    fn items_preserve_wire_metadata_and_payload() {
        let rows = items_from_names(&["Build & Test".to_string()]);
        let row = &rows[0];
        assert_eq!(row.id, "Build & Test");
        assert_eq!(row.source.as_deref(), Some(SOURCE_ENTRIES));
        assert_eq!(row.title, "Build & Test");
        assert_eq!(row.subtitle.as_deref(), Some("Shortcut"));
        assert_eq!(row.meta("kind"), Some("shortcut"));
        assert_eq!(row.meta("bundle_id"), Some("com.apple.shortcuts"));
        assert_eq!(row.payload_str(), Some("Build & Test"));
    }

    #[test]
    fn refresh_due_uses_database_stamp_or_fallback_ttl() {
        let now = Instant::now();
        let stamp_a: Stamp = [Some((10, SystemTime::UNIX_EPOCH)), None];
        let stamp_b: Stamp = [Some((20, SystemTime::UNIX_EPOCH)), None];
        let missing: Stamp = [None, None];
        let listed = Listed {
            at: now,
            stamp: stamp_a,
        };
        assert!(refresh_due(None, &stamp_a, now));
        assert!(!refresh_due(Some(&listed), &stamp_a, now));
        assert!(refresh_due(Some(&listed), &stamp_b, now));
        assert!(!refresh_due(
            Some(&listed),
            &missing,
            now + Duration::from_secs(10)
        ));
        assert!(refresh_due(Some(&listed), &missing, now + FALLBACK_TTL));
    }

    #[test]
    fn focus_leaving_shortcuts_and_session_open_trigger_refresh() {
        let mut focused = None;
        let focus = |bundle: &str| {
            Event::from_wire(
                host_events::FOCUS_CHANGED.into(),
                BinaryValue::Map(BTreeMap::from([(
                    "bundle_id".into(),
                    BinaryValue::String(bundle.into()),
                )])),
            )
        };
        assert!(!triggers(&mut focused, &focus(SHORTCUTS_BUNDLE_ID)));
        assert!(triggers(&mut focused, &focus("com.apple.Safari")));
        assert!(!triggers(&mut focused, &focus("com.apple.Finder")));
        assert!(triggers(
            &mut focused,
            &Event::from_wire(host_events::SESSION_OPENED.into(), BinaryValue::empty_map())
        ));
    }
}
