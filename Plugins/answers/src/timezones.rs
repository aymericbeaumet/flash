//! World-clock answers over an AOT-compiled static sorted timezone alias table
//! and lazy on-demand `/usr/share/zoneinfo` zone loading (zero startup parse,
//! zero bundled tzdb).

use std::collections::{BTreeMap, HashSet};

use flash_plugin::{Context, Item, ItemExt, LogLevel};
use jiff::Timestamp;
use jiff::tz::{TimeZone, TimeZoneDatabase};

use crate::Engine;

include!(concat!(env!("OUT_DIR"), "/tz_aliases.rs"));

const MAX_ANSWERS: usize = 4;

pub(crate) struct Timezones {
    db: TimeZoneDatabase,
    local_zone: TimeZone,
}

impl Timezones {
    pub(crate) fn new() -> Self {
        Self {
            db: TimeZoneDatabase::from_dir("/usr/share/zoneinfo")
                .unwrap_or_else(|_| TimeZoneDatabase::from_env()),
            local_zone: TimeZone::system(),
        }
    }

    pub(crate) fn log_index(&self, ctx: &Context) {
        ctx.log_fields(
            LogLevel::Debug,
            "[answers] zone index ready",
            BTreeMap::from([("count".to_string(), TZ_ZONE_COUNT.to_string())]),
        );
    }

    fn answers_at(&self, query: &str, now: Timestamp) -> Vec<Item> {
        let query = query.trim().to_ascii_lowercase();
        if query != "time" && !query.starts_with("time ") {
            return Vec::new();
        }
        let mut place = query["time".len()..].trim();
        if let Some(rest) = place.strip_prefix("in ") {
            place = rest.trim();
        }
        if place.is_empty() {
            let mut answers = vec![answer(now, "local", &self.local_zone)];
            if let Ok(utc) = self.db.get("Etc/UTC") {
                answers.push(answer(now, "Etc/UTC", &utc));
            }
            return answers;
        }
        if place.len() < 2 {
            return Vec::new();
        }
        self.matches(place)
            .into_iter()
            .take(MAX_ANSWERS)
            .filter_map(|name| self.db.get(name).ok().map(|zone| answer(now, name, &zone)))
            .collect()
    }

    /// Exact alias first, then lexicographically ordered prefix aliases via
    /// O(log N) binary search over the static AOT table.
    fn matches(&self, place: &str) -> Vec<&'static str> {
        let mut matches = Vec::new();
        let mut seen = HashSet::new();
        let idx = TZ_ALIASES.partition_point(|(alias, _)| *alias < place);
        if let Some(&(alias, canonical)) = TZ_ALIASES.get(idx)
            && alias == place
            && seen.insert(canonical)
        {
            matches.push(canonical);
        }
        for &(alias, canonical) in &TZ_ALIASES[idx..] {
            if !alias.starts_with(place) {
                break;
            }
            if alias != place && seen.insert(canonical) {
                matches.push(canonical);
                if matches.len() >= MAX_ANSWERS {
                    break;
                }
            }
        }
        matches
    }
}

impl Engine for Timezones {
    fn answers(&self, query: &str) -> Vec<Item> {
        self.answers_at(query, Timestamp::now())
    }
}

fn answer(now: Timestamp, label: &str, zone: &TimeZone) -> Item {
    let zoned = now.to_zoned_datetime(zone.clone());
    let title = format!("{} — {label}", zoned.strftime("%H:%M %a"));
    let compact_offset = zoned.strftime("%z").to_string();
    let offset = match compact_offset.split_at_checked(3) {
        Some((hours, minutes)) => format!("{hours}:{minutes}"),
        None => compact_offset,
    };
    Item::copy_answer(format!("tz:{label}"), title, Some(format!("UTC{offset}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn timezones() -> Timezones {
        let db = TimeZoneDatabase::from_dir("/usr/share/zoneinfo").unwrap();
        let paris = db.get("Europe/Paris").unwrap();
        Timezones {
            db,
            local_zone: paris,
        }
    }

    #[test]
    fn exact_city_alias_wins_before_prefix_matches() {
        let timezones = timezones();
        let matches = timezones.matches("new york");
        assert_eq!(matches.first(), Some(&"America/New_York"));
        assert_eq!(matches.len(), 1);

        let prefix = timezones.matches("tok");
        assert_eq!(prefix.first(), Some(&"Asia/Tokyo"));
    }

    #[test]
    fn evaluator_preserves_claiming_rules_and_four_answer_cap() {
        let timezones = timezones();
        let now: Timestamp = "2024-01-15T12:34:00Z".parse().unwrap();
        assert!(timezones.answers_at("timer", now).is_empty());
        assert!(timezones.answers_at("time a", now).is_empty());
        assert!(timezones.answers_at("time in a", now).is_empty());
        assert!(timezones.answers_at("time am", now).len() <= MAX_ANSWERS);
    }

    #[test]
    fn evaluator_formats_local_utc_and_dst_offsets_deterministically() {
        let timezones = timezones();
        let winter: Timestamp = "2024-01-15T12:34:00Z".parse().unwrap();
        let bare = timezones.answers_at("time", winter);
        assert_eq!(bare.len(), 2);
        assert_eq!(bare[0].title, "13:34 Mon — local");
        assert_eq!(bare[0].subtitle.as_deref(), Some("UTC+01:00"));
        assert_eq!(bare[1].title, "12:34 Mon — Etc/UTC");
        assert_eq!(bare[1].subtitle.as_deref(), Some("UTC+00:00"));

        let summer: Timestamp = "2024-07-15T12:34:00Z".parse().unwrap();
        let paris = timezones.answers_at("time in paris", summer);
        assert_eq!(paris[0].title, "14:34 Mon — Europe/Paris");
        assert_eq!(paris[0].subtitle.as_deref(), Some("UTC+02:00"));
    }
}
