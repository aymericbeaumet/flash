//! Bounded in-memory telemetry store: metric series with LRU eviction,
//! per-series history rings, fixed-capacity log and span rings, local metric
//! recording, and exact `/api/telemetry` snapshot generation.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{Map, Value};

use crate::codec::{
    OtlpExponentialHistogramDataPoint, OtlpExport, OtlpHistogramDataPoint, OtlpKeyValue,
    OtlpLogsRequest, OtlpMetric, OtlpMetricData, OtlpMetricsRequest, OtlpNumberDataPoint,
    OtlpNumberValue, OtlpSummaryDataPoint, OtlpTraceRequest, TelemetrySignal, attributes_map,
};
use crate::query::{TelemetryQuery, format_number};
use crate::series::{
    Bucket, Distribution, Point, SeriesKind, TelemetryLogEntry, TelemetrySeries,
    TelemetrySpanEntry, Temporality,
};

pub const DEFAULT_MAX_SERIES: usize = 1000;
pub const DEFAULT_MAX_POINTS: usize = 60;
pub const DEFAULT_MAX_LOGS: usize = 1000;
pub const DEFAULT_MAX_SPANS: usize = 1000;

pub const RECORDED_SCOPE: &str = "flash.metrics.record";
pub const DEFAULT_HISTOGRAM_BOUNDS: [f64; 15] = [
    0.0, 5.0, 10.0, 25.0, 50.0, 75.0, 100.0, 250.0, 500.0, 750.0, 1000.0, 2500.0, 5000.0, 7500.0,
    10000.0,
];

const NO_RECORDED_VALUE_FLAG: u32 = 1;

static MONOTONIC_ORIGIN: OnceLock<Instant> = OnceLock::new();

pub fn default_monotonic_clock() -> f64 {
    let origin = MONOTONIC_ORIGIN.get_or_init(Instant::now);
    1_000.0 + origin.elapsed().as_secs_f64()
}

pub fn default_wall_clock_ns() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos() as u64
}

pub type MonotonicClock = Arc<dyn Fn() -> f64 + Send + Sync>;
pub type WallClockNs = Arc<dyn Fn() -> u64 + Send + Sync>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Limits {
    pub max_series: usize,
    pub max_points: usize,
    pub max_logs: usize,
    pub max_spans: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            max_series: DEFAULT_MAX_SERIES,
            max_points: DEFAULT_MAX_POINTS,
            max_logs: DEFAULT_MAX_LOGS,
            max_spans: DEFAULT_MAX_SPANS,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Counters {
    pub requests: BTreeMap<TelemetrySignal, usize>,
    pub accepted: BTreeMap<TelemetrySignal, usize>,
    pub rejected: BTreeMap<TelemetrySignal, usize>,
    pub evicted_series: usize,
    pub last_received_ms: Option<i64>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct IngestResult {
    pub accepted: usize,
    pub rejected: usize,
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IngestOutcome {
    pub result: IngestResult,
    pub touched_observed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CounterSnapshot {
    pub counters: Counters,
    pub series: usize,
    pub logs: usize,
    pub spans: usize,
    pub revision: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MetricKind {
    Gauge,
    Counter,
    Histogram,
}

impl MetricKind {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "gauge" => Some(Self::Gauge),
            "counter" => Some(Self::Counter),
            "histogram" => Some(Self::Histogram),
            _ => None,
        }
    }
}

#[derive(Debug, Clone)]
pub struct RecordInput {
    pub name: String,
    pub kind: MetricKind,
    pub value: f64,
    pub unit: String,
    pub summary: String,
    pub bounds: Option<Vec<f64>>,
    pub attributes: BTreeMap<String, String>,
    pub scope: String,
}

/// Fixed-capacity ring buffer that drops its oldest element when full.
#[derive(Debug, Clone)]
pub struct TelemetryRing<T> {
    storage: Vec<T>,
    head: usize,
    capacity: usize,
}

impl<T: Clone> TelemetryRing<T> {
    pub fn new(capacity: usize) -> Self {
        Self {
            storage: Vec::new(),
            head: 0,
            capacity,
        }
    }

    pub fn len(&self) -> usize {
        self.storage.len()
    }

    pub fn is_empty(&self) -> bool {
        self.storage.is_empty()
    }

    /// Oldest first.
    pub fn elements(&self) -> Vec<T> {
        if self.storage.is_empty() {
            return Vec::new();
        }
        let mut out = Vec::with_capacity(self.storage.len());
        out.extend_from_slice(&self.storage[self.head..]);
        out.extend_from_slice(&self.storage[..self.head]);
        out
    }

    pub fn append(&mut self, element: T) {
        if self.capacity == 0 {
            return;
        }
        if self.storage.len() < self.capacity {
            self.storage.push(element);
        } else {
            self.storage[self.head] = element;
            self.head = (self.head + 1) % self.capacity;
        }
    }

    pub fn resize(&mut self, next: usize) {
        let all = self.elements();
        let skip = all.len().saturating_sub(next);
        self.storage = all.into_iter().skip(skip).collect();
        self.capacity = next;
        self.head = 0;
    }

    pub fn clear(&mut self) {
        self.storage.clear();
        self.head = 0;
    }
}

pub struct TelemetryStore {
    limits: Limits,
    series: BTreeMap<String, TelemetrySeries>,
    series_by_metric: BTreeMap<String, BTreeSet<String>>,
    logs: TelemetryRing<TelemetryLogEntry>,
    spans: TelemetryRing<TelemetrySpanEntry>,
    counters: Counters,
    sequence: u64,
    revision: u64,
    observed_keys: BTreeSet<String>,
    observed_metrics: BTreeSet<String>,
    clock: MonotonicClock,
    wall_clock_ns: WallClockNs,
}

impl TelemetryStore {
    pub fn new(limits: Limits) -> Self {
        Self::with_clocks(
            limits,
            Arc::new(default_monotonic_clock),
            Arc::new(default_wall_clock_ns),
        )
    }

    pub fn with_clocks(limits: Limits, clock: MonotonicClock, wall_clock_ns: WallClockNs) -> Self {
        Self {
            logs: TelemetryRing::new(limits.max_logs),
            spans: TelemetryRing::new(limits.max_spans),
            limits,
            series: BTreeMap::new(),
            series_by_metric: BTreeMap::new(),
            counters: Counters::default(),
            sequence: 0,
            revision: 0,
            observed_keys: BTreeSet::new(),
            observed_metrics: BTreeSet::new(),
            clock,
            wall_clock_ns,
        }
    }

    pub fn limits(&self) -> Limits {
        self.limits
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }

    pub fn recorded_resource() -> BTreeMap<String, String> {
        BTreeMap::from([("service.name".to_owned(), "flash".to_owned())])
    }

    pub fn set_limits(&mut self, next: Limits) -> bool {
        if next == self.limits {
            return false;
        }
        self.limits = next;
        self.logs.resize(next.max_logs);
        self.spans.resize(next.max_spans);
        while self.series.len() > self.limits.max_series {
            self.evict_oldest();
        }
        for s in self.series.values_mut() {
            s.trim_history(next.max_points);
        }
        self.revision = self.revision.wrapping_add(1);
        true
    }

    pub fn reset(&mut self) {
        self.series.clear();
        self.series_by_metric.clear();
        self.logs.clear();
        self.spans.clear();
        self.counters = Counters::default();
        self.revision = self.revision.wrapping_add(1);
    }

    pub fn is_observed(&self, metric: &str) -> bool {
        self.observed_metrics.contains(metric)
    }

    pub fn has_observed_keys(&self) -> bool {
        !self.observed_keys.is_empty()
    }

    pub fn observe(&mut self, keys: impl IntoIterator<Item = String>) -> bool {
        let key_set: BTreeSet<String> = keys.into_iter().collect();
        let metrics: BTreeSet<String> = key_set
            .iter()
            .filter_map(|k| TelemetryQuery::parse(k).map(|q| q.metric))
            .collect();
        let changed = metrics != self.observed_metrics || key_set != self.observed_keys;
        self.observed_keys = key_set;
        self.observed_metrics = metrics;
        changed
    }

    pub fn observed_values(&self) -> BTreeMap<String, String> {
        let now = (self.clock)();
        self.values_at(&self.observed_keys, now)
    }

    pub fn values_for<'a>(
        &self,
        keys: impl IntoIterator<Item = &'a str>,
    ) -> BTreeMap<String, String> {
        let now = (self.clock)();
        let mut result = BTreeMap::new();
        for key in keys {
            if let Some(query) = TelemetryQuery::parse(key)
                && let Some(value) = self.value_at(&query, now)
            {
                let text = format_number(value);
                if !text.is_empty() {
                    result.insert(key.to_owned(), text);
                }
            }
        }
        result
    }

    fn values_at(&self, keys: &BTreeSet<String>, now: f64) -> BTreeMap<String, String> {
        let mut result = BTreeMap::new();
        for key in keys {
            if let Some(query) = TelemetryQuery::parse(key)
                && let Some(value) = self.value_at(&query, now)
            {
                let text = format_number(value);
                if !text.is_empty() {
                    result.insert(key.clone(), text);
                }
            }
        }
        result
    }

    pub fn value(&self, query: &TelemetryQuery) -> Option<f64> {
        let now = (self.clock)();
        self.value_at(query, now)
    }

    fn value_at(&self, query: &TelemetryQuery, now: f64) -> Option<f64> {
        let ids = self.series_by_metric.get(&query.metric)?;
        let matched: Vec<&TelemetrySeries> = ids
            .iter()
            .filter_map(|id| self.series.get(id))
            .filter(|s| query.matches(&s.lookup))
            .collect();
        let first = *matched.first()?;
        let distribution = first.kind.is_distribution();
        let group: Vec<&TelemetrySeries> = matched
            .into_iter()
            .filter(|s| s.kind.is_distribution() == distribution)
            .collect();
        TelemetrySeries::aggregate(query.field, &group, now)
    }

    /// Delay until the next observed series goes quiet, or `None` when none
    /// have a future quiet threshold.
    pub fn next_quiet_delay(&self) -> Option<Duration> {
        let now = (self.clock)();
        let mut next: Option<f64> = None;
        for metric in &self.observed_metrics {
            if let Some(ids) = self.series_by_metric.get(metric) {
                for id in ids {
                    if let Some(quiet_at) = self.series.get(id).and_then(TelemetrySeries::quiet_at)
                        && quiet_at > now
                    {
                        next = Some(next.map_or(quiet_at, |cur| cur.min(quiet_at)));
                    }
                }
            }
        }
        next.map(|target| Duration::from_secs_f64((target - now + 0.001).max(0.001)))
    }

    pub fn ingest(&mut self, export: &OtlpExport) -> IngestOutcome {
        let now = (self.clock)();
        let wall_ns = (self.wall_clock_ns)();
        let wall_ms = ((wall_ns + 500_000) / 1_000_000) as i64;
        let mut touched = BTreeSet::new();
        let (signal, result) = match export {
            OtlpExport::Metrics(req) => (
                TelemetrySignal::Metrics,
                self.ingest_metrics(req, now, wall_ms, &mut touched),
            ),
            OtlpExport::Logs(req) => (TelemetrySignal::Logs, self.ingest_logs(req, wall_ms)),
            OtlpExport::Traces(req) => (TelemetrySignal::Traces, self.ingest_traces(req)),
        };
        *self.counters.requests.entry(signal).or_insert(0) += 1;
        *self.counters.accepted.entry(signal).or_insert(0) += result.accepted;
        *self.counters.rejected.entry(signal).or_insert(0) += result.rejected;
        self.counters.last_received_ms = Some(wall_ms);
        self.revision = self.revision.wrapping_add(1);
        let touched_observed = touched.iter().any(|m| self.observed_metrics.contains(m));
        IngestOutcome {
            result,
            touched_observed,
        }
    }

    fn ingest_metrics(
        &mut self,
        request: &OtlpMetricsRequest,
        now: f64,
        wall_ms: i64,
        touched: &mut BTreeSet<String>,
    ) -> IngestResult {
        let mut result = IngestResult::default();
        let mut reasons: BTreeMap<&'static str, usize> = BTreeMap::new();
        let mut reject = |count: usize, reason: &'static str| {
            result.rejected += count;
            if count > 0 {
                *reasons.entry(reason).or_insert(0) += count;
            }
        };

        for rm in &request.resource_metrics {
            let resource = attributes_map(&rm.resource.attributes);
            for sm in &rm.scope_metrics {
                let scope_name = &sm.scope.name;
                let scope_attributes = attributes_map(&sm.scope.attributes);
                for metric in &sm.metrics {
                    let Some(batch) = TelemetryPointBatch::from_metric(metric) else {
                        reject(1, "a metric without data");
                        continue;
                    };
                    if metric.name.is_empty() || metric.name.len() > 255 {
                        reject(batch.points.len(), "a metric without a valid name");
                        continue;
                    }
                    for raw in batch.points {
                        let Some(point) = raw.point else {
                            reject(1, raw.problem.unwrap_or("an invalid data point"));
                            continue;
                        };
                        if raw.no_recorded_value {
                            result.accepted += 1;
                            continue;
                        }
                        self.upsert(
                            &metric.name,
                            &resource,
                            scope_name,
                            &scope_attributes,
                            attributes_map(raw.attributes),
                            point,
                            batch.kind,
                            batch.temporality,
                            batch.monotonic,
                            &metric.unit,
                            &metric.description,
                            now,
                            wall_ms,
                        );
                        touched.insert(metric.name.clone());
                        result.accepted += 1;
                    }
                }
            }
        }
        result.message = format_rejection_message(&reasons, "data point");
        result
    }

    fn ingest_logs(&mut self, request: &OtlpLogsRequest, wall_ms: i64) -> IngestResult {
        let mut result = IngestResult::default();
        for rl in &request.resource_logs {
            let resource = attributes_map(&rl.resource.attributes);
            let service = resource.get("service.name").cloned().unwrap_or_default();
            for sl in &rl.scope_logs {
                for record in &sl.log_records {
                    self.logs.append(TelemetryLogEntry::from_record(
                        record,
                        service.clone(),
                        sl.scope.name.clone(),
                        wall_ms,
                    ));
                    result.accepted += 1;
                }
            }
        }
        result
    }

    fn ingest_traces(&mut self, request: &OtlpTraceRequest) -> IngestResult {
        let mut result = IngestResult::default();
        let mut invalid = 0usize;
        for rs in &request.resource_spans {
            let resource = attributes_map(&rs.resource.attributes);
            let service = resource.get("service.name").cloned().unwrap_or_default();
            for ss in &rs.scope_spans {
                for span in &ss.spans {
                    let Some(entry) =
                        TelemetrySpanEntry::from_span(span, service.clone(), ss.scope.name.clone())
                    else {
                        invalid += 1;
                        continue;
                    };
                    self.spans.append(entry);
                    result.accepted += 1;
                }
            }
        }
        result.rejected = invalid;
        if invalid > 0 {
            let reasons = BTreeMap::from([("a trace or span id of the wrong length", invalid)]);
            result.message = format_rejection_message(&reasons, "span");
        }
        result
    }

    #[allow(clippy::too_many_arguments)]
    fn upsert(
        &mut self,
        metric: &str,
        resource: &BTreeMap<String, String>,
        scope: &str,
        scope_attributes: &BTreeMap<String, String>,
        attributes: BTreeMap<String, String>,
        point: Point,
        kind: SeriesKind,
        temporality: Temporality,
        monotonic: bool,
        unit: &str,
        summary: &str,
        now: f64,
        wall_ms: i64,
    ) {
        let id = TelemetrySeries::identity(metric, resource, scope, scope_attributes, &attributes);
        if !self.series.contains_key(&id) {
            if self.limits.max_series == 0 {
                return;
            }
            while self.series.len() >= self.limits.max_series {
                self.evict_oldest();
            }
            let mut lookup = resource.clone();
            for (k, v) in scope_attributes {
                lookup.insert(k.clone(), v.clone());
            }
            for (k, v) in &attributes {
                lookup.insert(k.clone(), v.clone());
            }
            self.series.insert(
                id.clone(),
                TelemetrySeries::new(
                    id.clone(),
                    metric.to_owned(),
                    kind,
                    temporality,
                    monotonic,
                    unit.to_owned(),
                    summary.to_owned(),
                    resource.clone(),
                    scope.to_owned(),
                    attributes,
                    lookup,
                ),
            );
            self.series_by_metric
                .entry(metric.to_owned())
                .or_default()
                .insert(id.clone());
        }
        self.sequence = self.sequence.wrapping_add(1);
        let seq = self.sequence;
        let max_points = self.limits.max_points;
        if let Some(series) = self.series.get_mut(&id) {
            series.ingest(
                point,
                kind,
                temporality,
                monotonic,
                unit,
                summary,
                now,
                wall_ms,
                seq,
                max_points,
            );
        }
    }

    /// Record one local measurement; returns `true` when the metric is observed.
    pub fn record(&mut self, input: RecordInput) -> bool {
        let now = (self.clock)();
        let wall_ns = (self.wall_clock_ns)();
        let wall_ms = ((wall_ns + 500_000) / 1_000_000) as i64;
        let resource = Self::recorded_resource();
        let empty_scope_attrs = BTreeMap::new();
        let id = TelemetrySeries::identity(
            &input.name,
            &resource,
            &input.scope,
            &empty_scope_attrs,
            &input.attributes,
        );
        let previous = self
            .series
            .get(&id)
            .and_then(|s| s.latest.as_ref())
            .map_or(0, |p| p.time_ns);
        let time_ns = wall_ns.max(previous.saturating_add(1));

        let (kind, temporality, point) = match input.kind {
            MetricKind::Gauge => (
                SeriesKind::Gauge,
                Temporality::Unspecified,
                Point {
                    start_ns: 0,
                    time_ns,
                    value: input.value,
                    distribution: None,
                },
            ),
            MetricKind::Counter => (
                SeriesKind::Sum,
                Temporality::Delta,
                Point {
                    start_ns: if previous == 0 { time_ns } else { previous },
                    time_ns,
                    value: input.value,
                    distribution: None,
                },
            ),
            MetricKind::Histogram => {
                let bounds_slice: &[f64] = match &input.bounds {
                    Some(custom) => custom.as_slice(),
                    None => &DEFAULT_HISTOGRAM_BOUNDS,
                };
                (
                    SeriesKind::Histogram,
                    Temporality::Delta,
                    Point {
                        start_ns: if previous == 0 { time_ns } else { previous },
                        time_ns,
                        value: 1.0,
                        distribution: Some(Self::observation(input.value, bounds_slice)),
                    },
                )
            }
        };

        self.upsert(
            &input.name,
            &resource,
            &input.scope,
            &empty_scope_attrs,
            input.attributes,
            point,
            kind,
            temporality,
            input.kind == MetricKind::Counter,
            &input.unit,
            &input.summary,
            now,
            wall_ms,
        );
        self.revision = self.revision.wrapping_add(1);
        self.observed_metrics.contains(&input.name)
    }

    pub fn record_if_observed(&mut self, input: RecordInput) -> bool {
        if !self.observed_metrics.contains(&input.name) {
            return false;
        }
        self.record(input)
    }

    /// One observation as a histogram window over `bounds`.
    pub fn observation(value: f64, bounds: &[f64]) -> Distribution {
        let mut buckets = Vec::with_capacity(bounds.len() + 1);
        let mut lower = f64::NEG_INFINITY;
        for &upper in bounds.iter().chain(std::iter::once(&f64::INFINITY)) {
            let holds = value > lower && value <= upper;
            buckets.push(Bucket {
                lower,
                upper,
                count: if holds { 1.0 } else { 0.0 },
            });
            lower = upper;
        }
        Distribution {
            count: 1.0,
            sum: Some(value),
            min: Some(value),
            max: Some(value),
            buckets,
            quantiles: BTreeMap::new(),
        }
    }

    fn evict_oldest(&mut self) {
        let Some(oldest_id) = self
            .series
            .values()
            .min_by_key(|s| s.sequence)
            .map(|s| s.id.clone())
        else {
            return;
        };
        if let Some(removed) = self.series.remove(&oldest_id) {
            if let Some(ids) = self.series_by_metric.get_mut(&removed.metric) {
                ids.remove(&removed.id);
                if ids.is_empty() {
                    self.series_by_metric.remove(&removed.metric);
                }
            }
            self.counters.evicted_series += 1;
        }
    }

    pub fn counter_snapshot(&self) -> CounterSnapshot {
        CounterSnapshot {
            counters: self.counters.clone(),
            series: self.series.len(),
            logs: self.logs.len(),
            spans: self.spans.len(),
            revision: self.revision,
        }
    }

    /// `/api/telemetry`: every metric with its series, then retained logs and
    /// spans, oldest first.
    pub fn snapshot_json(&self) -> Value {
        let now = (self.clock)();
        let mut metrics = Vec::with_capacity(self.series_by_metric.len());
        for (name, ids) in &self.series_by_metric {
            let members: Vec<&TelemetrySeries> =
                ids.iter().filter_map(|id| self.series.get(id)).collect();
            let Some(&first) = members.first() else {
                continue;
            };
            let mut m = Map::new();
            m.insert("name".to_owned(), Value::String(name.clone()));
            m.insert(
                "kind".to_owned(),
                Value::String(first.kind.as_str().to_owned()),
            );
            m.insert("unit".to_owned(), Value::String(first.unit.clone()));
            m.insert(
                "description".to_owned(),
                Value::String(first.summary.clone()),
            );
            m.insert(
                "temporality".to_owned(),
                Value::String(first.temporality.as_str().to_owned()),
            );
            m.insert("monotonic".to_owned(), Value::Bool(first.monotonic));
            m.insert(
                "series".to_owned(),
                Value::Array(members.iter().map(|s| s.json_object(now)).collect()),
            );
            metrics.push(Value::Object(m));
        }

        let mut limits = Map::new();
        limits.insert(
            "max_series".to_owned(),
            Value::Number((self.limits.max_series as u64).into()),
        );
        limits.insert(
            "max_points".to_owned(),
            Value::Number((self.limits.max_points as u64).into()),
        );
        limits.insert(
            "max_logs".to_owned(),
            Value::Number((self.limits.max_logs as u64).into()),
        );
        limits.insert(
            "max_spans".to_owned(),
            Value::Number((self.limits.max_spans as u64).into()),
        );

        let mut root = Map::new();
        root.insert("revision".to_owned(), Value::Number(self.revision.into()));
        root.insert("metrics".to_owned(), Value::Array(metrics));
        root.insert(
            "logs".to_owned(),
            Value::Array(
                self.logs
                    .elements()
                    .iter()
                    .map(TelemetryLogEntry::json_object)
                    .collect(),
            ),
        );
        root.insert(
            "spans".to_owned(),
            Value::Array(
                self.spans
                    .elements()
                    .iter()
                    .map(TelemetrySpanEntry::json_object)
                    .collect(),
            ),
        );
        root.insert("limits".to_owned(), Value::Object(limits));
        Value::Object(root)
    }
}

fn format_rejection_message(reasons: &BTreeMap<&'static str, usize>, noun: &str) -> String {
    reasons
        .iter()
        .map(|(reason, &count)| {
            let plural = if count == 1 { "" } else { "s" };
            format!("{count} {noun}{plural} rejected: {reason}")
        })
        .collect::<Vec<_>>()
        .join("; ")
}

struct RawPoint<'a> {
    point: Option<Point>,
    attributes: &'a [OtlpKeyValue],
    no_recorded_value: bool,
    problem: Option<&'static str>,
}

struct TelemetryPointBatch<'a> {
    kind: SeriesKind,
    temporality: Temporality,
    monotonic: bool,
    points: Vec<RawPoint<'a>>,
}

impl<'a> TelemetryPointBatch<'a> {
    fn from_metric(metric: &'a OtlpMetric) -> Option<Self> {
        match metric.data.as_ref()? {
            OtlpMetricData::Gauge(g) => Some(Self {
                kind: SeriesKind::Gauge,
                temporality: Temporality::Unspecified,
                monotonic: false,
                points: g.data_points.iter().map(Self::number).collect(),
            }),
            OtlpMetricData::Sum(s) => Some(Self {
                kind: SeriesKind::Sum,
                temporality: s.aggregation_temporality.into(),
                monotonic: s.is_monotonic,
                points: s.data_points.iter().map(Self::number).collect(),
            }),
            OtlpMetricData::Histogram(h) => Some(Self {
                kind: SeriesKind::Histogram,
                temporality: h.aggregation_temporality.into(),
                monotonic: true,
                points: h.data_points.iter().map(Self::histogram).collect(),
            }),
            OtlpMetricData::ExponentialHistogram(h) => Some(Self {
                kind: SeriesKind::ExponentialHistogram,
                temporality: h.aggregation_temporality.into(),
                monotonic: true,
                points: h.data_points.iter().map(Self::exponential).collect(),
            }),
            OtlpMetricData::Summary(s) => Some(Self {
                kind: SeriesKind::Summary,
                temporality: Temporality::Cumulative,
                monotonic: true,
                points: s.data_points.iter().map(Self::summary).collect(),
            }),
        }
    }

    fn number(point: &'a OtlpNumberDataPoint) -> RawPoint<'a> {
        let value = match point.value {
            Some(OtlpNumberValue::AsDouble(d)) => Some(d),
            Some(OtlpNumberValue::AsInt(i)) => Some(i as f64),
            None => None,
        };
        let no_value = (point.flags & NO_RECORDED_VALUE_FLAG) != 0;
        let Some(value) = value else {
            return RawPoint {
                point: None,
                attributes: &point.attributes,
                no_recorded_value: false,
                problem: Some("a number point without a value"),
            };
        };
        if !value.is_finite() && !no_value {
            return RawPoint {
                point: None,
                attributes: &point.attributes,
                no_recorded_value: false,
                problem: Some("a value that is not finite"),
            };
        }
        if point.time_unix_nano == 0 {
            return RawPoint {
                point: None,
                attributes: &point.attributes,
                no_recorded_value: false,
                problem: Some("a point without a time"),
            };
        }
        RawPoint {
            point: Some(Point {
                start_ns: point.start_time_unix_nano,
                time_ns: point.time_unix_nano,
                value,
                distribution: None,
            }),
            attributes: &point.attributes,
            no_recorded_value: no_value,
            problem: None,
        }
    }

    fn histogram(point: &'a OtlpHistogramDataPoint) -> RawPoint<'a> {
        let no_value = (point.flags & NO_RECORDED_VALUE_FLAG) != 0;
        let bounds = &point.explicit_bounds;
        if !point.bucket_counts.is_empty() && point.bucket_counts.len() != bounds.len() + 1 {
            return RawPoint {
                point: None,
                attributes: &point.attributes,
                no_recorded_value: false,
                problem: Some("histogram bucket counts that do not match its bounds"),
            };
        }
        if !bounds.windows(2).all(|w| w[0] < w[1]) || !bounds.iter().all(|b| b.is_finite()) {
            return RawPoint {
                point: None,
                attributes: &point.attributes,
                no_recorded_value: false,
                problem: Some("histogram bounds that are not increasing"),
            };
        }
        if point.time_unix_nano == 0 {
            return RawPoint {
                point: None,
                attributes: &point.attributes,
                no_recorded_value: false,
                problem: Some("a point without a time"),
            };
        }
        let mut buckets = Vec::new();
        if !point.bucket_counts.is_empty() {
            let mut edges = Vec::with_capacity(bounds.len() + 2);
            edges.push(f64::NEG_INFINITY);
            edges.extend_from_slice(bounds);
            edges.push(f64::INFINITY);
            for (index, &count) in point.bucket_counts.iter().enumerate() {
                buckets.push(Bucket {
                    lower: edges[index],
                    upper: edges[index + 1],
                    count: count as f64,
                });
            }
        }
        let distribution = Distribution {
            count: point.count as f64,
            sum: point.sum,
            min: point.min,
            max: point.max,
            buckets,
            quantiles: BTreeMap::new(),
        };
        RawPoint {
            point: Some(Point {
                start_ns: point.start_time_unix_nano,
                time_ns: point.time_unix_nano,
                value: point.count as f64,
                distribution: Some(distribution),
            }),
            attributes: &point.attributes,
            no_recorded_value: no_value,
            problem: None,
        }
    }

    fn exponential(point: &'a OtlpExponentialHistogramDataPoint) -> RawPoint<'a> {
        let no_value = (point.flags & NO_RECORDED_VALUE_FLAG) != 0;
        if point.time_unix_nano == 0 {
            return RawPoint {
                point: None,
                attributes: &point.attributes,
                no_recorded_value: false,
                problem: Some("a point without a time"),
            };
        }
        if !(-10..=20).contains(&point.scale) {
            return RawPoint {
                point: None,
                attributes: &point.attributes,
                no_recorded_value: false,
                problem: Some("an exponential histogram scale outside -10…20"),
            };
        }
        let base = 2.0_f64.powf(2.0_f64.powf(-(f64::from(point.scale))));
        let mut buckets = Vec::new();
        for (index, &count) in point.negative.bucket_counts.iter().enumerate().rev() {
            if count == 0 {
                continue;
            }
            let exponent = (i64::from(point.negative.offset) + index as i64) as f64;
            buckets.push(Bucket {
                lower: -base.powf(exponent + 1.0),
                upper: -base.powf(exponent),
                count: count as f64,
            });
        }
        if point.zero_count > 0 {
            buckets.push(Bucket {
                lower: -point.zero_threshold,
                upper: point.zero_threshold,
                count: point.zero_count as f64,
            });
        }
        for (index, &count) in point.positive.bucket_counts.iter().enumerate() {
            if count == 0 {
                continue;
            }
            let exponent = (i64::from(point.positive.offset) + index as i64) as f64;
            buckets.push(Bucket {
                lower: base.powf(exponent),
                upper: base.powf(exponent + 1.0),
                count: count as f64,
            });
        }
        let distribution = Distribution {
            count: point.count as f64,
            sum: point.sum,
            min: point.min,
            max: point.max,
            buckets,
            quantiles: BTreeMap::new(),
        };
        RawPoint {
            point: Some(Point {
                start_ns: point.start_time_unix_nano,
                time_ns: point.time_unix_nano,
                value: point.count as f64,
                distribution: Some(distribution),
            }),
            attributes: &point.attributes,
            no_recorded_value: no_value,
            problem: None,
        }
    }

    fn summary(point: &'a OtlpSummaryDataPoint) -> RawPoint<'a> {
        let no_value = (point.flags & NO_RECORDED_VALUE_FLAG) != 0;
        if point.time_unix_nano == 0 {
            return RawPoint {
                point: None,
                attributes: &point.attributes,
                no_recorded_value: false,
                problem: Some("a point without a time"),
            };
        }
        let mut distribution = Distribution {
            count: point.count as f64,
            sum: Some(point.sum),
            min: None,
            max: None,
            buckets: Vec::new(),
            quantiles: BTreeMap::new(),
        };
        for q in &point.quantile_values {
            if (0.0..=1.0).contains(&q.quantile) {
                distribution.insert_quantile(q.quantile, q.value);
            }
        }
        distribution.min = distribution.quantile_exact(0.0);
        distribution.max = distribution.quantile_exact(1.0);
        RawPoint {
            point: Some(Point {
                start_ns: point.start_time_unix_nano,
                time_ns: point.time_unix_nano,
                value: point.count as f64,
                distribution: Some(distribution),
            }),
            attributes: &point.attributes,
            no_recorded_value: no_value,
            problem: None,
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::*;
    use crate::codec::{
        OtlpAggregationTemporality, OtlpAnyValue, OtlpGauge, OtlpHistogram, OtlpLogRecord,
        OtlpResourceLogs, OtlpResourceMetrics, OtlpResourceSpans, OtlpScopeLogs, OtlpScopeMetrics,
        OtlpScopeSpans, OtlpSpan, OtlpSum, decode,
    };
    use crate::query::Field;

    const SECOND: u64 = 1_000_000_000;

    fn test_store(now: Arc<Mutex<f64>>, limits: Limits) -> TelemetryStore {
        let clock: MonotonicClock = Arc::new(move || *now.lock().unwrap());
        let wall: WallClockNs = Arc::new(|| 1_800_000_000_000_000_000);
        TelemetryStore::with_clocks(limits, clock, wall)
    }

    fn val(store: &TelemetryStore, key: &str) -> Option<String> {
        store.values_for([key]).remove(key)
    }

    fn sum_export(
        name: &str,
        value: f64,
        start: u64,
        time: u64,
        temporality: OtlpAggregationTemporality,
        monotonic: bool,
        attrs: &[(&str, &str)],
    ) -> OtlpExport {
        let attributes = attrs
            .iter()
            .map(|&(k, v)| OtlpKeyValue {
                key: k.to_owned(),
                value: OtlpAnyValue::StringValue(v.to_owned()),
            })
            .collect();
        OtlpExport::Metrics(OtlpMetricsRequest {
            resource_metrics: vec![OtlpResourceMetrics {
                scope_metrics: vec![OtlpScopeMetrics {
                    metrics: vec![OtlpMetric {
                        name: name.to_owned(),
                        data: Some(OtlpMetricData::Sum(OtlpSum {
                            data_points: vec![OtlpNumberDataPoint {
                                attributes,
                                start_time_unix_nano: start,
                                time_unix_nano: time,
                                value: Some(OtlpNumberValue::AsDouble(value)),
                                flags: 0,
                            }],
                            aggregation_temporality: temporality,
                            is_monotonic: monotonic,
                        })),
                        ..Default::default()
                    }],
                    ..Default::default()
                }],
                ..Default::default()
            }],
        })
    }

    #[test]
    fn golden_metrics_logs_and_spans() {
        let now = Arc::new(Mutex::new(1_000.0));
        let mut store = test_store(now, Limits::default());

        let metrics_json = include_bytes!("../../../Tests/TelemetryFixtures/metrics.json");
        let export = decode(metrics_json, TelemetrySignal::Metrics).unwrap();
        let outcome = store.ingest(&export);
        assert_eq!(
            outcome.result,
            IngestResult {
                accepted: 4,
                rejected: 0,
                message: String::new(),
            }
        );
        assert_eq!(val(&store, "flash.otel:my.counter").as_deref(), Some("5"));
        assert_eq!(
            val(&store, "flash.otel.total:my.counter").as_deref(),
            Some("5")
        );
        assert_eq!(val(&store, "flash.otel:my.gauge").as_deref(), Some("10"));
        assert_eq!(
            val(&store, "flash.otel.count:my.histogram").as_deref(),
            Some("2")
        );
        assert_eq!(
            val(&store, "flash.otel.sum:my.histogram").as_deref(),
            Some("2")
        );
        assert_eq!(
            val(&store, "flash.otel.mean:my.histogram").as_deref(),
            Some("1")
        );
        assert_eq!(
            val(&store, "flash.otel.max:my.histogram").as_deref(),
            Some("2")
        );
        assert_eq!(
            val(&store, "flash.otel.count:my.exponential.histogram").as_deref(),
            Some("3")
        );
        assert_eq!(
            val(&store, "flash.otel.sum:my.exponential.histogram").as_deref(),
            Some("10")
        );
        assert_eq!(
            val(&store, "flash.otel.p50:my.exponential.histogram").as_deref(),
            Some("5")
        );
        assert_eq!(
            val(&store, "flash.otel.p25:my.exponential.histogram").as_deref(),
            Some("0")
        );
        assert_eq!(
            val(&store, "flash.otel.p99:my.exponential.histogram").as_deref(),
            Some("5")
        );
        let p40 = store
            .value(&TelemetryQuery::new(
                Field::Percentile(40.0),
                "my.exponential.histogram",
                Vec::new(),
            ))
            .unwrap();
        assert!((p40 - 4.4).abs() < 1e-9);

        assert_eq!(
            val(&store, "flash.otel:my.gauge[service.name=my.service]").as_deref(),
            Some("10")
        );
        assert_eq!(
            val(
                &store,
                "flash.otel:my.gauge[my.scope.attribute=some scope attribute]"
            )
            .as_deref(),
            Some("10")
        );
        assert_eq!(
            val(&store, "flash.otel:my.gauge[my.gauge.attr=some value]").as_deref(),
            Some("10")
        );
        assert_eq!(
            val(&store, "flash.otel:my.gauge[my.gauge.attr=other]"),
            None
        );
        assert_eq!(val(&store, "flash.otel.total:my.gauge"), None);
        assert_eq!(val(&store, "flash.otel.p50:my.counter"), None);

        let logs_json = include_bytes!("../../../Tests/TelemetryFixtures/logs.json");
        let log_export = decode(logs_json, TelemetrySignal::Logs).unwrap();
        assert_eq!(store.ingest(&log_export).result.accepted, 1);

        let trace_json = include_bytes!("../../../Tests/TelemetryFixtures/trace.json");
        let trace_export = decode(trace_json, TelemetrySignal::Traces).unwrap();
        assert_eq!(store.ingest(&trace_export).result.accepted, 1);

        let snap = store.snapshot_json();
        let log = &snap["logs"][0];
        assert_eq!(log["body"], "Example log record");
        assert_eq!(log["severity"], "Information");
        assert_eq!(log["severity_number"], 10);
        assert_eq!(log["service"], "my.service");
        assert_eq!(log["scope"], "my.library");
        assert_eq!(log["trace_id"], "5b8efff798038103d269b633813fc60c");
        assert_eq!(log["span_id"], "eee19b7ec3c1b174");
        assert_eq!(log["time_ms"], 1_544_712_660_300.0);
        assert_eq!(log["attributes"]["array.attribute"], "[many,values]");
        assert_eq!(
            log["attributes"]["map.attribute"],
            "{some.map.key=some value}"
        );

        let span = &snap["spans"][0];
        assert_eq!(span["trace_id"], "5b8efff798038103d269b633813fc60c");
        assert_eq!(span["span_id"], "eee19b7ec3c1b174");
        assert_eq!(span["parent_span_id"], "eee19b7ec3c1b173");
        assert_eq!(span["name"], "I'm a server span");
        assert_eq!(span["kind"], "server");
        assert_eq!(span["duration_ms"], 1000.0);
        assert_eq!(span["service"], "my.service");
        assert_eq!(span["attributes"]["my.span.attr"], "some value");
    }

    #[test]
    fn cumulative_sum_resets_and_delta_sum_quiet_rate() {
        let now = Arc::new(Mutex::new(1_000.0));
        let mut store = test_store(Arc::clone(&now), Limits::default());

        store.ingest(&sum_export(
            "m",
            10.0,
            SECOND,
            10 * SECOND,
            OtlpAggregationTemporality::Cumulative,
            true,
            &[],
        ));
        assert_eq!(val(&store, "flash.otel.total:m").as_deref(), Some("10"));
        assert_eq!(val(&store, "flash.otel.rate:m"), None);

        *now.lock().unwrap() += 10.0;
        store.ingest(&sum_export(
            "m",
            40.0,
            SECOND,
            20 * SECOND,
            OtlpAggregationTemporality::Cumulative,
            true,
            &[],
        ));
        assert_eq!(val(&store, "flash.otel:m").as_deref(), Some("40"));
        assert_eq!(val(&store, "flash.otel.rate:m").as_deref(), Some("3"));

        // Start-time reset
        store.ingest(&sum_export(
            "m",
            5.0,
            25 * SECOND,
            30 * SECOND,
            OtlpAggregationTemporality::Cumulative,
            true,
            &[],
        ));
        assert_eq!(val(&store, "flash.otel.total:m").as_deref(), Some("45"));
        assert_eq!(val(&store, "flash.otel.rate:m").as_deref(), Some("1"));

        // Monotonic decrease reset without start time
        store.ingest(&sum_export(
            "m",
            2.0,
            0,
            40 * SECOND,
            OtlpAggregationTemporality::Cumulative,
            true,
            &[],
        ));
        assert_eq!(val(&store, "flash.otel.total:m").as_deref(), Some("47"));

        // Duplicate timestamp ignored
        store.ingest(&sum_export(
            "m",
            1000.0,
            0,
            40 * SECOND,
            OtlpAggregationTemporality::Cumulative,
            true,
            &[],
        ));
        assert_eq!(val(&store, "flash.otel.total:m").as_deref(), Some("47"));

        // Delta sum quiet threshold (2.5 * 60s = 150s)
        store.ingest(&sum_export(
            "d",
            6.0,
            0,
            60 * SECOND,
            OtlpAggregationTemporality::Delta,
            true,
            &[],
        ));
        store.ingest(&sum_export(
            "d",
            6.0,
            60 * SECOND,
            120 * SECOND,
            OtlpAggregationTemporality::Delta,
            true,
            &[],
        ));
        *now.lock().unwrap() += 149.0;
        assert_eq!(val(&store, "flash.otel.rate:d").as_deref(), Some("0.1"));
        *now.lock().unwrap() += 1.0;
        assert_eq!(val(&store, "flash.otel.rate:d").as_deref(), Some("0"));
        assert_eq!(val(&store, "flash.otel.total:d").as_deref(), Some("12"));
    }

    #[test]
    fn cumulative_and_delta_histograms() {
        let now = Arc::new(Mutex::new(1_000.0));
        let mut store = test_store(now, Limits::default());

        let hist = |count: u64,
                    sum: f64,
                    buckets: Vec<u64>,
                    bounds: Vec<f64>,
                    start: u64,
                    time: u64,
                    temp: OtlpAggregationTemporality| {
            OtlpExport::Metrics(OtlpMetricsRequest {
                resource_metrics: vec![OtlpResourceMetrics {
                    scope_metrics: vec![OtlpScopeMetrics {
                        metrics: vec![OtlpMetric {
                            name: "h".into(),
                            data: Some(OtlpMetricData::Histogram(OtlpHistogram {
                                data_points: vec![OtlpHistogramDataPoint {
                                    start_time_unix_nano: start,
                                    time_unix_nano: time,
                                    count,
                                    sum: Some(sum),
                                    bucket_counts: buckets,
                                    explicit_bounds: bounds,
                                    ..Default::default()
                                }],
                                aggregation_temporality: temp,
                            })),
                            ..Default::default()
                        }],
                        ..Default::default()
                    }],
                    ..Default::default()
                }],
            })
        };

        store.ingest(&hist(
            10,
            100.0,
            vec![0, 10, 0],
            vec![5.0, 15.0],
            SECOND,
            10 * SECOND,
            OtlpAggregationTemporality::Cumulative,
        ));
        assert_eq!(val(&store, "flash.otel.p50:h").as_deref(), Some("10"));

        store.ingest(&hist(
            30,
            700.0,
            vec![0, 10, 20],
            vec![5.0, 15.0],
            SECOND,
            20 * SECOND,
            OtlpAggregationTemporality::Cumulative,
        ));
        assert_eq!(val(&store, "flash.otel.count:h").as_deref(), Some("30"));
        assert_eq!(val(&store, "flash.otel.sum:h").as_deref(), Some("700"));
        assert_eq!(val(&store, "flash.otel.mean:h").as_deref(), Some("30"));
        assert_eq!(val(&store, "flash.otel.rate:h").as_deref(), Some("2"));
        assert_eq!(val(&store, "flash.otel.p50:h").as_deref(), Some("15"));
    }

    #[test]
    fn partial_rejections_and_no_recorded_value() {
        let now = Arc::new(Mutex::new(1_000.0));
        let mut store = test_store(now, Limits::default());

        let good = OtlpNumberDataPoint {
            time_unix_nano: 1,
            value: Some(OtlpNumberValue::AsDouble(1.0)),
            ..Default::default()
        };
        let no_val = OtlpNumberDataPoint {
            time_unix_nano: 1,
            ..Default::default()
        };
        let no_recorded = OtlpNumberDataPoint {
            time_unix_nano: 2,
            value: Some(OtlpNumberValue::AsDouble(f64::NAN)),
            flags: 1,
            ..Default::default()
        };
        let mismatched = OtlpHistogramDataPoint {
            time_unix_nano: 1,
            bucket_counts: vec![1, 2, 3],
            explicit_bounds: vec![1.0],
            ..Default::default()
        };

        let export = OtlpExport::Metrics(OtlpMetricsRequest {
            resource_metrics: vec![OtlpResourceMetrics {
                scope_metrics: vec![OtlpScopeMetrics {
                    metrics: vec![
                        OtlpMetric {
                            name: "g".into(),
                            data: Some(OtlpMetricData::Gauge(OtlpGauge {
                                data_points: vec![good.clone(), no_val, no_recorded],
                            })),
                            ..Default::default()
                        },
                        OtlpMetric {
                            name: "h".into(),
                            data: Some(OtlpMetricData::Histogram(OtlpHistogram {
                                data_points: vec![mismatched],
                                aggregation_temporality: OtlpAggregationTemporality::Delta,
                            })),
                            ..Default::default()
                        },
                        OtlpMetric {
                            name: String::new(),
                            data: Some(OtlpMetricData::Gauge(OtlpGauge {
                                data_points: vec![good],
                            })),
                            ..Default::default()
                        },
                        OtlpMetric {
                            name: "empty".into(),
                            data: None,
                            ..Default::default()
                        },
                    ],
                    ..Default::default()
                }],
                ..Default::default()
            }],
        });

        let outcome = store.ingest(&export);
        assert_eq!(outcome.result.accepted, 2); // good + no_recorded
        assert_eq!(outcome.result.rejected, 4);
        assert_eq!(
            outcome.result.message,
            "1 data point rejected: a metric without a valid name; \
             1 data point rejected: a metric without data; \
             1 data point rejected: a number point without a value; \
             1 data point rejected: histogram bucket counts that do not match its bounds"
        );
        assert_eq!(val(&store, "flash.otel:g").as_deref(), Some("1"));

        // Invalid spans rejected
        let bad_span = OtlpSpan {
            trace_id: vec![1; 15],
            span_id: vec![1; 8],
            ..Default::default()
        };
        let zero_span = OtlpSpan {
            trace_id: vec![0; 16],
            span_id: vec![1; 8],
            ..Default::default()
        };
        let trace_export = OtlpExport::Traces(OtlpTraceRequest {
            resource_spans: vec![OtlpResourceSpans {
                scope_spans: vec![OtlpScopeSpans {
                    spans: vec![bad_span, zero_span],
                    ..Default::default()
                }],
                ..Default::default()
            }],
        });
        let trace_res = store.ingest(&trace_export).result;
        assert_eq!(trace_res.rejected, 2);
        assert_eq!(
            trace_res.message,
            "2 spans rejected: a trace or span id of the wrong length"
        );
    }

    #[test]
    fn eviction_rings_and_record_if_observed() {
        let now = Arc::new(Mutex::new(1_000.0));
        let mut store = test_store(
            now,
            Limits {
                max_series: 2,
                max_points: 3,
                max_logs: 2,
                max_spans: 1,
            },
        );

        for (idx, name) in ["a", "b", "c"].iter().enumerate() {
            store.ingest(&sum_export(
                name,
                1.0,
                0,
                (idx as u64 + 1) * SECOND,
                OtlpAggregationTemporality::Delta,
                true,
                &[],
            ));
        }
        assert_eq!(val(&store, "flash.otel:a"), None);
        assert_eq!(val(&store, "flash.otel:b").as_deref(), Some("1"));
        assert_eq!(val(&store, "flash.otel:c").as_deref(), Some("1"));
        assert_eq!(store.counter_snapshot().counters.evicted_series, 1);

        // Log ring wrapping + resize
        for body in ["one", "two", "three"] {
            store.ingest(&OtlpExport::Logs(OtlpLogsRequest {
                resource_logs: vec![OtlpResourceLogs {
                    scope_logs: vec![OtlpScopeLogs {
                        log_records: vec![OtlpLogRecord {
                            time_unix_nano: 1,
                            body: Some(OtlpAnyValue::StringValue(body.into())),
                            ..Default::default()
                        }],
                        ..Default::default()
                    }],
                    ..Default::default()
                }],
            }));
        }
        let snap = store.snapshot_json();
        assert_eq!(snap["logs"][0]["body"], "two");
        assert_eq!(snap["logs"][1]["body"], "three");

        // record_if_observed skips unobserved metric
        assert!(!store.record_if_observed(RecordInput {
            name: "local.cpu".into(),
            kind: MetricKind::Gauge,
            value: 42.0,
            unit: "%".into(),
            summary: String::new(),
            bounds: None,
            attributes: BTreeMap::new(),
            scope: RECORDED_SCOPE.into(),
        }));
        assert_eq!(val(&store, "flash.otel:local.cpu"), None);

        store.observe(["flash.otel:local.cpu".to_owned()]);
        assert!(store.record_if_observed(RecordInput {
            name: "local.cpu".into(),
            kind: MetricKind::Gauge,
            value: 42.0,
            unit: "%".into(),
            summary: String::new(),
            bounds: None,
            attributes: BTreeMap::new(),
            scope: RECORDED_SCOPE.into(),
        }));
        assert_eq!(
            store
                .observed_values()
                .get("flash.otel:local.cpu")
                .map(String::as_str),
            Some("42")
        );
    }

    #[test]
    fn gauge_history_summary_quantiles_non_monotonic_sum_and_histogram_record() {
        let now = Arc::new(Mutex::new(1_000.0));
        let mut store = test_store(now, Limits::default());

        // Gauge values 3, 9, 6 at 1s, 2s, 3s
        for (idx, reading) in [3.0, 9.0, 6.0].iter().enumerate() {
            let export = OtlpExport::Metrics(OtlpMetricsRequest {
                resource_metrics: vec![OtlpResourceMetrics {
                    scope_metrics: vec![OtlpScopeMetrics {
                        metrics: vec![OtlpMetric {
                            name: "g".into(),
                            data: Some(OtlpMetricData::Gauge(OtlpGauge {
                                data_points: vec![OtlpNumberDataPoint {
                                    time_unix_nano: (idx as u64 + 1) * SECOND,
                                    value: Some(OtlpNumberValue::AsDouble(*reading)),
                                    ..Default::default()
                                }],
                            })),
                            ..Default::default()
                        }],
                        ..Default::default()
                    }],
                    ..Default::default()
                }],
            });
            store.ingest(&export);
        }
        assert_eq!(val(&store, "flash.otel:g").as_deref(), Some("6"));
        assert_eq!(val(&store, "flash.otel.rate:g").as_deref(), Some("-3"));
        assert_eq!(val(&store, "flash.otel.min:g").as_deref(), Some("3"));
        assert_eq!(val(&store, "flash.otel.max:g").as_deref(), Some("9"));
        assert_eq!(val(&store, "flash.otel.mean:g").as_deref(), Some("6"));

        // Non-monotonic cumulative sum decrease is negative increment, NOT a reset
        store.ingest(&sum_export(
            "nm",
            10.0,
            SECOND,
            2 * SECOND,
            OtlpAggregationTemporality::Cumulative,
            false,
            &[],
        ));
        store.ingest(&sum_export(
            "nm",
            6.0,
            SECOND,
            4 * SECOND,
            OtlpAggregationTemporality::Cumulative,
            false,
            &[],
        ));
        assert_eq!(val(&store, "flash.otel.total:nm").as_deref(), Some("6"));
        assert_eq!(val(&store, "flash.otel.rate:nm").as_deref(), Some("-2"));

        // Summary quantiles + min/max from 0/1 quantiles
        let summary_json = br#"{
            "resourceMetrics": [{
                "scopeMetrics": [{
                    "metrics": [{
                        "name": "rpc.summary",
                        "summary": {
                            "dataPoints": [{
                                "timeUnixNano": "5000000000",
                                "count": "10",
                                "sum": 50.0,
                                "quantileValues": [
                                    {"quantile": 0.0, "value": 1.0},
                                    {"quantile": 0.5, "value": 4.5},
                                    {"quantile": 0.99, "value": 9.5},
                                    {"quantile": 1.0, "value": 12.0}
                                ]
                            }]
                        }
                    }]
                }]
            }]
        }"#;
        let summary_export = decode(summary_json, TelemetrySignal::Metrics).unwrap();
        store.ingest(&summary_export);
        assert_eq!(
            val(&store, "flash.otel.min:rpc.summary").as_deref(),
            Some("1")
        );
        assert_eq!(
            val(&store, "flash.otel.p50:rpc.summary").as_deref(),
            Some("4.5")
        );
        assert_eq!(
            val(&store, "flash.otel.p99:rpc.summary").as_deref(),
            Some("9.5")
        );
        assert_eq!(
            val(&store, "flash.otel.max:rpc.summary").as_deref(),
            Some("12")
        );
        assert_eq!(
            val(&store, "flash.otel.mean:rpc.summary").as_deref(),
            Some("5")
        );

        // Recorded histogram observation
        store.record(RecordInput {
            name: "build.ms".into(),
            kind: MetricKind::Histogram,
            value: 30.0,
            unit: "ms".into(),
            summary: "Build time".into(),
            bounds: Some(vec![0.0, 20.0, 40.0]),
            attributes: BTreeMap::from([("target".into(), "dev".into())]),
            scope: RECORDED_SCOPE.into(),
        });
        assert_eq!(
            val(&store, "flash.otel.count:build.ms").as_deref(),
            Some("1")
        );
        assert_eq!(
            val(&store, "flash.otel.mean:build.ms").as_deref(),
            Some("30")
        );
        assert_eq!(
            val(&store, "flash.otel.p50:build.ms").as_deref(),
            Some("30")
        );

        // Verify snapshot JSON omits distribution keys on gauge and includes them on histogram
        let snap = store.snapshot_json();
        let metrics = snap["metrics"].as_array().unwrap();
        let g_metric = metrics.iter().find(|m| m["name"] == "g").unwrap();
        assert!(g_metric["series"][0].get("p50").is_none());
        let h_metric = metrics.iter().find(|m| m["name"] == "build.ms").unwrap();
        assert_eq!(h_metric["series"][0]["p50"], 30.0);
        assert_eq!(h_metric["series"][0]["resource"]["service.name"], "flash");
    }

    #[test]
    fn series_aggregate_across_attributes_and_log_severity_fallbacks() {
        let now = Arc::new(Mutex::new(1_000.0));
        let mut store = test_store(now, Limits::default());

        for (session, typ, amount) in [
            ("a", "input", 100.0),
            ("a", "output", 20.0),
            ("b", "input", 50.0),
        ] {
            store.ingest(&sum_export(
                "claude_code.token.usage",
                amount,
                0,
                60 * SECOND,
                OtlpAggregationTemporality::Delta,
                true,
                &[("session.id", session), ("type", typ)],
            ));
        }
        assert_eq!(
            val(&store, "flash.otel.total:claude_code.token.usage").as_deref(),
            Some("170")
        );
        assert_eq!(
            val(
                &store,
                "flash.otel.total:claude_code.token.usage[type=input]"
            )
            .as_deref(),
            Some("150")
        );
        assert_eq!(
            val(
                &store,
                "flash.otel.total:claude_code.token.usage[type=input][session.id=b]"
            )
            .as_deref(),
            Some("50")
        );
        assert_eq!(
            val(
                &store,
                "flash.otel.total:claude_code.token.usage[type!=input]"
            )
            .as_deref(),
            Some("20")
        );

        // Log severity fallback + observedTimeUnixNano fallback + receivedMs fallback
        let log_json = br#"{
            "resourceLogs": [{
                "scopeLogs": [{
                    "logRecords": [
                        {"severityNumber": "SEVERITY_NUMBER_ERROR", "observedTimeUnixNano": "2000000000", "body": {"stringValue": "err"}},
                        {"severityNumber": 21, "body": {"stringValue": "fatal"}}
                    ]
                }]
            }]
        }"#;
        let log_export = decode(log_json, TelemetrySignal::Logs).unwrap();
        store.ingest(&log_export);
        let snap = store.snapshot_json();
        assert_eq!(snap["logs"][0]["severity"], "ERROR");
        assert_eq!(snap["logs"][0]["time_ms"], 2000.0);
        assert_eq!(snap["logs"][1]["severity"], "FATAL");
        assert_eq!(snap["logs"][1]["time_ms"], 1_800_000_000_000.0);
    }
}
