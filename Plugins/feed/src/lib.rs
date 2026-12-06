//! Publish the most recent RSS articles as a host-rotated status-bar
//! carousel. Stays completely idle when `url` is unset.

mod feed;
mod preview;
mod state;

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use chrono::Utc;
use flash_plugin::status::StatusValue as RichStatusValue;
use flash_plugin::{Context, LogLevel, Plugin, TimerPriority};
use serde_json::Value;
use url::Url;

struct Settings {
    url: Url,
    refresh_interval: Duration,
    cycle_interval: Duration,
    max_items: usize,
}

fn settings(ctx: &Context) -> Result<Option<Settings>, &'static str> {
    let Some(value) = ctx.config_json::<Value>("url") else {
        return Ok(None);
    };
    let value = value.as_str().ok_or("url must be an HTTPS URL string")?;
    if value.trim().is_empty() {
        return Ok(None);
    }
    let url = feed::web_url(value)
        .filter(|url| url.scheme() == "https")
        .ok_or("url must be an HTTPS URL without credentials")?;
    Ok(Some(Settings {
        url,
        refresh_interval: interval(ctx.config_json("refresh_interval"))?,
        cycle_interval: interval(ctx.config_json("cycle_interval"))?,
        max_items: max_items(ctx.config_json("max_items"))?,
    }))
}

fn interval(value: Option<Value>) -> Result<Duration, &'static str> {
    value
        .as_ref()
        .and_then(Value::as_u64)
        .filter(|seconds| (1..=86400).contains(seconds))
        .map(Duration::from_secs)
        .ok_or("refresh_interval and cycle_interval must be integer seconds in 1..86400")
}

fn max_items(value: Option<Value>) -> Result<usize, &'static str> {
    value
        .as_ref()
        .and_then(Value::as_u64)
        .and_then(|count| usize::try_from(count).ok())
        .filter(|count| (1..=feed::MAX_PUBLISHED_ITEMS).contains(count))
        .ok_or("max_items must be an integer in 1..200")
}

pub struct Feed;

pub fn plugin() -> Feed {
    Feed
}

impl Plugin for Feed {
    fn id(&self) -> &'static str {
        "feed"
    }

    async fn on_start(&self, ctx: Context) {
        ctx.status([
            ("summary", RichStatusValue::empty()),
            ("label", RichStatusValue::empty()),
        ]);
        let settings = match settings(&ctx) {
            Ok(Some(settings)) => settings,
            Ok(None) => return,
            Err(error) => {
                ctx.warn(format!("[feed] invalid configuration: {error}"));
                return;
            }
        };
        let state = Arc::new(Mutex::new(state::State::new(settings.cycle_interval)));
        let failure_logged = Arc::new(Mutex::new(false));
        let refresh = {
            let state = Arc::clone(&state);
            let failure_logged = Arc::clone(&failure_logged);
            let url = settings.url.clone();
            let max_items = settings.max_items;
            move |ctx: Context| {
                let state = Arc::clone(&state);
                let failure_logged = Arc::clone(&failure_logged);
                let url = url.clone();
                async move {
                    let started = Instant::now();
                    let result = fetch_articles(&ctx, &url, max_items).await;
                    match &result {
                        Ok(articles) => {
                            ctx.log_fields(
                                LogLevel::Debug,
                                "[feed] refresh",
                                BTreeMap::from([
                                    (
                                        "outcome".to_string(),
                                        if articles.is_empty() { "empty" } else { "ok" }
                                            .to_string(),
                                    ),
                                    ("count".to_string(), articles.len().to_string()),
                                    (
                                        "elapsed_ms".to_string(),
                                        started.elapsed().as_millis().to_string(),
                                    ),
                                ]),
                            );
                            *failure_logged.lock().unwrap() = false;
                        }
                        Err(error) => {
                            let mut logged = failure_logged.lock().unwrap();
                            if !*logged {
                                ctx.warn(format!(
                                    "[feed] refresh outcome=failed reason={error} elapsed_ms={}",
                                    started.elapsed().as_millis()
                                ));
                                *logged = true;
                            }
                        }
                    }
                    let segment = state.lock().unwrap().refresh(result.map_err(|_| ()));
                    publish(&ctx, segment);
                }
            }
        };
        refresh(ctx.clone()).await;
        drop(ctx.every(settings.refresh_interval, TimerPriority::Low, refresh));
    }
}

fn publish(ctx: &Context, segments: Option<state::Segments>) {
    if let Some(segments) = segments {
        ctx.status([("summary", segments.summary), ("label", segments.label)]);
    }
}

async fn fetch_articles(
    ctx: &Context,
    url: &Url,
    max_items: usize,
) -> Result<Vec<feed::Article>, &'static str> {
    let xml = ctx.host().fetch_text(url.as_str()).await.map_err(|error| {
        let msg = error.message();
        if msg.starts_with("HTTP ") {
            "HTTP error"
        } else if msg.contains("allowlist") {
            "redirected to another URL"
        } else if msg.contains("byte cap") {
            "feed exceeds byte limit"
        } else if msg.contains("UTF-8") {
            "feed is not UTF-8"
        } else {
            "request failed"
        }
    })?;
    tokio::task::spawn_blocking(move || feed::parse(&xml, Utc::now().timestamp(), max_items))
        .await
        .map_err(|_| "feed parser failed")?
}

#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::{StatusValue, testing::TestHarness};

    #[test]
    fn the_manifest_has_the_host_fetch_the_configured_url() {
        let manifest: Value = serde_json::from_str(include_str!("../manifest.json")).unwrap();
        assert_eq!(
            manifest["capabilities"],
            serde_json::json!(["network_fetch"])
        );
        assert_eq!(manifest["fetch_settings"], serde_json::json!(["url"]));
        assert_eq!(manifest["fetch_limits"]["max_bytes"], feed::MAX_BYTES);
        assert!(manifest.get("fetch_urls").is_none());
    }

    #[test]
    fn the_manifest_declares_settings_the_plugin_accepts() {
        let manifest: Value = serde_json::from_str(include_str!("../manifest.json")).unwrap();
        let settings = &manifest["settings"];
        for name in ["refresh_interval", "cycle_interval"] {
            assert_eq!(settings[name]["min"], 1, "{name}");
            assert_eq!(settings[name]["max"], 86400, "{name}");
            assert!(
                interval(Some(settings[name]["default"].clone())).is_ok(),
                "{name}"
            );
        }
        assert_eq!(settings["max_items"]["default"], 20);
        assert_eq!(settings["max_items"]["min"], 1);
        assert_eq!(settings["max_items"]["max"], feed::MAX_PUBLISHED_ITEMS);
        assert_eq!(
            max_items(Some(settings["max_items"]["default"].clone())).unwrap(),
            20
        );
    }

    #[test]
    fn max_items_is_bounded_positive_integer() {
        assert_eq!(max_items(Some(Value::from(1))).unwrap(), 1);
        assert_eq!(
            max_items(Some(Value::from(feed::MAX_PUBLISHED_ITEMS))).unwrap(),
            feed::MAX_PUBLISHED_ITEMS
        );
        assert!(max_items(None).is_err());
        for value in [
            Value::from(0),
            Value::from(-1),
            Value::from(feed::MAX_PUBLISHED_ITEMS + 1),
            Value::from("20"),
            Value::from(2.5),
        ] {
            assert!(max_items(Some(value)).is_err());
        }
    }

    #[test]
    fn intervals_are_bounded_positive_integer_seconds() {
        assert_eq!(
            interval(Some(Value::from(1))).unwrap(),
            Duration::from_secs(1)
        );
        assert_eq!(
            interval(Some(Value::from(86400))).unwrap(),
            Duration::from_secs(86400)
        );
        assert!(interval(None).is_err());
        for value in [
            Value::from(0),
            Value::from(-1),
            Value::from(86401),
            Value::from("60"),
            Value::from(0.5),
        ] {
            assert!(interval(Some(value)).is_err());
        }
    }

    #[tokio::test]
    async fn unconfigured_plugin_publishes_empty_without_starting_fetch_work() {
        let mut harness = TestHarness::new("feed");
        Feed.on_start(harness.context()).await;
        let status = harness.drain_status();
        assert_eq!(status.len(), 1);
        assert!(harness.drain_timers().is_empty());
    }

    #[tokio::test]
    async fn carousel_publishes_lines_and_cycle_seconds_without_a_name() {
        let mut harness = TestHarness::new("feed");
        let mut state = state::State::new(Duration::from_secs(30));
        let article = feed::Article {
            title: "Title".into(),
            url: "https://aggr.example/a".into(),
            original_url: "https://www.source.example/x".into(),
            source: "source.example".into(),
            preview: String::new(),
        };
        let segments = state.refresh(Ok(vec![article])).unwrap();
        publish(&harness.context(), Some(segments));
        let status = harness.drain_status();
        match &status[0]["summary"] {
            StatusValue::Carousel {
                prefix,
                lines,
                cycle_seconds,
            } => {
                assert_eq!(*cycle_seconds, 30);
                assert_eq!(prefix.as_deref(), Some(""));
                assert_eq!(lines.len(), 1);
                assert!(lines[0].contains("#[link=https://aggr.example/a]"));
                assert!(lines[0].contains("(source.example)"));
                assert!(lines[0].contains("\u{2197}"));
            }
            other => panic!("expected carousel, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn label_carousel_links_the_whole_row_to_the_item_without_popup_or_arrow() {
        let mut harness = TestHarness::new("feed");
        let mut state = state::State::new(Duration::from_secs(30));
        let article = feed::Article {
            title: "Title".into(),
            url: "https://aggr.example/a".into(),
            original_url: "https://www.source.example/x".into(),
            source: "source.example".into(),
            preview: "A preview".into(),
        };
        let segments = state.refresh(Ok(vec![article])).unwrap();
        publish(&harness.context(), Some(segments));
        let status = harness.drain_status();
        match &status[0]["label"] {
            StatusValue::Carousel {
                prefix,
                lines,
                cycle_seconds,
            } => {
                assert_eq!(*cycle_seconds, 30);
                assert_eq!(prefix.as_deref(), Some(""));
                assert_eq!(lines.len(), 1);
                let line = &lines[0];
                assert!(!line.contains("#[popup="));
                assert!(!line.contains("#[fg="));
                assert!(!line.contains("\u{2197}"));
                assert!(!line.contains("#[link=https://www.source.example/x]"));
                assert_eq!(line.matches("#[link=").count(), 1);
                assert!(line.contains("#[link=https://aggr.example/a]"));
                assert!(line.contains("Title"));
                assert!(line.contains("(source.example)"));
            }
            other => panic!("expected carousel, got {other:?}"),
        }
    }

    #[test]
    fn configuration_requires_explicit_safe_web_url() {
        for url in [
            "file:///tmp/feed",
            "javascript:alert(1)",
            "https://user:pass@example.com/rss",
            "http://example.com/feed.xml",
        ] {
            let harness = TestHarness::with_json_config("feed", serde_json::json!({"url": url}));
            assert!(settings(&harness.context()).is_err());
        }
    }
}
