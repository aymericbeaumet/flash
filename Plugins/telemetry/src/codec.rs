//! OTLP/HTTP JSON codec for metrics, logs, and traces, plus OTLP attribute
//! stringification and response JSON helpers.

use std::collections::BTreeMap;
use std::fmt;

use serde_json::{Map, Value};

use crate::query::format_number;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum TelemetrySignal {
    Logs,
    Metrics,
    Traces,
}

impl TelemetrySignal {
    pub const ALL: [Self; 3] = [Self::Metrics, Self::Logs, Self::Traces];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Metrics => "metrics",
            Self::Logs => "logs",
            Self::Traces => "traces",
        }
    }

    pub fn path(self) -> &'static str {
        match self {
            Self::Metrics => "/v1/metrics",
            Self::Logs => "/v1/logs",
            Self::Traces => "/v1/traces",
        }
    }

    pub fn from_path(path: &str) -> Option<Self> {
        match path {
            "/v1/metrics" => Some(Self::Metrics),
            "/v1/logs" => Some(Self::Logs),
            "/v1/traces" => Some(Self::Traces),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum OtlpAnyValue {
    StringValue(String),
    BoolValue(bool),
    IntValue(i64),
    DoubleValue(f64),
    BytesValue(Vec<u8>),
    ArrayValue(Vec<OtlpAnyValue>),
    KvlistValue(Vec<OtlpKeyValue>),
    Empty,
}

#[derive(Debug, Clone, PartialEq)]
pub struct OtlpKeyValue {
    pub key: String,
    pub value: OtlpAnyValue,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpResource {
    pub attributes: Vec<OtlpKeyValue>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpInstrumentationScope {
    pub name: String,
    pub version: String,
    pub attributes: Vec<OtlpKeyValue>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum OtlpAggregationTemporality {
    #[default]
    Unspecified = 0,
    Delta = 1,
    Cumulative = 2,
}

impl OtlpAggregationTemporality {
    fn from_i32(raw: i32) -> Self {
        match raw {
            1 => Self::Delta,
            2 => Self::Cumulative,
            _ => Self::Unspecified,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum OtlpNumberValue {
    AsDouble(f64),
    AsInt(i64),
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpNumberDataPoint {
    pub attributes: Vec<OtlpKeyValue>,
    pub start_time_unix_nano: u64,
    pub time_unix_nano: u64,
    pub value: Option<OtlpNumberValue>,
    pub flags: u32,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpGauge {
    pub data_points: Vec<OtlpNumberDataPoint>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpSum {
    pub data_points: Vec<OtlpNumberDataPoint>,
    pub aggregation_temporality: OtlpAggregationTemporality,
    pub is_monotonic: bool,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpHistogramDataPoint {
    pub attributes: Vec<OtlpKeyValue>,
    pub start_time_unix_nano: u64,
    pub time_unix_nano: u64,
    pub count: u64,
    pub sum: Option<f64>,
    pub bucket_counts: Vec<u64>,
    pub explicit_bounds: Vec<f64>,
    pub min: Option<f64>,
    pub max: Option<f64>,
    pub flags: u32,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpHistogram {
    pub data_points: Vec<OtlpHistogramDataPoint>,
    pub aggregation_temporality: OtlpAggregationTemporality,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpExponentialHistogramBuckets {
    pub offset: i32,
    pub bucket_counts: Vec<u64>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpExponentialHistogramDataPoint {
    pub attributes: Vec<OtlpKeyValue>,
    pub start_time_unix_nano: u64,
    pub time_unix_nano: u64,
    pub count: u64,
    pub sum: Option<f64>,
    pub scale: i32,
    pub zero_count: u64,
    pub positive: OtlpExponentialHistogramBuckets,
    pub negative: OtlpExponentialHistogramBuckets,
    pub min: Option<f64>,
    pub max: Option<f64>,
    pub zero_threshold: f64,
    pub flags: u32,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpExponentialHistogram {
    pub data_points: Vec<OtlpExponentialHistogramDataPoint>,
    pub aggregation_temporality: OtlpAggregationTemporality,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpSummaryQuantileValue {
    pub quantile: f64,
    pub value: f64,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpSummaryDataPoint {
    pub attributes: Vec<OtlpKeyValue>,
    pub start_time_unix_nano: u64,
    pub time_unix_nano: u64,
    pub count: u64,
    pub sum: f64,
    pub quantile_values: Vec<OtlpSummaryQuantileValue>,
    pub flags: u32,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpSummary {
    pub data_points: Vec<OtlpSummaryDataPoint>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum OtlpMetricData {
    Gauge(OtlpGauge),
    Sum(OtlpSum),
    Histogram(OtlpHistogram),
    ExponentialHistogram(OtlpExponentialHistogram),
    Summary(OtlpSummary),
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpMetric {
    pub name: String,
    pub description: String,
    pub unit: String,
    pub data: Option<OtlpMetricData>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpScopeMetrics {
    pub scope: OtlpInstrumentationScope,
    pub metrics: Vec<OtlpMetric>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpResourceMetrics {
    pub resource: OtlpResource,
    pub scope_metrics: Vec<OtlpScopeMetrics>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpMetricsRequest {
    pub resource_metrics: Vec<OtlpResourceMetrics>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpLogRecord {
    pub time_unix_nano: u64,
    pub observed_time_unix_nano: u64,
    pub severity_number: i32,
    pub severity_text: String,
    pub body: Option<OtlpAnyValue>,
    pub attributes: Vec<OtlpKeyValue>,
    pub trace_id: Vec<u8>,
    pub span_id: Vec<u8>,
    pub event_name: String,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpScopeLogs {
    pub scope: OtlpInstrumentationScope,
    pub log_records: Vec<OtlpLogRecord>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpResourceLogs {
    pub resource: OtlpResource,
    pub scope_logs: Vec<OtlpScopeLogs>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpLogsRequest {
    pub resource_logs: Vec<OtlpResourceLogs>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum OtlpSpanKind {
    #[default]
    Unspecified = 0,
    Internal = 1,
    Server = 2,
    Client = 3,
    Producer = 4,
    Consumer = 5,
}

impl OtlpSpanKind {
    fn from_i32(raw: i32) -> Self {
        match raw {
            1 => Self::Internal,
            2 => Self::Server,
            3 => Self::Client,
            4 => Self::Producer,
            5 => Self::Consumer,
            _ => Self::Unspecified,
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum OtlpStatusCode {
    #[default]
    Unset = 0,
    Ok = 1,
    Error = 2,
}

impl OtlpStatusCode {
    fn from_i32(raw: i32) -> Self {
        match raw {
            1 => Self::Ok,
            2 => Self::Error,
            _ => Self::Unset,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct OtlpStatus {
    pub message: String,
    pub code: OtlpStatusCode,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpSpan {
    pub trace_id: Vec<u8>,
    pub span_id: Vec<u8>,
    pub parent_span_id: Vec<u8>,
    pub name: String,
    pub kind: OtlpSpanKind,
    pub start_time_unix_nano: u64,
    pub end_time_unix_nano: u64,
    pub attributes: Vec<OtlpKeyValue>,
    pub event_count: usize,
    pub status: OtlpStatus,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpScopeSpans {
    pub scope: OtlpInstrumentationScope,
    pub spans: Vec<OtlpSpan>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpResourceSpans {
    pub resource: OtlpResource,
    pub scope_spans: Vec<OtlpScopeSpans>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct OtlpTraceRequest {
    pub resource_spans: Vec<OtlpResourceSpans>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum OtlpExport {
    Metrics(OtlpMetricsRequest),
    Logs(OtlpLogsRequest),
    Traces(OtlpTraceRequest),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CodecError {
    Malformed(String),
}

impl fmt::Display for CodecError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Malformed(reason) => write!(f, "{reason}"),
        }
    }
}

impl std::error::Error for CodecError {}

pub fn hex_bytes(hex: &str) -> Option<Vec<u8>> {
    let bytes = hex.as_bytes();
    if !bytes.len().is_multiple_of(2) {
        return None;
    }
    let mut out = Vec::with_capacity(bytes.len() / 2);
    for &[hi_b, lo_b] in bytes.as_chunks::<2>().0 {
        let hi = hex_nibble(hi_b)?;
        let lo = hex_nibble(lo_b)?;
        out.push((hi << 4) | lo);
    }
    Some(out)
}

fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

pub fn hex_string(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0F) as usize] as char);
    }
    out
}

pub fn decode_base64(text: &str) -> Option<Vec<u8>> {
    let bytes = text.as_bytes();
    if bytes.is_empty() {
        return Some(Vec::new());
    }
    if bytes.len() % 4 == 1 {
        return None;
    }

    let mut out = Vec::with_capacity((bytes.len() * 3) / 4);
    let mut i = 0usize;
    while i < bytes.len() {
        let rem = bytes.len() - i;
        let b0 = b64_val(bytes[i])?;
        let b1 = b64_val(bytes[i + 1])?;

        if rem == 2 {
            out.push((b0 << 2) | (b1 >> 4));
            break;
        }

        if bytes[i + 2] == b'=' {
            if rem != 4 || bytes[i + 3] != b'=' {
                return None;
            }
            out.push((b0 << 2) | (b1 >> 4));
            break;
        }
        let b2 = b64_val(bytes[i + 2])?;
        out.push((b0 << 2) | (b1 >> 4));
        out.push((b1 << 4) | (b2 >> 2));

        if rem == 3 {
            break;
        }
        if bytes[i + 3] == b'=' {
            if rem != 4 {
                return None;
            }
            break;
        }
        let b3 = b64_val(bytes[i + 3])?;
        out.push((b2 << 6) | b3);
        i += 4;
    }
    Some(out)
}

fn b64_val(b: u8) -> Option<u8> {
    match b {
        b'A'..=b'Z' => Some(b - b'A'),
        b'a'..=b'z' => Some(b - b'a' + 26),
        b'0'..=b'9' => Some(b - b'0' + 52),
        b'+' => Some(62),
        b'/' => Some(63),
        _ => None,
    }
}

pub fn decode(body: &[u8], signal: TelemetrySignal) -> Result<OtlpExport, CodecError> {
    let value: Value = serde_json::from_slice(body)
        .map_err(|_| CodecError::Malformed("request body is not JSON".to_owned()))?;
    let root = value
        .as_object()
        .ok_or_else(|| CodecError::Malformed("request body is not a JSON object".to_owned()))?;
    match signal {
        TelemetrySignal::Metrics => Ok(OtlpExport::Metrics(decode_metrics_request(root)?)),
        TelemetrySignal::Logs => Ok(OtlpExport::Logs(decode_logs_request(root)?)),
        TelemetrySignal::Traces => Ok(OtlpExport::Traces(decode_trace_request(root)?)),
    }
}

/// Successful OTLP/HTTP export response body: `{}` unless something was
/// rejected, in which case it carries OTLP's `partialSuccess`.
pub fn success_body(signal: TelemetrySignal, rejected: usize, message: &str) -> Vec<u8> {
    if rejected == 0 && message.is_empty() {
        return b"{}".to_vec();
    }
    let mut partial = Map::new();
    if rejected > 0 {
        let key = match signal {
            TelemetrySignal::Metrics => "rejectedDataPoints",
            TelemetrySignal::Logs => "rejectedLogRecords",
            TelemetrySignal::Traces => "rejectedSpans",
        };
        partial.insert(key.to_owned(), Value::String(rejected.to_string()));
    }
    if !message.is_empty() {
        partial.insert("errorMessage".to_owned(), Value::String(message.to_owned()));
    }
    let mut root = Map::new();
    root.insert("partialSuccess".to_owned(), Value::Object(partial));
    serde_json::to_vec(&Value::Object(root)).unwrap_or_else(|_| b"{}".to_vec())
}

/// `google.rpc.Status` JSON object every OTLP/HTTP error response carries.
pub fn status_body(code: i32, message: &str) -> Vec<u8> {
    let mut root = Map::new();
    root.insert("code".to_owned(), Value::Number(code.into()));
    root.insert("message".to_owned(), Value::String(message.to_owned()));
    serde_json::to_vec(&Value::Object(root)).unwrap_or_else(|_| b"{}".to_vec())
}

// ---------------------------------------------------------------------------
// JSON decode helpers
// ---------------------------------------------------------------------------

fn field<'a>(
    object: &'a Map<String, Value>,
    camel: &str,
    snake: Option<&str>,
) -> Option<&'a Value> {
    let raw = object
        .get(camel)
        .or_else(|| snake.and_then(|s| object.get(s)))?;
    if raw.is_null() { None } else { Some(raw) }
}

fn decode_object<'a>(
    value: &'a Value,
    context: &str,
) -> Result<&'a Map<String, Value>, CodecError> {
    value
        .as_object()
        .ok_or_else(|| CodecError::Malformed(format!("{context} must be a JSON object")))
}

fn decode_array<'a>(value: &'a Value, context: &str) -> Result<&'a [Value], CodecError> {
    value
        .as_array()
        .map(Vec::as_slice)
        .ok_or_else(|| CodecError::Malformed(format!("{context} must be a JSON array")))
}

fn decode_string(value: &Value, context: &str) -> Result<String, CodecError> {
    value
        .as_str()
        .map(ToOwned::to_owned)
        .ok_or_else(|| CodecError::Malformed(format!("{context} must be a string")))
}

fn decode_bool(value: &Value, context: &str) -> Result<bool, CodecError> {
    value
        .as_bool()
        .ok_or_else(|| CodecError::Malformed(format!("{context} must be a boolean")))
}

fn decode_u64(value: &Value, context: &str) -> Result<u64, CodecError> {
    match value {
        Value::String(text) => text
            .parse::<u64>()
            .map_err(|_| CodecError::Malformed(format!("{context} must be an unsigned integer"))),
        Value::Number(num) => {
            if let Some(u) = num.as_u64() {
                return Ok(u);
            }
            if let Some(f) = num.as_f64()
                && f >= 0.0
                && f.is_finite()
                && f.fract() == 0.0
            {
                let candidate = f as u64;
                if (candidate as f64) == f {
                    return Ok(candidate);
                }
            }
            Err(CodecError::Malformed(format!(
                "{context} must be an unsigned integer"
            )))
        }
        _ => Err(CodecError::Malformed(format!(
            "{context} must be an unsigned integer"
        ))),
    }
}

fn decode_i64(value: &Value, context: &str) -> Result<i64, CodecError> {
    match value {
        Value::String(text) => text
            .parse::<i64>()
            .map_err(|_| CodecError::Malformed(format!("{context} must be a signed integer"))),
        Value::Number(num) => {
            if let Some(i) = num.as_i64() {
                return Ok(i);
            }
            if let Some(f) = num.as_f64()
                && f.is_finite()
                && f.fract() == 0.0
            {
                let candidate = f as i64;
                if (candidate as f64) == f {
                    return Ok(candidate);
                }
            }
            Err(CodecError::Malformed(format!(
                "{context} must be a signed integer"
            )))
        }
        _ => Err(CodecError::Malformed(format!(
            "{context} must be a signed integer"
        ))),
    }
}

fn decode_i32(value: &Value, context: &str) -> Result<i32, CodecError> {
    let wide = decode_i64(value, context)?;
    i32::try_from(wide)
        .map_err(|_| CodecError::Malformed(format!("{context} is out of int32 range")))
}

fn decode_u32(value: &Value, context: &str) -> Result<u32, CodecError> {
    let wide = decode_u64(value, context)?;
    u32::try_from(wide)
        .map_err(|_| CodecError::Malformed(format!("{context} is out of uint32 range")))
}

fn decode_f64(value: &Value, context: &str) -> Result<f64, CodecError> {
    match value {
        Value::Number(num) => num
            .as_f64()
            .ok_or_else(|| CodecError::Malformed(format!("{context} must be a number"))),
        Value::String(text) => match text.as_str() {
            "NaN" => Ok(f64::NAN),
            "Infinity" | "+Infinity" => Ok(f64::INFINITY),
            "-Infinity" => Ok(f64::NEG_INFINITY),
            _ => text
                .parse::<f64>()
                .map_err(|_| CodecError::Malformed(format!("{context} must be a number"))),
        },
        _ => Err(CodecError::Malformed(format!("{context} must be a number"))),
    }
}

fn decode_id(value: &Value, context: &str, expected_bytes: usize) -> Result<Vec<u8>, CodecError> {
    let text = decode_string(value, context)?;
    if let Some(bytes) = hex_bytes(&text) {
        return Ok(bytes);
    }
    if let Some(bytes) = decode_base64(&text)
        && bytes.len() == expected_bytes
    {
        return Ok(bytes);
    }
    Err(CodecError::Malformed(format!("{context} must be hex")))
}

fn decode_any_value(value: &Value) -> Result<OtlpAnyValue, CodecError> {
    let dict = decode_object(value, "AnyValue")?;
    if let Some(raw) = field(dict, "stringValue", Some("string_value")) {
        return Ok(OtlpAnyValue::StringValue(decode_string(
            raw,
            "stringValue",
        )?));
    }
    if let Some(raw) = field(dict, "boolValue", Some("bool_value")) {
        return Ok(OtlpAnyValue::BoolValue(decode_bool(raw, "boolValue")?));
    }
    if let Some(raw) = field(dict, "intValue", Some("int_value")) {
        return Ok(OtlpAnyValue::IntValue(decode_i64(raw, "intValue")?));
    }
    if let Some(raw) = field(dict, "doubleValue", Some("double_value")) {
        return Ok(OtlpAnyValue::DoubleValue(decode_f64(raw, "doubleValue")?));
    }
    if let Some(raw) = field(dict, "bytesValue", Some("bytes_value")) {
        let text = decode_string(raw, "bytesValue")?;
        let data = decode_base64(&text)
            .ok_or_else(|| CodecError::Malformed("bytesValue must be base64".to_owned()))?;
        return Ok(OtlpAnyValue::BytesValue(data));
    }
    if let Some(raw) = field(dict, "arrayValue", Some("array_value")) {
        let array_dict = decode_object(raw, "arrayValue")?;
        let items = match field(array_dict, "values", None) {
            Some(v) => decode_array(v, "values")?
                .iter()
                .map(decode_any_value)
                .collect::<Result<Vec<_>, _>>()?,
            None => Vec::new(),
        };
        return Ok(OtlpAnyValue::ArrayValue(items));
    }
    if let Some(raw) = field(dict, "kvlistValue", Some("kvlist_value")) {
        let list_dict = decode_object(raw, "kvlistValue")?;
        let items = match field(list_dict, "values", None) {
            Some(v) => decode_array(v, "values")?
                .iter()
                .map(decode_key_value)
                .collect::<Result<Vec<_>, _>>()?,
            None => Vec::new(),
        };
        return Ok(OtlpAnyValue::KvlistValue(items));
    }
    Ok(OtlpAnyValue::Empty)
}

fn decode_key_value(value: &Value) -> Result<OtlpKeyValue, CodecError> {
    let dict = decode_object(value, "KeyValue")?;
    let key = match field(dict, "key", None) {
        Some(v) => decode_string(v, "key")?,
        None => String::new(),
    };
    let val = match field(dict, "value", None) {
        Some(v) => decode_any_value(v)?,
        None => OtlpAnyValue::Empty,
    };
    Ok(OtlpKeyValue { key, value: val })
}

fn decode_attributes(dict: &Map<String, Value>) -> Result<Vec<OtlpKeyValue>, CodecError> {
    match field(dict, "attributes", None) {
        Some(raw) => decode_array(raw, "attributes")?
            .iter()
            .map(decode_key_value)
            .collect(),
        None => Ok(Vec::new()),
    }
}

fn decode_resource(value: &Value) -> Result<OtlpResource, CodecError> {
    let dict = decode_object(value, "resource")?;
    Ok(OtlpResource {
        attributes: decode_attributes(dict)?,
    })
}

fn decode_scope(value: &Value) -> Result<OtlpInstrumentationScope, CodecError> {
    let dict = decode_object(value, "scope")?;
    let name = match field(dict, "name", None) {
        Some(v) => decode_string(v, "scope.name")?,
        None => String::new(),
    };
    let version = match field(dict, "version", None) {
        Some(v) => decode_string(v, "scope.version")?,
        None => String::new(),
    };
    let attributes = decode_attributes(dict)?;
    Ok(OtlpInstrumentationScope {
        name,
        version,
        attributes,
    })
}

fn decode_temporality(value: &Value) -> Result<OtlpAggregationTemporality, CodecError> {
    if let Some(text) = value.as_str() {
        return match text {
            "AGGREGATION_TEMPORALITY_UNSPECIFIED" => Ok(OtlpAggregationTemporality::Unspecified),
            "AGGREGATION_TEMPORALITY_DELTA" => Ok(OtlpAggregationTemporality::Delta),
            "AGGREGATION_TEMPORALITY_CUMULATIVE" => Ok(OtlpAggregationTemporality::Cumulative),
            _ => Err(CodecError::Malformed(format!(
                "invalid aggregationTemporality {text}"
            ))),
        };
    }
    let raw = decode_i32(value, "aggregationTemporality")?;
    Ok(OtlpAggregationTemporality::from_i32(raw))
}

fn decode_number_data_point(value: &Value) -> Result<OtlpNumberDataPoint, CodecError> {
    let dict = decode_object(value, "NumberDataPoint")?;
    let mut point = OtlpNumberDataPoint {
        attributes: decode_attributes(dict)?,
        ..Default::default()
    };
    if let Some(raw) = field(dict, "startTimeUnixNano", Some("start_time_unix_nano")) {
        point.start_time_unix_nano = decode_u64(raw, "startTimeUnixNano")?;
    }
    if let Some(raw) = field(dict, "timeUnixNano", Some("time_unix_nano")) {
        point.time_unix_nano = decode_u64(raw, "timeUnixNano")?;
    }
    if let Some(raw) = field(dict, "asDouble", Some("as_double")) {
        point.value = Some(OtlpNumberValue::AsDouble(decode_f64(raw, "asDouble")?));
    } else if let Some(raw) = field(dict, "asInt", Some("as_int")) {
        point.value = Some(OtlpNumberValue::AsInt(decode_i64(raw, "asInt")?));
    }
    if let Some(raw) = field(dict, "flags", None) {
        point.flags = decode_u32(raw, "flags")?;
    }
    Ok(point)
}

fn decode_histogram_data_point(value: &Value) -> Result<OtlpHistogramDataPoint, CodecError> {
    let dict = decode_object(value, "HistogramDataPoint")?;
    let mut point = OtlpHistogramDataPoint {
        attributes: decode_attributes(dict)?,
        ..Default::default()
    };
    if let Some(raw) = field(dict, "startTimeUnixNano", Some("start_time_unix_nano")) {
        point.start_time_unix_nano = decode_u64(raw, "startTimeUnixNano")?;
    }
    if let Some(raw) = field(dict, "timeUnixNano", Some("time_unix_nano")) {
        point.time_unix_nano = decode_u64(raw, "timeUnixNano")?;
    }
    if let Some(raw) = field(dict, "count", None) {
        point.count = decode_u64(raw, "count")?;
    }
    if let Some(raw) = field(dict, "sum", None) {
        point.sum = Some(decode_f64(raw, "sum")?);
    }
    if let Some(raw) = field(dict, "bucketCounts", Some("bucket_counts")) {
        point.bucket_counts = decode_array(raw, "bucketCounts")?
            .iter()
            .map(|v| decode_u64(v, "bucketCounts"))
            .collect::<Result<Vec<_>, _>>()?;
    }
    if let Some(raw) = field(dict, "explicitBounds", Some("explicit_bounds")) {
        point.explicit_bounds = decode_array(raw, "explicitBounds")?
            .iter()
            .map(|v| decode_f64(v, "explicitBounds"))
            .collect::<Result<Vec<_>, _>>()?;
    }
    if let Some(raw) = field(dict, "min", None) {
        point.min = Some(decode_f64(raw, "min")?);
    }
    if let Some(raw) = field(dict, "max", None) {
        point.max = Some(decode_f64(raw, "max")?);
    }
    if let Some(raw) = field(dict, "flags", None) {
        point.flags = decode_u32(raw, "flags")?;
    }
    Ok(point)
}

fn decode_exponential_buckets(
    value: &Value,
) -> Result<OtlpExponentialHistogramBuckets, CodecError> {
    let dict = decode_object(value, "Buckets")?;
    let mut buckets = OtlpExponentialHistogramBuckets::default();
    if let Some(raw) = field(dict, "offset", None) {
        buckets.offset = decode_i32(raw, "offset")?;
    }
    if let Some(raw) = field(dict, "bucketCounts", Some("bucket_counts")) {
        buckets.bucket_counts = decode_array(raw, "bucketCounts")?
            .iter()
            .map(|v| decode_u64(v, "bucketCounts"))
            .collect::<Result<Vec<_>, _>>()?;
    }
    Ok(buckets)
}

fn decode_exponential_data_point(
    value: &Value,
) -> Result<OtlpExponentialHistogramDataPoint, CodecError> {
    let dict = decode_object(value, "ExponentialHistogramDataPoint")?;
    let mut point = OtlpExponentialHistogramDataPoint {
        attributes: decode_attributes(dict)?,
        ..Default::default()
    };
    if let Some(raw) = field(dict, "startTimeUnixNano", Some("start_time_unix_nano")) {
        point.start_time_unix_nano = decode_u64(raw, "startTimeUnixNano")?;
    }
    if let Some(raw) = field(dict, "timeUnixNano", Some("time_unix_nano")) {
        point.time_unix_nano = decode_u64(raw, "timeUnixNano")?;
    }
    if let Some(raw) = field(dict, "count", None) {
        point.count = decode_u64(raw, "count")?;
    }
    if let Some(raw) = field(dict, "sum", None) {
        point.sum = Some(decode_f64(raw, "sum")?);
    }
    if let Some(raw) = field(dict, "scale", None) {
        point.scale = decode_i32(raw, "scale")?;
    }
    if let Some(raw) = field(dict, "zeroCount", Some("zero_count")) {
        point.zero_count = decode_u64(raw, "zeroCount")?;
    }
    if let Some(raw) = field(dict, "positive", None) {
        point.positive = decode_exponential_buckets(raw)?;
    }
    if let Some(raw) = field(dict, "negative", None) {
        point.negative = decode_exponential_buckets(raw)?;
    }
    if let Some(raw) = field(dict, "min", None) {
        point.min = Some(decode_f64(raw, "min")?);
    }
    if let Some(raw) = field(dict, "max", None) {
        point.max = Some(decode_f64(raw, "max")?);
    }
    if let Some(raw) = field(dict, "zeroThreshold", Some("zero_threshold")) {
        point.zero_threshold = decode_f64(raw, "zeroThreshold")?;
    }
    if let Some(raw) = field(dict, "flags", None) {
        point.flags = decode_u32(raw, "flags")?;
    }
    Ok(point)
}

fn decode_summary_data_point(value: &Value) -> Result<OtlpSummaryDataPoint, CodecError> {
    let dict = decode_object(value, "SummaryDataPoint")?;
    let mut point = OtlpSummaryDataPoint {
        attributes: decode_attributes(dict)?,
        ..Default::default()
    };
    if let Some(raw) = field(dict, "startTimeUnixNano", Some("start_time_unix_nano")) {
        point.start_time_unix_nano = decode_u64(raw, "startTimeUnixNano")?;
    }
    if let Some(raw) = field(dict, "timeUnixNano", Some("time_unix_nano")) {
        point.time_unix_nano = decode_u64(raw, "timeUnixNano")?;
    }
    if let Some(raw) = field(dict, "count", None) {
        point.count = decode_u64(raw, "count")?;
    }
    if let Some(raw) = field(dict, "sum", None) {
        point.sum = decode_f64(raw, "sum")?;
    }
    if let Some(raw) = field(dict, "quantileValues", Some("quantile_values")) {
        point.quantile_values = decode_array(raw, "quantileValues")?
            .iter()
            .map(|item| {
                let q = decode_object(item, "ValueAtQuantile")?;
                let quantile = match field(q, "quantile", None) {
                    Some(v) => decode_f64(v, "quantile")?,
                    None => 0.0,
                };
                let value = match field(q, "value", None) {
                    Some(v) => decode_f64(v, "value")?,
                    None => 0.0,
                };
                Ok(OtlpSummaryQuantileValue { quantile, value })
            })
            .collect::<Result<Vec<_>, CodecError>>()?;
    }
    if let Some(raw) = field(dict, "flags", None) {
        point.flags = decode_u32(raw, "flags")?;
    }
    Ok(point)
}

fn decode_metric(value: &Value) -> Result<OtlpMetric, CodecError> {
    let dict = decode_object(value, "Metric")?;
    let mut metric = OtlpMetric::default();
    if let Some(raw) = field(dict, "name", None) {
        metric.name = decode_string(raw, "metric.name")?;
    }
    if let Some(raw) = field(dict, "description", None) {
        metric.description = decode_string(raw, "metric.description")?;
    }
    if let Some(raw) = field(dict, "unit", None) {
        metric.unit = decode_string(raw, "metric.unit")?;
    }
    if let Some(raw) = field(dict, "gauge", None) {
        let g = decode_object(raw, "gauge")?;
        let points = match field(g, "dataPoints", Some("data_points")) {
            Some(v) => decode_array(v, "dataPoints")?
                .iter()
                .map(decode_number_data_point)
                .collect::<Result<Vec<_>, _>>()?,
            None => Vec::new(),
        };
        metric.data = Some(OtlpMetricData::Gauge(OtlpGauge {
            data_points: points,
        }));
    } else if let Some(raw) = field(dict, "sum", None) {
        let s = decode_object(raw, "sum")?;
        let points = match field(s, "dataPoints", Some("data_points")) {
            Some(v) => decode_array(v, "dataPoints")?
                .iter()
                .map(decode_number_data_point)
                .collect::<Result<Vec<_>, _>>()?,
            None => Vec::new(),
        };
        let temporality = match field(s, "aggregationTemporality", Some("aggregation_temporality"))
        {
            Some(v) => decode_temporality(v)?,
            None => OtlpAggregationTemporality::Unspecified,
        };
        let is_monotonic = match field(s, "isMonotonic", Some("is_monotonic")) {
            Some(v) => decode_bool(v, "isMonotonic")?,
            None => false,
        };
        metric.data = Some(OtlpMetricData::Sum(OtlpSum {
            data_points: points,
            aggregation_temporality: temporality,
            is_monotonic,
        }));
    } else if let Some(raw) = field(dict, "histogram", None) {
        let h = decode_object(raw, "histogram")?;
        let points = match field(h, "dataPoints", Some("data_points")) {
            Some(v) => decode_array(v, "dataPoints")?
                .iter()
                .map(decode_histogram_data_point)
                .collect::<Result<Vec<_>, _>>()?,
            None => Vec::new(),
        };
        let temporality = match field(h, "aggregationTemporality", Some("aggregation_temporality"))
        {
            Some(v) => decode_temporality(v)?,
            None => OtlpAggregationTemporality::Unspecified,
        };
        metric.data = Some(OtlpMetricData::Histogram(OtlpHistogram {
            data_points: points,
            aggregation_temporality: temporality,
        }));
    } else if let Some(raw) = field(dict, "exponentialHistogram", Some("exponential_histogram")) {
        let h = decode_object(raw, "exponentialHistogram")?;
        let points = match field(h, "dataPoints", Some("data_points")) {
            Some(v) => decode_array(v, "dataPoints")?
                .iter()
                .map(decode_exponential_data_point)
                .collect::<Result<Vec<_>, _>>()?,
            None => Vec::new(),
        };
        let temporality = match field(h, "aggregationTemporality", Some("aggregation_temporality"))
        {
            Some(v) => decode_temporality(v)?,
            None => OtlpAggregationTemporality::Unspecified,
        };
        metric.data = Some(OtlpMetricData::ExponentialHistogram(
            OtlpExponentialHistogram {
                data_points: points,
                aggregation_temporality: temporality,
            },
        ));
    } else if let Some(raw) = field(dict, "summary", None) {
        let s = decode_object(raw, "summary")?;
        let points = match field(s, "dataPoints", Some("data_points")) {
            Some(v) => decode_array(v, "dataPoints")?
                .iter()
                .map(decode_summary_data_point)
                .collect::<Result<Vec<_>, _>>()?,
            None => Vec::new(),
        };
        metric.data = Some(OtlpMetricData::Summary(OtlpSummary {
            data_points: points,
        }));
    }
    Ok(metric)
}

fn decode_metrics_request(root: &Map<String, Value>) -> Result<OtlpMetricsRequest, CodecError> {
    let Some(raw) = field(root, "resourceMetrics", Some("resource_metrics")) else {
        return Ok(OtlpMetricsRequest::default());
    };
    let resource_metrics = decode_array(raw, "resourceMetrics")?
        .iter()
        .map(|item| {
            let rm = decode_object(item, "ResourceMetrics")?;
            let resource = match field(rm, "resource", None) {
                Some(v) => decode_resource(v)?,
                None => OtlpResource::default(),
            };
            let scope_metrics = match field(rm, "scopeMetrics", Some("scope_metrics")) {
                Some(scope_raw) => decode_array(scope_raw, "scopeMetrics")?
                    .iter()
                    .map(|scope_item| {
                        let sm = decode_object(scope_item, "ScopeMetrics")?;
                        let scope = match field(sm, "scope", None) {
                            Some(v) => decode_scope(v)?,
                            None => OtlpInstrumentationScope::default(),
                        };
                        let metrics = match field(sm, "metrics", None) {
                            Some(v) => decode_array(v, "metrics")?
                                .iter()
                                .map(decode_metric)
                                .collect::<Result<Vec<_>, _>>()?,
                            None => Vec::new(),
                        };
                        Ok(OtlpScopeMetrics { scope, metrics })
                    })
                    .collect::<Result<Vec<_>, CodecError>>()?,
                None => Vec::new(),
            };
            Ok(OtlpResourceMetrics {
                resource,
                scope_metrics,
            })
        })
        .collect::<Result<Vec<_>, CodecError>>()?;
    Ok(OtlpMetricsRequest { resource_metrics })
}

fn decode_severity(value: &Value) -> Result<i32, CodecError> {
    if let Some(text) = value.as_str() {
        return match text {
            "SEVERITY_NUMBER_UNSPECIFIED" => Ok(0),
            "SEVERITY_NUMBER_TRACE" => Ok(1),
            "SEVERITY_NUMBER_TRACE2" => Ok(2),
            "SEVERITY_NUMBER_TRACE3" => Ok(3),
            "SEVERITY_NUMBER_TRACE4" => Ok(4),
            "SEVERITY_NUMBER_DEBUG" => Ok(5),
            "SEVERITY_NUMBER_DEBUG2" => Ok(6),
            "SEVERITY_NUMBER_DEBUG3" => Ok(7),
            "SEVERITY_NUMBER_DEBUG4" => Ok(8),
            "SEVERITY_NUMBER_INFO" => Ok(9),
            "SEVERITY_NUMBER_INFO2" => Ok(10),
            "SEVERITY_NUMBER_INFO3" => Ok(11),
            "SEVERITY_NUMBER_INFO4" => Ok(12),
            "SEVERITY_NUMBER_WARN" => Ok(13),
            "SEVERITY_NUMBER_WARN2" => Ok(14),
            "SEVERITY_NUMBER_WARN3" => Ok(15),
            "SEVERITY_NUMBER_WARN4" => Ok(16),
            "SEVERITY_NUMBER_ERROR" => Ok(17),
            "SEVERITY_NUMBER_ERROR2" => Ok(18),
            "SEVERITY_NUMBER_ERROR3" => Ok(19),
            "SEVERITY_NUMBER_ERROR4" => Ok(20),
            "SEVERITY_NUMBER_FATAL" => Ok(21),
            "SEVERITY_NUMBER_FATAL2" => Ok(22),
            "SEVERITY_NUMBER_FATAL3" => Ok(23),
            "SEVERITY_NUMBER_FATAL4" => Ok(24),
            _ => Err(CodecError::Malformed(format!(
                "invalid severityNumber {text}"
            ))),
        };
    }
    decode_i32(value, "severityNumber")
}

fn decode_log_record(value: &Value) -> Result<OtlpLogRecord, CodecError> {
    let dict = decode_object(value, "LogRecord")?;
    let mut record = OtlpLogRecord::default();
    if let Some(raw) = field(dict, "timeUnixNano", Some("time_unix_nano")) {
        record.time_unix_nano = decode_u64(raw, "timeUnixNano")?;
    }
    if let Some(raw) = field(
        dict,
        "observedTimeUnixNano",
        Some("observed_time_unix_nano"),
    ) {
        record.observed_time_unix_nano = decode_u64(raw, "observedTimeUnixNano")?;
    }
    if let Some(raw) = field(dict, "severityNumber", Some("severity_number")) {
        record.severity_number = decode_severity(raw)?;
    }
    if let Some(raw) = field(dict, "severityText", Some("severity_text")) {
        record.severity_text = decode_string(raw, "severityText")?;
    }
    if let Some(raw) = field(dict, "body", None) {
        record.body = Some(decode_any_value(raw)?);
    }
    record.attributes = decode_attributes(dict)?;
    if let Some(raw) = field(dict, "traceId", Some("trace_id")) {
        record.trace_id = decode_id(raw, "traceId", 16)?;
    }
    if let Some(raw) = field(dict, "spanId", Some("span_id")) {
        record.span_id = decode_id(raw, "spanId", 8)?;
    }
    if let Some(raw) = field(dict, "eventName", Some("event_name")) {
        record.event_name = decode_string(raw, "eventName")?;
    }
    Ok(record)
}

fn decode_logs_request(root: &Map<String, Value>) -> Result<OtlpLogsRequest, CodecError> {
    let Some(raw) = field(root, "resourceLogs", Some("resource_logs")) else {
        return Ok(OtlpLogsRequest::default());
    };
    let resource_logs = decode_array(raw, "resourceLogs")?
        .iter()
        .map(|item| {
            let rl = decode_object(item, "ResourceLogs")?;
            let resource = match field(rl, "resource", None) {
                Some(v) => decode_resource(v)?,
                None => OtlpResource::default(),
            };
            let scope_logs = match field(rl, "scopeLogs", Some("scope_logs")) {
                Some(scope_raw) => decode_array(scope_raw, "scopeLogs")?
                    .iter()
                    .map(|scope_item| {
                        let sl = decode_object(scope_item, "ScopeLogs")?;
                        let scope = match field(sl, "scope", None) {
                            Some(v) => decode_scope(v)?,
                            None => OtlpInstrumentationScope::default(),
                        };
                        let log_records = match field(sl, "logRecords", Some("log_records")) {
                            Some(v) => decode_array(v, "logRecords")?
                                .iter()
                                .map(decode_log_record)
                                .collect::<Result<Vec<_>, _>>()?,
                            None => Vec::new(),
                        };
                        Ok(OtlpScopeLogs { scope, log_records })
                    })
                    .collect::<Result<Vec<_>, CodecError>>()?,
                None => Vec::new(),
            };
            Ok(OtlpResourceLogs {
                resource,
                scope_logs,
            })
        })
        .collect::<Result<Vec<_>, CodecError>>()?;
    Ok(OtlpLogsRequest { resource_logs })
}

fn decode_span_kind(value: &Value) -> Result<OtlpSpanKind, CodecError> {
    if let Some(text) = value.as_str() {
        return match text {
            "SPAN_KIND_UNSPECIFIED" => Ok(OtlpSpanKind::Unspecified),
            "SPAN_KIND_INTERNAL" => Ok(OtlpSpanKind::Internal),
            "SPAN_KIND_SERVER" => Ok(OtlpSpanKind::Server),
            "SPAN_KIND_CLIENT" => Ok(OtlpSpanKind::Client),
            "SPAN_KIND_PRODUCER" => Ok(OtlpSpanKind::Producer),
            "SPAN_KIND_CONSUMER" => Ok(OtlpSpanKind::Consumer),
            _ => Err(CodecError::Malformed(format!("invalid span kind {text}"))),
        };
    }
    Ok(OtlpSpanKind::from_i32(decode_i32(value, "kind")?))
}

fn decode_status_code(value: &Value) -> Result<OtlpStatusCode, CodecError> {
    if let Some(text) = value.as_str() {
        return match text {
            "STATUS_CODE_UNSET" => Ok(OtlpStatusCode::Unset),
            "STATUS_CODE_OK" => Ok(OtlpStatusCode::Ok),
            "STATUS_CODE_ERROR" => Ok(OtlpStatusCode::Error),
            _ => Err(CodecError::Malformed(format!("invalid status code {text}"))),
        };
    }
    Ok(OtlpStatusCode::from_i32(decode_i32(value, "status.code")?))
}

fn decode_span(value: &Value) -> Result<OtlpSpan, CodecError> {
    let dict = decode_object(value, "Span")?;
    let mut span = OtlpSpan::default();
    if let Some(raw) = field(dict, "traceId", Some("trace_id")) {
        span.trace_id = decode_id(raw, "traceId", 16)?;
    }
    if let Some(raw) = field(dict, "spanId", Some("span_id")) {
        span.span_id = decode_id(raw, "spanId", 8)?;
    }
    if let Some(raw) = field(dict, "parentSpanId", Some("parent_span_id")) {
        span.parent_span_id = decode_id(raw, "parentSpanId", 8)?;
    }
    if let Some(raw) = field(dict, "name", None) {
        span.name = decode_string(raw, "span.name")?;
    }
    if let Some(raw) = field(dict, "kind", None) {
        span.kind = decode_span_kind(raw)?;
    }
    if let Some(raw) = field(dict, "startTimeUnixNano", Some("start_time_unix_nano")) {
        span.start_time_unix_nano = decode_u64(raw, "startTimeUnixNano")?;
    }
    if let Some(raw) = field(dict, "endTimeUnixNano", Some("end_time_unix_nano")) {
        span.end_time_unix_nano = decode_u64(raw, "endTimeUnixNano")?;
    }
    span.attributes = decode_attributes(dict)?;
    if let Some(raw) = field(dict, "events", None) {
        span.event_count = decode_array(raw, "events")?.len();
    }
    if let Some(raw) = field(dict, "status", None) {
        let s = decode_object(raw, "status")?;
        let message = match field(s, "message", None) {
            Some(v) => decode_string(v, "status.message")?,
            None => String::new(),
        };
        let code = match field(s, "code", None) {
            Some(v) => decode_status_code(v)?,
            None => OtlpStatusCode::Unset,
        };
        span.status = OtlpStatus { message, code };
    }
    Ok(span)
}

fn decode_trace_request(root: &Map<String, Value>) -> Result<OtlpTraceRequest, CodecError> {
    let Some(raw) = field(root, "resourceSpans", Some("resource_spans")) else {
        return Ok(OtlpTraceRequest::default());
    };
    let resource_spans = decode_array(raw, "resourceSpans")?
        .iter()
        .map(|item| {
            let rs = decode_object(item, "ResourceSpans")?;
            let resource = match field(rs, "resource", None) {
                Some(v) => decode_resource(v)?,
                None => OtlpResource::default(),
            };
            let scope_spans = match field(rs, "scopeSpans", Some("scope_spans")) {
                Some(scope_raw) => decode_array(scope_raw, "scopeSpans")?
                    .iter()
                    .map(|scope_item| {
                        let ss = decode_object(scope_item, "ScopeSpans")?;
                        let scope = match field(ss, "scope", None) {
                            Some(v) => decode_scope(v)?,
                            None => OtlpInstrumentationScope::default(),
                        };
                        let spans = match field(ss, "spans", None) {
                            Some(v) => decode_array(v, "spans")?
                                .iter()
                                .map(decode_span)
                                .collect::<Result<Vec<_>, _>>()?,
                            None => Vec::new(),
                        };
                        Ok(OtlpScopeSpans { scope, spans })
                    })
                    .collect::<Result<Vec<_>, CodecError>>()?,
                None => Vec::new(),
            };
            Ok(OtlpResourceSpans {
                resource,
                scope_spans,
            })
        })
        .collect::<Result<Vec<_>, CodecError>>()?;
    Ok(OtlpTraceRequest { resource_spans })
}

// ---------------------------------------------------------------------------
// OTLP attribute formatting (`OTLPValues`)
// ---------------------------------------------------------------------------

pub const MAX_VALUE_LENGTH: usize = 256;
pub const MAX_ATTRIBUTES: usize = 64;

pub fn truncate_chars(text: &str, limit: usize) -> String {
    text.chars().take(limit).collect()
}

pub fn value_to_string(value: &OtlpAnyValue, limit: usize) -> String {
    let text = match value {
        OtlpAnyValue::StringValue(s) => s.clone(),
        OtlpAnyValue::BoolValue(b) => {
            if *b {
                "true".to_owned()
            } else {
                "false".to_owned()
            }
        }
        OtlpAnyValue::IntValue(i) => i.to_string(),
        OtlpAnyValue::DoubleValue(d) => format_number(*d),
        OtlpAnyValue::BytesValue(b) => hex_string(b),
        OtlpAnyValue::ArrayValue(values) => {
            let inner: Vec<String> = values
                .iter()
                .take(32)
                .map(|v| value_to_string(v, limit))
                .collect();
            format!("[{}]", inner.join(","))
        }
        OtlpAnyValue::KvlistValue(values) => {
            let inner: Vec<String> = values
                .iter()
                .take(32)
                .map(|kv| format!("{}={}", kv.key, value_to_string(&kv.value, limit)))
                .collect();
            format!("{{{}}}", inner.join(","))
        }
        OtlpAnyValue::Empty => String::new(),
    };
    if text.chars().count() > limit {
        let mut truncated: String = text.chars().take(limit).collect();
        truncated.push('…');
        truncated
    } else {
        text
    }
}

pub fn attributes_map(list: &[OtlpKeyValue]) -> BTreeMap<String, String> {
    let mut result = BTreeMap::new();
    for pair in list.iter().take(MAX_ATTRIBUTES) {
        if pair.key.is_empty() {
            continue;
        }
        result.insert(
            truncate_chars(&pair.key, MAX_VALUE_LENGTH),
            value_to_string(&pair.value, MAX_VALUE_LENGTH),
        );
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_camel_and_snake_case_metrics_and_enums() {
        let body = br#"{
            "resource_metrics": [{
                "futureField": 1,
                "resource": {"attributes": [{"key": "service.name", "value": {"string_value": "svc"}}]},
                "scope_metrics": [{
                    "scope": {"name": "lib"},
                    "metrics": [
                        {
                            "name": "s",
                            "sum": {
                                "aggregation_temporality": "AGGREGATION_TEMPORALITY_DELTA",
                                "is_monotonic": true,
                                "data_points": [{"as_int": "7", "time_unix_nano": "2000", "start_time_unix_nano": 1000}]
                            }
                        },
                        {
                            "name": "sm",
                            "summary": {
                                "dataPoints": [{
                                    "timeUnixNano": "3000",
                                    "count": "4",
                                    "sum": "12.5",
                                    "quantile_values": [{"quantile": 0.5, "value": 3.0}]
                                }]
                            }
                        }
                    ]
                }]
            }]
        }"#;
        let OtlpExport::Metrics(req) = decode(body, TelemetrySignal::Metrics).unwrap() else {
            panic!("expected metrics");
        };
        let metrics = &req.resource_metrics[0].scope_metrics[0].metrics;
        assert_eq!(metrics.len(), 2);
        match &metrics[0].data {
            Some(OtlpMetricData::Sum(sum)) => {
                assert_eq!(
                    sum.aggregation_temporality,
                    OtlpAggregationTemporality::Delta
                );
                assert!(sum.is_monotonic);
                assert_eq!(sum.data_points[0].start_time_unix_nano, 1000);
                assert_eq!(sum.data_points[0].time_unix_nano, 2000);
                assert_eq!(sum.data_points[0].value, Some(OtlpNumberValue::AsInt(7)));
            }
            other => panic!("unexpected sum: {other:?}"),
        }
        match &metrics[1].data {
            Some(OtlpMetricData::Summary(summary)) => {
                assert_eq!(summary.data_points[0].count, 4);
                assert_eq!(summary.data_points[0].sum, 12.5);
                assert_eq!(summary.data_points[0].quantile_values[0].quantile, 0.5);
            }
            other => panic!("unexpected summary: {other:?}"),
        }
    }

    #[test]
    fn decodes_base64_and_hex_trace_and_span_ids_and_bytes_value() {
        // 16 bytes 0x01..=0x10 in base64: "AQIDBAUGBwgJCgsMDQ4PEA=="
        // 8 bytes 0x01..=0x08 in base64: "AQIDBAUGBwg="
        let body = br#"{
            "resourceSpans": [{
                "scopeSpans": [{
                    "spans": [{
                        "traceId": "AQIDBAUGBwgJCgsMDQ4PEA==",
                        "spanId": "AQIDBAUGBwg=",
                        "parentSpanId": "0102030405060708",
                        "name": "op",
                        "kind": "SPAN_KIND_CLIENT",
                        "status": {"code": "STATUS_CODE_ERROR", "message": "boom"},
                        "events": [{}, {}],
                        "attributes": [{"key": "raw", "value": {"bytesValue": "AQID"}}]
                    }]
                }]
            }]
        }"#;
        let OtlpExport::Traces(req) = decode(body, TelemetrySignal::Traces).unwrap() else {
            panic!("expected traces");
        };
        let span = &req.resource_spans[0].scope_spans[0].spans[0];
        assert_eq!(
            hex_string(&span.trace_id),
            "0102030405060708090a0b0c0d0e0f10"
        );
        assert_eq!(hex_string(&span.span_id), "0102030405060708");
        assert_eq!(hex_string(&span.parent_span_id), "0102030405060708");
        assert_eq!(span.kind, OtlpSpanKind::Client);
        assert_eq!(span.status.code, OtlpStatusCode::Error);
        assert_eq!(span.event_count, 2);
        let attrs = attributes_map(&span.attributes);
        assert_eq!(attrs.get("raw").map(String::as_str), Some("010203"));
    }

    #[test]
    fn malformed_bodies_rejected() {
        for body in ["", "[]", "{", r#"{"resourceMetrics":5}"#] {
            assert!(
                decode(body.as_bytes(), TelemetrySignal::Metrics).is_err(),
                "{body}"
            );
        }
    }

    #[test]
    fn response_bodies_match_otlp_json() {
        assert_eq!(success_body(TelemetrySignal::Metrics, 0, ""), b"{}");
        assert_eq!(
            String::from_utf8(success_body(TelemetrySignal::Metrics, 1, "bad")).unwrap(),
            r#"{"partialSuccess":{"errorMessage":"bad","rejectedDataPoints":"1"}}"#
        );
        assert_eq!(
            String::from_utf8(status_body(8, "too large")).unwrap(),
            r#"{"code":8,"message":"too large"}"#
        );
    }
}
