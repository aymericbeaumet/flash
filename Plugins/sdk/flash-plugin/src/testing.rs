//! In-memory unit (`TestHarness`) and framed wire (`WireHarness`) harnesses
//! for testing Protocol v1 standalone plugins.

use std::collections::{BTreeMap, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use tokio::io::{AsyncWriteExt, DuplexStream};
use tokio::sync::mpsc;

use crate::context::{CallCtx, ConnectionHub, Context};
use crate::generated::{
    BinaryEncode, BinaryValue, EventRule, Frame, Item, LogLevel, MethodTag, ReplyOutcome,
    StatePatchPayload, StateSetPayload, StatusValue, TimerSpec,
};
use crate::runtime::{DynPlugin, ErasedPlugin, Plugin, serve_connection};
use crate::transport::{read_frame_async, write_frame_async};

static TEMP_SEQ: AtomicU64 = AtomicU64::new(0);

fn unique_temp_dir(prefix: &str) -> PathBuf {
    let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
    std::env::temp_dir().join(format!(
        "flash-plugin-test-{prefix}-{}-{seq}",
        std::process::id()
    ))
}

/// In-memory test harness capturing every outbound Protocol v1 [`Frame`] emitted
/// via [`Context`] and allowing tests to answer `ctx.host().*` calls and deliver
/// host timer ticks without spawning a subprocess.
pub struct TestHarness {
    ctx: Context,
    hub: Arc<ConnectionHub>,
    rx: mpsc::Receiver<Frame>,
    skipped: VecDeque<Frame>,
    data_dir: PathBuf,
}

impl TestHarness {
    pub fn new(plugin_id: &str) -> Self {
        Self::with_config(plugin_id, BTreeMap::new())
    }

    pub fn with_json_config(plugin_id: &str, config: serde_json::Value) -> Self {
        let map = match BinaryValue::from_json_value(config) {
            BinaryValue::Map(m) => m,
            _ => BTreeMap::new(),
        };
        Self::with_config(plugin_id, map)
    }

    pub fn with_config(plugin_id: &str, config: BTreeMap<String, BinaryValue>) -> Self {
        let (tx, rx) = mpsc::channel(4096);
        let hub = ConnectionHub::new(tx);
        let data_dir = unique_temp_dir(plugin_id);
        let ctx = Context::new(
            plugin_id.to_owned(),
            Arc::clone(&hub),
            LogLevel::Debug,
            data_dir.clone(),
            config,
            BTreeMap::new(),
        );
        Self {
            ctx,
            hub,
            rx,
            skipped: VecDeque::new(),
            data_dir,
        }
    }

    pub fn context(&self) -> Context {
        self.ctx.clone()
    }

    pub fn call_ctx(&self) -> CallCtx {
        CallCtx::standalone(self.ctx.clone())
    }

    pub fn data_dir(&self) -> &Path {
        &self.data_dir
    }

    /// Drain every queued outbound [`Frame`] (preserving order across skipped frames).
    pub fn drain(&mut self) -> Vec<Frame> {
        let mut out: Vec<Frame> = self.skipped.drain(..).collect();
        while let Ok(frame) = self.rx.try_recv() {
            out.push(frame);
        }
        out
    }

    /// Wait up to 2 s for the next outbound frame.
    pub async fn next_frame(&mut self) -> Option<Frame> {
        if let Some(frame) = self.skipped.pop_front() {
            return Some(frame);
        }
        tokio::time::timeout(Duration::from_secs(2), self.rx.recv())
            .await
            .ok()
            .flatten()
    }

    /// Wait for the next outbound `Frame::Call` (host RPC), preserving any
    /// interleaved state/log/sub frames for later `drain()` calls.
    pub async fn next_host_call(&mut self) -> Option<(u64, MethodTag, Vec<u8>)> {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
        loop {
            let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
            let frame = tokio::time::timeout(rem, self.rx.recv()).await.ok()??;
            match frame {
                Frame::Call {
                    id, method, params, ..
                } => return Some((id, method, params)),
                other => self.skipped.push_back(other),
            }
        }
    }

    /// Complete a pending `ctx.host().*` call with `Ok(value)`.
    pub fn reply_host_ok<T: BinaryEncode>(&self, id: u64, value: &T) {
        self.hub
            .settle_host_reply(id, ReplyOutcome::Ok(value.encode_binary()));
    }

    /// Complete a pending `ctx.host().*` call with pre-encoded binary reply bytes.
    pub fn reply_host_raw(&self, id: u64, payload: Vec<u8>) {
        self.hub.settle_host_reply(id, ReplyOutcome::Ok(payload));
    }

    /// Complete a pending `ctx.host().*` call with `Error(message)`.
    pub fn reply_host_err(&self, id: u64, message: impl Into<String>) {
        self.hub
            .settle_host_reply(id, ReplyOutcome::Error(message.into()));
    }

    /// Deliver a `core:poll:<name>` timer tick to the plugin context.
    pub fn deliver_timer_tick(&self, name: &str) -> bool {
        self.ctx.deliver_timer_tick(name)
    }

    /// Drain and extract all `StateSetPayload::Status` segment maps emitted so far.
    pub fn drain_status(&mut self) -> Vec<BTreeMap<String, StatusValue>> {
        self.drain()
            .into_iter()
            .filter_map(|frame| match frame {
                Frame::StateSet(StateSetPayload::Status { segments }) => Some(segments),
                _ => None,
            })
            .collect()
    }

    /// Drain and extract all `StateSetPayload::Timers` registration maps emitted so far.
    pub fn drain_timers(&mut self) -> Vec<BTreeMap<String, TimerSpec>> {
        self.drain()
            .into_iter()
            .filter_map(|frame| match frame {
                Frame::StateSet(StateSetPayload::Timers { registrations }) => Some(registrations),
                _ => None,
            })
            .collect()
    }

    /// Drain and extract all `Frame::Sub` rule lists emitted so far.
    pub fn drain_subs(&mut self) -> Vec<Vec<EventRule>> {
        self.drain()
            .into_iter()
            .filter_map(|frame| match frame {
                Frame::Sub { rules } => Some(rules),
                _ => None,
            })
            .collect()
    }

    /// Drain catalog frames (`state_set` and `state_patch`) as `(source, upsert_items, removed_ids)`.
    pub fn drain_catalog(&mut self) -> Vec<(String, Vec<Item>, Vec<String>)> {
        self.drain()
            .into_iter()
            .filter_map(|frame| match frame {
                Frame::StateSet(StateSetPayload::Catalog { source, items }) => {
                    Some((source, items, Vec::new()))
                }
                Frame::StatePatch(StatePatchPayload {
                    source,
                    upsert,
                    remove,
                }) => Some((source, upsert, remove)),
                _ => None,
            })
            .collect()
    }
}

impl Drop for TestHarness {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.data_dir);
    }
}

/// Framed Protocol v1 wire harness driving [`serve_connection`] over an in-memory
/// duplex stream speaking 16-byte binary frames.
pub struct WireHarness {
    client: DuplexStream,
    task: tokio::task::JoinHandle<()>,
    data_dir: PathBuf,
}

impl WireHarness {
    pub fn standalone<P: Plugin>(plugin: P) -> Self {
        let id = plugin.id();
        let data_dir = unique_temp_dir(id);
        let erased: Arc<dyn DynPlugin> = Arc::new(ErasedPlugin(plugin));
        let (client, server) = tokio::io::duplex(1024 * 1024);
        let (reader, writer) = tokio::io::split(server);
        let task = tokio::spawn(serve_connection(reader, writer, erased, data_dir.clone()));
        Self {
            client,
            task,
            data_dir,
        }
    }

    pub async fn send(&mut self, frame: &Frame) {
        write_frame_async(&mut self.client, frame)
            .await
            .expect("write test frame");
    }

    pub async fn recv(&mut self) -> Option<Frame> {
        tokio::time::timeout(Duration::from_secs(2), read_frame_async(&mut self.client))
            .await
            .expect("recv timed out")
            .expect("valid wire frame")
    }

    pub async fn recv_reply(&mut self, expected_id: u64) -> Frame {
        loop {
            let frame = self.recv().await.expect("expected reply before EOF");
            if matches!(
                frame,
                Frame::ReplyOk { id, .. }
                    | Frame::ReplyUnhandled { id, .. }
                    | Frame::ReplyError { id, .. }
                    if id == expected_id
            ) {
                return frame;
            }
        }
    }

    pub async fn close(mut self) {
        let _ = self.client.shutdown().await;
        let _ = tokio::time::timeout(Duration::from_secs(2), &mut self.task).await;
    }
}

impl Drop for WireHarness {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.data_dir);
    }
}
