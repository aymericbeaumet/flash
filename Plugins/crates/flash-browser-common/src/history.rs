//! Shared lazy on-demand SQLite history & bookmark helpers (`sqlite` feature).
//!
//! Snapshots a browser-owned SQLite database (plus its `-wal` sibling) into the
//! plugin cache dir with `0600` owner-only permissions, reuses unchanged copies
//! under a per-destination `RwLock`, runs parameterized queries inside
//! `spawn_blocking`, and shapes deduplicated openable rows into Protocol v1
//! [`Item`] values.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use flash_plugin::{CallCtx, Context, Item, ItemBuilder, LogLevel, constants};
use rusqlite::types::Value as SqlValue;
use rusqlite::{Connection, OpenFlags};

use crate::catalog::lock;

pub const SLOW_QUERY_MS: u128 = 500;
pub const QUERY_ROWS_LIMIT: usize = 200;
pub const MAX_QUERY_TOKENS: usize = 8;
pub const MAX_URL_BYTES: usize = 2_048;
pub const MAX_TITLE_CHARS: usize = 256;

/// History rows older than this are excluded from lazy queries, keeping scans
/// index-bounded on multi-year profiles. Bookmarks are deliberate and carry no
/// recency window.
pub const HISTORY_RECENCY_DAYS: u64 = 180;

/// One page row read from a browser store, before item shaping.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UrlRow {
    pub url: String,
    pub title: String,
}

/// A file's length and modification time; `None` when it is absent.
pub type FileStamp = Option<(u64, SystemTime)>;

pub async fn stamp(path: &Path) -> FileStamp {
    let metadata = tokio::fs::metadata(path).await.ok()?;
    Some((metadata.len(), metadata.modified().ok()?))
}

// ---------------------------------------------------------------------------
// Time cutoffs & parameterized SQL helpers
// ---------------------------------------------------------------------------

/// Microseconds since the Unix epoch, `days` before `now`. Saturates at 0 so a
/// wildly skewed clock widens the window instead of inverting it.
pub fn unix_micros_cutoff(now: SystemTime, days: u64) -> i64 {
    let seconds = now
        .duration_since(UNIX_EPOCH)
        .map(|since| since.as_secs())
        .unwrap_or(0);
    let cutoff = seconds.saturating_sub(days.saturating_mul(24 * 60 * 60));
    i64::try_from(cutoff).unwrap_or(0).saturating_mul(1_000_000)
}

pub fn query_tokens(query: &str) -> Vec<String> {
    query
        .split_whitespace()
        .take(MAX_QUERY_TOKENS)
        .map(str::to_owned)
        .collect()
}

/// Escape SQLite `LIKE` wildcards (`\`, `%`, `_`) and wrap in `%...%`.
pub fn like_pattern(token: &str) -> String {
    let mut out = String::with_capacity(token.len() + 2);
    out.push('%');
    for ch in token.chars() {
        match ch {
            '\\' | '%' | '_' => {
                out.push('\\');
                out.push(ch);
            }
            _ => out.push(ch),
        }
    }
    out.push('%');
    out
}

// ---------------------------------------------------------------------------
// SQLite snapshot + read (0600 permissions, COPIED_FROM reuse, RwLock safety)
// ---------------------------------------------------------------------------

/// The source path and `[database, -wal]` stamps each private copy was taken
/// from, keyed by destination cache path.
type CopySource = (PathBuf, [FileStamp; 2]);
static COPIED_FROM: LazyLock<Mutex<HashMap<PathBuf, CopySource>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Per-destination read-write lock so concurrent SQLite queries share an
/// unchanged snapshot in parallel while never racing with a refresh copy.
static SNAPSHOT_LOCKS: LazyLock<Mutex<HashMap<PathBuf, Arc<tokio::sync::RwLock<()>>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn snapshot_lock(dst: &Path) -> Arc<tokio::sync::RwLock<()>> {
    let mut locks = lock(&SNAPSHOT_LOCKS);
    locks
        .entry(dst.to_path_buf())
        .or_insert_with(|| Arc::new(tokio::sync::RwLock::new(())))
        .clone()
}

async fn source_stamp(src: &Path) -> CopySource {
    let src_wal = sibling(src, "-wal");
    (src.to_path_buf(), [stamp(src).await, stamp(&src_wal).await])
}

async fn snapshot_is_current(dst: &Path, taken_from: &CopySource) -> bool {
    let unchanged = taken_from.1[0].is_some()
        && COPIED_FROM
            .lock()
            .is_ok_and(|copies| copies.get(dst) == Some(taken_from));
    unchanged && tokio::fs::metadata(dst).await.is_ok()
}

async fn copy_sqlite_unlocked(ctx: &Context, src: &Path, dst: &Path) -> Option<()> {
    let taken_from = source_stamp(src).await;
    if snapshot_is_current(dst, &taken_from).await {
        return Some(());
    }
    // A copy that fails halfway must not be reused as current.
    if let Ok(mut copies) = COPIED_FROM.lock() {
        copies.remove(dst);
    }
    tokio::fs::create_dir_all(ctx.cache_dir()).await.ok()?;
    let src_wal = sibling(src, "-wal");
    let dst_wal = sibling(dst, "-wal");
    // Stale sidecars from a previous cycle must never pair with a fresh copy.
    let _ = tokio::fs::remove_file(&dst_wal).await;
    let _ = tokio::fs::remove_file(sibling(dst, "-shm")).await;
    // A copy keeps its source's mode; Firefox writes places.sqlite 0644.
    // The copies are browsing history: owner-only.
    tokio::fs::copy(src, dst).await.ok()?;
    private(dst).await?;
    if tokio::fs::metadata(&src_wal).await.is_ok() {
        tokio::fs::copy(&src_wal, &dst_wal).await.ok()?;
        private(&dst_wal).await?;
    }
    if let Ok(mut copies) = COPIED_FROM.lock() {
        copies.insert(dst.to_path_buf(), taken_from);
    }
    Some(())
}

/// Copy a browser-owned SQLite database (plus its `-wal` sibling when present)
/// into the plugin cache dir under `name`. The live database stays locked by
/// the browser; SQLite only ever opens our private copy. A copy whose source
/// files are unchanged since it was taken is reused as is.
#[cfg(test)]
async fn snapshot_sqlite(ctx: &Context, src: &Path, name: &str) -> Option<PathBuf> {
    let dst = ctx.cache_dir().join(name);
    let lock = snapshot_lock(&dst);
    let _guard = lock.write().await;
    copy_sqlite_unlocked(ctx, src, &dst).await?;
    Some(dst)
}

pub async fn with_sqlite_snapshot<T, F>(
    call: &CallCtx,
    plugin_id: &str,
    src: &Path,
    name: &str,
    query_fn: F,
) -> Result<T, String>
where
    T: Send + 'static,
    F: FnOnce(PathBuf) -> Result<T, rusqlite::Error> + Send + 'static,
{
    if call.is_cancelled() {
        return Err(constants::errors::CANCELLED.to_owned());
    }
    let dst = call.cache_dir().join(name);
    let lock = snapshot_lock(&dst);
    let taken_from = source_stamp(src).await;

    // Fast path: unchanged copy -> run blocking query under read lock.
    {
        let _guard = lock.read().await;
        if snapshot_is_current(&dst, &taken_from).await {
            return run_blocking_query(call, plugin_id, name, dst, query_fn).await;
        }
    }

    if call.is_cancelled() {
        return Err(constants::errors::CANCELLED.to_owned());
    }

    // Slow path: refresh copy under write lock (double-checked).
    {
        let _guard = lock.write().await;
        if copy_sqlite_unlocked(call.ctx(), src, &dst).await.is_none() {
            let area = format!("[{plugin_id}]");
            call.warn(format!("{area} history copying {name} failed"));
            return Err(format!("copying {name} failed"));
        }
    }

    if call.is_cancelled() {
        return Err(constants::errors::CANCELLED.to_owned());
    }

    let _guard = lock.read().await;
    run_blocking_query(call, plugin_id, name, dst, query_fn).await
}

async fn run_blocking_query<T, F>(
    call: &CallCtx,
    plugin_id: &str,
    name: &str,
    db: PathBuf,
    query_fn: F,
) -> Result<T, String>
where
    T: Send + 'static,
    F: FnOnce(PathBuf) -> Result<T, rusqlite::Error> + Send + 'static,
{
    match tokio::task::spawn_blocking(move || query_fn(db)).await {
        Ok(Ok(rows)) => Ok(rows),
        Ok(Err(error)) => {
            let area = format!("[{plugin_id}]");
            call.warn(format!("{area} history {name} query failed: {error}"));
            Err(format!("{name} query failed: {error}"))
        }
        Err(error) => {
            let area = format!("[{plugin_id}]");
            call.warn(format!("{area} history {name} task failed: {error}"));
            Err(format!("{name} task failed: {error}"))
        }
    }
}

async fn private(path: &Path) -> Option<()> {
    use std::os::unix::fs::PermissionsExt;
    tokio::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
        .await
        .ok()
}

fn sibling(path: &Path, suffix: &str) -> PathBuf {
    let mut os = path.as_os_str().to_os_string();
    os.push(suffix);
    PathBuf::from(os)
}

/// Blocking (call inside `spawn_blocking`). Reads `(url, title)` rows from
/// our private copy, read-only first; a copied WAL can require recovery that
/// a read-only connection may not perform, and the copy is ours, so falling
/// back to a writable open is safe.
pub fn read_url_rows(
    db: &Path,
    sql: &str,
    params: &[SqlValue],
) -> Result<Vec<UrlRow>, rusqlite::Error> {
    read_url_rows_with(
        db,
        sql,
        params,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .or_else(|_| read_url_rows_with(db, sql, params, OpenFlags::default()))
}

fn read_url_rows_with(
    db: &Path,
    sql: &str,
    params: &[SqlValue],
    flags: OpenFlags,
) -> Result<Vec<UrlRow>, rusqlite::Error> {
    let connection = Connection::open_with_flags(db, flags)?;
    let mut statement = connection.prepare(sql)?;
    let rows = statement.query_map(rusqlite::params_from_iter(params.iter()), |row| {
        Ok(UrlRow {
            url: row.get(0)?,
            title: row.get::<_, Option<String>>(1)?.unwrap_or_default(),
        })
    })?;
    rows.collect()
}

// ---------------------------------------------------------------------------
// Item shaping
// ---------------------------------------------------------------------------

/// Deduplicate `rows` by URL (first wins), filter out unopenable URLs, cap at
/// `limit`, and shape each row into a Protocol v1 [`Item`].
pub fn shape_items(rows: Vec<UrlRow>, source: &str, kind: &str, limit: usize) -> Vec<Item> {
    let mut items = Vec::with_capacity(rows.len().min(limit));
    let mut seen = HashSet::new();
    for row in rows {
        if items.len() >= limit {
            break;
        }
        if !acceptable_url(&row.url) || !seen.insert(row.url.clone()) {
            continue;
        }
        items.push(history_item(row, source, kind));
    }
    items
}

pub fn history_item_id(kind: &str, url: &str) -> String {
    const OFFSET_1: u64 = 0xcbf2_9ce4_8422_2325;
    const OFFSET_2: u64 = 0x8422_2325_cbf2_9ce4;
    const PRIME: u64 = 0x0000_0100_0000_01b3;
    let mut h1 = OFFSET_1;
    let mut h2 = OFFSET_2;
    for &b in kind.as_bytes().iter().chain(b":").chain(url.as_bytes()) {
        h1 ^= u64::from(b);
        h1 = h1.wrapping_mul(PRIME);
        h2 = h2.wrapping_mul(PRIME);
        h2 ^= u64::from(b);
    }
    format!("{kind}:{h1:016x}{h2:016x}")
}

/// An item with a `url` opens natively on selection — no resolver.
fn history_item(row: UrlRow, source: &str, kind: &str) -> Item {
    let title = tidy_title(&row.title, &row.url);
    ItemBuilder::new(history_item_id(kind, &row.url), title)
        .source(source)
        .url(row.url)
        .kind(kind)
        .build()
}

pub fn tidy_title(title: &str, url: &str) -> String {
    let title = title.trim();
    let title = if title.is_empty() { url } else { title };
    title.chars().take(MAX_TITLE_CHARS).collect()
}

/// Openable rows only: `javascript:` bookmarklets and `data:` blobs cannot be
/// handed to LaunchServices, oversized URLs would bloat replies, and every URL
/// must carry a valid RFC 3986 scheme.
pub fn acceptable_url(url: &str) -> bool {
    if url.is_empty() || url.len() > MAX_URL_BYTES {
        return false;
    }
    let Some((scheme, _)) = url.split_once(':') else {
        return false;
    };
    if scheme.is_empty()
        || !scheme.as_bytes()[0].is_ascii_alphabetic()
        || !scheme
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
    {
        return false;
    }
    !scheme.eq_ignore_ascii_case("javascript")
        && !scheme.eq_ignore_ascii_case("data")
        && !scheme.eq_ignore_ascii_case("place")
}

// ---------------------------------------------------------------------------
// Telemetry
// ---------------------------------------------------------------------------

pub fn log_query(
    ctx: &Context,
    plugin_id: &str,
    source: &str,
    count: Option<usize>,
    started_at: Instant,
) {
    let elapsed_ms = started_at.elapsed().as_millis();
    let fields = BTreeMap::from([
        ("source".to_owned(), source.to_owned()),
        (
            "outcome".to_owned(),
            if count.is_some() { "ok" } else { "failed" }.to_owned(),
        ),
        ("items".to_owned(), count.unwrap_or(0).to_string()),
        ("elapsed_ms".to_owned(), elapsed_ms.to_string()),
    ]);
    let area = format!("[{plugin_id}]");
    ctx.log_fields(
        LogLevel::Debug,
        format!("{area} history lazy query"),
        fields.clone(),
    );
    if elapsed_ms >= SLOW_QUERY_MS {
        ctx.log_fields(
            LogLevel::Warn,
            format!("{area} history lazy query slow"),
            fields,
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::testing::TestHarness;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::Duration;

    static SCRATCH_SEQ: AtomicU64 = AtomicU64::new(0);

    async fn scratch_dir(label: &str) -> PathBuf {
        let seq = SCRATCH_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "flash-browser-common-history-{label}-{}-{seq}",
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

    #[tokio::test]
    async fn an_unchanged_store_reuses_its_private_copy() {
        let harness = TestHarness::new("browser-common");
        let ctx = harness.context();
        let dir = scratch_dir("copy").await;
        let src = dir.join("History");
        tokio::fs::write(&src, b"v1").await.unwrap();

        let copy = snapshot_sqlite(&ctx, &src, "reuse.sqlite").await.unwrap();
        assert_eq!(tokio::fs::read(&copy).await.unwrap(), b"v1");
        tokio::fs::write(&copy, b"ours").await.unwrap();
        snapshot_sqlite(&ctx, &src, "reuse.sqlite").await.unwrap();
        assert_eq!(
            tokio::fs::read(&copy).await.unwrap(),
            b"ours",
            "unchanged: no copy"
        );

        tokio::fs::write(&src, b"v2 longer").await.unwrap();
        snapshot_sqlite(&ctx, &src, "reuse.sqlite").await.unwrap();
        assert_eq!(tokio::fs::read(&copy).await.unwrap(), b"v2 longer");
        let _ = tokio::fs::remove_dir_all(dir).await;
    }

    /// The copies hold your browsing history: owner-only, whatever mode the
    /// browser gave its own file (Firefox writes places.sqlite 0644).
    #[tokio::test]
    async fn a_private_copy_is_readable_by_its_owner_only() {
        use std::os::unix::fs::PermissionsExt;
        let harness = TestHarness::new("browser-common");
        let ctx = harness.context();
        let dir = scratch_dir("mode").await;
        let src = dir.join("places.sqlite");
        tokio::fs::write(&src, b"db").await.unwrap();
        tokio::fs::write(sibling(&src, "-wal"), b"frames")
            .await
            .unwrap();
        for file in [src.clone(), sibling(&src, "-wal")] {
            tokio::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o644))
                .await
                .unwrap();
        }

        let copy = snapshot_sqlite(&ctx, &src, "mode.sqlite").await.unwrap();
        for file in [copy.clone(), sibling(&copy, "-wal")] {
            let mode = tokio::fs::metadata(&file)
                .await
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o600, "{}", file.display());
        }
        let _ = tokio::fs::remove_dir_all(dir).await;
    }

    #[test]
    fn unopenable_and_oversized_urls_are_rejected() {
        assert!(acceptable_url("https://example.com/"));
        assert!(acceptable_url("http://a"));
        assert!(!acceptable_url(""));
        assert!(!acceptable_url("not-a-url"));
        assert!(!acceptable_url("javascript:void(0)"));
        assert!(!acceptable_url("JavaScript:alert(1)"));
        assert!(!acceptable_url("data:text/html,hi"));
        assert!(!acceptable_url("place:sort=8"));
        assert!(!acceptable_url(&format!(
            "https://example.com/{}",
            "x".repeat(MAX_URL_BYTES)
        )));
    }

    #[test]
    fn titles_fall_back_to_the_url_and_are_length_capped() {
        assert_eq!(
            tidy_title("  ", "https://example.com/"),
            "https://example.com/"
        );
        assert_eq!(tidy_title("Example", "https://example.com/"), "Example");
        assert_eq!(
            tidy_title(&"x".repeat(MAX_TITLE_CHARS + 100), "u")
                .chars()
                .count(),
            MAX_TITLE_CHARS
        );
    }

    #[test]
    fn shape_items_deduplicates_and_caps_with_valid_ids() {
        let rows = vec![
            row("https://a.example/", "A"),
            row("https://a.example/", "A dup"),
            row("javascript:void(0)", "Bad"),
            row("https://b.example/", ""),
        ];
        let items = shape_items(rows, "firefox.history", "history", 10);
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].title, "A");
        assert_eq!(items[0].source.as_deref(), Some("firefox.history"));
        assert_eq!(items[1].title, "https://b.example/");
        assert_ne!(items[0].id, items[1].id);
        assert!(
            items
                .iter()
                .all(|item| item.id.len() <= constants::quotas::ID_BYTES)
        );
    }

    #[test]
    fn unix_recency_cutoff_is_bounded() {
        let now = UNIX_EPOCH + Duration::from_secs(1_700_000_000);
        assert_eq!(
            unix_micros_cutoff(now, 180),
            (1_700_000_000 - 180 * 24 * 60 * 60) * 1_000_000
        );
        // A clock before the epoch must not produce a negative cutoff that
        // would silently widen the window to "everything".
        assert_eq!(unix_micros_cutoff(UNIX_EPOCH, 180), 0);
    }

    #[test]
    fn like_pattern_escapes_wildcards_and_query_tokens_caps() {
        assert_eq!(like_pattern(r"100% rust_docs\a"), r"%100\% rust\_docs\\a%");
        assert_eq!(query_tokens("1 2 3 4 5 6 7 8 9 10").len(), MAX_QUERY_TOKENS);
    }
}
