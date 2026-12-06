//! `#{flash.otel:<metric>}` and
//! `#{flash.otel.<field>:<metric>[<attribute>=<value>][<attribute>!=<value>]…}`
//! query parsing, glob attribute matching, and compact status-bar number
//! formatting.

use std::collections::BTreeMap;
use std::fmt;
use std::hash::{Hash, Hasher};

pub const TELEMETRY_PREFIX: &str = "flash.otel";

#[derive(Debug, Clone, Copy)]
pub enum Field {
    Latest,
    Rate,
    Total,
    Count,
    Sum,
    Min,
    Max,
    Mean,
    /// Strictly between 0 and 100 (`p50`, `p99.9`).
    Percentile(f64),
}

impl PartialEq for Field {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Latest, Self::Latest)
            | (Self::Rate, Self::Rate)
            | (Self::Total, Self::Total)
            | (Self::Count, Self::Count)
            | (Self::Sum, Self::Sum)
            | (Self::Min, Self::Min)
            | (Self::Max, Self::Max)
            | (Self::Mean, Self::Mean) => true,
            (Self::Percentile(a), Self::Percentile(b)) => a.to_bits() == b.to_bits(),
            _ => false,
        }
    }
}

impl Eq for Field {}

impl Hash for Field {
    fn hash<H: Hasher>(&self, state: &mut H) {
        std::mem::discriminant(self).hash(state);
        if let Self::Percentile(v) = self {
            v.to_bits().hash(state);
        }
    }
}

impl Field {
    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "latest" => Some(Self::Latest),
            "rate" => Some(Self::Rate),
            "total" => Some(Self::Total),
            "count" => Some(Self::Count),
            "sum" => Some(Self::Sum),
            "min" => Some(Self::Min),
            "max" => Some(Self::Max),
            "mean" => Some(Self::Mean),
            _ => {
                let digits = text.strip_prefix('p')?;
                if digits.is_empty()
                    || digits.starts_with('.')
                    || digits.ends_with('.')
                    || !digits.bytes().all(|b| b.is_ascii_digit() || b == b'.')
                    || digits.bytes().filter(|&b| b == b'.').count() > 1
                {
                    return None;
                }
                let value: f64 = digits.parse().ok()?;
                if value > 0.0 && value < 100.0 {
                    Some(Self::Percentile(value))
                } else {
                    None
                }
            }
        }
    }
}

impl fmt::Display for Field {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Latest => write!(f, "latest"),
            Self::Rate => write!(f, "rate"),
            Self::Total => write!(f, "total"),
            Self::Count => write!(f, "count"),
            Self::Sum => write!(f, "sum"),
            Self::Min => write!(f, "min"),
            Self::Max => write!(f, "max"),
            Self::Mean => write!(f, "mean"),
            Self::Percentile(value) => write!(f, "p{}", format_number(*value)),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Filter {
    pub key: String,
    pub pattern: String,
    pub negated: bool,
}

impl Filter {
    pub fn matches(&self, attributes: &BTreeMap<String, String>) -> bool {
        let value = attributes.get(&self.key).map_or("", String::as_str);
        Self::glob(&self.pattern, value) != self.negated
    }

    /// `*` matches any run; every other Unicode scalar matches itself.
    pub fn glob(pattern: &str, text: &str) -> bool {
        let pattern: Vec<char> = pattern.chars().collect();
        let text: Vec<char> = text.chars().collect();
        let mut p = 0usize;
        let mut t = 0usize;
        let mut star: Option<usize> = None;
        let mut resume = 0usize;
        while t < text.len() {
            if p < pattern.len() && pattern[p] != '*' && pattern[p] == text[t] {
                p += 1;
                t += 1;
            } else if p < pattern.len() && pattern[p] == '*' {
                star = Some(p);
                resume = t;
                p += 1;
            } else if let Some(s) = star {
                p = s + 1;
                resume += 1;
                t = resume;
            } else {
                return false;
            }
        }
        while p < pattern.len() && pattern[p] == '*' {
            p += 1;
        }
        p == pattern.len()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct TelemetryQuery {
    pub field: Field,
    pub metric: String,
    pub filters: Vec<Filter>,
}

impl TelemetryQuery {
    pub fn new(field: Field, metric: impl Into<String>, filters: Vec<Filter>) -> Self {
        Self {
            field,
            metric: metric.into(),
            filters,
        }
    }

    pub fn is_telemetry_key(key: &str) -> bool {
        key.starts_with("flash.otel:") || key.starts_with("flash.otel.")
    }

    pub fn parse(key: &str) -> Option<Self> {
        if !Self::is_telemetry_key(key) {
            return None;
        }
        let colon = key.find(':')?;
        let head = &key[..colon];
        let field = if head == TELEMETRY_PREFIX {
            Field::Latest
        } else {
            Field::parse(head.strip_prefix("flash.otel.")?)?
        };

        let mut rest = &key[colon + 1..];
        let name_end = rest.find('[').unwrap_or(rest.len());
        let name = &rest[..name_end];
        if name.is_empty() || !name.bytes().all(is_metric_name_byte) {
            return None;
        }
        let metric = name.to_owned();
        rest = &rest[name_end..];

        let mut filters = Vec::new();
        while !rest.is_empty() {
            let after_open = rest.strip_prefix('[')?;
            let close = after_open.find(']')?;
            let body = &after_open[..close];
            if body.contains('[') {
                return None;
            }
            let equals = body.find('=')?;
            let mut key_part = &body[..equals];
            let negated = key_part.ends_with('!');
            if negated {
                key_part = &key_part[..key_part.len() - 1];
            }
            if key_part.is_empty()
                || !key_part
                    .chars()
                    .all(|c| !matches!(c, '!' | '=' | '[' | ']') && !c.is_whitespace())
            {
                return None;
            }
            let pattern = body[equals + 1..].to_owned();
            filters.push(Filter {
                key: key_part.to_owned(),
                pattern,
                negated,
            });
            rest = &after_open[close + 1..];
        }

        Some(Self {
            field,
            metric,
            filters,
        })
    }

    pub fn matches(&self, attributes: &BTreeMap<String, String>) -> bool {
        self.filters.iter().all(|f| f.matches(attributes))
    }
}

fn is_metric_name_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-' | b'/' | b':')
}

/// Format a telemetry reading for status surfaces: whole numbers without a
/// decimal point, others with at most six decimals and no trailing zeros; empty
/// for non-finite values.
pub fn format_number(value: f64) -> String {
    if !value.is_finite() {
        return String::new();
    }
    if value == value.round() && value.abs() < 1e15 {
        return if value == 0.0 {
            "0".to_owned()
        } else {
            (value as i64).to_string()
        };
    }
    let mut text = format!("{value:.6}");
    while text.ends_with('0') {
        text.pop();
    }
    if text.ends_with('.') {
        text.pop();
    }
    if text == "-0" { "0".to_owned() } else { text }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bare_form_reads_latest() {
        let q = TelemetryQuery::parse("flash.otel:claude_code.cost.usage").unwrap();
        assert_eq!(q.field, Field::Latest);
        assert_eq!(q.metric, "claude_code.cost.usage");
        assert!(q.filters.is_empty());
    }

    #[test]
    fn every_field_parses_and_rejects_bad() {
        let valid = [
            ("latest", Field::Latest),
            ("rate", Field::Rate),
            ("total", Field::Total),
            ("count", Field::Count),
            ("sum", Field::Sum),
            ("min", Field::Min),
            ("max", Field::Max),
            ("mean", Field::Mean),
            ("p50", Field::Percentile(50.0)),
            ("p99.9", Field::Percentile(99.9)),
            ("p1", Field::Percentile(1.0)),
        ];
        for (text, expected) in valid {
            let q = TelemetryQuery::parse(&format!("flash.otel.{text}:m")).unwrap();
            assert_eq!(q.field, expected);
            assert_eq!(q.field.to_string(), text);
        }
        for bad in [
            "p0", "p100", "p", "p.5", "p5.", "p1.2.3", "p-1", "avg", "", "Rate", "p１",
        ] {
            assert!(
                TelemetryQuery::parse(&format!("flash.otel.{bad}:m")).is_none(),
                "{bad}"
            );
        }
    }

    #[test]
    fn filters_match_negate_and_glob() {
        let q = TelemetryQuery::parse(
            "flash.otel.rate:claude_code.token.usage[type=input][model=claude-*][speed!=fast]",
        )
        .unwrap();
        assert_eq!(q.field, Field::Rate);
        assert_eq!(q.metric, "claude_code.token.usage");
        assert_eq!(
            q.filters,
            vec![
                Filter {
                    key: "type".into(),
                    pattern: "input".into(),
                    negated: false,
                },
                Filter {
                    key: "model".into(),
                    pattern: "claude-*".into(),
                    negated: false,
                },
                Filter {
                    key: "speed".into(),
                    pattern: "fast".into(),
                    negated: true,
                },
            ]
        );
        let attrs = |pairs: &[(&str, &str)]| -> BTreeMap<String, String> {
            pairs
                .iter()
                .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
                .collect()
        };
        assert!(q.matches(&attrs(&[("type", "input"), ("model", "claude-opus-4")])));
        assert!(q.matches(&attrs(&[
            ("type", "input"),
            ("model", "claude-x"),
            ("speed", "normal")
        ])));
        assert!(!q.matches(&attrs(&[
            ("type", "input"),
            ("model", "claude-x"),
            ("speed", "fast")
        ])));
        assert!(!q.matches(&attrs(&[("type", "output"), ("model", "claude-x")])));
        assert!(!q.matches(&attrs(&[("type", "input"), ("model", "gpt")])));
    }

    #[test]
    fn empty_value_matches_missing_attribute() {
        let missing = TelemetryQuery::parse("flash.otel:m[agent.name=]").unwrap();
        let empty = BTreeMap::new();
        let blank = BTreeMap::from([("agent.name".into(), String::new())]);
        let set = BTreeMap::from([("agent.name".into(), "reviewer".into())]);
        assert!(missing.matches(&empty));
        assert!(missing.matches(&blank));
        assert!(!missing.matches(&set));

        let present = TelemetryQuery::parse("flash.otel:m[agent.name!=]").unwrap();
        assert!(present.matches(&set));
        assert!(!present.matches(&empty));
    }

    #[test]
    fn globs_and_malformed_keys() {
        assert!(Filter::glob("*", ""));
        assert!(Filter::glob("a*c", "abbbc"));
        assert!(Filter::glob("*opus*", "claude-opus-4-1"));
        assert!(!Filter::glob("a*c", "abcd"));
        assert!(!Filter::glob("a?c", "abc"));
        assert!(Filter::glob("a?c", "a?c"));
        assert!(Filter::glob("**", "x"));

        for bad in [
            "flash.otel",
            "flash.otel:",
            "flash.otel.:m",
            "flash.otel:m[",
            "flash.otel:m[a]",
            "flash.otel:m[=v]",
            "flash.otel:m[a=v]x",
            "flash.otel:m[a=v",
            "flash.otel:m[a[b=v]",
            "flash.otel:m x",
            "flash.otel:m]",
            "flash.otel:mé",
            "flash.otel.sum:",
            "flash.otelx:m",
            "flash.otel:m[a b=v]",
        ] {
            assert!(TelemetryQuery::parse(bad).is_none(), "{bad}");
        }
        assert!(!TelemetryQuery::is_telemetry_key("flash.otelx:m"));
        assert!(TelemetryQuery::is_telemetry_key("flash.otel.x"));

        assert_eq!(
            TelemetryQuery::parse("flash.otel:job:http_requests:rate5m")
                .unwrap()
                .metric,
            "job:http_requests:rate5m"
        );
        assert_eq!(
            TelemetryQuery::parse("flash.otel:http.server/duration-ms")
                .unwrap()
                .metric,
            "http.server/duration-ms"
        );
    }

    #[test]
    fn number_formatting_matches_swift() {
        assert_eq!(format_number(42.0), "42");
        assert_eq!(format_number(-3.0), "-3");
        assert_eq!(format_number(0.0), "0");
        assert_eq!(format_number(-0.0), "0");
        assert_eq!(format_number(0.25), "0.25");
        assert_eq!(format_number(1.0 / 3.0), "0.333333");
        assert_eq!(format_number(0.0000001), "0");
        assert_eq!(format_number(-0.0000001), "0");
        assert_eq!(format_number(1_234_567.0), "1234567");
        assert_eq!(format_number(f64::NAN), "");
        assert_eq!(format_number(f64::INFINITY), "");
    }
}
