//! User snippets from the file `[plugins.snippets] file` names, published as
//! `@snippets` rows the host types itself via `Effect::InsertText`.
//!
//! Supports nested folder tables (flattened recursively with `.`, e.g.
//! `[work] sig = "..."` -> `work.sig`) and dynamic UTC placeholders expanded
//! cleanly on each session open (`{date}`, `{iso_date}`, `{time}`, `{datetime}`,
//! `{timestamp}`, `{uuid}`; double braces such as `{{date}}` emit literal
//! `{date}`).

use std::collections::BTreeMap;
use std::collections::hash_map::RandomState;
use std::hash::{BuildHasher, Hasher};
use std::path::PathBuf;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use flash_plugin::{
    BinaryValue, Context, Event, EventFilter, Item, ItemBuilder, LogLevel, Plugin, host_events,
};
use serde_json::Value;

const SOURCE_ITEMS: &str = "snippets.items";
const MAX_SNIPPETS: usize = 2_000;
const MAX_NAME_BYTES: usize = 1_024;
const MAX_TEXT_BYTES: usize = 60 * 1_024;
const MAX_PREVIEW_CHARS: usize = 80;
const MAX_NESTING_DEPTH: usize = 32;

const PLACEHOLDERS: &[&str] = &["date", "iso_date", "time", "datetime", "timestamp", "uuid"];

const _: () = assert!(MAX_SNIPPETS < 10_000);
const _: () = assert!(MAX_NAME_BYTES <= 4 * 1024);
const _: () = assert!(MAX_TEXT_BYTES < 64 * 1024);

type FileStamp = Option<(PathBuf, u64, SystemTime)>;

#[derive(Default)]
struct CachedSnippets {
    last_stamp: Option<FileStamp>,
    raw: BTreeMap<String, String>,
    has_dynamic: bool,
}

#[derive(Default)]
pub struct Snippets {
    cache: Mutex<CachedSnippets>,
}

pub fn plugin() -> Snippets {
    Snippets::default()
}

impl Plugin for Snippets {
    fn id(&self) -> &'static str {
        "snippets"
    }

    async fn on_start(&self, ctx: Context) {
        ctx.subscribe(
            EventFilter::new()
                .event(host_events::CONFIG_CHANGED)
                .event(host_events::SESSION_OPENED),
        );
        self.rebuild_if_changed(&ctx, true).await;
    }

    async fn on_config(&self, ctx: Context, _config: BTreeMap<String, BinaryValue>) {
        self.rebuild_if_changed(&ctx, true).await;
    }

    async fn on_event(&self, ctx: Context, event: Event) {
        if event.name == host_events::SESSION_OPENED {
            self.rebuild_if_changed(&ctx, false).await;
        }
    }
}

impl Snippets {
    async fn rebuild_if_changed(&self, ctx: &Context, force: bool) {
        let stamp = current_stamp(ctx).await;
        if !force {
            let cached_dynamic = {
                let guard = self.cache.lock().unwrap_or_else(|e| e.into_inner());
                if guard.last_stamp.as_ref() == Some(&stamp) {
                    if guard.has_dynamic {
                        Some(guard.raw.clone())
                    } else {
                        return;
                    }
                } else {
                    None
                }
            };
            if let Some(raw) = cached_dynamic {
                publish_catalog(ctx, &raw, now_unix_secs());
                return;
            }
        }
        let raw = file_snippets(ctx).await;
        let has_dynamic = raw.values().any(|text| has_dynamic_placeholder(text));
        {
            let mut guard = self.cache.lock().unwrap_or_else(|e| e.into_inner());
            guard.last_stamp = Some(stamp);
            guard.has_dynamic = has_dynamic;
            guard.raw = raw.clone();
        }
        publish_catalog(ctx, &raw, now_unix_secs());
    }
}

async fn current_stamp(ctx: &Context) -> FileStamp {
    let configured = ctx.config_str("file");
    let configured = configured.trim();
    if configured.is_empty() {
        return None;
    }
    let path = expand_tilde(configured, std::env::var("HOME").ok().as_deref());
    let meta = tokio::fs::metadata(&path).await.ok()?;
    let modified = meta.modified().ok()?;
    Some((path, meta.len(), modified))
}

fn publish_catalog(ctx: &Context, raw: &BTreeMap<String, String>, unix_secs: i64) {
    let started_at = Instant::now();
    let items = compose_items(ctx, raw, unix_secs);
    let count = items.len();
    ctx.catalog_publish(SOURCE_ITEMS, items);
    log_rebuild(
        ctx,
        if count == 0 { "empty" } else { "ok" },
        count,
        started_at,
    );
}

async fn file_snippets(ctx: &Context) -> BTreeMap<String, String> {
    let configured = ctx.config_str("file");
    let configured = configured.trim();
    if configured.is_empty() {
        return BTreeMap::new();
    }
    let path = expand_tilde(configured, std::env::var("HOME").ok().as_deref());
    let raw = match tokio::fs::read_to_string(&path).await {
        Ok(raw) => raw,
        Err(error) => {
            ctx.warn(format!(
                "[snippets] snippet file unreadable os_error={}",
                error.raw_os_error().unwrap_or(-1)
            ));
            return BTreeMap::new();
        }
    };
    match parse_snippet_file(&raw) {
        Ok((snippets, skipped)) => {
            if skipped > 0 {
                ctx.warn(format!(
                    "[snippets] {skipped} non-string file snippet value(s) skipped"
                ));
            }
            snippets
        }
        Err(reason) => {
            ctx.warn(format!("[snippets] snippet file rejected: {reason}"));
            BTreeMap::new()
        }
    }
}

fn expand_tilde(path: &str, home: Option<&str>) -> PathBuf {
    if let Some(home) = home {
        if path == "~" {
            return PathBuf::from(home);
        }
        if let Some(rest) = path.strip_prefix("~/") {
            return PathBuf::from(home).join(rest);
        }
    }
    PathBuf::from(path)
}

fn parse_snippet_file(raw: &str) -> Result<(BTreeMap<String, String>, usize), &'static str> {
    let value = match serde_json::from_str::<Value>(raw) {
        Ok(value) => value,
        Err(_) => {
            let table = toml::from_str::<toml::Table>(raw).map_err(|_| "not valid JSON or TOML")?;
            serde_json::to_value(table).map_err(|_| "TOML table not representable as JSON")?
        }
    };
    let Some(object) = value.as_object() else {
        return Err("top level must be an object/table");
    };
    let mut snippets = BTreeMap::new();
    let mut skipped = 0_usize;
    flatten_entries(object, "", 0, &mut snippets, &mut skipped);
    Ok((snippets, skipped))
}

fn flatten_entries(
    object: &serde_json::Map<String, Value>,
    prefix: &str,
    depth: usize,
    snippets: &mut BTreeMap<String, String>,
    skipped: &mut usize,
) {
    let ordered: BTreeMap<&str, &Value> = object.iter().map(|(k, v)| (k.as_str(), v)).collect();
    for (name, value) in ordered {
        let full_name = if prefix.is_empty() {
            name.to_string()
        } else {
            format!("{prefix}.{name}")
        };
        match value {
            Value::String(text) => {
                if name.trim().is_empty() {
                    *skipped += 1;
                } else {
                    snippets.insert(full_name, text.clone());
                }
            }
            Value::Object(nested) => {
                if name.trim().is_empty() || depth >= MAX_NESTING_DEPTH {
                    *skipped += 1;
                } else {
                    flatten_entries(nested, &full_name, depth + 1, snippets, skipped);
                }
            }
            _ => *skipped += 1,
        }
    }
}

fn now_unix_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_secs()).unwrap_or(i64::MAX))
}

/// Converts Unix timestamp seconds (UTC) to `(year, month, day, hour, minute, second)`
/// using Howard Hinnant's `civil_from_days` algorithm (proleptic Gregorian calendar).
fn unix_to_utc(unix_secs: i64) -> (i64, u32, u32, u32, u32, u32) {
    let days = unix_secs.div_euclid(86_400);
    let secs_of_day = unix_secs.rem_euclid(86_400) as u32;
    let hour = secs_of_day / 3_600;
    let minute = (secs_of_day % 3_600) / 60;
    let second = secs_of_day % 60;

    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    (year, m as u32, d as u32, hour, minute, second)
}

/// Generates a lowercase RFC 4122 v4 UUID using `std`'s OS-seeded `RandomState`
/// mixed with timestamp nanos, process ID, and a monotonic counter. Avoids
/// `/dev/urandom` reads inside Seatbelt and requires zero `unsafe`.
fn next_uuid_v4() -> String {
    static COUNTER: AtomicU64 = AtomicU64::new(1);
    let seq = COUNTER.fetch_add(1, Ordering::Relaxed);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos());
    let pid = u64::from(std::process::id());

    let mut h1 = RandomState::new().build_hasher();
    h1.write_u64(seq);
    h1.write_u128(nanos);
    h1.write_u64(pid);
    let hi = h1.finish();

    let mut h2 = RandomState::new().build_hasher();
    h2.write_u64(seq.wrapping_mul(0x9e37_79b9_7f4a_7c15));
    h2.write_u128(nanos ^ 0xa076_1d64_78bd_642f);
    h2.write_u64(hi);
    let lo = h2.finish();

    let mut b = [0u8; 16];
    b[..8].copy_from_slice(&hi.to_le_bytes());
    b[8..].copy_from_slice(&lo.to_le_bytes());
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        b[0],
        b[1],
        b[2],
        b[3],
        b[4],
        b[5],
        b[6],
        b[7],
        b[8],
        b[9],
        b[10],
        b[11],
        b[12],
        b[13],
        b[14],
        b[15],
    )
}

fn match_escaped_placeholder(rest: &str) -> Option<(&'static str, usize)> {
    let after = rest.strip_prefix("{{")?;
    for &name in PLACEHOLDERS {
        if let Some(tail) = after.strip_prefix(name)
            && tail.starts_with("}}")
        {
            return Some((name, 2 + name.len() + 2));
        }
    }
    None
}

fn match_placeholder(rest: &str) -> Option<(&'static str, usize)> {
    let after = rest.strip_prefix('{')?;
    for &name in PLACEHOLDERS {
        if let Some(tail) = after.strip_prefix(name)
            && tail.starts_with('}')
        {
            return Some((name, 1 + name.len() + 1));
        }
    }
    None
}

fn has_dynamic_placeholder(text: &str) -> bool {
    let mut i = 0;
    while i < text.len() {
        let rest = &text[i..];
        if let Some((_, len)) = match_escaped_placeholder(rest) {
            i += len;
        } else if match_placeholder(rest).is_some() {
            return true;
        } else {
            i += rest.chars().next().map_or(1, char::len_utf8);
        }
    }
    false
}

/// Expands supported dynamic placeholders in UTC in a single pass.
/// Unknown tokens (`{foo}`, `{{foo}}`) are preserved untouched so JSON, code,
/// and template snippets are unaffected; double-braced known placeholders
/// (e.g. `{{date}}`) unescape to literal `{date}`.
fn expand_placeholders(
    text: &str,
    unix_secs: i64,
    mut make_uuid: impl FnMut() -> String,
) -> String {
    if !text.contains('{') {
        return text.to_string();
    }
    let mut utc: Option<(i64, u32, u32, u32, u32, u32)> = None;
    let mut out = String::with_capacity(text.len());
    let mut i = 0;
    while i < text.len() {
        let rest = &text[i..];
        if let Some((name, len)) = match_escaped_placeholder(rest) {
            out.push('{');
            out.push_str(name);
            out.push('}');
            i += len;
        } else if let Some((name, len)) = match_placeholder(rest) {
            match name {
                "date" | "iso_date" => {
                    let (y, m, d, ..) = *utc.get_or_insert_with(|| unix_to_utc(unix_secs));
                    out.push_str(&format!("{y:04}-{m:02}-{d:02}"));
                }
                "time" => {
                    let (_, _, _, h, min, _) = *utc.get_or_insert_with(|| unix_to_utc(unix_secs));
                    out.push_str(&format!("{h:02}:{min:02}"));
                }
                "datetime" => {
                    let (y, m, d, h, min, _) = *utc.get_or_insert_with(|| unix_to_utc(unix_secs));
                    out.push_str(&format!("{y:04}-{m:02}-{d:02} {h:02}:{min:02}"));
                }
                "timestamp" => out.push_str(&unix_secs.to_string()),
                "uuid" => out.push_str(&make_uuid()),
                _ => unreachable!(),
            }
            i += len;
        } else {
            let ch = rest.chars().next().expect("i < text.len()");
            out.push(ch);
            i += ch.len_utf8();
        }
    }
    out
}

fn compose_items(ctx: &Context, snippets: &BTreeMap<String, String>, unix_secs: i64) -> Vec<Item> {
    let total = snippets.len();
    let items: Vec<Item> = snippets
        .iter()
        .filter_map(|(name, text)| {
            if !acceptable_snippet(name, text) {
                return None;
            }
            let expanded = expand_placeholders(text, unix_secs, next_uuid_v4);
            acceptable_snippet(name, &expanded).then(|| snippet_item(name, &expanded))
        })
        .take(MAX_SNIPPETS)
        .collect();
    if items.len() < total {
        ctx.warn(format!(
            "[snippets] {} snippet(s) dropped (empty, oversized, or beyond the {MAX_SNIPPETS}-row cap)",
            total - items.len()
        ));
    }
    items
}

fn snippet_item(name: &str, text: &str) -> Item {
    ItemBuilder::new(name, name)
        .source(SOURCE_ITEMS)
        .insert_text(text)
        .kind("snippet")
        .subtitle(preview_of(text))
        .build()
}

fn acceptable_snippet(name: &str, text: &str) -> bool {
    !name.trim().is_empty()
        && !text.is_empty()
        && name.len() <= MAX_NAME_BYTES
        && text.len() <= MAX_TEXT_BYTES
}

fn preview_of(text: &str) -> String {
    let first_line = text.lines().next().unwrap_or_default();
    let mut preview: String = first_line.chars().take(MAX_PREVIEW_CHARS).collect();
    if preview.len() < text.len() {
        preview.push('…');
    }
    preview
}

fn log_rebuild(ctx: &Context, outcome: &str, count: usize, started_at: Instant) {
    ctx.log_fields(
        LogLevel::Debug,
        "[snippets] catalog rebuild",
        BTreeMap::from([
            ("outcome".to_string(), outcome.to_string()),
            ("candidates".to_string(), count.to_string()),
            (
                "elapsed_ms".to_string(),
                started_at.elapsed().as_millis().to_string(),
            ),
        ]),
    );
}

#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::{Effect, ItemExt, testing::TestHarness};
    use serde_json::json;

    fn map(entries: &[(&str, &str)]) -> BTreeMap<String, String> {
        entries
            .iter()
            .map(|(name, text)| (name.to_string(), text.to_string()))
            .collect()
    }

    #[test]
    fn tilde_expansion_covers_bare_prefixed_and_absolute_paths() {
        assert_eq!(
            expand_tilde("~", Some("/Users/me")),
            PathBuf::from("/Users/me")
        );
        assert_eq!(
            expand_tilde("~/snips.toml", Some("/Users/me")),
            PathBuf::from("/Users/me/snips.toml")
        );
        assert_eq!(
            expand_tilde("/etc/snips.json", Some("/Users/me")),
            PathBuf::from("/etc/snips.json")
        );
        assert_eq!(
            expand_tilde("~other/x", Some("/Users/me")),
            PathBuf::from("~other/x")
        );
        assert_eq!(expand_tilde("~/x", None), PathBuf::from("~/x"));
    }

    #[test]
    fn snippet_files_parse_as_toml_or_json() {
        let toml = "shrug = \"¯\\\\_(ツ)_/¯\"\nsig = \"— A\"";
        let (snippets, skipped) = parse_snippet_file(toml).unwrap();
        assert_eq!(snippets, map(&[("shrug", "¯\\_(ツ)_/¯"), ("sig", "— A")]));
        assert_eq!(skipped, 0);

        let json = r#"{ "shrug": "s", "bad": 42 }"#;
        let (snippets, skipped) = parse_snippet_file(json).unwrap();
        assert_eq!(snippets, map(&[("shrug", "s")]));
        assert_eq!(skipped, 1);

        assert!(parse_snippet_file("not = valid = anything").is_err());
        assert!(parse_snippet_file("[1, 2]").is_err());
    }

    #[test]
    fn nested_folder_tables_flatten_recursively_in_toml_and_json() {
        let toml = r#"
flat = "hello"

[work]
sig = "Best,\nA"

[work.email]
intro = "Hi team,"

[git]
co = "git checkout"
bad = 123
"#;
        let (snippets, skipped) = parse_snippet_file(toml).unwrap();
        assert_eq!(
            snippets,
            map(&[
                ("flat", "hello"),
                ("git.co", "git checkout"),
                ("work.email.intro", "Hi team,"),
                ("work.sig", "Best,\nA"),
            ])
        );
        assert_eq!(skipped, 1);

        let json = r#"{
            "top": "ok",
            "work": { "sig": "Regards", "deep": { "note": "x" }, "arr": [1, 2] },
            "empty": {},
            "": { "ignored": "y" }
        }"#;
        let (snippets, skipped) = parse_snippet_file(json).unwrap();
        assert_eq!(
            snippets,
            map(&[
                ("top", "ok"),
                ("work.deep.note", "x"),
                ("work.sig", "Regards"),
            ])
        );
        assert_eq!(skipped, 2);
    }

    #[test]
    fn placeholders_expand_utc_fields_uuids_and_escaped_braces() {
        // 2024-02-29 14:07:35 UTC (leap day!)
        let ts = 1_709_215_655;
        let mut n = 0_u32;
        let expanded = expand_placeholders(
            "{date}|{iso_date}|{time}|{datetime}|{timestamp}|{uuid}|{uuid}|{{date}}|{{uuid}}|{other}|{{mustache}}",
            ts,
            || {
                n += 1;
                format!("uuid-{n}")
            },
        );
        assert_eq!(
            expanded,
            "2024-02-29|2024-02-29|14:07|2024-02-29 14:07|1709215655|uuid-1|uuid-2|{date}|{uuid}|{other}|{{mustache}}"
        );

        assert!(!has_dynamic_placeholder("plain {{date}} {other}"));
        assert!(has_dynamic_placeholder("today is {date}"));
        assert!(has_dynamic_placeholder("id: {uuid}"));
    }

    #[test]
    fn generated_uuids_are_rfc4122_v4_lowercase_and_distinct() {
        let a = next_uuid_v4();
        let b = next_uuid_v4();
        assert_ne!(a, b);
        for u in [&a, &b] {
            assert_eq!(u.len(), 36, "expected 36-char UUID");
            let bytes = u.as_bytes();
            assert_eq!(bytes[8], b'-');
            assert_eq!(bytes[13], b'-');
            assert_eq!(bytes[14], b'4', "expected UUID version 4");
            assert_eq!(bytes[18], b'-');
            assert!(
                matches!(bytes[19], b'8' | b'9' | b'a' | b'b'),
                "expected RFC 4122 variant 1"
            );
            assert_eq!(bytes[23], b'-');
            assert!(
                u.bytes()
                    .all(|c| c == b'-' || c.is_ascii_digit() || (b'a'..=b'f').contains(&c)),
                "expected lowercase hex UUID"
            );
        }
    }

    #[test]
    fn items_carry_the_insert_text_effect_and_source_labels() {
        let item = snippet_item("shrug", "¯\\_(ツ)_/¯");
        assert_eq!(item.id, "shrug");
        assert_eq!(item.title, "shrug");
        assert!(matches!(
            item.effect,
            Some(Effect::InsertText { ref text }) if text == "¯\\_(ツ)_/¯"
        ));
        assert_eq!(item.source.as_deref(), Some(SOURCE_ITEMS));
        assert_eq!(item.meta("kind"), Some("snippet"));
    }

    #[test]
    fn previews_are_first_line_only_and_mark_continuation() {
        assert_eq!(preview_of("one line"), "one line");
        assert_eq!(preview_of("first\nsecond"), "first…");
        assert_eq!(
            preview_of(&"a".repeat(MAX_PREVIEW_CHARS + 5))
                .chars()
                .count(),
            MAX_PREVIEW_CHARS + 1
        );
    }

    #[tokio::test]
    async fn on_start_publishes_empty_when_unconfigured_and_loads_configured_file() {
        let mut harness = TestHarness::new("snippets");
        let p = plugin();
        p.on_start(harness.context()).await;
        let catalogs = harness.drain_catalog();
        assert_eq!(catalogs.len(), 1);
        assert_eq!(catalogs[0].0, SOURCE_ITEMS);
        assert!(catalogs[0].1.is_empty());

        let file = harness.data_dir().join("snippets.toml");
        tokio::fs::create_dir_all(harness.data_dir()).await.unwrap();
        tokio::fs::write(&file, "sig = \"— Flash\"\n[dev]\nid = \"{uuid}\"\n")
            .await
            .unwrap();
        let mut h2 = TestHarness::with_json_config("snippets", json!({ "file": file }));
        let p2 = plugin();
        p2.on_start(h2.context()).await;
        let catalogs2 = h2.drain_catalog();
        assert_eq!(catalogs2.len(), 1);
        assert_eq!(catalogs2[0].1.len(), 2);
        assert_eq!(catalogs2[0].1[0].title, "dev.id");
        assert_eq!(catalogs2[0].1[1].title, "sig");
        let first_uuid = match &catalogs2[0].1[0].effect {
            Some(Effect::InsertText { text }) => text.clone(),
            other => panic!("expected InsertText, got {other:?}"),
        };
        assert_eq!(first_uuid.len(), 36);

        // Opening a new session re-expands dynamic placeholders even when the file is unchanged.
        p2.on_event(
            h2.context(),
            Event::from_wire(host_events::SESSION_OPENED.into(), BinaryValue::empty_map()),
        )
        .await;
        let catalogs3 = h2.drain_catalog();
        assert_eq!(catalogs3.len(), 1);
        let second_uuid = match &catalogs3[0].1[0].effect {
            Some(Effect::InsertText { text }) => text.clone(),
            other => panic!("expected InsertText, got {other:?}"),
        };
        assert_ne!(first_uuid, second_uuid);
    }
}
