//! Standalone zero-unsafe Claude plugin: `!claude` desktop/web prompting,
//! `claude usage` / `claude refresh` commands, and `#{flash.claude.quota}`.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use flash_ai_common::chat;
use flash_ai_common::quota::{
    Entry, FETCH_TIMEOUT, STDERR_LIMIT, STDOUT_LIMIT, TokenFetch, after_token_fetch, curl_get,
    load_or_migrate_legacy_quota, local_utc_offset, metric, parse_epoch, safe_header_value,
    save_json_state, unix_now, wants_fetch,
};
use flash_plugin::{
    Alert, CallCtx, CommandView, Context, DoctorCheckEntry, DoctorCheckReply, DoctorStatus,
    LogLevel, ObservedCadences, PerformOutcome, PerformParams, Plugin, Published, TimerPriority,
    which,
};
use serde_json::Value;
use tokio::process::Command;

pub const CLAUDE_USAGE_URL: &str = "https://api.anthropic.com/api/oauth/usage";
pub const CLAUDE_KEYCHAIN_SERVICE: &str = "Claude Code-credentials";
const CLAUDE_OAUTH_BETA: &str = "oauth-2025-04-20";
const SECURITY: &str = "/usr/bin/security";
const CLAUDE_HOME: &str = "https://claude.ai/new";
const CLAUDE_TEMPLATE: &str = "https://claude.ai/new?q={query}";
const CLAUDE_BUNDLES: &[&str] = &["com.anthropic.claudefordesktop"];
const QUOTA_TICK: Duration = Duration::from_secs(60);
const STATE_FILE: &str = "quota.json";

/// Extract the weekly (`seven_day`) utilization entry from Claude OAuth usage JSON.
pub fn parse_claude_usage(raw: &str) -> Option<Entry> {
    let root: Value = serde_json::from_str(raw).ok()?;
    let week = root.get("seven_day")?.as_object()?;
    let used = week
        .get("utilization")?
        .as_f64()
        .filter(|u| u.is_finite() && *u >= 0.0)?;
    Some(Entry::window(
        used.min(100.0),
        parse_epoch(week.get("resets_at")),
    ))
}

/// Extract Claude Code's OAuth access token without reading or writing refresh tokens.
pub fn select_claude_token(credentials: &Value, now: u64) -> (Option<String>, bool) {
    let Some(oauth) = credentials.get("claudeAiOauth").and_then(Value::as_object) else {
        return (None, false);
    };
    let Some(token) = oauth
        .get("accessToken")
        .and_then(Value::as_str)
        .filter(|t| safe_header_value(t))
    else {
        return (None, false);
    };
    match parse_epoch(oauth.get("expiresAt")) {
        Some(expires_at) if expires_at <= now => (None, true),
        _ => (Some(token.to_owned()), false),
    }
}

pub fn claude_curl_config(token: &str) -> String {
    format!(
        "header = \"Authorization: Bearer {token}\"\n\
         header = \"anthropic-beta: {CLAUDE_OAUTH_BETA}\"\n\
         header = \"Accept: application/json\"\n"
    )
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ClaudeCredentials {
    pub keychain_service: Option<&'static str>,
    pub file: Option<PathBuf>,
}

impl ClaudeCredentials {
    pub fn claude_code(home: Option<&Path>) -> Self {
        Self {
            keychain_service: Some(CLAUDE_KEYCHAIN_SERVICE),
            file: home.map(|h| h.join(".claude/.credentials.json")),
        }
    }

    async fn read_keychain(&self) -> Option<Value> {
        let service = self.keychain_service?;
        let mut command = Command::new(SECURITY);
        command.args(["find-generic-password", "-s", service, "-w"]);
        let output = flash_plugin::process::capture(
            &mut command,
            None,
            FETCH_TIMEOUT,
            STDOUT_LIMIT,
            STDERR_LIMIT,
        )
        .await
        .ok()?;
        output
            .status
            .success()
            .then(|| serde_json::from_slice::<Value>(&output.stdout).ok())
            .flatten()
    }

    async fn read_file(&self) -> Option<Value> {
        let bytes = tokio::fs::read(self.file.as_ref()?).await.ok()?;
        serde_json::from_slice(&bytes).ok()
    }

    /// Resolve a non-expired OAuth access token from Keychain first, falling
    /// back to `~/.claude/.credentials.json` if Keychain is missing or expired.
    pub async fn read_token(&self, now: u64) -> (Option<String>, bool) {
        let mut saw_expired = false;
        if let Some(stored) = self.read_keychain().await {
            let (token, expired) = select_claude_token(&stored, now);
            drop(stored);
            if token.is_some() {
                return (token, false);
            }
            saw_expired |= expired;
        }
        if let Some(stored) = self.read_file().await {
            let (token, expired) = select_claude_token(&stored, now);
            drop(stored);
            if token.is_some() {
                return (token, false);
            }
            saw_expired |= expired;
        }
        (None, saw_expired)
    }
}

pub async fn fetch_claude(credentials: &ClaudeCredentials, url: &str, now: u64) -> TokenFetch {
    let (token, expired) = credentials.read_token(now).await;
    let Some(token) = token else {
        return if expired {
            TokenFetch::Expired
        } else {
            TokenFetch::Failed
        };
    };
    let config = claude_curl_config(&token);
    drop(token);
    match curl_get(url, config)
        .await
        .as_deref()
        .and_then(parse_claude_usage)
    {
        Some(window) => TokenFetch::Window(window),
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
pub struct ClaudePlugin {
    runtime: Arc<tokio::sync::Mutex<QuotaRuntime>>,
    observed: Arc<Mutex<bool>>,
    cadences: ObservedCadences,
}

pub fn plugin() -> ClaudePlugin {
    ClaudePlugin::default()
}

fn state_path(ctx: &Context) -> PathBuf {
    ctx.data_dir().join(STATE_FILE)
}

async fn ensure_loaded(ctx: &Context, rt: &mut QuotaRuntime) {
    if rt.loaded {
        return;
    }
    rt.entry = load_or_migrate_legacy_quota(ctx.data_dir(), STATE_FILE, "claude").await;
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
    force: bool,
) -> String {
    let mut rt = shared.lock().await;
    ensure_loaded(ctx, &mut rt).await;
    let now = unix_now();
    if force || wants_fetch(&rt.entry, now) {
        let home = std::env::var_os("HOME").map(PathBuf::from);
        let creds = ClaudeCredentials::claude_code(home.as_deref());
        let outcome = fetch_claude(&creds, CLAUDE_USAGE_URL, now).await;
        let next = after_token_fetch(rt.entry.clone(), now, outcome);
        if next != rt.entry {
            rt.entry = next;
            if !save_json_state(&state_path(ctx), &rt.entry).await {
                ctx.log(LogLevel::Warn, "[claude] quota state write failed");
            }
        }
    }
    publish(ctx, &mut rt, now)
}

impl Plugin for ClaudePlugin {
    fn id(&self) -> &'static str {
        "claude"
    }

    async fn on_start(&self, ctx: Context) {
        {
            let mut rt = self.runtime.lock().await;
            ensure_loaded(&ctx, &mut rt).await;
            publish(&ctx, &mut rt, unix_now());
        }
        let shared = Arc::clone(&self.runtime);
        let observed = Arc::clone(&self.observed);
        self.cadences
            .every(&ctx, QUOTA_TICK, TimerPriority::Low, move |ctx| {
                let shared = Arc::clone(&shared);
                let is_obs = *observed.lock().unwrap_or_else(|e| e.into_inner());
                async move {
                    if is_obs {
                        let _ = refresh(&ctx, &shared, false).await;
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
            tokio::spawn(async move {
                let _ = refresh(&ctx, &shared, false).await;
            });
        }
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        let Some(cmd) = CommandView::from_params(&params) else {
            return PerformOutcome::Unhandled;
        };
        let sub = cmd.subcommand.to_lowercase();
        match sub.as_str() {
            "claude" => {
                let query = cmd.query();
                let variant = match &params {
                    PerformParams::Command { variant, .. } => *variant,
                    _ => None,
                };
                chat::deliver_desktop_or_web(
                    &call,
                    CLAUDE_BUNDLES,
                    CLAUDE_HOME,
                    Some(CLAUDE_TEMPLATE),
                    &query,
                    variant,
                )
                .await
            }
            "usage" => {
                let text = refresh(&call, &self.runtime, false).await;
                PerformOutcome::ok().alert(Alert {
                    title: "Claude quota".to_owned(),
                    value: Some(text),
                    widest_value: None,
                })
            }
            "refresh" => {
                let text = refresh(&call, &self.runtime, true).await;
                PerformOutcome::ok().alert(Alert {
                    title: "Claude quota refreshed".to_owned(),
                    value: Some(text),
                    widest_value: None,
                })
            }
            _ => PerformOutcome::Unhandled,
        }
    }

    async fn doctor_check(&self, _call: CallCtx) -> DoctorCheckReply {
        let cli = which::resolve_cli("claude").await;
        let home = std::env::var_os("HOME").map(PathBuf::from);
        let creds_file = home.as_ref().map(|h| h.join(".claude/.credentials.json"));
        let mut checks = Vec::new();
        checks.push(DoctorCheckEntry {
            name: "cli".to_owned(),
            status: if cli.is_some() {
                DoctorStatus::Ok
            } else {
                DoctorStatus::Warn
            },
            detail: Some(
                cli.map(|p| p.display().to_string())
                    .unwrap_or_else(|| "claude CLI not found on PATH".to_owned()),
            ),
        });
        let creds = ClaudeCredentials::claude_code(home.as_deref());
        let (token, expired) = creds.read_token(unix_now()).await;
        let has_file = match creds_file.as_ref() {
            Some(p) => tokio::fs::metadata(p)
                .await
                .map(|m| m.is_file())
                .unwrap_or(false),
            None => false,
        };
        let (cred_status, cred_detail) = if token.is_some() {
            (
                DoctorStatus::Ok,
                if has_file {
                    "~/.claude/.credentials.json active".to_owned()
                } else {
                    "Keychain item (Claude Code-credentials) active".to_owned()
                },
            )
        } else if expired {
            (
                DoctorStatus::Warn,
                "Claude Code OAuth access token expired — run `claude` to renew".to_owned(),
            )
        } else {
            (
                DoctorStatus::Warn,
                "No Claude Code OAuth credentials found in Keychain or ~/.claude/.credentials.json"
                    .to_owned(),
            )
        };
        drop(token);
        checks.push(DoctorCheckEntry {
            name: "credentials".to_owned(),
            status: cred_status,
            detail: Some(cred_detail),
        });
        DoctorCheckReply {
            status: if checks.iter().any(|c| c.status != DoctorStatus::Ok) {
                DoctorStatus::Warn
            } else {
                DoctorStatus::Ok
            },
            checks,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parses_claude_seven_day_usage() {
        let raw = r#"{"seven_day":{"utilization":28.5,"resets_at":"2026-12-10T00:00:00Z"}}"#;
        let entry = parse_claude_usage(raw).expect("entry");
        assert_eq!(entry.used_percent, Some(28.5));
        assert!(entry.resets_at.is_some());
    }

    #[test]
    fn selects_unexpired_claude_token_only() {
        let valid =
            json!({"claudeAiOauth":{"accessToken":"sk-ant-ok","expiresAt":2_000_000_000_000_u64}});
        assert_eq!(
            select_claude_token(&valid, 1_700_000_000),
            (Some("sk-ant-ok".to_owned()), false)
        );
        let expired =
            json!({"claudeAiOauth":{"accessToken":"sk-ant-old","expiresAt":1_600_000_000_000_u64}});
        assert_eq!(select_claude_token(&expired, 1_700_000_000), (None, true));
    }

    #[test]
    fn renders_quota_metric() {
        let entry = Entry::window(14.0, Some(1_000 + 3 * 3_600));
        assert_eq!(metric(Some(&entry), 1_000, &|_| 0), "86%\u{21bb}3h");
        assert_eq!(metric(None, 1_000, &|_| 0), flash_ai_common::quota::UNKNOWN);
    }
}
