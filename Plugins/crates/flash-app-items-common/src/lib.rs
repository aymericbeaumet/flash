//! Shared zero-unsafe Apple Notes, Reminders, and Contacts plugin engine backed
//! by `host.app_items` and `host.open`.

use std::collections::HashSet;
use std::sync::Arc;
use std::time::{Duration, Instant};

use flash_plugin::{
    CallCtx, Context, Event, HostAppItemRow, Item, ItemBuilder, ItemsQueryParams, PerformOutcome,
    PerformParams, Plugin, host_events,
};
use tokio::sync::{Mutex, Notify};

const SEARCH_WAIT_MS: u64 = 700;
const LOADED_SEARCH_WAIT_MS: u64 = 200;
const REFRESH_WAIT_MS: u64 = 8_000;
const REQUEST_ACCESS_TIMEOUT: Duration = Duration::from_secs(60);
const LIST_TIMEOUT: Duration = Duration::from_secs(30);
const SESSION_STALE_SECS: u64 = 60;

#[derive(Clone, Copy)]
pub struct AppItemSpec {
    pub id: &'static str,
    pub kind: &'static str,
    pub source: &'static str,
    pub command: &'static str,
    pub bundle_id: &'static str,
    pub row_kind: &'static str,
    pub default_subtitle: &'static str,
    pub requires_running_app: bool,
    pub sort_reminders: bool,
    pub include_aliases: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum RefreshOutcome {
    Listed(usize),
    Denied,
    Kept,
    Failed(String),
}

#[derive(Default)]
struct InnerState {
    rows: Vec<Item>,
    loaded: bool,
    last_list_at: Option<Instant>,
    asked_once: bool,
    asking: bool,
    known_access: Option<String>,
    focused_bundle_id: String,
    generation: u64,
    in_flight: bool,
    last_outcome: Option<RefreshOutcome>,
    active_searches: usize,
}

pub struct AppItemsPlugin {
    spec: AppItemSpec,
    state: Arc<Mutex<InnerState>>,
    notify: Arc<Notify>,
    prompt_notify: Arc<Notify>,
}

impl AppItemsPlugin {
    pub fn new(spec: AppItemSpec) -> Self {
        Self {
            spec,
            state: Arc::new(Mutex::new(InnerState::default())),
            notify: Arc::new(Notify::new()),
            prompt_notify: Arc::new(Notify::new()),
        }
    }

    fn is_app_running(&self, ctx: &Context) -> bool {
        if !self.spec.requires_running_app {
            return true;
        }
        ctx.running_applications()
            .iter()
            .any(|app| app.bundle_id == self.spec.bundle_id)
    }

    async fn spawn_refresh(&self, ctx: Context, may_prompt: bool, force: bool) {
        {
            let mut guard = self.state.lock().await;
            if guard.in_flight {
                return;
            }
            if !force && self.spec.requires_running_app && !self.is_app_running(&ctx) {
                if !guard.rows.is_empty() || guard.loaded {
                    guard.rows.clear();
                    guard.loaded = false;
                    guard.generation = guard.generation.wrapping_add(1);
                    let notify_host = guard.active_searches == 0;
                    drop(guard);
                    if notify_host {
                        ctx.notify_live_source_changed(self.spec.source);
                    }
                }
                return;
            }
            guard.in_flight = true;
            guard.last_outcome = None;
        }

        let spec = self.spec;
        let state = Arc::clone(&self.state);
        let notify = Arc::clone(&self.notify);
        let prompt_notify = Arc::clone(&self.prompt_notify);

        tokio::spawn(async move {
            let gen_start = { state.lock().await.generation };
            let outcome =
                run_refresh_cycle(&ctx, spec, &state, &prompt_notify, may_prompt, gen_start).await;
            {
                let mut guard = state.lock().await;
                guard.in_flight = false;
                guard.asking = false;
                guard.last_outcome = Some(outcome);
            }
            notify.notify_waiters();
        });
    }

    async fn wait_for_cycle(
        &self,
        timeout: Duration,
        stop_on_prompt: bool,
    ) -> Option<RefreshOutcome> {
        let deadline = tokio::time::Instant::now() + timeout;
        loop {
            let notified = self.notify.notified();
            let prompted = self.prompt_notify.notified();
            {
                let guard = self.state.lock().await;
                if !guard.in_flight {
                    return guard.last_outcome.clone();
                }
                if stop_on_prompt && guard.asking {
                    return None;
                }
            }
            if stop_on_prompt {
                tokio::select! {
                    res = tokio::time::timeout_at(deadline, notified) => {
                        if res.is_err() {
                            return None;
                        }
                    }
                    _ = prompted => {
                        return None;
                    }
                }
            } else if tokio::time::timeout_at(deadline, notified).await.is_err() {
                return None;
            }
        }
    }
}

async fn run_refresh_cycle(
    ctx: &Context,
    spec: AppItemSpec,
    state: &Mutex<InnerState>,
    prompt_notify: &Notify,
    may_prompt: bool,
    gen_start: u64,
) -> RefreshOutcome {
    if spec.requires_running_app
        && !ctx
            .running_applications()
            .iter()
            .any(|app| app.bundle_id == spec.bundle_id)
    {
        let mut guard = state.lock().await;
        if guard.generation == gen_start {
            let had = !guard.rows.is_empty();
            guard.rows.clear();
            guard.loaded = false;
            if had && guard.active_searches == 0 {
                drop(guard);
                ctx.notify_live_source_changed(spec.source);
            }
        }
        return RefreshOutcome::Kept;
    }

    // Fast path: attempt list directly; host returns access status cleanly if not granted.
    let list_reply = match ctx.host().app_items_list(spec.kind, LIST_TIMEOUT).await {
        Ok(reply) => reply,
        Err(error) => {
            let area = format!("[{}]", spec.id);
            ctx.warn(format!("{area} list failed: {}", error.0));
            return RefreshOutcome::Failed(error.0);
        }
    };

    if list_reply.access == "granted" {
        let raw_items = list_reply.items.unwrap_or_default();
        return commit_listed_items(ctx, spec, state, gen_start, raw_items).await;
    }

    if list_reply.access == "denied" {
        let mut guard = state.lock().await;
        guard.known_access = Some("denied".to_owned());
        if guard.generation == gen_start {
            let had = !guard.rows.is_empty();
            guard.rows.clear();
            guard.loaded = false;
            if had && guard.active_searches == 0 {
                drop(guard);
                ctx.notify_live_source_changed(spec.source);
            }
        }
        return RefreshOutcome::Denied;
    }

    // Undetermined access.
    let should_ask = {
        let mut guard = state.lock().await;
        guard.known_access = Some("undetermined".to_owned());
        if may_prompt && !guard.asked_once {
            guard.asked_once = true;
            true
        } else {
            false
        }
    };

    if !should_ask {
        return RefreshOutcome::Kept;
    }

    let pending_access = match ctx
        .host()
        .start_app_items_request_access(spec.kind, REQUEST_ACCESS_TIMEOUT)
        .await
    {
        Ok(fut) => {
            state.lock().await.asking = true;
            prompt_notify.notify_waiters();
            fut
        }
        Err(error) => {
            let area = format!("[{}]", spec.id);
            ctx.warn(format!("{area} request_access failed: {}", error.0));
            return RefreshOutcome::Kept;
        }
    };

    let access_reply = match pending_access.await {
        Ok(reply) => {
            state.lock().await.asking = false;
            reply
        }
        Err(error) => {
            state.lock().await.asking = false;
            let area = format!("[{}]", spec.id);
            ctx.warn(format!("{area} request_access failed: {}", error.0));
            return RefreshOutcome::Kept;
        }
    };

    match access_reply.access.as_str() {
        "granted" => match ctx.host().app_items_list(spec.kind, LIST_TIMEOUT).await {
            Ok(reply) if reply.access == "granted" => {
                commit_listed_items(ctx, spec, state, gen_start, reply.items.unwrap_or_default())
                    .await
            }
            Ok(reply) if reply.access == "denied" => {
                state.lock().await.known_access = Some("denied".to_owned());
                RefreshOutcome::Denied
            }
            Ok(_) => RefreshOutcome::Kept,
            Err(error) => RefreshOutcome::Failed(error.0),
        },
        "denied" => {
            let mut guard = state.lock().await;
            guard.known_access = Some("denied".to_owned());
            if guard.generation == gen_start {
                let had = !guard.rows.is_empty();
                guard.rows.clear();
                guard.loaded = false;
                if had && guard.active_searches == 0 {
                    drop(guard);
                    ctx.notify_live_source_changed(spec.source);
                }
            }
            RefreshOutcome::Denied
        }
        _ => RefreshOutcome::Kept,
    }
}

async fn commit_listed_items(
    ctx: &Context,
    spec: AppItemSpec,
    state: &Mutex<InnerState>,
    gen_start: u64,
    raw_items: Vec<HostAppItemRow>,
) -> RefreshOutcome {
    let next_rows = build_items(spec, raw_items);
    let count = next_rows.len();
    let mut guard = state.lock().await;
    guard.known_access = Some("granted".to_owned());
    if guard.generation != gen_start {
        return RefreshOutcome::Kept;
    }
    let changed = guard.rows != next_rows || !guard.loaded;
    guard.rows = next_rows;
    guard.loaded = true;
    guard.last_list_at = Some(Instant::now());
    let notify_host = changed && guard.active_searches == 0;
    drop(guard);
    if notify_host {
        ctx.notify_live_source_changed(spec.source);
    }
    RefreshOutcome::Listed(count)
}

pub fn build_items(spec: AppItemSpec, mut items: Vec<HostAppItemRow>) -> Vec<Item> {
    if spec.sort_reminders {
        let mut indexed: Vec<(usize, HostAppItemRow)> = items.into_iter().enumerate().collect();
        indexed.sort_by(|(idx_a, a), (idx_b, b)| {
            let la = a.list_index.unwrap_or(i32::MAX);
            let lb = b.list_index.unwrap_or(i32::MAX);
            la.cmp(&lb)
                .then_with(|| {
                    let ca = a.created_unix.unwrap_or(f64::INFINITY);
                    let cb = b.created_unix.unwrap_or(f64::INFINITY);
                    ca.total_cmp(&cb)
                })
                .then_with(|| idx_a.cmp(idx_b))
        });
        items = indexed.into_iter().map(|(_, item)| item).collect();
    }

    let mut seen_ids = HashSet::with_capacity(items.len());
    let mut out = Vec::with_capacity(items.len());
    for row in items {
        let id = row.id.trim();
        let title = row.title.trim();
        if id.is_empty() || title.is_empty() || !seen_ids.insert(id.to_owned()) {
            continue;
        }
        let subtitle = if spec.sort_reminders {
            match row.list.as_deref().map(str::trim).filter(|l| !l.is_empty()) {
                Some(list) => format!("Reminder — {list}"),
                None => spec.default_subtitle.to_owned(),
            }
        } else {
            spec.default_subtitle.to_owned()
        };

        let mut builder = ItemBuilder::new(format!("{}:{id}", spec.id), title)
            .source(spec.source)
            .kind(spec.row_kind)
            .subtitle(subtitle)
            .bundle_id(spec.bundle_id)
            .payload(id)
            .finishes_command(true);

        if spec.include_aliases {
            let collapsed: Vec<&str> = row.search_aliases.split_whitespace().collect();
            if !collapsed.is_empty() {
                builder = builder.aliases(collapsed);
            }
        }
        out.push(builder.build());
    }
    out
}

impl Plugin for AppItemsPlugin {
    fn id(&self) -> &'static str {
        self.spec.id
    }

    async fn on_event(&self, ctx: Context, event: Event) {
        match event.name.as_str() {
            host_events::APPS_TERMINATED => {
                if self.spec.requires_running_app && !self.is_app_running(&ctx) {
                    let mut guard = self.state.lock().await;
                    let had = !guard.rows.is_empty();
                    guard.rows.clear();
                    guard.loaded = false;
                    guard.generation = guard.generation.wrapping_add(1);
                    let notify_host = had && guard.active_searches == 0;
                    drop(guard);
                    if notify_host {
                        ctx.notify_live_source_changed(self.spec.source);
                    }
                }
            }
            host_events::APPS_LAUNCHED => {
                if event.bundle_id.as_deref() == Some(self.spec.bundle_id) {
                    let should_relist = {
                        let guard = self.state.lock().await;
                        guard.loaded || guard.known_access.as_deref() == Some("granted")
                    };
                    if should_relist {
                        self.spawn_refresh(ctx, false, false).await;
                    }
                }
            }
            host_events::FOCUS_CHANGED => {
                let current = event.bundle_id.unwrap_or_default();
                let should_relist = {
                    let mut guard = self.state.lock().await;
                    let previous = std::mem::replace(&mut guard.focused_bundle_id, current.clone());
                    guard.loaded && previous == self.spec.bundle_id && current != previous
                };
                if should_relist {
                    self.spawn_refresh(ctx, false, false).await;
                }
            }
            host_events::SESSION_OPENED => {
                let should_relist = {
                    let guard = self.state.lock().await;
                    guard.loaded
                        && (guard.focused_bundle_id == self.spec.bundle_id
                            || guard
                                .last_list_at
                                .map(|at| at.elapsed() >= Duration::from_secs(SESSION_STALE_SECS))
                                .unwrap_or(true))
                };
                if should_relist {
                    self.spawn_refresh(ctx, false, false).await;
                }
            }
            _ => {}
        }
    }

    async fn query(&self, call: CallCtx, params: ItemsQueryParams) -> Result<Vec<Item>, String> {
        if params.source.as_deref() != Some(self.spec.source) {
            return Ok(Vec::new());
        }
        let ctx = call.ctx();
        let scoped = params.scoped.unwrap_or(false);

        if self.spec.requires_running_app && !self.is_app_running(ctx) {
            let mut guard = self.state.lock().await;
            guard.rows.clear();
            guard.loaded = false;
            return Ok(Vec::new());
        }

        // Fast path for bare flashlight pulls: return cached rows immediately
        // without blocking on any background event relist.
        {
            let guard = self.state.lock().await;
            if guard.loaded && !scoped {
                return Ok(guard.rows.clone());
            }
            if guard.loaded && !guard.in_flight {
                return Ok(guard.rows.clone());
            }
        }

        {
            let mut guard = self.state.lock().await;
            guard.active_searches += 1;
        }

        let was_loaded = { self.state.lock().await.loaded };
        if !was_loaded {
            self.spawn_refresh(ctx.clone(), scoped, false).await;
        }

        let wait_ms = if was_loaded {
            LOADED_SEARCH_WAIT_MS
        } else {
            SEARCH_WAIT_MS
        };
        let _ = self
            .wait_for_cycle(Duration::from_millis(wait_ms), true)
            .await;

        let rows = {
            let mut guard = self.state.lock().await;
            guard.active_searches = guard.active_searches.saturating_sub(1);
            guard.rows.clone()
        };
        Ok(rows)
    }

    async fn perform(&self, call: CallCtx, req: PerformParams) -> PerformOutcome {
        let ctx = call.ctx();
        match req {
            PerformParams::Command {
                command,
                subcommand,
                ..
            } => {
                if command != self.spec.command {
                    return PerformOutcome::fail(format!(
                        "unknown command: {command} {subcommand}"
                    ));
                }
                match subcommand.as_str() {
                    "open" => match ctx.host().open_app(self.spec.bundle_id).await {
                        Ok(_) => PerformOutcome::ok(),
                        Err(_) => PerformOutcome::fail(format!("{command} {subcommand} failed")),
                    },
                    "refresh" => {
                        self.spawn_refresh(ctx.clone(), true, true).await;
                        match self
                            .wait_for_cycle(Duration::from_millis(REFRESH_WAIT_MS), false)
                            .await
                        {
                            Some(RefreshOutcome::Listed(_)) => {
                                PerformOutcome::ok().message(format!("{command} refreshed"))
                            }
                            Some(RefreshOutcome::Denied) | Some(RefreshOutcome::Kept) => {
                                PerformOutcome::ok()
                            }
                            Some(RefreshOutcome::Failed(_)) => {
                                PerformOutcome::fail(format!("{command} {subcommand} failed"))
                            }
                            None => PerformOutcome::ok()
                                .message(format!("{command} {subcommand} is still running")),
                        }
                    }
                    _ => PerformOutcome::fail(format!("unknown command: {command} {subcommand}")),
                }
            }
            PerformParams::Resolve { item, .. } => {
                let Some(id) = item
                    .metadata
                    .as_ref()
                    .and_then(|m| m.get("payload"))
                    .map(String::as_str)
                    .filter(|s| !s.is_empty())
                else {
                    return PerformOutcome::fail("row carries no item");
                };
                match ctx.host().app_items_show(self.spec.kind, id).await {
                    Ok(()) => PerformOutcome::ok(),
                    Err(_) => PerformOutcome::fail("the item could not be shown"),
                }
            }
            PerformParams::Navigate { .. } | PerformParams::RowAction { .. } => {
                PerformOutcome::unhandled()
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sorts_reminders_by_list_index_and_created_time_and_dedups_ids() {
        let spec = AppItemSpec {
            id: "reminders",
            kind: "reminders",
            source: "reminders.tasks",
            command: "reminders",
            bundle_id: "com.apple.reminders",
            row_kind: "reminder",
            default_subtitle: "Reminder",
            requires_running_app: true,
            sort_reminders: true,
            include_aliases: false,
        };
        let items = vec![
            HostAppItemRow {
                id: "b".into(),
                title: "Second".into(),
                list: Some("Work".into()),
                list_index: Some(1),
                created_unix: Some(200.0),
                search_aliases: String::new(),
            },
            HostAppItemRow {
                id: "a".into(),
                title: "First".into(),
                list: Some("Personal".into()),
                list_index: Some(0),
                created_unix: Some(100.0),
                search_aliases: String::new(),
            },
            HostAppItemRow {
                id: "a".into(),
                title: "Duplicate".into(),
                list: Some("Personal".into()),
                list_index: Some(0),
                created_unix: Some(300.0),
                search_aliases: String::new(),
            },
        ];
        let built = build_items(spec, items);
        assert_eq!(built.len(), 2);
        assert_eq!(built[0].title, "First");
        assert_eq!(built[0].subtitle.as_deref(), Some("Reminder — Personal"));
        assert_eq!(built[1].title, "Second");
        assert_eq!(built[1].subtitle.as_deref(), Some("Reminder — Work"));
    }
}
