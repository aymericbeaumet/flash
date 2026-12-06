//! Monitor configuration schema, wildcard/event matching, USB device filters,
//! and run environment construction.

use std::collections::BTreeMap;

use serde::{Deserialize, Deserializer, Serialize};

use crate::tracker::{MonitorDirection, MonitorFireMode, MonitorLevel};

pub const DEFAULT_INTERVAL_S: f64 = 60.0;
pub const DEFAULT_TIMEOUT_S: u64 = 600;
pub const DEFAULT_IDLE_S: i64 = 300;

fn default_origin() -> String {
    "config".to_owned()
}

fn default_true() -> bool {
    true
}

fn default_interval_s() -> f64 {
    DEFAULT_INTERVAL_S
}

fn default_idle_s() -> i64 {
    DEFAULT_IDLE_S
}

fn default_timeout_s() -> u64 {
    DEFAULT_TIMEOUT_S
}

fn de_null_default<'de, D, T>(deserializer: D) -> Result<T, D::Error>
where
    D: Deserializer<'de>,
    T: Default + Deserialize<'de>,
{
    Ok(Option::<T>::deserialize(deserializer)?.unwrap_or_default())
}

fn de_null_origin<'de, D>(deserializer: D) -> Result<String, D::Error>
where
    D: Deserializer<'de>,
{
    Ok(Option::<String>::deserialize(deserializer)?
        .filter(|s| !s.is_empty())
        .unwrap_or_else(default_origin))
}

fn de_null_true<'de, D>(deserializer: D) -> Result<bool, D::Error>
where
    D: Deserializer<'de>,
{
    Ok(Option::<bool>::deserialize(deserializer)?.unwrap_or(true))
}

fn de_null_interval_s<'de, D>(deserializer: D) -> Result<f64, D::Error>
where
    D: Deserializer<'de>,
{
    Ok(Option::<f64>::deserialize(deserializer)?.unwrap_or(DEFAULT_INTERVAL_S))
}

fn de_null_idle_s<'de, D>(deserializer: D) -> Result<i64, D::Error>
where
    D: Deserializer<'de>,
{
    Ok(Option::<i64>::deserialize(deserializer)?.unwrap_or(DEFAULT_IDLE_S))
}

fn de_null_timeout_s<'de, D>(deserializer: D) -> Result<u64, D::Error>
where
    D: Deserializer<'de>,
{
    Ok(Option::<u64>::deserialize(deserializer)?.unwrap_or(DEFAULT_TIMEOUT_S))
}

/// Filter matched against `core:usb.attached` and `core:usb.detached` payloads.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct UsbFilter {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vendor_id: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub product_id: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
}

impl UsbFilter {
    pub fn is_empty(&self) -> bool {
        self.vendor_id.is_none() && self.product_id.is_none() && self.name.is_none()
    }

    /// Every configured field must match: integer IDs exactly, product `name`
    /// as a case-insensitive substring.
    pub fn matches(&self, payload: &serde_json::Value) -> bool {
        if let Some(vendor_id) = self.vendor_id
            && payload.get("vendor_id").and_then(serde_json::Value::as_i64) != Some(vendor_id)
        {
            return false;
        }
        if let Some(product_id) = self.product_id
            && payload
                .get("product_id")
                .and_then(serde_json::Value::as_i64)
                != Some(product_id)
        {
            return false;
        }
        if let Some(ref want) = self.name {
            let Some(reported) = payload.get("name").and_then(serde_json::Value::as_str) else {
                return false;
            };
            if !reported.to_lowercase().contains(&want.to_lowercase()) {
                return false;
            }
        }
        true
    }
}

/// Configuration of one value or event monitor pushed by the host over
/// `monitors.v1/configure`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MonitorConfig {
    pub id: String,
    #[serde(default = "default_origin", deserialize_with = "de_null_origin")]
    pub origin: String,
    #[serde(default = "default_true", deserialize_with = "de_null_true")]
    pub enabled: bool,
    #[serde(default)]
    pub value: Option<String>,
    #[serde(default)]
    pub message: Option<String>,
    #[serde(default)]
    pub detail: Option<String>,
    #[serde(default)]
    pub warning: Option<f64>,
    #[serde(default)]
    pub error: Option<f64>,
    #[serde(default, deserialize_with = "de_null_default")]
    pub direction: MonitorDirection,
    #[serde(
        default = "default_interval_s",
        deserialize_with = "de_null_interval_s"
    )]
    pub interval_s: f64,
    #[serde(default, deserialize_with = "de_null_default")]
    pub event: Vec<String>,
    #[serde(default)]
    pub app: Option<String>,
    #[serde(default)]
    pub usb: Option<UsbFilter>,
    #[serde(default = "default_idle_s", deserialize_with = "de_null_idle_s")]
    pub idle_s: i64,
    #[serde(default, deserialize_with = "de_null_default")]
    pub at: Vec<String>,
    #[serde(default, deserialize_with = "de_null_default")]
    pub days: Vec<String>,
    #[serde(default, deserialize_with = "de_null_default")]
    pub run: Vec<Vec<String>>,
    #[serde(default = "default_timeout_s", deserialize_with = "de_null_timeout_s")]
    pub timeout_s: u64,
    #[serde(default, deserialize_with = "de_null_default")]
    pub cooldown_s: u64,
    #[serde(default = "default_true", deserialize_with = "de_null_true")]
    pub alert: bool,
    #[serde(default, deserialize_with = "de_null_default")]
    pub notify: bool,
    #[serde(default)]
    pub fires: Option<MonitorFireMode>,
}

impl MonitorConfig {
    pub fn is_event(&self) -> bool {
        !self.event.is_empty()
    }

    pub fn is_value(&self) -> bool {
        self.event.is_empty()
    }

    pub fn value_template(&self) -> &str {
        self.value.as_deref().unwrap_or("")
    }

    pub fn message_template(&self) -> Option<&str> {
        self.message.as_deref().filter(|s| !s.is_empty())
    }

    pub fn detail_template(&self) -> Option<&str> {
        self.detail.as_deref().filter(|s| !s.is_empty())
    }

    pub fn app_filter(&self) -> Option<&str> {
        self.app.as_deref().filter(|s| !s.is_empty())
    }

    pub fn effective_fire_mode(&self) -> MonitorFireMode {
        if self.run.is_empty() {
            return MonitorFireMode::Never;
        }
        if let Some(explicit) = self.fires {
            return explicit;
        }
        if self.warning.is_none() && self.error.is_none() {
            MonitorFireMode::OnChange
        } else {
            MonitorFireMode::OnRise
        }
    }
}

/// Glob matcher supporting `*` wildcards, matching Flash's `PluginPattern`.
pub fn glob_matches(pattern: &str, text: &str) -> bool {
    let raw = pattern.trim();
    if raw.is_empty() {
        return false;
    }
    if raw == "*" {
        return true;
    }
    if !raw.contains('*') {
        return raw == text;
    }

    let parts: Vec<&str> = raw.split('*').collect();
    let has_leading = raw.starts_with('*');
    let has_trailing = raw.ends_with('*');
    let mut rest = text;
    let mut index = 0;

    if !has_leading {
        let first = parts[0];
        let Some(after) = rest.strip_prefix(first) else {
            return false;
        };
        rest = after;
        index = 1;
    }

    let end_before = if has_trailing {
        parts.len()
    } else {
        parts.len().saturating_sub(1).max(index)
    };

    while index < end_before {
        let part = parts[index];
        index += 1;
        if part.is_empty() {
            continue;
        }
        let Some(pos) = rest.find(part) else {
            return false;
        };
        rest = &rest[pos + part.len()..];
    }

    if !has_trailing
        && let Some(&last) = parts.last()
        && !last.is_empty()
    {
        return rest.ends_with(last);
    }

    true
}

/// Exact 24-hour `HH:MM` validation matching Swift `ClockTime`.
fn is_valid_clock_time(text: &str) -> bool {
    let bytes = text.as_bytes();
    if bytes.len() != 5 || bytes[2] != b':' {
        return false;
    }
    if !bytes[0].is_ascii_digit()
        || !bytes[1].is_ascii_digit()
        || !bytes[3].is_ascii_digit()
        || !bytes[4].is_ascii_digit()
    {
        return false;
    }
    let hour = (bytes[0] - b'0') * 10 + (bytes[1] - b'0');
    let minute = (bytes[3] - b'0') * 10 + (bytes[4] - b'0');
    hour <= 23 && minute <= 59
}

/// Decide whether an event monitor `spec` matches a host event.
pub fn event_matches(
    spec: &MonitorConfig,
    event_name: &str,
    bundle_id: Option<&str>,
    payload: &serde_json::Value,
) -> bool {
    if !spec
        .event
        .iter()
        .any(|pattern| glob_matches(pattern, event_name))
    {
        return false;
    }

    match event_name {
        "core:clock.minute" => {
            let Some(time) = payload.get("time").and_then(serde_json::Value::as_str) else {
                return false;
            };
            if !is_valid_clock_time(time) || !spec.at.iter().any(|t| t == time) {
                return false;
            }
            if spec.days.is_empty() {
                return true;
            }
            let Some(weekday) = payload.get("weekday").and_then(serde_json::Value::as_str) else {
                return false;
            };
            spec.days
                .iter()
                .any(|day| day.eq_ignore_ascii_case(weekday))
        }
        "core:user.idle" => {
            payload.get("seconds").and_then(serde_json::Value::as_i64) == Some(spec.idle_s)
        }
        "core:user.active" => {
            payload
                .get("idle_seconds")
                .and_then(serde_json::Value::as_i64)
                .unwrap_or(0)
                >= spec.idle_s
        }
        "core:usb.attached" | "core:usb.detached" => spec
            .usb
            .as_ref()
            .is_none_or(|filter| filter.matches(payload)),
        _ => match spec.app_filter() {
            Some(want) => {
                let actual = bundle_id
                    .filter(|b| !b.is_empty())
                    .or_else(|| payload.get("bundle_id").and_then(serde_json::Value::as_str));
                actual == Some(want)
            }
            None => true,
        },
    }
}

/// Environment variables supplied to an event monitor's executable `run` steps.
pub fn event_environment(
    monitor: &str,
    event_name: &str,
    payload: &serde_json::Value,
) -> BTreeMap<String, String> {
    let mut env = BTreeMap::new();
    env.insert("FLASH_MONITOR".to_owned(), monitor.to_owned());
    env.insert("FLASH_EVENT".to_owned(), event_name.to_owned());
    if let Some(map) = payload.as_object() {
        for (key, value) in map {
            let var_name = format!("FLASH_EVENT_{}", key.to_uppercase());
            match value {
                serde_json::Value::String(text) => {
                    env.insert(var_name, text.clone());
                }
                serde_json::Value::Bool(flag) => {
                    env.insert(var_name, if *flag { "1" } else { "0" }.to_owned());
                }
                serde_json::Value::Number(num) => {
                    if let Some(i) = num.as_i64() {
                        env.insert(var_name, i.to_string());
                    } else if let Some(u) = num.as_u64() {
                        env.insert(var_name, u.to_string());
                    } else if let Some(f) = num.as_f64() {
                        env.insert(var_name, f.to_string());
                    }
                }
                serde_json::Value::Array(items) => {
                    if items.iter().all(serde_json::Value::is_string) {
                        let joined: Vec<&str> =
                            items.iter().filter_map(serde_json::Value::as_str).collect();
                        env.insert(var_name, joined.join("\n"));
                    }
                }
                serde_json::Value::Null | serde_json::Value::Object(_) => {}
            }
        }
    }
    env
}

/// Environment variables supplied to a value monitor's executable `run` steps.
pub fn value_environment(
    monitor: &str,
    display: &str,
    level: MonitorLevel,
) -> BTreeMap<String, String> {
    let mut env = BTreeMap::new();
    env.insert("FLASH_MONITOR".to_owned(), monitor.to_owned());
    env.insert("FLASH_VALUE".to_owned(), display.to_owned());
    env.insert("FLASH_STATE".to_owned(), level.as_str().to_owned());
    env
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    fn base_event_monitor(events: &[&str]) -> MonitorConfig {
        MonitorConfig {
            id: "test".to_owned(),
            origin: "config".to_owned(),
            enabled: true,
            value: None,
            message: None,
            detail: None,
            warning: None,
            error: None,
            direction: MonitorDirection::Above,
            interval_s: DEFAULT_INTERVAL_S,
            event: events.iter().map(|s| (*s).to_owned()).collect(),
            app: None,
            usb: None,
            idle_s: DEFAULT_IDLE_S,
            at: Vec::new(),
            days: Vec::new(),
            run: Vec::new(),
            timeout_s: DEFAULT_TIMEOUT_S,
            cooldown_s: 0,
            alert: true,
            notify: false,
            fires: None,
        }
    }

    #[test]
    fn glob_matches_exact_prefix_suffix_middle_and_wildcards() {
        assert!(!glob_matches("", "core:apps.launched"));
        assert!(glob_matches("*", ""));
        assert!(glob_matches("*", "anything"));
        assert!(glob_matches("core:system.woke", "core:system.woke"));
        assert!(!glob_matches("core:system.woke", "core:system.slept"));
        assert!(glob_matches("core:apps.*", "core:apps.launched"));
        assert!(glob_matches("core:apps.*", "core:apps.terminated"));
        assert!(!glob_matches("core:apps.*", "core:focus.changed"));
        assert!(glob_matches("core:*.changed", "core:focus.changed"));
        assert!(glob_matches("core:*.changed", "core:displays.changed"));
        assert!(!glob_matches("core:*.changed", "core:focus.opened"));
        assert!(glob_matches("a*b*c", "axxxbyyyc"));
        assert!(!glob_matches("a*a", "a"));
        assert!(glob_matches(" core:screen.* ", "core:screen.locked"));
    }

    #[test]
    fn event_matches_app_filter_from_arg_or_payload() {
        let mut spec = base_event_monitor(&["core:apps.*"]);
        spec.app = Some("com.apple.Safari".to_owned());

        assert!(event_matches(
            &spec,
            "core:apps.launched",
            None,
            &json!({"bundle_id": "com.apple.Safari"})
        ));
        assert!(event_matches(
            &spec,
            "core:apps.launched",
            Some("com.apple.Safari"),
            &json!({})
        ));
        assert!(!event_matches(
            &spec,
            "core:apps.launched",
            None,
            &json!({"bundle_id": "com.apple.Notes"})
        ));
        assert!(!event_matches(
            &spec,
            "core:focus.changed",
            Some("com.apple.Safari"),
            &json!({})
        ));

        let any = base_event_monitor(&["core:screen.*"]);
        assert!(event_matches(
            &any,
            "core:screen.unlocked",
            None,
            &json!({})
        ));
    }

    #[test]
    fn event_matches_usb_vendor_product_and_case_insensitive_name() {
        let mut spec = base_event_monitor(&["core:usb.*"]);
        spec.usb = Some(UsbFilter {
            vendor_id: Some(0x05ac),
            product_id: Some(0x1234),
            name: Some("yubikey".to_owned()),
        });

        assert!(event_matches(
            &spec,
            "core:usb.attached",
            None,
            &json!({"vendor_id": 0x05ac, "product_id": 0x1234, "name": "YubiKey 5C Nano"})
        ));
        assert!(event_matches(
            &spec,
            "core:usb.detached",
            None,
            &json!({"vendor_id": 0x05ac, "product_id": 0x1234, "name": "My YUBIKEY"})
        ));
        assert!(!event_matches(
            &spec,
            "core:usb.attached",
            None,
            &json!({"vendor_id": 0x05ac, "product_id": 0x9999, "name": "YubiKey 5C"})
        ));
        assert!(!event_matches(
            &spec,
            "core:usb.attached",
            None,
            &json!({"vendor_id": 0x05ac, "product_id": 0x1234})
        ));

        let any_usb = base_event_monitor(&["core:usb.attached"]);
        assert!(event_matches(
            &any_usb,
            "core:usb.attached",
            None,
            &json!({"name": "Anything"})
        ));
    }

    #[test]
    fn event_matches_idle_and_active_thresholds() {
        let mut spec = base_event_monitor(&["core:user.*"]);
        spec.idle_s = 600;

        assert!(event_matches(
            &spec,
            "core:user.idle",
            None,
            &json!({"seconds": 600})
        ));
        assert!(!event_matches(
            &spec,
            "core:user.idle",
            None,
            &json!({"seconds": 300})
        ));
        assert!(!event_matches(
            &spec,
            "core:user.active",
            None,
            &json!({"idle_seconds": 599})
        ));
        assert!(event_matches(
            &spec,
            "core:user.active",
            None,
            &json!({"idle_seconds": 600})
        ));
        assert!(event_matches(
            &spec,
            "core:user.active",
            None,
            &json!({"idle_seconds": 900})
        ));
    }

    #[test]
    fn event_matches_clock_hh_mm_and_weekdays() {
        let mut spec = base_event_monitor(&["core:clock.minute"]);
        spec.at = vec!["09:55".to_owned(), "17:00".to_owned()];
        spec.days = vec!["mon".to_owned(), "Fri".to_owned()];

        assert!(event_matches(
            &spec,
            "core:clock.minute",
            None,
            &json!({"time": "09:55", "weekday": "mon"})
        ));
        assert!(event_matches(
            &spec,
            "core:clock.minute",
            None,
            &json!({"time": "17:00", "weekday": "FRI"})
        ));
        assert!(!event_matches(
            &spec,
            "core:clock.minute",
            None,
            &json!({"time": "09:55", "weekday": "sat"})
        ));
        assert!(!event_matches(
            &spec,
            "core:clock.minute",
            None,
            &json!({"time": "9:55", "weekday": "mon"})
        ));
        assert!(!event_matches(
            &spec,
            "core:clock.minute",
            None,
            &json!({"time": "09:56", "weekday": "mon"})
        ));

        spec.days.clear();
        assert!(event_matches(
            &spec,
            "core:clock.minute",
            None,
            &json!({"time": "09:55", "weekday": "sun"})
        ));
    }

    #[test]
    fn environments_encode_event_and_value_fields() {
        let env = event_environment(
            "docked",
            "core:displays.changed",
            &json!({
                "added": ["Studio Display", "Pro Display"],
                "removed": [],
                "count": 2,
                "pid": 7,
                "active": true,
                "muted": false,
                "ratio": 1.5,
                "nested": {"a": 1},
                "mixed": ["a", 2],
                "empty": null
            }),
        );
        assert_eq!(env.get("FLASH_MONITOR").map(String::as_str), Some("docked"));
        assert_eq!(
            env.get("FLASH_EVENT").map(String::as_str),
            Some("core:displays.changed")
        );
        assert_eq!(
            env.get("FLASH_EVENT_ADDED").map(String::as_str),
            Some("Studio Display\nPro Display")
        );
        assert_eq!(env.get("FLASH_EVENT_REMOVED").map(String::as_str), Some(""));
        assert_eq!(env.get("FLASH_EVENT_COUNT").map(String::as_str), Some("2"));
        assert_eq!(env.get("FLASH_EVENT_PID").map(String::as_str), Some("7"));
        assert_eq!(env.get("FLASH_EVENT_ACTIVE").map(String::as_str), Some("1"));
        assert_eq!(env.get("FLASH_EVENT_MUTED").map(String::as_str), Some("0"));
        assert_eq!(
            env.get("FLASH_EVENT_RATIO").map(String::as_str),
            Some("1.5")
        );
        assert!(!env.contains_key("FLASH_EVENT_NESTED"));
        assert!(!env.contains_key("FLASH_EVENT_MIXED"));
        assert!(!env.contains_key("FLASH_EVENT_EMPTY"));

        let val_env = value_environment("battery", "8%", MonitorLevel::Error);
        assert_eq!(
            val_env.get("FLASH_MONITOR").map(String::as_str),
            Some("battery")
        );
        assert_eq!(val_env.get("FLASH_VALUE").map(String::as_str), Some("8%"));
        assert_eq!(
            val_env.get("FLASH_STATE").map(String::as_str),
            Some("error")
        );
    }
}
