//! Pure threshold evaluation, text formatting, and rise-only alerting state
//! machine for value monitors.

use std::collections::{BTreeMap, HashMap};

use serde::{Deserialize, Serialize};

/// A monitor's state judged against its thresholds.
///
/// Ordered by severity: `Unknown < Ok < Warning < Error`.
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default, Serialize, Deserialize,
)]
#[serde(rename_all = "lowercase")]
pub enum MonitorLevel {
    #[default]
    Unknown,
    Ok,
    Warning,
    Error,
}

impl MonitorLevel {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Unknown => "unknown",
            Self::Ok => "ok",
            Self::Warning => "warning",
            Self::Error => "error",
        }
    }

    /// Numeric gauge encoding matching `flash.monitor.level`.
    pub fn telemetry_value(self) -> f64 {
        match self {
            Self::Unknown => -1.0,
            Self::Ok => 0.0,
            Self::Warning => 1.0,
            Self::Error => 2.0,
        }
    }
}

/// Which side of a threshold is bad: `above` for usage, `below` for charge.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MonitorDirection {
    #[default]
    Above,
    Below,
}

impl MonitorDirection {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Above => "above",
            Self::Below => "below",
        }
    }
}

/// What triggers a value monitor's `run` steps.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MonitorFireMode {
    #[default]
    Never,
    OnRise,
    OnChange,
}

/// Serializable tracker state preserved across blue-green plugin reloads.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MonitorTrackerSnapshot {
    pub level: MonitorLevel,
    pub since_ms: i64,
    pub last_alert_ms: Option<i64>,
    pub settled: MonitorLevel,
    #[serde(default)]
    pub cooldown_remaining_secs: BTreeMap<MonitorLevel, f64>,
}

/// One monitor's rise-only alerting state machine, pure over the time it is
/// given.
///
/// Only a rise above `settled` into `warning` or `error` alerts; a persisting
/// state stays quiet, recovery clears silently, `unknown` blinks leave
/// `settled` untouched, and each level enforces its own 300 s cooldown.
#[derive(Debug, Clone, PartialEq)]
pub struct MonitorTracker {
    level: MonitorLevel,
    since_ms: i64,
    last_alert_ms: Option<i64>,
    settled: MonitorLevel,
    last_alert_at: HashMap<MonitorLevel, f64>,
}

impl MonitorTracker {
    /// A flapping monitor alerts at most once per level in this many seconds.
    pub const ALERT_COOLDOWN_SECS: f64 = 300.0;

    pub fn new(since_ms: i64) -> Self {
        Self {
            level: MonitorLevel::Unknown,
            since_ms,
            last_alert_ms: None,
            settled: MonitorLevel::Ok,
            last_alert_at: HashMap::new(),
        }
    }

    pub fn level(&self) -> MonitorLevel {
        self.level
    }

    pub fn since_ms(&self) -> i64 {
        self.since_ms
    }

    pub fn last_alert_ms(&self) -> Option<i64> {
        self.last_alert_ms
    }

    pub fn settled(&self) -> MonitorLevel {
        self.settled
    }

    /// Advance the state machine to `next`. Returns the level to alert at, or
    /// `None` when the transition is quiet or held back by cooldown.
    pub fn observe(
        &mut self,
        next: MonitorLevel,
        now_secs: f64,
        wall_ms: i64,
    ) -> Option<MonitorLevel> {
        if next != self.level {
            self.level = next;
            self.since_ms = wall_ms;
        }
        if next == MonitorLevel::Unknown {
            return None;
        }
        let rose = next > self.settled;
        self.settled = next;
        if !rose || next < MonitorLevel::Warning {
            return None;
        }
        if let Some(&last) = self.last_alert_at.get(&next)
            && now_secs - last < Self::ALERT_COOLDOWN_SECS
        {
            return None;
        }
        self.last_alert_at.insert(next, now_secs);
        self.last_alert_ms = Some(wall_ms);
        Some(next)
    }

    /// Export tracker state with clock-independent remaining cooldown durations
    /// for blue-green reload handoff.
    pub fn to_snapshot(&self, now_secs: f64) -> MonitorTrackerSnapshot {
        let mut cooldown_remaining_secs = BTreeMap::new();
        for (&level, &last) in &self.last_alert_at {
            let remaining = Self::ALERT_COOLDOWN_SECS - (now_secs - last);
            if remaining.is_finite() && remaining > 0.0 {
                cooldown_remaining_secs.insert(level, remaining);
            }
        }
        MonitorTrackerSnapshot {
            level: self.level,
            since_ms: self.since_ms,
            last_alert_ms: self.last_alert_ms,
            settled: self.settled,
            cooldown_remaining_secs,
        }
    }

    /// Reconstruct a tracker from a reload snapshot anchored at `now_secs`.
    pub fn from_snapshot(snap: &MonitorTrackerSnapshot, now_secs: f64) -> Self {
        let mut last_alert_at = HashMap::new();
        for (&level, &remaining) in &snap.cooldown_remaining_secs {
            if remaining.is_finite() && remaining > 0.0 {
                let clamped = remaining.min(Self::ALERT_COOLDOWN_SECS);
                last_alert_at.insert(level, now_secs - (Self::ALERT_COOLDOWN_SECS - clamped));
            }
        }
        Self {
            level: snap.level,
            since_ms: snap.since_ms,
            last_alert_ms: snap.last_alert_ms,
            settled: snap.settled,
            last_alert_at,
        }
    }
}

/// Convert a monitor identifier such as `disk_full` or `low-power` into a
/// human-readable title (`Disk full`, `Low power`).
pub fn display_name(id: &str) -> String {
    let words = id.replace(['_', '-'], " ");
    let mut chars = words.chars();
    match chars.next() {
        Some(first) => {
            let mut out: String = first.to_uppercase().collect();
            out.push_str(chars.as_str());
            out
        }
        None => String::new(),
    }
}

/// Format a finite threshold number (`20`, `0.5`) without a trailing `.0` for
/// whole values within `|v| < 1e15`.
pub fn format_number(value: f64) -> String {
    if value.is_finite() && value.fract() == 0.0 && value.abs() < 1e15 {
        return (value as i64).to_string();
    }
    value.to_string()
}

/// Parse the finite ASCII decimal number at the very start of `text`
/// (`"87%"`, `"1532 ms"`, `"-3 C"`, `"0.75"`, `".5"`), returning `None` when
/// `text` does not begin with a number.
pub fn leading_number(text: &str) -> Option<f64> {
    let bytes = text.as_bytes();
    let is_digit = |idx: usize| bytes.get(idx).is_some_and(u8::is_ascii_digit);
    let is_point = |idx: usize| bytes.get(idx) == Some(&b'.');

    let start = usize::from(bytes.first() == Some(&b'-'));
    if !(is_digit(start) || (is_point(start) && is_digit(start + 1))) {
        return None;
    }

    let mut end = start;
    while is_digit(end) {
        end += 1;
    }
    if is_point(end) && is_digit(end + 1) {
        end += 1;
        while is_digit(end) {
            end += 1;
        }
    }

    let slice = std::str::from_utf8(&bytes[..end]).ok()?;
    let parsed: f64 = slice.parse().ok()?;
    parsed.is_finite().then_some(parsed)
}

/// Evaluate `value` against `error` first, then `warning`, in `direction`.
pub fn level_of(
    value: Option<f64>,
    direction: MonitorDirection,
    warning: Option<f64>,
    error: Option<f64>,
) -> MonitorLevel {
    let Some(v) = value else {
        return MonitorLevel::Unknown;
    };
    let reached = |threshold: Option<f64>| match threshold {
        Some(t) => match direction {
            MonitorDirection::Above => v >= t,
            MonitorDirection::Below => v <= t,
        },
        None => false,
    };
    if reached(error) {
        MonitorLevel::Error
    } else if reached(warning) {
        MonitorLevel::Warning
    } else {
        MonitorLevel::Ok
    }
}

/// The threshold associated with `level`: the one crossed, or for `ok` and
/// `unknown` the first threshold the monitor would cross.
pub fn threshold_for(level: MonitorLevel, warning: Option<f64>, error: Option<f64>) -> Option<f64> {
    match level {
        MonitorLevel::Error => error.or(warning),
        MonitorLevel::Warning | MonitorLevel::Ok | MonitorLevel::Unknown => warning.or(error),
    }
}

/// Default alert title when no `message` template is authored: e.g.
/// `"Battery below 20"`.
pub fn derived_message(
    name: &str,
    level: MonitorLevel,
    direction: MonitorDirection,
    warning: Option<f64>,
    error: Option<f64>,
) -> String {
    let title = display_name(name);
    match threshold_for(level, warning, error) {
        Some(threshold) => format!(
            "{title} {} {}",
            direction.as_str(),
            format_number(threshold)
        ),
        None => title,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn alerts_only_on_rise_never_while_persisting_or_easing() {
        let mut tracker = MonitorTracker::new(0);
        assert_eq!(tracker.observe(MonitorLevel::Ok, 0.0, 1), None);
        assert_eq!(
            tracker.observe(MonitorLevel::Warning, 10.0, 2),
            Some(MonitorLevel::Warning)
        );
        assert_eq!(
            tracker.observe(MonitorLevel::Warning, 20.0, 3),
            None,
            "persisting warning stays quiet"
        );
        assert_eq!(
            tracker.observe(MonitorLevel::Error, 30.0, 4),
            Some(MonitorLevel::Error),
            "warning -> error alerts"
        );
        assert_eq!(
            tracker.observe(MonitorLevel::Warning, 40.0, 5),
            None,
            "easing off is quiet"
        );
        assert_eq!(
            tracker.observe(MonitorLevel::Ok, 50.0, 6),
            None,
            "recovery clears silently"
        );
        assert_eq!(tracker.level(), MonitorLevel::Ok);
        assert_eq!(tracker.since_ms(), 6);
        assert_eq!(tracker.last_alert_ms(), Some(4));
    }

    #[test]
    fn first_known_bad_value_alerts_immediately() {
        let mut tracker = MonitorTracker::new(0);
        assert_eq!(
            tracker.observe(MonitorLevel::Error, 0.0, 1),
            Some(MonitorLevel::Error)
        );
        assert_eq!(tracker.level(), MonitorLevel::Error);
        assert_eq!(tracker.since_ms(), 1);
        assert_eq!(tracker.last_alert_ms(), Some(1));
    }

    #[test]
    fn unknown_blink_leaves_settled_intact() {
        let mut tracker = MonitorTracker::new(0);
        assert_eq!(
            tracker.observe(MonitorLevel::Warning, 0.0, 1),
            Some(MonitorLevel::Warning)
        );
        assert_eq!(tracker.observe(MonitorLevel::Unknown, 1_000.0, 2), None);
        assert_eq!(tracker.level(), MonitorLevel::Unknown);
        assert_eq!(tracker.since_ms(), 2);
        assert_eq!(tracker.settled(), MonitorLevel::Warning);
        assert_eq!(
            tracker.observe(MonitorLevel::Warning, 2_000.0, 3),
            None,
            "value returning to already-reported warning stays quiet"
        );
        assert_eq!(
            tracker.observe(MonitorLevel::Error, 2_001.0, 4),
            Some(MonitorLevel::Error)
        );
    }

    #[test]
    fn flapping_enforces_independent_300s_per_level_cooldown() {
        let cooldown = MonitorTracker::ALERT_COOLDOWN_SECS;
        assert_eq!(cooldown, 300.0);
        let mut tracker = MonitorTracker::new(0);
        assert_eq!(
            tracker.observe(MonitorLevel::Warning, 0.0, 1),
            Some(MonitorLevel::Warning)
        );
        assert_eq!(tracker.observe(MonitorLevel::Ok, 10.0, 2), None);
        assert_eq!(
            tracker.observe(MonitorLevel::Warning, 20.0, 3),
            None,
            "within warning cooldown"
        );
        assert_eq!(tracker.last_alert_ms(), Some(1));
        assert_eq!(
            tracker.observe(MonitorLevel::Error, 30.0, 4),
            Some(MonitorLevel::Error),
            "warning cooldown never swallows error"
        );
        assert_eq!(tracker.observe(MonitorLevel::Ok, 40.0, 5), None);
        assert_eq!(
            tracker.observe(MonitorLevel::Warning, cooldown, 6),
            Some(MonitorLevel::Warning)
        );
        assert_eq!(
            tracker.observe(MonitorLevel::Error, cooldown + 1.0, 7),
            None,
            "error still cooling"
        );
        assert_eq!(tracker.observe(MonitorLevel::Ok, cooldown + 2.0, 8), None);
        assert_eq!(
            tracker.observe(MonitorLevel::Error, cooldown + 30.0, 9),
            Some(MonitorLevel::Error)
        );
    }

    #[test]
    fn reload_snapshot_preserves_remaining_cooldown() {
        let mut tracker = MonitorTracker::new(100);
        assert_eq!(
            tracker.observe(MonitorLevel::Warning, 100.0, 1_000),
            Some(MonitorLevel::Warning)
        );
        assert_eq!(tracker.observe(MonitorLevel::Ok, 160.0, 2_000), None);

        // Snapshot taken 60s after alert -> 240s cooldown remaining.
        let snap = tracker.to_snapshot(160.0);

        // New process starts at uptime 0.0s.
        let mut restored = MonitorTracker::from_snapshot(&snap, 0.0);
        assert_eq!(
            restored.observe(MonitorLevel::Warning, 200.0, 3_000),
            None,
            "still 40s left on cooldown"
        );
        assert_eq!(restored.observe(MonitorLevel::Ok, 210.0, 3_500), None);
        assert_eq!(
            restored.observe(MonitorLevel::Warning, 240.0, 4_000),
            Some(MonitorLevel::Warning),
            "cooldown elapsed in new process"
        );
    }

    #[test]
    fn thresholds_match_above_below_and_error_only() {
        assert_eq!(
            level_of(None, MonitorDirection::Above, Some(90.0), Some(97.0)),
            MonitorLevel::Unknown
        );
        assert_eq!(
            level_of(Some(89.9), MonitorDirection::Above, Some(90.0), Some(97.0)),
            MonitorLevel::Ok
        );
        assert_eq!(
            level_of(Some(90.0), MonitorDirection::Above, Some(90.0), Some(97.0)),
            MonitorLevel::Warning
        );
        assert_eq!(
            level_of(Some(97.0), MonitorDirection::Above, Some(90.0), Some(97.0)),
            MonitorLevel::Error
        );

        assert_eq!(
            level_of(Some(21.0), MonitorDirection::Below, Some(20.0), Some(10.0)),
            MonitorLevel::Ok
        );
        assert_eq!(
            level_of(Some(20.0), MonitorDirection::Below, Some(20.0), Some(10.0)),
            MonitorLevel::Warning
        );
        assert_eq!(
            level_of(Some(3.0), MonitorDirection::Below, Some(20.0), Some(10.0)),
            MonitorLevel::Error
        );

        assert_eq!(
            level_of(Some(4.0), MonitorDirection::Above, None, Some(5.0)),
            MonitorLevel::Ok
        );
        assert_eq!(
            level_of(Some(5.0), MonitorDirection::Above, None, Some(5.0)),
            MonitorLevel::Error
        );
    }

    #[test]
    fn derived_message_and_formatting_match_contract() {
        assert_eq!(display_name("disk_full"), "Disk full");
        assert_eq!(display_name("low-power"), "Low power");
        assert_eq!(display_name("battery"), "Battery");
        assert_eq!(display_name(""), "");

        assert_eq!(format_number(20.0), "20");
        assert_eq!(format_number(-0.0), "0");
        assert_eq!(format_number(0.5), "0.5");

        assert_eq!(
            derived_message(
                "battery",
                MonitorLevel::Warning,
                MonitorDirection::Below,
                Some(20.0),
                Some(10.0)
            ),
            "Battery below 20"
        );
        assert_eq!(
            derived_message(
                "battery",
                MonitorLevel::Error,
                MonitorDirection::Below,
                Some(20.0),
                Some(10.0)
            ),
            "Battery below 10"
        );
        assert_eq!(
            derived_message(
                "low_power",
                MonitorLevel::Ok,
                MonitorDirection::Below,
                Some(20.0),
                Some(10.0)
            ),
            "Low power below 20"
        );
        assert_eq!(
            derived_message(
                "only_name",
                MonitorLevel::Ok,
                MonitorDirection::Above,
                None,
                None
            ),
            "Only name"
        );
    }

    #[test]
    fn leading_number_edge_cases() {
        assert_eq!(leading_number("87%"), Some(87.0));
        assert_eq!(leading_number("1532 ms"), Some(1532.0));
        assert_eq!(leading_number("-3 C"), Some(-3.0));
        assert_eq!(leading_number("0.75"), Some(0.75));
        assert_eq!(leading_number(".5"), Some(0.5));
        assert_eq!(leading_number("-.5"), Some(-0.5));
        assert_eq!(leading_number("42."), Some(42.0));
        assert_eq!(leading_number("1.2.3"), Some(1.2));
        assert_eq!(leading_number(""), None);
        assert_eq!(leading_number("%"), None);
        assert_eq!(leading_number("load 3"), None);
        assert_eq!(leading_number("-"), None);
        assert_eq!(leading_number("-."), None);
        assert_eq!(leading_number("."), None);
        assert_eq!(leading_number(" 42"), None);
        assert_eq!(leading_number(&"9".repeat(400)), None);
    }
}
