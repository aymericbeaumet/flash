//! Search bangs: `!<bang> <query>` opens the site's own search, resolved
//! locally from an AOT-compiled Kagi table and a cached DuckDuckGo bang list.

mod bangs;

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, RwLock};
use std::time::{SystemTime, UNIX_EPOCH};

use bangs::{KAGI, List, MAX_LIST_BYTES, SOURCE, Table, cache_fetched_at, duckduckgo_cache};
use flash_plugin::{
    CallCtx, CommandView, Context, Event, EventFilter, Item, LogLevel, PerformOutcome,
    PerformParams, Plugin, host_events,
};
use tokio::io::AsyncWriteExt;
use tokio::sync::{Mutex, OnceCell};

const BANG_LIST_URL: &str = "https://duckduckgo.com/bang.js";
const CACHE_FILE: &str = "duckduckgo-bangs.tsv";
const REFRESH_SECONDS: u64 = 7 * 86_400;
const RETRY_SECONDS: u64 = 3_600;
const MIN_LIST_BANGS: usize = 1_000;

#[derive(Default)]
struct State {
    loaded: OnceCell<()>,
    table: RwLock<Arc<Table>>,
    fetched_at: AtomicU64,
    last_attempt: AtomicU64,
    fetching: Mutex<()>,
}

impl State {
    fn table(&self) -> Arc<Table> {
        Arc::clone(&self.table.read().unwrap_or_else(|e| e.into_inner()))
    }

    fn install(&self, ctx: &Context, table: Table, rows: Vec<Item>) {
        let counts = table.counts();
        let fields = BTreeMap::from([
            (
                "bangs".to_string(),
                (counts.duckduckgo + counts.kagi).to_string(),
            ),
            ("duckduckgo".to_string(), counts.duckduckgo.to_string()),
            ("kagi".to_string(), counts.kagi.to_string()),
            ("dropped".to_string(), counts.dropped.to_string()),
            ("listed".to_string(), rows.len().to_string()),
        ]);
        ctx.catalog_publish(SOURCE, rows);
        *self.table.write().unwrap_or_else(|e| e.into_inner()) = Arc::new(table);
        ctx.log_fields(LogLevel::Debug, "[searchproviders] bangs published", fields);
    }

    async fn ensure_loaded(&self, ctx: &Context) {
        self.loaded
            .get_or_init(|| async {
                let cache = read_cache(&ctx.data_dir().join(CACHE_FILE)).await;
                let built = tokio::task::spawn_blocking(move || {
                    let (fetched_at, duckduckgo) = match cache {
                        Some((fetched_at, text)) => (fetched_at, List::duckduckgo(text)),
                        None => (0, List::empty()),
                    };
                    let table = Table::new(duckduckgo, &KAGI);
                    let rows = table.catalog();
                    (fetched_at, table, rows)
                })
                .await;
                if let Ok((fetched_at, table, rows)) = built {
                    self.fetched_at.store(fetched_at, Ordering::Relaxed);
                    self.install(ctx, table, rows);
                }
            })
            .await;
    }
}

async fn read_cache(path: &Path) -> Option<(u64, String)> {
    let size = tokio::fs::metadata(path).await.ok()?.len();
    if size > MAX_LIST_BYTES as u64 {
        return None;
    }
    let text = tokio::fs::read_to_string(path).await.ok()?;
    Some((cache_fetched_at(&text)?, text))
}

fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

fn refresh_due(fetched_at: u64, last_attempt: u64, now: u64) -> bool {
    let stale = fetched_at == 0
        || fetched_at > now.saturating_add(86_400)
        || now.saturating_sub(fetched_at) >= REFRESH_SECONDS;
    stale && (last_attempt == 0 || now.saturating_sub(last_attempt) >= RETRY_SECONDS)
}

async fn write_cache(path: &Path, body: &str) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        tokio::fs::create_dir_all(parent).await?;
    }
    let temporary = path.with_extension(format!("tmp-{}", std::process::id()));
    let mut file = tokio::fs::File::create(&temporary).await?;
    let written = async {
        file.write_all(body.as_bytes()).await?;
        file.flush().await
    }
    .await;
    drop(file);
    match written {
        Ok(()) => tokio::fs::rename(&temporary, path).await,
        Err(error) => {
            let _ = tokio::fs::remove_file(&temporary).await;
            Err(error)
        }
    }
}

async fn refresh(ctx: &Context, state: &State) {
    state.ensure_loaded(ctx).await;
    let Ok(_fetching) = state.fetching.try_lock() else {
        return;
    };
    let now = unix_now();
    if !refresh_due(
        state.fetched_at.load(Ordering::Relaxed),
        state.last_attempt.load(Ordering::Relaxed),
        now,
    ) {
        return;
    }
    state.last_attempt.store(now, Ordering::Relaxed);
    match download_cache(ctx, now).await {
        Ok(cache) => {
            if write_cache(&ctx.data_dir().join(CACHE_FILE), &cache)
                .await
                .is_err()
            {
                ctx.warn("[searchproviders] DuckDuckGo bang cache not written");
            }
            let built = tokio::task::spawn_blocking(move || {
                let table = Table::new(List::duckduckgo(cache), &KAGI);
                let rows = table.catalog();
                (table, rows)
            })
            .await;
            if let Ok((table, rows)) = built {
                state.fetched_at.store(now, Ordering::Relaxed);
                state.install(ctx, table, rows);
            }
        }
        Err(reason) => ctx.log_fields(
            LogLevel::Warn,
            "[searchproviders] DuckDuckGo bang list refresh failed",
            BTreeMap::from([("reason".to_string(), reason.to_string())]),
        ),
    }
}

async fn download_cache(ctx: &Context, now: u64) -> Result<String, &'static str> {
    let body = ctx
        .host()
        .fetch_text(BANG_LIST_URL)
        .await
        .map_err(|error| {
            if error.message().starts_with("HTTP ") {
                "HTTP error"
            } else {
                "request failed"
            }
        })?;
    let (cache, count) = tokio::task::spawn_blocking(move || duckduckgo_cache(&body, now))
        .await
        .map_err(|_| "parser failed")??;
    if count < MIN_LIST_BANGS {
        return Err("too few bangs");
    }
    Ok(cache)
}

#[derive(Default)]
pub struct SearchProviders {
    state: Arc<State>,
}

pub fn plugin() -> SearchProviders {
    SearchProviders::default()
}

impl Plugin for SearchProviders {
    fn id(&self) -> &'static str {
        "searchproviders"
    }

    async fn on_start(&self, ctx: Context) {
        ctx.subscribe(EventFilter::new().event(host_events::SESSION_OPENED));
        self.state.ensure_loaded(&ctx).await;
    }

    async fn on_event(&self, ctx: Context, event: Event) {
        if event.name != host_events::SESSION_OPENED
            || !refresh_due(
                self.state.fetched_at.load(Ordering::Relaxed),
                self.state.last_attempt.load(Ordering::Relaxed),
                unix_now(),
            )
        {
            return;
        }
        let state = Arc::clone(&self.state);
        tokio::spawn(async move { refresh(&ctx, &state).await });
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        let Some(cmd) = CommandView::from_params(&params) else {
            return PerformOutcome::unhandled();
        };
        self.state.ensure_loaded(&call).await;
        let resolved = self.state.table().resolve(cmd.subcommand, &cmd.query());
        let url = match resolved {
            Ok(url) => url,
            Err(error) => return PerformOutcome::fail(error),
        };
        match call.host().open_url(&url).await {
            Ok(_) => PerformOutcome::ok(),
            Err(error) => PerformOutcome::fail(error.0),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::{
        BinaryDecode, Frame, HostFetchParams, HostFetchReply, HostOpenParams, HostOpenReply,
        MethodTag, StateSetPayload, testing::TestHarness,
    };
    use serde_json::json;

    #[test]
    fn the_manifest_lets_the_host_fetch_the_list_and_nothing_else() {
        let manifest: serde_json::Value =
            serde_json::from_str(include_str!("../manifest.json")).unwrap();
        assert_eq!(manifest["fetch_urls"], json!([BANG_LIST_URL]));
        assert_eq!(manifest["capabilities"], json!(["open", "network_fetch"]));
        assert!(manifest["fetch_limits"]["max_bytes"].as_u64().unwrap() <= MAX_LIST_BYTES as u64);
    }

    fn bang_list(count: usize) -> String {
        let entries: Vec<serde_json::Value> = (0..count)
            .map(|index| {
                json!({
                    "t": format!("site{index}"),
                    "u": format!("https://site{index}.example/search?q={{{{{{s}}}}}}"),
                    "s": format!("Site {index}"),
                    "d": format!("site{index}.example"),
                    "c": "Tech",
                    "sc": "Tools",
                    "r": index,
                })
            })
            .collect();
        serde_json::to_string(&entries).unwrap()
    }

    #[tokio::test]
    async fn a_refresh_downloads_the_list_through_the_host() {
        let mut harness = TestHarness::new("searchproviders-test");
        let state = Arc::new(State::default());
        let refreshing = {
            let (ctx, state) = (harness.context(), Arc::clone(&state));
            tokio::spawn(async move { refresh(&ctx, &state).await })
        };
        let (id, method, params) = harness.next_host_call().await.expect("host call");
        assert_eq!(method, MethodTag::HostFetch);
        assert_eq!(
            HostFetchParams::decode_binary(&params).unwrap().url,
            BANG_LIST_URL
        );
        harness.reply_host_ok(
            id,
            &HostFetchReply {
                status: 200,
                body: bang_list(MIN_LIST_BANGS).into_bytes(),
                content_type: Some("application/json".into()),
            },
        );
        refreshing.await.unwrap();
        assert_ne!(state.fetched_at.load(Ordering::Relaxed), 0);
        assert_eq!(
            state.table().resolve("site7", "a b"),
            Ok("https://site7.example/search?q=a%20b".to_string())
        );
        let cached = tokio::fs::read_to_string(harness.data_dir().join(CACHE_FILE))
            .await
            .unwrap();
        assert!(cache_fetched_at(&cached).is_some());
    }

    #[tokio::test]
    async fn a_failed_download_keeps_the_loaded_list() {
        enum Outcome {
            Ok(HostFetchReply),
            Err(&'static str),
        }
        for (reply, reason) in [
            (
                Outcome::Ok(HostFetchReply {
                    status: 503,
                    body: b"busy".to_vec(),
                    content_type: None,
                }),
                "HTTP error",
            ),
            (
                Outcome::Err("response exceeds the host.fetch byte cap"),
                "request failed",
            ),
            (
                Outcome::Ok(HostFetchReply {
                    status: 200,
                    body: bang_list(MIN_LIST_BANGS - 1).into_bytes(),
                    content_type: None,
                }),
                "too few bangs",
            ),
            (
                Outcome::Ok(HostFetchReply {
                    status: 200,
                    body: b"<html>".to_vec(),
                    content_type: None,
                }),
                "not a bang list",
            ),
        ] {
            let mut harness = TestHarness::new("searchproviders-test");
            let state = Arc::new(State::default());
            let refreshing = {
                let (ctx, state) = (harness.context(), Arc::clone(&state));
                tokio::spawn(async move { refresh(&ctx, &state).await })
            };
            let (id, _, _) = harness.next_host_call().await.expect("host call");
            match reply {
                Outcome::Ok(r) => harness.reply_host_ok(id, &r),
                Outcome::Err(e) => harness.reply_host_err(id, e),
            }
            refreshing.await.unwrap();
            assert_eq!(state.fetched_at.load(Ordering::Relaxed), 0, "{reason}");
            assert_ne!(state.last_attempt.load(Ordering::Relaxed), 0, "{reason}");
            let failure = harness
                .drain()
                .into_iter()
                .find_map(|f| match f {
                    Frame::Log {
                        level: LogLevel::Warn,
                        fields,
                        ..
                    } => Some(fields),
                    _ => None,
                })
                .expect(reason);
            assert_eq!(failure.get("reason").map(String::as_str), Some(reason));
        }
    }

    #[test]
    fn the_list_downloads_when_missing_or_a_week_old_and_retries_hourly() {
        let now = 10 * REFRESH_SECONDS;
        assert!(refresh_due(0, 0, now));
        assert!(!refresh_due(now - 60, 0, now));
        assert!(refresh_due(now - REFRESH_SECONDS, 0, now));
        assert!(refresh_due(now + 2 * 86_400, 0, now));
        assert!(!refresh_due(0, now - 60, now));
        assert!(refresh_due(0, now - RETRY_SECONDS, now));
    }

    #[tokio::test]
    async fn start_publishes_the_kagi_list_without_downloading() {
        let mut harness = TestHarness::new("searchproviders-test");
        SearchProviders::default().on_start(harness.context()).await;
        let frames = harness.drain();
        let catalog_items = frames
            .iter()
            .find_map(|f| match f {
                Frame::StateSet(StateSetPayload::Catalog { source, items })
                    if source == "searchproviders.bangs" =>
                {
                    Some(items.clone())
                }
                _ => None,
            })
            .expect("catalog published");
        assert_eq!(catalog_items.len(), bangs::MAX_CATALOG_ROWS);
        assert!(
            catalog_items
                .iter()
                .all(|row| row.source.as_deref() == Some(SOURCE))
        );
        assert!(frames.iter().all(|f| !matches!(f, Frame::Call { .. })));
    }

    #[tokio::test]
    async fn a_cached_duckduckgo_list_wins_over_kagi() {
        let harness = TestHarness::new("searchproviders-test");
        let cache = "# DuckDuckGo bangs (https://duckduckgo.com/bang.js) fetched at 1700000000\n\
                     gh\t11610\thttps://github.com/search?utf8=%E2%9C%93&q={{{s}}}\tGitHub\tgithub.com\tTech\tProgramming\n";
        let path = harness.data_dir().join(CACHE_FILE);
        tokio::fs::create_dir_all(path.parent().unwrap())
            .await
            .unwrap();
        tokio::fs::write(&path, cache).await.unwrap();
        let plugin = SearchProviders::default();
        plugin.on_start(harness.context()).await;
        assert_eq!(
            plugin.state.fetched_at.load(Ordering::Relaxed),
            1_700_000_000
        );
        assert_eq!(
            plugin.state.table().resolve("gh", "a b"),
            Ok("https://github.com/search?utf8=%E2%9C%93&q=a%20b".to_string())
        );
    }

    #[tokio::test]
    async fn a_bang_opens_its_resolved_url_through_the_host() {
        let mut harness = TestHarness::new("searchproviders-test");
        let call = harness.call_ctx();
        let request = tokio::spawn(async move {
            SearchProviders::default()
                .perform(
                    call,
                    PerformParams::Command {
                        command: "searchproviders".into(),
                        subcommand: "GH".into(),
                        args: vec!["rust".into(), "lang".into()],
                        context: None,
                        count: None,
                        confirmed: None,
                        variant: None,
                        target_pid: None,
                    },
                )
                .await
        });
        let (id, method, params) = harness.next_host_call().await.expect("host.open");
        assert_eq!(method, MethodTag::HostOpen);
        assert_eq!(
            HostOpenParams::decode_binary(&params)
                .unwrap()
                .url
                .as_deref(),
            Some("https://github.com/search?q=rust+lang")
        );
        harness.reply_host_ok(
            id,
            &HostOpenReply {
                opened: true,
                bundle_id: None,
            },
        );
        assert!(request.await.unwrap().is_ok());
    }

    #[tokio::test]
    async fn an_unknown_bang_fails_without_opening_anything() {
        let harness = TestHarness::new("searchproviders-test");
        let response = SearchProviders::default()
            .perform(
                harness.call_ctx(),
                PerformParams::Command {
                    command: "searchproviders".into(),
                    subcommand: "no-such-bang".into(),
                    args: vec![],
                    context: None,
                    count: None,
                    confirmed: None,
                    variant: None,
                    target_pid: None,
                },
            )
            .await;
        assert_eq!(response.error_message(), Some("unknown bang"));
    }
}
