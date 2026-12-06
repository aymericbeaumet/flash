//! Protocol v1 conformance, binary codec, proc-macro, and runtime tests.
//!
//! Validates every vector in `protocol/conformance.json` bit-for-bit, verifies
//! DoS/bounds rejection, exercises `#[derive(FlashSettings)]` and `metadata!`,
//! and drives standalone async and sync runners end-to-end.

use std::collections::BTreeMap;
use std::path::PathBuf;

use crate::context::{CallCtx, Context};
use crate::generated::{
    AxColumnarSnapshot, BinaryDecode, BinaryEncode, BinaryError, BinaryValue, DoctorCheckEntry,
    DoctorCheckReply, DoctorStatus, Effect, Frame, FrameHeader, HintsValidateParams,
    HintsValidateReply, Item, ItemIcon, ItemPriority, ItemsQueryParams, ItemsQueryReply, LogLevel,
    MethodTag, PerformParams, PingReply, PluginMountParams, PluginMountReply, PluginSnapshotReply,
    Rect, ServiceCallContext, ServiceCallParams, ServiceCallReply, StateSetPayload, constants,
};
use crate::helpers::PerformOutcome;
use crate::runtime::{Plugin, SyncPlugin, serve_sync};
use crate::testing::WireHarness;
use crate::transport::{SyncTransport, read_frame_sync, write_frame_sync};

#[allow(clippy::disallowed_methods)]
fn conformance_doc() -> serde_json::Value {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let path = manifest_dir
        .join("..")
        .join("..")
        .join("..")
        .join("protocol")
        .join("conformance.json");
    let raw = std::fs::read_to_string(&path)
        .unwrap_or_else(|e| panic!("failed to read {}: {e}", path.display()));
    serde_json::from_str(&raw).expect("valid conformance.json")
}

fn decode_hex(hex: &str) -> Vec<u8> {
    assert_eq!(hex.len() % 2, 0);
    (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
        .collect()
}

#[test]
fn conformance_framing_valid_and_invalid_vectors() {
    let doc = conformance_doc();
    assert_eq!(
        doc["protocol_version"].as_u64(),
        Some(u64::from(constants::PROTOCOL_VERSION))
    );

    for vec in doc["framing"]["valid"].as_array().unwrap() {
        let name = vec["name"].as_str().unwrap();
        let wire = decode_hex(vec["wire_hex"].as_str().unwrap());
        let mut cursor = wire.as_slice();
        let decoded = read_frame_sync(&mut cursor)
            .unwrap_or_else(|e| panic!("valid framing vector {name} failed: {e}"))
            .unwrap_or_else(|| panic!("valid framing vector {name} returned EOF"));
        assert!(cursor.is_empty(), "{name}: unread trailing bytes");

        let mut reencoded = Vec::new();
        write_frame_sync(&mut reencoded, &decoded).expect("re-encode frame");
        assert_eq!(reencoded, wire, "{name}: bit-for-bit wire round-trip");
    }

    for vec in doc["framing"]["invalid"].as_array().unwrap() {
        let name = vec["name"].as_str().unwrap();
        let wire = decode_hex(vec["wire_hex"].as_str().unwrap());
        let mut cursor = wire.as_slice();
        let res = read_frame_sync(&mut cursor);
        assert!(
            res.is_err(),
            "invalid framing vector {name} must be rejected, got {res:?}"
        );
    }
}

#[test]
fn conformance_binary_payload_vectors_match_bit_for_bit() {
    let doc = conformance_doc();
    let payloads = &doc["binary_payloads"];

    let mount_params_bytes = decode_hex(payloads["plugin_mount_params_hex"].as_str().unwrap());
    let mount_params = PluginMountParams::decode_binary(&mount_params_bytes).unwrap();
    assert_eq!(mount_params.protocol_version, 1);
    assert_eq!(mount_params.log_level, LogLevel::Info);
    assert_eq!(
        mount_params
            .config
            .as_ref()
            .and_then(|c| c.get("refresh_seconds"))
            .and_then(BinaryValue::as_i64),
        Some(30)
    );
    assert_eq!(mount_params.encode_binary(), mount_params_bytes);

    let mount_reply_bytes = decode_hex(payloads["plugin_mount_reply_hex"].as_str().unwrap());
    let mount_reply = PluginMountReply::decode_binary(&mount_reply_bytes).unwrap();
    assert_eq!(
        mount_reply,
        PluginMountReply {
            ok: true,
            protocol_version: 1,
            plugin_id: "probe".into(),
        }
    );
    assert_eq!(mount_reply.encode_binary(), mount_reply_bytes);

    let iq_params_bytes = decode_hex(payloads["items_query_params_hex"].as_str().unwrap());
    let iq_params = ItemsQueryParams::decode_binary(&iq_params_bytes).unwrap();
    assert_eq!(
        iq_params,
        ItemsQueryParams {
            source: None,
            query: "=2+2".into(),
            scoped: Some(true),
        }
    );
    assert_eq!(iq_params.encode_binary(), iq_params_bytes);

    let iq_reply_bytes = decode_hex(payloads["items_query_reply_hex"].as_str().unwrap());
    let iq_reply = ItemsQueryReply::decode_binary(&iq_reply_bytes).unwrap();
    assert_eq!(iq_reply.items.len(), 1);
    assert_eq!(iq_reply.items[0].id, "calc:result");
    assert_eq!(
        iq_reply.items[0].effect,
        Some(Effect::CopyText { text: "4".into() })
    );
    assert_eq!(iq_reply.items[0].priority, Some(ItemPriority::Important));
    assert_eq!(iq_reply.items[0].order, Some(7));
    assert_eq!(iq_reply.items[0].icon, Some(ItemIcon::Terminal));
    assert_eq!(iq_reply.encode_binary(), iq_reply_bytes);

    let hv_params_bytes = decode_hex(payloads["hints_validate_params_hex"].as_str().unwrap());
    let hv_params = HintsValidateParams::decode_binary(&hv_params_bytes).unwrap();
    assert_eq!(hv_params.target_id, "pane:%0");
    assert_eq!(hv_params.encode_binary(), hv_params_bytes);

    let hv_reply_bytes = decode_hex(payloads["hints_validate_reply_hex"].as_str().unwrap());
    let hv_reply = HintsValidateReply::decode_binary(&hv_reply_bytes).unwrap();
    assert!(hv_reply.valid);
    assert_eq!(
        hv_reply.frame,
        Some(Rect {
            x: 12.0,
            y: 24.0,
            width: 400.0,
            height: 300.0,
        })
    );
    assert_eq!(hv_reply.encode_binary(), hv_reply_bytes);

    let ax_bytes = decode_hex(payloads["ax_columnar_snapshot_hex"].as_str().unwrap());
    let ax = AxColumnarSnapshot::decode_binary(&ax_bytes).unwrap();
    assert_eq!(ax.pid, Some(42));
    assert_eq!(ax.handles, vec![1]);
    assert_eq!(ax.roles, vec!["AXButton"]);
    assert_eq!(ax.titles, vec![Some("OK".to_owned())]);
    assert_eq!(ax.parents, vec![-1]);
    assert_eq!(ax.enabled, vec![Some(true)]);
    assert_eq!(ax.encode_binary(), ax_bytes);
}

#[test]
fn binary_decoder_rejects_malformed_and_dos_inputs() {
    // Huge array count must not OOM; returns Truncated immediately.
    let huge_array = [0xFF, 0xFF, 0xFF, 0xFF];
    assert_eq!(
        ItemsQueryReply::decode_binary(&huge_array),
        Err(BinaryError::Truncated)
    );

    // Trailing garbage rejected.
    let mut ping_with_garbage = PingReply { ok: true }.encode_binary();
    ping_with_garbage.push(0x00);
    assert_eq!(
        PingReply::decode_binary(&ping_with_garbage),
        Err(BinaryError::TrailingBytes(1))
    );

    // Invalid bool byte rejected.
    assert_eq!(
        PingReply::decode_binary(&[2]),
        Err(BinaryError::InvalidBool(2))
    );

    // Invalid enum discriminant rejected.
    assert_eq!(
        LogLevel::decode_binary(&[99]),
        Err(BinaryError::InvalidEnumTag(99))
    );

    // Nesting depth > MAX_NESTING_DEPTH rejected cleanly.
    let mut deep = BinaryValue::Null;
    for _ in 0..=(constants::transport::MAX_NESTING_DEPTH + 2) {
        deep = BinaryValue::Array(vec![deep]);
    }
    let encoded = deep.encode_binary();
    assert_eq!(
        BinaryValue::decode_binary(&encoded),
        Err(BinaryError::NestingTooDeep)
    );

    // Duplicate map keys rejected.
    let mut dup = Vec::new();
    dup.push(8); // BinaryValue::Map
    dup.extend_from_slice(&2u32.to_le_bytes());
    for _ in 0..2 {
        dup.extend_from_slice(&1u32.to_le_bytes());
        dup.push(b'k');
        dup.push(0); // Null
    }
    assert_eq!(
        BinaryValue::decode_binary(&dup),
        Err(BinaryError::DuplicateMapKey("k".into()))
    );
}

#[test]
fn derive_flash_settings_parses_typed_config() {
    #[derive(Debug, PartialEq, crate::FlashSettings)]
    struct DemoSettings {
        #[setting(default = "https://example.com".to_owned())]
        endpoint: String,
        #[setting(key = "max_items", default = 25)]
        limit: u32,
        enabled: bool,
        tags: Vec<String>,
        optional_note: Option<String>,
    }

    let mut cfg = BTreeMap::new();
    cfg.insert("max_items".into(), BinaryValue::Int(42));
    cfg.insert("enabled".into(), BinaryValue::Bool(true));
    cfg.insert(
        "tags".into(),
        BinaryValue::Array(vec![BinaryValue::String("a".into())]),
    );

    let parsed = DemoSettings::from_config(&cfg).expect("valid settings");
    assert_eq!(
        parsed,
        DemoSettings {
            endpoint: "https://example.com".into(),
            limit: 42,
            enabled: true,
            tags: vec!["a".into()],
            optional_note: None,
        }
    );

    cfg.insert("max_items".into(), BinaryValue::String("bad".into()));
    assert!(DemoSettings::from_config(&cfg).is_err());
}

#[test]
fn metadata_macro_embeds_verified_envelope() {
    let bytes: &'static [u8] = crate::metadata!("Cargo.toml");
    assert!(bytes.starts_with(b"FLSHMETA"));
    assert!(bytes.ends_with(b"ATEMHSLF"));
    let version = u32::from_le_bytes(bytes[8..12].try_into().unwrap());
    let len = u32::from_le_bytes(bytes[12..16].try_into().unwrap()) as usize;
    assert_eq!(version, 1);
    assert_eq!(bytes.len(), 60 + len);
}

struct FullLifecyclePlugin {
    restored: std::sync::Mutex<Option<Vec<u8>>>,
}

impl FullLifecyclePlugin {
    fn new() -> Self {
        Self {
            restored: std::sync::Mutex::new(None),
        }
    }
}

impl Plugin for FullLifecyclePlugin {
    fn id(&self) -> &'static str {
        "lifecycle-demo"
    }

    async fn on_restore(&self, _ctx: Context, snapshot: Vec<u8>) {
        *self.restored.lock().unwrap() = Some(snapshot);
    }

    async fn on_snapshot(&self, _ctx: Context) -> Option<Vec<u8>> {
        Some(
            self.restored
                .lock()
                .unwrap()
                .clone()
                .unwrap_or_else(|| b"state-v1".to_vec()),
        )
    }

    async fn validate_hint(
        &self,
        _call: CallCtx,
        params: HintsValidateParams,
    ) -> Option<HintsValidateReply> {
        Some(HintsValidateReply {
            valid: params.target_id == "ok-1",
            frame: Some(params.front_window_frame),
        })
    }

    async fn doctor_check(&self, _call: CallCtx) -> DoctorCheckReply {
        DoctorCheckReply {
            status: DoctorStatus::Ok,
            checks: vec![DoctorCheckEntry {
                name: "self".into(),
                status: DoctorStatus::Ok,
                detail: Some("healthy".into()),
            }],
        }
    }

    async fn on_service_call(
        &self,
        _call: CallCtx,
        params: ServiceCallParams,
    ) -> Option<Result<ServiceCallReply, String>> {
        if params.service == "echo.v1" {
            Some(Ok(ServiceCallReply {
                payload: params.payload,
            }))
        } else {
            None
        }
    }
}

#[tokio::test]
async fn wire_harness_mount_snapshot_validate_doctor_and_service_call() {
    let mut wire = WireHarness::standalone(FullLifecyclePlugin::new());

    // Mount with restored snapshot
    wire.send(&Frame::Call {
        id: 1,
        method: MethodTag::PluginMount,
        deadline_ms: Some(5000),
        trace: None,
        params: PluginMountParams {
            protocol_version: 1,
            log_level: LogLevel::Info,
            config: None,
            snapshot: Some(b"restored-42".to_vec()),
            host_context: None,
        }
        .encode_binary(),
    })
    .await;
    match wire.recv_reply(1).await {
        Frame::ReplyOk { payload, .. } => {
            let reply = PluginMountReply::decode_binary(&payload).unwrap();
            assert!(reply.ok);
            assert_eq!(reply.plugin_id, "lifecycle-demo");
        }
        other => panic!("unexpected mount reply: {other:?}"),
    }

    // Repeated mount is rejected
    wire.send(&Frame::Call {
        id: 2,
        method: MethodTag::PluginMount,
        deadline_ms: None,
        trace: None,
        params: PluginMountParams {
            protocol_version: 1,
            log_level: LogLevel::Info,
            config: None,
            snapshot: None,
            host_context: None,
        }
        .encode_binary(),
    })
    .await;
    match wire.recv_reply(2).await {
        Frame::ReplyError { message, .. } => {
            assert_eq!(message, constants::errors::MOUNT_REPEATED);
        }
        other => panic!("expected mount error, got {other:?}"),
    }

    // plugin.snapshot returns restored bytes
    wire.send(&Frame::Call {
        id: 3,
        method: MethodTag::PluginSnapshot,
        deadline_ms: Some(200),
        trace: None,
        params: Vec::new(),
    })
    .await;
    match wire.recv_reply(3).await {
        Frame::ReplyOk { payload, .. } => {
            let snap = PluginSnapshotReply::decode_binary(&payload).unwrap();
            assert_eq!(snap.state.as_deref(), Some(b"restored-42".as_slice()));
        }
        other => panic!("unexpected snapshot reply: {other:?}"),
    }

    // hints.validate
    wire.send(&Frame::Call {
        id: 4,
        method: MethodTag::HintsValidate,
        deadline_ms: Some(500),
        trace: None,
        params: HintsValidateParams {
            bundle_id: "com.example.app".into(),
            pid: 99,
            front_window_frame: Rect::new(0.0, 0.0, 100.0, 100.0),
            target_id: "ok-1".into(),
            display_scale: Some(2.0),
        }
        .encode_binary(),
    })
    .await;
    match wire.recv_reply(4).await {
        Frame::ReplyOk { payload, .. } => {
            let hv = HintsValidateReply::decode_binary(&payload).unwrap();
            assert!(hv.valid);
        }
        other => panic!("unexpected hints.validate reply: {other:?}"),
    }

    // doctor.check
    wire.send(&Frame::Call {
        id: 5,
        method: MethodTag::DoctorCheck,
        deadline_ms: Some(2000),
        trace: None,
        params: Vec::new(),
    })
    .await;
    match wire.recv_reply(5).await {
        Frame::ReplyOk { payload, .. } => {
            let doc = DoctorCheckReply::decode_binary(&payload).unwrap();
            assert_eq!(doc.status, DoctorStatus::Ok);
            assert_eq!(doc.checks.len(), 1);
        }
        other => panic!("unexpected doctor reply: {other:?}"),
    }

    // service.call
    wire.send(&Frame::Call {
        id: 6,
        method: MethodTag::ServiceCall,
        deadline_ms: Some(2000),
        trace: None,
        params: ServiceCallParams {
            service: "echo.v1".into(),
            method: "ping".into(),
            payload: b"hello-binary".to_vec(),
            context: ServiceCallContext {
                origin: "caller".into(),
                call_chain: vec!["caller".into()],
                depth: 1,
                deadline_ns: 1_000_000_000,
                confirmed_token: None,
                taint: Vec::new(),
            },
        }
        .encode_binary(),
    })
    .await;
    match wire.recv_reply(6).await {
        Frame::ReplyOk { payload, .. } => {
            let sc = ServiceCallReply::decode_binary(&payload).unwrap();
            assert_eq!(sc.payload, b"hello-binary");
        }
        other => panic!("unexpected service.call reply: {other:?}"),
    }

    wire.close().await;
}

struct SyncEcho;
impl SyncPlugin for SyncEcho {
    fn id(&self) -> &'static str {
        "sync-echo"
    }
    fn evaluate(&self, query: &str) -> Vec<Item> {
        vec![Item {
            id: "1".into(),
            source: None,
            title: query.to_owned(),
            subtitle: None,
            url: None,
            metadata: None,
            effect: Some(Effect::CopyText {
                text: query.to_owned(),
            }),
            confirm: None,
            priority: None,
            order: None,
            icon: None,
            frecency_key: None,
            variants: None,
        }]
    }
    fn perform(&mut self, _params: PerformParams) -> PerformOutcome {
        PerformOutcome::ok().message("sync-ok")
    }
}

#[test]
fn sync_plugin_round_trips_over_unix_stream() {
    use std::os::unix::net::UnixStream;
    let (mut host, child) = UnixStream::pair().expect("unix socketpair");
    let handle = std::thread::spawn(move || {
        let mut plugin = SyncEcho;
        let mut transport = SyncTransport::from_stream(child).unwrap();
        serve_sync(&mut plugin, &mut transport);
    });

    write_frame_sync(
        &mut host,
        &Frame::Call {
            id: 1,
            method: MethodTag::PluginMount,
            deadline_ms: None,
            trace: None,
            params: PluginMountParams {
                protocol_version: 1,
                log_level: LogLevel::Warn,
                config: None,
                snapshot: None,
                host_context: None,
            }
            .encode_binary(),
        },
    )
    .unwrap();
    let mount = read_frame_sync(&mut host).unwrap().unwrap();
    assert!(matches!(mount, Frame::ReplyOk { id: 1, .. }));

    write_frame_sync(
        &mut host,
        &Frame::Call {
            id: 2,
            method: MethodTag::ItemsQuery,
            deadline_ms: Some(50),
            trace: None,
            params: ItemsQueryParams {
                source: None,
                query: "hello".into(),
                scoped: None,
            }
            .encode_binary(),
        },
    )
    .unwrap();
    match read_frame_sync(&mut host).unwrap().unwrap() {
        Frame::ReplyOk { id: 2, payload, .. } => {
            let reply = ItemsQueryReply::decode_binary(&payload).unwrap();
            assert_eq!(reply.items.len(), 1);
            assert_eq!(reply.items[0].title, "hello");
        }
        other => panic!("unexpected sync reply: {other:?}"),
    }

    let _ = host.shutdown(std::net::Shutdown::Both);
    handle.join().unwrap();
    let _ = (
        FrameHeader::BYTE_COUNT,
        StateSetPayload::Status {
            segments: BTreeMap::new(),
        },
    );
}
