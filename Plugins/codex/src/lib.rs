//! Standalone zero-unsafe Codex / ChatGPT plugin: `!codex`, `!chatgpt`,
//! `!cgpt` desktop/web prompting, `codex usage`/`codex refresh`, and
//! `#{flash.codex.quota}` via `codex app-server --stdio`.

use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use flash_ai_common::chat;
use flash_ai_common::quota::{
    Entry, STDOUT_LIMIT, after_window_fetch, load_or_migrate_legacy_quota, local_utc_offset,
    metric, save_json_state, unix_now, wants_fetch, window_from,
};
use flash_plugin::{
    Alert, CallCtx, CommandView, Context, DoctorCheckEntry, DoctorCheckReply, DoctorStatus,
    LogLevel, ObservedCadences, PerformOutcome, PerformParams, Plugin, Published, TimerPriority,
    which,
};
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::sync::OnceCell;

const CHATGPT_HOME: &str = "https://chatgpt.com/";
const CHATGPT_TEMPLATE: &str = "https://chatgpt.com/?q={query}";
const CHATGPT_BUNDLES: &[&str] = &["com.openai.codex", "com.openai.chat"];
const QUOTA_TICK: Duration = Duration::from_secs(60);
const COMMAND_TIMEOUT: Duration = Duration::from_secs(6);
const STATE_FILE: &str = "quota.json";

static CODEX_PATH: LazyLock<OnceCell<Option<PathBuf>>> = LazyLock::new(OnceCell::new);

/// Parse the weekly window (>= 1440 mins) from `codex app-server` `account/rateLimits/read` reply id 2.
pub fn parse_codex_rate_limits(raw: &str) -> Option<Entry> {
    let value = raw.lines().find_map(|line| {
        serde_json::from_str::<Value>(line)
            .ok()
            .filter(|v| v.get("id").and_then(Value::as_f64) == Some(2.0))
    })?;
    let result = value.get("result")?.as_object()?;
    let codex = result
        .get("rateLimitsByLimitId")
        .and_then(Value::as_object)
        .and_then(|limits| limits.get("codex"))
        .filter(|c| c.is_object())
        .or_else(|| result.get("rateLimits"))?
        .as_object()?;
    ["primary", "secondary"].into_iter().find_map(|key| {
        let window = codex.get(key)?;
        let minutes = window.get("windowDurationMins")?.as_i64()?;
        (minutes >= 1_440)
            .then(|| window_from(Some(window)))
            .flatten()
    })
}

async fn resolved_codex_path() -> Option<PathBuf> {
    CODEX_PATH
        .get_or_init(|| async { which::resolve_cli("codex").await })
        .await
        .clone()
}

async fn capture_codex_rate_limits(codex: &Path, input: &str) -> Option<String> {
    let mut command = which::cli_command(codex);
    command
        .args(["app-server", "--stdio"])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    let mut child = command.spawn().ok()?;
    let mut stdin = child.stdin.take()?;
    stdin.write_all(input.as_bytes()).await.ok()?;
    stdin.flush().await.ok()?;
    let stdout = child.stdout.take()?.take((STDOUT_LIMIT + 1) as u64);
    let mut lines = BufReader::new(stdout).lines();
    let response = tokio::time::timeout(COMMAND_TIMEOUT, async {
        while let Some(line) = lines.next_line().await.ok()? {
            if let Ok(value) = serde_json::from_str::<Value>(&line)
                && value.get("id").and_then(Value::as_u64) == Some(2)
            {
                return Some(line);
            }
        }
        None
    })
    .await
    .ok()
    .flatten();
    drop(stdin);
    let _ = child.start_kill();
    let _ = tokio::time::timeout(Duration::from_secs(1), child.wait()).await;
    response
}

pub async fn fetch_codex() -> Option<Entry> {
    let codex = resolved_codex_path().await?;
    let input = concat!(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{",
        "\"clientInfo\":{\"name\":\"flash-codex\",\"version\":\"1\"},",
        "\"capabilities\":{\"experimentalApi\":true,\"requestAttestation\":false}}}\n",
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"account/rateLimits/read\"}\n"
    );
    let response = capture_codex_rate_limits(&codex, input).await?;
    parse_codex_rate_limits(&response)
}

#[derive(Default)]
struct QuotaRuntime {
    loaded: bool,
    entry: Entry,
    published: Published<String>,
}

#[derive(Default)]
pub struct CodexPlugin {
    runtime: Arc<tokio::sync::Mutex<QuotaRuntime>>,
    observed: Arc<Mutex<bool>>,
    cadences: ObservedCadences,
}

pub fn plugin() -> CodexPlugin {
    CodexPlugin::default()
}

fn state_path(ctx: &Context) -> PathBuf {
    ctx.data_dir().join(STATE_FILE)
}

async fn ensure_loaded(ctx: &Context, rt: &mut QuotaRuntime) {
    if rt.loaded {
        return;
    }
    rt.entry = load_or_migrate_legacy_quota(ctx.data_dir(), STATE_FILE, "codex").await;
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
        let fetched = fetch_codex().await;
        let next = after_window_fetch(rt.entry.clone(), now, fetched);
        if next != rt.entry {
            rt.entry = next;
            if !save_json_state(&state_path(ctx), &rt.entry).await {
                ctx.log(LogLevel::Warn, "[codex] quota state write failed");
            }
        }
    }
    publish(ctx, &mut rt, now)
}

impl Plugin for CodexPlugin {
    fn id(&self) -> &'static str {
        "codex"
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
            "codex" | "chatgpt" | "cgpt" => {
                let query = cmd.query();
                let variant = match &params {
                    PerformParams::Command { variant, .. } => *variant,
                    _ => None,
                };
                chat::deliver_desktop_or_web(
                    &call,
                    CHATGPT_BUNDLES,
                    CHATGPT_HOME,
                    Some(CHATGPT_TEMPLATE),
                    &query,
                    variant,
                )
                .await
            }
            "usage" => {
                let text = refresh(&call, &self.runtime, false).await;
                PerformOutcome::ok().alert(Alert {
                    title: "Codex quota".to_owned(),
                    value: Some(text),
                    widest_value: None,
                })
            }
            "refresh" => {
                let text = refresh(&call, &self.runtime, true).await;
                PerformOutcome::ok().alert(Alert {
                    title: "Codex quota refreshed".to_owned(),
                    value: Some(text),
                    widest_value: None,
                })
            }
            _ => PerformOutcome::Unhandled,
        }
    }

    async fn doctor_check(&self, _call: CallCtx) -> DoctorCheckReply {
        let cli = which::resolve_cli("codex").await;
        DoctorCheckReply {
            status: DoctorStatus::Ok,
            checks: vec![DoctorCheckEntry {
                name: "cli".to_owned(),
                status: if cli.is_some() {
                    DoctorStatus::Ok
                } else {
                    DoctorStatus::Warn
                },
                detail: Some(
                    cli.map(|p| p.display().to_string())
                        .unwrap_or_else(|| "codex CLI not found on PATH".to_owned()),
                ),
            }],
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_codex_weekly_rate_limits() {
        let raw = concat!(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"rateLimitsByLimitId\":{\"codex\":{",
            "\"primary\":{\"windowDurationMins\":300,\"usedPercent\":5,\"resetsAt\":1700000000},",
            "\"secondary\":{\"windowDurationMins\":10080,\"usedPercent\":42,\"resetsAt\":1700500000}",
            "}}}}\n"
        );
        let entry = parse_codex_rate_limits(raw).expect("weekly window");
        assert_eq!(entry.used_percent, Some(42.0));
        assert_eq!(entry.resets_at, Some(1_700_500_000));
    }

    #[test]
    fn parses_codex_primary_only_weekly_rate_limits() {
        let raw = r#"{"id":2,"result":{"ordinaryUsageAllowed":true,"rateLimits":{"limitId":"codex","primary":{"usedPercent":25,"windowDurationMins":10080,"resetsAt":1796890468},"secondary":null}}}"#;
        let entry = parse_codex_rate_limits(raw).expect("primary weekly window");
        assert_eq!(entry.used_percent, Some(25.0));
        assert_eq!(entry.resets_at, Some(1_796_890_468));
    }
}
