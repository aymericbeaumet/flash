//! Async standalone (`run`) and zero-Tokio blocking (`run_sync`) Protocol v1
//! runners with direct binary framing.

use std::collections::{BTreeMap, HashMap};
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{Notify, mpsc};

use crate::context::{ACTIVE_TRACE, CallCtx, CancelState, ConnectionHub, Context};
use crate::events::{Event, EventMailbox, host_events};
use crate::generated::{
    BinaryDecode, BinaryEncode, BinaryValue, DoctorCheckReply, DoctorStatus, Frame,
    HintsCollectParams, HintsCollectReply, HintsTextGridParams, HintsTextGridReply,
    HintsValidateParams, HintsValidateReply, Item, ItemsQueryParams, ItemsQueryReply, LogLevel,
    MethodTag, PerformParams, PingReply, PluginMountParams, PluginMountReply, PluginSnapshotReply,
    ReplyOutcome, ServiceCallParams, ServiceCallReply, constants,
};
use crate::helpers::PerformOutcome;
use crate::transport::{
    SyncTransport, open_async_transport, read_frame_async, write_batch_vectored,
};

type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

// ---------------------------------------------------------------------------
// Ergonomic async `Plugin` trait
// ---------------------------------------------------------------------------

/// Core async plugin trait for standalone zero-unsafe Rust plugins.
pub trait Plugin: Send + Sync + 'static {
    fn id(&self) -> &'static str;

    fn on_start(&self, _ctx: Context) -> impl Future<Output = ()> + Send {
        async {}
    }

    /// Optional state restore invoked right after `plugin.mount` delivers a
    /// reload snapshot from the prior generation, before `on_start`.
    fn on_restore(&self, _ctx: Context, _snapshot: Vec<u8>) -> impl Future<Output = ()> + Send {
        async {}
    }

    /// Optional bounded state export (`<= 256 KiB`) invoked by `plugin.snapshot`
    /// immediately before a blue-green reload.
    fn on_snapshot(&self, _ctx: Context) -> impl Future<Output = Option<Vec<u8>>> + Send {
        async { None }
    }

    fn on_event(&self, _ctx: Context, _event: Event) -> impl Future<Output = ()> + Send {
        async {}
    }

    fn on_config(
        &self,
        _ctx: Context,
        _config: BTreeMap<String, BinaryValue>,
    ) -> impl Future<Output = ()> + Send {
        async {}
    }

    fn on_observed(
        &self,
        _ctx: Context,
        _segments: Vec<String>,
    ) -> impl Future<Output = ()> + Send {
        async {}
    }

    /// Synchronous CPU-only per-keystroke evaluator (`items.query` with `source = None`).
    fn evaluate(&self, _query: &str) -> Vec<Item> {
        Vec::new()
    }

    /// Unified `items.query` handler. Defaults to calling [`Plugin::evaluate`]
    /// when `source` is `None`.
    fn query(
        &self,
        _call: CallCtx,
        params: ItemsQueryParams,
    ) -> impl Future<Output = Result<Vec<Item>, String>> + Send {
        let query = params.query;
        let is_evaluator = params.source.is_none();
        async move {
            if is_evaluator {
                Ok(self.evaluate(&query))
            } else {
                Ok(Vec::new())
            }
        }
    }

    fn hints(
        &self,
        _call: CallCtx,
        _params: HintsCollectParams,
    ) -> impl Future<Output = HintsCollectReply> + Send {
        async {
            HintsCollectReply {
                targets: Vec::new(),
                context_pid: None,
            }
        }
    }

    fn text_grid(
        &self,
        _call: CallCtx,
        _params: HintsTextGridParams,
    ) -> impl Future<Output = Option<HintsTextGridReply>> + Send {
        async { None }
    }

    /// Fast commit-time single-target revalidation (`hints.validate`).
    /// Returning `None` replies `reply_unhandled` so the host falls back to `hints.collect`.
    fn validate_hint(
        &self,
        _call: CallCtx,
        _params: HintsValidateParams,
    ) -> impl Future<Output = Option<HintsValidateReply>> + Send {
        async { None }
    }

    fn perform(
        &self,
        _call: CallCtx,
        _params: PerformParams,
    ) -> impl Future<Output = PerformOutcome> + Send {
        async { PerformOutcome::Unhandled }
    }

    /// Diagnostic self-check invoked by `flash resident doctor`.
    fn doctor_check(&self, _call: CallCtx) -> impl Future<Output = DoctorCheckReply> + Send {
        async {
            DoctorCheckReply {
                status: DoctorStatus::Ok,
                checks: Vec::new(),
            }
        }
    }

    /// Host-mediated peer service handler (`service.call`).
    /// Returning `None` replies `reply_unhandled`.
    fn on_service_call(
        &self,
        _call: CallCtx,
        _params: ServiceCallParams,
    ) -> impl Future<Output = Option<Result<ServiceCallReply, String>>> + Send {
        async { None }
    }

    fn on_shutdown(&self, _ctx: Context) -> impl Future<Output = ()> + Send {
        async {}
    }
}

pub(crate) trait DynPlugin: Send + Sync + 'static {
    fn id(&self) -> &'static str;
    fn on_start(&self, ctx: Context) -> BoxFuture<'_, ()>;
    fn on_restore(&self, ctx: Context, snapshot: Vec<u8>) -> BoxFuture<'_, ()>;
    fn on_snapshot(&self, ctx: Context) -> BoxFuture<'_, Option<Vec<u8>>>;
    fn on_event(&self, ctx: Context, event: Event) -> BoxFuture<'_, ()>;
    fn on_config(&self, ctx: Context, config: BTreeMap<String, BinaryValue>) -> BoxFuture<'_, ()>;
    fn on_observed(&self, ctx: Context, segments: Vec<String>) -> BoxFuture<'_, ()>;
    fn query(
        &self,
        call: CallCtx,
        params: ItemsQueryParams,
    ) -> BoxFuture<'_, Result<Vec<Item>, String>>;
    fn hints(&self, call: CallCtx, params: HintsCollectParams) -> BoxFuture<'_, HintsCollectReply>;
    fn text_grid(
        &self,
        call: CallCtx,
        params: HintsTextGridParams,
    ) -> BoxFuture<'_, Option<HintsTextGridReply>>;
    fn validate_hint(
        &self,
        call: CallCtx,
        params: HintsValidateParams,
    ) -> BoxFuture<'_, Option<HintsValidateReply>>;
    fn perform(&self, call: CallCtx, params: PerformParams) -> BoxFuture<'_, PerformOutcome>;
    fn doctor_check(&self, call: CallCtx) -> BoxFuture<'_, DoctorCheckReply>;
    fn on_service_call(
        &self,
        call: CallCtx,
        params: ServiceCallParams,
    ) -> BoxFuture<'_, Option<Result<ServiceCallReply, String>>>;
    fn on_shutdown(&self, ctx: Context) -> BoxFuture<'_, ()>;
}

pub(crate) struct ErasedPlugin<P>(pub(crate) P);

impl<P: Plugin> DynPlugin for ErasedPlugin<P> {
    fn id(&self) -> &'static str {
        self.0.id()
    }
    fn on_start(&self, ctx: Context) -> BoxFuture<'_, ()> {
        Box::pin(self.0.on_start(ctx))
    }
    fn on_restore(&self, ctx: Context, snapshot: Vec<u8>) -> BoxFuture<'_, ()> {
        Box::pin(self.0.on_restore(ctx, snapshot))
    }
    fn on_snapshot(&self, ctx: Context) -> BoxFuture<'_, Option<Vec<u8>>> {
        Box::pin(self.0.on_snapshot(ctx))
    }
    fn on_event(&self, ctx: Context, event: Event) -> BoxFuture<'_, ()> {
        Box::pin(self.0.on_event(ctx, event))
    }
    fn on_config(&self, ctx: Context, config: BTreeMap<String, BinaryValue>) -> BoxFuture<'_, ()> {
        Box::pin(self.0.on_config(ctx, config))
    }
    fn on_observed(&self, ctx: Context, segments: Vec<String>) -> BoxFuture<'_, ()> {
        Box::pin(self.0.on_observed(ctx, segments))
    }
    fn query(
        &self,
        call: CallCtx,
        params: ItemsQueryParams,
    ) -> BoxFuture<'_, Result<Vec<Item>, String>> {
        Box::pin(self.0.query(call, params))
    }
    fn hints(&self, call: CallCtx, params: HintsCollectParams) -> BoxFuture<'_, HintsCollectReply> {
        Box::pin(self.0.hints(call, params))
    }
    fn text_grid(
        &self,
        call: CallCtx,
        params: HintsTextGridParams,
    ) -> BoxFuture<'_, Option<HintsTextGridReply>> {
        Box::pin(self.0.text_grid(call, params))
    }
    fn validate_hint(
        &self,
        call: CallCtx,
        params: HintsValidateParams,
    ) -> BoxFuture<'_, Option<HintsValidateReply>> {
        Box::pin(self.0.validate_hint(call, params))
    }
    fn perform(&self, call: CallCtx, params: PerformParams) -> BoxFuture<'_, PerformOutcome> {
        Box::pin(self.0.perform(call, params))
    }
    fn doctor_check(&self, call: CallCtx) -> BoxFuture<'_, DoctorCheckReply> {
        Box::pin(self.0.doctor_check(call))
    }
    fn on_service_call(
        &self,
        call: CallCtx,
        params: ServiceCallParams,
    ) -> BoxFuture<'_, Option<Result<ServiceCallReply, String>>> {
        Box::pin(self.0.on_service_call(call, params))
    }
    fn on_shutdown(&self, ctx: Context) -> BoxFuture<'_, ()> {
        Box::pin(self.0.on_shutdown(ctx))
    }
}

// ---------------------------------------------------------------------------
// Public entry point (`run`)
// ---------------------------------------------------------------------------

fn build_tokio_runtime() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("tokio runtime")
}

/// Run a standalone plugin process connecting to `FLASH_PLUGIN_SOCK`.
pub fn run<P: Plugin>(plugin: P) -> ! {
    let rt = build_tokio_runtime();
    let data_dir = standalone_data_dir(plugin.id());
    let code = rt.block_on(async move {
        let Ok((reader, writer)) = open_async_transport().await else {
            return 1;
        };
        let erased: Arc<dyn DynPlugin> = Arc::new(ErasedPlugin(plugin));
        serve_connection(reader, writer, erased, data_dir).await;
        0
    });
    std::process::exit(code)
}

fn standalone_data_dir(id: &str) -> PathBuf {
    if let Ok(dir) = std::env::var("FLASH_PLUGIN_DATA_DIR")
        && !dir.trim().is_empty()
    {
        return PathBuf::from(dir);
    }
    if let Ok(root) = std::env::var("FLASH_PLUGIN_DATA_ROOT")
        && !root.trim().is_empty()
    {
        return PathBuf::from(root).join(id);
    }
    std::env::temp_dir().join(format!("flash-plugin-{id}"))
}

// ---------------------------------------------------------------------------
// Core async connection loop (shared by standalone binaries and WireHarness)
// ---------------------------------------------------------------------------

struct ActiveInstance {
    plugin: Arc<dyn DynPlugin>,
    ctx: Context,
    mailbox: Arc<Mutex<EventMailbox>>,
    mailbox_notify: Arc<Notify>,
    event_task: tokio::task::JoinHandle<()>,
    in_flight: Arc<Mutex<HashMap<u64, Arc<CancelState>>>>,
}

impl ActiveInstance {
    fn spawn(plugin: Arc<dyn DynPlugin>, ctx: Context) -> Arc<Self> {
        let mailbox = Arc::new(Mutex::new(EventMailbox::new()));
        let mailbox_notify = Arc::new(Notify::new());
        let mb = Arc::clone(&mailbox);
        let notify = Arc::clone(&mailbox_notify);
        let p = Arc::clone(&plugin);
        let c = ctx.clone();
        let event_task = tokio::spawn(async move {
            loop {
                let next = mb.lock().unwrap_or_else(|e| e.into_inner()).pop();
                let Some(event) = next else {
                    notify.notified().await;
                    continue;
                };
                if event.name == host_events::CONFIG_CHANGED {
                    if let Some(map) = event.payload.as_map() {
                        c.replace_config(map.clone());
                        p.on_config(c.clone(), map.clone()).await;
                    }
                } else if event.name == host_events::STATUS_OBSERVED {
                    let segments = event.segments.clone().unwrap_or_default();
                    c.set_observed_segments(segments.clone());
                    p.on_observed(c.clone(), segments).await;
                }
                p.on_event(c.clone(), event).await;
            }
        });
        Arc::new(Self {
            plugin,
            ctx,
            mailbox,
            mailbox_notify,
            event_task,
            in_flight: Arc::new(Mutex::new(HashMap::new())),
        })
    }

    fn enqueue_event(&self, event: Event) {
        if event.name == host_events::LOG_LEVEL_CHANGED {
            if let Some(level_str) = event.payload.get("level").and_then(BinaryValue::as_str)
                && let Some(level) = parse_log_level(level_str)
            {
                self.ctx.set_log_level(level);
            }
            return;
        }
        if let Some(timer_name) = event.name.strip_prefix(constants::host_events::POLL_PREFIX) {
            self.ctx.deliver_timer_tick(timer_name);
            return;
        }
        self.ctx.apply_app_event(&event);
        self.mailbox
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(event);
        self.mailbox_notify.notify_one();
    }
}

fn parse_log_level(s: &str) -> Option<LogLevel> {
    match s {
        "off" => Some(LogLevel::Off),
        "error" => Some(LogLevel::Error),
        "warn" => Some(LogLevel::Warn),
        "info" => Some(LogLevel::Info),
        "debug" => Some(LogLevel::Debug),
        "trace" => Some(LogLevel::Trace),
        _ => None,
    }
}

pub(crate) async fn serve_connection<R, W>(
    mut reader: R,
    mut writer: W,
    plugin: Arc<dyn DynPlugin>,
    data_dir: PathBuf,
) where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let (tx, mut rx) = mpsc::channel::<Frame>(constants::transport_limits::PLUGIN_OUTBOUND_FRAMES);
    let hub = ConnectionHub::new(tx);
    let writer_shutdown = Arc::new(Notify::new());
    let writer_shutdown_rx = Arc::clone(&writer_shutdown);

    // Writer task: drains ready frames and flushes via vectored `writev`.
    // Exits promptly after `writer_shutdown` even if detached plugin tasks
    // still hold cloned `Context` handles referencing `tx`.
    let writer_task = tokio::spawn(async move {
        let mut batch = Vec::with_capacity(16);
        let mut shutting_down = false;
        loop {
            let first = if shutting_down {
                match rx.try_recv() {
                    Ok(frame) => frame,
                    Err(_) => break,
                }
            } else {
                tokio::select! {
                    biased;
                    maybe = rx.recv() => match maybe {
                        Some(frame) => frame,
                        None => break,
                    },
                    _ = writer_shutdown_rx.notified() => {
                        shutting_down = true;
                        continue;
                    }
                }
            };
            batch.clear();
            let mut batch_bytes = 0usize;
            if let Ok(parts) = first.encode_parts() {
                batch_bytes += parts.1.len();
                batch.push(parts);
            }
            while batch.len() < 16
                && batch_bytes < constants::transport_limits::PLUGIN_OUTBOUND_BYTES / 4
            {
                match rx.try_recv() {
                    Ok(frame) => {
                        if let Ok(parts) = frame.encode_parts() {
                            batch_bytes += parts.1.len();
                            batch.push(parts);
                        }
                    }
                    Err(_) => break,
                }
            }
            if write_batch_vectored(&mut writer, &batch).await.is_err() {
                break;
            }
        }
    });

    let mut active: Option<Arc<ActiveInstance>> = None;

    while let Ok(Some(frame)) = read_frame_async(&mut reader).await {
        match frame {
            Frame::Call {
                id,
                method,
                deadline_ms,
                trace,
                params,
            } => {
                if method == MethodTag::PluginMount {
                    handle_mount(id, params, &plugin, &data_dir, &hub, &mut active).await;
                    continue;
                }

                if method == MethodTag::Ping {
                    let payload = PingReply { ok: true }.encode_binary();
                    send_reply(&hub, id, method, ReplyOutcome::Ok(payload)).await;
                    continue;
                }

                let Some(inst) = active.as_ref() else {
                    send_reply(
                        &hub,
                        id,
                        method,
                        ReplyOutcome::Error(format!("plugin not mounted: {}", plugin.id())),
                    )
                    .await;
                    continue;
                };

                dispatch_call(
                    Arc::clone(inst),
                    Arc::clone(&hub),
                    id,
                    method,
                    params,
                    deadline_ms,
                    trace,
                )
                .await;
            }
            Frame::Cancel { id } => {
                if let Some(inst) = active.as_ref()
                    && let Some(cancel) = inst
                        .in_flight
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .get(&id)
                        .cloned()
                {
                    cancel.cancel();
                }
            }
            Frame::ReplyOk { id, payload, .. } => {
                hub.settle_host_reply(id, ReplyOutcome::Ok(payload));
            }
            Frame::ReplyUnhandled { id, .. } => {
                hub.settle_host_reply(id, ReplyOutcome::Unhandled);
            }
            Frame::ReplyError { id, message, .. } => {
                hub.settle_host_reply(id, ReplyOutcome::Error(message));
            }
            Frame::Event { name, payload } => {
                if let Some(inst) = active.as_ref() {
                    inst.enqueue_event(Event::from_wire(name, payload));
                }
            }
            _ => {}
        }
    }

    // Graceful shutdown on EOF: cancel host calls and run `on_shutdown`.
    hub.abandon_host_calls();
    let shutdown_grace = Duration::from_millis(constants::deadlines_ms::SHUTDOWN_GRACE as u64);
    if let Some(inst) = active.take() {
        inst.event_task.abort();
        let cancel_list: Vec<_> = inst
            .in_flight
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .cloned()
            .collect();
        for c in cancel_list {
            c.cancel();
        }
        let _ =
            tokio::time::timeout(shutdown_grace, inst.plugin.on_shutdown(inst.ctx.clone())).await;
        inst.ctx.inner.clock.clear();
    }
    drop(hub);
    writer_shutdown.notify_one();
    let _ = tokio::time::timeout(shutdown_grace, writer_task).await;
}

async fn handle_mount(
    id: u64,
    params: Vec<u8>,
    plugin: &Arc<dyn DynPlugin>,
    data_dir: &Path,
    hub: &Arc<ConnectionHub>,
    active: &mut Option<Arc<ActiveInstance>>,
) {
    let parsed = match PluginMountParams::decode_binary(&params) {
        Ok(p) => p,
        Err(err) => {
            send_reply(
                hub,
                id,
                MethodTag::PluginMount,
                ReplyOutcome::Error(err.to_string()),
            )
            .await;
            return;
        }
    };
    if parsed.protocol_version != constants::PROTOCOL_VERSION {
        send_reply(
            hub,
            id,
            MethodTag::PluginMount,
            ReplyOutcome::Error(format!(
                "protocol version mismatch: host v{}, plugin v{}",
                parsed.protocol_version,
                constants::PROTOCOL_VERSION
            )),
        )
        .await;
        return;
    }
    if active.is_some() {
        send_reply(
            hub,
            id,
            MethodTag::PluginMount,
            ReplyOutcome::Error(constants::errors::MOUNT_REPEATED.to_owned()),
        )
        .await;
        return;
    }

    let pid = plugin.id().to_owned();
    let ctx = Context::new(
        pid.clone(),
        Arc::clone(hub),
        parsed.log_level,
        data_dir.to_path_buf(),
        parsed.config.unwrap_or_default(),
        parsed.host_context.unwrap_or_default(),
    );
    let inst = ActiveInstance::spawn(Arc::clone(plugin), ctx.clone());
    *active = Some(Arc::clone(&inst));

    if let Some(snapshot) = parsed.snapshot {
        inst.plugin.on_restore(ctx.clone(), snapshot).await;
    }

    let reply = PluginMountReply {
        ok: true,
        protocol_version: constants::PROTOCOL_VERSION,
        plugin_id: pid,
    };
    send_reply(
        hub,
        id,
        MethodTag::PluginMount,
        ReplyOutcome::Ok(reply.encode_binary()),
    )
    .await;

    tokio::spawn(async move {
        inst.plugin.on_start(ctx).await;
    });
}

async fn dispatch_call(
    inst: Arc<ActiveInstance>,
    hub: Arc<ConnectionHub>,
    id: u64,
    method: MethodTag,
    params: Vec<u8>,
    deadline_ms: Option<u64>,
    trace: Option<String>,
) {
    let cancel = CancelState::new();
    let capacity_exceeded = {
        let mut table = inst.in_flight.lock().unwrap_or_else(|e| e.into_inner());
        if table.len() >= constants::transport_limits::PLUGIN_REQUESTS {
            true
        } else {
            table.insert(id, Arc::clone(&cancel));
            false
        }
    };
    if capacity_exceeded {
        send_reply(
            &hub,
            id,
            method,
            ReplyOutcome::Error(constants::errors::REQUEST_CAPACITY.to_owned()),
        )
        .await;
        return;
    }

    let deadline = deadline_ms.map(|ms| Instant::now() + Duration::from_millis(ms));
    let call_ctx = CallCtx::new(
        inst.ctx.clone(),
        Arc::clone(&cancel),
        trace.clone(),
        deadline,
    );

    tokio::spawn(async move {
        let outcome = ACTIVE_TRACE
            .scope(trace, async {
                let fut = execute_method(&inst.plugin, call_ctx, method, &params);
                if let Some(ms) = deadline_ms {
                    match tokio::time::timeout(Duration::from_millis(ms), fut).await {
                        Ok(outcome) => outcome,
                        Err(_) => {
                            cancel.cancel();
                            ReplyOutcome::Error(constants::errors::DEADLINE_EXCEEDED.to_owned())
                        }
                    }
                } else {
                    fut.await
                }
            })
            .await;

        inst.in_flight
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&id);

        send_reply(&hub, id, method, outcome).await;
    });
}

pub(crate) async fn execute_method(
    plugin: &Arc<dyn DynPlugin>,
    call: CallCtx,
    method: MethodTag,
    params: &[u8],
) -> ReplyOutcome {
    match method {
        MethodTag::ItemsQuery => match ItemsQueryParams::decode_binary(params) {
            Ok(p) => match plugin.query(call, p).await {
                Ok(items) => ReplyOutcome::Ok(ItemsQueryReply { items }.encode_binary()),
                Err(message) => ReplyOutcome::Error(message),
            },
            Err(e) => ReplyOutcome::Error(e.to_string()),
        },
        MethodTag::HintsCollect => match HintsCollectParams::decode_binary(params) {
            Ok(p) => ReplyOutcome::Ok(plugin.hints(call, p).await.encode_binary()),
            Err(e) => ReplyOutcome::Error(e.to_string()),
        },
        MethodTag::HintsTextGrid => match HintsTextGridParams::decode_binary(params) {
            Ok(p) => match plugin.text_grid(call, p).await {
                Some(grid) => ReplyOutcome::Ok(grid.encode_binary()),
                None => ReplyOutcome::Unhandled,
            },
            Err(e) => ReplyOutcome::Error(e.to_string()),
        },
        MethodTag::HintsValidate => match HintsValidateParams::decode_binary(params) {
            Ok(p) => match plugin.validate_hint(call, p).await {
                Some(reply) => ReplyOutcome::Ok(reply.encode_binary()),
                None => ReplyOutcome::Unhandled,
            },
            Err(e) => ReplyOutcome::Error(e.to_string()),
        },
        MethodTag::Perform => match PerformParams::decode_binary(params) {
            Ok(p) => plugin.perform(call, p).await.into_reply_outcome(),
            Err(e) => ReplyOutcome::Error(e.to_string()),
        },
        MethodTag::PluginSnapshot => {
            if !params.is_empty() {
                return ReplyOutcome::Error("plugin.snapshot expects empty params".into());
            }
            let state = plugin.on_snapshot(call.ctx().clone()).await;
            if let Some(ref bytes) = state
                && bytes.len() > constants::quotas::SNAPSHOT_BYTES
            {
                return ReplyOutcome::Error(format!(
                    "snapshot exceeded {} bytes",
                    constants::quotas::SNAPSHOT_BYTES
                ));
            }
            ReplyOutcome::Ok(PluginSnapshotReply { state }.encode_binary())
        }
        MethodTag::DoctorCheck => {
            if !params.is_empty() {
                return ReplyOutcome::Error("doctor.check expects empty params".into());
            }
            ReplyOutcome::Ok(plugin.doctor_check(call).await.encode_binary())
        }
        MethodTag::ServiceCall => match ServiceCallParams::decode_binary(params) {
            Ok(p) => match plugin.on_service_call(call, p).await {
                Some(Ok(reply)) => ReplyOutcome::Ok(reply.encode_binary()),
                Some(Err(message)) => ReplyOutcome::Error(message),
                None => ReplyOutcome::Unhandled,
            },
            Err(e) => ReplyOutcome::Error(e.to_string()),
        },
        other => ReplyOutcome::Error(format!("unknown method: {}", other.wire_name())),
    }
}

async fn send_reply(hub: &Arc<ConnectionHub>, id: u64, method: MethodTag, outcome: ReplyOutcome) {
    let frame = match outcome {
        ReplyOutcome::Ok(payload) => Frame::ReplyOk {
            id,
            method,
            payload,
        },
        ReplyOutcome::Unhandled => Frame::ReplyUnhandled { id, method },
        ReplyOutcome::Error(message) => Frame::ReplyError {
            id,
            method,
            message,
        },
    };
    let _ = hub.send(frame).await;
}

// ---------------------------------------------------------------------------
// Zero-Tokio blocking runner (`SyncPlugin` + `run_sync`)
// ---------------------------------------------------------------------------

/// Blocking synchronous plugin trait requiring zero Tokio runtime overhead.
pub trait SyncPlugin: Send + Sync + 'static {
    fn id(&self) -> &'static str;
    fn on_start(&mut self, _config: &BTreeMap<String, BinaryValue>) {}
    fn on_event(&mut self, _event: Event) {}
    fn evaluate(&self, _query: &str) -> Vec<Item> {
        Vec::new()
    }
    fn query(&self, params: ItemsQueryParams) -> Result<Vec<Item>, String> {
        if params.source.is_none() {
            Ok(self.evaluate(&params.query))
        } else {
            Ok(Vec::new())
        }
    }
    fn perform(&mut self, _params: PerformParams) -> PerformOutcome {
        PerformOutcome::Unhandled
    }
    fn on_shutdown(&mut self) {}
}

/// Run a synchronous plugin over `FLASH_PLUGIN_SOCK` without initializing Tokio.
pub fn run_sync<P: SyncPlugin>(mut plugin: P) -> ! {
    let Ok(mut transport) = SyncTransport::open() else {
        std::process::exit(1);
    };
    serve_sync(&mut plugin, &mut transport);
    std::process::exit(0)
}

pub(crate) fn serve_sync<P: SyncPlugin>(plugin: &mut P, transport: &mut SyncTransport) {
    let mut mounted = false;
    while let Ok(Some(frame)) = transport.read_frame() {
        match frame {
            Frame::Call {
                id, method, params, ..
            } => {
                let outcome = match method {
                    MethodTag::PluginMount => {
                        if mounted {
                            ReplyOutcome::Error(constants::errors::MOUNT_REPEATED.to_owned())
                        } else {
                            match PluginMountParams::decode_binary(&params) {
                                Ok(p) if p.protocol_version == constants::PROTOCOL_VERSION => {
                                    mounted = true;
                                    let cfg = p.config.unwrap_or_default();
                                    let reply = PluginMountReply {
                                        ok: true,
                                        protocol_version: constants::PROTOCOL_VERSION,
                                        plugin_id: plugin.id().to_owned(),
                                    };
                                    let _ = transport.write_frame(&Frame::ReplyOk {
                                        id,
                                        method,
                                        payload: reply.encode_binary(),
                                    });
                                    plugin.on_start(&cfg);
                                    continue;
                                }
                                Ok(p) => ReplyOutcome::Error(format!(
                                    "protocol version mismatch: host v{}, plugin v{}",
                                    p.protocol_version,
                                    constants::PROTOCOL_VERSION
                                )),
                                Err(e) => ReplyOutcome::Error(e.to_string()),
                            }
                        }
                    }
                    MethodTag::Ping => ReplyOutcome::Ok(PingReply { ok: true }.encode_binary()),
                    MethodTag::ItemsQuery => match ItemsQueryParams::decode_binary(&params) {
                        Ok(p) => match plugin.query(p) {
                            Ok(items) => {
                                ReplyOutcome::Ok(ItemsQueryReply { items }.encode_binary())
                            }
                            Err(message) => ReplyOutcome::Error(message),
                        },
                        Err(e) => ReplyOutcome::Error(e.to_string()),
                    },
                    MethodTag::Perform => match PerformParams::decode_binary(&params) {
                        Ok(p) => plugin.perform(p).into_reply_outcome(),
                        Err(e) => ReplyOutcome::Error(e.to_string()),
                    },
                    MethodTag::DoctorCheck => ReplyOutcome::Ok(
                        DoctorCheckReply {
                            status: DoctorStatus::Ok,
                            checks: Vec::new(),
                        }
                        .encode_binary(),
                    ),
                    other => ReplyOutcome::Error(format!("unknown method: {}", other.wire_name())),
                };
                let reply_frame = match outcome {
                    ReplyOutcome::Ok(payload) => Frame::ReplyOk {
                        id,
                        method,
                        payload,
                    },
                    ReplyOutcome::Unhandled => Frame::ReplyUnhandled { id, method },
                    ReplyOutcome::Error(message) => Frame::ReplyError {
                        id,
                        method,
                        message,
                    },
                };
                if transport.write_frame(&reply_frame).is_err() {
                    break;
                }
            }
            Frame::Event { name, payload } => {
                plugin.on_event(Event::from_wire(name, payload));
            }
            _ => {}
        }
    }
    plugin.on_shutdown();
}

#[cfg(test)]
mod shutdown_tests {
    use super::*;
    use crate::generated::LogLevel;
    use crate::testing::WireHarness;

    struct DetachedTaskPlugin;

    impl Plugin for DetachedTaskPlugin {
        fn id(&self) -> &'static str {
            "detached"
        }

        async fn on_start(&self, ctx: Context) {
            tokio::spawn(async move {
                let _keep_ctx_alive = ctx;
                std::future::pending::<()>().await;
            });
        }
    }

    #[tokio::test]
    async fn eof_exits_promptly_even_when_detached_task_holds_context() {
        let mut harness = WireHarness::standalone(DetachedTaskPlugin);
        harness
            .send(&Frame::Call {
                id: 1,
                method: MethodTag::PluginMount,
                params: PluginMountParams {
                    protocol_version: constants::PROTOCOL_VERSION,
                    log_level: LogLevel::Info,
                    config: None,
                    snapshot: None,
                    host_context: None,
                }
                .encode_binary(),
                deadline_ms: None,
                trace: None,
            })
            .await;
        let reply = harness.recv_reply(1).await;
        assert!(matches!(reply, Frame::ReplyOk { .. }));
        tokio::task::yield_now().await;
        let started = std::time::Instant::now();
        harness.close().await;
        assert!(
            started.elapsed() < Duration::from_secs(1),
            "connection must terminate promptly on EOF even when a spawned task holds Context (took {:?})",
            started.elapsed()
        );
    }
}
