//! Standalone zero-unsafe Antigravity plugin backed by the `agy` CLI:
//! - `agy usage --json` -> `#{flash.antigravity.quota}`, `quota_5h`, `quota_3p`
//! - `agy conversations list --limit 30 --sort age` -> `@antigravity`
//! - `!antigravity` / `!agy` -> `agy -p` / copy resume command + `antigravity usage|refresh`

use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use flash_ai_common::quota::{
    Entry, FIVE_HOUR_SECONDS, STDERR_LIMIT, STDOUT_LIMIT, WEEK_SECONDS, after_window_fetch,
    load_json_state, local_utc_offset, metric_with_period, parse_epoch, save_json_state, unix_now,
    wants_fetch,
};
use flash_plugin::{
    Alert, CallCtx, CommandView, Context, DoctorCheckEntry, DoctorCheckReply, DoctorStatus, Item,
    ItemBuilder, ItemsQueryParams, LogLevel, ObservedCadences, PerformOutcome, PerformParams,
    Plugin, Published, TimerPriority, which,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;

const QUOTA_TICK: Duration = Duration::from_secs(60);
const CLI_TIMEOUT: Duration = Duration::from_secs(8);
const PROMPT_TIMEOUT: Duration = Duration::from_secs(25);
const STATE_FILE: &str = "quota.json";

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct AntigravityQuotas {
    #[serde(default)]
    pub weekly: Entry,
    #[serde(default)]
    pub five_hour: Entry,
    #[serde(default)]
    pub third_party_weekly: Entry,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct RenderedQuotas {
    quota: String,
    quota_5h: String,
    quota_3p: String,
}

/// Parsed row from `agy conversations list`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConversationRow {
    pub id: String,
    pub size: String,
    pub modified: String,
    pub status: String,
    pub title: String,
}

/// Parse `agy usage --json` output into `(gemini_weekly, gemini_5h, third_party_weekly)`.
pub fn parse_agy_usage_json(raw: &str) -> Option<(Option<Entry>, Option<Entry>, Option<Entry>)> {
    let root: Value = serde_json::from_str(raw).ok()?;
    let groups = root
        .get("command")
        .and_then(|c| c.get("data"))
        .and_then(|d| d.get("groups"))
        .and_then(Value::as_array)?;

    let mut gemini_weekly = None;
    let mut gemini_5h = None;
    let mut third_party_weekly = None;

    for group in groups {
        let Some(buckets) = group.get("buckets").and_then(Value::as_array) else {
            continue;
        };
        for bucket in buckets {
            let Some(id) = bucket.get("id").and_then(Value::as_str) else {
                continue;
            };
            let Some(remaining) = bucket.get("remaining_fraction").and_then(Value::as_f64) else {
                continue;
            };
            if !remaining.is_finite() {
                continue;
            }
            let used = (100.0 - (remaining * 100.0).round()).clamp(0.0, 100.0);
            let reset = parse_epoch(bucket.get("reset_time"));
            let entry = Entry::window(used, reset);
            match id {
                "gemini-weekly" => gemini_weekly = Some(entry),
                "gemini-5h" => gemini_5h = Some(entry),
                "3p-weekly" => third_party_weekly = Some(entry),
                _ => {}
            }
        }
    }

    if gemini_weekly.is_some() || gemini_5h.is_some() || third_party_weekly.is_some() {
        Some((gemini_weekly, gemini_5h, third_party_weekly))
    } else {
        None
    }
}

/// Parse `agy conversations list` tabular stdout into structured rows.
pub fn parse_agy_conversations(raw: &str) -> Vec<ConversationRow> {
    let mut rows = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty()
            || trimmed.starts_with("Saved conversations:")
            || trimmed.starts_with("Showing ")
            || trimmed.starts_with("ID ")
        {
            continue;
        }
        // Columns: ID  SIZE(2 tokens e.g. "84.8 MB")  DATE  TIME  STATUS  TITLE...
        let mut parts = trimmed.split_whitespace();
        let Some(id) = parts.next() else { continue };
        // UUID-like id check (at least 8 hex/dash chars).
        if id.len() < 8 || !id.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-') {
            continue;
        }
        let Some(size_num) = parts.next() else {
            continue;
        };
        let Some(size_unit) = parts.next() else {
            continue;
        };
        let Some(date) = parts.next() else { continue };
        let Some(time) = parts.next() else { continue };
        let Some(status) = parts.next() else {
            continue;
        };
        let title = parts.collect::<Vec<_>>().join(" ");
        if title.is_empty() {
            continue;
        }
        rows.push(ConversationRow {
            id: id.to_owned(),
            size: format!("{size_num} {size_unit}"),
            modified: format!("{date} {time}"),
            status: status.to_owned(),
            title,
        });
    }
    rows
}

async fn run_agy(args: &[&str], timeout: Duration) -> Option<String> {
    let agy = which::resolve_cli("agy").await?;
    let mut cmd = which::cli_command(&agy);
    cmd.args(args);
    let output =
        flash_plugin::process::capture(&mut cmd, None, timeout, STDOUT_LIMIT, STDERR_LIMIT)
            .await
            .ok()?;
    output
        .status
        .success()
        .then(|| String::from_utf8_lossy(&output.stdout).into_owned())
}

#[derive(Default)]
struct QuotaRuntime {
    loaded: bool,
    state: AntigravityQuotas,
    published: Published<RenderedQuotas>,
}

#[derive(Default)]
pub struct AntigravityPlugin {
    runtime: Arc<tokio::sync::Mutex<QuotaRuntime>>,
    observed: Arc<Mutex<bool>>,
    cadences: ObservedCadences,
}

pub fn plugin() -> AntigravityPlugin {
    AntigravityPlugin::default()
}

fn state_path(ctx: &Context) -> PathBuf {
    ctx.data_dir().join(STATE_FILE)
}

async fn ensure_loaded(ctx: &Context, rt: &mut QuotaRuntime) {
    if rt.loaded {
        return;
    }
    rt.state = load_json_state(&state_path(ctx)).await;
    rt.loaded = true;
}

fn render_quotas(state: &AntigravityQuotas, now: u64) -> RenderedQuotas {
    RenderedQuotas {
        quota: metric_with_period(Some(&state.weekly), now, WEEK_SECONDS, &local_utc_offset),
        quota_5h: metric_with_period(
            Some(&state.five_hour),
            now,
            FIVE_HOUR_SECONDS,
            &local_utc_offset,
        ),
        quota_3p: metric_with_period(
            Some(&state.third_party_weekly),
            now,
            WEEK_SECONDS,
            &local_utc_offset,
        ),
    }
}

fn publish(ctx: &Context, rt: &mut QuotaRuntime, now: u64) -> RenderedQuotas {
    let rendered = render_quotas(&rt.state, now);
    if let Some(next) = rt.published.update(rendered.clone()) {
        ctx.status([
            ("quota", next.quota.as_str()),
            ("quota_5h", next.quota_5h.as_str()),
            ("quota_3p", next.quota_3p.as_str()),
        ]);
    }
    rendered
}

async fn fetch_agy_usage() -> Option<(Option<Entry>, Option<Entry>, Option<Entry>)> {
    if let Some(out) = run_agy(
        &[
            "-p",
            "/usage",
            "--output-format",
            "json",
            "--print-timeout",
            "5s",
        ],
        CLI_TIMEOUT,
    )
    .await
        && let Some(parsed) = parse_agy_usage_json(&out)
    {
        return Some(parsed);
    }
    let out = run_agy(&["usage", "--json"], CLI_TIMEOUT).await?;
    parse_agy_usage_json(&out)
}

async fn refresh(
    ctx: &Context,
    shared: &Arc<tokio::sync::Mutex<QuotaRuntime>>,
    force: bool,
) -> RenderedQuotas {
    let mut rt = shared.lock().await;
    ensure_loaded(ctx, &mut rt).await;
    let now = unix_now();
    if force || wants_fetch(&rt.state.weekly, now) {
        let parsed = fetch_agy_usage().await;
        let (w, h5, tp) = parsed.unwrap_or((None, None, None));
        let next = AntigravityQuotas {
            weekly: after_window_fetch(rt.state.weekly.clone(), now, w),
            five_hour: after_window_fetch(rt.state.five_hour.clone(), now, h5),
            third_party_weekly: after_window_fetch(rt.state.third_party_weekly.clone(), now, tp),
        };
        if next != rt.state {
            rt.state = next;
            if !save_json_state(&state_path(ctx), &rt.state).await {
                ctx.log(LogLevel::Warn, "[antigravity] quota state write failed");
            }
        }
    }
    publish(ctx, &mut rt, now)
}

impl Plugin for AntigravityPlugin {
    fn id(&self) -> &'static str {
        "antigravity"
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
        let wants_any = segments
            .iter()
            .any(|s| s == "quota" || s == "quota_5h" || s == "quota_3p");
        let gained = {
            let mut obs = self.observed.lock().unwrap_or_else(|e| e.into_inner());
            let was = *obs;
            *obs = wants_any;
            wants_any && !was
        };
        if gained {
            let shared = Arc::clone(&self.runtime);
            tokio::spawn(async move {
                let _ = refresh(&ctx, &shared, false).await;
            });
        }
    }

    async fn query(&self, _call: CallCtx, params: ItemsQueryParams) -> Result<Vec<Item>, String> {
        if params.source.as_deref() != Some("conversations") || !params.scoped.unwrap_or(false) {
            return Ok(Vec::new());
        }
        let Some(raw) = run_agy(
            &["conversations", "list", "--limit", "30", "--sort", "age"],
            CLI_TIMEOUT,
        )
        .await
        else {
            return Ok(Vec::new());
        };
        let q = params.query.trim().to_lowercase();
        let items = parse_agy_conversations(&raw)
            .into_iter()
            .filter(|row| {
                q.is_empty()
                    || row.title.to_lowercase().contains(&q)
                    || row.id.to_lowercase().contains(&q)
            })
            .map(|row| {
                let cmd = format!("agy -r {}", row.id);
                ItemBuilder::new(row.id.clone(), row.title)
                    .subtitle(format!("{} · {} · {}", row.status, row.modified, row.size))
                    .copy_text(cmd)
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
            "antigravity" | "agy" => {
                let query = cmd.query();
                if query.is_empty() {
                    return match call.host().open_app("com.google.antigravity").await {
                        Ok(_) => PerformOutcome::ok(),
                        Err(e) => PerformOutcome::fail(e.0),
                    };
                }
                match run_agy(&["-p", &query], PROMPT_TIMEOUT).await {
                    Some(reply) => {
                        let summary = flash_plugin::shorten(reply.trim());
                        PerformOutcome::ok().alert(Alert {
                            title: "Antigravity".to_owned(),
                            value: Some(if summary.is_empty() {
                                "Done".to_owned()
                            } else {
                                summary
                            }),
                            widest_value: None,
                        })
                    }
                    None => PerformOutcome::fail("agy CLI failed or is not installed"),
                }
            }
            "usage" => {
                let rendered = refresh(&call, &self.runtime, false).await;
                PerformOutcome::ok().alert(Alert {
                    title: "Antigravity quota".to_owned(),
                    value: Some(format!(
                        "weekly {} · 5h {} · 3p {}",
                        rendered.quota, rendered.quota_5h, rendered.quota_3p
                    )),
                    widest_value: None,
                })
            }
            "refresh" => {
                let rendered = refresh(&call, &self.runtime, true).await;
                PerformOutcome::ok().alert(Alert {
                    title: "Antigravity quota refreshed".to_owned(),
                    value: Some(format!(
                        "weekly {} · 5h {}",
                        rendered.quota, rendered.quota_5h
                    )),
                    widest_value: None,
                })
            }
            _ => PerformOutcome::Unhandled,
        }
    }

    async fn doctor_check(&self, _call: CallCtx) -> DoctorCheckReply {
        let cli = which::resolve_cli("agy").await;
        DoctorCheckReply {
            status: if cli.is_some() {
                DoctorStatus::Ok
            } else {
                DoctorStatus::Warn
            },
            checks: vec![DoctorCheckEntry {
                name: "cli".to_owned(),
                status: if cli.is_some() {
                    DoctorStatus::Ok
                } else {
                    DoctorStatus::Warn
                },
                detail: Some(
                    cli.map(|p| p.display().to_string())
                        .unwrap_or_else(|| "agy CLI not found on PATH".to_owned()),
                ),
            }],
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_real_agy_usage_json() {
        let sample = r#"{
            "status":"SUCCESS",
            "command":{
                "name":"usage",
                "data":{
                    "groups":[
                        {"name":"Gemini Models","buckets":[
                            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.86,"reset_time":"2026-12-10T12:18:38Z"},
                            {"id":"gemini-5h","window":"5h","remaining_fraction":0.92,"reset_time":"2026-12-04T18:04:13Z"}
                        ]},
                        {"name":"Claude and GPT models","buckets":[
                            {"id":"3p-weekly","window":"weekly","remaining_fraction":1.0,"reset_time":"1970-01-01T00:00:00Z"}
                        ]}
                    ]
                }
            }
        }"#;
        let (weekly, five_h, tp) = parse_agy_usage_json(sample).expect("parsed");
        let w = weekly.expect("weekly");
        assert!((w.used_percent.unwrap() - 14.0).abs() < 0.01);
        assert!(w.resets_at.is_some());
        let h = five_h.expect("5h");
        assert!((h.used_percent.unwrap() - 8.0).abs() < 0.01);
        let t = tp.expect("3p");
        assert_eq!(t.used_percent, Some(0.0));
        assert_eq!(t.resets_at, None);
    }

    #[test]
    fn parses_agy_conversations_table() {
        let sample = "\
Saved conversations: 2 (total 157.4 MB)\n\
\n\
ID                                    SIZE     MODIFIED          STATUS  TITLE\n\
f90b8a21-e748-462a-890f-9b187c0dc72c  84.8 MB  2026-12-03 13:55  idle    System Performance\n\
648448df-9750-43f0-ac57-27dbeac8990b  72.6 MB  2026-12-04 15:32  active  Plugin Architecture\n\
\n\
Showing 2 of 2 conversations.\n";
        let rows = parse_agy_conversations(sample);
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].id, "f90b8a21-e748-462a-890f-9b187c0dc72c");
        assert_eq!(rows[0].title, "System Performance");
        assert_eq!(rows[1].status, "active");
        assert_eq!(rows[1].title, "Plugin Architecture");
    }
}
