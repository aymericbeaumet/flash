//! Shared AI quota state, rolling-window formatting (`86%↻5d`), atomic 0600
//! persistence, and read-only curl helpers (zero `unsafe`).

use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;

pub const UNKNOWN: &str = "\u{2014}";
pub const ARROW: char = '\u{21bb}';
/// A fetched reading is reused for two minutes.
pub const FETCH_TTL: u64 = 120;
/// A failed fetch waits five minutes before the next attempt.
pub const RETRY_SECONDS: u64 = 300;
pub const WEEK_SECONDS: u64 = 7 * 86_400;
pub const FIVE_HOUR_SECONDS: u64 = 5 * 3_600;
/// Epochs at or above this are milliseconds.
const MILLIS_THRESHOLD: f64 = 100_000_000_000.0;
const MINUTE: u64 = 60;
const HOUR: u64 = 3_600;
const DAY: i64 = 86_400;
const CURL: &str = "/usr/bin/curl";
pub const FETCH_TIMEOUT: Duration = Duration::from_secs(6);
pub const STDOUT_LIMIT: usize = 1024 * 1024;
pub const STDERR_LIMIT: usize = 64 * 1024;

/// One quota window's persisted state: percentages and timestamps only.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Entry {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub used_percent: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resets_at: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fetched_at: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub retry_at: Option<u64>,
}

impl Entry {
    pub fn window(used_percent: f64, resets_at: Option<u64>) -> Self {
        Self {
            used_percent: Some(used_percent),
            resets_at,
            ..Self::default()
        }
    }

    pub fn has_reading(&self) -> bool {
        self.used_percent.is_some()
    }
}

/// Outcome of a read-only token-authenticated fetch.
#[derive(Clone, Debug, PartialEq)]
pub enum TokenFetch {
    Window(Entry),
    /// Stored token expired: the provider's CLI renews it, so the next tick
    /// simply re-reads credentials without imposing a 5-minute failure backoff.
    Expired,
    Failed,
}

pub fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

/// Whole percent left, capped at 99 so the status bar never widens to `100%`.
pub fn remaining_percent(used: f64) -> i64 {
    (100 - used.floor() as i64).clamp(0, 100).min(99)
}

/// The machine's UTC offset, in seconds, at `epoch`.
pub fn local_utc_offset(epoch: u64) -> i64 {
    let Ok(secs) = i64::try_from(epoch) else {
        return 0;
    };
    let Ok(ts) = jiff::Timestamp::from_second(secs) else {
        return 0;
    };
    i64::from(jiff::tz::TimeZone::system().to_offset(ts).seconds())
}

fn local_day(epoch: u64, offset: &dyn Fn(u64) -> i64) -> i64 {
    (epoch as i64 + offset(epoch)).div_euclid(DAY)
}

/// `30min`, `20h`, then whole local calendar days (`1d` at least).
pub fn quota_reset_delay(now: u64, reset: u64, offset: &dyn Fn(u64) -> i64) -> String {
    let remaining = reset.saturating_sub(now);
    if remaining < HOUR {
        return format!("{}min", remaining / MINUTE);
    }
    if remaining < DAY as u64 {
        return format!("{}h", remaining / HOUR);
    }
    let days = local_day(reset, offset) - local_day(now, offset);
    format!("{}d", days.max(1))
}

/// Active window reading at `now`, rolling past a passed reset by `window_secs`.
pub fn current_window_with_period(
    entry: &Entry,
    now: u64,
    window_secs: u64,
) -> Option<(f64, Option<u64>)> {
    let used = entry.used_percent?;
    let Some(mut reset) = entry.resets_at else {
        return Some((used, None));
    };
    if reset <= now && window_secs > 0 {
        reset += ((now - reset) / window_secs + 1) * window_secs;
        return Some((0.0, Some(reset)));
    }
    Some((used, Some(reset)))
}

pub fn current_window(entry: &Entry, now: u64) -> Option<(f64, Option<u64>)> {
    current_window_with_period(entry, now, WEEK_SECONDS)
}

pub fn metric_with_period(
    entry: Option<&Entry>,
    now: u64,
    window_secs: u64,
    offset: &dyn Fn(u64) -> i64,
) -> String {
    let Some((used, reset)) =
        entry.and_then(|entry| current_window_with_period(entry, now, window_secs))
    else {
        return UNKNOWN.to_string();
    };
    let mut text = format!("{}%", remaining_percent(used));
    if let Some(reset) = reset {
        text.push(ARROW);
        text.push_str(&quota_reset_delay(now, reset, offset));
    }
    text
}

pub fn metric(entry: Option<&Entry>, now: u64, offset: &dyn Fn(u64) -> i64) -> String {
    metric_with_period(entry, now, WEEK_SECONDS, offset)
}

pub fn usage_percent(value: Option<&Value>) -> Option<f64> {
    let value = value?.as_f64()?;
    (value.is_finite() && (0.0..=100.0).contains(&value)).then_some(value)
}

pub fn parse_rfc3339(value: &str) -> Option<u64> {
    let ts: jiff::Timestamp = value.parse().ok()?;
    let secs = ts.as_second();
    (secs > 0).then(|| u64::try_from(secs).ok()).flatten()
}

pub fn parse_epoch(value: Option<&Value>) -> Option<u64> {
    match value? {
        Value::Number(number) => {
            let seconds = match number.as_u64() {
                Some(integer) => integer,
                None => {
                    let float = number.as_f64()?;
                    if !float.is_finite() || float < 0.0 {
                        return None;
                    }
                    float as u64
                }
            };
            let normalized = if seconds as f64 >= MILLIS_THRESHOLD {
                seconds / 1_000
            } else {
                seconds
            };
            (normalized > 0).then_some(normalized)
        }
        Value::String(text) => parse_rfc3339(text),
        _ => None,
    }
}

pub fn window_from(value: Option<&Value>) -> Option<Entry> {
    let object = value?.as_object()?;
    let used = ["used_percent", "used_percentage", "usedPercent"]
        .into_iter()
        .find_map(|key| usage_percent(object.get(key)))
        .or_else(|| {
            [
                "remaining_percent",
                "remaining_percentage",
                "remainingPercent",
            ]
            .into_iter()
            .find_map(|key| usage_percent(object.get(key)))
            .map(|rem| (100.0 - rem).clamp(0.0, 100.0))
        })?;
    let reset = ["resets_at", "resetsAt", "resets_at_ms", "resetsAtMs"]
        .into_iter()
        .find_map(|key| {
            object
                .get(key)
                .filter(|v| !v.is_null())
                .and_then(|v| parse_epoch(Some(v)))
        });
    Some(Entry::window(used, reset))
}

pub fn due(entry: &Entry, now: u64) -> bool {
    if entry.retry_at.is_some_and(|retry_at| now < retry_at) {
        return false;
    }
    entry
        .fetched_at
        .is_none_or(|fetched_at| now.saturating_sub(fetched_at) >= FETCH_TTL)
}

pub fn wants_fetch(entry: &Entry, now: u64) -> bool {
    !entry.has_reading() || due(entry, now)
}

pub fn after_window_fetch(mut entry: Entry, now: u64, window: Option<Entry>) -> Entry {
    match window {
        Some(mut next) => {
            next.fetched_at = Some(now);
            next.retry_at = None;
            next
        }
        None => {
            entry.retry_at = Some(now + RETRY_SECONDS);
            entry
        }
    }
}

pub fn after_token_fetch(mut entry: Entry, now: u64, fetch: TokenFetch) -> Entry {
    match fetch {
        TokenFetch::Window(mut next) => {
            next.fetched_at = Some(now);
            next.retry_at = None;
            next
        }
        TokenFetch::Expired => {
            entry.retry_at = None;
            entry
        }
        TokenFetch::Failed => {
            entry.retry_at = Some(now + RETRY_SECONDS);
            entry
        }
    }
}

pub fn safe_header_value(value: &str) -> bool {
    !value.is_empty()
        && value
            .bytes()
            .all(|byte| byte.is_ascii_graphic() && byte != b'"' && byte != b'\\')
}

pub fn ok_body(stdout: &str) -> Option<&str> {
    let (body, status) = stdout.rsplit_once('\n')?;
    (status.trim() == "200").then_some(body)
}

/// Issue a read-only HTTPS GET via `/usr/bin/curl`, passing auth headers via
/// stdin (`-K -`) so tokens never appear in `argv` or logs.
pub async fn curl_get(url: &str, config: String) -> Option<String> {
    let mut command = Command::new(CURL);
    command.args([
        "-sS",
        "--max-time",
        "5",
        "--connect-timeout",
        "3",
        "-K",
        "-",
        "-w",
        "\n%{http_code}",
        url,
    ]);
    let output = flash_plugin::process::capture(
        &mut command,
        Some(config.into_bytes()),
        FETCH_TIMEOUT,
        STDOUT_LIMIT,
        STDERR_LIMIT,
    )
    .await
    .ok()?;
    if !output.status.success() {
        return None;
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    ok_body(&stdout).map(ToOwned::to_owned)
}

/// Expand `~/` against `home` and require an absolute path.
pub fn expand_user_path(raw: &str, home: Option<&Path>) -> Result<PathBuf, &'static str> {
    let path = match raw.strip_prefix("~/") {
        Some(rest) => home.ok_or("no_home")?.join(rest),
        None => PathBuf::from(raw),
    };
    if path.is_absolute() {
        Ok(path)
    } else {
        Err("not_absolute")
    }
}

pub async fn load_json_state<T: for<'de> Deserialize<'de> + Default>(path: &Path) -> T {
    tokio::fs::read(path)
        .await
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

/// Load a provider's persisted [`Entry`] from `<data_dir>/quota.json`, migrating
/// the provider's legacy `<data_dir>/../aiproviders/quotas.json` entry once
/// when no local reading exists yet.
pub async fn load_or_migrate_legacy_quota(
    data_dir: &Path,
    state_file: &str,
    legacy_key: &str,
) -> Entry {
    let path = data_dir.join(state_file);
    let current: Entry = load_json_state(&path).await;
    if current.has_reading() {
        return current;
    }
    let Some(legacy_path) = data_dir
        .parent()
        .map(|parent| parent.join("aiproviders").join("quotas.json"))
    else {
        return current;
    };
    let Ok(bytes) = tokio::fs::read(&legacy_path).await else {
        return current;
    };
    let Ok(Value::Object(root)) = serde_json::from_slice::<Value>(&bytes) else {
        return current;
    };
    let Some(entry_val) = root.get(legacy_key) else {
        return current;
    };
    let Ok(mut migrated) = serde_json::from_value::<Entry>(entry_val.clone()) else {
        return current;
    };
    if !migrated.has_reading() {
        return current;
    }
    migrated.retry_at = None;
    let _ = save_json_state(&path, &migrated).await;
    migrated
}

/// Atomically persist JSON state with mode `0600`.
pub async fn save_json_state<T: Serialize>(path: &Path, value: &T) -> bool {
    use std::os::unix::fs::PermissionsExt;

    let Some(parent) = path.parent() else {
        return false;
    };
    if tokio::fs::create_dir_all(parent).await.is_err() {
        return false;
    }
    let Ok(mut bytes) = serde_json::to_vec(value) else {
        return false;
    };
    bytes.push(b'\n');

    let temporary = path.with_extension(format!("json.tmp-{}", std::process::id()));
    let written = async {
        let mut file = tokio::fs::OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .mode(0o600)
            .open(&temporary)
            .await?;
        file.write_all(&bytes).await?;
        file.flush().await?;
        file.sync_all().await?;
        drop(file);
        tokio::fs::set_permissions(&temporary, std::fs::Permissions::from_mode(0o600)).await?;
        tokio::fs::rename(&temporary, path).await
    }
    .await;
    if written.is_err() {
        let _ = tokio::fs::remove_file(&temporary).await;
    }
    written.is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remaining_percent_caps_at_99() {
        assert_eq!(remaining_percent(0.0), 99);
        assert_eq!(remaining_percent(14.2), 86);
        assert_eq!(remaining_percent(100.0), 0);
    }

    #[test]
    fn metric_rolls_forward_after_passed_reset() {
        let entry = Entry::window(75.0, Some(1_000));
        let rendered = metric(Some(&entry), 1_000 + 3_600, &|_| 0);
        assert_eq!(rendered, "99%\u{21bb}7d");
    }

    #[test]
    fn parse_rfc3339_rejects_epoch_zero_placeholder() {
        assert_eq!(parse_rfc3339("1970-01-01T00:00:00Z"), None);
        assert_eq!(parse_rfc3339("2026-12-10T12:18:38Z"), Some(1_796_905_118));
    }

    #[test]
    fn window_from_accepts_resets_at_ms_and_remaining_percent() {
        let v = serde_json::json!({
            "usedPercent": 35.0,
            "resetsAtMs": 1_796_905_118_000_u64
        });
        let entry = window_from(Some(&v)).expect("entry");
        assert_eq!(entry.used_percent, Some(35.0));
        assert_eq!(entry.resets_at, Some(1_796_905_118));

        let v2 = serde_json::json!({
            "remainingPercent": 72.0,
            "resetsAt": "2026-12-10T12:18:38Z"
        });
        let entry2 = window_from(Some(&v2)).expect("entry2");
        assert_eq!(entry2.used_percent, Some(28.0));
        assert_eq!(entry2.resets_at, Some(1_796_905_118));
    }

    #[tokio::test]
    async fn migrates_legacy_aiproviders_quota_entry() {
        let root =
            std::env::temp_dir().join(format!("flash-ai-migrate-test-{}", std::process::id()));
        let _ = tokio::fs::remove_dir_all(&root).await;
        let legacy_dir = root.join("aiproviders");
        let claude_dir = root.join("claude");
        tokio::fs::create_dir_all(&legacy_dir).await.unwrap();
        tokio::fs::create_dir_all(&claude_dir).await.unwrap();
        tokio::fs::write(
            legacy_dir.join("quotas.json"),
            br#"{"claude":{"used_percent":26.0,"resets_at":1796209199,"fetched_at":1796164525}}"#,
        )
        .await
        .unwrap();

        let loaded = load_or_migrate_legacy_quota(&claude_dir, "quota.json", "claude").await;
        assert_eq!(loaded.used_percent, Some(26.0));
        assert_eq!(loaded.resets_at, Some(1_796_209_199));
        assert!(
            tokio::fs::metadata(claude_dir.join("quota.json"))
                .await
                .is_ok()
        );

        let _ = tokio::fs::remove_dir_all(&root).await;
    }
}
