// Generated from protocol/v1.json by generate-protocol.py — do not edit by hand.
// Spec SHA-256: 24dd4339a7b19775b03df9602c25839cfa2ba489292689bdf16705ec1d560a62

#![allow(dead_code)]

use std::collections::BTreeMap;

/// Error returned when encoding or decoding a Protocol v1 binary frame or value.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BinaryError {
    Truncated,
    InvalidBool(u8),
    InvalidOptionTag(u8),
    InvalidEnumTag(u8),
    InvalidValueTag(u8),
    InvalidUtf8,
    DuplicateMapKey(String),
    NestingTooDeep,
    LengthOverflow,
    TrailingBytes(usize),
    InvalidHeader(String),
    FrameOverflow,
}

impl std::fmt::Display for BinaryError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            BinaryError::Truncated => f.write_str("truncated binary payload"),
            BinaryError::InvalidBool(b) => write!(f, "invalid bool byte {b}"),
            BinaryError::InvalidOptionTag(b) => write!(f, "invalid option tag {b}"),
            BinaryError::InvalidEnumTag(b) => write!(f, "invalid enum tag {b}"),
            BinaryError::InvalidValueTag(b) => write!(f, "invalid dynamic value tag {b}"),
            BinaryError::InvalidUtf8 => f.write_str("invalid UTF-8 string"),
            BinaryError::DuplicateMapKey(k) => write!(f, "duplicate map key {k}"),
            BinaryError::NestingTooDeep => f.write_str("binary nesting depth exceeded"),
            BinaryError::LengthOverflow => f.write_str("binary length overflow"),
            BinaryError::TrailingBytes(n) => write!(f, "{n} trailing bytes"),
            BinaryError::InvalidHeader(msg) => write!(f, "invalid frame header: {msg}"),
            BinaryError::FrameOverflow => f.write_str(constants::errors::FRAME_OVERFLOW),
        }
    }
}

impl std::error::Error for BinaryError {}

/// Safe zero-unsafe little-endian binary writer.
pub struct BinaryWriter {
    buf: Vec<u8>,
}

impl BinaryWriter {
    pub fn with_capacity(cap: usize) -> Self {
        Self {
            buf: Vec::with_capacity(cap),
        }
    }

    #[inline]
    pub fn write_u8(&mut self, v: u8) {
        self.buf.push(v);
    }

    #[inline]
    pub fn write_bool(&mut self, v: bool) {
        self.buf.push(u8::from(v));
    }

    #[inline]
    pub fn write_u16(&mut self, v: u16) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn write_u32(&mut self, v: u32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn write_u64(&mut self, v: u64) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn write_i32(&mut self, v: i32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn write_i64(&mut self, v: i64) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    pub fn write_f64(&mut self, v: f64) {
        self.buf.extend_from_slice(&v.to_bits().to_le_bytes());
    }

    #[inline]
    pub fn write_str(&mut self, s: &str) {
        let bytes = s.as_bytes();
        self.write_u32(bytes.len() as u32);
        self.buf.extend_from_slice(bytes);
    }

    #[inline]
    pub fn write_bytes(&mut self, bytes: &[u8]) {
        self.write_u32(bytes.len() as u32);
        self.buf.extend_from_slice(bytes);
    }

    pub fn into_vec(self) -> Vec<u8> {
        self.buf
    }
}

/// Safe zero-unsafe little-endian binary reader with strict bounds, UTF-8,
/// duplicate-key, and nesting-depth enforcement.
pub struct BinaryReader<'a> {
    data: &'a [u8],
    offset: usize,
    depth: usize,
}

impl<'a> BinaryReader<'a> {
    pub fn new(data: &'a [u8]) -> Self {
        Self {
            data,
            offset: 0,
            depth: 0,
        }
    }

    #[inline]
    pub fn remaining(&self) -> usize {
        self.data.len().saturating_sub(self.offset)
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8], BinaryError> {
        let end = self
            .offset
            .checked_add(n)
            .ok_or(BinaryError::LengthOverflow)?;
        if end > self.data.len() {
            return Err(BinaryError::Truncated);
        }
        let slice = &self.data[self.offset..end];
        self.offset = end;
        Ok(slice)
    }

    pub fn enter_container(&mut self) -> Result<(), BinaryError> {
        if self.depth >= constants::transport::MAX_NESTING_DEPTH {
            return Err(BinaryError::NestingTooDeep);
        }
        self.depth += 1;
        Ok(())
    }

    pub fn leave_container(&mut self) {
        self.depth = self.depth.saturating_sub(1);
    }

    #[inline]
    pub fn read_u8(&mut self) -> Result<u8, BinaryError> {
        Ok(self.take(1)?[0])
    }

    #[inline]
    pub fn read_bool(&mut self) -> Result<bool, BinaryError> {
        match self.read_u8()? {
            0 => Ok(false),
            1 => Ok(true),
            b => Err(BinaryError::InvalidBool(b)),
        }
    }

    #[inline]
    pub fn read_option_present(&mut self) -> Result<bool, BinaryError> {
        match self.read_u8()? {
            0 => Ok(false),
            1 => Ok(true),
            b => Err(BinaryError::InvalidOptionTag(b)),
        }
    }

    #[inline]
    pub fn read_u16(&mut self) -> Result<u16, BinaryError> {
        let b = self.take(2)?;
        Ok(u16::from_le_bytes([b[0], b[1]]))
    }

    #[inline]
    pub fn read_u32(&mut self) -> Result<u32, BinaryError> {
        let b = self.take(4)?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }

    #[inline]
    pub fn read_u64(&mut self) -> Result<u64, BinaryError> {
        let b = self.take(8)?;
        Ok(u64::from_le_bytes([
            b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
        ]))
    }

    #[inline]
    pub fn read_i32(&mut self) -> Result<i32, BinaryError> {
        Ok(self.read_u32()? as i32)
    }

    #[inline]
    pub fn read_i64(&mut self) -> Result<i64, BinaryError> {
        Ok(self.read_u64()? as i64)
    }

    #[inline]
    pub fn read_f64(&mut self) -> Result<f64, BinaryError> {
        Ok(f64::from_bits(self.read_u64()?))
    }

    #[inline]
    pub fn read_count(&mut self, min_elem_bytes: usize) -> Result<usize, BinaryError> {
        let count = usize::try_from(self.read_u32()?).map_err(|_| BinaryError::LengthOverflow)?;
        if min_elem_bytes > 0 && count > self.remaining() / min_elem_bytes {
            return Err(BinaryError::Truncated);
        }
        Ok(count)
    }

    pub fn read_string(&mut self) -> Result<String, BinaryError> {
        let len = self.read_count(1)?;
        let bytes = self.take(len)?;
        let text = std::str::from_utf8(bytes).map_err(|_| BinaryError::InvalidUtf8)?;
        Ok(text.to_owned())
    }

    pub fn read_bytes(&mut self) -> Result<Vec<u8>, BinaryError> {
        let len = self.read_count(1)?;
        Ok(self.take(len)?.to_vec())
    }
}

/// Direct zero-AST binary encoder trait for Protocol v1 wire types.
pub trait BinaryEncode {
    fn encode_to(&self, w: &mut BinaryWriter);

    fn encode_binary(&self) -> Vec<u8> {
        let mut w = BinaryWriter::with_capacity(64);
        self.encode_to(&mut w);
        w.into_vec()
    }
}

/// Direct zero-AST binary decoder trait for Protocol v1 wire types.
pub trait BinaryDecode: Sized {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError>;

    fn decode_binary(bytes: &[u8]) -> Result<Self, BinaryError> {
        let mut r = BinaryReader::new(bytes);
        let value = Self::decode_from(&mut r)?;
        if r.remaining() != 0 {
            return Err(BinaryError::TrailingBytes(r.remaining()));
        }
        Ok(value)
    }
}

/// Dynamic value for untyped Protocol v1 slots (`any`: config maps, host event
/// payloads, and AX extra attributes).
#[derive(Debug, Clone, PartialEq)]
pub enum BinaryValue {
    Null,
    Bool(bool),
    Int(i64),
    Uint(u64),
    Float(f64),
    String(String),
    Bytes(Vec<u8>),
    Array(Vec<BinaryValue>),
    Map(BTreeMap<String, BinaryValue>),
}

impl BinaryValue {
    pub fn empty_map() -> Self {
        Self::Map(BTreeMap::new())
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Self::String(s) => Some(s.as_str()),
            _ => None,
        }
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            Self::Bool(b) => Some(*b),
            _ => None,
        }
    }

    pub fn as_i64(&self) -> Option<i64> {
        match self {
            Self::Int(v) => Some(*v),
            Self::Uint(v) => i64::try_from(*v).ok(),
            _ => None,
        }
    }

    pub fn as_u64(&self) -> Option<u64> {
        match self {
            Self::Uint(v) => Some(*v),
            Self::Int(v) if *v >= 0 => Some(*v as u64),
            _ => None,
        }
    }

    pub fn as_f64(&self) -> Option<f64> {
        match self {
            Self::Float(v) => Some(*v),
            Self::Int(v) => Some(*v as f64),
            Self::Uint(v) => Some(*v as f64),
            _ => None,
        }
    }

    pub fn as_bytes(&self) -> Option<&[u8]> {
        match self {
            Self::Bytes(b) => Some(b.as_slice()),
            _ => None,
        }
    }

    pub fn as_array(&self) -> Option<&[BinaryValue]> {
        match self {
            Self::Array(items) => Some(items.as_slice()),
            _ => None,
        }
    }

    pub fn as_map(&self) -> Option<&BTreeMap<String, BinaryValue>> {
        match self {
            Self::Map(entries) => Some(entries),
            _ => None,
        }
    }

    pub fn get(&self, key: &str) -> Option<&BinaryValue> {
        self.as_map()?.get(key)
    }

    pub fn from_json_value(value: serde_json::Value) -> Self {
        match value {
            serde_json::Value::Null => Self::Null,
            serde_json::Value::Bool(b) => Self::Bool(b),
            serde_json::Value::Number(n) => {
                if let Some(u) = n.as_u64() {
                    if let Ok(i) = i64::try_from(u) {
                        Self::Int(i)
                    } else {
                        Self::Uint(u)
                    }
                } else if let Some(i) = n.as_i64() {
                    Self::Int(i)
                } else {
                    Self::Float(n.as_f64().unwrap_or(0.0))
                }
            }
            serde_json::Value::String(s) => Self::String(s),
            serde_json::Value::Array(items) => {
                Self::Array(items.into_iter().map(Self::from_json_value).collect())
            }
            serde_json::Value::Object(map) => Self::Map(
                map.into_iter()
                    .map(|(k, v)| (k, Self::from_json_value(v)))
                    .collect(),
            ),
        }
    }

    pub fn to_json_value(&self) -> serde_json::Value {
        match self {
            Self::Null => serde_json::Value::Null,
            Self::Bool(b) => serde_json::Value::Bool(*b),
            Self::Int(v) => serde_json::Value::Number((*v).into()),
            Self::Uint(v) => serde_json::Value::Number((*v).into()),
            Self::Float(v) => serde_json::Number::from_f64(*v)
                .map_or(serde_json::Value::Null, serde_json::Value::Number),
            Self::String(s) => serde_json::Value::String(s.clone()),
            Self::Bytes(b) => serde_json::Value::Array(
                b.iter()
                    .map(|byte| serde_json::Value::Number(u64::from(*byte).into()))
                    .collect(),
            ),
            Self::Array(items) => {
                serde_json::Value::Array(items.iter().map(Self::to_json_value).collect())
            }
            Self::Map(entries) => serde_json::Value::Object(
                entries
                    .iter()
                    .map(|(k, v)| (k.clone(), v.to_json_value()))
                    .collect(),
            ),
        }
    }
}

impl BinaryEncode for BinaryValue {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            BinaryValue::Null => w.write_u8(0),
            BinaryValue::Bool(v) => {
                w.write_u8(1);
                w.write_bool(*v);
            }
            BinaryValue::Int(v) => {
                w.write_u8(2);
                w.write_i64(*v);
            }
            BinaryValue::Uint(v) => {
                w.write_u8(3);
                w.write_u64(*v);
            }
            BinaryValue::Float(v) => {
                w.write_u8(4);
                w.write_f64(*v);
            }
            BinaryValue::String(v) => {
                w.write_u8(5);
                w.write_str(v);
            }
            BinaryValue::Bytes(v) => {
                w.write_u8(6);
                w.write_bytes(v);
            }
            BinaryValue::Array(items) => {
                w.write_u8(7);
                w.write_u32(items.len() as u32);
                for item in items {
                    item.encode_to(w);
                }
            }
            BinaryValue::Map(entries) => {
                w.write_u8(8);
                w.write_u32(entries.len() as u32);
                for (k, v) in entries {
                    w.write_str(k);
                    v.encode_to(w);
                }
            }
        }
    }
}

impl BinaryDecode for BinaryValue {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => Ok(BinaryValue::Null),
            1 => Ok(BinaryValue::Bool(r.read_bool()?)),
            2 => Ok(BinaryValue::Int(r.read_i64()?)),
            3 => Ok(BinaryValue::Uint(r.read_u64()?)),
            4 => Ok(BinaryValue::Float(r.read_f64()?)),
            5 => Ok(BinaryValue::String(r.read_string()?)),
            6 => Ok(BinaryValue::Bytes(r.read_bytes()?)),
            7 => {
                r.enter_container()?;
                let cnt = r.read_count(1)?;
                let mut out = Vec::with_capacity(cnt);
                for _ in 0..cnt {
                    match BinaryValue::decode_from(r) {
                        Ok(item) => out.push(item),
                        Err(err) => {
                            r.leave_container();
                            return Err(err);
                        }
                    }
                }
                r.leave_container();
                Ok(BinaryValue::Array(out))
            }
            8 => {
                r.enter_container()?;
                let cnt = r.read_count(5)?;
                let mut out = BTreeMap::new();
                for _ in 0..cnt {
                    let k = match r.read_string() {
                        Ok(k) => k,
                        Err(err) => {
                            r.leave_container();
                            return Err(err);
                        }
                    };
                    let v = match BinaryValue::decode_from(r) {
                        Ok(v) => v,
                        Err(err) => {
                            r.leave_container();
                            return Err(err);
                        }
                    };
                    if out.insert(k.clone(), v).is_some() {
                        r.leave_container();
                        return Err(BinaryError::DuplicateMapKey(k));
                    }
                }
                r.leave_container();
                Ok(BinaryValue::Map(out))
            }
            tag => Err(BinaryError::InvalidValueTag(tag)),
        }
    }
}

/// Universal RPC reply trichotomy carrying zero-AST binary reply bytes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReplyOutcome {
    Ok(Vec<u8>),
    Unhandled,
    Error(String),
}

pub mod constants {
    pub const PROTOCOL_VERSION: u32 = 1;
    pub const SPEC_SHA256: &str =
        "24dd4339a7b19775b03df9602c25839cfa2ba489292689bdf16705ec1d560a62";

    pub mod transport {
        pub const ENV_SOCK_VAR: &str = "FLASH_PLUGIN_SOCK";
        pub const HEADER_BYTES: usize = 16;
        pub const MIN_PAYLOAD_BYTES: usize = 0;
        pub const FRAME_BYTES: usize = 10485760;
        pub const MAX_NESTING_DEPTH: usize = 64;
    }

    pub mod deadlines_ms {
        pub const STARTUP: usize = 5000;
        pub const QUERY: usize = 50;
        pub const HINTS: usize = 500;
        pub const TEXT_GRID: usize = 500;
        pub const SEARCH: usize = 1000;
        pub const PERFORM: usize = 10000;
        pub const PING: usize = 10000;
        pub const IDLE_BEFORE_PING: usize = 60000;
        pub const SHUTDOWN_GRACE: usize = 1000;
        pub const SNAPSHOT: usize = 200;
        pub const DOCTOR: usize = 2000;
    }

    pub mod quotas {
        pub const FRAME_BYTES: usize = 10485760;
        pub const SNAPSHOT_BYTES: usize = 262144;
        pub const CATALOG_ROWS: usize = 10000;
        pub const CATALOG_BYTES: usize = 4194304;
        pub const ID_BYTES: usize = 256;
        pub const TITLE_BYTES: usize = 4096;
        pub const URL_BYTES: usize = 16384;
        pub const METADATA_ENTRIES: usize = 64;
        pub const METADATA_KEY_BYTES: usize = 256;
        pub const METADATA_VALUE_BYTES: usize = 65536;
        pub const EFFECT_TEXT_BYTES: usize = 65536;
        pub const ANSWERS: usize = 16;
        pub const ANSWERS_BYTES: usize = 262144;
        pub const ANSWER_FIELD_BYTES: usize = 16384;
        pub const FETCH_RESPONSE_BYTES: usize = 1048576;
        pub const FETCH_TIMEOUT_MS: usize = 8000;
        pub const FETCH_RESPONSE_BYTES_MAX: usize = 4194304;
        pub const FETCH_TIMEOUT_MS_MAX: usize = 30000;
        pub const TEXT_GRID_DIMENSION: usize = 10000;
        pub const INLINE_PREVIEW_BYTES: usize = 16384;
        pub const ALERT_TITLE_BYTES: usize = 256;
        pub const ALERT_VALUE_BYTES: usize = 64;
        pub const CONFIRM_BYTES: usize = 256;
        pub const PATCH_MAX_OPS: usize = 2048;
        pub const SUB_MAX_RULES: usize = 64;
        pub const POST_KEYS_MAX_CHORDS: usize = 32;
    }

    pub mod transport_limits {
        pub const PLUGIN_REQUESTS: usize = 16;
        pub const PLUGIN_REQUEST_BYTES: usize = 33554432;
        pub const PLUGIN_HOST_CALLS: usize = 64;
        pub const PLUGIN_OUTBOUND_FRAMES: usize = 64;
        pub const PLUGIN_OUTBOUND_BYTES: usize = 16777216;
        pub const PLUGIN_EVENT_FRAMES: usize = 256;
        pub const PLUGIN_EVENT_BYTES: usize = 16777216;
        pub const PLUGIN_REPLACEMENT_SLOTS: usize = 256;
        pub const HOST_PENDING_REQUESTS: usize = 64;
        pub const HOST_HOST_RPCS: usize = 64;
        pub const HOST_OUTBOUND_FRAMES: usize = 256;
        pub const HOST_OUTBOUND_BYTES: usize = 20971520;
        pub const HOST_INBOUND_FRAMES: usize = 256;
        pub const HOST_INBOUND_BYTES: usize = 20971520;
    }

    pub mod timers {
        pub const PRIORITIES: &[&str] = &["high", "normal", "low"];
        pub const MIN_EVERY_MS: usize = 50;
        pub const MAX_SECONDS: usize = 86400;
        pub const MAX_REGISTRATIONS: usize = 64;
        pub const MAX_NAME_BYTES: usize = 64;
    }

    pub mod ax_snapshot {
        pub const ROOTS: &[&str] = &["windows", "menu_bar"];
        pub const DEFAULT_MAX_NODES: usize = 3000;
        pub const TIMEOUT_MS: usize = 5000;
        pub const COLUMNS: &[&str] =
            &["handles", "roles", "titles", "frames", "parents", "enabled"];
    }

    pub mod apple_events {
        pub const SCRIPT_BYTES: usize = 65536;
        pub const RESULT_BYTES: usize = 1048576;
        pub const DEFAULT_TIMEOUT_MS: usize = 10000;
        pub const MAX_TIMEOUT_MS: usize = 30000;
        pub const CONCURRENCY: usize = 4;
        pub const OPERATIONS: &[&str] = &[
            "browser_tabs",
            "browser_select",
            "browser_tab_index",
            "browser_tab_move",
            "shortcuts_list",
            "shortcut_run",
            "chat_submit",
        ];
    }

    pub mod errors {
        pub const UNKNOWN_METHOD: &str = "unknown method: <method>";
        pub const UNKNOWN_PLUGIN: &str = "unknown plugin: <plugin>";
        pub const PROTOCOL_MISMATCH: &str = "protocol version mismatch: host v<H>, plugin v1";
        pub const MOUNT_REPEATED: &str = "plugin.mount may only be called once";
        pub const HOST_CLOSED: &str = "host closed transport";
        pub const HOST_CALL_TIMEOUT: &str = "host call timed out";
        pub const FRAME_OVERFLOW: &str = "frame exceeded maximum byte limit";
        pub const CAPABILITY_DENIED: &str = "missing <capability> capability";
        pub const REQUEST_CAPACITY: &str = "plugin request capacity exceeded";
        pub const HOST_CALL_CAPACITY: &str = "host call capacity exceeded";
        pub const DEADLINE_EXCEEDED: &str = "deadline exceeded";
        pub const CANCELLED: &str = "request cancelled";
        pub const CONFIRMATION_REQUIRED: &str = "requires a perform the user confirmed";
        pub const USER_REQUEST_REQUIRED: &str = "requires the user to be using the plugin";
    }

    pub mod methods {
        pub mod host_to_plugin {
            pub const PLUGIN_MOUNT: &str = "plugin.mount";
            pub const PING: &str = "ping";
            pub const ITEMS_QUERY: &str = "items.query";
            pub const HINTS_COLLECT: &str = "hints.collect";
            pub const HINTS_TEXT_GRID: &str = "hints.text_grid";
            pub const HINTS_VALIDATE: &str = "hints.validate";
            pub const PERFORM: &str = "perform";
            pub const PLUGIN_SNAPSHOT: &str = "plugin.snapshot";
            pub const DOCTOR_CHECK: &str = "doctor.check";
            pub const SERVICE_CALL: &str = "service.call";
        }
        pub mod plugin_to_host {
            pub const HOST_OPEN: &str = "host.open";
            pub const HOST_FETCH: &str = "host.fetch";
            pub const HOST_APP: &str = "host.app";
            pub const HOST_AX: &str = "host.ax";
            pub const HOST_AE: &str = "host.ae";
            pub const HOST_WIFI: &str = "host.wifi";
            pub const HOST_POWER: &str = "host.power";
            pub const HOST_PROCESS_TABLE: &str = "host.process_table";
            pub const HOST_HARDWARE: &str = "host.hardware";
            pub const HOST_SERVICE_CALL: &str = "host.service_call";
            pub const HOST_EMIT: &str = "host.emit";
            pub const HOST_STATUS_READ: &str = "host.status_read";
            pub const HOST_INPUT: &str = "host.input";
            pub const HOST_SYSTEM: &str = "host.system";
            pub const HOST_AUDIO: &str = "host.audio";
            pub const HOST_APP_ITEMS: &str = "host.app_items";
            pub const HOST_CALENDAR: &str = "host.calendar";
            pub const HOST_PROCESS_SIGNAL: &str = "host.process_signal";
            pub const HOST_CLIPBOARD: &str = "host.clipboard";
            pub const HOST_WINDOWS: &str = "host.windows";
            pub const HOST_NAVIGATE: &str = "host.navigate";
            pub const HOST_NOTIFY: &str = "host.notify";
            pub const HOST_ALERT: &str = "host.alert";
            pub const HOST_COMMAND: &str = "host.command";
            pub const HOST_STATUS_EVAL: &str = "host.status_eval";
        }
    }

    pub const CAPABILITIES: &[&str] = &[
        "accessibility",
        "app_control",
        "app_items",
        "apple_events",
        "audio_devices",
        "calendar",
        "clipboard_read",
        "clipboard_write",
        "fetch_loopback",
        "hardware_metrics",
        "host_command",
        "input_paste",
        "network",
        "network_fetch",
        "network_listen",
        "notify",
        "open",
        "power_assertions",
        "process_signal",
        "process_table",
        "status_alert",
        "status_eval",
        "system_actions",
        "wifi_info",
        "windows",
    ];

    pub mod host_events {
        pub const POLL_PREFIX: &str = "core:poll:";
        pub const NAMES: &[&str] = &[
            "core:apps.changed",
            "core:apps.launched",
            "core:apps.terminated",
            "core:focus.changed",
            "core:window.focus.changed",
            "core:windows.catalog",
            "core:windows.focused",
            "core:windows.removed",
            "core:windows.drag_settled",
            "core:windows.rules_changed",
            "core:screens.changed",
            "core:ax.changed",
            "core:config.changed",
            "core:power.changed",
            "core:network.changed",
            "core:volumes.changed",
            "core:log_level.changed",
            "core:calendar.changed",
            "core:clipboard.changed",
            "core:status.observed",
            "core:session.opened",
            "core:system.slept",
            "core:system.woke",
            "core:displays.slept",
            "core:displays.woke",
            "core:screen.locked",
            "core:screen.unlocked",
            "core:displays.changed",
            "core:space.changed",
            "core:user.idle",
            "core:user.active",
            "core:usb.attached",
            "core:usb.detached",
            "core:clock.minute",
            "core:mode.changed",
            "core:hints.shown",
            "core:hints.committed",
            "core:hints.cancelled",
            "core:monitor.triggered",
        ];
        pub const REPLACEMENT: &[&str] = &[
            "core:apps.changed",
            "core:focus.changed",
            "core:window.focus.changed",
            "core:windows.catalog",
            "core:windows.focused",
            "core:windows.rules_changed",
            "core:screens.changed",
            "core:ax.changed",
            "core:config.changed",
            "core:power.changed",
            "core:network.changed",
            "core:volumes.changed",
            "core:log_level.changed",
            "core:calendar.changed",
            "core:status.observed",
            "core:space.changed",
            "core:mode.changed",
        ];
        pub const AX_NOTIFICATIONS: &[&str] = &[
            "AXFocusedUIElementChanged",
            "AXFocusedWindowChanged",
            "AXMainWindowChanged",
            "AXLayoutChanged",
            "AXSelectedChildrenChanged",
            "AXSelectedRowsChanged",
            "AXValueChanged",
            "AXWindowResized",
            "AXWindowMoved",
            "AXWindowCreated",
            "AXWindowMiniaturized",
            "AXWindowDeminiaturized",
            "AXApplicationHidden",
            "AXApplicationShown",
            "AXTitleChanged",
            "AXCreated",
            "AXUIElementDestroyed",
            "AXRowExpanded",
            "AXRowCollapsed",
            "AXMenuOpened",
            "AXMenuClosed",
        ];
    }
}

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FrameKind {
    Call = 1,
    ReplyOk = 2,
    ReplyUnhandled = 3,
    ReplyError = 4,
    Cancel = 5,
    StateSet = 6,
    StatePatch = 7,
    Sub = 8,
    Event = 9,
    Log = 10,
}

impl FrameKind {
    pub const fn from_byte(b: u8) -> Option<Self> {
        match b {
            1 => Some(Self::Call),
            2 => Some(Self::ReplyOk),
            3 => Some(Self::ReplyUnhandled),
            4 => Some(Self::ReplyError),
            5 => Some(Self::Cancel),
            6 => Some(Self::StateSet),
            7 => Some(Self::StatePatch),
            8 => Some(Self::Sub),
            9 => Some(Self::Event),
            10 => Some(Self::Log),
            _ => None,
        }
    }
}

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum MethodTag {
    PluginMount = 1,
    Ping = 2,
    ItemsQuery = 3,
    HintsCollect = 4,
    HintsTextGrid = 5,
    HintsValidate = 6,
    Perform = 7,
    PluginSnapshot = 8,
    DoctorCheck = 9,
    ServiceCall = 10,
    HostOpen = 64,
    HostFetch = 65,
    HostApp = 66,
    HostAx = 67,
    HostAe = 68,
    HostWifi = 69,
    HostPower = 70,
    HostProcessTable = 71,
    HostHardware = 72,
    HostServiceCall = 73,
    HostEmit = 74,
    HostStatusRead = 75,
    HostInput = 76,
    HostSystem = 77,
    HostAudio = 78,
    HostAppItems = 79,
    HostCalendar = 80,
    HostProcessSignal = 81,
    HostClipboard = 82,
    HostWindows = 83,
    HostNavigate = 84,
    HostNotify = 85,
    HostAlert = 86,
    HostCommand = 87,
    HostStatusEval = 88,
}

impl MethodTag {
    pub const fn from_byte(b: u8) -> Option<Self> {
        match b {
            1 => Some(Self::PluginMount),
            2 => Some(Self::Ping),
            3 => Some(Self::ItemsQuery),
            4 => Some(Self::HintsCollect),
            5 => Some(Self::HintsTextGrid),
            6 => Some(Self::HintsValidate),
            7 => Some(Self::Perform),
            8 => Some(Self::PluginSnapshot),
            9 => Some(Self::DoctorCheck),
            10 => Some(Self::ServiceCall),
            64 => Some(Self::HostOpen),
            65 => Some(Self::HostFetch),
            66 => Some(Self::HostApp),
            67 => Some(Self::HostAx),
            68 => Some(Self::HostAe),
            69 => Some(Self::HostWifi),
            70 => Some(Self::HostPower),
            71 => Some(Self::HostProcessTable),
            72 => Some(Self::HostHardware),
            73 => Some(Self::HostServiceCall),
            74 => Some(Self::HostEmit),
            75 => Some(Self::HostStatusRead),
            76 => Some(Self::HostInput),
            77 => Some(Self::HostSystem),
            78 => Some(Self::HostAudio),
            79 => Some(Self::HostAppItems),
            80 => Some(Self::HostCalendar),
            81 => Some(Self::HostProcessSignal),
            82 => Some(Self::HostClipboard),
            83 => Some(Self::HostWindows),
            84 => Some(Self::HostNavigate),
            85 => Some(Self::HostNotify),
            86 => Some(Self::HostAlert),
            87 => Some(Self::HostCommand),
            88 => Some(Self::HostStatusEval),
            _ => None,
        }
    }

    pub const fn wire_name(self) -> &'static str {
        match self {
            Self::PluginMount => "plugin.mount",
            Self::Ping => "ping",
            Self::ItemsQuery => "items.query",
            Self::HintsCollect => "hints.collect",
            Self::HintsTextGrid => "hints.text_grid",
            Self::HintsValidate => "hints.validate",
            Self::Perform => "perform",
            Self::PluginSnapshot => "plugin.snapshot",
            Self::DoctorCheck => "doctor.check",
            Self::ServiceCall => "service.call",
            Self::HostOpen => "host.open",
            Self::HostFetch => "host.fetch",
            Self::HostApp => "host.app",
            Self::HostAx => "host.ax",
            Self::HostAe => "host.ae",
            Self::HostWifi => "host.wifi",
            Self::HostPower => "host.power",
            Self::HostProcessTable => "host.process_table",
            Self::HostHardware => "host.hardware",
            Self::HostServiceCall => "host.service_call",
            Self::HostEmit => "host.emit",
            Self::HostStatusRead => "host.status_read",
            Self::HostInput => "host.input",
            Self::HostSystem => "host.system",
            Self::HostAudio => "host.audio",
            Self::HostAppItems => "host.app_items",
            Self::HostCalendar => "host.calendar",
            Self::HostProcessSignal => "host.process_signal",
            Self::HostClipboard => "host.clipboard",
            Self::HostWindows => "host.windows",
            Self::HostNavigate => "host.navigate",
            Self::HostNotify => "host.notify",
            Self::HostAlert => "host.alert",
            Self::HostCommand => "host.command",
            Self::HostStatusEval => "host.status_eval",
        }
    }

    pub fn from_wire_name(name: &str) -> Option<Self> {
        match name {
            "plugin.mount" => Some(Self::PluginMount),
            "ping" => Some(Self::Ping),
            "items.query" => Some(Self::ItemsQuery),
            "hints.collect" => Some(Self::HintsCollect),
            "hints.text_grid" => Some(Self::HintsTextGrid),
            "hints.validate" => Some(Self::HintsValidate),
            "perform" => Some(Self::Perform),
            "plugin.snapshot" => Some(Self::PluginSnapshot),
            "doctor.check" => Some(Self::DoctorCheck),
            "service.call" => Some(Self::ServiceCall),
            "host.open" => Some(Self::HostOpen),
            "host.fetch" => Some(Self::HostFetch),
            "host.app" => Some(Self::HostApp),
            "host.ax" => Some(Self::HostAx),
            "host.ae" => Some(Self::HostAe),
            "host.wifi" => Some(Self::HostWifi),
            "host.power" => Some(Self::HostPower),
            "host.process_table" => Some(Self::HostProcessTable),
            "host.hardware" => Some(Self::HostHardware),
            "host.service_call" => Some(Self::HostServiceCall),
            "host.emit" => Some(Self::HostEmit),
            "host.status_read" => Some(Self::HostStatusRead),
            "host.input" => Some(Self::HostInput),
            "host.system" => Some(Self::HostSystem),
            "host.audio" => Some(Self::HostAudio),
            "host.app_items" => Some(Self::HostAppItems),
            "host.calendar" => Some(Self::HostCalendar),
            "host.process_signal" => Some(Self::HostProcessSignal),
            "host.clipboard" => Some(Self::HostClipboard),
            "host.windows" => Some(Self::HostWindows),
            "host.navigate" => Some(Self::HostNavigate),
            "host.notify" => Some(Self::HostNotify),
            "host.alert" => Some(Self::HostAlert),
            "host.command" => Some(Self::HostCommand),
            "host.status_eval" => Some(Self::HostStatusEval),
            _ => None,
        }
    }

    pub const fn is_host_to_plugin(self) -> bool {
        let b = self as u8;
        b >= 1 && b <= 63
    }

    pub const fn is_plugin_to_host(self) -> bool {
        let b = self as u8;
        b >= 64 && b <= 127
    }
}

/// Fixed 16-byte Protocol v1 wire header:
/// `[u32 LE payload_len][u16 LE flags][u8 frame_kind][u8 method_tag][u64 LE call_id]`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FrameHeader {
    pub payload_len: u32,
    pub flags: u16,
    pub kind: FrameKind,
    pub method_tag: u8,
    pub call_id: u64,
}

impl FrameHeader {
    pub const BYTE_COUNT: usize = constants::transport::HEADER_BYTES;

    pub fn encode_bytes(&self) -> [u8; Self::BYTE_COUNT] {
        let mut out = [0u8; Self::BYTE_COUNT];
        out[0..4].copy_from_slice(&self.payload_len.to_le_bytes());
        out[4..6].copy_from_slice(&self.flags.to_le_bytes());
        out[6] = self.kind as u8;
        out[7] = self.method_tag;
        out[8..16].copy_from_slice(&self.call_id.to_le_bytes());
        out
    }

    pub fn decode_bytes(raw: [u8; Self::BYTE_COUNT]) -> Result<Self, BinaryError> {
        let payload_len = u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]]);
        let flags = u16::from_le_bytes([raw[4], raw[5]]);
        let kind = FrameKind::from_byte(raw[6])
            .ok_or_else(|| BinaryError::InvalidHeader(format!("unknown frame kind {}", raw[6])))?;
        let method_tag = raw[7];
        let call_id = u64::from_le_bytes([
            raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15],
        ]);

        if payload_len as usize > constants::transport::FRAME_BYTES {
            return Err(BinaryError::FrameOverflow);
        }
        if flags != 0 {
            return Err(BinaryError::InvalidHeader(format!("unknown flags {flags}")));
        }

        match kind {
            FrameKind::Call | FrameKind::ReplyOk | FrameKind::ReplyError => {
                if call_id == 0 {
                    return Err(BinaryError::InvalidHeader("call_id must be >= 1".into()));
                }
                if MethodTag::from_byte(method_tag).is_none() {
                    return Err(BinaryError::InvalidHeader(format!(
                        "unknown method tag {method_tag}"
                    )));
                }
            }
            FrameKind::ReplyUnhandled => {
                if call_id == 0 {
                    return Err(BinaryError::InvalidHeader("call_id must be >= 1".into()));
                }
                if MethodTag::from_byte(method_tag).is_none() {
                    return Err(BinaryError::InvalidHeader(format!(
                        "unknown method tag {method_tag}"
                    )));
                }
                if payload_len != 0 {
                    return Err(BinaryError::InvalidHeader(
                        "reply_unhandled must have empty payload".into(),
                    ));
                }
            }
            FrameKind::Cancel => {
                if call_id == 0 {
                    return Err(BinaryError::InvalidHeader(
                        "cancel call_id must be >= 1".into(),
                    ));
                }
                if method_tag != 0 {
                    return Err(BinaryError::InvalidHeader(
                        "cancel method_tag must be 0".into(),
                    ));
                }
                if payload_len != 0 {
                    return Err(BinaryError::InvalidHeader(
                        "cancel must have empty payload".into(),
                    ));
                }
            }
            FrameKind::StateSet
            | FrameKind::StatePatch
            | FrameKind::Sub
            | FrameKind::Event
            | FrameKind::Log => {
                if call_id != 0 {
                    return Err(BinaryError::InvalidHeader(
                        "non-RPC frame call_id must be 0".into(),
                    ));
                }
                if method_tag != 0 {
                    return Err(BinaryError::InvalidHeader(
                        "non-RPC frame method_tag must be 0".into(),
                    ));
                }
            }
        }

        Ok(Self {
            payload_len,
            flags,
            kind,
            method_tag,
            call_id,
        })
    }
}

/// Top-level Protocol v1 wire frame covering RPC, typed state, events, and diagnostics.
#[derive(Debug, Clone, PartialEq)]
pub enum Frame {
    Call {
        id: u64,
        method: MethodTag,
        deadline_ms: Option<u64>,
        trace: Option<String>,
        params: Vec<u8>,
    },
    ReplyOk {
        id: u64,
        method: MethodTag,
        payload: Vec<u8>,
    },
    ReplyUnhandled {
        id: u64,
        method: MethodTag,
    },
    ReplyError {
        id: u64,
        method: MethodTag,
        message: String,
    },
    Cancel {
        id: u64,
    },
    StateSet(StateSetPayload),
    StatePatch(StatePatchPayload),
    Sub {
        rules: Vec<EventRule>,
    },
    Event {
        name: String,
        payload: BinaryValue,
    },
    Log {
        level: LogLevel,
        msg: String,
        fields: BTreeMap<String, String>,
        trace: Option<String>,
    },
}

impl Frame {
    pub fn encode_parts(&self) -> Result<([u8; FrameHeader::BYTE_COUNT], Vec<u8>), BinaryError> {
        let (kind, method_tag, call_id, payload) = match self {
            Frame::Call {
                id,
                method,
                deadline_ms,
                trace,
                params,
            } => {
                if *id == 0 {
                    return Err(BinaryError::InvalidHeader("call id must be >= 1".into()));
                }
                let mut w = BinaryWriter::with_capacity(16 + params.len());
                match deadline_ms {
                    Some(ms) => {
                        w.write_u8(1);
                        w.write_u64(*ms);
                    }
                    None => w.write_u8(0),
                }
                match trace {
                    Some(t) => {
                        w.write_u8(1);
                        w.write_str(t);
                    }
                    None => w.write_u8(0),
                }
                w.write_bytes(params);
                (FrameKind::Call, *method as u8, *id, w.into_vec())
            }
            Frame::ReplyOk {
                id,
                method,
                payload,
            } => {
                if *id == 0 {
                    return Err(BinaryError::InvalidHeader("reply id must be >= 1".into()));
                }
                (FrameKind::ReplyOk, *method as u8, *id, payload.clone())
            }
            Frame::ReplyUnhandled { id, method } => {
                if *id == 0 {
                    return Err(BinaryError::InvalidHeader("reply id must be >= 1".into()));
                }
                (FrameKind::ReplyUnhandled, *method as u8, *id, Vec::new())
            }
            Frame::ReplyError {
                id,
                method,
                message,
            } => {
                if *id == 0 {
                    return Err(BinaryError::InvalidHeader("reply id must be >= 1".into()));
                }
                let mut w = BinaryWriter::with_capacity(4 + message.len());
                w.write_str(message);
                (FrameKind::ReplyError, *method as u8, *id, w.into_vec())
            }
            Frame::Cancel { id } => {
                if *id == 0 {
                    return Err(BinaryError::InvalidHeader("cancel id must be >= 1".into()));
                }
                (FrameKind::Cancel, 0, *id, Vec::new())
            }
            Frame::StateSet(state) => (FrameKind::StateSet, 0, 0, state.encode_binary()),
            Frame::StatePatch(patch) => (FrameKind::StatePatch, 0, 0, patch.encode_binary()),
            Frame::Sub { rules } => {
                let mut w = BinaryWriter::with_capacity(64);
                w.write_u32(rules.len() as u32);
                for rule in rules {
                    rule.encode_to(&mut w);
                }
                (FrameKind::Sub, 0, 0, w.into_vec())
            }
            Frame::Event { name, payload } => {
                let mut w = BinaryWriter::with_capacity(32 + name.len());
                w.write_str(name);
                payload.encode_to(&mut w);
                (FrameKind::Event, 0, 0, w.into_vec())
            }
            Frame::Log {
                level,
                msg,
                fields,
                trace,
            } => {
                let mut w = BinaryWriter::with_capacity(32 + msg.len());
                level.encode_to(&mut w);
                w.write_str(msg);
                w.write_u32(fields.len() as u32);
                for (k, v) in fields {
                    w.write_str(k);
                    w.write_str(v);
                }
                match trace {
                    Some(t) => {
                        w.write_u8(1);
                        w.write_str(t);
                    }
                    None => w.write_u8(0),
                }
                (FrameKind::Log, 0, 0, w.into_vec())
            }
        };

        if payload.len() > constants::transport::FRAME_BYTES {
            return Err(BinaryError::FrameOverflow);
        }
        let header = FrameHeader {
            payload_len: payload.len() as u32,
            flags: 0,
            kind,
            method_tag,
            call_id,
        };
        Ok((header.encode_bytes(), payload))
    }

    pub fn decode_parts(header: FrameHeader, payload: &[u8]) -> Result<Self, BinaryError> {
        if payload.len() != header.payload_len as usize {
            return Err(BinaryError::Truncated);
        }
        match header.kind {
            FrameKind::Call => {
                let method = MethodTag::from_byte(header.method_tag).ok_or_else(|| {
                    BinaryError::InvalidHeader(format!("unknown method tag {}", header.method_tag))
                })?;
                let body = CallPayload::decode_binary(payload)?;
                Ok(Frame::Call {
                    id: header.call_id,
                    method,
                    deadline_ms: body.deadline_ms,
                    trace: body.trace,
                    params: body.params,
                })
            }
            FrameKind::ReplyOk => {
                let method = MethodTag::from_byte(header.method_tag).ok_or_else(|| {
                    BinaryError::InvalidHeader(format!("unknown method tag {}", header.method_tag))
                })?;
                Ok(Frame::ReplyOk {
                    id: header.call_id,
                    method,
                    payload: payload.to_vec(),
                })
            }
            FrameKind::ReplyUnhandled => {
                let method = MethodTag::from_byte(header.method_tag).ok_or_else(|| {
                    BinaryError::InvalidHeader(format!("unknown method tag {}", header.method_tag))
                })?;
                Ok(Frame::ReplyUnhandled {
                    id: header.call_id,
                    method,
                })
            }
            FrameKind::ReplyError => {
                let method = MethodTag::from_byte(header.method_tag).ok_or_else(|| {
                    BinaryError::InvalidHeader(format!("unknown method tag {}", header.method_tag))
                })?;
                let body = ReplyErrorPayload::decode_binary(payload)?;
                Ok(Frame::ReplyError {
                    id: header.call_id,
                    method,
                    message: body.message,
                })
            }
            FrameKind::Cancel => Ok(Frame::Cancel { id: header.call_id }),
            FrameKind::StateSet => Ok(Frame::StateSet(StateSetPayload::decode_binary(payload)?)),
            FrameKind::StatePatch => Ok(Frame::StatePatch(StatePatchPayload::decode_binary(
                payload,
            )?)),
            FrameKind::Sub => {
                let body = SubPayload::decode_binary(payload)?;
                Ok(Frame::Sub { rules: body.rules })
            }
            FrameKind::Event => {
                let body = EventPayload::decode_binary(payload)?;
                Ok(Frame::Event {
                    name: body.name,
                    payload: body.payload,
                })
            }
            FrameKind::Log => {
                let body = LogPayload::decode_binary(payload)?;
                Ok(Frame::Log {
                    level: body.level,
                    msg: body.msg,
                    fields: body.fields,
                    trace: body.trace,
                })
            }
        }
    }
}

/// Structured log severity level ordered from quietest to most verbose.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum LogLevel {
    Off = 0,
    Error = 1,
    Warn = 2,
    Info = 3,
    Debug = 4,
    Trace = 5,
}

impl BinaryEncode for LogLevel {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u8(*self as u8);
    }
}

impl BinaryDecode for LogLevel {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => Ok(Self::Off),
            1 => Ok(Self::Error),
            2 => Ok(Self::Warn),
            3 => Ok(Self::Info),
            4 => Ok(Self::Debug),
            5 => Ok(Self::Trace),
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Coalescing slack tier for plugin timer registrations on the shared host clock.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TimerPriority {
    High = 0,
    Normal = 1,
    Low = 2,
}

impl BinaryEncode for TimerPriority {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u8(*self as u8);
    }
}

impl BinaryDecode for TimerPriority {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => Ok(Self::High),
            1 => Ok(Self::Normal),
            2 => Ok(Self::Low),
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Root tree walked by host.ax snapshot.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AxSnapshotRoot {
    Windows = 0,
    MenuBar = 1,
}

impl BinaryEncode for AxSnapshotRoot {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u8(*self as u8);
    }
}

impl BinaryDecode for AxSnapshotRoot {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => Ok(Self::Windows),
            1 => Ok(Self::MenuBar),
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Modifier keys accepted by host.app post_keys.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum KeyModifier {
    Command = 0,
    Control = 1,
    Option = 2,
    Shift = 3,
}

impl BinaryEncode for KeyModifier {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u8(*self as u8);
    }
}

impl BinaryDecode for KeyModifier {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => Ok(Self::Command),
            1 => Ok(Self::Control),
            2 => Ok(Self::Option),
            3 => Ok(Self::Shift),
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Semantic salience tier for items and hint targets.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ItemPriority {
    Low = 0,
    Normal = 1,
    Important = 2,
    Urgent = 3,
}

impl BinaryEncode for ItemPriority {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u8(*self as u8);
    }
}

impl BinaryDecode for ItemPriority {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => Ok(Self::Low),
            1 => Ok(Self::Normal),
            2 => Ok(Self::Important),
            3 => Ok(Self::Urgent),
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Modified Return chord used to submit a Flashlight row or bang.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SubmitVariant {
    Shift = 0,
    Option = 1,
}

impl BinaryEncode for SubmitVariant {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u8(*self as u8);
    }
}

impl BinaryDecode for SubmitVariant {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => Ok(Self::Shift),
            1 => Ok(Self::Option),
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Health severity reported by doctor.check.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DoctorStatus {
    Ok = 0,
    Warn = 1,
    Error = 2,
}

impl BinaryEncode for DoctorStatus {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u8(*self as u8);
    }
}

impl BinaryDecode for DoctorStatus {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => Ok(Self::Ok),
            1 => Ok(Self::Warn),
            2 => Ok(Self::Error),
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Declarative icon specification for a Flashlight row or bang.
#[derive(Debug, Clone, PartialEq)]
pub enum ItemIcon {
    Bundle {
        bundle_id: String,
        fallback_scheme: Option<String>,
    },
    Bundles {
        bundle_ids: Vec<String>,
        fallback_scheme: Option<String>,
    },
    Pid {
        pid: i32,
        gui_only: Option<bool>,
    },
    File {
        path: String,
    },
    Scheme {
        scheme: String,
    },
    Terminal,
    Hidden,
}

impl BinaryEncode for ItemIcon {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Bundle {
                bundle_id,
                fallback_scheme,
            } => {
                w.write_u8(0);
                w.write_str(bundle_id);
                match fallback_scheme {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_str(opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::Bundles {
                bundle_ids,
                fallback_scheme,
            } => {
                w.write_u8(1);
                w.write_u32((bundle_ids).len() as u32);
                for elem_0 in bundle_ids {
                    w.write_str(elem_0);
                }
                match fallback_scheme {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_str(opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::Pid { pid, gui_only } => {
                w.write_u8(2);
                w.write_i32(*pid);
                match gui_only {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_bool(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::File { path } => {
                w.write_u8(3);
                w.write_str(path);
            }
            Self::Scheme { scheme } => {
                w.write_u8(4);
                w.write_str(scheme);
            }
            Self::Terminal => w.write_u8(5),
            Self::Hidden => w.write_u8(6),
        }
    }
}

impl BinaryDecode for ItemIcon {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let bundle_id = r.read_string()?;
                let fallback_scheme = if r.read_option_present()? {
                    let opt_0 = r.read_string()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Bundle {
                    bundle_id,
                    fallback_scheme,
                })
            }
            1 => {
                let cnt_0 = r.read_count(1)?;
                let mut vec_0 = Vec::with_capacity(cnt_0);
                for _ in 0..cnt_0 {
                    let item_0 = r.read_string()?;
                    vec_0.push(item_0);
                }
                let bundle_ids = vec_0;
                let fallback_scheme = if r.read_option_present()? {
                    let opt_0 = r.read_string()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Bundles {
                    bundle_ids,
                    fallback_scheme,
                })
            }
            2 => {
                let pid = r.read_i32()?;
                let gui_only = if r.read_option_present()? {
                    let opt_0 = r.read_bool()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Pid { pid, gui_only })
            }
            3 => {
                let path = r.read_string()?;
                Ok(Self::File { path })
            }
            4 => {
                let scheme = r.read_string()?;
                Ok(Self::Scheme { scheme })
            }
            5 => Ok(Self::Terminal),
            6 => Ok(Self::Hidden),
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Per-submit-variant (Shift-Return / Option-Return) override declared on an Item.
#[derive(Debug, Clone, PartialEq)]
pub struct ItemVariant {
    pub confirm: Option<String>,
    pub effect: Option<Effect>,
    pub payload: Option<String>,
}

impl BinaryEncode for ItemVariant {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.confirm {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.effect {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
        match &self.payload {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for ItemVariant {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let confirm = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let effect = if r.read_option_present()? {
            let opt_0 = Effect::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        let payload = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(ItemVariant {
            confirm,
            effect,
            payload,
        })
    }
}

/// Axis-aligned rectangle in global NSScreen coordinates (AppKit points).
#[derive(Debug, Clone, PartialEq)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl BinaryEncode for Rect {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_f64(*&self.x);
        w.write_f64(*&self.y);
        w.write_f64(*&self.width);
        w.write_f64(*&self.height);
    }
}

impl BinaryDecode for Rect {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let x = r.read_f64()?;
        let y = r.read_f64()?;
        let width = r.read_f64()?;
        let height = r.read_f64()?;
        Ok(Rect {
            x,
            y,
            width,
            height,
        })
    }
}

/// Closed host-executed effect attached to an Item.
#[derive(Debug, Clone, PartialEq)]
pub enum Effect {
    CopyText { text: String },
    InsertText { text: String },
    Open { url: String },
}

impl BinaryEncode for Effect {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::CopyText { text } => {
                w.write_u8(0);
                w.write_str(text);
            }
            Self::InsertText { text } => {
                w.write_u8(1);
                w.write_str(text);
            }
            Self::Open { url } => {
                w.write_u8(2);
                w.write_str(url);
            }
        }
    }
}

impl BinaryDecode for Effect {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let text = r.read_string()?;
                Ok(Self::CopyText { text })
            }
            1 => {
                let text = r.read_string()?;
                Ok(Self::InsertText { text })
            }
            2 => {
                let url = r.read_string()?;
                Ok(Self::Open { url })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Unified item for pushed catalogs (state_set / state_patch), live source searches, and per-keystroke evaluator answers.
#[derive(Debug, Clone, PartialEq)]
pub struct Item {
    /// Stable identifier within source for delta patching and deduplication.
    pub id: String,
    /// Manifest sources[].name; required for catalog and live-source items, omitted for evaluator answers.
    pub source: Option<String>,
    pub title: String,
    pub subtitle: Option<String>,
    pub url: Option<String>,
    pub metadata: Option<BTreeMap<String, String>>,
    pub effect: Option<Effect>,
    pub confirm: Option<String>,
    pub priority: Option<ItemPriority>,
    /// Source-defined ordering tie-break (lowest first) for empty queries and equal scores.
    pub order: Option<u32>,
    /// Explicit declarative row icon.
    pub icon: Option<ItemIcon>,
    /// Explicit stable key for frecency ranking across sessions.
    pub frecency_key: Option<String>,
    /// Per-submit-variant overrides keyed by SubmitVariant wire name (shift, option).
    pub variants: Option<BTreeMap<String, ItemVariant>>,
}

impl BinaryEncode for Item {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.id);
        match &self.source {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        w.write_str(&self.title);
        match &self.subtitle {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.url {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.metadata {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32((opt_0).len() as u32);
                for (mk_1, mv_1) in opt_0 {
                    w.write_str(mk_1);
                    w.write_str(mv_1);
                }
            }
            None => w.write_u8(0),
        }
        match &self.effect {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
        match &self.confirm {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.priority {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
        match &self.order {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.icon {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
        match &self.frecency_key {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.variants {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32((opt_0).len() as u32);
                for (mk_1, mv_1) in opt_0 {
                    w.write_str(mk_1);
                    (mv_1).encode_to(w);
                }
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for Item {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let id = r.read_string()?;
        let source = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let title = r.read_string()?;
        let subtitle = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let url = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let metadata = if r.read_option_present()? {
            let cnt_1 = r.read_count(4)?;
            let mut map_1 = BTreeMap::new();
            for _ in 0..cnt_1 {
                let mk_1 = r.read_string()?;
                let mv_1 = r.read_string()?;
                if map_1.insert(mk_1.clone(), mv_1).is_some() {
                    return Err(BinaryError::DuplicateMapKey(mk_1));
                }
            }
            let opt_0 = map_1;
            Some(opt_0)
        } else {
            None
        };
        let effect = if r.read_option_present()? {
            let opt_0 = Effect::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        let confirm = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let priority = if r.read_option_present()? {
            let opt_0 = ItemPriority::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        let order = if r.read_option_present()? {
            let opt_0 = r.read_u32()?;
            Some(opt_0)
        } else {
            None
        };
        let icon = if r.read_option_present()? {
            let opt_0 = ItemIcon::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        let frecency_key = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let variants = if r.read_option_present()? {
            let cnt_1 = r.read_count(4)?;
            let mut map_1 = BTreeMap::new();
            for _ in 0..cnt_1 {
                let mk_1 = r.read_string()?;
                let mv_1 = ItemVariant::decode_from(r)?;
                if map_1.insert(mk_1.clone(), mv_1).is_some() {
                    return Err(BinaryError::DuplicateMapKey(mk_1));
                }
            }
            let opt_0 = map_1;
            Some(opt_0)
        } else {
            None
        };
        Ok(Item {
            id,
            source,
            title,
            subtitle,
            url,
            metadata,
            effect,
            confirm,
            priority,
            order,
            icon,
            frecency_key,
            variants,
        })
    }
}

/// Interactive hint target reported by hints.collect.
#[derive(Debug, Clone, PartialEq)]
pub struct HintTarget {
    pub id: String,
    pub frame: Rect,
    pub role: Option<String>,
    pub label: Option<String>,
    pub url: Option<String>,
    pub pid: Option<i32>,
    pub priority: Option<ItemPriority>,
    pub context_id: Option<String>,
}

impl BinaryEncode for HintTarget {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.id);
        (&self.frame).encode_to(w);
        match &self.role {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.label {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.url {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.pid {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.priority {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
        match &self.context_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HintTarget {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let id = r.read_string()?;
        let frame = Rect::decode_from(r)?;
        let role = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let label = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let url = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let pid = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        let priority = if r.read_option_present()? {
            let opt_0 = ItemPriority::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        let context_id = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HintTarget {
            id,
            frame,
            role,
            label,
            url,
            pid,
            priority,
            context_id,
        })
    }
}

/// Cell dimensions and origin padding in AppKit points for hints.text_grid.
#[derive(Debug, Clone, PartialEq)]
pub struct TextGridCell {
    pub width: f64,
    pub height: f64,
    pub pad_x: f64,
    pub pad_y: f64,
}

impl BinaryEncode for TextGridCell {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_f64(*&self.width);
        w.write_f64(*&self.height);
        w.write_f64(*&self.pad_x);
        w.write_f64(*&self.pad_y);
    }
}

impl BinaryDecode for TextGridCell {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let width = r.read_f64()?;
        let height = r.read_f64()?;
        let pad_x = r.read_f64()?;
        let pad_y = r.read_f64()?;
        Ok(TextGridCell {
            width,
            height,
            pad_x,
            pad_y,
        })
    }
}

/// One line in a hints.text_grid reply: plain captured cell text or an expanded status format.
#[derive(Debug, Clone, PartialEq)]
pub enum TextGridLine {
    Text {
        row: u32,
        column: u32,
        text: String,
    },
    Format {
        row: u32,
        column: u32,
        width: u32,
        format: String,
    },
}

impl BinaryEncode for TextGridLine {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Text { row, column, text } => {
                w.write_u8(0);
                w.write_u32(*row);
                w.write_u32(*column);
                w.write_str(text);
            }
            Self::Format {
                row,
                column,
                width,
                format,
            } => {
                w.write_u8(1);
                w.write_u32(*row);
                w.write_u32(*column);
                w.write_u32(*width);
                w.write_str(format);
            }
        }
    }
}

impl BinaryDecode for TextGridLine {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let row = r.read_u32()?;
                let column = r.read_u32()?;
                let text = r.read_string()?;
                Ok(Self::Text { row, column, text })
            }
            1 => {
                let row = r.read_u32()?;
                let column = r.read_u32()?;
                let width = r.read_u32()?;
                let format = r.read_string()?;
                Ok(Self::Format {
                    row,
                    column,
                    width,
                    format,
                })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Rotating status segment lines driven by the host clock.
#[derive(Debug, Clone, PartialEq)]
pub struct CarouselValue {
    pub prefix: Option<String>,
    pub lines: Vec<String>,
    pub cycle_seconds: u32,
}

impl BinaryEncode for CarouselValue {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.prefix {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        w.write_u32((&self.lines).len() as u32);
        for elem_0 in &self.lines {
            w.write_str(elem_0);
        }
        w.write_u32(*&self.cycle_seconds);
    }
}

impl BinaryDecode for CarouselValue {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let prefix = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_string()?;
            vec_0.push(item_0);
        }
        let lines = vec_0;
        let cycle_seconds = r.read_u32()?;
        Ok(CarouselValue {
            prefix,
            lines,
            cycle_seconds,
        })
    }
}

/// One published status segment value: plain markup text (empty clears) or a host-rotated carousel.
#[derive(Debug, Clone, PartialEq)]
pub enum StatusValue {
    Text {
        value: String,
    },
    Carousel {
        prefix: Option<String>,
        lines: Vec<String>,
        cycle_seconds: u32,
    },
}

impl BinaryEncode for StatusValue {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Text { value } => {
                w.write_u8(0);
                w.write_str(value);
            }
            Self::Carousel {
                prefix,
                lines,
                cycle_seconds,
            } => {
                w.write_u8(1);
                match prefix {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_str(opt_0);
                    }
                    None => w.write_u8(0),
                }
                w.write_u32((lines).len() as u32);
                for elem_0 in lines {
                    w.write_str(elem_0);
                }
                w.write_u32(*cycle_seconds);
            }
        }
    }
}

impl BinaryDecode for StatusValue {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let value = r.read_string()?;
                Ok(Self::Text { value })
            }
            1 => {
                let prefix = if r.read_option_present()? {
                    let opt_0 = r.read_string()?;
                    Some(opt_0)
                } else {
                    None
                };
                let cnt_0 = r.read_count(1)?;
                let mut vec_0 = Vec::with_capacity(cnt_0);
                for _ in 0..cnt_0 {
                    let item_0 = r.read_string()?;
                    vec_0.push(item_0);
                }
                let lines = vec_0;
                let cycle_seconds = r.read_u32()?;
                Ok(Self::Carousel {
                    prefix,
                    lines,
                    cycle_seconds,
                })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// One host-clock timer registration inside StateSetPayload::Timers.
#[derive(Debug, Clone, PartialEq)]
pub enum TimerSpec {
    Every {
        seconds: f64,
        priority: TimerPriority,
    },
    After {
        seconds: f64,
        priority: TimerPriority,
    },
}

impl BinaryEncode for TimerSpec {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Every { seconds, priority } => {
                w.write_u8(0);
                w.write_f64(*seconds);
                (priority).encode_to(w);
            }
            Self::After { seconds, priority } => {
                w.write_u8(1);
                w.write_f64(*seconds);
                (priority).encode_to(w);
            }
        }
    }
}

impl BinaryDecode for TimerSpec {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let seconds = r.read_f64()?;
                let priority = TimerPriority::decode_from(r)?;
                Ok(Self::Every { seconds, priority })
            }
            1 => {
                let seconds = r.read_f64()?;
                let priority = TimerPriority::decode_from(r)?;
                Ok(Self::After { seconds, priority })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Centred host status alert returned in a perform reply.
#[derive(Debug, Clone, PartialEq)]
pub struct Alert {
    pub title: String,
    pub value: Option<String>,
    pub widest_value: Option<String>,
}

impl BinaryEncode for Alert {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.title);
        match &self.value {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.widest_value {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for Alert {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let title = r.read_string()?;
        let value = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let widest_value = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(Alert {
            title,
            value,
            widest_value,
        })
    }
}

/// One dynamic host-side event subscription filter sent via sub.
#[derive(Debug, Clone, PartialEq)]
pub struct EventRule {
    /// Exact core:* or <plugin>:* event name or trailing wildcard glob (e.g. core:apps.*).
    pub event: String,
    /// Optional process id filter; host drops events for other pids before serialization.
    pub pid: Option<i32>,
    /// Optional exact bundle identifier filter.
    pub bundle_id: Option<String>,
    /// Optional AX notification allowlist when event is core:ax.changed.
    pub notifications: Option<Vec<String>>,
}

impl BinaryEncode for EventRule {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.event);
        match &self.pid {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.bundle_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.notifications {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32((opt_0).len() as u32);
                for elem_1 in opt_0 {
                    w.write_str(elem_1);
                }
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for EventRule {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let event = r.read_string()?;
        let pid = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        let bundle_id = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let notifications = if r.read_option_present()? {
            let cnt_1 = r.read_count(1)?;
            let mut vec_1 = Vec::with_capacity(cnt_1);
            for _ in 0..cnt_1 {
                let item_1 = r.read_string()?;
                vec_1.push(item_1);
            }
            let opt_0 = vec_1;
            Some(opt_0)
        } else {
            None
        };
        Ok(EventRule {
            event,
            pid,
            bundle_id,
            notifications,
        })
    }
}

/// One key chord synthesized by host.app post_keys.
#[derive(Debug, Clone, PartialEq)]
pub struct KeyChord {
    pub key_code: u16,
    pub modifiers: Vec<KeyModifier>,
}

impl BinaryEncode for KeyChord {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u16(*&self.key_code);
        w.write_u32((&self.modifiers).len() as u32);
        for elem_0 in &self.modifiers {
            (elem_0).encode_to(w);
        }
    }
}

impl BinaryDecode for KeyChord {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let key_code = r.read_u16()?;
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = KeyModifier::decode_from(r)?;
            vec_0.push(item_0);
        }
        let modifiers = vec_0;
        Ok(KeyChord {
            key_code,
            modifiers,
        })
    }
}

/// Focused application geometry supplied on core-command performs.
#[derive(Debug, Clone, PartialEq)]
pub struct PerformContext {
    pub bundle_id: String,
    pub pid: i32,
    pub front_window_frame: Option<Rect>,
}

impl BinaryEncode for PerformContext {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.bundle_id);
        w.write_i32(*&self.pid);
        match &self.front_window_frame {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for PerformContext {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let bundle_id = r.read_string()?;
        let pid = r.read_i32()?;
        let front_window_frame = if r.read_option_present()? {
            let opt_0 = Rect::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        Ok(PerformContext {
            bundle_id,
            pid,
            front_window_frame,
        })
    }
}

/// Binary payload carried by FrameKind::Call.
#[derive(Debug, Clone, PartialEq)]
pub struct CallPayload {
    pub deadline_ms: Option<u64>,
    pub trace: Option<String>,
    pub params: Vec<u8>,
}

impl BinaryEncode for CallPayload {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.deadline_ms {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.trace {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        w.write_bytes(&self.params);
    }
}

impl BinaryDecode for CallPayload {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let deadline_ms = if r.read_option_present()? {
            let opt_0 = r.read_u64()?;
            Some(opt_0)
        } else {
            None
        };
        let trace = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let params = r.read_bytes()?;
        Ok(CallPayload {
            deadline_ms,
            trace,
            params,
        })
    }
}

/// Binary payload carried by FrameKind::ReplyError.
#[derive(Debug, Clone, PartialEq)]
pub struct ReplyErrorPayload {
    pub message: String,
}

impl BinaryEncode for ReplyErrorPayload {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.message);
    }
}

impl BinaryDecode for ReplyErrorPayload {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let message = r.read_string()?;
        Ok(ReplyErrorPayload { message })
    }
}

/// Direct zero-AST typed payload for FrameKind::StateSet.
#[derive(Debug, Clone, PartialEq)]
pub enum StateSetPayload {
    Catalog {
        source: String,
        items: Vec<Item>,
    },
    Status {
        segments: BTreeMap<String, StatusValue>,
    },
    Timers {
        registrations: BTreeMap<String, TimerSpec>,
    },
    Raw {
        key: String,
        value: BinaryValue,
    },
}

impl BinaryEncode for StateSetPayload {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Catalog { source, items } => {
                w.write_u8(0);
                w.write_str(source);
                w.write_u32((items).len() as u32);
                for elem_0 in items {
                    (elem_0).encode_to(w);
                }
            }
            Self::Status { segments } => {
                w.write_u8(1);
                w.write_u32((segments).len() as u32);
                for (mk_0, mv_0) in segments {
                    w.write_str(mk_0);
                    (mv_0).encode_to(w);
                }
            }
            Self::Timers { registrations } => {
                w.write_u8(2);
                w.write_u32((registrations).len() as u32);
                for (mk_0, mv_0) in registrations {
                    w.write_str(mk_0);
                    (mv_0).encode_to(w);
                }
            }
            Self::Raw { key, value } => {
                w.write_u8(3);
                w.write_str(key);
                (value).encode_to(w);
            }
        }
    }
}

impl BinaryDecode for StateSetPayload {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let source = r.read_string()?;
                let cnt_0 = r.read_count(1)?;
                let mut vec_0 = Vec::with_capacity(cnt_0);
                for _ in 0..cnt_0 {
                    let item_0 = Item::decode_from(r)?;
                    vec_0.push(item_0);
                }
                let items = vec_0;
                Ok(Self::Catalog { source, items })
            }
            1 => {
                let cnt_0 = r.read_count(4)?;
                let mut map_0 = BTreeMap::new();
                for _ in 0..cnt_0 {
                    let mk_0 = r.read_string()?;
                    let mv_0 = StatusValue::decode_from(r)?;
                    if map_0.insert(mk_0.clone(), mv_0).is_some() {
                        return Err(BinaryError::DuplicateMapKey(mk_0));
                    }
                }
                let segments = map_0;
                Ok(Self::Status { segments })
            }
            2 => {
                let cnt_0 = r.read_count(4)?;
                let mut map_0 = BTreeMap::new();
                for _ in 0..cnt_0 {
                    let mk_0 = r.read_string()?;
                    let mv_0 = TimerSpec::decode_from(r)?;
                    if map_0.insert(mk_0.clone(), mv_0).is_some() {
                        return Err(BinaryError::DuplicateMapKey(mk_0));
                    }
                }
                let registrations = map_0;
                Ok(Self::Timers { registrations })
            }
            3 => {
                let key = r.read_string()?;
                let value = BinaryValue::decode_from(r)?;
                Ok(Self::Raw { key, value })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Direct zero-AST typed payload for FrameKind::StatePatch.
#[derive(Debug, Clone, PartialEq)]
pub struct StatePatchPayload {
    pub source: String,
    pub upsert: Vec<Item>,
    pub remove: Vec<String>,
}

impl BinaryEncode for StatePatchPayload {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.source);
        w.write_u32((&self.upsert).len() as u32);
        for elem_0 in &self.upsert {
            (elem_0).encode_to(w);
        }
        w.write_u32((&self.remove).len() as u32);
        for elem_0 in &self.remove {
            w.write_str(elem_0);
        }
    }
}

impl BinaryDecode for StatePatchPayload {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let source = r.read_string()?;
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = Item::decode_from(r)?;
            vec_0.push(item_0);
        }
        let upsert = vec_0;
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_string()?;
            vec_0.push(item_0);
        }
        let remove = vec_0;
        Ok(StatePatchPayload {
            source,
            upsert,
            remove,
        })
    }
}

/// Binary payload for FrameKind::Sub.
#[derive(Debug, Clone, PartialEq)]
pub struct SubPayload {
    pub rules: Vec<EventRule>,
}

impl BinaryEncode for SubPayload {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.rules).len() as u32);
        for elem_0 in &self.rules {
            (elem_0).encode_to(w);
        }
    }
}

impl BinaryDecode for SubPayload {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = EventRule::decode_from(r)?;
            vec_0.push(item_0);
        }
        let rules = vec_0;
        Ok(SubPayload { rules })
    }
}

/// Binary payload for FrameKind::Event.
#[derive(Debug, Clone, PartialEq)]
pub struct EventPayload {
    pub name: String,
    pub payload: BinaryValue,
}

impl BinaryEncode for EventPayload {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.name);
        (&self.payload).encode_to(w);
    }
}

impl BinaryDecode for EventPayload {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let name = r.read_string()?;
        let payload = BinaryValue::decode_from(r)?;
        Ok(EventPayload { name, payload })
    }
}

/// Binary payload for FrameKind::Log.
#[derive(Debug, Clone, PartialEq)]
pub struct LogPayload {
    pub level: LogLevel,
    pub msg: String,
    pub fields: BTreeMap<String, String>,
    pub trace: Option<String>,
}

impl BinaryEncode for LogPayload {
    fn encode_to(&self, w: &mut BinaryWriter) {
        (&self.level).encode_to(w);
        w.write_str(&self.msg);
        w.write_u32((&self.fields).len() as u32);
        for (mk_0, mv_0) in &self.fields {
            w.write_str(mk_0);
            w.write_str(mv_0);
        }
        match &self.trace {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for LogPayload {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let level = LogLevel::decode_from(r)?;
        let msg = r.read_string()?;
        let cnt_0 = r.read_count(4)?;
        let mut map_0 = BTreeMap::new();
        for _ in 0..cnt_0 {
            let mk_0 = r.read_string()?;
            let mv_0 = r.read_string()?;
            if map_0.insert(mk_0.clone(), mv_0).is_some() {
                return Err(BinaryError::DuplicateMapKey(mk_0));
            }
        }
        let fields = map_0;
        let trace = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(LogPayload {
            level,
            msg,
            fields,
            trace,
        })
    }
}

/// Generic acknowledgement payload.
#[derive(Debug, Clone, PartialEq)]
pub struct OkReply {
    pub ok: bool,
}

impl BinaryEncode for OkReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_bool(*&self.ok);
    }
}

impl BinaryDecode for OkReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let ok = r.read_bool()?;
        Ok(OkReply { ok })
    }
}

/// Parameters for host->plugin plugin.mount.
#[derive(Debug, Clone, PartialEq)]
pub struct PluginMountParams {
    pub protocol_version: u32,
    pub log_level: LogLevel,
    pub config: Option<BTreeMap<String, BinaryValue>>,
    pub snapshot: Option<Vec<u8>>,
    pub host_context: Option<BTreeMap<String, BinaryValue>>,
}

impl BinaryEncode for PluginMountParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32(*&self.protocol_version);
        (&self.log_level).encode_to(w);
        match &self.config {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32((opt_0).len() as u32);
                for (mk_1, mv_1) in opt_0 {
                    w.write_str(mk_1);
                    (mv_1).encode_to(w);
                }
            }
            None => w.write_u8(0),
        }
        match &self.snapshot {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_bytes(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.host_context {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32((opt_0).len() as u32);
                for (mk_1, mv_1) in opt_0 {
                    w.write_str(mk_1);
                    (mv_1).encode_to(w);
                }
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for PluginMountParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let protocol_version = r.read_u32()?;
        let log_level = LogLevel::decode_from(r)?;
        let config = if r.read_option_present()? {
            let cnt_1 = r.read_count(4)?;
            let mut map_1 = BTreeMap::new();
            for _ in 0..cnt_1 {
                let mk_1 = r.read_string()?;
                let mv_1 = BinaryValue::decode_from(r)?;
                if map_1.insert(mk_1.clone(), mv_1).is_some() {
                    return Err(BinaryError::DuplicateMapKey(mk_1));
                }
            }
            let opt_0 = map_1;
            Some(opt_0)
        } else {
            None
        };
        let snapshot = if r.read_option_present()? {
            let opt_0 = r.read_bytes()?;
            Some(opt_0)
        } else {
            None
        };
        let host_context = if r.read_option_present()? {
            let cnt_1 = r.read_count(4)?;
            let mut map_1 = BTreeMap::new();
            for _ in 0..cnt_1 {
                let mk_1 = r.read_string()?;
                let mv_1 = BinaryValue::decode_from(r)?;
                if map_1.insert(mk_1.clone(), mv_1).is_some() {
                    return Err(BinaryError::DuplicateMapKey(mk_1));
                }
            }
            let opt_0 = map_1;
            Some(opt_0)
        } else {
            None
        };
        Ok(PluginMountParams {
            protocol_version,
            log_level,
            config,
            snapshot,
            host_context,
        })
    }
}

/// Reply value for host->plugin plugin.mount.
#[derive(Debug, Clone, PartialEq)]
pub struct PluginMountReply {
    pub ok: bool,
    pub protocol_version: u32,
    pub plugin_id: String,
}

impl BinaryEncode for PluginMountReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_bool(*&self.ok);
        w.write_u32(*&self.protocol_version);
        w.write_str(&self.plugin_id);
    }
}

impl BinaryDecode for PluginMountReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let ok = r.read_bool()?;
        let protocol_version = r.read_u32()?;
        let plugin_id = r.read_string()?;
        Ok(PluginMountReply {
            ok,
            protocol_version,
            plugin_id,
        })
    }
}

/// Empty parameters for host->plugin ping.
#[derive(Debug, Clone, PartialEq)]
pub struct PingParams {}

impl BinaryEncode for PingParams {
    fn encode_to(&self, _w: &mut BinaryWriter) {}
}

impl BinaryDecode for PingParams {
    fn decode_from(_r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        Ok(PingParams {})
    }
}

/// Reply value for host->plugin ping.
#[derive(Debug, Clone, PartialEq)]
pub struct PingReply {
    pub ok: bool,
}

impl BinaryEncode for PingReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_bool(*&self.ok);
    }
}

impl BinaryDecode for PingReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let ok = r.read_bool()?;
        Ok(PingReply { ok })
    }
}

/// Parameters for host->plugin items.query (unifying evaluate and live search).
#[derive(Debug, Clone, PartialEq)]
pub struct ItemsQueryParams {
    pub source: Option<String>,
    pub query: String,
    /// True when the user explicitly scoped to this source (@type or bound !bang); false on bare open or speculative preload.
    pub scoped: Option<bool>,
}

impl BinaryEncode for ItemsQueryParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.source {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        w.write_str(&self.query);
        match &self.scoped {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_bool(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for ItemsQueryParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let source = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let query = r.read_string()?;
        let scoped = if r.read_option_present()? {
            let opt_0 = r.read_bool()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(ItemsQueryParams {
            source,
            query,
            scoped,
        })
    }
}

/// Reply value for host->plugin items.query.
#[derive(Debug, Clone, PartialEq)]
pub struct ItemsQueryReply {
    pub items: Vec<Item>,
}

impl BinaryEncode for ItemsQueryReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.items).len() as u32);
        for elem_0 in &self.items {
            (elem_0).encode_to(w);
        }
    }
}

impl BinaryDecode for ItemsQueryReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = Item::decode_from(r)?;
            vec_0.push(item_0);
        }
        let items = vec_0;
        Ok(ItemsQueryReply { items })
    }
}

/// Parameters for host->plugin hints.collect.
#[derive(Debug, Clone, PartialEq)]
pub struct HintsCollectParams {
    pub bundle_id: String,
    pub pid: i32,
    pub front_window_frame: Rect,
    pub display_scale: Option<f64>,
}

impl BinaryEncode for HintsCollectParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.bundle_id);
        w.write_i32(*&self.pid);
        (&self.front_window_frame).encode_to(w);
        match &self.display_scale {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_f64(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HintsCollectParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let bundle_id = r.read_string()?;
        let pid = r.read_i32()?;
        let front_window_frame = Rect::decode_from(r)?;
        let display_scale = if r.read_option_present()? {
            let opt_0 = r.read_f64()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HintsCollectParams {
            bundle_id,
            pid,
            front_window_frame,
            display_scale,
        })
    }
}

/// Reply value for host->plugin hints.collect.
#[derive(Debug, Clone, PartialEq)]
pub struct HintsCollectReply {
    pub targets: Vec<HintTarget>,
    pub context_pid: Option<i32>,
}

impl BinaryEncode for HintsCollectReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.targets).len() as u32);
        for elem_0 in &self.targets {
            (elem_0).encode_to(w);
        }
        match &self.context_pid {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HintsCollectReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = HintTarget::decode_from(r)?;
            vec_0.push(item_0);
        }
        let targets = vec_0;
        let context_pid = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HintsCollectReply {
            targets,
            context_pid,
        })
    }
}

/// Parameters for host->plugin hints.text_grid.
#[derive(Debug, Clone, PartialEq)]
pub struct HintsTextGridParams {
    pub bundle_id: String,
    pub pid: i32,
    pub front_window_frame: Rect,
    pub display_scale: Option<f64>,
}

impl BinaryEncode for HintsTextGridParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.bundle_id);
        w.write_i32(*&self.pid);
        (&self.front_window_frame).encode_to(w);
        match &self.display_scale {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_f64(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HintsTextGridParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let bundle_id = r.read_string()?;
        let pid = r.read_i32()?;
        let front_window_frame = Rect::decode_from(r)?;
        let display_scale = if r.read_option_present()? {
            let opt_0 = r.read_f64()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HintsTextGridParams {
            bundle_id,
            pid,
            front_window_frame,
            display_scale,
        })
    }
}

/// Reply value for host->plugin hints.text_grid.
#[derive(Debug, Clone, PartialEq)]
pub struct HintsTextGridReply {
    pub columns: u32,
    pub rows: u32,
    pub lines: Vec<TextGridLine>,
    pub cell: Option<TextGridCell>,
}

impl BinaryEncode for HintsTextGridReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32(*&self.columns);
        w.write_u32(*&self.rows);
        w.write_u32((&self.lines).len() as u32);
        for elem_0 in &self.lines {
            (elem_0).encode_to(w);
        }
        match &self.cell {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HintsTextGridReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let columns = r.read_u32()?;
        let rows = r.read_u32()?;
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = TextGridLine::decode_from(r)?;
            vec_0.push(item_0);
        }
        let lines = vec_0;
        let cell = if r.read_option_present()? {
            let opt_0 = TextGridCell::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HintsTextGridReply {
            columns,
            rows,
            lines,
            cell,
        })
    }
}

/// Parameters for host->plugin hints.validate.
#[derive(Debug, Clone, PartialEq)]
pub struct HintsValidateParams {
    pub bundle_id: String,
    pub pid: i32,
    pub front_window_frame: Rect,
    pub target_id: String,
    pub display_scale: Option<f64>,
}

impl BinaryEncode for HintsValidateParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.bundle_id);
        w.write_i32(*&self.pid);
        (&self.front_window_frame).encode_to(w);
        w.write_str(&self.target_id);
        match &self.display_scale {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_f64(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HintsValidateParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let bundle_id = r.read_string()?;
        let pid = r.read_i32()?;
        let front_window_frame = Rect::decode_from(r)?;
        let target_id = r.read_string()?;
        let display_scale = if r.read_option_present()? {
            let opt_0 = r.read_f64()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HintsValidateParams {
            bundle_id,
            pid,
            front_window_frame,
            target_id,
            display_scale,
        })
    }
}

/// Reply value for host->plugin hints.validate.
#[derive(Debug, Clone, PartialEq)]
pub struct HintsValidateReply {
    pub valid: bool,
    pub frame: Option<Rect>,
}

impl BinaryEncode for HintsValidateReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_bool(*&self.valid);
        match &self.frame {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HintsValidateReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let valid = r.read_bool()?;
        let frame = if r.read_option_present()? {
            let opt_0 = Rect::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HintsValidateReply { valid, frame })
    }
}

/// Parameters for host->plugin perform.
#[derive(Debug, Clone, PartialEq)]
pub enum PerformParams {
    Resolve {
        item: Item,
        confirmed: Option<bool>,
        variant: Option<SubmitVariant>,
        target_pid: Option<i32>,
    },
    Command {
        command: String,
        subcommand: String,
        args: Vec<String>,
        context: Option<PerformContext>,
        count: Option<u32>,
        confirmed: Option<bool>,
        variant: Option<SubmitVariant>,
        target_pid: Option<i32>,
    },
    Navigate {
        url: String,
    },
    RowAction {
        action: String,
        item: Item,
    },
}

impl BinaryEncode for PerformParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Resolve {
                item,
                confirmed,
                variant,
                target_pid,
            } => {
                w.write_u8(0);
                (item).encode_to(w);
                match confirmed {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_bool(*opt_0);
                    }
                    None => w.write_u8(0),
                }
                match variant {
                    Some(opt_0) => {
                        w.write_u8(1);
                        (opt_0).encode_to(w);
                    }
                    None => w.write_u8(0),
                }
                match target_pid {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_i32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::Command {
                command,
                subcommand,
                args,
                context,
                count,
                confirmed,
                variant,
                target_pid,
            } => {
                w.write_u8(1);
                w.write_str(command);
                w.write_str(subcommand);
                w.write_u32((args).len() as u32);
                for elem_0 in args {
                    w.write_str(elem_0);
                }
                match context {
                    Some(opt_0) => {
                        w.write_u8(1);
                        (opt_0).encode_to(w);
                    }
                    None => w.write_u8(0),
                }
                match count {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
                match confirmed {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_bool(*opt_0);
                    }
                    None => w.write_u8(0),
                }
                match variant {
                    Some(opt_0) => {
                        w.write_u8(1);
                        (opt_0).encode_to(w);
                    }
                    None => w.write_u8(0),
                }
                match target_pid {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_i32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::Navigate { url } => {
                w.write_u8(2);
                w.write_str(url);
            }
            Self::RowAction { action, item } => {
                w.write_u8(3);
                w.write_str(action);
                (item).encode_to(w);
            }
        }
    }
}

impl BinaryDecode for PerformParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let item = Item::decode_from(r)?;
                let confirmed = if r.read_option_present()? {
                    let opt_0 = r.read_bool()?;
                    Some(opt_0)
                } else {
                    None
                };
                let variant = if r.read_option_present()? {
                    let opt_0 = SubmitVariant::decode_from(r)?;
                    Some(opt_0)
                } else {
                    None
                };
                let target_pid = if r.read_option_present()? {
                    let opt_0 = r.read_i32()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Resolve {
                    item,
                    confirmed,
                    variant,
                    target_pid,
                })
            }
            1 => {
                let command = r.read_string()?;
                let subcommand = r.read_string()?;
                let cnt_0 = r.read_count(1)?;
                let mut vec_0 = Vec::with_capacity(cnt_0);
                for _ in 0..cnt_0 {
                    let item_0 = r.read_string()?;
                    vec_0.push(item_0);
                }
                let args = vec_0;
                let context = if r.read_option_present()? {
                    let opt_0 = PerformContext::decode_from(r)?;
                    Some(opt_0)
                } else {
                    None
                };
                let count = if r.read_option_present()? {
                    let opt_0 = r.read_u32()?;
                    Some(opt_0)
                } else {
                    None
                };
                let confirmed = if r.read_option_present()? {
                    let opt_0 = r.read_bool()?;
                    Some(opt_0)
                } else {
                    None
                };
                let variant = if r.read_option_present()? {
                    let opt_0 = SubmitVariant::decode_from(r)?;
                    Some(opt_0)
                } else {
                    None
                };
                let target_pid = if r.read_option_present()? {
                    let opt_0 = r.read_i32()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Command {
                    command,
                    subcommand,
                    args,
                    context,
                    count,
                    confirmed,
                    variant,
                    target_pid,
                })
            }
            2 => {
                let url = r.read_string()?;
                Ok(Self::Navigate { url })
            }
            3 => {
                let action = r.read_string()?;
                let item = Item::decode_from(r)?;
                Ok(Self::RowAction { action, item })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Successful reply value for host->plugin perform.
#[derive(Debug, Clone, PartialEq)]
pub struct PerformReply {
    pub target_pid: Option<i32>,
    pub navigation_url: Option<String>,
    pub message: Option<String>,
    pub alert: Option<Alert>,
}

impl BinaryEncode for PerformReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.target_pid {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.navigation_url {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.message {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.alert {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for PerformReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let target_pid = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        let navigation_url = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let message = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let alert = if r.read_option_present()? {
            let opt_0 = Alert::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        Ok(PerformReply {
            target_pid,
            navigation_url,
            message,
            alert,
        })
    }
}

/// Empty parameters for host->plugin plugin.snapshot.
#[derive(Debug, Clone, PartialEq)]
pub struct PluginSnapshotParams {}

impl BinaryEncode for PluginSnapshotParams {
    fn encode_to(&self, _w: &mut BinaryWriter) {}
}

impl BinaryDecode for PluginSnapshotParams {
    fn decode_from(_r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        Ok(PluginSnapshotParams {})
    }
}

/// Bounded opaque state exported before blue-green reload.
#[derive(Debug, Clone, PartialEq)]
pub struct PluginSnapshotReply {
    pub state: Option<Vec<u8>>,
}

impl BinaryEncode for PluginSnapshotReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.state {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_bytes(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for PluginSnapshotReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let state = if r.read_option_present()? {
            let opt_0 = r.read_bytes()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(PluginSnapshotReply { state })
    }
}

/// One check entry returned by doctor.check.
#[derive(Debug, Clone, PartialEq)]
pub struct DoctorCheckEntry {
    pub name: String,
    pub status: DoctorStatus,
    pub detail: Option<String>,
}

impl BinaryEncode for DoctorCheckEntry {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.name);
        (&self.status).encode_to(w);
        match &self.detail {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for DoctorCheckEntry {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let name = r.read_string()?;
        let status = DoctorStatus::decode_from(r)?;
        let detail = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(DoctorCheckEntry {
            name,
            status,
            detail,
        })
    }
}

/// Empty parameters for host->plugin doctor.check.
#[derive(Debug, Clone, PartialEq)]
pub struct DoctorCheckParams {}

impl BinaryEncode for DoctorCheckParams {
    fn encode_to(&self, _w: &mut BinaryWriter) {}
}

impl BinaryDecode for DoctorCheckParams {
    fn decode_from(_r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        Ok(DoctorCheckParams {})
    }
}

/// Diagnostic summary returned by doctor.check.
#[derive(Debug, Clone, PartialEq)]
pub struct DoctorCheckReply {
    pub status: DoctorStatus,
    pub checks: Vec<DoctorCheckEntry>,
}

impl BinaryEncode for DoctorCheckReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        (&self.status).encode_to(w);
        w.write_u32((&self.checks).len() as u32);
        for elem_0 in &self.checks {
            (elem_0).encode_to(w);
        }
    }
}

impl BinaryDecode for DoctorCheckReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let status = DoctorStatus::decode_from(r)?;
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = DoctorCheckEntry::decode_from(r)?;
            vec_0.push(item_0);
        }
        let checks = vec_0;
        Ok(DoctorCheckReply { status, checks })
    }
}

/// Security and deadline envelope propagated on host-mediated service.call RPCs.
#[derive(Debug, Clone, PartialEq)]
pub struct ServiceCallContext {
    pub origin: String,
    pub call_chain: Vec<String>,
    pub depth: u32,
    pub deadline_ns: u64,
    pub confirmed_token: Option<String>,
    pub taint: Vec<String>,
}

impl BinaryEncode for ServiceCallContext {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.origin);
        w.write_u32((&self.call_chain).len() as u32);
        for elem_0 in &self.call_chain {
            w.write_str(elem_0);
        }
        w.write_u32(*&self.depth);
        w.write_u64(*&self.deadline_ns);
        match &self.confirmed_token {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        w.write_u32((&self.taint).len() as u32);
        for elem_0 in &self.taint {
            w.write_str(elem_0);
        }
    }
}

impl BinaryDecode for ServiceCallContext {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let origin = r.read_string()?;
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_string()?;
            vec_0.push(item_0);
        }
        let call_chain = vec_0;
        let depth = r.read_u32()?;
        let deadline_ns = r.read_u64()?;
        let confirmed_token = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_string()?;
            vec_0.push(item_0);
        }
        let taint = vec_0;
        Ok(ServiceCallContext {
            origin,
            call_chain,
            depth,
            deadline_ns,
            confirmed_token,
            taint,
        })
    }
}

/// Parameters for host->plugin service.call.
#[derive(Debug, Clone, PartialEq)]
pub struct ServiceCallParams {
    pub service: String,
    pub method: String,
    pub payload: Vec<u8>,
    pub context: ServiceCallContext,
}

impl BinaryEncode for ServiceCallParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.service);
        w.write_str(&self.method);
        w.write_bytes(&self.payload);
        (&self.context).encode_to(w);
    }
}

impl BinaryDecode for ServiceCallParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let service = r.read_string()?;
        let method = r.read_string()?;
        let payload = r.read_bytes()?;
        let context = ServiceCallContext::decode_from(r)?;
        Ok(ServiceCallParams {
            service,
            method,
            payload,
            context,
        })
    }
}

/// Opaque binary reply for service.call and host.service_call.
#[derive(Debug, Clone, PartialEq)]
pub struct ServiceCallReply {
    pub payload: Vec<u8>,
}

impl BinaryEncode for ServiceCallReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_bytes(&self.payload);
    }
}

impl BinaryDecode for ServiceCallReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let payload = r.read_bytes()?;
        Ok(ServiceCallReply { payload })
    }
}

/// Parameters for plugin->host host.service_call.
#[derive(Debug, Clone, PartialEq)]
pub struct HostServiceCallParams {
    pub service: String,
    pub method: String,
    pub payload: Vec<u8>,
    pub timeout_ms: Option<u32>,
}

impl BinaryEncode for HostServiceCallParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.service);
        w.write_str(&self.method);
        w.write_bytes(&self.payload);
        match &self.timeout_ms {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostServiceCallParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let service = r.read_string()?;
        let method = r.read_string()?;
        let payload = r.read_bytes()?;
        let timeout_ms = if r.read_option_present()? {
            let opt_0 = r.read_u32()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostServiceCallParams {
            service,
            method,
            payload,
            timeout_ms,
        })
    }
}

/// Parameters for plugin->host host.emit.
#[derive(Debug, Clone, PartialEq)]
pub struct HostEmitParams {
    pub event: String,
    pub payload: BinaryValue,
}

impl BinaryEncode for HostEmitParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.event);
        (&self.payload).encode_to(w);
    }
}

impl BinaryDecode for HostEmitParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let event = r.read_string()?;
        let payload = BinaryValue::decode_from(r)?;
        Ok(HostEmitParams { event, payload })
    }
}

/// Parameters for plugin->host host.status_read.
#[derive(Debug, Clone, PartialEq)]
pub struct HostStatusReadParams {
    pub key: String,
}

impl BinaryEncode for HostStatusReadParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.key);
    }
}

impl BinaryDecode for HostStatusReadParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let key = r.read_string()?;
        Ok(HostStatusReadParams { key })
    }
}

/// Reply value for plugin->host host.status_read.
#[derive(Debug, Clone, PartialEq)]
pub struct HostStatusReadReply {
    pub value: Option<StatusValue>,
}

impl BinaryEncode for HostStatusReadReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.value {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostStatusReadReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let value = if r.read_option_present()? {
            let opt_0 = StatusValue::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostStatusReadReply { value })
    }
}

/// Parameters for plugin->host host.open (exactly one of url or bundle_id).
#[derive(Debug, Clone, PartialEq)]
pub struct HostOpenParams {
    pub url: Option<String>,
    pub bundle_id: Option<String>,
    pub if_handled: Option<bool>,
}

impl BinaryEncode for HostOpenParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.url {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.bundle_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.if_handled {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_bool(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostOpenParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let url = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let bundle_id = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let if_handled = if r.read_option_present()? {
            let opt_0 = r.read_bool()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostOpenParams {
            url,
            bundle_id,
            if_handled,
        })
    }
}

/// Reply value for plugin->host host.open.
#[derive(Debug, Clone, PartialEq)]
pub struct HostOpenReply {
    pub opened: bool,
    pub bundle_id: Option<String>,
}

impl BinaryEncode for HostOpenReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_bool(*&self.opened);
        match &self.bundle_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostOpenReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let opened = r.read_bool()?;
        let bundle_id = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostOpenReply { opened, bundle_id })
    }
}

/// Parameters for plugin->host host.fetch.
#[derive(Debug, Clone, PartialEq)]
pub struct HostFetchParams {
    pub url: String,
    pub timeout_ms: Option<u32>,
    pub max_bytes: Option<u32>,
    pub method: Option<String>,
    pub body: Option<Vec<u8>>,
    pub content_type: Option<String>,
}

impl BinaryEncode for HostFetchParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.url);
        match &self.timeout_ms {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.max_bytes {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.method {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.body {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_bytes(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.content_type {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostFetchParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let url = r.read_string()?;
        let timeout_ms = if r.read_option_present()? {
            let opt_0 = r.read_u32()?;
            Some(opt_0)
        } else {
            None
        };
        let max_bytes = if r.read_option_present()? {
            let opt_0 = r.read_u32()?;
            Some(opt_0)
        } else {
            None
        };
        let method = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let body = if r.read_option_present()? {
            let opt_0 = r.read_bytes()?;
            Some(opt_0)
        } else {
            None
        };
        let content_type = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostFetchParams {
            url,
            timeout_ms,
            max_bytes,
            method,
            body,
            content_type,
        })
    }
}

/// Reply value for plugin->host host.fetch.
#[derive(Debug, Clone, PartialEq)]
pub struct HostFetchReply {
    pub status: u16,
    pub body: Vec<u8>,
    pub content_type: Option<String>,
}

impl BinaryEncode for HostFetchReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u16(*&self.status);
        w.write_bytes(&self.body);
        match &self.content_type {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostFetchReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let status = r.read_u16()?;
        let body = r.read_bytes()?;
        let content_type = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostFetchReply {
            status,
            body,
            content_type,
        })
    }
}

/// Parameters for plugin->host host.app.
#[derive(Debug, Clone, PartialEq)]
pub enum HostAppParams {
    Activate {
        pid: i32,
        all_windows: Option<bool>,
        restore_minimized: Option<bool>,
    },
    Focused,
    PostKeys {
        pid: i32,
        keys: Vec<KeyChord>,
        interval_ms: Option<u32>,
    },
    Running {
        bundle_ids: Vec<String>,
    },
    Installed {
        bundle_ids: Vec<String>,
    },
    Launch {
        bundle_id: String,
    },
    RunningAll,
    Hide {
        pid: i32,
    },
    Unhide {
        pid: i32,
        all_windows: Option<bool>,
    },
    LaunchQuery {
        query: String,
    },
}

impl BinaryEncode for HostAppParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Activate {
                pid,
                all_windows,
                restore_minimized,
            } => {
                w.write_u8(0);
                w.write_i32(*pid);
                match all_windows {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_bool(*opt_0);
                    }
                    None => w.write_u8(0),
                }
                match restore_minimized {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_bool(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::Focused => w.write_u8(1),
            Self::PostKeys {
                pid,
                keys,
                interval_ms,
            } => {
                w.write_u8(2);
                w.write_i32(*pid);
                w.write_u32((keys).len() as u32);
                for elem_0 in keys {
                    (elem_0).encode_to(w);
                }
                match interval_ms {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::Running { bundle_ids } => {
                w.write_u8(3);
                w.write_u32((bundle_ids).len() as u32);
                for elem_0 in bundle_ids {
                    w.write_str(elem_0);
                }
            }
            Self::Installed { bundle_ids } => {
                w.write_u8(4);
                w.write_u32((bundle_ids).len() as u32);
                for elem_0 in bundle_ids {
                    w.write_str(elem_0);
                }
            }
            Self::Launch { bundle_id } => {
                w.write_u8(5);
                w.write_str(bundle_id);
            }
            Self::RunningAll => w.write_u8(6),
            Self::Hide { pid } => {
                w.write_u8(7);
                w.write_i32(*pid);
            }
            Self::Unhide { pid, all_windows } => {
                w.write_u8(8);
                w.write_i32(*pid);
                match all_windows {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_bool(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::LaunchQuery { query } => {
                w.write_u8(9);
                w.write_str(query);
            }
        }
    }
}

impl BinaryDecode for HostAppParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let pid = r.read_i32()?;
                let all_windows = if r.read_option_present()? {
                    let opt_0 = r.read_bool()?;
                    Some(opt_0)
                } else {
                    None
                };
                let restore_minimized = if r.read_option_present()? {
                    let opt_0 = r.read_bool()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Activate {
                    pid,
                    all_windows,
                    restore_minimized,
                })
            }
            1 => Ok(Self::Focused),
            2 => {
                let pid = r.read_i32()?;
                let cnt_0 = r.read_count(1)?;
                let mut vec_0 = Vec::with_capacity(cnt_0);
                for _ in 0..cnt_0 {
                    let item_0 = KeyChord::decode_from(r)?;
                    vec_0.push(item_0);
                }
                let keys = vec_0;
                let interval_ms = if r.read_option_present()? {
                    let opt_0 = r.read_u32()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::PostKeys {
                    pid,
                    keys,
                    interval_ms,
                })
            }
            3 => {
                let cnt_0 = r.read_count(1)?;
                let mut vec_0 = Vec::with_capacity(cnt_0);
                for _ in 0..cnt_0 {
                    let item_0 = r.read_string()?;
                    vec_0.push(item_0);
                }
                let bundle_ids = vec_0;
                Ok(Self::Running { bundle_ids })
            }
            4 => {
                let cnt_0 = r.read_count(1)?;
                let mut vec_0 = Vec::with_capacity(cnt_0);
                for _ in 0..cnt_0 {
                    let item_0 = r.read_string()?;
                    vec_0.push(item_0);
                }
                let bundle_ids = vec_0;
                Ok(Self::Installed { bundle_ids })
            }
            5 => {
                let bundle_id = r.read_string()?;
                Ok(Self::Launch { bundle_id })
            }
            6 => Ok(Self::RunningAll),
            7 => {
                let pid = r.read_i32()?;
                Ok(Self::Hide { pid })
            }
            8 => {
                let pid = r.read_i32()?;
                let all_windows = if r.read_option_present()? {
                    let opt_0 = r.read_bool()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Unhide { pid, all_windows })
            }
            9 => {
                let query = r.read_string()?;
                Ok(Self::LaunchQuery { query })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// One running macOS application snapshot returned by host.app op='running_all'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostRunningAppEntry {
    pub pid: i32,
    pub bundle_id: Option<String>,
    pub localized_name: Option<String>,
    pub is_hidden: bool,
}

impl BinaryEncode for HostRunningAppEntry {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_i32(*&self.pid);
        match &self.bundle_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.localized_name {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        w.write_bool(*&self.is_hidden);
    }
}

impl BinaryDecode for HostRunningAppEntry {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let pid = r.read_i32()?;
        let bundle_id = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let localized_name = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let is_hidden = r.read_bool()?;
        Ok(HostRunningAppEntry {
            pid,
            bundle_id,
            localized_name,
            is_hidden,
        })
    }
}

/// Reply value for host.app op='running_all'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostAppRunningAllReply {
    pub flash_pid: i32,
    pub frontmost_pid: Option<i32>,
    pub apps: Vec<HostRunningAppEntry>,
}

impl BinaryEncode for HostAppRunningAllReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_i32(*&self.flash_pid);
        match &self.frontmost_pid {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
        w.write_u32((&self.apps).len() as u32);
        for elem_0 in &self.apps {
            (elem_0).encode_to(w);
        }
    }
}

impl BinaryDecode for HostAppRunningAllReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let flash_pid = r.read_i32()?;
        let frontmost_pid = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = HostRunningAppEntry::decode_from(r)?;
            vec_0.push(item_0);
        }
        let apps = vec_0;
        Ok(HostAppRunningAllReply {
            flash_pid,
            frontmost_pid,
            apps,
        })
    }
}

/// Reply value for host.app op='focused'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostAppFocusedReply {
    pub pid: Option<i32>,
    pub bundle_id: Option<String>,
    pub window_id: Option<u32>,
    pub front_window_frame: Option<Rect>,
}

impl BinaryEncode for HostAppFocusedReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.pid {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.bundle_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.window_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.front_window_frame {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostAppFocusedReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let pid = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        let bundle_id = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let window_id = if r.read_option_present()? {
            let opt_0 = r.read_u32()?;
            Some(opt_0)
        } else {
            None
        };
        let front_window_frame = if r.read_option_present()? {
            let opt_0 = Rect::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostAppFocusedReply {
            pid,
            bundle_id,
            window_id,
            front_window_frame,
        })
    }
}

/// Reply value for host.app op='running' and op='launch'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostAppLookupReply {
    pub pid: Option<i32>,
    pub bundle_id: Option<String>,
    pub active: Option<bool>,
}

impl BinaryEncode for HostAppLookupReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.pid {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.bundle_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.active {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_bool(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostAppLookupReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let pid = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        let bundle_id = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let active = if r.read_option_present()? {
            let opt_0 = r.read_bool()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostAppLookupReply {
            pid,
            bundle_id,
            active,
        })
    }
}

/// Reply value for host.app op='installed'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostAppInstalledReply {
    pub bundle_id: Option<String>,
    pub path: Option<String>,
}

impl BinaryEncode for HostAppInstalledReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.bundle_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.path {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostAppInstalledReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let bundle_id = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let path = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostAppInstalledReply { bundle_id, path })
    }
}

/// Parameters for plugin->host host.input.
#[derive(Debug, Clone, PartialEq)]
pub enum HostInputParams {
    BorrowPasteAndSubmit {
        pid: i32,
        bundle_id: String,
        text: String,
        new_chat_menu_titles: Option<Vec<String>>,
        submit: bool,
        enter_insert: Option<bool>,
    },
}

impl BinaryEncode for HostInputParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::BorrowPasteAndSubmit {
                pid,
                bundle_id,
                text,
                new_chat_menu_titles,
                submit,
                enter_insert,
            } => {
                w.write_u8(0);
                w.write_i32(*pid);
                w.write_str(bundle_id);
                w.write_str(text);
                match new_chat_menu_titles {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32((opt_0).len() as u32);
                        for elem_1 in opt_0 {
                            w.write_str(elem_1);
                        }
                    }
                    None => w.write_u8(0),
                }
                w.write_bool(*submit);
                match enter_insert {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_bool(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
        }
    }
}

impl BinaryDecode for HostInputParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let pid = r.read_i32()?;
                let bundle_id = r.read_string()?;
                let text = r.read_string()?;
                let new_chat_menu_titles = if r.read_option_present()? {
                    let cnt_1 = r.read_count(1)?;
                    let mut vec_1 = Vec::with_capacity(cnt_1);
                    for _ in 0..cnt_1 {
                        let item_1 = r.read_string()?;
                        vec_1.push(item_1);
                    }
                    let opt_0 = vec_1;
                    Some(opt_0)
                } else {
                    None
                };
                let submit = r.read_bool()?;
                let enter_insert = if r.read_option_present()? {
                    let opt_0 = r.read_bool()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::BorrowPasteAndSubmit {
                    pid,
                    bundle_id,
                    text,
                    new_chat_menu_titles,
                    submit,
                    enter_insert,
                })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Parameters for plugin->host host.ax.
#[derive(Debug, Clone, PartialEq)]
pub enum HostAxParams {
    Snapshot {
        root: AxSnapshotRoot,
        pid: Option<i32>,
        follow: Option<Vec<String>>,
        collect: Option<Vec<String>>,
        prune_roles: Option<Vec<String>>,
        max_nodes: Option<u32>,
    },
    Perform {
        handle: u64,
        action: Option<String>,
    },
    Set {
        handle: u64,
        attribute: String,
        value: bool,
    },
    SelectChild {
        parent: u64,
        child: u64,
    },
}

impl BinaryEncode for HostAxParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Snapshot {
                root,
                pid,
                follow,
                collect,
                prune_roles,
                max_nodes,
            } => {
                w.write_u8(0);
                (root).encode_to(w);
                match pid {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_i32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
                match follow {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32((opt_0).len() as u32);
                        for elem_1 in opt_0 {
                            w.write_str(elem_1);
                        }
                    }
                    None => w.write_u8(0),
                }
                match collect {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32((opt_0).len() as u32);
                        for elem_1 in opt_0 {
                            w.write_str(elem_1);
                        }
                    }
                    None => w.write_u8(0),
                }
                match prune_roles {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32((opt_0).len() as u32);
                        for elem_1 in opt_0 {
                            w.write_str(elem_1);
                        }
                    }
                    None => w.write_u8(0),
                }
                match max_nodes {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::Perform { handle, action } => {
                w.write_u8(1);
                w.write_u64(*handle);
                match action {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_str(opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::Set {
                handle,
                attribute,
                value,
            } => {
                w.write_u8(2);
                w.write_u64(*handle);
                w.write_str(attribute);
                w.write_bool(*value);
            }
            Self::SelectChild { parent, child } => {
                w.write_u8(3);
                w.write_u64(*parent);
                w.write_u64(*child);
            }
        }
    }
}

impl BinaryDecode for HostAxParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let root = AxSnapshotRoot::decode_from(r)?;
                let pid = if r.read_option_present()? {
                    let opt_0 = r.read_i32()?;
                    Some(opt_0)
                } else {
                    None
                };
                let follow = if r.read_option_present()? {
                    let cnt_1 = r.read_count(1)?;
                    let mut vec_1 = Vec::with_capacity(cnt_1);
                    for _ in 0..cnt_1 {
                        let item_1 = r.read_string()?;
                        vec_1.push(item_1);
                    }
                    let opt_0 = vec_1;
                    Some(opt_0)
                } else {
                    None
                };
                let collect = if r.read_option_present()? {
                    let cnt_1 = r.read_count(1)?;
                    let mut vec_1 = Vec::with_capacity(cnt_1);
                    for _ in 0..cnt_1 {
                        let item_1 = r.read_string()?;
                        vec_1.push(item_1);
                    }
                    let opt_0 = vec_1;
                    Some(opt_0)
                } else {
                    None
                };
                let prune_roles = if r.read_option_present()? {
                    let cnt_1 = r.read_count(1)?;
                    let mut vec_1 = Vec::with_capacity(cnt_1);
                    for _ in 0..cnt_1 {
                        let item_1 = r.read_string()?;
                        vec_1.push(item_1);
                    }
                    let opt_0 = vec_1;
                    Some(opt_0)
                } else {
                    None
                };
                let max_nodes = if r.read_option_present()? {
                    let opt_0 = r.read_u32()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Snapshot {
                    root,
                    pid,
                    follow,
                    collect,
                    prune_roles,
                    max_nodes,
                })
            }
            1 => {
                let handle = r.read_u64()?;
                let action = if r.read_option_present()? {
                    let opt_0 = r.read_string()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Perform { handle, action })
            }
            2 => {
                let handle = r.read_u64()?;
                let attribute = r.read_string()?;
                let value = r.read_bool()?;
                Ok(Self::Set {
                    handle,
                    attribute,
                    value,
                })
            }
            3 => {
                let parent = r.read_u64()?;
                let child = r.read_u64()?;
                Ok(Self::SelectChild { parent, child })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Columnar reply for host.ax op='snapshot'. All column arrays share equal length N; parents[i] is -1 for roots or a parent index in 0..<N.
#[derive(Debug, Clone, PartialEq)]
pub struct AxColumnarSnapshot {
    pub pid: Option<i32>,
    pub handles: Vec<u64>,
    pub roles: Vec<String>,
    pub titles: Vec<Option<String>>,
    pub frames: Vec<Option<Rect>>,
    pub parents: Vec<i32>,
    pub enabled: Vec<Option<bool>>,
    pub extra: Option<BTreeMap<String, Vec<Option<BinaryValue>>>>,
}

impl BinaryEncode for AxColumnarSnapshot {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.pid {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
        w.write_u32((&self.handles).len() as u32);
        for elem_0 in &self.handles {
            w.write_u64(*elem_0);
        }
        w.write_u32((&self.roles).len() as u32);
        for elem_0 in &self.roles {
            w.write_str(elem_0);
        }
        w.write_u32((&self.titles).len() as u32);
        for elem_0 in &self.titles {
            match elem_0 {
                Some(opt_1) => {
                    w.write_u8(1);
                    w.write_str(opt_1);
                }
                None => w.write_u8(0),
            }
        }
        w.write_u32((&self.frames).len() as u32);
        for elem_0 in &self.frames {
            match elem_0 {
                Some(opt_1) => {
                    w.write_u8(1);
                    (opt_1).encode_to(w);
                }
                None => w.write_u8(0),
            }
        }
        w.write_u32((&self.parents).len() as u32);
        for elem_0 in &self.parents {
            w.write_i32(*elem_0);
        }
        w.write_u32((&self.enabled).len() as u32);
        for elem_0 in &self.enabled {
            match elem_0 {
                Some(opt_1) => {
                    w.write_u8(1);
                    w.write_bool(*opt_1);
                }
                None => w.write_u8(0),
            }
        }
        match &self.extra {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32((opt_0).len() as u32);
                for (mk_1, mv_1) in opt_0 {
                    w.write_str(mk_1);
                    w.write_u32((mv_1).len() as u32);
                    for elem_2 in mv_1 {
                        match elem_2 {
                            Some(opt_3) => {
                                w.write_u8(1);
                                (opt_3).encode_to(w);
                            }
                            None => w.write_u8(0),
                        }
                    }
                }
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for AxColumnarSnapshot {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let pid = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_u64()?;
            vec_0.push(item_0);
        }
        let handles = vec_0;
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_string()?;
            vec_0.push(item_0);
        }
        let roles = vec_0;
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = if r.read_option_present()? {
                let opt_1 = r.read_string()?;
                Some(opt_1)
            } else {
                None
            };
            vec_0.push(item_0);
        }
        let titles = vec_0;
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = if r.read_option_present()? {
                let opt_1 = Rect::decode_from(r)?;
                Some(opt_1)
            } else {
                None
            };
            vec_0.push(item_0);
        }
        let frames = vec_0;
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_i32()?;
            vec_0.push(item_0);
        }
        let parents = vec_0;
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = if r.read_option_present()? {
                let opt_1 = r.read_bool()?;
                Some(opt_1)
            } else {
                None
            };
            vec_0.push(item_0);
        }
        let enabled = vec_0;
        let extra = if r.read_option_present()? {
            let cnt_1 = r.read_count(4)?;
            let mut map_1 = BTreeMap::new();
            for _ in 0..cnt_1 {
                let mk_1 = r.read_string()?;
                let cnt_2 = r.read_count(1)?;
                let mut vec_2 = Vec::with_capacity(cnt_2);
                for _ in 0..cnt_2 {
                    let item_2 = if r.read_option_present()? {
                        let opt_3 = BinaryValue::decode_from(r)?;
                        Some(opt_3)
                    } else {
                        None
                    };
                    vec_2.push(item_2);
                }
                let mv_1 = vec_2;
                if map_1.insert(mk_1.clone(), mv_1).is_some() {
                    return Err(BinaryError::DuplicateMapKey(mk_1));
                }
            }
            let opt_0 = map_1;
            Some(opt_0)
        } else {
            None
        };
        Ok(AxColumnarSnapshot {
            pid,
            handles,
            roles,
            titles,
            frames,
            parents,
            enabled,
            extra,
        })
    }
}

/// Parameters for plugin->host host.ae (typed Apple Events operations).
#[derive(Debug, Clone, PartialEq)]
pub enum HostAeParams {
    BrowserTabs {
        bundle_id: String,
        timeout_ms: Option<u32>,
    },
    BrowserSelect {
        bundle_id: String,
        url: Option<String>,
        title: Option<String>,
        window: Option<u32>,
        tab: Option<u32>,
        timeout_ms: Option<u32>,
    },
    BrowserTabIndex {
        bundle_id: String,
        index: u32,
        timeout_ms: Option<u32>,
    },
    BrowserTabMove {
        bundle_id: String,
        forward: bool,
        timeout_ms: Option<u32>,
    },
    ShortcutsList {
        timeout_ms: Option<u32>,
    },
    ShortcutRun {
        name: String,
        timeout_ms: Option<u32>,
    },
    ChatSubmit {
        bundle_id: String,
        timeout_ms: Option<u32>,
    },
    MediaNowPlaying {
        bundle_id: String,
        artist: bool,
        timeout_ms: Option<u32>,
    },
}

impl BinaryEncode for HostAeParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::BrowserTabs {
                bundle_id,
                timeout_ms,
            } => {
                w.write_u8(0);
                w.write_str(bundle_id);
                match timeout_ms {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::BrowserSelect {
                bundle_id,
                url,
                title,
                window,
                tab,
                timeout_ms,
            } => {
                w.write_u8(1);
                w.write_str(bundle_id);
                match url {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_str(opt_0);
                    }
                    None => w.write_u8(0),
                }
                match title {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_str(opt_0);
                    }
                    None => w.write_u8(0),
                }
                match window {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
                match tab {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
                match timeout_ms {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::BrowserTabIndex {
                bundle_id,
                index,
                timeout_ms,
            } => {
                w.write_u8(2);
                w.write_str(bundle_id);
                w.write_u32(*index);
                match timeout_ms {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::BrowserTabMove {
                bundle_id,
                forward,
                timeout_ms,
            } => {
                w.write_u8(3);
                w.write_str(bundle_id);
                w.write_bool(*forward);
                match timeout_ms {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::ShortcutsList { timeout_ms } => {
                w.write_u8(4);
                match timeout_ms {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::ShortcutRun { name, timeout_ms } => {
                w.write_u8(5);
                w.write_str(name);
                match timeout_ms {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::ChatSubmit {
                bundle_id,
                timeout_ms,
            } => {
                w.write_u8(6);
                w.write_str(bundle_id);
                match timeout_ms {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::MediaNowPlaying {
                bundle_id,
                artist,
                timeout_ms,
            } => {
                w.write_u8(7);
                w.write_str(bundle_id);
                w.write_bool(*artist);
                match timeout_ms {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
        }
    }
}

impl BinaryDecode for HostAeParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let bundle_id = r.read_string()?;
                let timeout_ms = if r.read_option_present()? {
                    let opt_0 = r.read_u32()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::BrowserTabs {
                    bundle_id,
                    timeout_ms,
                })
            }
            1 => {
                let bundle_id = r.read_string()?;
                let url = if r.read_option_present()? {
                    let opt_0 = r.read_string()?;
                    Some(opt_0)
                } else {
                    None
                };
                let title = if r.read_option_present()? {
                    let opt_0 = r.read_string()?;
                    Some(opt_0)
                } else {
                    None
                };
                let window = if r.read_option_present()? {
                    let opt_0 = r.read_u32()?;
                    Some(opt_0)
                } else {
                    None
                };
                let tab = if r.read_option_present()? {
                    let opt_0 = r.read_u32()?;
                    Some(opt_0)
                } else {
                    None
                };
                let timeout_ms = if r.read_option_present()? {
                    let opt_0 = r.read_u32()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::BrowserSelect {
                    bundle_id,
                    url,
                    title,
                    window,
                    tab,
                    timeout_ms,
                })
            }
            2 => {
                let bundle_id = r.read_string()?;
                let index = r.read_u32()?;
                let timeout_ms = if r.read_option_present()? {
                    let opt_0 = r.read_u32()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::BrowserTabIndex {
                    bundle_id,
                    index,
                    timeout_ms,
                })
            }
            3 => {
                let bundle_id = r.read_string()?;
                let forward = r.read_bool()?;
                let timeout_ms = if r.read_option_present()? {
                    let opt_0 = r.read_u32()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::BrowserTabMove {
                    bundle_id,
                    forward,
                    timeout_ms,
                })
            }
            4 => {
                let timeout_ms = if r.read_option_present()? {
                    let opt_0 = r.read_u32()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::ShortcutsList { timeout_ms })
            }
            5 => {
                let name = r.read_string()?;
                let timeout_ms = if r.read_option_present()? {
                    let opt_0 = r.read_u32()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::ShortcutRun { name, timeout_ms })
            }
            6 => {
                let bundle_id = r.read_string()?;
                let timeout_ms = if r.read_option_present()? {
                    let opt_0 = r.read_u32()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::ChatSubmit {
                    bundle_id,
                    timeout_ms,
                })
            }
            7 => {
                let bundle_id = r.read_string()?;
                let artist = r.read_bool()?;
                let timeout_ms = if r.read_option_present()? {
                    let opt_0 = r.read_u32()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::MediaNowPlaying {
                    bundle_id,
                    artist,
                    timeout_ms,
                })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Reply value for plugin->host host.ae.
#[derive(Debug, Clone, PartialEq)]
pub struct HostAeReply {
    pub result: String,
}

impl BinaryEncode for HostAeReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.result);
    }
}

impl BinaryDecode for HostAeReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let result = r.read_string()?;
        Ok(HostAeReply { result })
    }
}

/// Parameters for plugin->host host.wifi.
#[derive(Debug, Clone, PartialEq)]
pub struct HostWifiParams {
    pub request_authorization: Option<bool>,
}

impl BinaryEncode for HostWifiParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.request_authorization {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_bool(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostWifiParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let request_authorization = if r.read_option_present()? {
            let opt_0 = r.read_bool()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostWifiParams {
            request_authorization,
        })
    }
}

/// Reply value for plugin->host host.wifi.
#[derive(Debug, Clone, PartialEq)]
pub struct HostWifiReply {
    pub authorized: bool,
    pub ssid: Option<String>,
    pub bssid: Option<String>,
    pub rssi: Option<i32>,
    pub noise: Option<i32>,
    pub channel: Option<i32>,
    pub transmit_rate: Option<f64>,
}

impl BinaryEncode for HostWifiReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_bool(*&self.authorized);
        match &self.ssid {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.bssid {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.rssi {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.noise {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.channel {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.transmit_rate {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_f64(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostWifiReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let authorized = r.read_bool()?;
        let ssid = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let bssid = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let rssi = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        let noise = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        let channel = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        let transmit_rate = if r.read_option_present()? {
            let opt_0 = r.read_f64()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostWifiReply {
            authorized,
            ssid,
            bssid,
            rssi,
            noise,
            channel,
            transmit_rate,
        })
    }
}

/// Parameters for plugin->host host.power.
#[derive(Debug, Clone, PartialEq)]
pub enum HostPowerParams {
    Acquire { seconds: Option<u64> },
    Release { ids: Vec<u32> },
}

impl BinaryEncode for HostPowerParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Acquire { seconds } => {
                w.write_u8(0);
                match seconds {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u64(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::Release { ids } => {
                w.write_u8(1);
                w.write_u32((ids).len() as u32);
                for elem_0 in ids {
                    w.write_u32(*elem_0);
                }
            }
        }
    }
}

impl BinaryDecode for HostPowerParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let seconds = if r.read_option_present()? {
                    let opt_0 = r.read_u64()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Acquire { seconds })
            }
            1 => {
                let cnt_0 = r.read_count(1)?;
                let mut vec_0 = Vec::with_capacity(cnt_0);
                for _ in 0..cnt_0 {
                    let item_0 = r.read_u32()?;
                    vec_0.push(item_0);
                }
                let ids = vec_0;
                Ok(Self::Release { ids })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Reply value for host.power op='acquire'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostPowerAcquireReply {
    pub ids: Vec<u32>,
}

impl BinaryEncode for HostPowerAcquireReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.ids).len() as u32);
        for elem_0 in &self.ids {
            w.write_u32(*elem_0);
        }
    }
}

impl BinaryDecode for HostPowerAcquireReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_u32()?;
            vec_0.push(item_0);
        }
        let ids = vec_0;
        Ok(HostPowerAcquireReply { ids })
    }
}

/// Parameters for plugin->host host.process_table.
#[derive(Debug, Clone, PartialEq)]
pub enum HostProcessTableParams {
    Parents,
    List {
        pids: Option<Vec<i32>>,
        include_names: Option<bool>,
    },
    Tree {
        root: i32,
    },
}

impl BinaryEncode for HostProcessTableParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Parents => w.write_u8(0),
            Self::List {
                pids,
                include_names,
            } => {
                w.write_u8(1);
                match pids {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32((opt_0).len() as u32);
                        for elem_1 in opt_0 {
                            w.write_i32(*elem_1);
                        }
                    }
                    None => w.write_u8(0),
                }
                match include_names {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_bool(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::Tree { root } => {
                w.write_u8(2);
                w.write_i32(*root);
            }
        }
    }
}

impl BinaryDecode for HostProcessTableParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => Ok(Self::Parents),
            1 => {
                let pids = if r.read_option_present()? {
                    let cnt_1 = r.read_count(1)?;
                    let mut vec_1 = Vec::with_capacity(cnt_1);
                    for _ in 0..cnt_1 {
                        let item_1 = r.read_i32()?;
                        vec_1.push(item_1);
                    }
                    let opt_0 = vec_1;
                    Some(opt_0)
                } else {
                    None
                };
                let include_names = if r.read_option_present()? {
                    let opt_0 = r.read_bool()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::List {
                    pids,
                    include_names,
                })
            }
            2 => {
                let root = r.read_i32()?;
                Ok(Self::Tree { root })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Columnar reply for host.process_table op='parents'. pids and ppids share equal length.
#[derive(Debug, Clone, PartialEq)]
pub struct HostProcessParentsReply {
    pub pids: Vec<i32>,
    pub ppids: Vec<i32>,
}

impl BinaryEncode for HostProcessParentsReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.pids).len() as u32);
        for elem_0 in &self.pids {
            w.write_i32(*elem_0);
        }
        w.write_u32((&self.ppids).len() as u32);
        for elem_0 in &self.ppids {
            w.write_i32(*elem_0);
        }
    }
}

impl BinaryDecode for HostProcessParentsReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_i32()?;
            vec_0.push(item_0);
        }
        let pids = vec_0;
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_i32()?;
            vec_0.push(item_0);
        }
        let ppids = vec_0;
        Ok(HostProcessParentsReply { pids, ppids })
    }
}

/// One process record in HostProcessSnapshotReply.
#[derive(Debug, Clone, PartialEq)]
pub struct HostProcessEntry {
    pub pid: i32,
    pub cpu_ns: u64,
    pub resident_bytes: u64,
    pub disk_read_bytes: u64,
    pub disk_write_bytes: u64,
    pub start_abstime: u64,
    pub name: Option<String>,
    pub threads: Option<i32>,
    pub sockets: Option<i32>,
}

impl BinaryEncode for HostProcessEntry {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_i32(*&self.pid);
        w.write_u64(*&self.cpu_ns);
        w.write_u64(*&self.resident_bytes);
        w.write_u64(*&self.disk_read_bytes);
        w.write_u64(*&self.disk_write_bytes);
        w.write_u64(*&self.start_abstime);
        match &self.name {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.threads {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.sockets {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostProcessEntry {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let pid = r.read_i32()?;
        let cpu_ns = r.read_u64()?;
        let resident_bytes = r.read_u64()?;
        let disk_read_bytes = r.read_u64()?;
        let disk_write_bytes = r.read_u64()?;
        let start_abstime = r.read_u64()?;
        let name = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let threads = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        let sockets = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostProcessEntry {
            pid,
            cpu_ns,
            resident_bytes,
            disk_read_bytes,
            disk_write_bytes,
            start_abstime,
            name,
            threads,
            sockets,
        })
    }
}

/// Reply value for host.process_table op='list' or op='tree'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostProcessSnapshotReply {
    pub at_ns: u64,
    pub processes: Vec<HostProcessEntry>,
    pub path: Option<String>,
    pub started_at: Option<i64>,
    pub truncated: bool,
    pub total_memory_bytes: Option<u64>,
    pub bundle_path: Option<String>,
    pub bundle_id: Option<String>,
    pub bundle_version: Option<String>,
}

impl BinaryEncode for HostProcessSnapshotReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u64(*&self.at_ns);
        w.write_u32((&self.processes).len() as u32);
        for elem_0 in &self.processes {
            (elem_0).encode_to(w);
        }
        match &self.path {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.started_at {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i64(*opt_0);
            }
            None => w.write_u8(0),
        }
        w.write_bool(*&self.truncated);
        match &self.total_memory_bytes {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.bundle_path {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.bundle_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.bundle_version {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostProcessSnapshotReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let at_ns = r.read_u64()?;
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = HostProcessEntry::decode_from(r)?;
            vec_0.push(item_0);
        }
        let processes = vec_0;
        let path = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let started_at = if r.read_option_present()? {
            let opt_0 = r.read_i64()?;
            Some(opt_0)
        } else {
            None
        };
        let truncated = r.read_bool()?;
        let total_memory_bytes = if r.read_option_present()? {
            let opt_0 = r.read_u64()?;
            Some(opt_0)
        } else {
            None
        };
        let bundle_path = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let bundle_id = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let bundle_version = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostProcessSnapshotReply {
            at_ns,
            processes,
            path,
            started_at,
            truncated,
            total_memory_bytes,
            bundle_path,
            bundle_id,
            bundle_version,
        })
    }
}

/// Address family for host.hardware op='routes'.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum HardwareRouteFamily {
    Ipv4 = 0,
    Ipv6 = 1,
}

impl BinaryEncode for HardwareRouteFamily {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u8(*self as u8);
    }
}

impl BinaryDecode for HardwareRouteFamily {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => Ok(Self::Ipv4),
            1 => Ok(Self::Ipv6),
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Parameters for plugin->host host.hardware.
#[derive(Debug, Clone, PartialEq)]
pub enum HostHardwareParams {
    Cpu,
    Gpu,
    Memory,
    Storage { include_volumes: Option<bool> },
    Interfaces,
    Routes { family: HardwareRouteFamily },
    Power { include_smart_battery: Option<bool> },
}

impl BinaryEncode for HostHardwareParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Cpu => w.write_u8(0),
            Self::Gpu => w.write_u8(1),
            Self::Memory => w.write_u8(2),
            Self::Storage { include_volumes } => {
                w.write_u8(3);
                match include_volumes {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_bool(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::Interfaces => w.write_u8(4),
            Self::Routes { family } => {
                w.write_u8(5);
                (family).encode_to(w);
            }
            Self::Power {
                include_smart_battery,
            } => {
                w.write_u8(6);
                match include_smart_battery {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_bool(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
        }
    }
}

impl BinaryDecode for HostHardwareParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => Ok(Self::Cpu),
            1 => Ok(Self::Gpu),
            2 => Ok(Self::Memory),
            3 => {
                let include_volumes = if r.read_option_present()? {
                    let opt_0 = r.read_bool()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Storage { include_volumes })
            }
            4 => Ok(Self::Interfaces),
            5 => {
                let family = HardwareRouteFamily::decode_from(r)?;
                Ok(Self::Routes { family })
            }
            6 => {
                let include_smart_battery = if r.read_option_present()? {
                    let opt_0 = r.read_bool()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Power {
                    include_smart_battery,
                })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Reply value for host.hardware op='cpu'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostHardwareCpuReply {
    pub user: u64,
    pub system: u64,
    pub idle: u64,
    pub nice: u64,
    pub load1: f64,
    pub load5: f64,
    pub load15: f64,
}

impl BinaryEncode for HostHardwareCpuReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u64(*&self.user);
        w.write_u64(*&self.system);
        w.write_u64(*&self.idle);
        w.write_u64(*&self.nice);
        w.write_f64(*&self.load1);
        w.write_f64(*&self.load5);
        w.write_f64(*&self.load15);
    }
}

impl BinaryDecode for HostHardwareCpuReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let user = r.read_u64()?;
        let system = r.read_u64()?;
        let idle = r.read_u64()?;
        let nice = r.read_u64()?;
        let load1 = r.read_f64()?;
        let load5 = r.read_f64()?;
        let load15 = r.read_f64()?;
        Ok(HostHardwareCpuReply {
            user,
            system,
            idle,
            nice,
            load1,
            load5,
            load15,
        })
    }
}

/// One GPU accelerator entry in HostHardwareGpuReply.
#[derive(Debug, Clone, PartialEq)]
pub struct HardwareGpu {
    pub name: String,
    pub model: Option<String>,
    pub performance: BTreeMap<String, f64>,
}

impl BinaryEncode for HardwareGpu {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.name);
        match &self.model {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        w.write_u32((&self.performance).len() as u32);
        for (mk_0, mv_0) in &self.performance {
            w.write_str(mk_0);
            w.write_f64(*mv_0);
        }
    }
}

impl BinaryDecode for HardwareGpu {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let name = r.read_string()?;
        let model = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let cnt_0 = r.read_count(4)?;
        let mut map_0 = BTreeMap::new();
        for _ in 0..cnt_0 {
            let mk_0 = r.read_string()?;
            let mv_0 = r.read_f64()?;
            if map_0.insert(mk_0.clone(), mv_0).is_some() {
                return Err(BinaryError::DuplicateMapKey(mk_0));
            }
        }
        let performance = map_0;
        Ok(HardwareGpu {
            name,
            model,
            performance,
        })
    }
}

/// Reply value for host.hardware op='gpu'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostHardwareGpuReply {
    pub accelerators: Vec<HardwareGpu>,
}

impl BinaryEncode for HostHardwareGpuReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.accelerators).len() as u32);
        for elem_0 in &self.accelerators {
            (elem_0).encode_to(w);
        }
    }
}

impl BinaryDecode for HostHardwareGpuReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = HardwareGpu::decode_from(r)?;
            vec_0.push(item_0);
        }
        let accelerators = vec_0;
        Ok(HostHardwareGpuReply { accelerators })
    }
}

/// Reply value for host.hardware op='memory'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostHardwareMemoryReply {
    pub total_bytes: u64,
    pub page_size: u64,
    pub free_pages: u64,
    pub speculative_pages: u64,
    pub wired_pages: u64,
    pub compressor_pages: u64,
    pub swap_total_bytes: u64,
    pub swap_used_bytes: u64,
    pub pressure_level: Option<i32>,
}

impl BinaryEncode for HostHardwareMemoryReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u64(*&self.total_bytes);
        w.write_u64(*&self.page_size);
        w.write_u64(*&self.free_pages);
        w.write_u64(*&self.speculative_pages);
        w.write_u64(*&self.wired_pages);
        w.write_u64(*&self.compressor_pages);
        w.write_u64(*&self.swap_total_bytes);
        w.write_u64(*&self.swap_used_bytes);
        match &self.pressure_level {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostHardwareMemoryReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let total_bytes = r.read_u64()?;
        let page_size = r.read_u64()?;
        let free_pages = r.read_u64()?;
        let speculative_pages = r.read_u64()?;
        let wired_pages = r.read_u64()?;
        let compressor_pages = r.read_u64()?;
        let swap_total_bytes = r.read_u64()?;
        let swap_used_bytes = r.read_u64()?;
        let pressure_level = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostHardwareMemoryReply {
            total_bytes,
            page_size,
            free_pages,
            speculative_pages,
            wired_pages,
            compressor_pages,
            swap_total_bytes,
            swap_used_bytes,
            pressure_level,
        })
    }
}

/// One block-storage driver entry in HostHardwareStorageReply.
#[derive(Debug, Clone, PartialEq)]
pub struct HardwareBlockStorage {
    pub registry_id: u64,
    pub bytes_read: Option<u64>,
    pub bytes_written: Option<u64>,
}

impl BinaryEncode for HardwareBlockStorage {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u64(*&self.registry_id);
        match &self.bytes_read {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.bytes_written {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u64(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HardwareBlockStorage {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let registry_id = r.read_u64()?;
        let bytes_read = if r.read_option_present()? {
            let opt_0 = r.read_u64()?;
            Some(opt_0)
        } else {
            None
        };
        let bytes_written = if r.read_option_present()? {
            let opt_0 = r.read_u64()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HardwareBlockStorage {
            registry_id,
            bytes_read,
            bytes_written,
        })
    }
}

/// One mounted local volume entry in HostHardwareStorageReply.
#[derive(Debug, Clone, PartialEq)]
pub struct HardwareLocalVolume {
    pub mount_point: String,
    pub block_size: u32,
    pub blocks: u64,
    pub blocks_available: u64,
}

impl BinaryEncode for HardwareLocalVolume {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.mount_point);
        w.write_u32(*&self.block_size);
        w.write_u64(*&self.blocks);
        w.write_u64(*&self.blocks_available);
    }
}

impl BinaryDecode for HardwareLocalVolume {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let mount_point = r.read_string()?;
        let block_size = r.read_u32()?;
        let blocks = r.read_u64()?;
        let blocks_available = r.read_u64()?;
        Ok(HardwareLocalVolume {
            mount_point,
            block_size,
            blocks,
            blocks_available,
        })
    }
}

/// Reply value for host.hardware op='storage'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostHardwareStorageReply {
    pub block_drivers: Vec<HardwareBlockStorage>,
    pub volumes: Option<Vec<HardwareLocalVolume>>,
}

impl BinaryEncode for HostHardwareStorageReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.block_drivers).len() as u32);
        for elem_0 in &self.block_drivers {
            (elem_0).encode_to(w);
        }
        match &self.volumes {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32((opt_0).len() as u32);
                for elem_1 in opt_0 {
                    (elem_1).encode_to(w);
                }
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostHardwareStorageReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = HardwareBlockStorage::decode_from(r)?;
            vec_0.push(item_0);
        }
        let block_drivers = vec_0;
        let volumes = if r.read_option_present()? {
            let cnt_1 = r.read_count(1)?;
            let mut vec_1 = Vec::with_capacity(cnt_1);
            for _ in 0..cnt_1 {
                let item_1 = HardwareLocalVolume::decode_from(r)?;
                vec_1.push(item_1);
            }
            let opt_0 = vec_1;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostHardwareStorageReply {
            block_drivers,
            volumes,
        })
    }
}

/// One network interface byte-counter entry in HostHardwareInterfacesReply.
#[derive(Debug, Clone, PartialEq)]
pub struct HardwareInterfaceCounters {
    pub name: String,
    pub received_bytes: u64,
    pub sent_bytes: u64,
}

impl BinaryEncode for HardwareInterfaceCounters {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.name);
        w.write_u64(*&self.received_bytes);
        w.write_u64(*&self.sent_bytes);
    }
}

impl BinaryDecode for HardwareInterfaceCounters {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let name = r.read_string()?;
        let received_bytes = r.read_u64()?;
        let sent_bytes = r.read_u64()?;
        Ok(HardwareInterfaceCounters {
            name,
            received_bytes,
            sent_bytes,
        })
    }
}

/// Reply value for host.hardware op='interfaces'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostHardwareInterfacesReply {
    pub interfaces: Vec<HardwareInterfaceCounters>,
}

impl BinaryEncode for HostHardwareInterfacesReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.interfaces).len() as u32);
        for elem_0 in &self.interfaces {
            (elem_0).encode_to(w);
        }
    }
}

impl BinaryDecode for HostHardwareInterfacesReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = HardwareInterfaceCounters::decode_from(r)?;
            vec_0.push(item_0);
        }
        let interfaces = vec_0;
        Ok(HostHardwareInterfacesReply { interfaces })
    }
}

/// One default route entry in HostHardwareRoutesReply.
#[derive(Debug, Clone, PartialEq)]
pub struct HardwareDefaultRoute {
    pub interface_index: u16,
    pub interface: Option<String>,
}

impl BinaryEncode for HardwareDefaultRoute {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u16(*&self.interface_index);
        match &self.interface {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HardwareDefaultRoute {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let interface_index = r.read_u16()?;
        let interface = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HardwareDefaultRoute {
            interface_index,
            interface,
        })
    }
}

/// Reply value for host.hardware op='routes'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostHardwareRoutesReply {
    pub routes: Vec<HardwareDefaultRoute>,
}

impl BinaryEncode for HostHardwareRoutesReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.routes).len() as u32);
        for elem_0 in &self.routes {
            (elem_0).encode_to(w);
        }
    }
}

impl BinaryDecode for HostHardwareRoutesReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = HardwareDefaultRoute::decode_from(r)?;
            vec_0.push(item_0);
        }
        let routes = vec_0;
        Ok(HostHardwareRoutesReply { routes })
    }
}

/// One IOPowerSources entry in HardwarePowerSources.
#[derive(Debug, Clone, PartialEq)]
pub struct HardwarePowerSource {
    pub state: Option<String>,
    pub current_capacity: Option<i64>,
    pub max_capacity: Option<i64>,
    pub is_charging: Option<bool>,
    pub is_charged: Option<bool>,
    pub is_finishing_charge: Option<bool>,
    pub time_to_empty: Option<i64>,
    pub time_to_full_charge: Option<i64>,
}

impl BinaryEncode for HardwarePowerSource {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.state {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.current_capacity {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.max_capacity {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.is_charging {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_bool(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.is_charged {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_bool(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.is_finishing_charge {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_bool(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.time_to_empty {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.time_to_full_charge {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i64(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HardwarePowerSource {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let state = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let current_capacity = if r.read_option_present()? {
            let opt_0 = r.read_i64()?;
            Some(opt_0)
        } else {
            None
        };
        let max_capacity = if r.read_option_present()? {
            let opt_0 = r.read_i64()?;
            Some(opt_0)
        } else {
            None
        };
        let is_charging = if r.read_option_present()? {
            let opt_0 = r.read_bool()?;
            Some(opt_0)
        } else {
            None
        };
        let is_charged = if r.read_option_present()? {
            let opt_0 = r.read_bool()?;
            Some(opt_0)
        } else {
            None
        };
        let is_finishing_charge = if r.read_option_present()? {
            let opt_0 = r.read_bool()?;
            Some(opt_0)
        } else {
            None
        };
        let time_to_empty = if r.read_option_present()? {
            let opt_0 = r.read_i64()?;
            Some(opt_0)
        } else {
            None
        };
        let time_to_full_charge = if r.read_option_present()? {
            let opt_0 = r.read_i64()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HardwarePowerSource {
            state,
            current_capacity,
            max_capacity,
            is_charging,
            is_charged,
            is_finishing_charge,
            time_to_empty,
            time_to_full_charge,
        })
    }
}

/// Power source snapshot in HostHardwarePowerReply.
#[derive(Debug, Clone, PartialEq)]
pub struct HardwarePowerSources {
    pub providing: Option<String>,
    pub sources: Vec<HardwarePowerSource>,
}

impl BinaryEncode for HardwarePowerSources {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.providing {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        w.write_u32((&self.sources).len() as u32);
        for elem_0 in &self.sources {
            (elem_0).encode_to(w);
        }
    }
}

impl BinaryDecode for HardwarePowerSources {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let providing = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = HardwarePowerSource::decode_from(r)?;
            vec_0.push(item_0);
        }
        let sources = vec_0;
        Ok(HardwarePowerSources { providing, sources })
    }
}

/// AppleSmartBattery properties in HostHardwarePowerReply.
#[derive(Debug, Clone, PartialEq)]
pub struct HardwareSmartBattery {
    pub cycle_count: Option<i64>,
    pub design_capacity: Option<i64>,
    pub raw_max_capacity: Option<i64>,
    pub nominal_charge_capacity: Option<i64>,
    pub temperature: Option<i64>,
    pub adapter_watts: Option<i64>,
    pub health_condition: Option<String>,
}

impl BinaryEncode for HardwareSmartBattery {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.cycle_count {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.design_capacity {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.raw_max_capacity {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.nominal_charge_capacity {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.temperature {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.adapter_watts {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.health_condition {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HardwareSmartBattery {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cycle_count = if r.read_option_present()? {
            let opt_0 = r.read_i64()?;
            Some(opt_0)
        } else {
            None
        };
        let design_capacity = if r.read_option_present()? {
            let opt_0 = r.read_i64()?;
            Some(opt_0)
        } else {
            None
        };
        let raw_max_capacity = if r.read_option_present()? {
            let opt_0 = r.read_i64()?;
            Some(opt_0)
        } else {
            None
        };
        let nominal_charge_capacity = if r.read_option_present()? {
            let opt_0 = r.read_i64()?;
            Some(opt_0)
        } else {
            None
        };
        let temperature = if r.read_option_present()? {
            let opt_0 = r.read_i64()?;
            Some(opt_0)
        } else {
            None
        };
        let adapter_watts = if r.read_option_present()? {
            let opt_0 = r.read_i64()?;
            Some(opt_0)
        } else {
            None
        };
        let health_condition = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HardwareSmartBattery {
            cycle_count,
            design_capacity,
            raw_max_capacity,
            nominal_charge_capacity,
            temperature,
            adapter_watts,
            health_condition,
        })
    }
}

/// Reply value for host.hardware op='power'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostHardwarePowerReply {
    pub sources: HardwarePowerSources,
    pub smart_battery: Option<HardwareSmartBattery>,
}

impl BinaryEncode for HostHardwarePowerReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        (&self.sources).encode_to(w);
        match &self.smart_battery {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostHardwarePowerReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let sources = HardwarePowerSources::decode_from(r)?;
        let smart_battery = if r.read_option_present()? {
            let opt_0 = HardwareSmartBattery::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostHardwarePowerReply {
            sources,
            smart_battery,
        })
    }
}

/// Parameters for plugin->host host.system.
#[derive(Debug, Clone, PartialEq)]
pub struct HostSystemParams {
    pub action: String,
}

impl BinaryEncode for HostSystemParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.action);
    }
}

impl BinaryDecode for HostSystemParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let action = r.read_string()?;
        Ok(HostSystemParams { action })
    }
}

/// Parameters for plugin->host host.audio.
#[derive(Debug, Clone, PartialEq)]
pub enum HostAudioParams {
    StepVolume { ticks: i32 },
    ToggleMute,
    OutputVolume,
    List { direction: String },
    Select { direction: String, uid: String },
}

impl BinaryEncode for HostAudioParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::StepVolume { ticks } => {
                w.write_u8(0);
                w.write_i32(*ticks);
            }
            Self::ToggleMute => w.write_u8(1),
            Self::OutputVolume => w.write_u8(2),
            Self::List { direction } => {
                w.write_u8(3);
                w.write_str(direction);
            }
            Self::Select { direction, uid } => {
                w.write_u8(4);
                w.write_str(direction);
                w.write_str(uid);
            }
        }
    }
}

impl BinaryDecode for HostAudioParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let ticks = r.read_i32()?;
                Ok(Self::StepVolume { ticks })
            }
            1 => Ok(Self::ToggleMute),
            2 => Ok(Self::OutputVolume),
            3 => {
                let direction = r.read_string()?;
                Ok(Self::List { direction })
            }
            4 => {
                let direction = r.read_string()?;
                let uid = r.read_string()?;
                Ok(Self::Select { direction, uid })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Reply value for host.audio volume/mute operations.
#[derive(Debug, Clone, PartialEq)]
pub struct HostAudioVolumeReply {
    pub percent: i32,
    pub muted: bool,
}

impl BinaryEncode for HostAudioVolumeReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_i32(*&self.percent);
        w.write_bool(*&self.muted);
    }
}

impl BinaryDecode for HostAudioVolumeReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let percent = r.read_i32()?;
        let muted = r.read_bool()?;
        Ok(HostAudioVolumeReply { percent, muted })
    }
}

/// One CoreAudio device entry in HostAudioDevicesReply.
#[derive(Debug, Clone, PartialEq)]
pub struct HostAudioDevice {
    pub uid: String,
    pub name: String,
    pub is_default: bool,
}

impl BinaryEncode for HostAudioDevice {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.uid);
        w.write_str(&self.name);
        w.write_bool(*&self.is_default);
    }
}

impl BinaryDecode for HostAudioDevice {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let uid = r.read_string()?;
        let name = r.read_string()?;
        let is_default = r.read_bool()?;
        Ok(HostAudioDevice {
            uid,
            name,
            is_default,
        })
    }
}

/// Reply value for host.audio op='list'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostAudioDevicesReply {
    pub devices: Vec<HostAudioDevice>,
}

impl BinaryEncode for HostAudioDevicesReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.devices).len() as u32);
        for elem_0 in &self.devices {
            (elem_0).encode_to(w);
        }
    }
}

impl BinaryDecode for HostAudioDevicesReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = HostAudioDevice::decode_from(r)?;
            vec_0.push(item_0);
        }
        let devices = vec_0;
        Ok(HostAudioDevicesReply { devices })
    }
}

/// Parameters for plugin->host host.app_items.
#[derive(Debug, Clone, PartialEq)]
pub enum HostAppItemsParams {
    Access { kind: String },
    RequestAccess { kind: String },
    List { kind: String },
    Show { kind: String, id: String },
}

impl BinaryEncode for HostAppItemsParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Access { kind } => {
                w.write_u8(0);
                w.write_str(kind);
            }
            Self::RequestAccess { kind } => {
                w.write_u8(1);
                w.write_str(kind);
            }
            Self::List { kind } => {
                w.write_u8(2);
                w.write_str(kind);
            }
            Self::Show { kind, id } => {
                w.write_u8(3);
                w.write_str(kind);
                w.write_str(id);
            }
        }
    }
}

impl BinaryDecode for HostAppItemsParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let kind = r.read_string()?;
                Ok(Self::Access { kind })
            }
            1 => {
                let kind = r.read_string()?;
                Ok(Self::RequestAccess { kind })
            }
            2 => {
                let kind = r.read_string()?;
                Ok(Self::List { kind })
            }
            3 => {
                let kind = r.read_string()?;
                let id = r.read_string()?;
                Ok(Self::Show { kind, id })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Reply value for host.app_items op='access' or 'request_access'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostAppItemsAccessReply {
    pub access: String,
    pub can_request: bool,
}

impl BinaryEncode for HostAppItemsAccessReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.access);
        w.write_bool(*&self.can_request);
    }
}

impl BinaryDecode for HostAppItemsAccessReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let access = r.read_string()?;
        let can_request = r.read_bool()?;
        Ok(HostAppItemsAccessReply {
            access,
            can_request,
        })
    }
}

/// One Notes, Reminders, or Contacts entry in HostAppItemsListReply.
#[derive(Debug, Clone, PartialEq)]
pub struct HostAppItemRow {
    pub id: String,
    pub title: String,
    pub list: Option<String>,
    pub list_index: Option<i32>,
    pub created_unix: Option<f64>,
    pub search_aliases: String,
}

impl BinaryEncode for HostAppItemRow {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.id);
        w.write_str(&self.title);
        match &self.list {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.list_index {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.created_unix {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_f64(*opt_0);
            }
            None => w.write_u8(0),
        }
        w.write_str(&self.search_aliases);
    }
}

impl BinaryDecode for HostAppItemRow {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let id = r.read_string()?;
        let title = r.read_string()?;
        let list = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let list_index = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        let created_unix = if r.read_option_present()? {
            let opt_0 = r.read_f64()?;
            Some(opt_0)
        } else {
            None
        };
        let search_aliases = r.read_string()?;
        Ok(HostAppItemRow {
            id,
            title,
            list,
            list_index,
            created_unix,
            search_aliases,
        })
    }
}

/// Reply value for host.app_items op='list'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostAppItemsListReply {
    pub access: String,
    pub items: Option<Vec<HostAppItemRow>>,
    pub truncated: Option<bool>,
}

impl BinaryEncode for HostAppItemsListReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.access);
        match &self.items {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32((opt_0).len() as u32);
                for elem_1 in opt_0 {
                    (elem_1).encode_to(w);
                }
            }
            None => w.write_u8(0),
        }
        match &self.truncated {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_bool(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostAppItemsListReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let access = r.read_string()?;
        let items = if r.read_option_present()? {
            let cnt_1 = r.read_count(1)?;
            let mut vec_1 = Vec::with_capacity(cnt_1);
            for _ in 0..cnt_1 {
                let item_1 = HostAppItemRow::decode_from(r)?;
                vec_1.push(item_1);
            }
            let opt_0 = vec_1;
            Some(opt_0)
        } else {
            None
        };
        let truncated = if r.read_option_present()? {
            let opt_0 = r.read_bool()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostAppItemsListReply {
            access,
            items,
            truncated,
        })
    }
}

/// Parameters for plugin->host host.calendar.
#[derive(Debug, Clone, PartialEq)]
pub enum HostCalendarParams {
    Access,
    RequestAccess,
    List {
        from_unix: f64,
        to_unix: f64,
        calendars: Vec<String>,
    },
}

impl BinaryEncode for HostCalendarParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Access => w.write_u8(0),
            Self::RequestAccess => w.write_u8(1),
            Self::List {
                from_unix,
                to_unix,
                calendars,
            } => {
                w.write_u8(2);
                w.write_f64(*from_unix);
                w.write_f64(*to_unix);
                w.write_u32((calendars).len() as u32);
                for elem_0 in calendars {
                    w.write_str(elem_0);
                }
            }
        }
    }
}

impl BinaryDecode for HostCalendarParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => Ok(Self::Access),
            1 => Ok(Self::RequestAccess),
            2 => {
                let from_unix = r.read_f64()?;
                let to_unix = r.read_f64()?;
                let cnt_0 = r.read_count(1)?;
                let mut vec_0 = Vec::with_capacity(cnt_0);
                for _ in 0..cnt_0 {
                    let item_0 = r.read_string()?;
                    vec_0.push(item_0);
                }
                let calendars = vec_0;
                Ok(Self::List {
                    from_unix,
                    to_unix,
                    calendars,
                })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Reply value for host.calendar op='access' or 'request_access'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostCalendarAccessReply {
    pub access: String,
}

impl BinaryEncode for HostCalendarAccessReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.access);
    }
}

impl BinaryDecode for HostCalendarAccessReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let access = r.read_string()?;
        Ok(HostCalendarAccessReply { access })
    }
}

/// One calendar event in HostCalendarListReply (raw notes never cross the wire; only URL runs).
#[derive(Debug, Clone, PartialEq)]
pub struct HostCalendarEventRow {
    pub id: String,
    pub title: String,
    pub start_unix: f64,
    pub end_unix: f64,
    pub is_all_day: bool,
    pub calendar: String,
    pub declined: bool,
    pub canceled: bool,
    pub url: Option<String>,
    pub location: Option<String>,
    pub notes_links: Vec<String>,
}

impl BinaryEncode for HostCalendarEventRow {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.id);
        w.write_str(&self.title);
        w.write_f64(*&self.start_unix);
        w.write_f64(*&self.end_unix);
        w.write_bool(*&self.is_all_day);
        w.write_str(&self.calendar);
        w.write_bool(*&self.declined);
        w.write_bool(*&self.canceled);
        match &self.url {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.location {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        w.write_u32((&self.notes_links).len() as u32);
        for elem_0 in &self.notes_links {
            w.write_str(elem_0);
        }
    }
}

impl BinaryDecode for HostCalendarEventRow {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let id = r.read_string()?;
        let title = r.read_string()?;
        let start_unix = r.read_f64()?;
        let end_unix = r.read_f64()?;
        let is_all_day = r.read_bool()?;
        let calendar = r.read_string()?;
        let declined = r.read_bool()?;
        let canceled = r.read_bool()?;
        let url = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let location = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_string()?;
            vec_0.push(item_0);
        }
        let notes_links = vec_0;
        Ok(HostCalendarEventRow {
            id,
            title,
            start_unix,
            end_unix,
            is_all_day,
            calendar,
            declined,
            canceled,
            url,
            location,
            notes_links,
        })
    }
}

/// Reply value for host.calendar op='list'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostCalendarListReply {
    pub access: String,
    pub events: Option<Vec<HostCalendarEventRow>>,
    pub truncated: Option<bool>,
}

impl BinaryEncode for HostCalendarListReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.access);
        match &self.events {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32((opt_0).len() as u32);
                for elem_1 in opt_0 {
                    (elem_1).encode_to(w);
                }
            }
            None => w.write_u8(0),
        }
        match &self.truncated {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_bool(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostCalendarListReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let access = r.read_string()?;
        let events = if r.read_option_present()? {
            let cnt_1 = r.read_count(1)?;
            let mut vec_1 = Vec::with_capacity(cnt_1);
            for _ in 0..cnt_1 {
                let item_1 = HostCalendarEventRow::decode_from(r)?;
                vec_1.push(item_1);
            }
            let opt_0 = vec_1;
            Some(opt_0)
        } else {
            None
        };
        let truncated = if r.read_option_present()? {
            let opt_0 = r.read_bool()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostCalendarListReply {
            access,
            events,
            truncated,
        })
    }
}

/// One target process for host.process_signal.
#[derive(Debug, Clone, PartialEq)]
pub struct HostProcessSignalTarget {
    pub pid: i32,
    pub expected_start_abstime: Option<u64>,
}

impl BinaryEncode for HostProcessSignalTarget {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_i32(*&self.pid);
        match &self.expected_start_abstime {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u64(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostProcessSignalTarget {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let pid = r.read_i32()?;
        let expected_start_abstime = if r.read_option_present()? {
            let opt_0 = r.read_u64()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostProcessSignalTarget {
            pid,
            expected_start_abstime,
        })
    }
}

/// Parameters for plugin->host host.process_signal.
#[derive(Debug, Clone, PartialEq)]
pub struct HostProcessSignalParams {
    pub signal: String,
    pub targets: Vec<HostProcessSignalTarget>,
}

impl BinaryEncode for HostProcessSignalParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.signal);
        w.write_u32((&self.targets).len() as u32);
        for elem_0 in &self.targets {
            (elem_0).encode_to(w);
        }
    }
}

impl BinaryDecode for HostProcessSignalParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let signal = r.read_string()?;
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = HostProcessSignalTarget::decode_from(r)?;
            vec_0.push(item_0);
        }
        let targets = vec_0;
        Ok(HostProcessSignalParams { signal, targets })
    }
}

/// Per-target outcome in HostProcessSignalReply.
#[derive(Debug, Clone, PartialEq)]
pub struct HostProcessSignalResult {
    pub pid: i32,
    pub ok: bool,
    pub not_found: bool,
    pub error: Option<String>,
}

impl BinaryEncode for HostProcessSignalResult {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_i32(*&self.pid);
        w.write_bool(*&self.ok);
        w.write_bool(*&self.not_found);
        match &self.error {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostProcessSignalResult {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let pid = r.read_i32()?;
        let ok = r.read_bool()?;
        let not_found = r.read_bool()?;
        let error = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostProcessSignalResult {
            pid,
            ok,
            not_found,
            error,
        })
    }
}

/// Reply value for plugin->host host.process_signal.
#[derive(Debug, Clone, PartialEq)]
pub struct HostProcessSignalReply {
    pub results: Vec<HostProcessSignalResult>,
}

impl BinaryEncode for HostProcessSignalReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.results).len() as u32);
        for elem_0 in &self.results {
            (elem_0).encode_to(w);
        }
    }
}

impl BinaryDecode for HostProcessSignalReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = HostProcessSignalResult::decode_from(r)?;
            vec_0.push(item_0);
        }
        let results = vec_0;
        Ok(HostProcessSignalReply { results })
    }
}

/// Parameters for plugin->host host.clipboard.
#[derive(Debug, Clone, PartialEq)]
pub enum HostClipboardParams {
    Write {
        id: String,
        kind: String,
        text: String,
        html: Option<String>,
        files: Option<Vec<String>>,
        mime: Option<String>,
        plain: bool,
        paste: bool,
        target_pid: Option<i32>,
    },
}

impl BinaryEncode for HostClipboardParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Write {
                id,
                kind,
                text,
                html,
                files,
                mime,
                plain,
                paste,
                target_pid,
            } => {
                w.write_u8(0);
                w.write_str(id);
                w.write_str(kind);
                w.write_str(text);
                match html {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_str(opt_0);
                    }
                    None => w.write_u8(0),
                }
                match files {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_u32((opt_0).len() as u32);
                        for elem_1 in opt_0 {
                            w.write_str(elem_1);
                        }
                    }
                    None => w.write_u8(0),
                }
                match mime {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_str(opt_0);
                    }
                    None => w.write_u8(0),
                }
                w.write_bool(*plain);
                w.write_bool(*paste);
                match target_pid {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_i32(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
        }
    }
}

impl BinaryDecode for HostClipboardParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let id = r.read_string()?;
                let kind = r.read_string()?;
                let text = r.read_string()?;
                let html = if r.read_option_present()? {
                    let opt_0 = r.read_string()?;
                    Some(opt_0)
                } else {
                    None
                };
                let files = if r.read_option_present()? {
                    let cnt_1 = r.read_count(1)?;
                    let mut vec_1 = Vec::with_capacity(cnt_1);
                    for _ in 0..cnt_1 {
                        let item_1 = r.read_string()?;
                        vec_1.push(item_1);
                    }
                    let opt_0 = vec_1;
                    Some(opt_0)
                } else {
                    None
                };
                let mime = if r.read_option_present()? {
                    let opt_0 = r.read_string()?;
                    Some(opt_0)
                } else {
                    None
                };
                let plain = r.read_bool()?;
                let paste = r.read_bool()?;
                let target_pid = if r.read_option_present()? {
                    let opt_0 = r.read_i32()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Write {
                    id,
                    kind,
                    text,
                    html,
                    files,
                    mime,
                    plain,
                    paste,
                    target_pid,
                })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// One display layout in global NSScreen coordinates.
#[derive(Debug, Clone, PartialEq)]
pub struct HostWindowScreen {
    pub identity: String,
    pub frame: Rect,
    pub usable_frame: Rect,
    pub is_main: bool,
    pub is_active: bool,
}

impl BinaryEncode for HostWindowScreen {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.identity);
        (&self.frame).encode_to(w);
        (&self.usable_frame).encode_to(w);
        w.write_bool(*&self.is_main);
        w.write_bool(*&self.is_active);
    }
}

impl BinaryDecode for HostWindowScreen {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let identity = r.read_string()?;
        let frame = Rect::decode_from(r)?;
        let usable_frame = Rect::decode_from(r)?;
        let is_main = r.read_bool()?;
        let is_active = r.read_bool()?;
        Ok(HostWindowScreen {
            identity,
            frame,
            usable_frame,
            is_main,
            is_active,
        })
    }
}

/// One host-tracked application window with opaque window_id.
#[derive(Debug, Clone, PartialEq)]
pub struct HostWindowEntry {
    pub window_id: u64,
    pub pid: i32,
    pub bundle_id: Option<String>,
    pub app_name: Option<String>,
    pub title: Option<String>,
    pub window_number: Option<u32>,
    pub frame: Rect,
    pub role: Option<String>,
    pub subrole: Option<String>,
    pub minimized: bool,
    pub on_active_space: bool,
}

impl BinaryEncode for HostWindowEntry {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u64(*&self.window_id);
        w.write_i32(*&self.pid);
        match &self.bundle_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.app_name {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.title {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.window_number {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32(*opt_0);
            }
            None => w.write_u8(0),
        }
        (&self.frame).encode_to(w);
        match &self.role {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.subrole {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        w.write_bool(*&self.minimized);
        w.write_bool(*&self.on_active_space);
    }
}

impl BinaryDecode for HostWindowEntry {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let window_id = r.read_u64()?;
        let pid = r.read_i32()?;
        let bundle_id = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let app_name = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let title = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let window_number = if r.read_option_present()? {
            let opt_0 = r.read_u32()?;
            Some(opt_0)
        } else {
            None
        };
        let frame = Rect::decode_from(r)?;
        let role = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let subrole = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let minimized = r.read_bool()?;
        let on_active_space = r.read_bool()?;
        Ok(HostWindowEntry {
            window_id,
            pid,
            bundle_id,
            app_name,
            title,
            window_number,
            frame,
            role,
            subrole,
            minimized,
            on_active_space,
        })
    }
}

/// One frame apply or park operation inside host.windows op='apply_batch'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostWindowBatchOp {
    pub window_id: u64,
    pub park: bool,
    pub frame: Option<Rect>,
    pub bounds: Option<Rect>,
    pub park_x: Option<f64>,
    pub park_y: Option<f64>,
}

impl BinaryEncode for HostWindowBatchOp {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u64(*&self.window_id);
        w.write_bool(*&self.park);
        match &self.frame {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
        match &self.bounds {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
        match &self.park_x {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_f64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.park_y {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_f64(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostWindowBatchOp {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let window_id = r.read_u64()?;
        let park = r.read_bool()?;
        let frame = if r.read_option_present()? {
            let opt_0 = Rect::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        let bounds = if r.read_option_present()? {
            let opt_0 = Rect::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        let park_x = if r.read_option_present()? {
            let opt_0 = r.read_f64()?;
            Some(opt_0)
        } else {
            None
        };
        let park_y = if r.read_option_present()? {
            let opt_0 = r.read_f64()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostWindowBatchOp {
            window_id,
            park,
            frame,
            bounds,
            park_x,
            park_y,
        })
    }
}

/// One authored [[window_rules]] entry projected to plugins with the windows capability.
#[derive(Debug, Clone, PartialEq)]
pub struct HostWindowRule {
    pub bundle_id: Option<String>,
    pub app: Option<String>,
    pub title_contains: Option<String>,
    pub role: Option<String>,
    pub subrole: Option<String>,
    pub floats: Option<bool>,
    pub workspace: Option<String>,
    pub layout: Option<String>,
    pub move_position: Option<String>,
    pub move_x: Option<f64>,
    pub move_y: Option<f64>,
    pub move_width: Option<f64>,
    pub move_height: Option<f64>,
    pub move_screen: Option<i32>,
}

impl BinaryEncode for HostWindowRule {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.bundle_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.app {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.title_contains {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.role {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.subrole {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.floats {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_bool(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.workspace {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.layout {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.move_position {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.move_x {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_f64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.move_y {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_f64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.move_width {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_f64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.move_height {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_f64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.move_screen {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostWindowRule {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let bundle_id = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let app = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let title_contains = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let role = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let subrole = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let floats = if r.read_option_present()? {
            let opt_0 = r.read_bool()?;
            Some(opt_0)
        } else {
            None
        };
        let workspace = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let layout = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let move_position = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let move_x = if r.read_option_present()? {
            let opt_0 = r.read_f64()?;
            Some(opt_0)
        } else {
            None
        };
        let move_y = if r.read_option_present()? {
            let opt_0 = r.read_f64()?;
            Some(opt_0)
        } else {
            None
        };
        let move_width = if r.read_option_present()? {
            let opt_0 = r.read_f64()?;
            Some(opt_0)
        } else {
            None
        };
        let move_height = if r.read_option_present()? {
            let opt_0 = r.read_f64()?;
            Some(opt_0)
        } else {
            None
        };
        let move_screen = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostWindowRule {
            bundle_id,
            app,
            title_contains,
            role,
            subrole,
            floats,
            workspace,
            layout,
            move_position,
            move_x,
            move_y,
            move_width,
            move_height,
            move_screen,
        })
    }
}

/// Parameters for plugin->host host.windows.
#[derive(Debug, Clone, PartialEq)]
pub enum HostWindowsParams {
    Screens,
    List,
    Focused,
    ApplyBatch {
        ops: Vec<HostWindowBatchOp>,
    },
    Raise {
        window_id: u64,
        switcher: Option<bool>,
    },
    PlaceAppWindow {
        pid: i32,
        frame: Rect,
        screen_identity: String,
    },
    SetManaged {
        active: bool,
        window_ids: Vec<u64>,
    },
    WindowRules,
}

impl BinaryEncode for HostWindowsParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Screens => w.write_u8(0),
            Self::List => w.write_u8(1),
            Self::Focused => w.write_u8(2),
            Self::ApplyBatch { ops } => {
                w.write_u8(3);
                w.write_u32((ops).len() as u32);
                for elem_0 in ops {
                    (elem_0).encode_to(w);
                }
            }
            Self::Raise {
                window_id,
                switcher,
            } => {
                w.write_u8(4);
                w.write_u64(*window_id);
                match switcher {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_bool(*opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::PlaceAppWindow {
                pid,
                frame,
                screen_identity,
            } => {
                w.write_u8(5);
                w.write_i32(*pid);
                (frame).encode_to(w);
                w.write_str(screen_identity);
            }
            Self::SetManaged { active, window_ids } => {
                w.write_u8(6);
                w.write_bool(*active);
                w.write_u32((window_ids).len() as u32);
                for elem_0 in window_ids {
                    w.write_u64(*elem_0);
                }
            }
            Self::WindowRules => w.write_u8(7),
        }
    }
}

impl BinaryDecode for HostWindowsParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => Ok(Self::Screens),
            1 => Ok(Self::List),
            2 => Ok(Self::Focused),
            3 => {
                let cnt_0 = r.read_count(1)?;
                let mut vec_0 = Vec::with_capacity(cnt_0);
                for _ in 0..cnt_0 {
                    let item_0 = HostWindowBatchOp::decode_from(r)?;
                    vec_0.push(item_0);
                }
                let ops = vec_0;
                Ok(Self::ApplyBatch { ops })
            }
            4 => {
                let window_id = r.read_u64()?;
                let switcher = if r.read_option_present()? {
                    let opt_0 = r.read_bool()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Raise {
                    window_id,
                    switcher,
                })
            }
            5 => {
                let pid = r.read_i32()?;
                let frame = Rect::decode_from(r)?;
                let screen_identity = r.read_string()?;
                Ok(Self::PlaceAppWindow {
                    pid,
                    frame,
                    screen_identity,
                })
            }
            6 => {
                let active = r.read_bool()?;
                let cnt_0 = r.read_count(1)?;
                let mut vec_0 = Vec::with_capacity(cnt_0);
                for _ in 0..cnt_0 {
                    let item_0 = r.read_u64()?;
                    vec_0.push(item_0);
                }
                let window_ids = vec_0;
                Ok(Self::SetManaged { active, window_ids })
            }
            7 => Ok(Self::WindowRules),
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Reply value for host.windows op='screens'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostWindowsScreensReply {
    pub screens: Vec<HostWindowScreen>,
}

impl BinaryEncode for HostWindowsScreensReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.screens).len() as u32);
        for elem_0 in &self.screens {
            (elem_0).encode_to(w);
        }
    }
}

impl BinaryDecode for HostWindowsScreensReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = HostWindowScreen::decode_from(r)?;
            vec_0.push(item_0);
        }
        let screens = vec_0;
        Ok(HostWindowsScreensReply { screens })
    }
}

/// Reply value for host.windows op='list'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostWindowsListReply {
    pub windows: Vec<HostWindowEntry>,
    pub focused_window_id: Option<u64>,
}

impl BinaryEncode for HostWindowsListReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.windows).len() as u32);
        for elem_0 in &self.windows {
            (elem_0).encode_to(w);
        }
        match &self.focused_window_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u64(*opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostWindowsListReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = HostWindowEntry::decode_from(r)?;
            vec_0.push(item_0);
        }
        let windows = vec_0;
        let focused_window_id = if r.read_option_present()? {
            let opt_0 = r.read_u64()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostWindowsListReply {
            windows,
            focused_window_id,
        })
    }
}

/// Reply value for host.windows op='focused'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostWindowsFocusedReply {
    pub pid: Option<i32>,
    pub bundle_id: Option<String>,
    pub window_id: Option<u64>,
    pub window_number: Option<u32>,
    pub window_title: Option<String>,
    pub tab_url: Option<String>,
    pub tmux_target: Option<String>,
}

impl BinaryEncode for HostWindowsFocusedReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match &self.pid {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_i32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.bundle_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.window_id {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u64(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.window_number {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_u32(*opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.window_title {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.tab_url {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.tmux_target {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostWindowsFocusedReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let pid = if r.read_option_present()? {
            let opt_0 = r.read_i32()?;
            Some(opt_0)
        } else {
            None
        };
        let bundle_id = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let window_id = if r.read_option_present()? {
            let opt_0 = r.read_u64()?;
            Some(opt_0)
        } else {
            None
        };
        let window_number = if r.read_option_present()? {
            let opt_0 = r.read_u32()?;
            Some(opt_0)
        } else {
            None
        };
        let window_title = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let tab_url = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let tmux_target = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostWindowsFocusedReply {
            pid,
            bundle_id,
            window_id,
            window_number,
            window_title,
            tab_url,
            tmux_target,
        })
    }
}

/// Reply value for host.windows op='place_app_window'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostWindowsPlaceReply {
    pub placed: bool,
    pub window: Option<HostWindowEntry>,
}

impl BinaryEncode for HostWindowsPlaceReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_bool(*&self.placed);
        match &self.window {
            Some(opt_0) => {
                w.write_u8(1);
                (opt_0).encode_to(w);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostWindowsPlaceReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let placed = r.read_bool()?;
        let window = if r.read_option_present()? {
            let opt_0 = HostWindowEntry::decode_from(r)?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostWindowsPlaceReply { placed, window })
    }
}

/// Reply value for host.windows op='window_rules'.
#[derive(Debug, Clone, PartialEq)]
pub struct HostWindowsRulesReply {
    pub rules: Vec<HostWindowRule>,
}

impl BinaryEncode for HostWindowsRulesReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.rules).len() as u32);
        for elem_0 in &self.rules {
            (elem_0).encode_to(w);
        }
    }
}

impl BinaryDecode for HostWindowsRulesReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = HostWindowRule::decode_from(r)?;
            vec_0.push(item_0);
        }
        let rules = vec_0;
        Ok(HostWindowsRulesReply { rules })
    }
}

/// Parameters for plugin->host host.navigate.
#[derive(Debug, Clone, PartialEq)]
pub struct HostNavigateParams {
    pub url: String,
}

impl BinaryEncode for HostNavigateParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.url);
    }
}

impl BinaryDecode for HostNavigateParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let url = r.read_string()?;
        Ok(HostNavigateParams { url })
    }
}

/// Reply value for plugin->host host.navigate.
#[derive(Debug, Clone, PartialEq)]
pub struct HostNavigateReply {
    pub handled: bool,
}

impl BinaryEncode for HostNavigateReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_bool(*&self.handled);
    }
}

impl BinaryDecode for HostNavigateReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let handled = r.read_bool()?;
        Ok(HostNavigateReply { handled })
    }
}

/// Parameters for plugin->host host.notify.
#[derive(Debug, Clone, PartialEq)]
pub enum HostNotifyParams {
    Send {
        title: String,
        subtitle: Option<String>,
        body: Option<String>,
        sound: Option<bool>,
        id: Option<String>,
    },
    Clear {
        id: Option<String>,
    },
}

impl BinaryEncode for HostNotifyParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        match self {
            Self::Send {
                title,
                subtitle,
                body,
                sound,
                id,
            } => {
                w.write_u8(0);
                w.write_str(title);
                match subtitle {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_str(opt_0);
                    }
                    None => w.write_u8(0),
                }
                match body {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_str(opt_0);
                    }
                    None => w.write_u8(0),
                }
                match sound {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_bool(*opt_0);
                    }
                    None => w.write_u8(0),
                }
                match id {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_str(opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
            Self::Clear { id } => {
                w.write_u8(1);
                match id {
                    Some(opt_0) => {
                        w.write_u8(1);
                        w.write_str(opt_0);
                    }
                    None => w.write_u8(0),
                }
            }
        }
    }
}

impl BinaryDecode for HostNotifyParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        match r.read_u8()? {
            0 => {
                let title = r.read_string()?;
                let subtitle = if r.read_option_present()? {
                    let opt_0 = r.read_string()?;
                    Some(opt_0)
                } else {
                    None
                };
                let body = if r.read_option_present()? {
                    let opt_0 = r.read_string()?;
                    Some(opt_0)
                } else {
                    None
                };
                let sound = if r.read_option_present()? {
                    let opt_0 = r.read_bool()?;
                    Some(opt_0)
                } else {
                    None
                };
                let id = if r.read_option_present()? {
                    let opt_0 = r.read_string()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Send {
                    title,
                    subtitle,
                    body,
                    sound,
                    id,
                })
            }
            1 => {
                let id = if r.read_option_present()? {
                    let opt_0 = r.read_string()?;
                    Some(opt_0)
                } else {
                    None
                };
                Ok(Self::Clear { id })
            }
            tag => Err(BinaryError::InvalidEnumTag(tag)),
        }
    }
}

/// Parameters for plugin->host host.alert.
#[derive(Debug, Clone, PartialEq)]
pub struct HostAlertParams {
    pub title: String,
    pub value: Option<String>,
    pub style: Option<String>,
}

impl BinaryEncode for HostAlertParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_str(&self.title);
        match &self.value {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
        match &self.style {
            Some(opt_0) => {
                w.write_u8(1);
                w.write_str(opt_0);
            }
            None => w.write_u8(0),
        }
    }
}

impl BinaryDecode for HostAlertParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let title = r.read_string()?;
        let value = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        let style = if r.read_option_present()? {
            let opt_0 = r.read_string()?;
            Some(opt_0)
        } else {
            None
        };
        Ok(HostAlertParams {
            title,
            value,
            style,
        })
    }
}

/// Parameters for plugin->host host.command.
#[derive(Debug, Clone, PartialEq)]
pub struct HostCommandParams {
    pub argv: Vec<String>,
}

impl BinaryEncode for HostCommandParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.argv).len() as u32);
        for elem_0 in &self.argv {
            w.write_str(elem_0);
        }
    }
}

impl BinaryDecode for HostCommandParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_string()?;
            vec_0.push(item_0);
        }
        let argv = vec_0;
        Ok(HostCommandParams { argv })
    }
}

/// Reply value for plugin->host host.command.
#[derive(Debug, Clone, PartialEq)]
pub struct HostCommandReply {
    pub ok: bool,
    pub outcome: String,
}

impl BinaryEncode for HostCommandReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_bool(*&self.ok);
        w.write_str(&self.outcome);
    }
}

impl BinaryDecode for HostCommandReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let ok = r.read_bool()?;
        let outcome = r.read_string()?;
        Ok(HostCommandReply { ok, outcome })
    }
}

/// Parameters for plugin->host host.status_eval.
#[derive(Debug, Clone, PartialEq)]
pub struct HostStatusEvalParams {
    pub templates: Vec<String>,
}

impl BinaryEncode for HostStatusEvalParams {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.templates).len() as u32);
        for elem_0 in &self.templates {
            w.write_str(elem_0);
        }
    }
}

impl BinaryDecode for HostStatusEvalParams {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_string()?;
            vec_0.push(item_0);
        }
        let templates = vec_0;
        Ok(HostStatusEvalParams { templates })
    }
}

/// Reply value for plugin->host host.status_eval.
#[derive(Debug, Clone, PartialEq)]
pub struct HostStatusEvalReply {
    pub values: Vec<String>,
}

impl BinaryEncode for HostStatusEvalReply {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.values).len() as u32);
        for elem_0 in &self.values {
            w.write_str(elem_0);
        }
    }
}

impl BinaryDecode for HostStatusEvalReply {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_string()?;
            vec_0.push(item_0);
        }
        let values = vec_0;
        Ok(HostStatusEvalReply { values })
    }
}

/// Payload for core:log_level.changed events.
#[derive(Debug, Clone, PartialEq)]
pub struct LogLevelChangedPayload {
    pub level: LogLevel,
}

impl BinaryEncode for LogLevelChangedPayload {
    fn encode_to(&self, w: &mut BinaryWriter) {
        (&self.level).encode_to(w);
    }
}

impl BinaryDecode for LogLevelChangedPayload {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let level = LogLevel::decode_from(r)?;
        Ok(LogLevelChangedPayload { level })
    }
}

/// Payload for core:status.observed events.
#[derive(Debug, Clone, PartialEq)]
pub struct StatusObservedPayload {
    pub segments: Vec<String>,
}

impl BinaryEncode for StatusObservedPayload {
    fn encode_to(&self, w: &mut BinaryWriter) {
        w.write_u32((&self.segments).len() as u32);
        for elem_0 in &self.segments {
            w.write_str(elem_0);
        }
    }
}

impl BinaryDecode for StatusObservedPayload {
    fn decode_from(r: &mut BinaryReader<'_>) -> Result<Self, BinaryError> {
        let cnt_0 = r.read_count(1)?;
        let mut vec_0 = Vec::with_capacity(cnt_0);
        for _ in 0..cnt_0 {
            let item_0 = r.read_string()?;
            vec_0.push(item_0);
        }
        let segments = vec_0;
        Ok(StatusObservedPayload { segments })
    }
}
