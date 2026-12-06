//! Shared tab catalog, event/AX settle scheduling, logging, and AppleScript
//! scripted browser runtime used across browser plugins (`chromium`, `firefox`,
//! `safari`).

use std::collections::hash_map::DefaultHasher;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::hash::{Hash, Hasher};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use flash_plugin::state::hash_item;
use flash_plugin::{
    AppWatch, CommandView, Context, Event, EventFilter, HostAeParams, HostError, Item, ItemBuilder,
    ItemExt, LogLevel, PerformOutcome, RunningApplication, Settle, TimerPriority, ax_notifications,
    constants, host_events, item_metadata,
};
use serde::{Deserialize, Serialize};
use tokio::task::JoinSet;

use crate::applescript::{self, Dialect, ListedTab, TabIdentity, TabSlot};
use crate::route::TabRoute;

/// Nothing polls: app lifecycle, focus into or out of a browser, a browser's
/// retitled or new windows, and flashlight opens drive every refresh. A tab
/// switch, open, close or navigation in the focused tab retitles its window
/// (`AXTitleChanged`), as does a background tab renaming itself. Web content
/// posts element creation, destruction and value changes on every keystroke
/// and DOM update, so `on_start` subscribes via `Frame::Sub` only to
/// `AXTitleChanged` and `AXWindowCreated` on supported browser bundle IDs.
pub const AX_REFRESH_NOTIFICATIONS: [&str; 2] = [
    ax_notifications::TITLE_CHANGED,
    ax_notifications::WINDOW_CREATED,
];
/// A page load or SPA retitles its window repeatedly, so title bursts wait
/// longer to settle…
pub const AX_TITLE_SETTLE: Duration = Duration::from_millis(3_000);
/// …or this long after it began, whichever comes first.
pub const AX_TITLE_MAX_WAIT: Duration = Duration::from_secs(15);
/// Structural window creation is rare, so it settles snappily…
pub const AX_WINDOW_SETTLE: Duration = Duration::from_millis(300);
/// …or this long after it began, whichever comes first.
pub const AX_WINDOW_MAX_WAIT: Duration = Duration::from_secs(10);
/// Event bursts (a launch fires apps.changed + focus.changed +
/// window.focus.changed back to back) coalesce into one refresh.
pub const EVENT_DEBOUNCE: Duration = Duration::from_millis(300);
pub const REPEAT_WARNING_INTERVAL: Duration = Duration::from_secs(60);
/// A refresh cycle at least this long warns (at most once per
/// `REPEAT_WARNING_INTERVAL`); its `listings` field names the slow browser.
pub const SLOW_REFRESH: Duration = Duration::from_secs(1);
pub const LIST_TIMEOUT_MS: u32 = 10_000;
pub const ACTION_TIMEOUT_MS: u32 = 5_000;
/// The host rejects a catalog over this many rows (or 4 MiB) whole.
pub const HOST_CATALOG_ROWS: usize = constants::quotas::CATALOG_ROWS;
/// Tab rows across every running browser in one plugin.
pub const TAB_ROWS_LIMIT: usize = 3_000;
const _: () = assert!(TAB_ROWS_LIMIT <= HOST_CATALOG_ROWS);

/// Recover from a poisoned mutex rather than cascading panics in a resident
/// plugin process.
pub fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// One supported browser edition: its bundle ID, the `<vendor>.tabs` source
/// its rows carry (each of type `tabs`), and its navigation URL scheme
/// (`flash-chromium`, `flash-firefox`, `flash-safari`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BrowserSpec {
    pub bundle_id: &'static str,
    pub source: &'static str,
    pub scheme: &'static str,
}

/// A running browser edition.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RunningBrowser {
    pub browser: &'static BrowserSpec,
    pub pid: i32,
}

pub fn browser_for(
    browsers: &'static [BrowserSpec],
    bundle_id: &str,
) -> Option<&'static BrowserSpec> {
    browsers
        .iter()
        .find(|browser| browser.bundle_id == bundle_id)
}

/// Host-side event filter installed via `Frame::Sub` on startup so the host
/// drops all non-browser and DOM AX noise before serialization.
pub fn event_filter(browsers: &[BrowserSpec]) -> EventFilter {
    let mut filter = EventFilter::new()
        .event("core:apps.*")
        .event(host_events::FOCUS_CHANGED)
        .event(host_events::WINDOW_FOCUS_CHANGED)
        .event(host_events::SESSION_OPENED);
    for browser in browsers {
        filter = filter.ax(
            None,
            Some(browser.bundle_id.to_owned()),
            &AX_REFRESH_NOTIFICATIONS,
        );
    }
    filter
}

/// Whether `event` is an AX change in a supported browser that can change
/// its tab list.
pub fn ax_change_touches_browser(browsers: &[BrowserSpec], event: &Event) -> bool {
    event.is_ax_change(&AX_REFRESH_NOTIFICATIONS)
        && event
            .bundle_id
            .as_deref()
            .is_some_and(|bundle| browsers.iter().any(|browser| browser.bundle_id == bundle))
}

/// The running browsers to list, in host order.
///
/// When `dedup_by_bundle` is `true` (AppleScript-driven browsers), only the
/// first instance of each bundle ID in host order is kept because Apple Events
/// address an app by bundle ID rather than pid (so extra automation/headless
/// instances would answer with duplicate tabs). When `false` (Firefox), every
/// running process is kept and read per pid.
pub fn running_browsers(
    browsers: &'static [BrowserSpec],
    running: &[RunningApplication],
    dedup_by_bundle: bool,
) -> Vec<RunningBrowser> {
    let mut seen_bundles = HashSet::new();
    running
        .iter()
        .filter(|app| app.pid > 0)
        .filter_map(|app| {
            let browser = browser_for(browsers, &app.bundle_id)?;
            Some(RunningBrowser {
                browser,
                pid: app.pid,
            })
        })
        .filter(|app| !dedup_by_bundle || seen_bundles.insert(app.browser.bundle_id))
        .collect()
}

/// Per-plugin event and AX settle timers, owned as a `static` by each browser
/// plugin binary.
pub struct BrowserScheduler {
    pub event_burst: Settle<()>,
    pub browser_events: AppWatch,
    pub ax_title_burst: Settle<i32>,
    pub ax_window_burst: Settle<i32>,
}

impl Default for BrowserScheduler {
    fn default() -> Self {
        Self::new()
    }
}

impl BrowserScheduler {
    pub const fn new() -> Self {
        Self {
            event_burst: Settle::new(EVENT_DEBOUNCE, EVENT_DEBOUNCE, TimerPriority::Normal),
            browser_events: AppWatch::new(),
            ax_title_burst: Settle::new(AX_TITLE_SETTLE, AX_TITLE_MAX_WAIT, TimerPriority::Normal),
            ax_window_burst: Settle::new(
                AX_WINDOW_SETTLE,
                AX_WINDOW_MAX_WAIT,
                TimerPriority::Normal,
            ),
        }
    }

    /// Which AX settle window `notification` uses: structural window creation
    /// settles snappily while SPA/page title churn waits longer.
    pub fn ax_burst_for(&self, notification: Option<&str>) -> Option<&Settle<i32>> {
        match notification {
            Some(ax_notifications::WINDOW_CREATED) => Some(&self.ax_window_burst),
            Some(ax_notifications::TITLE_CHANGED) => Some(&self.ax_title_burst),
            _ => None,
        }
    }

    /// Refresh only the browser process(es) whose AX burst settled.
    pub fn schedule_ax_refresh<F, Fut>(
        &'static self,
        ctx: &Context,
        pid: i32,
        notification: Option<&str>,
        refresh: F,
    ) where
        F: FnOnce(Context, BTreeSet<i32>) -> Fut + Send + 'static,
        Fut: std::future::Future<Output = ()> + Send + 'static,
    {
        if pid <= 0 {
            return;
        }
        let Some(burst) = self.ax_burst_for(notification) else {
            return;
        };
        burst.schedule(ctx, pid, refresh);
    }

    /// Coalesce an event burst into one refresh `EVENT_DEBOUNCE` out.
    pub fn schedule_refresh<F, Fut>(&'static self, ctx: &Context, refresh: F)
    where
        F: FnOnce(Context) -> Fut + Send + 'static,
        Fut: std::future::Future<Output = ()> + Send + 'static,
    {
        self.event_burst
            .schedule(ctx, (), move |ctx, _| refresh(ctx));
    }
}

/// Where a Firefox row's tab sits, carried in its payload for the key fast path.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct StripPosition {
    /// 1-based position in its window's tab strip.
    pub index: usize,
    /// Tabs in that window.
    pub tab_count: usize,
    /// Firefox windows at emit time.
    pub window_count: usize,
    /// Whether that window is the one Firefox's tab shortcuts address:
    /// ⌘1…⌘9 and ctrl+PgDn/PgUp act on it alone, so this gates the fast path.
    pub window_focused: bool,
}

/// Round-tripped through the host so `perform resolve` can re-find the tab
/// after unrelated refreshes, even across a plugin restart.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct TabPayload {
    pub bundle_id: String,
    /// The raw URL as listed (the host's copy of the row URL is re-encoded).
    #[serde(default)]
    pub url: String,
    /// A scripted tab's title as listed, empty included (the row shows the
    /// URL in its place): with the URL, the identity a pick selects by.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub title: String,
    /// Firefox strip position, for the key fast path.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub strip: Option<StripPosition>,
    /// A scripted browser's window and tab indexes at listing, so a pick
    /// selects the listed one of several identical tabs.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub slot: Option<TabSlot>,
}

/// Site aliases are per-app content the plugin owns — the host ranker has
/// no per-site knowledge. Space-separated tokens land in the top-scoring
/// alias tier.
pub fn url_aliases(url: &str) -> Option<&'static str> {
    if url.starts_with("https://mail.google.com") {
        return Some("gmail gmail.com");
    }
    None
}

/// One tab row. A tab without a title shows its URL.
pub fn tab_item(
    id: String,
    browser: &BrowserSpec,
    pid: i32,
    title: &str,
    url: &str,
    current: bool,
    payload: &TabPayload,
) -> Item {
    // Titles keep the browser's whitespace for the select identity; the row
    // shows them trimmed.
    let display = if title.trim().is_empty() {
        url
    } else {
        title.trim()
    };
    let mut builder = ItemBuilder::new(id, display)
        .source(browser.source)
        .kind("browser_tab")
        .metadata("entity", "location")
        .subtitle("browser tab")
        .bundle_id(browser.bundle_id)
        .pid(pid)
        .payload_json(payload);
    if current {
        builder = builder.metadata(item_metadata::CURRENT_LOCATION, "1");
    }
    if let Some(route) = TabRoute::new(pid, url, title) {
        builder = builder.navigation_url(route.to_url(browser.scheme));
    }
    if !url.is_empty() {
        builder = builder.url(url);
        if let Some(aliases) = url_aliases(url) {
            builder = builder.aliases([aliases]);
        }
    }
    builder.build()
}

/// A performed pick or restore, naming the route it landed on.
pub fn performed(scheme: &str, pid: i32, route: Option<TabRoute>) -> PerformOutcome {
    let response = PerformOutcome::ok().target_pid(pid);
    match route {
        Some(route) => response.navigation_url(route.to_url(scheme)),
        None => response,
    }
}

/// Compact content fingerprint over every wire-visible field of `items` in
/// order, so unchanged-publish suppression stores 8 bytes per source instead
/// of a second full copy of every published `Item`.
pub fn hash_items(items: &[Item]) -> u64 {
    let mut hasher = DefaultHasher::new();
    items.len().hash(&mut hasher);
    for item in items {
        hash_item(item).hash(&mut hasher);
    }
    hasher.finish()
}

/// One source's rows, to publish with `ctx.catalog_publish`.
pub type SourceRows = (String, Vec<Item>);

/// Per-browser rows behind a plugin's tab sources. A publish is proportional
/// to the change: each listing goes out as soon as it lands, as the one
/// source its browser's rows carry (`chrome.tabs`, `firefox.tabs`, …), and
/// `ctx.catalog_publish` diffs through `CatalogTable` to emit minimal
/// `state.patch` deltas. Editions sharing a source are merged in running
/// order; a slow or failing browser never holds back the others' tabs, and a
/// failed read keeps that browser's previous rows instead of dropping them
/// from the host store.
#[derive(Default)]
pub struct TabCatalog {
    /// Each browser process's last successful listing, by pid.
    rows: HashMap<i32, Vec<Item>>,
    /// Content hash of each tab source's last non-empty publish. A source
    /// absent from this map was never published or has already published empty.
    published: HashMap<String, u64>,
}

impl TabCatalog {
    /// Forget browsers that are no longer running (`running` is the cycle's
    /// complete host snapshot).
    pub fn retain_running(&mut self, running: &[i32]) {
        self.rows.retain(|pid, _| running.contains(pid));
    }

    /// Record one listing task's results. `Some(rows)` replaces that
    /// browser's rows (an empty list is an authoritative zero-tab result);
    /// `None` is a transient failure that keeps its previous rows. Returns
    /// the sources to publish — those whose merged rows, every running
    /// browser's in `running` order so completion timing cannot reorder
    /// them, differ from their last publish — when at least one read
    /// succeeded.
    pub fn record(
        &mut self,
        running: &[i32],
        listings: Vec<(i32, Option<Vec<Item>>)>,
    ) -> Vec<SourceRows> {
        let mut succeeded = false;
        for (pid, rows) in listings {
            if let Some(rows) = rows {
                self.rows.insert(pid, rows);
                succeeded = true;
            }
        }
        if !succeeded {
            // Publish nothing: the host keeps its last-good catalog.
            return Vec::new();
        }
        self.changed_sources(running)
    }

    /// No browser running: every tab source still published empties.
    pub fn clear(&mut self) -> Vec<SourceRows> {
        self.rows.clear();
        self.changed_sources(&[])
    }

    /// Every running browser's rows in running order, within
    /// [`TAB_ROWS_LIMIT`].
    pub fn merged(&self, running: &[i32]) -> Vec<Item> {
        running
            .iter()
            .filter_map(|pid| self.rows.get(pid))
            .flatten()
            .take(TAB_ROWS_LIMIT)
            .cloned()
            .collect()
    }

    pub fn kept_rows(&self, pid: i32) -> usize {
        self.rows.get(&pid).map_or(0, Vec::len)
    }

    /// The sources whose rows differ from their last publish, in the order
    /// the merged rows name them, each becoming that publish. A source whose
    /// last tab closed, or whose browser quit, publishes empty once.
    pub fn changed_sources(&mut self, running: &[i32]) -> Vec<SourceRows> {
        let mut by_source: Vec<SourceRows> = Vec::new();
        for row in self.merged(running) {
            let source_name = row.source.as_deref().unwrap_or_default();
            match by_source
                .iter_mut()
                .find(|(source, _)| source == source_name)
            {
                Some((_, rows)) => rows.push(row),
                None => by_source.push((source_name.to_owned(), vec![row])),
            }
        }
        let mut emptied: Vec<String> = self
            .published
            .keys()
            .filter(|source| !by_source.iter().any(|(name, _)| name == *source))
            .cloned()
            .collect();
        emptied.sort();
        by_source.extend(emptied.into_iter().map(|source| (source, Vec::new())));
        let mut changed = Vec::new();
        for (source, rows) in by_source {
            if rows.is_empty() {
                if self.published.remove(&source).is_some() {
                    changed.push((source, rows));
                }
                continue;
            }
            let hash = hash_items(&rows);
            if self.published.get(&source) != Some(&hash) {
                self.published.insert(source.clone(), hash);
                changed.push((source, rows));
            }
        }
        changed
    }
}

/// Where a browser's listing stands relative to its failure streak.
#[derive(Debug, PartialEq, Eq)]
pub enum ListingHealth {
    Healthy,
    FailureStarted,
    StillFailing { failures: u32 },
    Recovered { failures: u32 },
}

#[derive(Default)]
pub struct ListingStreaks {
    failures: HashMap<i32, u32>,
}

impl ListingStreaks {
    pub fn retain_running(&mut self, running: &[i32]) {
        self.failures.retain(|pid, _| running.contains(pid));
    }

    pub fn observe(&mut self, pid: i32, ok: bool) -> ListingHealth {
        if ok {
            return match self.failures.remove(&pid) {
                Some(failures) => ListingHealth::Recovered { failures },
                None => ListingHealth::Healthy,
            };
        }
        let failures = self.failures.entry(pid).or_insert(0);
        *failures += 1;
        if *failures == 1 {
            ListingHealth::FailureStarted
        } else {
            ListingHealth::StillFailing {
                failures: *failures,
            }
        }
    }
}

#[derive(Default)]
pub struct RefreshLogState {
    outcome: String,
    slow: bool,
    last_slow_warning: Option<Instant>,
}

impl RefreshLogState {
    /// The level to log a refresh cycle at, `None` to stay quiet. Failures
    /// are logged per browser, once per streak (`log_listing`), so a cycle
    /// warns only when slow, at most once per `REPEAT_WARNING_INTERVAL`; an
    /// outcome change is info and a changed catalog debug.
    pub fn level(
        &mut self,
        outcome: &str,
        slow: bool,
        changed: bool,
        now: Instant,
    ) -> Option<LogLevel> {
        let transition = self.outcome != outcome || (self.slow && !slow);
        let slow_warning = slow
            && self
                .last_slow_warning
                .is_none_or(|last| now.duration_since(last) >= REPEAT_WARNING_INTERVAL);
        self.outcome = outcome.to_string();
        self.slow = slow;
        if slow_warning {
            self.last_slow_warning = Some(now);
            Some(LogLevel::Warn)
        } else if transition {
            Some(LogLevel::Info)
        } else {
            changed.then_some(LogLevel::Debug)
        }
    }
}

/// Content-free shape of a published catalog: its row count and the rows
/// per source in catalog order (`chrome.tabs:12 brave.tabs:9`).
#[derive(Default)]
pub struct RefreshSummary {
    pub count: usize,
    pub sources: String,
}

impl RefreshSummary {
    pub fn of(rows: &[Item]) -> Self {
        let mut counts: Vec<(&str, usize)> = Vec::new();
        for row in rows {
            let source_name = row.source.as_deref().unwrap_or_default();
            match counts.iter_mut().find(|(source, _)| *source == source_name) {
                Some((_, count)) => *count += 1,
                None => counts.push((source_name, 1)),
            }
        }
        Self {
            count: rows.len(),
            sources: counts
                .iter()
                .map(|(source, count)| format!("{source}:{count}"))
                .collect::<Vec<_>>()
                .join(" "),
        }
    }
}

/// Combined catalog, failure streak, and refresh-log state for one browser
/// plugin process (or isolated unit test).
#[derive(Default)]
pub struct CatalogState {
    pub catalog: Mutex<TabCatalog>,
    pub streaks: Mutex<ListingStreaks>,
    pub log_state: Mutex<RefreshLogState>,
}

/// One listing task's results — each pid it read, `None` for a failed read —
/// and how long the task took.
pub struct Listing {
    pub results: Vec<(i32, Option<Vec<Item>>)>,
    pub elapsed: Duration,
}

pub async fn timed<F>(listing: F) -> Listing
where
    F: std::future::Future<Output = Vec<(i32, Option<Vec<Item>>)>>,
{
    let started_at = Instant::now();
    let results = listing.await;
    Listing {
        results,
        elapsed: started_at.elapsed(),
    }
}

/// Apply one catalog update and publish each source it changed via
/// `ctx.catalog_publish` (which automatically emits minimal `state.patch`
/// deltas through `CatalogTable`), under the catalog lock so publishes leave
/// in the order they were decided. True when anything was published.
pub fn publish_catalog(
    ctx: &Context,
    catalog: &Mutex<TabCatalog>,
    update: impl FnOnce(&mut TabCatalog) -> Vec<SourceRows>,
) -> bool {
    let mut catalog = lock(catalog);
    let publishes = update(&mut catalog);
    let changed = !publishes.is_empty();
    for (source, rows) in publishes {
        ctx.catalog_publish(&source, rows);
    }
    changed
}

/// One browser's listing outcome passed to [`log_listing`].
pub struct ListingReport {
    pub count: Option<usize>,
    pub elapsed: Duration,
    pub published: bool,
}

/// One browser's listing outcome: a failure warns once per streak, a recovery
/// is info, and everything else is debug.
pub fn log_listing(
    ctx: &Context,
    plugin_id: &str,
    streaks: &Mutex<ListingStreaks>,
    catalog: &Mutex<TabCatalog>,
    app: &RunningBrowser,
    report: ListingReport,
) {
    let health = lock(streaks).observe(app.pid, report.count.is_some());
    let (level, outcome) = match (health, report.count) {
        (ListingHealth::FailureStarted, _) => (
            LogLevel::Warn,
            format!(
                "outcome=failed kept_rows={}",
                lock(catalog).kept_rows(app.pid)
            ),
        ),
        (ListingHealth::StillFailing { failures }, _) => (
            LogLevel::Debug,
            format!(
                "outcome=failed failures={failures} kept_rows={}",
                lock(catalog).kept_rows(app.pid)
            ),
        ),
        (ListingHealth::Recovered { failures }, Some(count)) => (
            LogLevel::Info,
            format!("outcome=ok count={count} recovered_after_failures={failures}"),
        ),
        (_, Some(count)) if report.published => {
            (LogLevel::Debug, format!("outcome=ok count={count}"))
        }
        _ => return,
    };
    let area = format!("[{plugin_id}]");
    ctx.log(
        level,
        format!(
            "{area} listing source={} pid={} {outcome} elapsed_ms={} published={}",
            app.browser.source,
            app.pid,
            report.elapsed.as_millis(),
            report.published
        ),
    );
}

/// One refresh cycle's summary passed to [`log_refresh`].
pub struct RefreshReport<'a> {
    pub outcome: &'a str,
    pub summary: &'a RefreshSummary,
    pub listings: &'a str,
    pub started_at: Instant,
    pub changed: bool,
}

/// One line per refresh cycle: the merged catalog's shape and each running
/// browser's listing outcome and latency (`chrome.tabs:ok:12:310ms`).
pub fn log_refresh(
    ctx: &Context,
    plugin_id: &str,
    log_state: &Mutex<RefreshLogState>,
    report: RefreshReport<'_>,
) {
    let elapsed = report.started_at.elapsed();
    let Some(level) = lock(log_state).level(
        report.outcome,
        elapsed >= SLOW_REFRESH,
        report.changed,
        Instant::now(),
    ) else {
        return;
    };
    let area = format!("[{plugin_id}]");
    ctx.log(
        level,
        format!(
            "{area} refresh outcome={} count={} elapsed_ms={} sources=[{}] listings=[{}]",
            report.outcome,
            report.summary.count,
            elapsed.as_millis(),
            report.summary.sources,
            report.listings
        ),
    );
}

/// Run one catalog refresh cycle, letting the caller spawn listing tasks for
/// the targeted running browsers. Publishes each listing as it lands and
/// returns `true` when the cycle was authoritative (empty, no targets, or at
/// least one listing succeeded).
pub async fn refresh_catalog<F>(
    ctx: &Context,
    plugin_id: &str,
    state: &CatalogState,
    apps: Vec<RunningBrowser>,
    only_pids: Option<&BTreeSet<i32>>,
    spawn_listings: F,
) -> bool
where
    F: FnOnce(&Context, &[&RunningBrowser], &mut JoinSet<Listing>),
{
    let started_at = Instant::now();
    // A complete running-app snapshot with no matching browser is authoritative:
    // clear dead tab rows.
    if apps.is_empty() {
        let changed = publish_catalog(ctx, &state.catalog, TabCatalog::clear);
        log_refresh(
            ctx,
            plugin_id,
            &state.log_state,
            RefreshReport {
                outcome: "empty",
                summary: &RefreshSummary::default(),
                listings: "",
                started_at,
                changed,
            },
        );
        return true;
    }
    let running: Vec<i32> = apps.iter().map(|app| app.pid).collect();
    lock(&state.catalog).retain_running(&running);
    lock(&state.streaks).retain_running(&running);
    let targets: Vec<&RunningBrowser> = match only_pids {
        Some(pids) => apps.iter().filter(|app| pids.contains(&app.pid)).collect(),
        None => apps.iter().collect(),
    };
    if targets.is_empty() {
        let changed = publish_catalog(ctx, &state.catalog, |catalog| {
            catalog.changed_sources(&running)
        });
        if changed {
            let summary = RefreshSummary::of(&lock(&state.catalog).merged(&running));
            log_refresh(
                ctx,
                plugin_id,
                &state.log_state,
                RefreshReport {
                    outcome: "ok",
                    summary: &summary,
                    listings: "",
                    started_at,
                    changed: true,
                },
            );
        }
        return true;
    }
    let mut listings = JoinSet::new();
    spawn_listings(ctx, &targets, &mut listings);

    // Publish each listing as it lands. `Some([])` is an authoritative
    // zero-tab result; `None` (or a pid whose task never reported) is the
    // only transient-failure signal.
    let mut outcomes: HashMap<i32, (Option<usize>, Duration)> = HashMap::new();
    let mut changed = false;
    while let Some(joined) = listings.join_next().await {
        let Ok(listing) = joined else {
            continue;
        };
        let counts: Vec<(i32, Option<usize>)> = listing
            .results
            .iter()
            .map(|(pid, rows)| (*pid, rows.as_ref().map(Vec::len)))
            .collect();
        let published = publish_catalog(ctx, &state.catalog, |catalog| {
            catalog.record(&running, listing.results)
        });
        changed |= published;
        for (pid, count) in counts {
            outcomes.insert(pid, (count, listing.elapsed));
            if let Some(app) = targets.iter().find(|app| app.pid == pid) {
                log_listing(
                    ctx,
                    plugin_id,
                    &state.streaks,
                    &state.catalog,
                    app,
                    ListingReport {
                        count,
                        elapsed: listing.elapsed,
                        published,
                    },
                );
            }
        }
    }
    let listed: Vec<String> = targets
        .iter()
        .map(|app| match outcomes.get(&app.pid) {
            Some((Some(count), elapsed)) => {
                format!(
                    "{}:ok:{count}:{}ms",
                    app.browser.source,
                    elapsed.as_millis()
                )
            }
            Some((None, elapsed)) => {
                format!("{}:failed:{}ms", app.browser.source, elapsed.as_millis())
            }
            None => format!("{}:failed", app.browser.source),
        })
        .collect();
    let successful_apps = outcomes
        .values()
        .filter(|(count, _)| count.is_some())
        .count();
    let summary = RefreshSummary::of(&lock(&state.catalog).merged(&running));
    let outcome = if successful_apps == 0 {
        "failed"
    } else if successful_apps < targets.len() {
        "partial"
    } else if summary.count == 0 {
        "empty"
    } else {
        "ok"
    };
    log_refresh(
        ctx,
        plugin_id,
        &state.log_state,
        RefreshReport {
            outcome,
            summary: &summary,
            listings: &listed.join(" "),
            started_at,
            changed,
        },
    );
    successful_apps > 0
}

/// Refresh every targeted AppleScript-driven browser concurrently.
pub async fn refresh_scripted_catalog(
    ctx: &Context,
    plugin_id: &str,
    dialect: &'static Dialect,
    state: &CatalogState,
    apps: Vec<RunningBrowser>,
    only_pids: Option<&BTreeSet<i32>>,
) -> bool {
    refresh_catalog(
        ctx,
        plugin_id,
        state,
        apps,
        only_pids,
        |ctx, targets, listings| {
            for app in targets {
                let ctx = ctx.clone();
                let (browser, pid) = (app.browser, app.pid);
                listings.spawn(timed(async move {
                    vec![(pid, list_scripted(&ctx, browser, dialect, pid).await)]
                }));
            }
        },
    )
    .await
}

pub async fn list_scripted(
    ctx: &Context,
    browser: &'static BrowserSpec,
    dialect: &'static Dialect,
    pid: i32,
) -> Option<Vec<Item>> {
    let listing = ctx
        .host()
        .ae(dialect.list_operation(browser.bundle_id, Some(LIST_TIMEOUT_MS)))
        .await
        .ok()?;
    let rows = applescript::parse_tab_list(&listing)
        .iter()
        .map(|tab| scripted_row(browser, pid, tab))
        .collect();
    Some(rows)
}

/// One scripted tab's row: every listed tab is its own row with a unique
/// slot-based `id` (`"{pid}:{window}:{tab}"`), its payload naming the slot it
/// was listed at.
pub fn scripted_row(browser: &BrowserSpec, pid: i32, tab: &ListedTab) -> Item {
    let payload = TabPayload {
        bundle_id: browser.bundle_id.to_string(),
        url: tab.url.clone(),
        title: tab.title.clone(),
        strip: None,
        slot: Some(tab.slot),
    };
    let id = format!("{pid}:{}:{}", tab.slot.window, tab.slot.tab);
    tab_item(
        id,
        browser,
        pid,
        &tab.title,
        &tab.url,
        tab.current,
        &payload,
    )
}

/// The route a scripted pick lands on and the operation selecting it: the tab
/// whose URL and title are both the listed ones (its title alone when it
/// exposes no URL), looked for at its listed slot first. `None` without
/// either.
pub fn scripted_pick(
    dialect: &Dialect,
    bundle_id: &str,
    pid: i32,
    tab: &TabPayload,
) -> Option<(TabRoute, HostAeParams)> {
    let route = TabRoute::new(pid, &tab.url, &tab.title)?;
    let identity = TabIdentity::listed(&tab.url, &tab.title);
    let operation = dialect.select_operation(bundle_id, identity, tab.slot, None);
    Some((route, operation))
}

/// Whether a select script printed `ok`.
pub fn confirmed(result: &Result<String, HostError>) -> bool {
    result
        .as_deref()
        .is_ok_and(|printed| printed.trim() == "ok")
}

/// A select script's reply: `performed` on the route only when the script
/// confirmed the tab (`ok`). Anything else (`missing`, a failed script) is
/// an error, so the host neither records a jump the user never made nor
/// falls back to another effect.
pub fn scripted_outcome(
    scheme: &str,
    route: TabRoute,
    result: &Result<String, HostError>,
) -> PerformOutcome {
    if confirmed(result) {
        performed(scheme, route.pid, Some(route))
    } else {
        PerformOutcome::fail("tab not found")
    }
}

pub fn log_unconfirmed(
    ctx: &Context,
    plugin_id: &str,
    what: &str,
    pid: i32,
    result: &Result<String, HostError>,
) {
    if !confirmed(result) {
        let area = format!("[{plugin_id}]");
        ctx.log(
            LogLevel::Warn,
            format!(
                "{area} {what} did not confirm pid={pid} ok={} missing={}",
                result.is_ok(),
                result
                    .as_deref()
                    .is_ok_and(|printed| printed.trim() == "missing")
            ),
        );
    }
}

/// Resolve a picked tab row for an AppleScript-driven browser plugin.
pub async fn resolve_scripted(
    ctx: &Context,
    plugin_id: &str,
    browsers: &'static [BrowserSpec],
    dialect: &Dialect,
    row: &Item,
) -> PerformOutcome {
    let Some(pid) = row.pid_value() else {
        return PerformOutcome::unhandled();
    };
    let Some((tab, browser)) = row
        .payload_as::<TabPayload>()
        .and_then(|tab| browser_for(browsers, &tab.bundle_id).map(|browser| (tab, browser)))
    else {
        let _ = ctx.host().activate(pid).await;
        return PerformOutcome::ok().target_pid(pid);
    };
    let Some((route, operation)) = scripted_pick(dialect, browser.bundle_id, pid, &tab) else {
        return PerformOutcome::fail("tab has neither a URL nor a title");
    };
    let _ = ctx.host().activate(pid).await;
    let result = ctx.host().ae(operation).await;
    log_unconfirmed(ctx, plugin_id, "tab-select", pid, &result);
    scripted_outcome(browser.scheme, route, &result)
}

/// Restore a `<scheme>://tab?...` route in the AppleScript-driven browser
/// process it names.
pub async fn restore_scripted_navigation(
    ctx: &Context,
    plugin_id: &str,
    scheme: &str,
    browsers: &'static [BrowserSpec],
    dialect: &Dialect,
    raw_url: &str,
) -> PerformOutcome {
    let Some(route) = TabRoute::parse(scheme, raw_url) else {
        return PerformOutcome::unhandled();
    };
    let Some(app) = running_browsers(browsers, &ctx.running_applications(), true)
        .into_iter()
        .find(|app| app.pid == route.pid)
    else {
        return PerformOutcome::fail("the route's browser is no longer running");
    };
    let operation = dialect.select_operation(
        app.browser.bundle_id,
        TabIdentity::route(&route.target),
        None,
        Some(ACTION_TIMEOUT_MS),
    );
    let result = ctx.host().ae(operation).await;
    log_unconfirmed(ctx, plugin_id, "restore", route.pid, &result);
    scripted_outcome(app.browser.scheme, route, &result)
}

/// Perform a manifest-declared tab command in a focused AppleScript-driven
/// browser: `tab select --index=N` and (for Safari) `tab move_next` /
/// `tab move_previous`. Anything else, and anything asked outside a known
/// browser, is `unhandled`, so the host sends the manifest's chord instead.
pub async fn perform_scripted_command(
    ctx: &Context,
    browsers: &'static [BrowserSpec],
    dialect: &Dialect,
    command: &CommandView<'_>,
) -> PerformOutcome {
    let Some(context) = command.context else {
        return PerformOutcome::unhandled();
    };
    let pid = context.pid;
    if pid <= 0 {
        return PerformOutcome::unhandled();
    }
    let Some(browser) = browser_for(browsers, &context.bundle_id) else {
        return PerformOutcome::unhandled();
    };
    let app = browser.bundle_id;
    let operation = match (command.command, command.subcommand) {
        ("tab", "select") => match command
            .integer("index")
            .and_then(|n| u32::try_from(n).ok())
            .filter(|n| *n > 0)
        {
            Some(index) => dialect.tab_select_operation(app, index, Some(ACTION_TIMEOUT_MS)),
            None => return PerformOutcome::unhandled(),
        },
        // Unhandled for Chromium: the host then sends the manifest's chord.
        ("tab", "move_next" | "move_previous") => match dialect.tab_move_operation(
            app,
            command.subcommand == "move_next",
            Some(ACTION_TIMEOUT_MS),
        ) {
            Some(operation) => operation,
            None => return PerformOutcome::unhandled(),
        },
        _ => return PerformOutcome::unhandled(),
    };
    let result = ctx.host().ae(operation).await;
    // The engine table gates this claim either way: an OK script is
    // `performed`, a non-OK is `failed` so the host doesn't fall back to a
    // ⌘<digit> keystroke that switches the wrong tab.
    if confirmed(&result) {
        PerformOutcome::ok().target_pid(pid)
    } else {
        PerformOutcome::fail(format!("{} did not confirm", command.name()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::applescript::{CHROMIUM, SAFARI};
    use crate::route::TabTarget;
    use flash_plugin::item_metadata::{CURRENT_LOCATION, NAVIGATION_URL};
    use flash_plugin::testing::TestHarness;
    use flash_plugin::{
        BinaryDecode, BinaryValue, Frame, HostAeReply, MethodTag, StatePatchPayload,
        StateSetPayload,
    };

    const CHROME: BrowserSpec = BrowserSpec {
        bundle_id: "com.google.Chrome",
        source: "chrome.tabs",
        scheme: "flash-chromium",
    };
    const BRAVE: BrowserSpec = BrowserSpec {
        bundle_id: "com.brave.Browser",
        source: "brave.tabs",
        scheme: "flash-chromium",
    };
    const FIREFOX_DEV: BrowserSpec = BrowserSpec {
        bundle_id: "org.mozilla.firefoxdeveloperedition",
        source: "firefox.tabs",
        scheme: "flash-firefox",
    };
    const FIREFOX: BrowserSpec = BrowserSpec {
        bundle_id: "org.mozilla.firefox",
        source: "firefox.tabs",
        scheme: "flash-firefox",
    };
    const TEST_BROWSERS: &[BrowserSpec] = &[CHROME, BRAVE, FIREFOX, FIREFOX_DEV];

    fn make_event(name: &str, payload: serde_json::Value) -> Event {
        Event::from_wire(name.to_owned(), BinaryValue::from_json_value(payload))
    }

    /// A browser's retitled or new windows (a tab switched, opened, closed
    /// or navigated retitles its window) refresh the catalog; its keystrokes
    /// and DOM churn do not, nor do other apps' changes.
    #[test]
    fn only_a_browsers_ax_changes_refresh_the_catalog() {
        let ax = |bundle_id: &str, notification: &str| {
            make_event(
                host_events::AX_CHANGED,
                serde_json::json!({
                    "bundle_id": bundle_id,
                    "pid": 42,
                    "notification": notification,
                }),
            )
        };
        let ax_changed = |bundle_id: &str| ax(bundle_id, ax_notifications::TITLE_CHANGED);
        assert!(ax_change_touches_browser(
            TEST_BROWSERS,
            &ax_changed("com.google.Chrome")
        ));
        assert!(ax_change_touches_browser(
            TEST_BROWSERS,
            &ax_changed("org.mozilla.firefox")
        ));
        assert!(!ax_change_touches_browser(
            TEST_BROWSERS,
            &ax_changed("com.apple.Terminal")
        ));
        for notification in constants::host_events::AX_NOTIFICATIONS {
            assert_eq!(
                ax_change_touches_browser(TEST_BROWSERS, &ax("com.google.Chrome", notification)),
                AX_REFRESH_NOTIFICATIONS.contains(notification),
                "{notification}"
            );
        }
        assert!(!ax_change_touches_browser(
            TEST_BROWSERS,
            &make_event(host_events::AX_CHANGED, serde_json::json!({}))
        ));
        assert!(!ax_change_touches_browser(
            TEST_BROWSERS,
            &make_event(
                host_events::FOCUS_CHANGED,
                serde_json::json!({"bundle_id": "com.google.Chrome"})
            )
        ));
    }

    #[test]
    fn running_editions_keep_host_order_and_skip_invalid_pids() {
        let app = |bundle_id: &str, pid, name: &str| RunningApplication {
            bundle_id: bundle_id.into(),
            pid,
            localized_name: name.into(),
        };
        let apps = [
            app("org.mozilla.firefoxdeveloperedition", 11, ""),
            app("com.apple.Finder", 12, "Finder"),
            app("com.google.Chrome", 13, "Chrome FR"),
            app("org.mozilla.firefox", 0, "Firefox"),
            // Another instance AppleScript would address by the same id.
            app("com.google.Chrome", 14, "Chrome FR"),
            // Firefox instances are read per pid.
            app("org.mozilla.firefoxdeveloperedition", 15, ""),
        ];

        let scripted = running_browsers(TEST_BROWSERS, &apps, true);
        assert_eq!(
            scripted
                .iter()
                .map(|app| (app.browser.bundle_id, app.pid))
                .collect::<Vec<_>>(),
            [
                ("org.mozilla.firefoxdeveloperedition", 11),
                ("com.google.Chrome", 13),
            ]
        );

        let per_pid = running_browsers(TEST_BROWSERS, &apps, false);
        assert_eq!(
            per_pid
                .iter()
                .map(|app| (app.browser.bundle_id, app.pid))
                .collect::<Vec<_>>(),
            [
                ("org.mozilla.firefoxdeveloperedition", 11),
                ("com.google.Chrome", 13),
                ("com.google.Chrome", 14),
                ("org.mozilla.firefoxdeveloperedition", 15),
            ]
        );
    }

    #[test]
    fn gmail_urls_gain_search_aliases_and_other_urls_do_not() {
        assert_eq!(
            url_aliases("https://mail.google.com/mail/u/0/"),
            Some("gmail gmail.com")
        );
        assert_eq!(url_aliases("https://example.com/"), None);
    }

    #[test]
    fn every_tab_row_carries_a_browser_route() {
        let payload = TabPayload {
            bundle_id: CHROME.bundle_id.into(),
            url: "https://example.com/page".into(),
            title: "Page".into(),
            strip: None,
            slot: None,
        };
        let row = tab_item(
            "42:1:1".into(),
            &CHROME,
            42,
            "Page",
            "https://example.com/page",
            true,
            &payload,
        );
        let route = TabRoute::parse("flash-chromium", row.meta(NAVIGATION_URL).unwrap()).unwrap();
        assert_eq!(route.pid, 42);
        assert_eq!(
            route.target,
            TabTarget::Url("https://example.com/page".into())
        );
        assert_eq!(row.meta("entity"), Some("location"));
        assert_eq!(row.meta(CURRENT_LOCATION), Some("1"));
        assert_eq!(row.payload_as::<TabPayload>().unwrap().strip, None);

        let untitled = tab_item(
            "7:0:1".into(),
            &FIREFOX,
            7,
            "Docs",
            "",
            false,
            &TabPayload::default(),
        );
        assert_eq!(untitled.source.as_deref(), Some("firefox.tabs"));
        assert_eq!(
            TabRoute::parse("flash-firefox", untitled.meta(NAVIGATION_URL).unwrap())
                .unwrap()
                .target,
            TabTarget::Title("Docs".into())
        );
    }

    #[test]
    fn a_scripted_pick_preserves_identity_as_data() {
        let payload = TabPayload {
            bundle_id: "com.apple.Safari".into(),
            url: "https://docs.example/".into(),
            title: "Docs".into(),
            strip: None,
            slot: Some(TabSlot { window: 1, tab: 2 }),
        };
        let (route, operation) = scripted_pick(&SAFARI, "com.apple.Safari", 7, &payload).unwrap();
        assert_eq!(route.target, TabTarget::Url(payload.url.clone()));
        assert_eq!(
            operation,
            HostAeParams::BrowserSelect {
                bundle_id: "com.apple.Safari".into(),
                url: Some(payload.url),
                title: Some("Docs".into()),
                window: Some(1),
                tab: Some(2),
                timeout_ms: None,
            }
        );
        assert!(scripted_pick(&SAFARI, "com.apple.Safari", 7, &TabPayload::default()).is_none());
    }

    #[test]
    fn a_scripted_selection_performs_only_when_the_script_confirms_the_tab() {
        let route = TabRoute::new(7, "", "Docs").unwrap();
        let confirmed = scripted_outcome("flash-safari", route.clone(), &Ok("ok\n".to_string()));
        let PerformOutcome::Ok(reply) = confirmed else {
            panic!("expected Ok outcome");
        };
        assert_eq!(reply.target_pid, Some(7));
        assert_eq!(
            reply.navigation_url.as_deref(),
            Some(route.to_url("flash-safari").as_str())
        );
        // `missing` or a failed script: an error, so the host neither
        // records the jump nor falls back.
        for result in [
            Ok("missing\n".to_string()),
            Err(HostError(String::new())),
            Err(HostError("ok\n".to_string())),
        ] {
            let response = scripted_outcome("flash-safari", route.clone(), &result);
            assert!(!response.is_ok(), "{result:?}");
            assert!(!response.is_unhandled(), "{result:?}");
        }
    }

    #[test]
    fn identical_scripted_tabs_stay_distinct_rows() {
        let listed = applescript::parse_tab_list(
            "1\t1\t0\thttps://mail.example/\tInbox\n\
             1\t2\t1\thttps://mail.example/\tInbox\n",
        );
        let rows: Vec<Item> = listed
            .iter()
            .map(|tab| scripted_row(&CHROME, 42, tab))
            .collect();
        assert_eq!(rows.len(), 2);
        assert_ne!(rows[0], rows[1]);
        assert_eq!(rows[0].id, "42:1:1");
        assert_eq!(rows[1].id, "42:1:2");
        assert_eq!(
            rows.iter()
                .map(|row| row.payload_as::<TabPayload>().unwrap().slot)
                .collect::<Vec<_>>(),
            [
                Some(TabSlot { window: 1, tab: 1 }),
                Some(TabSlot { window: 1, tab: 2 })
            ]
        );
        assert_eq!(
            rows.iter()
                .map(|row| row.meta(CURRENT_LOCATION))
                .collect::<Vec<_>>(),
            [None, Some("1")]
        );
        assert!(
            rows.iter()
                .all(|row| row.payload_as::<TabPayload>().unwrap().title == "Inbox")
        );
    }

    fn row(source: &str, pid: i32, title: &str) -> Item {
        ItemBuilder::new(format!("{pid}:{title}"), title)
            .source(source)
            .pid(pid)
            .build()
    }

    fn titles(rows: &[Item]) -> Vec<&str> {
        rows.iter().map(|row| row.title.as_str()).collect()
    }

    /// The publishes as `(source, titles)`, in the order they go out.
    fn published(publishes: &[SourceRows]) -> Vec<(&str, Vec<&str>)> {
        publishes
            .iter()
            .map(|(source, rows)| (source.as_str(), titles(rows)))
            .collect()
    }

    #[test]
    fn tab_rows_are_capped_so_the_merged_catalog_stays_inside_the_host_quota() {
        let tabs: Vec<Item> = (0..TAB_ROWS_LIMIT + 5)
            .map(|index| row("chrome.tabs", 1, &format!("T{index}")))
            .collect();
        let mut catalog = TabCatalog::default();
        let publishes = catalog.record(&[1], vec![(1, Some(tabs.clone()))]);
        assert_eq!(publishes.len(), 1);
        assert_eq!(publishes[0].0, "chrome.tabs");
        assert_eq!(publishes[0].1, tabs[..TAB_ROWS_LIMIT]);
    }

    /// A tab change publishes the one source it touched — a few rows — and
    /// never another browser's tabs.
    #[test]
    fn each_listing_publishes_its_own_source_alone() {
        let (chrome, brave, canary) = (1, 2, 3);
        let running = [chrome, brave, canary];
        let mut catalog = TabCatalog::default();
        let publishes = catalog.record(
            &running,
            vec![(brave, Some(vec![row("brave.tabs", brave, "B1")]))],
        );
        assert_eq!(published(&publishes), [("brave.tabs", vec!["B1"])]);
        let publishes = catalog.record(
            &running,
            vec![(chrome, Some(vec![row("chrome.tabs", chrome, "C1")]))],
        );
        assert_eq!(published(&publishes), [("chrome.tabs", vec!["C1"])]);
        let publishes = catalog.record(
            &running,
            vec![(
                brave,
                Some(vec![
                    row("brave.tabs", brave, "B1"),
                    row("brave.tabs", brave, "B2"),
                ]),
            )],
        );
        assert_eq!(published(&publishes), [("brave.tabs", vec!["B1", "B2"])]);
        // Editions sharing a source merge in running order, not completion order.
        let publishes = catalog.record(
            &running,
            vec![(canary, Some(vec![row("chrome.tabs", canary, "K1")]))],
        );
        assert_eq!(published(&publishes), [("chrome.tabs", vec!["C1", "K1"])]);
    }

    #[test]
    fn a_failed_listing_keeps_its_previous_rows_and_publishes_nothing() {
        let (chrome, brave) = (1, 2);
        let running = [chrome, brave];
        let mut catalog = TabCatalog::default();
        catalog.record(
            &running,
            vec![
                (chrome, Some(vec![row("chrome.tabs", chrome, "C1")])),
                (brave, Some(vec![row("brave.tabs", brave, "B1")])),
            ],
        );
        assert!(catalog.record(&running, vec![(chrome, None)]).is_empty());
        assert_eq!(catalog.kept_rows(chrome), 1);
        let publishes = catalog.record(
            &running,
            vec![(brave, Some(vec![row("brave.tabs", brave, "B2")]))],
        );
        assert_eq!(published(&publishes), [("brave.tabs", vec!["B2"])]);
        let publishes = catalog.record(&running, vec![(chrome, Some(Vec::new()))]);
        assert_eq!(published(&publishes), [("chrome.tabs", vec![])]);
        let mut fresh = TabCatalog::default();
        assert!(
            fresh
                .record(&running, vec![(chrome, None), (brave, None)])
                .is_empty()
        );
    }

    #[test]
    fn identical_row_sets_are_not_republished() {
        let (chrome, brave) = (1, 2);
        let running = [chrome, brave];
        let mut catalog = TabCatalog::default();
        let chrome_rows = vec![row("chrome.tabs", chrome, "C1")];
        assert!(
            !catalog
                .record(&running, vec![(chrome, Some(chrome_rows.clone()))])
                .is_empty()
        );
        assert!(
            catalog
                .record(&running, vec![(chrome, Some(chrome_rows))])
                .is_empty()
        );
        assert!(
            catalog
                .record(&running, vec![(brave, Some(Vec::new()))])
                .is_empty()
        );
        assert_eq!(published(&catalog.clear()), [("chrome.tabs", vec![])]);
        assert!(
            catalog.clear().is_empty(),
            "an emptied source publishes once"
        );
    }

    #[test]
    fn browsers_that_quit_empty_their_source() {
        let (chrome, brave) = (1, 2);
        let mut catalog = TabCatalog::default();
        catalog.record(
            &[chrome, brave],
            vec![
                (chrome, Some(vec![row("chrome.tabs", chrome, "C1")])),
                (brave, Some(vec![row("brave.tabs", brave, "B1")])),
            ],
        );
        catalog.retain_running(&[brave]);
        assert_eq!(catalog.kept_rows(chrome), 0);
        let publishes = catalog.record(
            &[brave],
            vec![(brave, Some(vec![row("brave.tabs", brave, "B1")]))],
        );
        assert_eq!(published(&publishes), [("chrome.tabs", vec![])]);
    }

    #[test]
    fn a_failing_browser_warns_once_per_streak() {
        let mut streaks = ListingStreaks::default();
        assert_eq!(streaks.observe(1, true), ListingHealth::Healthy);
        assert_eq!(streaks.observe(1, false), ListingHealth::FailureStarted);
        assert_eq!(
            streaks.observe(1, false),
            ListingHealth::StillFailing { failures: 2 }
        );
        assert_eq!(streaks.observe(2, false), ListingHealth::FailureStarted);
        assert_eq!(
            streaks.observe(1, true),
            ListingHealth::Recovered { failures: 2 }
        );
        assert_eq!(streaks.observe(1, false), ListingHealth::FailureStarted);
        streaks.retain_running(&[1]);
        assert_eq!(streaks.observe(2, false), ListingHealth::FailureStarted);
    }

    #[test]
    fn refresh_cycles_warn_only_when_slow_and_then_once_per_interval() {
        let mut state = RefreshLogState::default();
        let start = Instant::now();
        assert_eq!(state.level("ok", false, true, start), Some(LogLevel::Info));
        assert_eq!(state.level("ok", false, false, start), None);
        assert_eq!(state.level("ok", false, true, start), Some(LogLevel::Debug));
        assert_eq!(
            state.level("partial", false, true, start),
            Some(LogLevel::Info)
        );
        assert_eq!(
            state.level("partial", false, true, start),
            Some(LogLevel::Debug)
        );
        assert_eq!(
            state.level("partial", true, false, start),
            Some(LogLevel::Warn)
        );
        let later = start + Duration::from_secs(10);
        assert_eq!(
            state.level("partial", true, true, later),
            Some(LogLevel::Debug)
        );
        assert_eq!(
            state.level("partial", false, false, later),
            Some(LogLevel::Info)
        );
        assert_eq!(
            state.level("partial", true, false, start + REPEAT_WARNING_INTERVAL),
            Some(LogLevel::Warn)
        );
    }

    #[tokio::test]
    async fn ax_refresh_queries_only_the_targeted_browser_pid_and_emits_delta_patches() {
        let mut harness = TestHarness::new("chromium");
        let ctx = harness.context();
        let state = std::sync::Arc::new(CatalogState::default());
        let apps = || {
            vec![
                RunningBrowser {
                    browser: &CHROME,
                    pid: 101,
                },
                RunningBrowser {
                    browser: &BRAVE,
                    pid: 202,
                },
            ]
        };

        // Full refresh queries both running browsers and emits initial state.set for both.
        let full_task = {
            let ctx = ctx.clone();
            let state = std::sync::Arc::clone(&state);
            let apps = apps();
            tokio::spawn(async move {
                refresh_scripted_catalog(&ctx, "chromium", &CHROMIUM, &state, apps, None).await
            })
        };
        let mut queried = Vec::new();
        for _ in 0..2 {
            let (id, method, params) = harness.next_host_call().await.expect("host.ae");
            assert_eq!(method, MethodTag::HostAe);
            let bundle = match HostAeParams::decode_binary(&params).unwrap() {
                HostAeParams::BrowserTabs { bundle_id, .. } => bundle_id,
                other => panic!("unexpected ae params: {other:?}"),
            };
            let listing = if bundle == "com.google.Chrome" {
                "1\t1\t1\thttps://chrome.example/\tChrome 1\n\
                 1\t2\t0\thttps://chrome.example/stay\tUnchanged\n"
            } else {
                "1\t1\t1\thttps://brave.example/\tBrave 1\n"
            };
            queried.push(bundle);
            harness.reply_host_ok(
                id,
                &HostAeReply {
                    result: listing.to_owned(),
                },
            );
        }
        assert!(full_task.await.unwrap());
        queried.sort();
        assert_eq!(queried, ["com.brave.Browser", "com.google.Chrome"]);
        let initial_frames = harness.drain();
        let initial_sets: Vec<_> = initial_frames
            .iter()
            .filter(|f| matches!(f, Frame::StateSet(StateSetPayload::Catalog { .. })))
            .collect();
        assert_eq!(initial_sets.len(), 2);

        // Targeted AX refresh for Chrome's pid must query ONLY Chrome, leave
        // Brave's cached rows intact, and emit a minimal state.patch containing
        // ONLY the modified Chrome tab (skipping the unchanged tab "101:1:2").
        let targeted_task = {
            let ctx = ctx.clone();
            let state = std::sync::Arc::clone(&state);
            let apps = apps();
            let pids = BTreeSet::from([101]);
            tokio::spawn(async move {
                refresh_scripted_catalog(&ctx, "chromium", &CHROMIUM, &state, apps, Some(&pids))
                    .await
            })
        };
        let (id, method, params) = harness.next_host_call().await.expect("chrome host.ae");
        assert_eq!(method, MethodTag::HostAe);
        let targeted_bundle = match HostAeParams::decode_binary(&params).unwrap() {
            HostAeParams::BrowserTabs { bundle_id, .. } => bundle_id,
            other => panic!("unexpected ae params: {other:?}"),
        };
        assert_eq!(targeted_bundle, "com.google.Chrome");
        harness.reply_host_ok(
            id,
            &HostAeReply {
                result: "1\t1\t1\thttps://chrome.example/next\tChrome 2\n\
                         1\t2\t0\thttps://chrome.example/stay\tUnchanged\n"
                    .to_owned(),
            },
        );
        assert!(targeted_task.await.unwrap());
        let patch_frames = harness.drain();
        let patches: Vec<_> = patch_frames
            .into_iter()
            .filter_map(|frame| match frame {
                Frame::StatePatch(StatePatchPayload {
                    source,
                    upsert,
                    remove,
                }) => Some((format!("catalog:{source}"), upsert, remove)),
                _ => None,
            })
            .collect();
        assert_eq!(patches.len(), 1, "expected a single delta state.patch");
        assert_eq!(patches[0].0, "catalog:chrome.tabs");
        assert_eq!(titles(&patches[0].1), ["Chrome 2"]);
        assert_eq!(patches[0].1[0].id, "101:1:1");
        assert!(patches[0].2.is_empty());
        assert_eq!(
            lock(&state.catalog).kept_rows(202),
            1,
            "brave rows preserved"
        );

        // Targeted AX refresh for a pid that is no longer running issues zero
        // host calls and keeps untouched browsers intact.
        assert!(
            refresh_scripted_catalog(
                &ctx,
                "chromium",
                &CHROMIUM,
                &state,
                apps(),
                Some(&BTreeSet::from([999]))
            )
            .await
        );
        let frames = harness.drain();
        assert!(
            !frames
                .iter()
                .any(|frame| matches!(frame, Frame::Call { .. })),
            "no host call for absent pid: {frames:?}"
        );
        assert!(
            !frames.iter().any(|frame| matches!(
                frame,
                Frame::StateSet(StateSetPayload::Catalog { .. }) | Frame::StatePatch(_)
            )),
            "no publish for absent pid: {frames:?}"
        );
        assert_eq!(lock(&state.catalog).kept_rows(101), 2);
        assert_eq!(lock(&state.catalog).kept_rows(202), 1);
    }

    #[test]
    fn ax_title_changes_and_window_creation_use_distinct_settle_windows() {
        static TEST_SCHEDULER: BrowserScheduler = BrowserScheduler::new();
        let title_burst = TEST_SCHEDULER
            .ax_burst_for(Some(ax_notifications::TITLE_CHANGED))
            .unwrap();
        let window_burst = TEST_SCHEDULER
            .ax_burst_for(Some(ax_notifications::WINDOW_CREATED))
            .unwrap();
        assert!(!std::ptr::eq(title_burst, window_burst));
        assert!(
            TEST_SCHEDULER
                .ax_burst_for(Some(ax_notifications::VALUE_CHANGED))
                .is_none()
        );
        assert!(TEST_SCHEDULER.ax_burst_for(None).is_none());
        assert!(AX_TITLE_SETTLE > AX_WINDOW_SETTLE);
        assert_eq!(AX_TITLE_SETTLE, Duration::from_millis(3_000));
        assert_eq!(AX_TITLE_MAX_WAIT, Duration::from_secs(15));
        assert_eq!(AX_WINDOW_SETTLE, Duration::from_millis(300));
        assert_eq!(AX_WINDOW_MAX_WAIT, Duration::from_secs(10));

        let mut harness = TestHarness::new("chromium");
        TEST_SCHEDULER.schedule_ax_refresh(
            &harness.context(),
            0,
            Some(ax_notifications::TITLE_CHANGED),
            |_, _| async {},
        );
        assert!(harness.drain_timers().is_empty());
    }

    #[test]
    fn item_hash_tracks_every_published_field_and_row_order() {
        let base_item = || {
            ItemBuilder::new("1:1:1", "Inbox")
                .source("chrome.tabs")
                .url("https://mail.example/")
                .metadata("a", "1")
                .metadata("b", "2")
        };
        let mut a = base_item().build();
        let b = ItemBuilder::new("1:1:1", "Inbox")
            .source("chrome.tabs")
            .url("https://mail.example/")
            .metadata("b", "2")
            .metadata("a", "1")
            .build();
        assert_eq!(
            hash_items(&[a.clone()]),
            hash_items(&[b]),
            "metadata map insertion order does not perturb the hash"
        );

        let base = hash_items(&[a.clone()]);
        assert_ne!(
            base,
            hash_items(&[base_item().source("safari.tabs").build()]),
            "source"
        );
        assert_ne!(
            base,
            hash_items(&[base_item().metadata(CURRENT_LOCATION, "1").build()]),
            "metadata change"
        );
        assert_ne!(
            base,
            hash_items(&[base_item().url("https://other.example/").build()]),
            "url change"
        );
        assert_ne!(
            base,
            hash_items(&[base_item().copy_text("Inbox").build()]),
            "copy effect"
        );
        assert_ne!(
            base,
            hash_items(&[base_item().insert_text("Inbox").build()]),
            "insert effect"
        );
        assert_ne!(
            base,
            hash_items(&[base_item().open_url_effect("https://mail.example/").build()]),
            "open effect"
        );
        assert_ne!(
            base,
            hash_items(&[base_item().confirm("Open inbox?").build()]),
            "confirm prompt"
        );
        a.title = "Sent".to_string();
        assert_ne!(base, hash_items(&[a]), "title change");

        let first = row("chrome.tabs", 1, "First");
        let second = row("chrome.tabs", 1, "Second");
        assert_ne!(
            hash_items(&[first.clone(), second.clone()]),
            hash_items(&[second, first]),
            "row order matters"
        );
    }

    #[test]
    fn hash_backed_tab_catalog_republishes_on_metadata_change_and_after_empty() {
        let mut catalog = TabCatalog::default();
        let tab = row("chrome.tabs", 1, "Tab");
        assert_eq!(
            published(&catalog.record(&[1], vec![(1, Some(vec![tab.clone()]))])),
            [("chrome.tabs", vec!["Tab"])]
        );
        // Same title/url, flipped current_location metadata -> hash changes -> publishes.
        let mut active = tab.clone();
        active
            .metadata
            .get_or_insert_with(Default::default)
            .insert(CURRENT_LOCATION.to_owned(), "1".to_owned());
        assert_eq!(
            published(&catalog.record(&[1], vec![(1, Some(vec![active.clone()]))])),
            [("chrome.tabs", vec!["Tab"])]
        );
        assert!(
            catalog
                .record(&[1], vec![(1, Some(vec![active]))])
                .is_empty()
        );
        // Emptying removes the stored hash so a subsequent tab republishes.
        assert_eq!(
            published(&catalog.record(&[1], vec![(1, Some(Vec::new()))])),
            [("chrome.tabs", vec![])]
        );
        assert!(catalog.record(&[1], vec![(1, Some(Vec::new()))]).is_empty());
        assert_eq!(
            published(&catalog.record(&[1], vec![(1, Some(vec![tab]))])),
            [("chrome.tabs", vec!["Tab"])]
        );
    }
}
