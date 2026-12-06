//! Lazy on-demand Chrome history and bookmark queries (`items.query`).
//!
//! Nothing copies Chrome's SQLite `History` database at startup or on
//! background focus/session events. When the user queries `@chrome.history` or
//! `@chrome.bookmarks` (or via `!ch`/`!cb`), this module lazily snapshots
//! Chrome's `Default/History` into the plugin cache dir with `0600`
//! permissions and runs a parameterized SQLite query inside `spawn_blocking`.
//! Chrome's plain-JSON `Default/Bookmarks` file is read lazily and cached by
//! file stamp.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Instant, SystemTime};

use flash_browser_common::history::{
    FileStamp, HISTORY_RECENCY_DAYS, QUERY_ROWS_LIMIT, UrlRow, like_pattern, log_query,
    query_tokens, read_url_rows, shape_items, stamp, unix_micros_cutoff, with_sqlite_snapshot,
};
use flash_plugin::{CallCtx, CommandView, Item, PerformOutcome, constants};
use rusqlite::types::Value as SqlValue;

use crate::PLUGIN_ID;

pub(crate) const SOURCE_CHROME_HISTORY: &str = "chrome.history";
pub(crate) const SOURCE_CHROME_BOOKMARKS: &str = "chrome.bookmarks";

/// Every manifest-declared history and bookmark source, in manifest order after
/// the tab sources.
pub(crate) const SOURCES: [&str; 2] = [SOURCE_CHROME_HISTORY, SOURCE_CHROME_BOOKMARKS];

const BOOKMARKS_PER_BROWSER_LIMIT: usize = 2_000;
const MAX_BOOKMARK_DEPTH: usize = 64;

/// Chrome stores visit times as microseconds since 1601-01-01; this is the
/// offset in seconds to the Unix epoch.
const CHROME_EPOCH_OFFSET_SECONDS: i64 = 11_644_473_600;

/// Answer a Protocol v1 `items.query` request for Chrome's history or
/// bookmarks lazily on demand.
pub(crate) async fn query(call: &CallCtx, source: &str, query: &str) -> Result<Vec<Item>, String> {
    if !SOURCES.contains(&source) {
        return Ok(Vec::new());
    }
    if call.is_cancelled() {
        return Err(constants::errors::CANCELLED.to_owned());
    }
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else {
        return Ok(Vec::new());
    };
    query_in(call, &home, source, query).await
}

async fn query_in(
    call: &CallCtx,
    home: &Path,
    source: &str,
    query: &str,
) -> Result<Vec<Item>, String> {
    let started_at = Instant::now();
    let now = SystemTime::now();
    let result = match source {
        SOURCE_CHROME_HISTORY => query_chrome_history(call, home, query, now, QUERY_ROWS_LIMIT)
            .await
            .map(|rows| shape_items(rows, SOURCE_CHROME_HISTORY, "history", QUERY_ROWS_LIMIT)),
        SOURCE_CHROME_BOOKMARKS => query_chrome_bookmarks(call, home, query, QUERY_ROWS_LIMIT)
            .await
            .map(|rows| shape_items(rows, SOURCE_CHROME_BOOKMARKS, "bookmark", QUERY_ROWS_LIMIT)),
        _ => Ok(Vec::new()),
    };
    log_query(
        call.ctx(),
        PLUGIN_ID,
        source,
        result.as_ref().map(Vec::len).ok(),
        started_at,
    );
    result
}

/// The recency cutoff in Chrome's 1601-based microsecond clock.
fn chrome_micros_cutoff(now: SystemTime, days: u64) -> i64 {
    unix_micros_cutoff(now, days)
        .saturating_add(CHROME_EPOCH_OFFSET_SECONDS.saturating_mul(1_000_000))
}

fn chrome_history_query(cutoff_micros: i64, query: &str, limit: usize) -> (String, Vec<SqlValue>) {
    let tokens = query_tokens(query);
    let mut sql = String::from(
        "SELECT url, title FROM urls \
         WHERE url <> '' AND url NOT LIKE 'javascript:%' AND url NOT LIKE 'data:%' \
           AND last_visit_time >= ?",
    );
    let mut params = Vec::with_capacity(2 + tokens.len() * 2);
    params.push(SqlValue::Integer(cutoff_micros));
    for token in &tokens {
        let pat = like_pattern(token);
        sql.push_str(" AND (url LIKE ? ESCAPE '\\' OR COALESCE(title, '') LIKE ? ESCAPE '\\')");
        params.push(SqlValue::Text(pat.clone()));
        params.push(SqlValue::Text(pat));
    }
    sql.push_str(" ORDER BY visit_count DESC LIMIT ?");
    params.push(SqlValue::Integer(limit as i64));
    (sql, params)
}

fn chrome_profile(home: &Path) -> PathBuf {
    home.join("Library")
        .join("Application Support")
        .join("Google")
        .join("Chrome")
        .join("Default")
}

async fn query_chrome_history(
    call: &CallCtx,
    home: &Path,
    query: &str,
    now: SystemTime,
    limit: usize,
) -> Result<Vec<UrlRow>, String> {
    if call.is_cancelled() {
        return Err(constants::errors::CANCELLED.to_owned());
    }
    let history_src = chrome_profile(home).join("History");
    if tokio::fs::metadata(&history_src).await.is_err() {
        return Ok(Vec::new());
    }
    let cutoff = chrome_micros_cutoff(now, HISTORY_RECENCY_DAYS);
    let (sql, params) = chrome_history_query(cutoff, query, limit);
    with_sqlite_snapshot(
        call,
        PLUGIN_ID,
        &history_src,
        "chrome-history.sqlite",
        move |db| read_url_rows(&db, &sql, &params),
    )
    .await
}

/// Cached parsed Chrome bookmarks keyed by file path and stamp, so rapid
/// keystrokes while searching `@chrome.bookmarks` don't re-parse JSON.
type BookmarksCacheEntry = (FileStamp, Arc<Vec<UrlRow>>);
static CHROME_BOOKMARKS_CACHE: LazyLock<Mutex<HashMap<PathBuf, BookmarksCacheEntry>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

async fn query_chrome_bookmarks(
    call: &CallCtx,
    home: &Path,
    query: &str,
    limit: usize,
) -> Result<Vec<UrlRow>, String> {
    if call.is_cancelled() {
        return Err(constants::errors::CANCELLED.to_owned());
    }
    let path = chrome_profile(home).join("Bookmarks");
    let current_stamp = stamp(&path).await;
    if current_stamp.is_none() {
        return Ok(Vec::new());
    }
    let cached = CHROME_BOOKMARKS_CACHE.lock().ok().and_then(|cache| {
        cache
            .get(&path)
            .filter(|(s, _)| *s == current_stamp)
            .map(|(_, rows)| Arc::clone(rows))
    });
    let all_rows = match cached {
        Some(rows) => rows,
        None => {
            let Ok(bytes) = tokio::fs::read(&path).await else {
                return Ok(Vec::new());
            };
            let parsed = match serde_json::from_slice::<serde_json::Value>(&bytes) {
                Ok(value) => chrome_bookmark_rows(&value),
                Err(error) => {
                    call.warn(format!(
                        "[chromium] history Chrome Bookmarks unparsable: {error}"
                    ));
                    return Ok(Vec::new());
                }
            };
            let arc = Arc::new(parsed);
            if let Ok(mut cache) = CHROME_BOOKMARKS_CACHE.lock() {
                cache.insert(path, (current_stamp, Arc::clone(&arc)));
            }
            arc
        }
    };
    let tokens: Vec<String> = query_tokens(query)
        .into_iter()
        .map(|t| t.to_lowercase())
        .collect();
    let matched = all_rows
        .iter()
        .filter(|row| {
            if tokens.is_empty() {
                return true;
            }
            let url_lower = row.url.to_lowercase();
            let title_lower = row.title.to_lowercase();
            tokens
                .iter()
                .all(|tok| url_lower.contains(tok) || title_lower.contains(tok))
        })
        .take(limit)
        .cloned()
        .collect();
    Ok(matched)
}

/// Walk `roots.bookmark_bar` / `roots.other` of Chrome's plain-JSON Bookmarks
/// file, collecting `type: "url"` leaves depth-first.
fn chrome_bookmark_rows(value: &serde_json::Value) -> Vec<UrlRow> {
    let mut rows = Vec::new();
    for root in ["bookmark_bar", "other"] {
        if let Some(node) = value.get("roots").and_then(|roots| roots.get(root)) {
            collect_chrome_bookmarks(node, 0, &mut rows);
        }
    }
    rows
}

fn collect_chrome_bookmarks(node: &serde_json::Value, depth: usize, rows: &mut Vec<UrlRow>) {
    if depth > MAX_BOOKMARK_DEPTH || rows.len() >= BOOKMARKS_PER_BROWSER_LIMIT {
        return;
    }
    if node.get("type").and_then(serde_json::Value::as_str) == Some("url") {
        if let Some(url) = node.get("url").and_then(serde_json::Value::as_str) {
            rows.push(UrlRow {
                url: url.to_string(),
                title: node
                    .get("name")
                    .and_then(serde_json::Value::as_str)
                    .unwrap_or_default()
                    .to_string(),
            });
        }
        return;
    }
    if let Some(children) = node.get("children").and_then(serde_json::Value::as_array) {
        for child in children {
            collect_chrome_bookmarks(child, depth + 1, rows);
        }
    }
}

/// Map a bang token to the source it scopes the flashlight to. Kept beside the
/// manifest `bangs` block — the host validates that every token's `source` is
/// one this plugin declares.
fn bang_source(token: &str) -> Option<&'static str> {
    match token {
        "ch" => Some(SOURCE_CHROME_HISTORY),
        "cb" => Some(SOURCE_CHROME_BOOKMARKS),
        _ => None,
    }
}

/// Answer a bang submit (`flash chromium <token>`).
pub(crate) fn bang_command(command: &CommandView<'_>) -> PerformOutcome {
    let Some(source) = bang_source(command.subcommand) else {
        return PerformOutcome::fail(format!("unknown subcommand: {}", command.subcommand));
    };
    PerformOutcome::ok().message(format!(
        "@{source} — type to search and pick a result to open"
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::testing::TestHarness;
    use rusqlite::Connection;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::{Duration, UNIX_EPOCH};

    static SCRATCH_SEQ: AtomicU64 = AtomicU64::new(0);

    async fn scratch_dir(label: &str) -> PathBuf {
        let seq = SCRATCH_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "flash-chromium-history-{label}-{}-{seq}",
            std::process::id(),
        ));
        tokio::fs::create_dir_all(&dir).await.expect("scratch dir");
        dir
    }

    fn row(url: &str, title: &str) -> UrlRow {
        UrlRow {
            url: url.to_string(),
            title: title.to_string(),
        }
    }

    #[test]
    fn chrome_bookmarks_walk_recurses_bar_and_other_roots_only() {
        let value: serde_json::Value = serde_json::from_str(
            r#"{
              "roots": {
                "bookmark_bar": {
                  "type": "folder",
                  "children": [
                    { "type": "url", "name": "Rust", "url": "https://rust-lang.org/" },
                    {
                      "type": "folder",
                      "children": [
                        { "type": "url", "name": "Nested", "url": "https://example.com/" }
                      ]
                    }
                  ]
                },
                "other": {
                  "type": "folder",
                  "children": [
                    { "type": "url", "name": "Other", "url": "https://other.example/" }
                  ]
                },
                "synced": {
                  "type": "folder",
                  "children": [
                    { "type": "url", "name": "Synced", "url": "https://synced.example/" }
                  ]
                }
              }
            }"#,
        )
        .unwrap();
        let rows = chrome_bookmark_rows(&value);
        assert_eq!(
            rows,
            vec![
                row("https://rust-lang.org/", "Rust"),
                row("https://example.com/", "Nested"),
                row("https://other.example/", "Other"),
            ]
        );
    }

    #[test]
    fn every_bang_token_maps_to_a_declared_source() {
        assert_eq!(bang_source("ch"), Some(SOURCE_CHROME_HISTORY));
        assert_eq!(bang_source("cb"), Some(SOURCE_CHROME_BOOKMARKS));
        assert_eq!(bang_source("fh"), None);
        assert_eq!(bang_source("nope"), None);
    }

    #[test]
    fn chrome_recency_cutoff_matches_1601_epoch_offset() {
        let now = UNIX_EPOCH + Duration::from_secs(1_700_000_000);
        // Chrome counts microseconds from 1601-01-01, not 1970-01-01.
        assert_eq!(
            chrome_micros_cutoff(now, 180) - unix_micros_cutoff(now, 180),
            CHROME_EPOCH_OFFSET_SECONDS * 1_000_000
        );
    }

    #[test]
    fn chrome_history_query_carries_recency_like_escaping_and_limit() {
        let (ch_sql, ch_params) = chrome_history_query(99, "100% flash_docs", 25);
        assert!(ch_sql.contains("last_visit_time >= ?"));
        assert!(ch_sql.contains("ORDER BY visit_count DESC LIMIT ?"));
        assert_eq!(
            ch_params,
            vec![
                SqlValue::Integer(99),
                SqlValue::Text("%100\\%%".into()),
                SqlValue::Text("%100\\%%".into()),
                SqlValue::Text("%flash\\_docs%".into()),
                SqlValue::Text("%flash\\_docs%".into()),
                SqlValue::Integer(25),
            ]
        );
    }

    async fn setup_test_home(label: &str) -> PathBuf {
        let home = scratch_dir(label).await;
        let ch_profile = home.join("Library/Application Support/Google/Chrome/Default");
        tokio::fs::create_dir_all(&ch_profile).await.unwrap();

        let now = SystemTime::now();
        let recent_chrome = chrome_micros_cutoff(now, 1);
        let old_chrome = chrome_micros_cutoff(now, HISTORY_RECENCY_DAYS + 30);

        let chrome_history_path = ch_profile.join("History");
        tokio::task::spawn_blocking(move || {
            let ch = Connection::open(&chrome_history_path).unwrap();
            ch.execute_batch(
                "CREATE TABLE urls (
                    id INTEGER PRIMARY KEY,
                    url TEXT,
                    title TEXT,
                    visit_count INTEGER,
                    last_visit_time INTEGER
                );",
            )
            .unwrap();
            ch.execute(
                "INSERT INTO urls (id, url, title, visit_count, last_visit_time) VALUES
                    (1, 'https://shared.example/', 'Shared Chrome', 20, ?1),
                    (2, 'https://chromium.org/rust', 'Chrome Rust Guide', 50, ?1),
                    (3, 'https://percent.example/100%', '100% Chrome', 10, ?1),
                    (4, 'https://ancient.example/', 'Ancient Chrome', 999, ?2)",
                rusqlite::params![recent_chrome, old_chrome],
            )
            .unwrap();
        })
        .await
        .unwrap();

        tokio::fs::write(
            ch_profile.join("Bookmarks"),
            br#"{
              "roots": {
                "bookmark_bar": {
                  "type": "folder",
                  "children": [
                    { "type": "url", "name": "Rust Book", "url": "https://doc.rust-lang.org/book/" },
                    { "type": "url", "name": "Flash Repo", "url": "https://github.com/aymericbeaumet/flash" }
                  ]
                },
                "other": {
                  "type": "folder",
                  "children": [
                    { "type": "url", "name": "Other Guide", "url": "https://other.example/guide" }
                  ]
                },
                "synced": {
                  "type": "folder",
                  "children": [
                    { "type": "url", "name": "Synced Rust", "url": "https://synced.example/rust" }
                  ]
                }
              }
            }"#,
        )
        .await
        .unwrap();

        home
    }

    #[tokio::test]
    async fn lazy_queries_filter_chrome_history_and_bookmarks() {
        let home = setup_test_home("lazy").await;
        let harness = TestHarness::new(PLUGIN_ID);
        let call = harness.call_ctx();

        // Chrome history: recent only, visit_count DESC.
        let ch_all = query_in(&call, &home, SOURCE_CHROME_HISTORY, "")
            .await
            .unwrap();
        assert_eq!(
            ch_all.iter().map(|i| i.title.as_str()).collect::<Vec<_>>(),
            ["Chrome Rust Guide", "Shared Chrome", "100% Chrome"]
        );
        assert!(
            ch_all
                .iter()
                .all(|i| i.source.as_deref() == Some(SOURCE_CHROME_HISTORY))
        );

        let ch_hist = query_in(&call, &home, SOURCE_CHROME_HISTORY, "rust")
            .await
            .unwrap();
        assert_eq!(ch_hist.len(), 1);
        assert_eq!(ch_hist[0].title, "Chrome Rust Guide");

        // Escaped LIKE wildcard: "100%" matches only the literal 100% entry.
        let ch_pct = query_in(&call, &home, SOURCE_CHROME_HISTORY, "100%")
            .await
            .unwrap();
        assert_eq!(ch_pct.len(), 1);
        assert_eq!(
            ch_pct[0].url.as_deref(),
            Some("https://percent.example/100%")
        );

        // Chrome bookmarks: bar + other only, excludes synced, multi-token case-insensitive filter.
        let ch_bm = query_in(&call, &home, SOURCE_CHROME_BOOKMARKS, "rust book")
            .await
            .unwrap();
        assert_eq!(ch_bm.len(), 1);
        assert_eq!(ch_bm[0].title, "Rust Book");

        let _ = tokio::fs::remove_dir_all(home).await;
    }
}
