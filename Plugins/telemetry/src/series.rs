//! Per-series state, temporality folds, distribution merging and Prometheus
//! `histogram_quantile` interpolation, log/span entry projections, and exact
//! `/api/telemetry` JSON serialization.

use std::collections::BTreeMap;

use serde_json::{Map, Number, Value};

use crate::codec::{
    MAX_VALUE_LENGTH, OtlpAggregationTemporality, OtlpLogRecord, OtlpSpan, OtlpSpanKind,
    OtlpStatusCode, attributes_map, hex_string, truncate_chars, value_to_string,
};
use crate::query::Field;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SeriesKind {
    Gauge,
    Sum,
    Histogram,
    ExponentialHistogram,
    Summary,
}

impl SeriesKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Gauge => "gauge",
            Self::Sum => "sum",
            Self::Histogram => "histogram",
            Self::ExponentialHistogram => "exponential_histogram",
            Self::Summary => "summary",
        }
    }

    pub fn is_distribution(self) -> bool {
        matches!(
            self,
            Self::Histogram | Self::ExponentialHistogram | Self::Summary
        )
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Temporality {
    Cumulative,
    Delta,
    Unspecified,
}

impl Temporality {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Cumulative => "cumulative",
            Self::Delta => "delta",
            Self::Unspecified => "unspecified",
        }
    }
}

impl From<OtlpAggregationTemporality> for Temporality {
    fn from(value: OtlpAggregationTemporality) -> Self {
        match value {
            OtlpAggregationTemporality::Cumulative => Self::Cumulative,
            OtlpAggregationTemporality::Delta => Self::Delta,
            OtlpAggregationTemporality::Unspecified => Self::Unspecified,
        }
    }
}

/// Observations between `lower` (exclusive) and `upper` (inclusive).
#[derive(Debug, Clone, PartialEq)]
pub struct Bucket {
    pub lower: f64,
    pub upper: f64,
    pub count: f64,
}

fn canonical_bits(v: f64) -> u64 {
    if v == 0.0 {
        0.0_f64.to_bits()
    } else {
        v.to_bits()
    }
}

/// A histogram's or summary's observations over some span of time.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Distribution {
    pub count: f64,
    pub sum: Option<f64>,
    pub min: Option<f64>,
    pub max: Option<f64>,
    pub buckets: Vec<Bucket>,
    /// A summary's reported quantiles, 0..=1 -> value.
    pub quantiles: BTreeMap<u64, (f64, f64)>,
}

impl Distribution {
    pub fn mean(&self) -> Option<f64> {
        if self.count > 0.0 {
            self.sum.map(|s| s / self.count)
        } else {
            None
        }
    }

    pub fn insert_quantile(&mut self, quantile: f64, value: f64) {
        self.quantiles
            .insert(canonical_bits(quantile), (quantile, value));
    }

    pub fn quantile_exact(&self, q: f64) -> Option<f64> {
        self.quantiles.get(&canonical_bits(q)).map(|&(_, v)| v)
    }

    /// Observations since `earlier`: bucket by bucket when both have the same
    /// bucket bounds, count and sum alone otherwise. `None` when count went
    /// down (a reset rather than a window).
    pub fn subtracting(&self, earlier: &Self) -> Option<Self> {
        if self.count < earlier.count {
            return None;
        }
        let mut window = Self {
            count: self.count - earlier.count,
            sum: self
                .sum
                .and_then(|current| earlier.sum.map(|past| current - past)),
            min: self.min,
            max: self.max,
            buckets: Vec::new(),
            quantiles: self.quantiles.clone(),
        };
        let same_buckets = self.buckets.len() == earlier.buckets.len()
            && self
                .buckets
                .iter()
                .zip(&earlier.buckets)
                .all(|(a, b)| a.lower == b.lower && a.upper == b.upper);
        if same_buckets {
            window.buckets = self
                .buckets
                .iter()
                .zip(&earlier.buckets)
                .map(|(current, past)| Bucket {
                    lower: current.lower,
                    upper: current.upper,
                    count: (current.count - past.count).max(0.0),
                })
                .collect();
        }
        Some(window)
    }

    /// Merge several windows as one: counts and sums add, and buckets with the
    /// same bounds merge.
    pub fn merged(parts: &[&Self]) -> Self {
        let mut result = Self::default();
        let mut buckets: BTreeMap<(u64, u64), Bucket> = BTreeMap::new();
        for part in parts {
            result.count += part.count;
            if let Some(s) = part.sum {
                result.sum = Some(result.sum.unwrap_or(0.0) + s);
            }
            if let Some(m) = part.min {
                result.min = Some(result.min.map_or(m, |cur| cur.min(m)));
            }
            if let Some(m) = part.max {
                result.max = Some(result.max.map_or(m, |cur| cur.max(m)));
            }
            for bucket in &part.buckets {
                let key = (canonical_bits(bucket.lower), canonical_bits(bucket.upper));
                buckets
                    .entry(key)
                    .and_modify(|existing| existing.count += bucket.count)
                    .or_insert_with(|| Bucket {
                        lower: bucket.lower,
                        upper: bucket.upper,
                        count: bucket.count,
                    });
            }
        }
        let mut merged_buckets: Vec<Bucket> = buckets.into_values().collect();
        merged_buckets.sort_by(|a, b| {
            a.upper
                .total_cmp(&b.upper)
                .then_with(|| a.lower.total_cmp(&b.lower))
        });
        result.buckets = merged_buckets;
        result
    }

    /// The `p`th percentile (`0 < p < 100`), interpolated linearly inside the
    /// bucket that holds it, matching Prometheus's `histogram_quantile`.
    pub fn percentile(&self, p: f64) -> Option<f64> {
        let mut ordered: Vec<&Bucket> = self.buckets.iter().filter(|b| b.count > 0.0).collect();
        ordered.sort_by(|a, b| {
            a.upper
                .total_cmp(&b.upper)
                .then_with(|| a.lower.total_cmp(&b.lower))
        });
        let total: f64 = ordered.iter().map(|b| b.count).sum();
        if total <= 0.0 {
            return None;
        }
        let rank = (p / 100.0) * total;
        let mut below = 0.0;
        for bucket in ordered {
            if below + bucket.count < rank {
                below += bucket.count;
                continue;
            }
            let mut lower = bucket.lower;
            let mut upper = bucket.upper;
            if !lower.is_finite() {
                lower = self.min.map_or(upper, |m| m.min(upper));
            }
            if !upper.is_finite() {
                upper = self.max.map_or(lower, |m| m.max(lower));
            }
            let mut value = lower + (upper - lower) * ((rank - below) / bucket.count);
            if let Some(m) = self.min {
                value = value.max(m);
            }
            if let Some(m) = self.max {
                value = value.min(m);
            }
            return Some(value);
        }
        self.max
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Point {
    pub start_ns: u64,
    pub time_ns: u64,
    pub value: f64,
    pub distribution: Option<Distribution>,
}

#[derive(Debug, Clone)]
pub struct TelemetrySeries {
    pub id: String,
    pub metric: String,
    pub kind: SeriesKind,
    pub temporality: Temporality,
    pub monotonic: bool,
    pub unit: String,
    pub summary: String,
    pub resource: BTreeMap<String, String>,
    pub scope: String,
    pub attributes: BTreeMap<String, String>,
    /// Resource attributes overridden by scope attributes overridden by point attributes.
    pub lookup: BTreeMap<String, String>,

    pub latest: Option<Point>,
    pub previous: Option<Point>,
    pub total: Option<f64>,
    pub count_total: Option<f64>,
    pub sum_total: Option<f64>,
    pub increment: Option<f64>,
    pub window: Option<Distribution>,
    pub interval_seconds: Option<f64>,
    pub history: Vec<f64>,
    pub received_at: f64,
    pub received_wall_ms: i64,
    pub sequence: u64,
    pub updates: usize,
    offset_value: f64,
    offset_count: f64,
    offset_sum: f64,
}

impl TelemetrySeries {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        id: String,
        metric: String,
        kind: SeriesKind,
        temporality: Temporality,
        monotonic: bool,
        unit: String,
        summary: String,
        resource: BTreeMap<String, String>,
        scope: String,
        attributes: BTreeMap<String, String>,
        lookup: BTreeMap<String, String>,
    ) -> Self {
        Self {
            id,
            metric,
            kind,
            temporality,
            monotonic,
            unit,
            summary,
            resource,
            scope,
            attributes,
            lookup,
            latest: None,
            previous: None,
            total: None,
            count_total: None,
            sum_total: None,
            increment: None,
            window: None,
            interval_seconds: None,
            history: Vec::new(),
            received_at: 0.0,
            received_wall_ms: 0,
            sequence: 0,
            updates: 0,
            offset_value: 0.0,
            offset_count: 0.0,
            offset_sum: 0.0,
        }
    }

    pub fn identity(
        metric: &str,
        resource: &BTreeMap<String, String>,
        scope: &str,
        scope_attributes: &BTreeMap<String, String>,
        attributes: &BTreeMap<String, String>,
    ) -> String {
        fn encode(pairs: &BTreeMap<String, String>) -> String {
            pairs
                .iter()
                .map(|(k, v)| format!("{k}\u{1}{v}"))
                .collect::<Vec<_>>()
                .join("\u{2}")
        }
        [
            metric,
            &encode(resource),
            scope,
            &encode(scope_attributes),
            &encode(attributes),
        ]
        .join("\u{0}")
    }

    fn seconds(nanoseconds: u64) -> f64 {
        nanoseconds as f64 / 1_000_000_000.0
    }

    fn own_interval(point: &Point) -> Option<f64> {
        if point.start_ns > 0 && point.start_ns < point.time_ns {
            Some(Self::seconds(point.time_ns - point.start_ns))
        } else {
            None
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn ingest(
        &mut self,
        point: Point,
        kind: SeriesKind,
        temporality: Temporality,
        monotonic: bool,
        unit: &str,
        summary: &str,
        now: f64,
        wall_ms: i64,
        sequence: u64,
        max_points: usize,
    ) {
        if kind != self.kind || temporality != self.temporality || monotonic != self.monotonic {
            *self = Self::new(
                self.id.clone(),
                self.metric.clone(),
                kind,
                temporality,
                monotonic,
                unit.to_owned(),
                summary.to_owned(),
                self.resource.clone(),
                self.scope.clone(),
                self.attributes.clone(),
                self.lookup.clone(),
            );
        }
        if !unit.is_empty() {
            self.unit = unit.to_owned();
        }
        if !summary.is_empty() {
            self.summary = summary.to_owned();
        }
        if let Some(latest) = &self.latest
            && point.time_ns <= latest.time_ns
        {
            return;
        }
        self.received_at = now;
        self.received_wall_ms = wall_ms;
        self.sequence = sequence;
        self.updates += 1;

        let prior = self.latest.clone();
        match kind {
            SeriesKind::Gauge => {
                self.increment = None;
                self.interval_seconds = prior
                    .as_ref()
                    .map(|p| Self::seconds(point.time_ns - p.time_ns));
                self.append_history(point.value, max_points);
            }
            SeriesKind::Sum if temporality == Temporality::Delta => {
                self.increment = Some(point.value);
                self.total = Some(self.total.unwrap_or(0.0) + point.value);
                self.interval_seconds = Self::own_interval(&point).or_else(|| {
                    prior
                        .as_ref()
                        .map(|p| Self::seconds(point.time_ns - p.time_ns))
                });
                self.append_history(point.value, max_points);
            }
            SeriesKind::Sum => {
                if let Some(prior_pt) = &prior {
                    let reset = (point.start_ns != 0
                        && prior_pt.start_ns != 0
                        && point.start_ns != prior_pt.start_ns)
                        || (self.monotonic && point.value < prior_pt.value);
                    if reset {
                        self.offset_value += prior_pt.value;
                        self.increment = Some(point.value);
                        self.interval_seconds = Self::own_interval(&point);
                    } else {
                        self.increment = Some(point.value - prior_pt.value);
                        self.interval_seconds =
                            Some(Self::seconds(point.time_ns - prior_pt.time_ns));
                    }
                    self.append_history(self.increment.unwrap_or(0.0), max_points);
                } else {
                    self.increment = None;
                    self.interval_seconds = None;
                }
                self.total = Some(self.offset_value + point.value);
            }
            SeriesKind::Histogram | SeriesKind::ExponentialHistogram | SeriesKind::Summary => {
                let Some(current) = point.distribution.clone() else {
                    return;
                };
                if temporality == Temporality::Delta {
                    self.window = Some(current.clone());
                    self.count_total = Some(self.count_total.unwrap_or(0.0) + current.count);
                    if let Some(s) = current.sum {
                        self.sum_total = Some(self.sum_total.unwrap_or(0.0) + s);
                    }
                    self.interval_seconds = Self::own_interval(&point).or_else(|| {
                        prior
                            .as_ref()
                            .map(|p| Self::seconds(point.time_ns - p.time_ns))
                    });
                    self.append_history(current.count, max_points);
                } else {
                    if let Some(prior_pt) = &prior
                        && let Some(earlier) = &prior_pt.distribution
                    {
                        let restarted = point.start_ns != 0
                            && prior_pt.start_ns != 0
                            && point.start_ns != prior_pt.start_ns;
                        if !restarted && let Some(diff) = current.subtracting(earlier) {
                            self.window = Some(diff);
                            self.interval_seconds =
                                Some(Self::seconds(point.time_ns - prior_pt.time_ns));
                        } else {
                            self.offset_count += earlier.count;
                            self.offset_sum += earlier.sum.unwrap_or(0.0);
                            self.window = Some(current.clone());
                            self.interval_seconds = Self::own_interval(&point);
                        }
                        self.append_history(
                            self.window.as_ref().map_or(0.0, |w| w.count),
                            max_points,
                        );
                    } else {
                        self.window = Some(current.clone());
                        self.interval_seconds = None;
                    }
                    self.count_total = Some(self.offset_count + current.count);
                    self.sum_total = current.sum.map(|s| self.offset_sum + s);
                }
                self.increment = self.window.as_ref().map(|w| w.count);
            }
        }
        self.previous = prior;
        self.latest = Some(point);
    }

    fn append_history(&mut self, value: f64, limit: usize) {
        self.history.push(value);
        self.trim_history(limit);
    }

    pub fn trim_history(&mut self, limit: usize) {
        if self.history.len() > limit {
            let drop_count = self.history.len() - limit;
            self.history.drain(..drop_count);
        }
    }

    /// Two and a half reporting intervals (at least 10 s; a minute when
    /// unknown) after the latest point arrived.
    pub fn quiet_at(&self) -> Option<f64> {
        self.latest.as_ref()?;
        Some(self.received_at + 10.0_f64.max(2.5 * self.interval_seconds.unwrap_or(60.0)))
    }

    pub fn is_quiet(&self, now: f64) -> bool {
        self.quiet_at().is_some_and(|q| now >= q)
    }

    pub fn rate(&self, now: f64) -> Option<f64> {
        let latest = self.latest.as_ref()?;
        if self.is_quiet(now) {
            return Some(0.0);
        }
        let interval = self.interval_seconds?;
        if interval <= 0.0 {
            return None;
        }
        match self.kind {
            SeriesKind::Gauge => self
                .previous
                .as_ref()
                .map(|p| (latest.value - p.value) / interval),
            SeriesKind::Sum => self.increment.map(|inc| inc / interval),
            SeriesKind::Histogram | SeriesKind::ExponentialHistogram | SeriesKind::Summary => {
                self.window.as_ref().map(|w| w.count / interval)
            }
        }
    }

    pub fn aggregate(field: Field, group: &[&Self], now: f64) -> Option<f64> {
        let first = *group.first()?;
        fn added(values: impl Iterator<Item = Option<f64>>) -> Option<f64> {
            let mut sum = 0.0;
            let mut any = false;
            for v in values.flatten() {
                sum += v;
                any = true;
            }
            any.then_some(sum)
        }
        if first.kind.is_distribution() {
            return match field {
                Field::Latest | Field::Mean => {
                    let windows: Vec<&Distribution> = group
                        .iter()
                        .filter_map(|s| s.window.as_ref())
                        .filter(|w| w.sum.is_some())
                        .collect();
                    Distribution::merged(&windows).mean()
                }
                Field::Rate => added(group.iter().map(|s| s.rate(now))),
                Field::Total => None,
                Field::Count => added(group.iter().map(|s| s.count_total)),
                Field::Sum => added(group.iter().map(|s| s.sum_total)),
                Field::Min => group
                    .iter()
                    .filter_map(|s| {
                        s.window
                            .as_ref()
                            .and_then(|w| w.min)
                            .or_else(|| s.latest.as_ref()?.distribution.as_ref()?.min)
                    })
                    .reduce(|a, b| if b < a { b } else { a }),
                Field::Max => group
                    .iter()
                    .filter_map(|s| {
                        s.window
                            .as_ref()
                            .and_then(|w| w.max)
                            .or_else(|| s.latest.as_ref()?.distribution.as_ref()?.max)
                    })
                    .reduce(|a, b| if b > a { b } else { a }),
                Field::Percentile(p) => {
                    if first.kind == SeriesKind::Summary {
                        if group.len() != 1 {
                            return None;
                        }
                        let quantiles = &first.latest.as_ref()?.distribution.as_ref()?.quantiles;
                        return quantiles
                            .values()
                            .find(|&&(q, _)| (q - p / 100.0).abs() < 1e-9)
                            .map(|&(_, v)| v);
                    }
                    let windows: Vec<&Distribution> =
                        group.iter().filter_map(|s| s.window.as_ref()).collect();
                    Distribution::merged(&windows).percentile(p)
                }
            };
        }

        let gauges: Vec<f64> = group
            .iter()
            .filter(|s| s.kind == SeriesKind::Gauge)
            .flat_map(|s| s.history.iter().copied())
            .collect();
        match field {
            Field::Latest => added(group.iter().map(|s| s.latest.as_ref().map(|p| p.value))),
            Field::Rate => added(group.iter().map(|s| s.rate(now))),
            Field::Total => added(
                group
                    .iter()
                    .filter(|s| s.kind == SeriesKind::Sum)
                    .map(|s| s.total),
            ),
            Field::Min => gauges
                .iter()
                .copied()
                .reduce(|a, b| if b < a { b } else { a }),
            Field::Max => gauges
                .iter()
                .copied()
                .reduce(|a, b| if b > a { b } else { a }),
            Field::Mean => {
                if gauges.is_empty() {
                    None
                } else {
                    Some(gauges.iter().sum::<f64>() / gauges.len() as f64)
                }
            }
            Field::Count | Field::Sum | Field::Percentile(_) => None,
        }
    }

    /// Exact JSON object shape for `/api/telemetry`.
    pub fn json_object(&self, now: f64) -> Value {
        let single = [self];
        let mut object = Map::new();
        object.insert("attributes".to_owned(), string_map_json(&self.attributes));
        object.insert("resource".to_owned(), string_map_json(&self.resource));
        object.insert("scope".to_owned(), Value::String(self.scope.clone()));
        object.insert(
            "latest".to_owned(),
            json_number(Self::aggregate(Field::Latest, &single, now)),
        );
        object.insert("rate".to_owned(), json_number(self.rate(now)));
        object.insert("total".to_owned(), json_number(self.total));
        object.insert(
            "history".to_owned(),
            Value::Array(
                self.history
                    .iter()
                    .copied()
                    .filter(|v| v.is_finite())
                    .filter_map(Number::from_f64)
                    .map(Value::Number)
                    .collect(),
            ),
        );
        object.insert(
            "updated_ms".to_owned(),
            Value::Number(self.received_wall_ms.into()),
        );
        object.insert(
            "time_ms".to_owned(),
            json_number(self.latest.as_ref().map(|p| p.time_ns as f64 / 1_000_000.0)),
        );
        object.insert("quiet".to_owned(), Value::Bool(self.is_quiet(now)));
        object.insert(
            "updates".to_owned(),
            Value::Number((self.updates as u64).into()),
        );

        if self.kind.is_distribution() {
            object.insert("count".to_owned(), json_number(self.count_total));
            object.insert("sum".to_owned(), json_number(self.sum_total));
            object.insert(
                "mean".to_owned(),
                json_number(self.window.as_ref().and_then(Distribution::mean)),
            );
            object.insert(
                "min".to_owned(),
                json_number(Self::aggregate(Field::Min, &single, now)),
            );
            object.insert(
                "max".to_owned(),
                json_number(Self::aggregate(Field::Max, &single, now)),
            );
            for p in [50.0, 90.0, 99.0] {
                object.insert(
                    format!("p{}", p as u32),
                    json_number(Self::aggregate(Field::Percentile(p), &single, now)),
                );
            }
        }
        Value::Object(object)
    }
}

pub fn json_number(value: Option<f64>) -> Value {
    value
        .filter(|v| v.is_finite())
        .and_then(Number::from_f64)
        .map(Value::Number)
        .unwrap_or(Value::Null)
}

pub fn string_map_json(map: &BTreeMap<String, String>) -> Value {
    let mut obj = Map::new();
    for (k, v) in map {
        obj.insert(k.clone(), Value::String(v.clone()));
    }
    Value::Object(obj)
}

/// One received log record as `/api/telemetry` lists it.
#[derive(Debug, Clone)]
pub struct TelemetryLogEntry {
    pub time_ms: f64,
    pub severity_number: i32,
    pub severity: String,
    pub body: String,
    pub attributes: BTreeMap<String, String>,
    pub service: String,
    pub scope: String,
    pub trace_id: String,
    pub span_id: String,
    pub event: String,
}

impl TelemetryLogEntry {
    pub const MAX_BODY_LENGTH: usize = 4096;

    pub fn from_record(
        record: &OtlpLogRecord,
        service: String,
        scope: String,
        received_ms: i64,
    ) -> Self {
        let time = if record.time_unix_nano != 0 {
            record.time_unix_nano
        } else {
            record.observed_time_unix_nano
        };
        let time_ms = if time != 0 {
            time as f64 / 1_000_000.0
        } else {
            received_ms as f64
        };
        let severity = if record.severity_text.is_empty() {
            Self::severity_name(record.severity_number).to_owned()
        } else {
            truncate_chars(&record.severity_text, 32)
        };
        let body = record
            .body
            .as_ref()
            .map(|b| value_to_string(b, Self::MAX_BODY_LENGTH))
            .unwrap_or_default();
        let trace_id = if record.trace_id.len() == 16 {
            hex_string(&record.trace_id)
        } else {
            String::new()
        };
        let span_id = if record.span_id.len() == 8 {
            hex_string(&record.span_id)
        } else {
            String::new()
        };
        Self {
            time_ms,
            severity_number: record.severity_number,
            severity,
            body,
            attributes: attributes_map(&record.attributes),
            service,
            scope,
            trace_id,
            span_id,
            event: truncate_chars(&record.event_name, 256),
        }
    }

    pub fn severity_name(number: i32) -> &'static str {
        match number {
            1..=4 => "TRACE",
            5..=8 => "DEBUG",
            9..=12 => "INFO",
            13..=16 => "WARN",
            17..=20 => "ERROR",
            21..=24 => "FATAL",
            _ => "",
        }
    }

    pub fn json_object(&self) -> Value {
        let mut obj = Map::new();
        obj.insert("time_ms".to_owned(), json_number(Some(self.time_ms)));
        obj.insert("severity".to_owned(), Value::String(self.severity.clone()));
        obj.insert(
            "severity_number".to_owned(),
            Value::Number(self.severity_number.into()),
        );
        obj.insert("body".to_owned(), Value::String(self.body.clone()));
        obj.insert("attributes".to_owned(), string_map_json(&self.attributes));
        obj.insert("service".to_owned(), Value::String(self.service.clone()));
        obj.insert("scope".to_owned(), Value::String(self.scope.clone()));
        obj.insert("trace_id".to_owned(), Value::String(self.trace_id.clone()));
        obj.insert("span_id".to_owned(), Value::String(self.span_id.clone()));
        obj.insert("event".to_owned(), Value::String(self.event.clone()));
        Value::Object(obj)
    }
}

/// One received span as `/api/telemetry` lists it.
#[derive(Debug, Clone)]
pub struct TelemetrySpanEntry {
    pub trace_id: String,
    pub span_id: String,
    pub parent_span_id: String,
    pub name: String,
    pub kind: &'static str,
    pub start_ns: u64,
    pub end_ns: u64,
    pub status: &'static str,
    pub status_message: String,
    pub attributes: BTreeMap<String, String>,
    pub events: usize,
    pub service: String,
    pub scope: String,
}

impl TelemetrySpanEntry {
    pub fn from_span(span: &OtlpSpan, service: String, scope: String) -> Option<Self> {
        if span.trace_id.len() != 16
            || span.span_id.len() != 8
            || !span.trace_id.iter().any(|&b| b != 0)
            || !span.span_id.iter().any(|&b| b != 0)
        {
            return None;
        }
        let parent_span_id = if span.parent_span_id.len() == 8 {
            hex_string(&span.parent_span_id)
        } else {
            String::new()
        };
        let kind = match span.kind {
            OtlpSpanKind::Internal => "internal",
            OtlpSpanKind::Server => "server",
            OtlpSpanKind::Client => "client",
            OtlpSpanKind::Producer => "producer",
            OtlpSpanKind::Consumer => "consumer",
            OtlpSpanKind::Unspecified => "unspecified",
        };
        let status = match span.status.code {
            OtlpStatusCode::Ok => "ok",
            OtlpStatusCode::Error => "error",
            OtlpStatusCode::Unset => "unset",
        };
        Some(Self {
            trace_id: hex_string(&span.trace_id),
            span_id: hex_string(&span.span_id),
            parent_span_id,
            name: truncate_chars(&span.name, 256),
            kind,
            start_ns: span.start_time_unix_nano,
            end_ns: span.end_time_unix_nano.max(span.start_time_unix_nano),
            status,
            status_message: truncate_chars(&span.status.message, MAX_VALUE_LENGTH),
            attributes: attributes_map(&span.attributes),
            events: span.event_count,
            service,
            scope,
        })
    }

    pub fn json_object(&self) -> Value {
        let mut obj = Map::new();
        obj.insert("trace_id".to_owned(), Value::String(self.trace_id.clone()));
        obj.insert("span_id".to_owned(), Value::String(self.span_id.clone()));
        obj.insert(
            "parent_span_id".to_owned(),
            Value::String(self.parent_span_id.clone()),
        );
        obj.insert("name".to_owned(), Value::String(self.name.clone()));
        obj.insert("kind".to_owned(), Value::String(self.kind.to_owned()));
        obj.insert(
            "start_ms".to_owned(),
            json_number(Some(self.start_ns as f64 / 1_000_000.0)),
        );
        obj.insert(
            "duration_ms".to_owned(),
            json_number(Some((self.end_ns - self.start_ns) as f64 / 1_000_000.0)),
        );
        obj.insert("status".to_owned(), Value::String(self.status.to_owned()));
        obj.insert(
            "status_message".to_owned(),
            Value::String(self.status_message.clone()),
        );
        obj.insert("attributes".to_owned(), string_map_json(&self.attributes));
        obj.insert(
            "events".to_owned(),
            Value::Number((self.events as u64).into()),
        );
        obj.insert("service".to_owned(), Value::String(self.service.clone()));
        obj.insert("scope".to_owned(), Value::String(self.scope.clone()));
        Value::Object(obj)
    }
}
