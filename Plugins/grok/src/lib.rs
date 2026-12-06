//! Standalone zero-unsafe Grok plugin: `!grok` prompting, `@grok` session
//! finder (`grok sessions list`), `grok usage`/`grok refresh`, and
//! `#{flash.grok.quota}` (CLI-first `grok usage --json` + `~/.grok/auth.json`
//! billing endpoint fallback).

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use flash_ai_common::chat;
use flash_ai_common::quota::{
    Entry, STDERR_LIMIT, STDOUT_LIMIT, TokenFetch, after_token_fetch, curl_get, expand_user_path,
    load_or_migrate_legacy_quota, local_utc_offset, metric, parse_epoch, parse_rfc3339,
    safe_header_value, save_json_state, unix_now, usage_percent, wants_fetch,
};
use flash_plugin::{
    Alert, CallCtx, CommandView, Context, DoctorCheckEntry, DoctorCheckReply, DoctorStatus, Item,
    ItemBuilder, ItemsQueryParams, LogLevel, ObservedCadences, PerformOutcome, PerformParams,
    Plugin, Published, TimerPriority, which,
};
use serde_json::Value;

pub const GROK_USAGE_URL: &str = "https://cli-chat-proxy.grok.com/v1/billing?format=credits";
const GROK_HOME: &str = "https://grok.com/";
const GROK_TEMPLATE: &str = "https://grok.com/?q={query}";
const AUTH_FILE_SETTING: &str = "auth_file";
const QUOTA_TICK: Duration = Duration::from_secs(60);
const CLI_TIMEOUT: Duration = Duration::from_secs(6);
const STATE_FILE: &str = "quota.json";

/// Parse Grok Build weekly quota from the billing JSON response.
pub fn parse_grok_usage(raw: &str) -> Option<Entry> {
    let root: Value = serde_json::from_str(raw).ok()?;
    let config = root.get("config")?.as_object()?;
    let period = config.get("currentPeriod")?.as_object()?;
    if period.get("type").and_then(Value::as_str) != Some("USAGE_PERIOD_TYPE_WEEKLY") {
        return None;
    }
    let reset =
        parse_epoch(period.get("end")).or_else(|| parse_epoch(config.get("billingPeriodEnd")));
    let used = config
        .get("productUsage")
        .and_then(Value::as_array)
        .and_then(|products| {
            products
                .iter()
                .filter_map(Value::as_object)
                .find(|entry| entry.get("product").and_then(Value::as_str) == Some("GrokBuild"))
        })
        .map(|entry| usage_percent(entry.get("usagePercent")).unwrap_or(0.0))
        .unwrap_or(0.0);
    Some(Entry::window(used, reset))
}

/// Select the longest-lived non-expired access token from `~/.grok/auth.json`.
pub fn select_grok_token(credentials: &Value, now: u64) -> (Option<String>, bool) {
    let Some(credentials) = credentials.as_object() else {
        return (None, false);
    };
    let mut usable: Option<(u64, &str)> = None;
    let mut expired = false;
    for entry in credentials.values().filter_map(Value::as_object) {
        let Some(token) = entry
            .get("key")
            .and_then(Value::as_str)
            .filter(|t| safe_header_value(t))
        else {
            continue;
        };
        let expires_at = entry
            .get("expires_at")
            .and_then(Value::as_str)
            .and_then(parse_rfc3339);
        match expires_at {
            Some(ts) if ts <= now => expired = true,
            None => {
                usable.get_or_insert((0, token));
            }
            Some(ts) => {
                if usable.is_none_or(|(best, _)| ts > best) {
                    usable = Some((ts, token));
                }
            }
        }
    }
    match usable {
        Some((_, token)) => (Some(token.to_owned()), false),
        None => (None, expired),
    }
}

pub fn grok_curl_config(token: &str) -> String {
    format!(
        "header = \"Authorization: Bearer {token}\"\n\
         header = \"Accept: application/json\"\n\
         header = \"x-grok-client-identifier: grok-shell\"\n\
         header = \"X-XAI-Token-Auth: xai-grok-cli\"\n"
    )
}

/// Parse `grok usage --json` output (`UsageReport` / `PlanUsage` / `UsageLimit`)
/// or the legacy billing API response.
pub fn parse_grok_cli_usage(raw: &str) -> Option<Entry> {
    if let Some(entry) = parse_grok_usage(raw) {
        return Some(entry);
    }
    let root: Value = serde_json::from_str(raw).ok()?;
    let candidates = [
        Some(&root),
        root.get("ok"),
        root.get("usage"),
        root.get("planUsage"),
        root.get("plan_usage"),
        root.get("data"),
        root.get("result"),
    ];
    for candidate in candidates.into_iter().flatten() {
        if let Some(entry) = flash_ai_common::quota::window_from(Some(candidate)) {
            return Some(entry);
        }
    }
    None
}

async fn run_grok_cli(data_dir: &Path, args: &[&str], timeout: Duration) -> Option<String> {
    let grok = which::resolve_cli("grok").await?;
    let mut cmd = which::cli_command(&grok);
    cmd.args(args);
    let output =
        flash_plugin::process::capture(&mut cmd, None, timeout, STDOUT_LIMIT, STDERR_LIMIT)
            .await
            .ok()?;
    if output.status.success() {
        return Some(String::from_utf8_lossy(&output.stdout).into_owned());
    }
    let stderr = String::from_utf8_lossy(&output.stderr);
    if stderr.contains("GROK_AGENT_HOST_RUNTIME_DIR") {
        let runtime_dir = data_dir.join("runtime");
        if tokio::fs::create_dir_all(&runtime_dir).await.is_ok() {
            use std::os::unix::fs::PermissionsExt;
            let _ =
                tokio::fs::set_permissions(&runtime_dir, std::fs::Permissions::from_mode(0o700))
                    .await;
            let mut retry = which::cli_command(&grok);
            retry
                .env("GROK_AGENT_HOST_RUNTIME_DIR", &runtime_dir)
                .args(args);
            if let Ok(retried) = flash_plugin::process::capture(
                &mut retry,
                None,
                timeout,
                STDOUT_LIMIT,
                STDERR_LIMIT,
            )
            .await
                && retried.status.success()
            {
                return Some(String::from_utf8_lossy(&retried.stdout).into_owned());
            }
        }
    }
    None
}

async fn fetch_grok_cli(data_dir: &Path) -> Option<Entry> {
    let stdout = run_grok_cli(data_dir, &["usage", "--json"], CLI_TIMEOUT).await?;
    parse_grok_cli_usage(&stdout)
}

pub async fn fetch_grok_billing(auth_file: &Path, now: u64) -> TokenFetch {
    let Ok(bytes) = tokio::fs::read(auth_file).await else {
        return TokenFetch::Failed;
    };
    let Ok(credentials) = serde_json::from_slice::<Value>(&bytes) else {
        return TokenFetch::Failed;
    };
    drop(bytes);
    let (token, expired) = select_grok_token(&credentials, now);
    drop(credentials);
    let Some(token) = token else {
        return if expired {
            TokenFetch::Expired
        } else {
            TokenFetch::Failed
        };
    };
    let config = grok_curl_config(&token);
    drop(token);
    match curl_get(GROK_USAGE_URL, config)
        .await
        .as_deref()
        .and_then(parse_grok_usage)
    {
        Some(window) => TokenFetch::Window(window),
        None => TokenFetch::Failed,
    }
}

async fn fetch_grok(data_dir: &Path, auth_file: Option<&Path>, now: u64) -> TokenFetch {
    if let Some(entry) = fetch_grok_cli(data_dir).await {
        return TokenFetch::Window(entry);
    }
    match auth_file {
        Some(path) => fetch_grok_billing(path, now).await,
        None => TokenFetch::Failed,
    }
}

#[derive(Default)]
struct QuotaRuntime {
    loaded: bool,
    entry: Entry,
    published: Published<String>,
}

#[derive(Default)]
pub struct GrokPlugin {
    runtime: Arc<tokio::sync::Mutex<QuotaRuntime>>,
    auth_file: OnceLock<Option<PathBuf>>,
    observed: Arc<Mutex<bool>>,
    cadences: ObservedCadences,
}

pub fn plugin() -> GrokPlugin {
    GrokPlugin::default()
}

impl GrokPlugin {
    fn resolve_auth_file(&self, ctx: &Context) -> Option<PathBuf> {
        self.auth_file
            .get_or_init(|| {
                let home = std::env::var_os("HOME").map(PathBuf::from);
                let configured = ctx.config_str(AUTH_FILE_SETTING);
                let raw = if configured.trim().is_empty() {
                    "~/.grok/auth.json"
                } else {
                    configured.as_str()
                };
                expand_user_path(raw, home.as_deref()).ok()
            })
            .clone()
    }
}

fn state_path(ctx: &Context) -> PathBuf {
    ctx.data_dir().join(STATE_FILE)
}

async fn ensure_loaded(ctx: &Context, rt: &mut QuotaRuntime) {
    if rt.loaded {
        return;
    }
    rt.entry = load_or_migrate_legacy_quota(ctx.data_dir(), STATE_FILE, "grok").await;
    rt.loaded = true;
}

fn publish(ctx: &Context, rt: &mut QuotaRuntime, now: u64) -> String {
    let rendered = metric(Some(&rt.entry), now, &local_utc_offset);
    if let Some(next) = rt.published.update(rendered.clone()) {
        ctx.status([("quota", next.as_str())]);
    }
    rendered
}

async fn refresh(
    ctx: &Context,
    shared: &Arc<tokio::sync::Mutex<QuotaRuntime>>,
    auth_file: Option<PathBuf>,
    force: bool,
) -> String {
    let mut rt = shared.lock().await;
    ensure_loaded(ctx, &mut rt).await;
    let now = unix_now();
    if force || wants_fetch(&rt.entry, now) {
        let outcome = fetch_grok(ctx.data_dir(), auth_file.as_deref(), now).await;
        let next = after_token_fetch(rt.entry.clone(), now, outcome);
        if next != rt.entry {
            rt.entry = next;
            if !save_json_state(&state_path(ctx), &rt.entry).await {
                ctx.log(LogLevel::Warn, "[grok] quota state write failed");
            }
        }
    }
    publish(ctx, &mut rt, now)
}

impl Plugin for GrokPlugin {
    fn id(&self) -> &'static str {
        "grok"
    }

    async fn on_start(&self, ctx: Context) {
        {
            let mut rt = self.runtime.lock().await;
            ensure_loaded(&ctx, &mut rt).await;
            publish(&ctx, &mut rt, unix_now());
        }
        let shared = Arc::clone(&self.runtime);
        let observed = Arc::clone(&self.observed);
        let auth_file = self.resolve_auth_file(&ctx);
        self.cadences
            .every(&ctx, QUOTA_TICK, TimerPriority::Low, move |ctx| {
                let shared = Arc::clone(&shared);
                let auth = auth_file.clone();
                let is_obs = *observed.lock().unwrap_or_else(|e| e.into_inner());
                async move {
                    if is_obs {
                        let _ = refresh(&ctx, &shared, auth, false).await;
                    }
                }
            });
    }

    async fn on_observed(&self, ctx: Context, segments: Vec<String>) {
        self.cadences.observe(&segments);
        let wants_quota = segments.iter().any(|s| s == "quota");
        let gained = {
            let mut obs = self.observed.lock().unwrap_or_else(|e| e.into_inner());
            let was = *obs;
            *obs = wants_quota;
            wants_quota && !was
        };
        if gained {
            let shared = Arc::clone(&self.runtime);
            let auth = self.resolve_auth_file(&ctx);
            tokio::spawn(async move {
                let _ = refresh(&ctx, &shared, auth, false).await;
            });
        }
    }

    async fn query(&self, call: CallCtx, params: ItemsQueryParams) -> Result<Vec<Item>, String> {
        if params.source.as_deref() != Some("sessions") || !params.scoped.unwrap_or(false) {
            return Ok(Vec::new());
        }
        let Some(stdout) = run_grok_cli(
            call.data_dir(),
            &["sessions", "list", "--all", "--limit", "25"],
            CLI_TIMEOUT,
        )
        .await
        else {
            return Ok(Vec::new());
        };
        let q = params.query.trim().to_lowercase();
        let items = stdout
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty() && !line.starts_with("ID"))
            .filter(|line| q.is_empty() || line.to_lowercase().contains(&q))
            .enumerate()
            .map(|(idx, line)| {
                let id = line
                    .split_whitespace()
                    .next()
                    .map(ToOwned::to_owned)
                    .unwrap_or_else(|| format!("grok-{idx}"));
                let resume = format!("grok --resume {id}");
                ItemBuilder::new(id, line.to_owned())
                    .copy_text(resume)
                    .build()
            })
            .collect();
        Ok(items)
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        let Some(cmd) = CommandView::from_params(&params) else {
            return PerformOutcome::Unhandled;
        };
        let sub = cmd.subcommand.to_lowercase();
        match sub.as_str() {
            "grok" => {
                chat::open_web_and_autosend(&call, GROK_HOME, Some(GROK_TEMPLATE), &cmd.query())
                    .await
            }
            "usage" => {
                let auth = self.resolve_auth_file(&call);
                let text = refresh(&call, &self.runtime, auth, false).await;
                PerformOutcome::ok().alert(Alert {
                    title: "Grok quota".to_owned(),
                    value: Some(text),
                    widest_value: None,
                })
            }
            "refresh" => {
                let auth = self.resolve_auth_file(&call);
                let text = refresh(&call, &self.runtime, auth, true).await;
                PerformOutcome::ok().alert(Alert {
                    title: "Grok quota refreshed".to_owned(),
                    value: Some(text),
                    widest_value: None,
                })
            }
            _ => PerformOutcome::Unhandled,
        }
    }

    async fn doctor_check(&self, call: CallCtx) -> DoctorCheckReply {
        let cli = which::resolve_cli("grok").await;
        let auth = self.resolve_auth_file(&call);
        let has_auth = match auth.as_ref() {
            Some(p) => tokio::fs::metadata(p)
                .await
                .map(|m| m.is_file())
                .unwrap_or(false),
            None => false,
        };
        DoctorCheckReply {
            status: DoctorStatus::Ok,
            checks: vec![
                DoctorCheckEntry {
                    name: "cli".to_owned(),
                    status: if cli.is_some() {
                        DoctorStatus::Ok
                    } else {
                        DoctorStatus::Warn
                    },
                    detail: Some(
                        cli.map(|p| p.display().to_string())
                            .unwrap_or_else(|| "grok CLI not found on PATH".to_owned()),
                    ),
                },
                DoctorCheckEntry {
                    name: "auth_file".to_owned(),
                    status: if has_auth {
                        DoctorStatus::Ok
                    } else {
                        DoctorStatus::Warn
                    },
                    detail: auth.map(|p| p.display().to_string()),
                },
            ],
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parses_grok_weekly_billing_response() {
        let raw = r#"{
            "config":{
                "currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-12-10T00:00:00Z"},
                "productUsage":[{"product":"GrokBuild","usagePercent":33.0}]
            }
        }"#;
        let entry = parse_grok_usage(raw).expect("weekly grok");
        assert_eq!(entry.used_percent, Some(33.0));
        assert!(entry.resets_at.is_some());
    }

    #[test]
    fn selects_longest_lived_grok_token() {
        let creds = json!({
            "expired": {"key": "old", "expires_at": "2020-01-01T00:00:00Z"},
            "fresh": {"key": "fresh-tok", "expires_at": "2030-01-01T00:00:00Z"}
        });
        assert_eq!(
            select_grok_token(&creds, 1_750_000_000),
            (Some("fresh-tok".to_owned()), false)
        );
    }

    #[test]
    fn parses_grok_cli_usage_report_and_plan_usage() {
        let wrapped = r#"{"ok":{"period":"weekly","usedPercent":15.0,"resetsAtMs":1796905118000}}"#;
        let entry = parse_grok_cli_usage(wrapped).expect("wrapped ok");
        assert_eq!(entry.used_percent, Some(15.0));
        assert_eq!(entry.resets_at, Some(1_796_905_118));

        let flat = r#"{"period":"weekly","usedPercent":42.0,"resetsAt":"2026-12-10T12:18:38Z"}"#;
        let entry2 = parse_grok_cli_usage(flat).expect("flat usage");
        assert_eq!(entry2.used_percent, Some(42.0));
        assert_eq!(entry2.resets_at, Some(1_796_905_118));
    }
}
