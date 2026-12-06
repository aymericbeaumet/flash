//! Standalone Protocol v1 wire probe exercising every surface (catalog state,
//! status, timers, dynamic subscriptions, evaluator query, hints, text_grid,
//! perform, cancel, host RPCs, and graceful shutdown) over 16-byte binary frames.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::{Value, json};

use flash_plugin::{
    AxSnapshotRequest, BinaryValue, CallCtx, CommandView, Context, Event, EventFilter, HintTarget,
    HintsCollectParams, HintsCollectReply, HintsTextGridParams, HintsTextGridReply, HostAeParams,
    HostFetchParams, HostOpenParams, Item, ItemBuilder, ItemExt, KeyChord, KeyModifier, LogLevel,
    PerformOutcome, PerformParams, Plugin, Rect, TERMINAL_LINK_ROLE, TextGridLine, TimerPriority,
};

const SOURCE: &str = "probe.items";
const TARGET_PID: i32 = 4242;

#[derive(Default)]
pub struct Probe {
    last_event: Arc<Mutex<String>>,
}

pub fn plugin() -> Probe {
    Probe::default()
}

fn record(state: &Mutex<String>, value: String) {
    *state.lock().unwrap_or_else(|e| e.into_inner()) = value;
}

fn timer_priority(name: &str) -> Option<TimerPriority> {
    match name {
        "high" => Some(TimerPriority::High),
        "normal" => Some(TimerPriority::Normal),
        "low" => Some(TimerPriority::Low),
        _ => None,
    }
}

fn parse_log_level(name: &str) -> LogLevel {
    match name {
        "error" => LogLevel::Error,
        "warn" => LogLevel::Warn,
        "debug" => LogLevel::Debug,
        "trace" => LogLevel::Trace,
        _ => LogLevel::Info,
    }
}

fn catalog(ctx: &Context) -> Vec<Item> {
    if ctx
        .config_value("probe")
        .and_then(|v| v.get("empty_catalog").and_then(BinaryValue::as_bool))
        == Some(true)
    {
        return Vec::new();
    }
    vec![
        ItemBuilder::new("alpha", "alpha")
            .source(SOURCE)
            .metadata("k", "v1")
            .build(),
        ItemBuilder::new("beta", "béta ⚡ 名前")
            .source(SOURCE)
            .build(),
        ItemBuilder::new("gamma", "gamma")
            .source(SOURCE)
            .url("https://example.com/g")
            .open_url_effect("https://example.com/g")
            .build(),
    ]
}

fn arg(args: &[String], idx: usize) -> String {
    args.get(idx).cloned().unwrap_or_default()
}

fn u64_arg(args: &[String], idx: usize, fallback: u64) -> u64 {
    arg(args, idx).parse().unwrap_or(fallback)
}

impl Plugin for Probe {
    fn id(&self) -> &'static str {
        "probe"
    }

    async fn on_start(&self, ctx: Context) {
        ctx.catalog_publish(SOURCE, catalog(&ctx));
    }

    async fn on_event(&self, _ctx: Context, event: Event) {
        let entry = match (event.segments, event.notification) {
            (Some(segments), _) => format!("{} [{}]", event.name, segments.join(",")),
            (None, Some(notification)) => {
                format!(
                    "{} {} {notification}",
                    event.name,
                    event.pid.unwrap_or_default()
                )
            }
            (None, None) => event.name,
        };
        record(&self.last_event, entry);
    }

    fn evaluate(&self, query: &str) -> Vec<Item> {
        match query {
            "probe:one" => vec![Item::copy_answer("probe:one", "one", Some("s".into()))],
            "probe:unicode" => vec![Item::copy_answer("probe:unicode", "héllo ⚡ 世界", None)],
            "probe:many" => (1..=17)
                .map(|i| Item::copy_answer(format!("a{i}"), format!("a{i}"), None))
                .collect(),
            _ => Vec::new(),
        }
    }

    async fn hints(&self, _call: CallCtx, _params: HintsCollectParams) -> HintsCollectReply {
        HintsCollectReply {
            targets: vec![
                HintTarget::new("t1", Rect::new(-10.5, 20.0, 30.0, 40.0))
                    .role("AXLink")
                    .label("one"),
                HintTarget::new("t2", Rect::new(0.0, 0.0, 10.0, 10.0))
                    .role(TERMINAL_LINK_ROLE)
                    .label("two"),
            ],
            context_pid: None,
        }
    }

    async fn text_grid(
        &self,
        _call: CallCtx,
        params: HintsTextGridParams,
    ) -> Option<HintsTextGridReply> {
        if params.pid != 999 {
            return None;
        }
        Some(HintsTextGridReply {
            columns: 12,
            rows: 3,
            lines: vec![
                TextGridLine::Format {
                    row: 0,
                    column: 0,
                    width: 12,
                    format: "#[align=centre]héllo".into(),
                },
                TextGridLine::Text {
                    row: 2,
                    column: 4,
                    text: "世界 ⚡".into(),
                },
            ],
            cell: None,
        })
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        match params {
            PerformParams::Resolve { item, .. } => {
                if item.title == "alpha" {
                    PerformOutcome::ok().target_pid(TARGET_PID)
                } else {
                    PerformOutcome::unhandled()
                }
            }
            PerformParams::Navigate { url } => {
                if url == "probe://ok" {
                    PerformOutcome::ok()
                } else {
                    PerformOutcome::unhandled()
                }
            }
            PerformParams::Command { .. } => {
                let cmd = CommandView::from_params(&params).unwrap();
                self.handle_command(call, cmd).await
            }
            PerformParams::RowAction { .. } => PerformOutcome::unhandled(),
        }
    }

    async fn on_shutdown(&self, ctx: Context) {
        ctx.info("probe shutdown");
    }
}

impl Probe {
    async fn handle_command(&self, call: CallCtx, cmd: CommandView<'_>) -> PerformOutcome {
        let args = cmd.args;
        let ctx_pid = cmd.context.map(|c| c.pid).unwrap_or_default();
        match cmd.subcommand {
            "performed" => PerformOutcome::ok()
                .target_pid(TARGET_PID)
                .message(format!("pid={ctx_pid}")),
            "unhandled" => PerformOutcome::unhandled(),
            "failed" => PerformOutcome::fail("probe failure"),
            "echo" => PerformOutcome::ok()
                .message(serde_json::to_string(&json!({ "args": args })).unwrap_or_default()),
            "config" => {
                let val = call
                    .config_value("probe")
                    .map(|v| v.to_json_value())
                    .unwrap_or(Value::Null);
                PerformOutcome::ok().message(serde_json::to_string(&val).unwrap_or_default())
            }
            "state" => {
                let val = self
                    .last_event
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .clone();
                PerformOutcome::ok().message(val)
            }
            "sleep" => {
                let ms = u64_arg(args, 0, 0);
                tokio::select! {
                    _ = tokio::time::sleep(Duration::from_millis(ms)) => PerformOutcome::ok(),
                    _ = call.cancelled() => PerformOutcome::fail("request cancelled"),
                }
            }
            "log" => {
                let level = parse_log_level(&arg(args, 0));
                let msg = args.iter().skip(1).cloned().collect::<Vec<_>>().join(" ");
                call.log(level, msg);
                PerformOutcome::ok()
            }
            "status" => {
                call.status([(arg(args, 0), arg(args, 1))]);
                PerformOutcome::ok()
            }
            "sub" => {
                call.subscribe(EventFilter::new().event(arg(args, 0)));
                PerformOutcome::ok()
            }
            "every" | "after" => {
                let Some(priority) = timer_priority(&arg(args, 1)) else {
                    return PerformOutcome::fail("usage: every|after <ms> high|normal|low");
                };
                let dur = Duration::from_millis(u64_arg(args, 0, 50));
                let state = Arc::clone(&self.last_event);
                let name = if cmd.subcommand == "every" {
                    call.every(dur, priority, move |_| {
                        let state = Arc::clone(&state);
                        async move { record(&state, "tick".into()) }
                    })
                    .name()
                    .to_owned()
                } else {
                    call.after(dur, priority, move |_| async move {
                        record(&state, "fired".into())
                    })
                    .name()
                    .to_owned()
                };
                PerformOutcome::ok().message(name)
            }
            "patch-extra" => {
                let mut rows = catalog(&call);
                rows.push(ItemBuilder::new("delta", "delta").source(SOURCE).build());
                call.catalog_publish(SOURCE, rows);
                PerformOutcome::ok()
            }
            "open" => match call
                .host()
                .open(HostOpenParams {
                    url: Some(arg(args, 0)),
                    bundle_id: None,
                    if_handled: None,
                })
                .await
            {
                Ok(r) => PerformOutcome::ok()
                    .message(json!({ "opened": r.opened, "bundle_id": r.bundle_id }).to_string()),
                Err(e) => PerformOutcome::fail(e.0),
            },
            "fetch" => match call
                .host()
                .fetch_with(HostFetchParams {
                    url: arg(args, 0),
                    timeout_ms: None,
                    max_bytes: None,
                    method: None,
                    body: None,
                    content_type: None,
                })
                .await
            {
                Ok(r) => PerformOutcome::ok()
                    .message(json!({ "status": r.status, "bytes": r.body.len() }).to_string()),
                Err(e) => PerformOutcome::fail(e.0),
            },
            "ae" => match call
                .host()
                .ae(HostAeParams::BrowserTabs {
                    bundle_id: "com.apple.Safari".into(),
                    timeout_ms: Some(10_000),
                })
                .await
            {
                Ok(r) => PerformOutcome::ok().message(r),
                Err(e) => PerformOutcome::fail(e.0),
            },
            "keys" => match call
                .host()
                .post_keys(
                    TARGET_PID,
                    vec![KeyChord {
                        key_code: 4,
                        modifiers: vec![KeyModifier::Command],
                    }],
                    None,
                )
                .await
            {
                Ok(()) => PerformOutcome::ok(),
                Err(e) => PerformOutcome::fail(e.0),
            },
            "ax-snapshot" => match call
                .host()
                .ax_snapshot(AxSnapshotRequest::windows(TARGET_PID))
                .await
            {
                Ok(snap) => {
                    let msg = json!({
                        "pid": snap.pid,
                        "handles": snap.handles,
                        "roles": snap.roles,
                    })
                    .to_string();
                    PerformOutcome::ok().message(msg)
                }
                Err(e) => PerformOutcome::fail(e.0),
            },
            "activate" => match call.host().activate(TARGET_PID).await {
                Ok(()) => PerformOutcome::ok().message(json!({ "ok": true }).to_string()),
                Err(e) => PerformOutcome::fail(e.0),
            },
            "wifi" => match call.host().wifi(false).await {
                Ok(info) => PerformOutcome::ok().message(
                    json!({
                        "authorized": info.authorized,
                        "ssid": info.ssid,
                    })
                    .to_string(),
                ),
                Err(e) => PerformOutcome::fail(e.0),
            },
            other => PerformOutcome::fail(format!("unsupported subcommand: {other}")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::{
        BinaryDecode, BinaryEncode, Frame, ItemsQueryParams, ItemsQueryReply, MethodTag,
        PluginMountParams, PluginMountReply, StatePatchPayload, StateSetPayload, constants,
        testing::WireHarness,
    };

    #[tokio::test]
    async fn probe_roundtrips_binary_v1_with_delta_patch_and_cancel() {
        let mut wire = WireHarness::standalone(Probe::default());

        wire.send(&Frame::Call {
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
            deadline_ms: Some(5_000),
            trace: None,
        })
        .await;

        match wire.recv_reply(1).await {
            Frame::ReplyOk { payload, .. } => {
                let reply = PluginMountReply::decode_binary(&payload).unwrap();
                assert!(reply.ok);
                assert_eq!(reply.protocol_version, 1);
                assert_eq!(reply.plugin_id, "probe");
            }
            other => panic!("unexpected mount: {other:?}"),
        }

        // Initial on_start publishes catalog:probe.items via StateSetPayload::Catalog.
        let state_frame = wire.recv().await.expect("initial catalog");
        assert!(matches!(
            state_frame,
            Frame::StateSet(StateSetPayload::Catalog { ref source, .. }) if source == "probe.items"
        ));

        // Evaluator query.
        wire.send(&Frame::Call {
            id: 2,
            method: MethodTag::ItemsQuery,
            params: ItemsQueryParams {
                source: None,
                query: "probe:unicode".into(),
                scoped: None,
            }
            .encode_binary(),
            deadline_ms: Some(50),
            trace: Some("p1".into()),
        })
        .await;
        match wire.recv_reply(2).await {
            Frame::ReplyOk { payload, .. } => {
                let reply = ItemsQueryReply::decode_binary(&payload).unwrap();
                assert_eq!(reply.items.len(), 1);
                assert_eq!(reply.items[0].title, "héllo ⚡ 世界");
            }
            other => panic!("unexpected query reply: {other:?}"),
        }

        // Adding one row emits a 1-row state_patch delta (not a full state_set!).
        wire.send(&Frame::Call {
            id: 3,
            method: MethodTag::Perform,
            params: PerformParams::Command {
                command: "probe".into(),
                subcommand: "patch-extra".into(),
                args: vec![],
                context: None,
                count: None,
                confirmed: None,
                variant: None,
                target_pid: None,
            }
            .encode_binary(),
            deadline_ms: Some(5_000),
            trace: None,
        })
        .await;
        let mut saw_patch = false;
        let mut saw_reply = false;
        while !saw_patch || !saw_reply {
            let f = wire.recv().await.expect("patch + reply");
            match f {
                Frame::StatePatch(StatePatchPayload {
                    source,
                    upsert,
                    remove,
                }) => {
                    assert_eq!(source, "probe.items");
                    assert_eq!(upsert.len(), 1);
                    assert_eq!(upsert[0].id, "delta");
                    assert!(remove.is_empty());
                    saw_patch = true;
                }
                Frame::ReplyOk { id: 3, .. } => saw_reply = true,
                _ => {}
            }
        }

        // Cooperative cancellation on a long sleep command.
        wire.send(&Frame::Call {
            id: 4,
            method: MethodTag::Perform,
            params: PerformParams::Command {
                command: "probe".into(),
                subcommand: "sleep".into(),
                args: vec!["5000".into()],
                context: None,
                count: None,
                confirmed: None,
                variant: None,
                target_pid: None,
            }
            .encode_binary(),
            deadline_ms: Some(10_000),
            trace: None,
        })
        .await;
        wire.send(&Frame::Cancel { id: 4 }).await;
        match wire.recv_reply(4).await {
            Frame::ReplyError { message, .. } => {
                assert!(message.contains("cancelled"), "{message}")
            }
            other => panic!("expected cancelled error, got {other:?}"),
        }

        wire.close().await;
    }
}
