//! Lazy on-demand Firefox history and bookmark queries (`items.query`).
//!
//! Nothing copies Firefox's `places.sqlite` database at startup or on
//! background focus/session events. When the user queries `@firefox.history`
//! or `@firefox.bookmarks` (or via `!fh`/`!fb`), this module lazily snapshots
//! the newest Firefox profile's `places.sqlite` into the plugin cache dir with
//! `0600` permissions and runs a parameterized SQLite query inside
//! `spawn_blocking`.

use std::path::{Path, PathBuf};
use std::time::{Instant, SystemTime};

use flash_browser_common::history::{
    HISTORY_RECENCY_DAYS, QUERY_ROWS_LIMIT, UrlRow, like_pattern, log_query, query_tokens,
    read_url_rows, shape_items, unix_micros_cutoff, with_sqlite_snapshot,
};
use flash_plugin::{CallCtx, CommandView, Item, PerformOutcome, constants};
use rusqlite::types::Value as SqlValue;

use crate::PLUGIN_ID;

pub(crate) const SOURCE_FIREFOX_HISTORY: &str = "firefox.history";
pub(crate) const SOURCE_FIREFOX_BOOKMARKS: &str = "firefox.bookmarks";

/// Every manifest-declared history and bookmark source, in manifest order after
/// the tab source.
pub(crate) const SOURCES: [&str; 2] = [SOURCE_FIREFOX_HISTORY, SOURCE_FIREFOX_BOOKMARKS];

/// Answer a Protocol v1 `items.query` request for Firefox's history or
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
        SOURCE_FIREFOX_HISTORY => query_firefox_history(call, home, query, now, QUERY_ROWS_LIMIT)
            .await
            .map(|rows| shape_items(rows, SOURCE_FIREFOX_HISTORY, "history", QUERY_ROWS_LIMIT)),
        SOURCE_FIREFOX_BOOKMARKS => query_firefox_bookmarks(call, home, query, QUERY_ROWS_LIMIT)
            .await
            .map(|rows| shape_items(rows, SOURCE_FIREFOX_BOOKMARKS, "bookmark", QUERY_ROWS_LIMIT)),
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

fn firefox_history_query(cutoff_micros: i64, query: &str, limit: usize) -> (String, Vec<SqlValue>) {
    let tokens = query_tokens(query);
    let mut sql = String::from(
        "SELECT url, title FROM moz_places \
         WHERE url NOT LIKE 'place:%' AND url NOT LIKE 'javascript:%' AND url NOT LIKE 'data:%' \
           AND url <> '' \
           AND last_visit_date IS NOT NULL AND last_visit_date >= ?",
    );
    let mut params = Vec::with_capacity(2 + tokens.len() * 2);
    params.push(SqlValue::Integer(cutoff_micros));
    for token in &tokens {
        let pat = like_pattern(token);
        sql.push_str(" AND (url LIKE ? ESCAPE '\\' OR COALESCE(title, '') LIKE ? ESCAPE '\\')");
        params.push(SqlValue::Text(pat.clone()));
        params.push(SqlValue::Text(pat));
    }
    sql.push_str(" ORDER BY frecency DESC LIMIT ?");
    params.push(SqlValue::Integer(limit as i64));
    (sql, params)
}

fn firefox_bookmarks_query(query: &str, limit: usize) -> (String, Vec<SqlValue>) {
    let tokens = query_tokens(query);
    let mut sql = String::from(
        "SELECT p.url, COALESCE(NULLIF(b.title, ''), p.title) FROM moz_bookmarks b \
         JOIN moz_places p ON p.id = b.fk \
         WHERE b.type = 1 AND p.url NOT LIKE 'place:%' AND p.url NOT LIKE 'javascript:%' \
           AND p.url NOT LIKE 'data:%' AND p.url <> ''",
    );
    let mut params = Vec::with_capacity(1 + tokens.len() * 2);
    for token in &tokens {
        let pat = like_pattern(token);
        sql.push_str(
            " AND (p.url LIKE ? ESCAPE '\\' OR COALESCE(NULLIF(b.title, ''), p.title, '') LIKE ? ESCAPE '\\')",
        );
        params.push(SqlValue::Text(pat.clone()));
        params.push(SqlValue::Text(pat));
    }
    sql.push_str(" LIMIT ?");
    params.push(SqlValue::Integer(limit as i64));
    (sql, params)
}

async fn query_firefox_history(
    call: &CallCtx,
    home: &Path,
    query: &str,
    now: SystemTime,
    limit: usize,
) -> Result<Vec<UrlRow>, String> {
    if call.is_cancelled() {
        return Err(constants::errors::CANCELLED.to_owned());
    }
    let Some(places) = newest_places_db(home).await else {
        return Ok(Vec::new());
    };
    let cutoff = unix_micros_cutoff(now, HISTORY_RECENCY_DAYS);
    let (sql, params) = firefox_history_query(cutoff, query, limit);
    with_sqlite_snapshot(
        call,
        PLUGIN_ID,
        &places,
        "firefox-places.sqlite",
        move |db| read_url_rows(&db, &sql, &params),
    )
    .await
}

async fn query_firefox_bookmarks(
    call: &CallCtx,
    home: &Path,
    query: &str,
    limit: usize,
) -> Result<Vec<UrlRow>, String> {
    if call.is_cancelled() {
        return Err(constants::errors::CANCELLED.to_owned());
    }
    let Some(places) = newest_places_db(home).await else {
        return Ok(Vec::new());
    };
    let (sql, params) = firefox_bookmarks_query(query, limit);
    with_sqlite_snapshot(
        call,
        PLUGIN_ID,
        &places,
        "firefox-places.sqlite",
        move |db| read_url_rows(&db, &sql, &params),
    )
    .await
}

/// The default Firefox profile, approximated as the profile whose
/// `places.sqlite` was written most recently — the one the running (or last
/// run) instance owns, without parsing `profiles.ini` installs.
async fn newest_places_db(home: &Path) -> Option<PathBuf> {
    let profiles = home
        .join("Library")
        .join("Application Support")
        .join("Firefox")
        .join("Profiles");
    let mut entries = tokio::fs::read_dir(&profiles).await.ok()?;
    let mut best: Option<(SystemTime, PathBuf)> = None;
    while let Some(entry) = entries.next_entry().await.ok().flatten() {
        let places = entry.path().join("places.sqlite");
        let Ok(metadata) = tokio::fs::metadata(&places).await else {
            continue;
        };
        let Ok(modified) = metadata.modified() else {
            continue;
        };
        if best.as_ref().is_none_or(|(newest, _)| modified > *newest) {
            best = Some((modified, places));
        }
    }
    best.map(|(_, places)| places)
}

/// Map a bang token to the source it scopes the flashlight to. Kept beside the
/// manifest `bangs` block — the host validates that every token's `source` is
/// one this plugin declares.
fn bang_source(token: &str) -> Option<&'static str> {
    match token {
        "fh" => Some(SOURCE_FIREFOX_HISTORY),
        "fb" => Some(SOURCE_FIREFOX_BOOKMARKS),
        _ => None,
    }
}

/// Answer a bang submit (`flash firefox <token>`).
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

    static SCRATCH_SEQ: AtomicU64 = AtomicU64::new(0);

    async fn scratch_dir(label: &str) -> PathBuf {
        let seq = SCRATCH_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "flash-firefox-history-{label}-{}-{seq}",
            std::process::id(),
        ));
        tokio::fs::create_dir_all(&dir).await.expect("scratch dir");
        dir
    }

    #[test]
    fn every_bang_token_maps_to_a_declared_source() {
        assert_eq!(bang_source("fh"), Some(SOURCE_FIREFOX_HISTORY));
        assert_eq!(bang_source("fb"), Some(SOURCE_FIREFOX_BOOKMARKS));
        assert_eq!(bang_source("ch"), None);
        assert_eq!(bang_source("nope"), None);
    }

    #[test]
    fn firefox_queries_carry_recency_like_escaping_and_limit() {
        let (ff_sql, ff_params) = firefox_history_query(42, "100% rust_docs", 50);
        assert!(ff_sql.contains("last_visit_date >= ?"));
        assert!(ff_sql.contains("ORDER BY frecency DESC LIMIT ?"));
        assert_eq!(
            ff_params,
            vec![
                SqlValue::Integer(42),
                SqlValue::Text("%100\\%%".into()),
                SqlValue::Text("%100\\%%".into()),
                SqlValue::Text("%rust\\_docs%".into()),
                SqlValue::Text("%rust\\_docs%".into()),
                SqlValue::Integer(50),
            ]
        );

        // Bookmarks are deliberate: capped, never time-windowed.
        let (bm_sql, bm_params) = firefox_bookmarks_query("docs", 30);
        assert!(!bm_sql.contains("last_visit"));
        assert!(bm_sql.contains("LIMIT ?"));
        assert_eq!(bm_params.last(), Some(&SqlValue::Integer(30)));
    }

    async fn setup_test_home(label: &str) -> PathBuf {
        let home = scratch_dir(label).await;
        let ff_profile =
            home.join("Library/Application Support/Firefox/Profiles/abc.default-release");
        tokio::fs::create_dir_all(&ff_profile).await.unwrap();

        let now = SystemTime::now();
        let recent_unix = unix_micros_cutoff(now, 1);
        let old_unix = unix_micros_cutoff(now, HISTORY_RECENCY_DAYS + 30);

        let places_path = ff_profile.join("places.sqlite");
        tokio::task::spawn_blocking(move || {
            let ff = Connection::open(&places_path).unwrap();
            ff.execute_batch(
                "CREATE TABLE moz_places (
                    id INTEGER PRIMARY KEY,
                    url TEXT,
                    title TEXT,
                    frecency INTEGER,
                    last_visit_date INTEGER
                );
                CREATE TABLE moz_bookmarks (
                    id INTEGER PRIMARY KEY,
                    type INTEGER,
                    fk INTEGER,
                    title TEXT
                );",
            )
            .unwrap();
            ff.execute(
                "INSERT INTO moz_places (id, url, title, frecency, last_visit_date) VALUES
                    (1, 'https://rust-lang.org/docs', 'Rust Documentation', 500, ?1),
                    (2, 'https://shared.example/', 'Shared Firefox', 400, ?1),
                    (3, 'https://old.example/', 'Old Rust Visit', 900, ?2),
                    (4, 'place:sort=8', 'Smart Query', 1000, ?1),
                    (5, 'https://percent.example/100%', '100% Pure', 300, ?1),
                    (6, 'https://bookmarked.example/', 'Page Title Fallback', 10, NULL)",
                rusqlite::params![recent_unix, old_unix],
            )
            .unwrap();
            ff.execute(
                "INSERT INTO moz_bookmarks (id, type, fk, title) VALUES
                    (1, 1, 1, 'Custom Rust Bookmark'),
                    (2, 1, 6, ''),
                    (3, 2, 1, 'Folder Not Bookmark')",
                [],
            )
            .unwrap();
        })
        .await
        .unwrap();

        home
    }

    #[tokio::test]
    async fn lazy_queries_filter_firefox_history_and_bookmarks() {
        let home = setup_test_home("lazy").await;
        let harness = TestHarness::new(PLUGIN_ID);
        let call = harness.call_ctx();

        // Firefox history: recent only, frecency ordered, excludes place: and old rows.
        let ff_all = query_in(&call, &home, SOURCE_FIREFOX_HISTORY, "")
            .await
            .unwrap();
        assert_eq!(
            ff_all.iter().map(|i| i.title.as_str()).collect::<Vec<_>>(),
            ["Rust Documentation", "Shared Firefox", "100% Pure"]
        );
        assert!(
            ff_all
                .iter()
                .all(|i| i.source.as_deref() == Some(SOURCE_FIREFOX_HISTORY))
        );

        // Escaped LIKE wildcard: "100%" matches only the literal 100% entry, not everything.
        let ff_pct = query_in(&call, &home, SOURCE_FIREFOX_HISTORY, "100%")
            .await
            .unwrap();
        assert_eq!(ff_pct.len(), 1);
        assert_eq!(
            ff_pct[0].url.as_deref(),
            Some("https://percent.example/100%")
        );

        // Firefox bookmarks: ignores recency (NULL last_visit_date included), uses b.title else p.title.
        let ff_bm = query_in(&call, &home, SOURCE_FIREFOX_BOOKMARKS, "")
            .await
            .unwrap();
        assert_eq!(
            ff_bm.iter().map(|i| i.title.as_str()).collect::<Vec<_>>(),
            ["Custom Rust Bookmark", "Page Title Fallback"]
        );
        let ff_bm_filtered = query_in(&call, &home, SOURCE_FIREFOX_BOOKMARKS, "custom rust")
            .await
            .unwrap();
        assert_eq!(ff_bm_filtered.len(), 1);
        assert_eq!(ff_bm_filtered[0].title, "Custom Rust Bookmark");

        let _ = tokio::fs::remove_dir_all(home).await;
    }
}
