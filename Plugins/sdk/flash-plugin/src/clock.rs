//! Host-clock timers (`state.set key="timers"`), trailing-debounce [`Settle`],
//! [`ObservedCadences`], and [`SingleFlight`] / [`RefreshGate`].

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use tokio::sync::oneshot;

use crate::context::Context;
use crate::events::RunningApplication;
use crate::generated::{Frame, StateSetPayload, TimerPriority, TimerSpec, constants};

const MIN_EVERY_MS: u64 = constants::timers::MIN_EVERY_MS as u64;
const MAX_SECONDS: u64 = constants::timers::MAX_SECONDS as u64;

type BoxFuture = Pin<Box<dyn Future<Output = ()> + Send + 'static>>;
type RepeatCb = Arc<dyn Fn(Context) -> BoxFuture + Send + Sync + 'static>;
type OnceCb = Box<dyn FnOnce(Context) -> BoxFuture + Send + 'static>;

enum TimerCallback {
    Every {
        cb: RepeatCb,
        running: Arc<AtomicBool>,
    },
    After(OnceCb),
}

struct TimerState {
    registrations: BTreeMap<String, TimerSpec>,
    callbacks: HashMap<String, TimerCallback>,
    /// Preserves priority for canceled `Every` timers so `set_period` can re-arm them.
    priorities: HashMap<String, TimerPriority>,
}

/// Manages one plugin instance's host-clock registrations over `state.set key="timers"`.
pub struct HostClock {
    next_id: AtomicU64,
    state: Mutex<TimerState>,
}

impl Default for HostClock {
    fn default() -> Self {
        Self::new()
    }
}

impl HostClock {
    pub fn new() -> Self {
        Self {
            next_id: AtomicU64::new(0),
            state: Mutex::new(TimerState {
                registrations: BTreeMap::new(),
                callbacks: HashMap::new(),
                priorities: HashMap::new(),
            }),
        }
    }

    pub fn register_every<F, Fut>(
        &self,
        period: Duration,
        priority: TimerPriority,
        cb: F,
    ) -> (String, Option<Frame>)
    where
        F: Fn(Context) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = ()> + Send + 'static,
    {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let name = format!("i{id}");
        let seconds = clamp_every_seconds(period);
        let wrapped: RepeatCb = Arc::new(move |ctx| Box::pin(cb(ctx)));
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.registrations
            .insert(name.clone(), TimerSpec::Every { seconds, priority });
        st.callbacks.insert(
            name.clone(),
            TimerCallback::Every {
                cb: wrapped,
                running: Arc::new(AtomicBool::new(false)),
            },
        );
        st.priorities.insert(name.clone(), priority);
        let frame = build_timers_frame(&st.registrations);
        (name, frame)
    }

    pub fn set_every_period(&self, name: &str, period: Duration) -> Option<Frame> {
        let seconds = clamp_every_seconds(period);
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let priority = *st.priorities.get(name)?;
        if !st.callbacks.contains_key(name) {
            return None;
        }
        let next = TimerSpec::Every { seconds, priority };
        if st.registrations.get(name) == Some(&next) {
            return None;
        }
        st.registrations.insert(name.to_owned(), next);
        build_timers_frame(&st.registrations)
    }

    pub fn cancel_every(&self, name: &str) -> Option<Frame> {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.registrations.remove(name)?;
        build_timers_frame(&st.registrations)
    }

    pub fn register_after<F, Fut>(
        &self,
        delay: Duration,
        priority: TimerPriority,
        cb: F,
    ) -> (String, Option<Frame>)
    where
        F: FnOnce(Context) -> Fut + Send + 'static,
        Fut: Future<Output = ()> + Send + 'static,
    {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let name = format!("d{id}");
        let seconds = clamp_after_seconds(delay);
        let wrapped: OnceCb = Box::new(move |ctx| Box::pin(cb(ctx)));
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.registrations
            .insert(name.clone(), TimerSpec::After { seconds, priority });
        st.callbacks
            .insert(name.clone(), TimerCallback::After(wrapped));
        let frame = build_timers_frame(&st.registrations);
        (name, frame)
    }

    pub fn cancel_after(&self, name: &str) -> Option<Frame> {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.callbacks.remove(name);
        st.registrations.remove(name)?;
        build_timers_frame(&st.registrations)
    }

    pub fn is_pending(&self, name: &str) -> bool {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.registrations.contains_key(name)
    }

    /// Drop all installed timer callbacks and registrations on shutdown/destroy,
    /// breaking any `TimerHandle -> Context -> HostClock -> closure -> TimerHandle` cycles.
    pub fn clear(&self) {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.registrations.clear();
        st.callbacks.clear();
        st.priorities.clear();
    }

    /// Deliver an inbound `core:poll:<name>` tick from the host.
    pub fn deliver(&self, name: &str, ctx: Context) -> bool {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if !st.registrations.contains_key(name) {
            return false;
        }
        match st.callbacks.get(name) {
            Some(TimerCallback::Every { cb, running }) => {
                if running
                    .compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed)
                    .is_err()
                {
                    return true;
                }
                let cb = Arc::clone(cb);
                let running = Arc::clone(running);
                drop(st);
                let spawner = ctx.clone();
                spawner.spawn_background(Box::pin(async move {
                    let _guard = ResetOnDrop(running);
                    cb(ctx).await;
                }));
                true
            }
            Some(TimerCallback::After(_)) => {
                st.registrations.remove(name);
                let Some(TimerCallback::After(cb)) = st.callbacks.remove(name) else {
                    return false;
                };
                drop(st);
                let spawner = ctx.clone();
                spawner.spawn_background(cb(ctx));
                true
            }
            None => false,
        }
    }
}

struct ResetOnDrop(Arc<AtomicBool>);
impl Drop for ResetOnDrop {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

fn clamp_every_seconds(period: Duration) -> f64 {
    let ms = (period.as_nanos().div_ceil(1_000_000) as u64).clamp(MIN_EVERY_MS, MAX_SECONDS * 1000);
    ms as f64 / 1000.0
}

fn clamp_after_seconds(delay: Duration) -> f64 {
    let ms = (delay.as_nanos().div_ceil(1_000_000) as u64).clamp(1, MAX_SECONDS * 1000);
    ms as f64 / 1000.0
}

fn build_timers_frame(registrations: &BTreeMap<String, TimerSpec>) -> Option<Frame> {
    Some(Frame::StateSet(StateSetPayload::Timers {
        registrations: registrations.clone(),
    }))
}

// ---------------------------------------------------------------------------
// TimerHandle & Deadline
// ---------------------------------------------------------------------------

/// Handle to a repeating host-clock timer registered via `ctx.every`.
/// Dropping the handle leaves the timer armed; call `cancel()` to stop it.
#[derive(Clone)]
pub struct TimerHandle {
    ctx: Context,
    name: String,
}

impl TimerHandle {
    pub(crate) fn new(ctx: Context, name: String) -> Self {
        Self { ctx, name }
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    /// Update the repeating period (or re-arm a previously canceled timer).
    pub fn set_period(&self, period: Duration) {
        self.ctx.set_every_period(&self.name, period);
    }

    /// Stop ticking while keeping the callback installed for future `set_period`.
    pub fn cancel(&self) {
        self.ctx.cancel_every(&self.name);
    }
}

/// Handle to a one-shot host-clock deadline registered via `ctx.after`.
/// Dropping the handle leaves the deadline armed; call `cancel()` to disarm it.
pub struct Deadline {
    ctx: Context,
    name: String,
}

impl Deadline {
    pub(crate) fn new(ctx: Context, name: String) -> Self {
        Self { ctx, name }
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn is_pending(&self) -> bool {
        self.ctx.is_timer_pending(&self.name)
    }

    pub fn cancel(&self) {
        self.ctx.cancel_after(&self.name);
    }
}

/// Await a host-clock one-shot delay, cancelling the registration if dropped early.
pub(crate) async fn wait_on_host_clock(ctx: &Context, delay: Duration, priority: TimerPriority) {
    let (tx, rx) = oneshot::channel::<()>();
    let deadline = ctx.after(delay, priority, move |_| async move {
        let _ = tx.send(());
    });
    struct CancelOnDrop(Option<Deadline>);
    impl Drop for CancelOnDrop {
        fn drop(&mut self) {
            if let Some(d) = self.0.take() {
                d.cancel();
            }
        }
    }
    let mut guard = CancelOnDrop(Some(deadline));
    let _ = rx.await;
    guard.0 = None;
}

// ---------------------------------------------------------------------------
// ObservedCadences — automatically pause/resume repeating timers on status.observed
// ---------------------------------------------------------------------------

#[derive(Default)]
struct ObservedState {
    observed: Option<bool>,
    timers: Vec<(TimerHandle, Duration)>,
}

/// Gates repeating status timers behind `core:status.observed`.
///
/// Timers stay armed until the host explicitly reports zero observed segments,
/// pause when none are observed, and re-arm (returning `true` from `observe`)
/// when segments become observed again.
#[derive(Default)]
pub struct ObservedCadences(Mutex<ObservedState>);

impl ObservedCadences {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn observed(&self) -> bool {
        self.0
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .observed
            .unwrap_or(true)
    }

    pub fn every<F, Fut>(&self, ctx: &Context, period: Duration, priority: TimerPriority, cb: F)
    where
        F: Fn(Context) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = ()> + Send + 'static,
    {
        let handle = ctx.every(period, priority, cb);
        let mut st = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if st.observed == Some(false) {
            handle.cancel();
        }
        st.timers.push((handle, period));
    }

    /// Update observed state from the plugin's active segment list.
    /// Returns `true` only on a `Some(false) -> Some(true)` re-arm transition.
    pub fn observe(&self, segments: &[String]) -> bool {
        let now_observed = !segments.is_empty();
        let mut st = self.0.lock().unwrap_or_else(|e| e.into_inner());
        let prev = st.observed;
        st.observed = Some(now_observed);
        if prev == Some(now_observed) {
            return false;
        }
        if now_observed {
            for (handle, period) in &st.timers {
                handle.set_period(*period);
            }
            prev == Some(false)
        } else {
            for (handle, _) in &st.timers {
                handle.cancel();
            }
            false
        }
    }
}

// ---------------------------------------------------------------------------
// Settle — trailing debounce with max-wait ceiling on the host clock
// ---------------------------------------------------------------------------

struct Burst<K> {
    first: Instant,
    last: Instant,
    keys: BTreeSet<K>,
}

/// Trailing-edge debounce with a max-wait ceiling, driven by the host clock.
pub struct Settle<K: Ord> {
    settle: Duration,
    max_wait: Duration,
    priority: TimerPriority,
    burst: Mutex<Option<Burst<K>>>,
}

impl<K: Ord> Settle<K> {
    pub const fn new(settle: Duration, max_wait: Duration, priority: TimerPriority) -> Self {
        Self {
            settle,
            max_wait,
            priority,
            burst: Mutex::new(None),
        }
    }

    /// Record `key` at `now`. Returns `true` when opening a new burst.
    pub fn note(&self, key: K, now: Instant) -> bool {
        let mut guard = self.burst.lock().unwrap_or_else(|e| e.into_inner());
        match guard.as_mut() {
            Some(burst) => {
                burst.last = now;
                burst.keys.insert(key);
                false
            }
            None => {
                let mut keys = BTreeSet::new();
                keys.insert(key);
                *guard = Some(Burst {
                    first: now,
                    last: now,
                    keys,
                });
                true
            }
        }
    }

    pub fn due(&self) -> Option<Instant> {
        let guard = self.burst.lock().unwrap_or_else(|e| e.into_inner());
        let burst = guard.as_ref()?;
        Some((burst.last + self.settle).min(burst.first + self.max_wait))
    }

    pub fn take_due(&self, now: Instant) -> Option<BTreeSet<K>> {
        let mut guard = self.burst.lock().unwrap_or_else(|e| e.into_inner());
        let burst = guard.as_ref()?;
        let due = (burst.last + self.settle).min(burst.first + self.max_wait);
        if now < due {
            return None;
        }
        guard.take().map(|b| b.keys)
    }
}

impl<K: Ord + Send + 'static> Settle<K> {
    /// Schedule a settled callback on a `'static` [`Settle`] instance.
    pub fn schedule<F, Fut>(&'static self, ctx: &Context, key: K, refresh: F)
    where
        F: FnOnce(Context, BTreeSet<K>) -> Fut + Send + 'static,
        Fut: Future<Output = ()> + Send + 'static,
    {
        if !self.note(key, Instant::now()) {
            return;
        }
        self.arm(ctx, Box::new(move |ctx, keys| Box::pin(refresh(ctx, keys))));
    }

    fn arm(
        &'static self,
        ctx: &Context,
        refresh: Box<dyn FnOnce(Context, BTreeSet<K>) -> BoxFuture + Send + 'static>,
    ) {
        let Some(due) = self.due() else { return };
        let delay = due.saturating_duration_since(Instant::now());
        drop(ctx.after(delay, self.priority, move |ctx| async move {
            let now = Instant::now();
            if let Some(keys) = self.take_due(now) {
                refresh(ctx, keys).await;
            } else if self.due().is_some() {
                self.arm(&ctx, refresh);
            }
        }));
    }

    /// Schedule a settled callback on an `Arc<Settle<K>>` instance (for struct-owned state).
    pub fn schedule_arc<F, Fut>(self: &Arc<Self>, ctx: &Context, key: K, refresh: F)
    where
        F: FnOnce(Context, BTreeSet<K>) -> Fut + Send + 'static,
        Fut: Future<Output = ()> + Send + 'static,
    {
        if !self.note(key, Instant::now()) {
            return;
        }
        Self::arm_arc(
            Arc::clone(self),
            ctx,
            Box::new(move |ctx, keys| Box::pin(refresh(ctx, keys))),
        );
    }

    fn arm_arc(
        this: Arc<Self>,
        ctx: &Context,
        refresh: Box<dyn FnOnce(Context, BTreeSet<K>) -> BoxFuture + Send + 'static>,
    ) {
        let Some(due) = this.due() else { return };
        let delay = due.saturating_duration_since(Instant::now());
        let priority = this.priority;
        drop(ctx.after(delay, priority, move |ctx| async move {
            let now = Instant::now();
            if let Some(keys) = this.take_due(now) {
                refresh(ctx, keys).await;
            } else if this.due().is_some() {
                Self::arm_arc(this, &ctx, refresh);
            }
        }));
    }
}

// ---------------------------------------------------------------------------
// SingleFlight / RefreshGate — serialized refresh gate
// ---------------------------------------------------------------------------

/// Serializes overlapping refreshes and snapshots `running_applications()` after
/// acquiring the lock so queued passes never observe stale process state.
#[derive(Clone, Default)]
pub struct RefreshGate(Arc<tokio::sync::Mutex<()>>);

impl RefreshGate {
    pub fn new() -> Self {
        Self::default()
    }

    pub async fn run<F, Fut, T>(&self, ctx: &Context, op: F) -> T
    where
        F: FnOnce(Context, Vec<RunningApplication>) -> Fut,
        Fut: Future<Output = T>,
    {
        let _guard = self.0.lock().await;
        let running = ctx.running_applications();
        op(ctx.clone(), running).await
    }

    pub async fn try_run<F, Fut, T>(&self, ctx: &Context, op: F) -> Option<T>
    where
        F: FnOnce(Context, Vec<RunningApplication>) -> Fut,
        Fut: Future<Output = T>,
    {
        let _guard = self.0.try_lock().ok()?;
        let running = ctx.running_applications();
        Some(op(ctx.clone(), running).await)
    }
}

/// Alias for `RefreshGate` when used as a single-flight coordinator.
pub type SingleFlight = RefreshGate;
