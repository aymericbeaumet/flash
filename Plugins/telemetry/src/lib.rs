//! Standalone, Seatbelt-sandboxed, zero-unsafe OTLP/HTTP JSON telemetry
//! receiver and bounded in-memory telemetry store plugin (`telemetry.v1`).

pub mod codec;
pub mod gunzip;
pub mod http;
pub mod query;
pub mod series;
pub mod store;

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex as StdMutex};

use flash_plugin::{
    BinaryValue, CallCtx, Context, Deadline, DoctorCheckEntry, DoctorCheckReply, DoctorStatus,
    Plugin, ServiceCallParams, ServiceCallReply, TimerPriority,
};
use serde::{Deserialize, Serialize};
use tokio::sync::Mutex as AsyncMutex;

use crate::codec::TelemetrySignal;
use crate::http::{ReceiverSink, RunningListener};
use crate::store::{
    DEFAULT_MAX_LOGS, DEFAULT_MAX_POINTS, DEFAULT_MAX_SERIES, DEFAULT_MAX_SPANS, Limits,
    MetricKind, MonotonicClock, RECORDED_SCOPE, RecordInput, TelemetryStore, WallClockNs,
};

pub const PLUGIN_ID: &str = "telemetry";
pub const SERVICE_INTERFACE: &str = "telemetry.v1";
pub const SERVICE_INTERFACE_QUALIFIED: &str = "telemetry/telemetry.v1";
pub const RAW_STATE_KEY: &str = "telemetry:state";
pub const RAW_VALUES_KEY: &str = "telemetry:values";

pub const DEFAULT_PORT: i64 = 4318;
const MAX_SERIES_CAP: i64 = 100_000;
const MAX_POINTS_CAP: i64 = 10_000;
const MAX_LOGS_CAP: i64 = 100_000;
const MAX_SPANS_CAP: i64 = 100_000;

#[derive(Debug, Clone, PartialEq, Eq)]
struct EffectiveConfig {
    enabled: bool,
    port: i64,
    token: String,
    limits: Limits,
}

impl Default for EffectiveConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            port: DEFAULT_PORT,
            token: String::new(),
            limits: Limits::default(),
        }
    }
}

impl EffectiveConfig {
    fn from_map(map: &BTreeMap<String, BinaryValue>) -> Self {
        Self {
            enabled: map
                .get("enabled")
                .and_then(BinaryValue::as_bool)
                .unwrap_or(false),
            port: map
                .get("port")
                .and_then(BinaryValue::as_i64)
                .unwrap_or(DEFAULT_PORT),
            token: map
                .get("token")
                .and_then(BinaryValue::as_str)
                .unwrap_or_default()
                .to_owned(),
            limits: Limits {
                max_series: clamp_usize(
                    map.get("max_series").and_then(BinaryValue::as_i64),
                    1,
                    MAX_SERIES_CAP,
                    DEFAULT_MAX_SERIES,
                ),
                max_points: clamp_usize(
                    map.get("max_points").and_then(BinaryValue::as_i64),
                    1,
                    MAX_POINTS_CAP,
                    DEFAULT_MAX_POINTS,
                ),
                max_logs: clamp_usize(
                    map.get("max_logs").and_then(BinaryValue::as_i64),
                    0,
                    MAX_LOGS_CAP,
                    DEFAULT_MAX_LOGS,
                ),
                max_spans: clamp_usize(
                    map.get("max_spans").and_then(BinaryValue::as_i64),
                    0,
                    MAX_SPANS_CAP,
                    DEFAULT_MAX_SPANS,
                ),
            },
        }
    }
}

fn clamp_usize(raw: Option<i64>, min: i64, max: i64, default: usize) -> usize {
    match raw {
        Some(v) => v.clamp(min, max) as usize,
        None => default,
    }
}

#[derive(Debug, Default)]
struct ReceiverRuntime {
    config: EffectiveConfig,
    listening_port: Option<u16>,
    error: Option<String>,
    refused: BTreeMap<String, usize>,
    last_refusal: Option<String>,
}

struct SharedState {
    store: Arc<StdMutex<TelemetryStore>>,
    receiver: StdMutex<ReceiverRuntime>,
    stale_deadline: StdMutex<Option<Deadline>>,
    ctx: StdMutex<Option<Context>>,
}

impl SharedState {
    fn new(store: TelemetryStore) -> Arc<Self> {
        Arc::new(Self {
            store: Arc::new(StdMutex::new(store)),
            receiver: StdMutex::new(ReceiverRuntime::default()),
            stale_deadline: StdMutex::new(None),
            ctx: StdMutex::new(None),
        })
    }

    fn set_context(&self, ctx: &Context) {
        *self.ctx.lock().unwrap_or_else(|e| e.into_inner()) = Some(ctx.clone());
    }

    fn context(&self) -> Option<Context> {
        self.ctx.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn build_state_raw_value(&self) -> BinaryValue {
        let snap = self
            .store
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .counter_snapshot();
        let recv = self.receiver.lock().unwrap_or_else(|e| e.into_inner());

        fn by_signal(values: &BTreeMap<TelemetrySignal, usize>) -> BinaryValue {
            let mut map = BTreeMap::new();
            for sig in TelemetrySignal::ALL {
                let count = values.get(&sig).copied().unwrap_or(0);
                map.insert(sig.as_str().to_owned(), BinaryValue::Int(count as i64));
            }
            BinaryValue::Map(map)
        }

        let refused: BTreeMap<String, BinaryValue> = recv
            .refused
            .iter()
            .map(|(k, &v)| (k.clone(), BinaryValue::Int(v as i64)))
            .collect();

        let mut map = BTreeMap::new();
        map.insert(
            "listening_port".to_owned(),
            recv.listening_port
                .map_or(BinaryValue::Null, |p| BinaryValue::Int(i64::from(p))),
        );
        map.insert(
            "error".to_owned(),
            recv.error
                .as_ref()
                .map_or(BinaryValue::Null, |e| BinaryValue::String(e.clone())),
        );
        map.insert("refused".to_owned(), BinaryValue::Map(refused));
        map.insert(
            "last_refusal".to_owned(),
            recv.last_refusal
                .as_ref()
                .map_or(BinaryValue::Null, |r| BinaryValue::String(r.clone())),
        );
        map.insert("requests".to_owned(), by_signal(&snap.counters.requests));
        map.insert("accepted".to_owned(), by_signal(&snap.counters.accepted));
        map.insert("rejected".to_owned(), by_signal(&snap.counters.rejected));
        map.insert(
            "evicted_series".to_owned(),
            BinaryValue::Int(snap.counters.evicted_series as i64),
        );
        map.insert(
            "last_received_ms".to_owned(),
            snap.counters
                .last_received_ms
                .map_or(BinaryValue::Null, BinaryValue::Int),
        );
        map.insert("series".to_owned(), BinaryValue::Int(snap.series as i64));
        map.insert("logs".to_owned(), BinaryValue::Int(snap.logs as i64));
        map.insert("spans".to_owned(), BinaryValue::Int(snap.spans as i64));
        map.insert(
            "revision".to_owned(),
            BinaryValue::Int(snap.revision as i64),
        );
        BinaryValue::Map(map)
    }

    fn push_state(&self, ctx: &Context) {
        ctx.set_raw_state(RAW_STATE_KEY, self.build_state_raw_value());
    }

    fn push_values(&self, ctx: &Context) -> BTreeMap<String, String> {
        let values = self
            .store
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .observed_values();
        let map: BTreeMap<String, BinaryValue> = values
            .iter()
            .map(|(k, v)| (k.clone(), BinaryValue::String(v.clone())))
            .collect();
        ctx.set_raw_state(RAW_VALUES_KEY, BinaryValue::Map(map));
        values
    }

    fn cancel_stale_deadline(&self) {
        if let Some(prev) = self
            .stale_deadline
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            prev.cancel();
        }
    }

    fn arm_stale_deadline(self: &Arc<Self>, ctx: &Context) {
        let delay = self
            .store
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .next_quiet_delay();
        let mut slot = self
            .stale_deadline
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if let Some(prev) = slot.take() {
            prev.cancel();
        }
        let Some(delay) = delay else {
            return;
        };
        let shared = Arc::clone(self);
        let deadline = ctx.after(delay, TimerPriority::Low, move |tick_ctx| async move {
            shared.push_values(&tick_ctx);
            shared.arm_stale_deadline(&tick_ctx);
        });
        *slot = Some(deadline);
    }
}

/// Wrapper implementing `ReceiverSink` with access to `Arc<SharedState>` so
/// `on_ingested` can re-arm the host-clock staleness timer cleanly.
struct ArcReceiverSink(Arc<SharedState>);

impl ReceiverSink for ArcReceiverSink {
    fn current_token(&self) -> String {
        self.0
            .receiver
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .config
            .token
            .clone()
    }

    fn store(&self) -> Arc<StdMutex<TelemetryStore>> {
        Arc::clone(&self.0.store)
    }

    fn on_refused(&self, status: u16, message: &str) {
        {
            let mut recv = self.0.receiver.lock().unwrap_or_else(|e| e.into_inner());
            *recv.refused.entry(status.to_string()).or_insert(0) += 1;
            recv.last_refusal = Some(format!("{status} {message}"));
        }
        if let Some(ctx) = self.0.context() {
            self.0.push_state(&ctx);
        }
    }

    fn on_ingested(&self, touched_observed: bool) {
        if let Some(ctx) = self.0.context() {
            self.0.push_state(&ctx);
            if touched_observed {
                self.0.push_values(&ctx);
                self.0.arm_stale_deadline(&ctx);
            }
        }
    }
}

#[derive(Default)]
struct LifecycleState {
    initialized: bool,
    listener: Option<RunningListener>,
    active_port_setting: Option<i64>,
    was_enabled: bool,
}

pub struct TelemetryPlugin {
    shared: Arc<SharedState>,
    lifecycle: AsyncMutex<LifecycleState>,
}

impl Default for TelemetryPlugin {
    fn default() -> Self {
        Self::new()
    }
}

pub fn plugin() -> TelemetryPlugin {
    TelemetryPlugin::new()
}

impl TelemetryPlugin {
    pub fn new() -> Self {
        Self {
            shared: SharedState::new(TelemetryStore::new(Limits::default())),
            lifecycle: AsyncMutex::new(LifecycleState::default()),
        }
    }

    pub fn with_clocks(clock: MonotonicClock, wall_clock_ns: WallClockNs) -> Self {
        Self {
            shared: SharedState::new(TelemetryStore::with_clocks(
                Limits::default(),
                clock,
                wall_clock_ns,
            )),
            lifecycle: AsyncMutex::new(LifecycleState::default()),
        }
    }

    async fn ensure_initialized(&self, ctx: &Context) {
        let mut lc = self.lifecycle.lock().await;
        if lc.initialized {
            return;
        }
        self.shared.set_context(ctx);
        let cfg = EffectiveConfig::from_map(&ctx.config_all());
        lc.initialized = true;
        self.apply_config_locked(&mut lc, ctx, cfg).await;
    }

    async fn apply_config_locked(
        &self,
        lc: &mut LifecycleState,
        ctx: &Context,
        next: EffectiveConfig,
    ) {
        self.shared.set_context(ctx);

        let limits_changed = self
            .shared
            .store
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .set_limits(next.limits);

        {
            let mut recv = self
                .shared
                .receiver
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            recv.config = next.clone();
        }

        let mut did_reset = false;
        if !next.enabled {
            if let Some(old) = lc.listener.take() {
                old.stop().await;
            }
            if lc.was_enabled {
                {
                    let mut recv = self
                        .shared
                        .receiver
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    recv.listening_port = None;
                    recv.error = None;
                    recv.refused.clear();
                    recv.last_refusal = None;
                }
                self.shared
                    .store
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .reset();
                self.shared.cancel_stale_deadline();
                did_reset = true;
            } else {
                let mut recv = self
                    .shared
                    .receiver
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                recv.listening_port = None;
                recv.error = None;
            }
            lc.was_enabled = false;
            lc.active_port_setting = None;
        } else {
            let need_rebind = !lc.was_enabled
                || lc.active_port_setting != Some(next.port)
                || lc.listener.is_none();
            if need_rebind {
                if let Some(old) = lc.listener.take() {
                    old.stop().await;
                }
                {
                    let mut recv = self
                        .shared
                        .receiver
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    recv.listening_port = None;
                    recv.error = None;
                    recv.refused.clear();
                    recv.last_refusal = None;
                }
                match u16::try_from(next.port) {
                    Err(_) => {
                        let mut recv = self
                            .shared
                            .receiver
                            .lock()
                            .unwrap_or_else(|e| e.into_inner());
                        recv.error = Some(format!("invalid port {}", next.port));
                    }
                    Ok(port_u16) => {
                        let sink = Arc::new(ArcReceiverSink(Arc::clone(&self.shared)));
                        match RunningListener::bind_and_spawn(port_u16, sink).await {
                            Ok(running) => {
                                let bound = running.bound_port;
                                ctx.info(format!(
                                    "[telemetry] receiver listening http://127.0.0.1:{bound}"
                                ));
                                {
                                    let mut recv = self
                                        .shared
                                        .receiver
                                        .lock()
                                        .unwrap_or_else(|e| e.into_inner());
                                    recv.listening_port = Some(bound);
                                    recv.error = None;
                                }
                                lc.listener = Some(running);
                            }
                            Err(err) => {
                                ctx.warn(format!(
                                    "[telemetry] receiver could not start on port {port_u16}: {err}"
                                ));
                                let mut recv = self
                                    .shared
                                    .receiver
                                    .lock()
                                    .unwrap_or_else(|e| e.into_inner());
                                recv.listening_port = None;
                                recv.error = Some(err.to_string());
                            }
                        }
                    }
                }
            }
            lc.was_enabled = true;
            lc.active_port_setting = Some(next.port);
        }

        self.shared.push_state(ctx);
        let has_observed = self
            .shared
            .store
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .has_observed_keys();
        if did_reset || (limits_changed && has_observed) {
            self.shared.push_values(ctx);
            self.shared.arm_stale_deadline(ctx);
        }
    }
}

fn is_telemetry_service(service: &str) -> bool {
    service == SERVICE_INTERFACE || service == SERVICE_INTERFACE_QUALIFIED
}

#[derive(Debug, Default, Deserialize)]
struct ObserveRequest {
    #[serde(default)]
    keys: Vec<String>,
}

#[derive(Debug, Serialize)]
struct ObserveResponse {
    ok: bool,
    values: BTreeMap<String, String>,
}

#[derive(Debug, Deserialize)]
struct RecordRequest {
    name: String,
    kind: String,
    value: f64,
    #[serde(default)]
    unit: Option<String>,
    #[serde(default)]
    summary: Option<String>,
    #[serde(default)]
    bounds: Option<Vec<f64>>,
    #[serde(default)]
    attributes: Option<BTreeMap<String, String>>,
    #[serde(default)]
    scope: Option<String>,
    #[serde(default)]
    only_if_observed: Option<bool>,
}

#[derive(Debug, Default, Deserialize)]
struct ConfigureRequest {
    enabled: Option<bool>,
    port: Option<i64>,
    token: Option<String>,
    max_series: Option<i64>,
    max_points: Option<i64>,
    max_logs: Option<i64>,
    max_spans: Option<i64>,
}

#[derive(Debug, Serialize)]
struct ConfigureResponse {
    ok: bool,
    listening_port: Option<u16>,
    error: Option<String>,
}

#[derive(Debug, Serialize)]
struct OkResponse {
    ok: bool,
}

impl Plugin for TelemetryPlugin {
    fn id(&self) -> &'static str {
        PLUGIN_ID
    }

    async fn on_start(&self, ctx: Context) {
        self.ensure_initialized(&ctx).await;
    }

    async fn on_config(&self, ctx: Context, config: BTreeMap<String, BinaryValue>) {
        let mut lc = self.lifecycle.lock().await;
        lc.initialized = true;
        let next = EffectiveConfig::from_map(&config);
        self.apply_config_locked(&mut lc, &ctx, next).await;
    }

    async fn on_shutdown(&self, _ctx: Context) {
        self.shared.cancel_stale_deadline();
        let mut lc = self.lifecycle.lock().await;
        if let Some(listener) = lc.listener.take() {
            listener.stop().await;
        }
        let mut recv = self
            .shared
            .receiver
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        recv.listening_port = None;
    }

    async fn on_service_call(
        &self,
        call: CallCtx,
        params: ServiceCallParams,
    ) -> Option<Result<ServiceCallReply, String>> {
        if !is_telemetry_service(&params.service) {
            return None;
        }
        match params.method.as_str() {
            "snapshot" => {
                self.ensure_initialized(&call).await;
                let snapshot = self
                    .shared
                    .store
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .snapshot_json();
                Some(
                    serde_json::to_vec(&snapshot)
                        .map(|payload| ServiceCallReply { payload })
                        .map_err(|err| format!("encode_failed: {err}")),
                )
            }
            "observe" => {
                self.ensure_initialized(&call).await;
                let req: ObserveRequest = if params.payload.is_empty() {
                    ObserveRequest::default()
                } else {
                    match serde_json::from_slice(&params.payload) {
                        Ok(r) => r,
                        Err(err) => return Some(Err(format!("invalid observe request: {err}"))),
                    }
                };
                self.shared
                    .store
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .observe(req.keys);
                let values = self.shared.push_values(&call);
                self.shared.arm_stale_deadline(&call);
                Some(
                    serde_json::to_vec(&ObserveResponse { ok: true, values })
                        .map(|payload| ServiceCallReply { payload })
                        .map_err(|err| format!("encode_failed: {err}")),
                )
            }
            "record" => {
                self.ensure_initialized(&call).await;
                let req: RecordRequest = match serde_json::from_slice(&params.payload) {
                    Ok(r) => r,
                    Err(err) => return Some(Err(format!("invalid record request: {err}"))),
                };
                if req.name.is_empty() || req.name.len() > 255 {
                    return Some(Err("metric name must be 1 to 255 bytes".to_owned()));
                }
                let Some(kind) = MetricKind::parse(&req.kind) else {
                    return Some(Err("kind must be gauge, counter, or histogram".to_owned()));
                };
                if !req.value.is_finite() {
                    return Some(Err("value must be a finite number".to_owned()));
                }
                let input = RecordInput {
                    name: req.name,
                    kind,
                    value: req.value,
                    unit: req.unit.unwrap_or_default(),
                    summary: req.summary.unwrap_or_default(),
                    bounds: req.bounds,
                    attributes: req.attributes.unwrap_or_default(),
                    scope: req
                        .scope
                        .filter(|s| !s.is_empty())
                        .unwrap_or_else(|| RECORDED_SCOPE.to_owned()),
                };
                let only_if_observed = req.only_if_observed.unwrap_or(false);
                let (recorded, is_observed) = {
                    let mut store = self.shared.store.lock().unwrap_or_else(|e| e.into_inner());
                    if only_if_observed {
                        let did = store.record_if_observed(input);
                        (did, did)
                    } else {
                        let obs = store.record(input);
                        (true, obs)
                    }
                };
                if recorded {
                    self.shared.push_state(&call);
                    if is_observed {
                        self.shared.push_values(&call);
                        self.shared.arm_stale_deadline(&call);
                    }
                }
                Some(
                    serde_json::to_vec(&OkResponse { ok: true })
                        .map(|payload| ServiceCallReply { payload })
                        .map_err(|err| format!("encode_failed: {err}")),
                )
            }
            "configure" => {
                let req: ConfigureRequest = if params.payload.is_empty() {
                    ConfigureRequest::default()
                } else {
                    match serde_json::from_slice(&params.payload) {
                        Ok(r) => r,
                        Err(err) => return Some(Err(format!("invalid configure request: {err}"))),
                    }
                };
                let mut lc = self.lifecycle.lock().await;
                let mut next = if lc.initialized {
                    self.shared
                        .receiver
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .config
                        .clone()
                } else {
                    lc.initialized = true;
                    EffectiveConfig::from_map(&call.config_all())
                };
                if let Some(enabled) = req.enabled {
                    next.enabled = enabled;
                }
                if let Some(port) = req.port {
                    next.port = port;
                }
                if let Some(token) = req.token {
                    next.token = token;
                }
                if let Some(v) = req.max_series {
                    next.limits.max_series =
                        clamp_usize(Some(v), 1, MAX_SERIES_CAP, DEFAULT_MAX_SERIES);
                }
                if let Some(v) = req.max_points {
                    next.limits.max_points =
                        clamp_usize(Some(v), 1, MAX_POINTS_CAP, DEFAULT_MAX_POINTS);
                }
                if let Some(v) = req.max_logs {
                    next.limits.max_logs = clamp_usize(Some(v), 0, MAX_LOGS_CAP, DEFAULT_MAX_LOGS);
                }
                if let Some(v) = req.max_spans {
                    next.limits.max_spans =
                        clamp_usize(Some(v), 0, MAX_SPANS_CAP, DEFAULT_MAX_SPANS);
                }
                self.apply_config_locked(&mut lc, &call, next).await;

                let (listening_port, error) = {
                    let recv = self
                        .shared
                        .receiver
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    (recv.listening_port, recv.error.clone())
                };
                Some(
                    serde_json::to_vec(&ConfigureResponse {
                        ok: true,
                        listening_port,
                        error,
                    })
                    .map(|payload| ServiceCallReply { payload })
                    .map_err(|err| format!("encode_failed: {err}")),
                )
            }
            "reset" => {
                self.ensure_initialized(&call).await;
                self.shared
                    .store
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .reset();
                self.shared.cancel_stale_deadline();
                self.shared.push_state(&call);
                self.shared.push_values(&call);
                Some(
                    serde_json::to_vec(&OkResponse { ok: true })
                        .map(|payload| ServiceCallReply { payload })
                        .map_err(|err| format!("encode_failed: {err}")),
                )
            }
            other => Some(Err(format!("unknown telemetry.v1 method: {other}"))),
        }
    }

    async fn doctor_check(&self, call: CallCtx) -> DoctorCheckReply {
        self.ensure_initialized(&call).await;
        let (enabled, listening_port, error) = {
            let recv = self
                .shared
                .receiver
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            (recv.config.enabled, recv.listening_port, recv.error.clone())
        };
        if let Some(err) = error {
            return DoctorCheckReply {
                status: DoctorStatus::Warn,
                checks: vec![DoctorCheckEntry {
                    name: "receiver".to_owned(),
                    status: DoctorStatus::Warn,
                    detail: Some(format!("OTLP receiver error: {err}")),
                }],
            };
        }
        let detail = if enabled {
            listening_port.map(|p| format!("listening on http://127.0.0.1:{p}"))
        } else {
            Some("receiver disabled".to_owned())
        };
        DoctorCheckReply {
            status: DoctorStatus::Ok,
            checks: vec![DoctorCheckEntry {
                name: "receiver".to_owned(),
                status: DoctorStatus::Ok,
                detail,
            }],
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::testing::{TestHarness, WireHarness};
    use flash_plugin::{
        BinaryDecode, BinaryEncode, Frame, LogLevel, MethodTag, PluginMountParams,
        ServiceCallContext, StateSetPayload, constants,
    };
    use serde_json::{Value, json};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpStream;

    fn service_params(service: &str, method: &str, payload: Vec<u8>) -> ServiceCallParams {
        ServiceCallParams {
            service: service.to_owned(),
            method: method.to_owned(),
            payload,
            context: ServiceCallContext {
                origin: "host".to_owned(),
                call_chain: Vec::new(),
                depth: 0,
                deadline_ns: 0,
                confirmed_token: None,
                taint: Vec::new(),
            },
        }
    }

    fn drain_raw_state(harness: &mut TestHarness, target_key: &str) -> Vec<BinaryValue> {
        harness
            .drain()
            .into_iter()
            .filter_map(|frame| match frame {
                Frame::StateSet(StateSetPayload::Raw { key, value }) if key == target_key => {
                    Some(value)
                }
                _ => None,
            })
            .collect()
    }

    async fn http_post_raw(port: u16, raw_request: &[u8]) -> String {
        let mut stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        stream.write_all(raw_request).await.unwrap();
        stream.flush().await.unwrap();
        let mut buf = Vec::new();
        stream.read_to_end(&mut buf).await.unwrap();
        String::from_utf8(buf).unwrap()
    }

    #[tokio::test]
    async fn live_loopback_listener_service_calls_and_raw_state() {
        let mut harness = TestHarness::with_json_config(
            PLUGIN_ID,
            json!({
                "enabled": true,
                "port": 0,
                "token": "",
                "max_series": 100,
                "max_points": 10,
                "max_logs": 50,
                "max_spans": 50
            }),
        );
        let plugin = TelemetryPlugin::new();
        plugin.on_start(harness.context()).await;

        let states = drain_raw_state(&mut harness, RAW_STATE_KEY);
        let initial = states.last().expect("telemetry:state emitted on_start");
        let port = initial
            .get("listening_port")
            .and_then(BinaryValue::as_i64)
            .expect("listening port bound") as u16;
        assert!(port > 0);
        assert_eq!(initial.get("error"), Some(&BinaryValue::Null));

        // Observe a metric before POSTing it
        let obs_reply = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(
                    SERVICE_INTERFACE,
                    "observe",
                    serde_json::to_vec(&json!({
                        "keys": [
                            "flash.otel:my.gauge",
                            "flash.otel.total:my.counter[my.counter.attr=some value]"
                        ]
                    }))
                    .unwrap(),
                ),
            )
            .await
            .unwrap()
            .unwrap();
        let obs_json: Value = serde_json::from_slice(&obs_reply.payload).unwrap();
        assert_eq!(obs_json["ok"], true);
        assert_eq!(obs_json["values"], json!({}));

        // Live HTTP POST to /v1/metrics on 127.0.0.1:<port>
        let body = include_bytes!("../../../Tests/TelemetryFixtures/metrics.json");
        let mut raw = format!(
            "POST /v1/metrics HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n",
            body.len()
        )
        .into_bytes();
        raw.extend_from_slice(body);
        let response = http_post_raw(port, &raw).await;
        assert!(response.starts_with("HTTP/1.1 200 OK\r\n"), "{response}");
        assert!(response.ends_with("{}"), "{response}");

        // Live chunked + Expect: 100-continue POST to /v1/logs
        let log_body = include_bytes!("../../../Tests/TelemetryFixtures/logs.json");
        {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
            let head = format!(
                "POST /v1/logs HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nExpect: 100-continue\r\n\r\n"
            );
            stream.write_all(head.as_bytes()).await.unwrap();
            let mut interim = [0u8; 64];
            let n = stream.read(&mut interim).await.unwrap();
            assert_eq!(&interim[..n], b"HTTP/1.1 100 Continue\r\n\r\n");
            let mut chunk = format!("{:x}\r\n", log_body.len()).into_bytes();
            chunk.extend_from_slice(log_body);
            chunk.extend_from_slice(b"\r\n0\r\n\r\n");
            stream.write_all(&chunk).await.unwrap();
            let mut resp = Vec::new();
            stream.read_to_end(&mut resp).await.unwrap();
            let resp_text = String::from_utf8(resp).unwrap();
            assert!(resp_text.starts_with("HTTP/1.1 200 OK\r\n"), "{resp_text}");
        }

        // Verify telemetry:values raw state was pushed with formatted values
        let frames = harness.drain();
        let last_values = frames
            .iter()
            .rev()
            .find_map(|f| match f {
                Frame::StateSet(StateSetPayload::Raw { key, value }) if key == RAW_VALUES_KEY => {
                    Some(value)
                }
                _ => None,
            })
            .expect("telemetry:values emitted on ingest");
        assert_eq!(
            last_values
                .get("flash.otel:my.gauge")
                .and_then(BinaryValue::as_str),
            Some("10")
        );
        assert_eq!(
            last_values
                .get("flash.otel.total:my.counter[my.counter.attr=some value]")
                .and_then(BinaryValue::as_str),
            Some("5")
        );

        // Verify snapshot service call returns exact /api/telemetry shape
        let snap_reply = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(SERVICE_INTERFACE_QUALIFIED, "snapshot", Vec::new()),
            )
            .await
            .unwrap()
            .unwrap();
        let snap: Value = serde_json::from_slice(&snap_reply.payload).unwrap();
        assert_eq!(snap["metrics"].as_array().unwrap().len(), 4);
        assert_eq!(snap["logs"].as_array().unwrap().len(), 1);
        assert_eq!(snap["limits"]["max_series"], 100);

        // Live token update via configure does NOT drop the listener!
        let cfg_reply = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(
                    SERVICE_INTERFACE,
                    "configure",
                    serde_json::to_vec(&json!({ "token": "secret123" })).unwrap(),
                ),
            )
            .await
            .unwrap()
            .unwrap();
        let cfg_json: Value = serde_json::from_slice(&cfg_reply.payload).unwrap();
        assert_eq!(cfg_json["listening_port"], port);

        // Request without token now gets 401 and increments refused["401"]
        let unauth = format!(
            "POST /v1/metrics HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}"
        );
        let resp_401 = http_post_raw(port, unauth.as_bytes()).await;
        assert!(
            resp_401.starts_with("HTTP/1.1 401 Unauthorized\r\n"),
            "{resp_401}"
        );

        let states = drain_raw_state(&mut harness, RAW_STATE_KEY);
        let after_401 = states.last().unwrap();
        assert_eq!(
            after_401
                .get("refused")
                .and_then(|m| m.get("401"))
                .and_then(BinaryValue::as_i64),
            Some(1)
        );

        // Record local metric (only_if_observed skips unobserved, records observed)
        let rec_skip = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(
                    SERVICE_INTERFACE,
                    "record",
                    serde_json::to_vec(&json!({
                        "name": "unobserved.metric",
                        "kind": "gauge",
                        "value": 99.0,
                        "only_if_observed": true
                    }))
                    .unwrap(),
                ),
            )
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            serde_json::from_slice::<Value>(&rec_skip.payload).unwrap()["ok"],
            true
        );

        let rec_ok = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(
                    SERVICE_INTERFACE,
                    "record",
                    serde_json::to_vec(&json!({
                        "name": "my.gauge",
                        "kind": "gauge",
                        "value": 77.5,
                        "attributes": { "env": "test" }
                    }))
                    .unwrap(),
                ),
            )
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            serde_json::from_slice::<Value>(&rec_ok.payload).unwrap()["ok"],
            true
        );

        // Reset clears store and pushes empty telemetry:values
        let reset_reply = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(SERVICE_INTERFACE, "reset", Vec::new()),
            )
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            serde_json::from_slice::<Value>(&reset_reply.payload).unwrap()["ok"],
            true
        );
        let reset_values = drain_raw_state(&mut harness, RAW_VALUES_KEY);
        assert_eq!(reset_values.last(), Some(&BinaryValue::empty_map()));

        // Toggling enabled off stops listener and clears listening_port
        let off_reply = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(
                    SERVICE_INTERFACE,
                    "configure",
                    serde_json::to_vec(&json!({ "enabled": false })).unwrap(),
                ),
            )
            .await
            .unwrap()
            .unwrap();
        let off_json: Value = serde_json::from_slice(&off_reply.payload).unwrap();
        assert!(off_json["listening_port"].is_null());

        plugin.on_shutdown(harness.context()).await;
    }

    #[tokio::test]
    async fn staleness_timer_arms_on_host_clock_and_drops_rate_to_zero() {
        let now = Arc::new(StdMutex::new(1_000.0_f64));
        let wall_ns = Arc::new(StdMutex::new(1_800_000_000_000_000_000_u64));
        let now_c = Arc::clone(&now);
        let wall_c = Arc::clone(&wall_ns);
        let plugin = TelemetryPlugin::with_clocks(
            Arc::new(move || *now_c.lock().unwrap()),
            Arc::new(move || *wall_c.lock().unwrap()),
        );
        let mut harness = TestHarness::new(PLUGIN_ID);
        plugin.on_start(harness.context()).await;
        harness.drain();

        // Observe rate of a counter
        plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(
                    SERVICE_INTERFACE,
                    "observe",
                    serde_json::to_vec(&json!({ "keys": ["flash.otel.rate:req.count"] })).unwrap(),
                ),
            )
            .await
            .unwrap()
            .unwrap();

        // Record two counter increments 10 seconds apart
        plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(
                    SERVICE_INTERFACE,
                    "record",
                    serde_json::to_vec(&json!({
                        "name": "req.count",
                        "kind": "counter",
                        "value": 10.0
                    }))
                    .unwrap(),
                ),
            )
            .await
            .unwrap()
            .unwrap();

        *now.lock().unwrap() += 10.0;
        *wall_ns.lock().unwrap() += 10_000_000_000;
        plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(
                    SERVICE_INTERFACE,
                    "record",
                    serde_json::to_vec(&json!({
                        "name": "req.count",
                        "kind": "counter",
                        "value": 20.0
                    }))
                    .unwrap(),
                ),
            )
            .await
            .unwrap()
            .unwrap();

        let frames = harness.drain();
        let last_values = frames
            .iter()
            .rev()
            .find_map(|f| match f {
                Frame::StateSet(StateSetPayload::Raw { key, value }) if key == RAW_VALUES_KEY => {
                    Some(value)
                }
                _ => None,
            })
            .unwrap();
        assert_eq!(
            last_values
                .get("flash.otel.rate:req.count")
                .and_then(BinaryValue::as_str),
            Some("2")
        );

        let timer_name = frames
            .iter()
            .rev()
            .find_map(|f| match f {
                Frame::StateSet(StateSetPayload::Timers { registrations }) => {
                    registrations.keys().next().cloned()
                }
                _ => None,
            })
            .expect("staleness timer armed on host clock");

        // Advance past quiet threshold (2.5 * 10s = 25s) and deliver host poll tick
        *now.lock().unwrap() += 26.0;
        assert!(harness.deliver_timer_tick(&timer_name));
        let frame = harness.next_frame().await.expect("values frame after tick");
        let Frame::StateSet(StateSetPayload::Raw { key, value }) = frame else {
            panic!("expected telemetry:values frame, got {frame:?}");
        };
        assert_eq!(key, RAW_VALUES_KEY);
        assert_eq!(
            value
                .get("flash.otel.rate:req.count")
                .and_then(BinaryValue::as_str),
            Some("0")
        );
    }

    #[tokio::test]
    async fn wire_harness_mount_and_service_call() {
        let mut wire = WireHarness::standalone(TelemetryPlugin::new());
        let mount = PluginMountParams {
            protocol_version: constants::PROTOCOL_VERSION,
            log_level: LogLevel::Warn,
            config: Some(BTreeMap::from([
                ("enabled".to_owned(), BinaryValue::Bool(false)),
                ("port".to_owned(), BinaryValue::Int(0)),
            ])),
            host_context: None,
            snapshot: None,
        };
        wire.send(&Frame::Call {
            id: 1,
            method: MethodTag::PluginMount,
            deadline_ms: Some(2000),
            trace: None,
            params: mount.encode_binary(),
        })
        .await;
        let reply = wire.recv_reply(1).await;
        assert!(matches!(reply, Frame::ReplyOk { id: 1, .. }));

        // Invoke telemetry.v1 record + snapshot over framed binary protocol
        let rec = service_params(
            SERVICE_INTERFACE,
            "record",
            serde_json::to_vec(&json!({
                "name": "wire.test",
                "kind": "gauge",
                "value": 12.5
            }))
            .unwrap(),
        );
        wire.send(&Frame::Call {
            id: 2,
            method: MethodTag::ServiceCall,
            deadline_ms: Some(2000),
            trace: None,
            params: rec.encode_binary(),
        })
        .await;
        let rec_reply = wire.recv_reply(2).await;
        assert!(matches!(rec_reply, Frame::ReplyOk { id: 2, .. }));

        let snap = service_params(SERVICE_INTERFACE, "snapshot", Vec::new());
        wire.send(&Frame::Call {
            id: 3,
            method: MethodTag::ServiceCall,
            deadline_ms: Some(2000),
            trace: None,
            params: snap.encode_binary(),
        })
        .await;
        let Frame::ReplyOk { payload, .. } = wire.recv_reply(3).await else {
            panic!("expected snapshot ReplyOk");
        };
        let sc_reply = ServiceCallReply::decode_binary(&payload).unwrap();
        let body: Value = serde_json::from_slice(&sc_reply.payload).unwrap();
        assert_eq!(body["metrics"][0]["name"], "wire.test");
        assert_eq!(body["metrics"][0]["series"][0]["latest"], 12.5);

        wire.close().await;
    }

    #[tokio::test]
    async fn config_changes_rebind_preserve_and_reset_cleanly() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        let plugin = TelemetryPlugin::new();
        plugin.on_start(harness.context()).await;
        let states = drain_raw_state(&mut harness, RAW_STATE_KEY);
        assert_eq!(
            states.last().unwrap().get("listening_port"),
            Some(&BinaryValue::Null)
        );

        // Invalid port sets error
        plugin
            .on_config(
                harness.context(),
                BTreeMap::from([
                    ("enabled".to_owned(), BinaryValue::Bool(true)),
                    ("port".to_owned(), BinaryValue::Int(70_000)),
                ]),
            )
            .await;
        let states = drain_raw_state(&mut harness, RAW_STATE_KEY);
        assert_eq!(
            states.last().unwrap().get("listening_port"),
            Some(&BinaryValue::Null)
        );
        assert!(
            states
                .last()
                .unwrap()
                .get("error")
                .and_then(BinaryValue::as_str)
                .is_some_and(|e| e.contains("invalid port"))
        );

        // Enable on port 0
        plugin
            .on_config(
                harness.context(),
                BTreeMap::from([
                    ("enabled".to_owned(), BinaryValue::Bool(true)),
                    ("port".to_owned(), BinaryValue::Int(0)),
                    ("token".to_owned(), BinaryValue::String(String::new())),
                ]),
            )
            .await;
        let states = drain_raw_state(&mut harness, RAW_STATE_KEY);
        let port1 = states
            .last()
            .unwrap()
            .get("listening_port")
            .and_then(BinaryValue::as_i64)
            .unwrap() as u16;

        // Change token & limits only -> keeps exact same listening port!
        plugin
            .on_config(
                harness.context(),
                BTreeMap::from([
                    ("enabled".to_owned(), BinaryValue::Bool(true)),
                    ("port".to_owned(), BinaryValue::Int(0)),
                    ("token".to_owned(), BinaryValue::String("tok".to_owned())),
                    ("max_series".to_owned(), BinaryValue::Int(50)),
                ]),
            )
            .await;
        let states = drain_raw_state(&mut harness, RAW_STATE_KEY);
        let port2 = states
            .last()
            .unwrap()
            .get("listening_port")
            .and_then(BinaryValue::as_i64)
            .unwrap() as u16;
        assert_eq!(port1, port2);

        // Record a metric, then disable -> store resets
        plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(
                    SERVICE_INTERFACE,
                    "record",
                    serde_json::to_vec(&json!({
                        "name": "ephemeral.metric",
                        "kind": "gauge",
                        "value": 1.0
                    }))
                    .unwrap(),
                ),
            )
            .await
            .unwrap()
            .unwrap();
        plugin
            .on_config(
                harness.context(),
                BTreeMap::from([("enabled".to_owned(), BinaryValue::Bool(false))]),
            )
            .await;
        let states = drain_raw_state(&mut harness, RAW_STATE_KEY);
        assert_eq!(
            states.last().unwrap().get("listening_port"),
            Some(&BinaryValue::Null)
        );
        assert_eq!(
            states.last().unwrap().get("series"),
            Some(&BinaryValue::Int(0))
        );

        // Unknown service -> None; unknown method -> Err
        assert!(
            plugin
                .on_service_call(
                    harness.call_ctx(),
                    service_params("other.v1", "snapshot", Vec::new()),
                )
                .await
                .is_none()
        );
        assert!(
            plugin
                .on_service_call(
                    harness.call_ctx(),
                    service_params(SERVICE_INTERFACE, "nope", Vec::new()),
                )
                .await
                .unwrap()
                .is_err()
        );

        plugin.on_shutdown(harness.context()).await;
    }
}
