//! Plugin execution context (`Context`) and per-request cancellation/trace
//! handle (`CallCtx`).

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::future::Future;
use std::ops::Deref;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::de::DeserializeOwned;
use tokio::sync::{Notify, mpsc, oneshot};

use crate::clock::{Deadline, HostClock, TimerHandle, wait_on_host_clock};
use crate::events::{EventFilter, RunningApplication};
use crate::generated::{
    BinaryDecode, BinaryEncode, BinaryValue, EventRule, Frame, Item, LogLevel, MethodTag,
    ReplyOutcome, StatusValue, TimerPriority, constants,
};
use crate::host::{HostClient, HostError};
use crate::state::{CatalogTable, StatusPublisher};

tokio::task_local! {
    pub(crate) static ACTIVE_TRACE: Option<String>;
}

pub fn active_trace() -> Option<String> {
    ACTIVE_TRACE.try_with(Clone::clone).ok().flatten()
}

pub fn log_level_rank(level: LogLevel) -> u8 {
    match level {
        LogLevel::Off => 0,
        LogLevel::Error => 1,
        LogLevel::Warn => 2,
        LogLevel::Info => 3,
        LogLevel::Debug => 4,
        LogLevel::Trace => 5,
    }
}

pub fn log_level_from_u8(rank: u8) -> LogLevel {
    match rank {
        0 => LogLevel::Off,
        1 => LogLevel::Error,
        2 => LogLevel::Warn,
        3 => LogLevel::Info,
        4 => LogLevel::Debug,
        _ => LogLevel::Trace,
    }
}

/// Cooperative cancellation signal owned by [`CallCtx`].
#[derive(Default)]
pub(crate) struct CancelState {
    cancelled: AtomicBool,
    notify: Notify,
}

impl CancelState {
    pub(crate) fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    pub(crate) fn cancel(&self) {
        if !self.cancelled.swap(true, Ordering::AcqRel) {
            self.notify.notify_waiters();
        }
    }

    pub(crate) fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Acquire)
    }

    pub(crate) async fn cancelled(&self) {
        if self.is_cancelled() {
            return;
        }
        let notified = self.notify.notified();
        if self.is_cancelled() {
            return;
        }
        notified.await;
    }
}

/// Request-scoped context passed to `query`, `hints`, `text_grid`, `validate_hint`,
/// `perform`, `doctor_check`, and `on_service_call`.
///
/// Dereferences directly to [`Context`] and adds cooperative cancellation
/// (triggered by `Frame::Cancel` or approaching `deadline_ms`) and `trace` propagation.
#[derive(Clone)]
pub struct CallCtx {
    ctx: Context,
    cancel: Arc<CancelState>,
    trace: Option<String>,
    deadline: Option<Instant>,
}

impl CallCtx {
    pub fn standalone(ctx: Context) -> Self {
        Self {
            ctx,
            cancel: CancelState::new(),
            trace: None,
            deadline: None,
        }
    }

    pub(crate) fn new(
        ctx: Context,
        cancel: Arc<CancelState>,
        trace: Option<String>,
        deadline: Option<Instant>,
    ) -> Self {
        Self {
            ctx,
            cancel,
            trace,
            deadline,
        }
    }

    pub fn ctx(&self) -> &Context {
        &self.ctx
    }

    pub fn is_cancelled(&self) -> bool {
        self.cancel.is_cancelled()
            || self
                .deadline
                .is_some_and(|deadline| Instant::now() >= deadline)
    }

    pub async fn cancelled(&self) {
        self.cancel.cancelled().await;
    }

    pub fn trace(&self) -> Option<&str> {
        self.trace.as_deref()
    }

    pub fn deadline(&self) -> Option<Instant> {
        self.deadline
    }

    pub fn remaining(&self) -> Option<Duration> {
        self.deadline
            .map(|d| d.saturating_duration_since(Instant::now()))
    }
}

impl Deref for CallCtx {
    type Target = Context;

    fn deref(&self) -> &Self::Target {
        &self.ctx
    }
}

// ---------------------------------------------------------------------------
// Connection hub for a standalone plugin's AF_UNIX transport
// ---------------------------------------------------------------------------

pub(crate) struct ConnectionHub {
    outbound: mpsc::Sender<Frame>,
    next_host_call_id: AtomicU64,
    pending_host_calls: Mutex<HashMap<u64, oneshot::Sender<ReplyOutcome>>>,
}

impl ConnectionHub {
    pub(crate) fn new(outbound: mpsc::Sender<Frame>) -> Arc<Self> {
        Arc::new(Self {
            outbound,
            next_host_call_id: AtomicU64::new(1),
            pending_host_calls: Mutex::new(HashMap::new()),
        })
    }

    pub(crate) fn spawn_background(
        &self,
        fut: std::pin::Pin<Box<dyn Future<Output = ()> + Send + 'static>>,
    ) {
        tokio::spawn(fut);
    }

    pub(crate) fn emit(&self, frame: Frame) {
        let _ = self.outbound.try_send(frame);
    }

    pub(crate) async fn send(&self, frame: Frame) -> bool {
        self.outbound.send(frame).await.is_ok()
    }

    pub(crate) fn allocate_call(
        &self,
    ) -> Result<(u64, oneshot::Receiver<ReplyOutcome>), HostError> {
        let mut pending = self
            .pending_host_calls
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if pending.len() >= constants::transport_limits::PLUGIN_HOST_CALLS {
            return Err(HostError(constants::errors::HOST_CALL_CAPACITY.to_owned()));
        }
        let id = self.next_host_call_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel();
        pending.insert(id, tx);
        Ok((id, rx))
    }

    pub(crate) fn remove_call(&self, id: u64) {
        self.pending_host_calls
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&id);
    }

    pub(crate) fn settle_host_reply(&self, id: u64, outcome: ReplyOutcome) {
        let waiter = self
            .pending_host_calls
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&id);
        if let Some(tx) = waiter {
            let _ = tx.send(outcome);
        }
    }

    pub(crate) fn abandon_host_calls(&self) {
        let mut pending = self
            .pending_host_calls
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        for (_, tx) in pending.drain() {
            let _ = tx.send(ReplyOutcome::Error(
                constants::errors::HOST_CLOSED.to_owned(),
            ));
        }
    }
}

// ---------------------------------------------------------------------------
// Per-plugin inner state & Context handle
// ---------------------------------------------------------------------------

pub(crate) struct PluginInner {
    pub(crate) id: String,
    pub(crate) hub: Arc<ConnectionHub>,
    pub(crate) log_level: AtomicU8,
    pub(crate) data_dir: PathBuf,
    pub(crate) config: Mutex<BTreeMap<String, BinaryValue>>,
    pub(crate) host_context: Mutex<BTreeMap<String, BinaryValue>>,
    pub(crate) running_apps: Mutex<Vec<RunningApplication>>,
    pub(crate) catalog: Mutex<CatalogTable>,
    pub(crate) status: Mutex<StatusPublisher>,
    pub(crate) clock: HostClock,
    pub(crate) last_sub: Mutex<Option<Vec<EventRule>>>,
}

/// Handle passed to every plugin lifecycle hook and background task.
///
/// Cheap to clone (`Arc`-backed). All state mutations (catalog diffing, status
/// deduplication, host-clock timers, pre-gated logging) are safe to call from
/// any task without locking across `.await`.
#[derive(Clone)]
pub struct Context {
    pub(crate) inner: Arc<PluginInner>,
}

impl Context {
    pub(crate) fn new(
        id: String,
        hub: Arc<ConnectionHub>,
        log_level: LogLevel,
        data_dir: PathBuf,
        config: BTreeMap<String, BinaryValue>,
        host_context: BTreeMap<String, BinaryValue>,
    ) -> Self {
        let initial_apps = host_context
            .get("running_applications")
            .and_then(crate::events::parse_running_applications)
            .unwrap_or_default();
        Self {
            inner: Arc::new(PluginInner {
                id,
                hub,
                log_level: AtomicU8::new(log_level_rank(log_level)),
                data_dir,
                config: Mutex::new(config),
                host_context: Mutex::new(host_context),
                running_apps: Mutex::new(initial_apps),
                catalog: Mutex::new(CatalogTable::new()),
                status: Mutex::new(StatusPublisher::new()),
                clock: HostClock::new(),
                last_sub: Mutex::new(None),
            }),
        }
    }

    pub fn plugin_id(&self) -> &str {
        &self.inner.id
    }

    pub fn data_dir(&self) -> &Path {
        &self.inner.data_dir
    }

    pub fn cache_dir(&self) -> PathBuf {
        self.inner.data_dir.join("cache")
    }

    // -- Pre-gated atomic logging --------------------------------------------

    #[inline]
    pub fn log_enabled(&self, level: LogLevel) -> bool {
        let req = log_level_rank(level);
        req > 0 && req <= self.inner.log_level.load(Ordering::Relaxed)
    }

    pub fn set_log_level(&self, level: LogLevel) {
        self.inner
            .log_level
            .store(log_level_rank(level), Ordering::Relaxed);
    }

    pub fn log(&self, level: LogLevel, msg: impl AsRef<str>) {
        if !self.log_enabled(level) {
            return;
        }
        self.emit_log(level, msg.as_ref().to_owned(), BTreeMap::new());
    }

    pub fn log_fields(
        &self,
        level: LogLevel,
        msg: impl AsRef<str>,
        fields: BTreeMap<String, String>,
    ) {
        if !self.log_enabled(level) {
            return;
        }
        self.emit_log(level, msg.as_ref().to_owned(), fields);
    }

    /// Zero-allocation lazy log: closure is never called when `level` is suppressed.
    #[inline]
    pub fn log_lazy<F, S>(&self, level: LogLevel, make: F)
    where
        F: FnOnce() -> S,
        S: Into<String>,
    {
        if !self.log_enabled(level) {
            return;
        }
        self.emit_log(level, make().into(), BTreeMap::new());
    }

    #[inline]
    pub fn error(&self, msg: impl AsRef<str>) {
        self.log(LogLevel::Error, msg);
    }

    #[inline]
    pub fn warn(&self, msg: impl AsRef<str>) {
        self.log(LogLevel::Warn, msg);
    }

    #[inline]
    pub fn info(&self, msg: impl AsRef<str>) {
        self.log(LogLevel::Info, msg);
    }

    #[inline]
    pub fn debug(&self, msg: impl AsRef<str>) {
        self.log(LogLevel::Debug, msg);
    }

    #[inline]
    pub fn trace(&self, msg: impl AsRef<str>) {
        self.log(LogLevel::Trace, msg);
    }

    #[inline]
    pub fn debug_lazy<F, S>(&self, make: F)
    where
        F: FnOnce() -> S,
        S: Into<String>,
    {
        self.log_lazy(LogLevel::Debug, make);
    }

    #[inline]
    pub fn trace_lazy<F, S>(&self, make: F)
    where
        F: FnOnce() -> S,
        S: Into<String>,
    {
        self.log_lazy(LogLevel::Trace, make);
    }

    fn emit_log(&self, level: LogLevel, msg: String, fields: BTreeMap<String, String>) {
        self.inner.hub.emit(Frame::Log {
            level,
            msg,
            fields,
            trace: active_trace(),
        });
    }

    // -- Config & host context accessors -------------------------------------

    pub fn config_value(&self, key: &str) -> Option<BinaryValue> {
        self.inner
            .config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(key)
            .cloned()
    }

    pub fn config_str(&self, key: &str) -> String {
        self.config_value(key)
            .and_then(|v| v.as_str().map(ToOwned::to_owned))
            .unwrap_or_default()
    }

    pub fn config_bool(&self, key: &str) -> Option<bool> {
        self.config_value(key).and_then(|v| v.as_bool())
    }

    pub fn config_i64(&self, key: &str) -> Option<i64> {
        self.config_value(key).and_then(|v| v.as_i64())
    }

    pub fn config_f64(&self, key: &str) -> Option<f64> {
        self.config_value(key).and_then(|v| v.as_f64())
    }

    pub fn config_json<T: DeserializeOwned>(&self, key: &str) -> Option<T> {
        let value = self.config_value(key)?;
        serde_json::from_value(value.to_json_value()).ok()
    }

    pub fn config_all(&self) -> BTreeMap<String, BinaryValue> {
        self.inner
            .config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn host_context_value(&self, key: &str) -> Option<BinaryValue> {
        self.inner
            .host_context
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(key)
            .cloned()
    }

    /// Host-resolved browser bundle ID -> engine (`"chromium"`, `"webkit"`, `"gecko"`) map.
    pub fn browser_engines(&self) -> BTreeMap<String, String> {
        self.host_context_value("browser_engines")
            .and_then(|v| match v {
                BinaryValue::Map(map) => Some(
                    map.into_iter()
                        .filter_map(|(k, v)| v.as_str().map(|s| (k, s.to_owned())))
                        .collect(),
                ),
                _ => None,
            })
            .unwrap_or_default()
    }

    /// Host-resolved list of declared terminal emulator bundle identifiers.
    pub fn terminal_emulators(&self) -> Vec<String> {
        self.host_context_value("terminal_emulators")
            .and_then(|v| match v {
                BinaryValue::Array(items) => Some(
                    items
                        .into_iter()
                        .filter_map(|e| e.as_str().map(ToOwned::to_owned))
                        .collect(),
                ),
                _ => None,
            })
            .unwrap_or_default()
    }

    pub(crate) fn replace_config(&self, config: BTreeMap<String, BinaryValue>) {
        *self.inner.config.lock().unwrap_or_else(|e| e.into_inner()) = config;
    }

    // -- Running applications snapshot ---------------------------------------

    pub fn running_applications(&self) -> Vec<RunningApplication> {
        self.inner
            .running_apps
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn set_running_applications(&self, apps: Vec<RunningApplication>) {
        *self
            .inner
            .running_apps
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = apps;
    }

    pub(crate) fn apply_app_event(&self, event: &crate::events::Event) {
        use crate::events::host_events;
        match event.name.as_str() {
            host_events::APPS_CHANGED => {
                if let Some(apps) = event.running_applications() {
                    self.set_running_applications(apps);
                }
            }
            host_events::APPS_LAUNCHED => {
                if let (Some(bundle_id), Some(pid)) = (&event.bundle_id, event.pid) {
                    let localized_name = event
                        .payload
                        .get("localized_name")
                        .and_then(BinaryValue::as_str)
                        .unwrap_or_default()
                        .to_owned();
                    let mut apps = self
                        .inner
                        .running_apps
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    if !apps.iter().any(|a| a.pid == pid) {
                        apps.push(RunningApplication {
                            bundle_id: bundle_id.clone(),
                            pid,
                            localized_name,
                        });
                    }
                }
            }
            host_events::APPS_TERMINATED => {
                if let Some(pid) = event.pid {
                    self.inner
                        .running_apps
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .retain(|a| a.pid != pid);
                }
            }
            _ => {}
        }
    }

    // -- Keyed state: catalog, status, timers --------------------------------

    /// Publish `items` for `source` through the hash-only [`CatalogTable`].
    /// Emits `state_set` on first publish (or large diffs) and minimal
    /// `state_patch` deltas afterwards; suppresses no-ops.
    pub fn catalog_publish(&self, source: &str, items: Vec<Item>) {
        let frame = self
            .inner
            .catalog
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .diff_frame(source, items);
        if let Some(frame) = frame {
            self.inner.hub.emit(frame);
        }
    }

    /// Clear `source` in the host catalog.
    pub fn catalog_clear(&self, source: &str) {
        let frame = self
            .inner
            .catalog
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear_frame(source);
        if let Some(frame) = frame {
            self.inner.hub.emit(frame);
        }
    }

    /// Notify the host that a live (`per_scope` / `per_query`) source's rows
    /// have changed so open flashlight scopes redraw and prewarm caches invalidate.
    pub fn notify_live_source_changed(&self, source: &str) {
        self.inner.hub.emit(Frame::StateSet(
            crate::generated::StateSetPayload::Catalog {
                source: source.to_owned(),
                items: Vec::new(),
            },
        ));
    }

    /// Push a named raw state payload (`StateSetPayload::Raw`) directly to the host.
    pub fn set_raw_state(&self, key: impl Into<String>, value: BinaryValue) {
        self.inner
            .hub
            .emit(Frame::StateSet(crate::generated::StateSetPayload::Raw {
                key: key.into(),
                value,
            }));
    }

    /// Publish status segment updates through the hash-deduplicating [`StatusPublisher`].
    pub fn status<K, V, I>(&self, entries: I)
    where
        K: Into<String>,
        V: Into<StatusValue>,
        I: IntoIterator<Item = (K, V)>,
    {
        let frame = self
            .inner
            .status
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .update_frame(entries);
        if let Some(frame) = frame {
            self.inner.hub.emit(frame);
        }
    }

    pub fn observed_segments(&self) -> Option<BTreeSet<String>> {
        self.inner
            .status
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .observed_segments()
            .cloned()
    }

    pub fn is_segment_observed(&self, segment: &str) -> bool {
        self.inner
            .status
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_observed(segment)
    }

    pub(crate) fn set_observed_segments(&self, segments: Vec<String>) {
        self.inner
            .status
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .set_observed(segments);
    }

    // -- Host-side event subscriptions (`Frame::Sub`) ------------------------

    /// Replace this plugin's active host-side event filter rules.
    pub fn subscribe(&self, filter: EventFilter) {
        self.subscribe_rules(filter.into_rules());
    }

    /// Replace this plugin's active host-side event filter rules from a raw list.
    pub fn subscribe_rules(&self, rules: Vec<EventRule>) {
        let mut last = self
            .inner
            .last_sub
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if last.as_ref() == Some(&rules) {
            return;
        }
        *last = Some(rules.clone());
        drop(last);
        self.inner.hub.emit(Frame::Sub { rules });
    }

    // -- Host-clock timers (`StateSetPayload::Timers`) -----------------------

    /// Register a repeating timer on the host's shared clock.
    pub fn every<F, Fut>(&self, period: Duration, priority: TimerPriority, cb: F) -> TimerHandle
    where
        F: Fn(Context) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = ()> + Send + 'static,
    {
        let (name, frame) = self.inner.clock.register_every(period, priority, cb);
        if let Some(frame) = frame {
            self.inner.hub.emit(frame);
        }
        TimerHandle::new(self.clone(), name)
    }

    /// Register a one-shot timer on the host's shared clock.
    pub fn after<F, Fut>(&self, delay: Duration, priority: TimerPriority, cb: F) -> Deadline
    where
        F: FnOnce(Context) -> Fut + Send + 'static,
        Fut: Future<Output = ()> + Send + 'static,
    {
        let (name, frame) = self.inner.clock.register_after(delay, priority, cb);
        if let Some(frame) = frame {
            self.inner.hub.emit(frame);
        }
        Deadline::new(self.clone(), name)
    }

    /// Await a one-shot delay on the host's shared clock (cancels if dropped early).
    pub async fn wait(&self, delay: Duration, priority: TimerPriority) {
        wait_on_host_clock(self, delay, priority).await;
    }

    pub(crate) fn set_every_period(&self, name: &str, period: Duration) {
        if let Some(frame) = self.inner.clock.set_every_period(name, period) {
            self.inner.hub.emit(frame);
        }
    }

    pub(crate) fn cancel_every(&self, name: &str) {
        if let Some(frame) = self.inner.clock.cancel_every(name) {
            self.inner.hub.emit(frame);
        }
    }

    pub(crate) fn cancel_after(&self, name: &str) {
        if let Some(frame) = self.inner.clock.cancel_after(name) {
            self.inner.hub.emit(frame);
        }
    }

    pub(crate) fn is_timer_pending(&self, name: &str) -> bool {
        self.inner.clock.is_pending(name)
    }

    /// Deliver a `core:poll:<name>` tick (used by the runtime and tests).
    pub fn deliver_timer_tick(&self, name: &str) -> bool {
        self.inner.clock.deliver(name, self.clone())
    }

    // -- Host RPCs -----------------------------------------------------------

    /// Borrow the typed host RPC client.
    pub fn host(&self) -> HostClient<'_> {
        HostClient::new(self)
    }

    pub(crate) fn spawn_background(
        &self,
        fut: std::pin::Pin<Box<dyn Future<Output = ()> + Send + 'static>>,
    ) {
        self.inner.hub.spawn_background(fut);
    }

    pub(crate) async fn call_host_raw(
        &self,
        method: MethodTag,
        params: Vec<u8>,
        timeout: Duration,
    ) -> Result<Vec<u8>, HostError> {
        let (id, rx) = self.inner.hub.allocate_call()?;
        let frame = Frame::Call {
            id,
            method,
            deadline_ms: Some(u64::try_from(timeout.as_millis().max(1)).unwrap_or(u64::MAX)),
            trace: active_trace(),
            params,
        };
        if !self.inner.hub.send(frame).await {
            self.inner.hub.remove_call(id);
            return Err(HostError(constants::errors::HOST_CLOSED.to_owned()));
        }
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(ReplyOutcome::Ok(bytes))) => Ok(bytes),
            Ok(Ok(ReplyOutcome::Unhandled)) => Err(HostError("host returned unhandled".into())),
            Ok(Ok(ReplyOutcome::Error(message))) => Err(HostError(message)),
            Ok(Err(_)) => Err(HostError(constants::errors::HOST_CLOSED.to_owned())),
            Err(_) => {
                self.inner.hub.remove_call(id);
                self.inner.hub.emit(Frame::Cancel { id });
                Err(HostError(constants::errors::HOST_CALL_TIMEOUT.to_owned()))
            }
        }
    }

    pub(crate) async fn call_host<Req: BinaryEncode, Resp: BinaryDecode>(
        &self,
        method: MethodTag,
        params: &Req,
        timeout: Duration,
    ) -> Result<Resp, HostError> {
        let payload = self
            .call_host_raw(method, params.encode_binary(), timeout)
            .await?;
        Resp::decode_binary(&payload).map_err(|e| HostError(e.to_string()))
    }

    /// Queue a host RPC frame onto the outbound FIFO channel before returning a
    /// future that awaits its reply. Guarantees FIFO delivery before any frame
    /// queued after this function returns.
    pub(crate) async fn start_host_call<Req: BinaryEncode, Resp: BinaryDecode + Send + 'static>(
        &self,
        method: MethodTag,
        params: &Req,
        timeout: Duration,
    ) -> Result<
        impl Future<Output = Result<Resp, HostError>> + Send + 'static + use<Req, Resp>,
        HostError,
    > {
        let (id, rx) = self.inner.hub.allocate_call()?;
        let frame = Frame::Call {
            id,
            method,
            deadline_ms: Some(u64::try_from(timeout.as_millis().max(1)).unwrap_or(u64::MAX)),
            trace: active_trace(),
            params: params.encode_binary(),
        };
        if !self.inner.hub.send(frame).await {
            self.inner.hub.remove_call(id);
            return Err(HostError(constants::errors::HOST_CLOSED.to_owned()));
        }
        let hub = Arc::clone(&self.inner.hub);
        Ok(async move {
            let bytes = match tokio::time::timeout(timeout, rx).await {
                Ok(Ok(ReplyOutcome::Ok(bytes))) => Ok(bytes),
                Ok(Ok(ReplyOutcome::Unhandled)) => Err(HostError("host returned unhandled".into())),
                Ok(Ok(ReplyOutcome::Error(message))) => Err(HostError(message)),
                Ok(Err(_)) => Err(HostError(constants::errors::HOST_CLOSED.to_owned())),
                Err(_) => {
                    hub.remove_call(id);
                    hub.emit(Frame::Cancel { id });
                    Err(HostError(constants::errors::HOST_CALL_TIMEOUT.to_owned()))
                }
            }?;
            Resp::decode_binary(&bytes).map_err(|e| HostError(e.to_string()))
        })
    }
}
