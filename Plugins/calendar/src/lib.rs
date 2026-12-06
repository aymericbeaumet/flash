//! Standalone sandboxed zero-unsafe `calendar` plugin: EventKit agenda status
//! segments (`flash.calendar.next`, `next_title`, `next_in`, `next_minutes`,
//! `next_start`, `next_end`, `next_ongoing`, `next_link`) and `calendar next` /
//! `calendar join`, backed by `host.calendar`, `host.open`, and
//! `core:calendar.changed`.

pub mod links;

use std::cmp::Ordering;
use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use chrono::{Local, TimeZone};
use flash_plugin::{
    Alert, BinaryValue, CallCtx, Context, Deadline, Event, HostCalendarEventRow, PerformOutcome,
    PerformParams, Plugin, StatusValue, TimerPriority, constants, host_events,
};
use links::{MeetingLink, find_meeting_link};
use tokio::sync::Mutex;

pub const STATUS_SEGMENTS: &[&str] = &[
    "next",
    "next_title",
    "next_in",
    "next_minutes",
    "next_start",
    "next_end",
    "next_ongoing",
    "next_link",
    "next_service",
];

const GRACE_SECONDS: f64 = 600.0;
const MAX_TIMER_SECS: f64 = 86_400.0;
const FAILED_RETRY_SECS: u64 = 300;
const OBSERVED_ASK_TIMEOUT: Duration = Duration::from_secs(60);
const COMMAND_ASK_TIMEOUT: Duration = Duration::from_secs(8);

const DENIED_MESSAGE: &str = "Flash may not read your calendars: allow it in System Settings › Privacy & Security › Calendars";
const UNANSWERED_MESSAGE: &str = "Answer macOS's Calendars prompt, then run the command again";
const NO_LINK_MESSAGE: &str = "The event has no meeting link";

#[derive(Clone, Debug)]
pub struct CalendarSettings {
    pub calendars: Vec<String>,
    pub all_day: bool,
    pub declined: bool,
    pub link_only: bool,
    pub lookahead_hours: i64,
}

impl Default for CalendarSettings {
    fn default() -> Self {
        Self {
            calendars: Vec::new(),
            all_day: false,
            declined: false,
            link_only: false,
            lookahead_hours: 24,
        }
    }
}

impl CalendarSettings {
    pub fn from_config(config: &BTreeMap<String, BinaryValue>) -> Self {
        let calendars = config
            .get("calendars")
            .and_then(|v| match v {
                BinaryValue::Array(items) => Some(
                    items
                        .iter()
                        .filter_map(|e| e.as_str().map(ToOwned::to_owned))
                        .collect(),
                ),
                _ => None,
            })
            .unwrap_or_default();
        let all_day = config
            .get("all_day")
            .and_then(BinaryValue::as_bool)
            .unwrap_or(false);
        let declined = config
            .get("declined")
            .and_then(BinaryValue::as_bool)
            .unwrap_or(false);
        let link_only = config
            .get("link_only")
            .and_then(BinaryValue::as_bool)
            .unwrap_or(false);
        let lookahead_hours = config
            .get("lookahead_hours")
            .and_then(BinaryValue::as_i64)
            .unwrap_or(24)
            .clamp(1, 168);
        Self {
            calendars,
            all_day,
            declined,
            link_only,
            lookahead_hours,
        }
    }

    pub fn lookahead_secs(&self) -> f64 {
        (self.lookahead_hours as f64) * 3600.0
    }
}

#[derive(Clone, Debug)]
pub struct CalEvent {
    pub id: String,
    pub title: String,
    pub start: f64,
    pub end: f64,
    pub link: Option<MeetingLink>,
}

impl CalEvent {
    pub fn display_title(&self) -> String {
        let collapsed: Vec<&str> = self.title.split_whitespace().collect();
        if collapsed.is_empty() {
            "New Event".to_owned()
        } else {
            collapsed.join(" ")
        }
    }
}

#[derive(Clone, Debug)]
pub struct Agenda {
    pub events: Vec<CalEvent>,
    pub lookahead_secs: f64,
}

pub enum JoinSelection<'a> {
    Join(&'a CalEvent, &'a MeetingLink),
    NoLink(&'a CalEvent),
    NoEvent,
}

impl Agenda {
    pub fn from_rows(rows: Vec<HostCalendarEventRow>, settings: &CalendarSettings) -> Self {
        let events = rows
            .into_iter()
            .filter(|ev| !ev.canceled)
            .filter(|ev| settings.all_day || !ev.is_all_day)
            .filter(|ev| settings.declined || !ev.declined)
            .map(|ev| {
                let link =
                    find_meeting_link(ev.url.as_deref(), ev.location.as_deref(), &ev.notes_links);
                CalEvent {
                    id: ev.id,
                    title: ev.title,
                    start: ev.start_unix,
                    end: ev.end_unix,
                    link,
                }
            })
            .filter(|ev| !settings.link_only || ev.link.is_some())
            .collect();
        Self {
            events,
            lookahead_secs: settings.lookahead_secs(),
        }
    }

    fn precedes(a: &CalEvent, b: &CalEvent, latest_first: bool) -> Ordering {
        let start_ord = if latest_first {
            b.start.total_cmp(&a.start)
        } else {
            a.start.total_cmp(&b.start)
        };
        start_ord
            .then_with(|| b.link.is_some().cmp(&a.link.is_some()))
            .then_with(|| a.end.total_cmp(&b.end))
            .then_with(|| a.title.cmp(&b.title))
            .then_with(|| a.id.cmp(&b.id))
    }

    pub fn shown(&self, now: f64) -> Option<&CalEvent> {
        let ongoing = self
            .events
            .iter()
            .filter(|e| e.start <= now && now < e.end && now - e.start < GRACE_SECONDS)
            .min_by(|a, b| Self::precedes(a, b, true));
        if ongoing.is_some() {
            return ongoing;
        }
        self.events
            .iter()
            .filter(|e| e.start > now && e.start <= now + self.lookahead_secs)
            .min_by(|a, b| Self::precedes(a, b, false))
    }

    pub fn join_target(&self, now: f64) -> JoinSelection<'_> {
        let current_shown = self.shown(now);
        if let Some(ev) = self
            .events
            .iter()
            .filter(|e| e.start <= now && now < e.end && e.link.is_some())
            .min_by(|a, b| Self::precedes(a, b, true))
            && let Some(link) = ev.link.as_ref()
        {
            return JoinSelection::Join(ev, link);
        }
        if let Some(ev) = current_shown {
            return match ev.link.as_ref() {
                Some(link) => JoinSelection::Join(ev, link),
                None => JoinSelection::NoLink(ev),
            };
        }
        if let Some(ev) = self
            .events
            .iter()
            .filter(|e| e.start <= now && now < e.end)
            .min_by(|a, b| Self::precedes(a, b, true))
        {
            return JoinSelection::NoLink(ev);
        }
        JoinSelection::NoEvent
    }

    pub fn segments(&self, now: f64) -> Vec<(String, StatusValue)> {
        let Some(event) = self.shown(now) else {
            return empty_segments();
        };
        let ongoing = event.start <= now;
        let minutes = minutes_until(event.start, now);
        let until = if ongoing {
            "now".to_owned()
        } else {
            format!("in {}", format_duration(minutes))
        };
        let escaped_title = escape_markup(&event.display_title());
        let next = format!("{escaped_title} {until}");
        let link = event
            .link
            .as_ref()
            .map(|l| escape_markup(&l.url))
            .unwrap_or_default();
        let service = event
            .link
            .as_ref()
            .map(|l| escape_markup(&l.service))
            .unwrap_or_default();
        vec![
            ("next".into(), StatusValue::text(next)),
            ("next_title".into(), StatusValue::text(escaped_title)),
            ("next_in".into(), StatusValue::text(until)),
            (
                "next_minutes".into(),
                StatusValue::text(minutes.to_string()),
            ),
            (
                "next_start".into(),
                StatusValue::text(format_clock(event.start)),
            ),
            (
                "next_end".into(),
                StatusValue::text(format_clock(event.end)),
            ),
            (
                "next_ongoing".into(),
                StatusValue::text(if ongoing { "1" } else { "" }),
            ),
            ("next_link".into(), StatusValue::text(link)),
            ("next_service".into(), StatusValue::text(service)),
        ]
    }

    pub fn summary(&self, now: f64) -> Option<(String, String)> {
        let event = self.shown(now)?;
        let ongoing = event.start <= now;
        let minutes = minutes_until(event.start, now);
        let until = if ongoing {
            "now".to_owned()
        } else {
            format!("in {}", format_duration(minutes))
        };
        let mut detail = format!(
            "{until} · {}–{}",
            format_clock(event.start),
            format_clock(event.end)
        );
        if let Some(link) = event.link.as_ref() {
            detail.push_str(" · ");
            detail.push_str(&link.service);
        }
        Some((event.display_title(), detail))
    }

    pub fn next_change(&self, now: f64) -> Option<f64> {
        let mut earliest: Option<f64> = None;
        let mut consider = |instant: f64| {
            if instant > now && earliest.is_none_or(|e| instant < e) {
                earliest = Some(instant);
            }
        };
        for event in &self.events {
            consider(event.start - self.lookahead_secs);
            consider(event.start);
            consider(event.start + GRACE_SECONDS);
            consider(event.end);
        }
        if let Some(event) = self.shown(now)
            && event.start > now
        {
            let minutes = minutes_until(event.start, now);
            consider(event.start - ((minutes - 1) as f64) * 60.0);
        }
        earliest
    }
}

pub fn minutes_until(start: f64, now: f64) -> i64 {
    if start <= now {
        return 0;
    }
    (((start - now) / 60.0).ceil() as i64).max(1)
}

pub fn format_duration(minutes: i64) -> String {
    if minutes < 60 {
        return format!("{minutes}m");
    }
    let hours = minutes / 60;
    if hours < 24 {
        let rem = minutes % 60;
        return if rem == 0 {
            format!("{hours}h")
        } else {
            format!("{hours}h {rem}m")
        };
    }
    let days = hours / 24;
    let rem_hours = hours % 24;
    if rem_hours == 0 {
        format!("{days}d")
    } else {
        format!("{days}d {rem_hours}h")
    }
}

pub fn format_clock(instant: f64) -> String {
    let secs = instant.floor() as i64;
    match Local.timestamp_opt(secs, 0).single() {
        Some(dt) => dt.format("%H:%M").to_string(),
        None => "00:00".to_owned(),
    }
}

pub fn escape_markup(text: &str) -> String {
    text.replace('#', "##")
}

fn empty_segments() -> Vec<(String, StatusValue)> {
    STATUS_SEGMENTS
        .iter()
        .map(|s| ((*s).to_owned(), StatusValue::text("")))
        .collect()
}

fn now_unix() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn fit_bytes(text: &str, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text.to_owned();
    }
    let ellipsis = "…";
    let budget = max_bytes.saturating_sub(ellipsis.len());
    let mut end = 0;
    for (idx, ch) in text.char_indices() {
        if idx + ch.len_utf8() > budget {
            break;
        }
        end = idx + ch.len_utf8();
    }
    format!("{}{ellipsis}", &text[..end])
}

fn no_event_message(lookahead_hours: i64) -> String {
    if lookahead_hours == 1 {
        "No event in the next hour".to_owned()
    } else {
        format!("No event in the next {lookahead_hours} hours")
    }
}

enum ReadResult {
    Agenda(Agenda),
    Denied,
    Unanswered,
    Failed(String),
}

#[derive(Default)]
struct State {
    settings: CalendarSettings,
    observed: bool,
    agenda: Option<Agenda>,
    asked_while_observed: bool,
    display_timer: Option<Deadline>,
    refresh_timer: Option<Deadline>,
}

#[derive(Default)]
pub struct CalendarPlugin {
    state: Arc<Mutex<State>>,
}

impl CalendarPlugin {
    async fn refresh_observed(&self, ctx: Context) {
        let (observed, settings, may_ask) = {
            let mut guard = self.state.lock().await;
            if !guard.observed {
                return;
            }
            let may_ask = !guard.asked_while_observed;
            guard.asked_while_observed = true;
            (guard.observed, guard.settings.clone(), may_ask)
        };
        if !observed {
            return;
        }

        let result = read_agenda(&ctx, &settings, may_ask, OBSERVED_ASK_TIMEOUT).await;
        let now = now_unix();
        match result {
            ReadResult::Agenda(agenda) => {
                let segments = agenda.segments(now);
                let next_display = agenda.next_change(now);
                let lookahead = agenda.lookahead_secs;
                let mut guard = self.state.lock().await;
                if !guard.observed {
                    return;
                }
                guard.agenda = Some(agenda);
                ctx.status(segments);
                arm_display_timer(
                    &mut guard,
                    Arc::clone(&self.state),
                    ctx.clone(),
                    next_display,
                    now,
                );
                let read_delay = lookahead.clamp(60.0, MAX_TIMER_SECS);
                arm_refresh_timer(
                    &mut guard,
                    Arc::clone(&self.state),
                    ctx,
                    Duration::from_secs_f64(read_delay),
                );
            }
            ReadResult::Denied | ReadResult::Unanswered => {
                let mut guard = self.state.lock().await;
                guard.agenda = None;
                guard.display_timer = None;
                guard.refresh_timer = None;
                ctx.status(empty_segments());
            }
            ReadResult::Failed(reason) => {
                ctx.warn(format!("[calendar] read failed: {reason}"));
                let mut guard = self.state.lock().await;
                if !guard.observed {
                    return;
                }
                arm_refresh_timer(
                    &mut guard,
                    Arc::clone(&self.state),
                    ctx,
                    Duration::from_secs(FAILED_RETRY_SECS),
                );
            }
        }
    }
}

fn arm_display_timer(
    guard: &mut State,
    state: Arc<Mutex<State>>,
    ctx: Context,
    next_change: Option<f64>,
    now: f64,
) {
    guard.display_timer = None;
    let Some(target) = next_change else {
        return;
    };
    let delay_secs = (target - now).clamp(0.5, MAX_TIMER_SECS);
    let handle = ctx.after(
        Duration::from_secs_f64(delay_secs),
        TimerPriority::High,
        move |ctx| async move {
            let now = now_unix();
            let mut guard = state.lock().await;
            if !guard.observed {
                return;
            }
            if let Some(agenda) = guard.agenda.clone() {
                ctx.status(agenda.segments(now));
                let next = agenda.next_change(now);
                arm_display_timer(&mut guard, Arc::clone(&state), ctx, next, now);
            }
        },
    );
    guard.display_timer = Some(handle);
}

fn arm_refresh_timer(guard: &mut State, state: Arc<Mutex<State>>, ctx: Context, delay: Duration) {
    guard.refresh_timer = None;
    let handle = ctx.after(delay, TimerPriority::Low, move |ctx| async move {
        let plugin = CalendarPlugin {
            state: Arc::clone(&state),
        };
        plugin.refresh_observed(ctx).await;
    });
    guard.refresh_timer = Some(handle);
}

async fn read_agenda(
    ctx: &Context,
    settings: &CalendarSettings,
    may_prompt: bool,
    ask_timeout: Duration,
) -> ReadResult {
    let now = now_unix().floor();
    let to = now + 2.0 * settings.lookahead_secs();

    let reply = match ctx
        .host()
        .calendar_list(now, to, settings.calendars.clone())
        .await
    {
        Ok(r) => r,
        Err(error) => return ReadResult::Failed(error.0),
    };

    if reply.access == "granted" {
        return ReadResult::Agenda(Agenda::from_rows(
            reply.events.unwrap_or_default(),
            settings,
        ));
    }
    if reply.access == "denied" {
        return ReadResult::Denied;
    }
    if !may_prompt {
        return ReadResult::Unanswered;
    }

    let ask = match ctx.host().calendar_request_access(ask_timeout).await {
        Ok(r) => r,
        Err(_) => return ReadResult::Unanswered,
    };
    match ask.access.as_str() {
        "granted" => match ctx
            .host()
            .calendar_list(now, to, settings.calendars.clone())
            .await
        {
            Ok(r) if r.access == "granted" => {
                ReadResult::Agenda(Agenda::from_rows(r.events.unwrap_or_default(), settings))
            }
            Ok(r) if r.access == "denied" => ReadResult::Denied,
            Ok(_) => ReadResult::Unanswered,
            Err(error) => ReadResult::Failed(error.0),
        },
        "denied" => ReadResult::Denied,
        _ => ReadResult::Unanswered,
    }
}

impl Plugin for CalendarPlugin {
    fn id(&self) -> &'static str {
        "calendar"
    }

    async fn on_start(&self, ctx: Context) {
        let settings = CalendarSettings::from_config(&ctx.config_all());
        self.state.lock().await.settings = settings;
    }

    async fn on_config(&self, ctx: Context, config: BTreeMap<String, BinaryValue>) {
        let settings = CalendarSettings::from_config(&config);
        let observed = {
            let mut guard = self.state.lock().await;
            guard.settings = settings;
            guard.observed
        };
        if observed {
            self.refresh_observed(ctx).await;
        }
    }

    async fn on_observed(&self, ctx: Context, segments: Vec<String>) {
        let now_observed = !segments.is_empty();
        {
            let mut guard = self.state.lock().await;
            let was_observed = guard.observed;
            guard.observed = now_observed;
            if !now_observed {
                guard.display_timer = None;
                guard.refresh_timer = None;
                guard.agenda = None;
                guard.asked_while_observed = false;
                if was_observed {
                    ctx.status(empty_segments());
                }
                return;
            }
            if was_observed {
                return;
            }
        }
        self.refresh_observed(ctx).await;
    }

    async fn on_event(&self, ctx: Context, event: Event) {
        if event.name == host_events::CALENDAR_CHANGED {
            let observed = { self.state.lock().await.observed };
            if observed {
                self.refresh_observed(ctx).await;
            }
        }
    }

    async fn perform(&self, call: CallCtx, req: PerformParams) -> PerformOutcome {
        let PerformParams::Command {
            command,
            subcommand,
            ..
        } = req
        else {
            return PerformOutcome::unhandled();
        };
        if command != "calendar" {
            return PerformOutcome::fail(format!("unknown command: {command} {subcommand}"));
        }
        let ctx = call.ctx();
        let settings = { self.state.lock().await.settings.clone() };
        let agenda = match read_agenda(ctx, &settings, true, COMMAND_ASK_TIMEOUT).await {
            ReadResult::Agenda(agenda) => agenda,
            ReadResult::Denied => return PerformOutcome::fail(DENIED_MESSAGE),
            ReadResult::Unanswered => return PerformOutcome::fail(UNANSWERED_MESSAGE),
            ReadResult::Failed(reason) => {
                return PerformOutcome::fail(format!("Could not read your calendars: {reason}"));
            }
        };
        let now = now_unix();

        match subcommand.as_str() {
            "next" => {
                let Some((title, detail)) = agenda.summary(now) else {
                    return PerformOutcome::fail(no_event_message(settings.lookahead_hours));
                };
                let alert = Alert::value(
                    fit_bytes(&title, constants::quotas::ALERT_TITLE_BYTES),
                    fit_bytes(&detail, constants::quotas::ALERT_VALUE_BYTES),
                );
                PerformOutcome::ok()
                    .message(format!("{title} {detail}"))
                    .alert(alert)
            }
            "join" => match agenda.join_target(now) {
                JoinSelection::NoEvent => {
                    PerformOutcome::fail(no_event_message(settings.lookahead_hours))
                }
                JoinSelection::NoLink(_) => PerformOutcome::fail(NO_LINK_MESSAGE),
                JoinSelection::Join(event, link) => {
                    let opened = if let Some(app_url) = link.app_url.as_deref() {
                        if ctx.host().open_url_if_handled(app_url).await.is_ok() {
                            Ok(())
                        } else {
                            ctx.host().open_url(&link.url).await.map(|_| ())
                        }
                    } else {
                        ctx.host().open_url(&link.url).await.map(|_| ())
                    };
                    match opened {
                        Ok(()) => PerformOutcome::ok()
                            .message(format!("Joining {}", event.display_title())),
                        Err(_) => {
                            PerformOutcome::fail("Could not open the meeting link: open failed")
                        }
                    }
                }
            },
            _ => PerformOutcome::fail(format!("unknown command: {command} {subcommand}")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(id: &str, title: &str, start: f64, end: f64, url: Option<&str>) -> HostCalendarEventRow {
        HostCalendarEventRow {
            id: id.into(),
            title: title.into(),
            start_unix: start,
            end_unix: end,
            is_all_day: false,
            calendar: "Work".into(),
            declined: false,
            canceled: false,
            url: url.map(ToOwned::to_owned),
            location: None,
            notes_links: Vec::new(),
        }
    }

    #[test]
    fn formats_durations_and_escapes_markup() {
        assert_eq!(format_duration(5), "5m");
        assert_eq!(format_duration(60), "1h");
        assert_eq!(format_duration(90), "1h 30m");
        assert_eq!(format_duration(1440), "1d");
        assert_eq!(format_duration(1560), "1d 2h");
        assert_eq!(escape_markup("Standup #1"), "Standup ##1");
    }

    #[test]
    fn ongoing_within_grace_wins_and_active_link_wins_join() {
        let now = 1_700_000_000.0;
        let agenda = Agenda::from_rows(
            vec![
                row(
                    "a",
                    "Old Sync",
                    now - 900.0,
                    now + 900.0,
                    Some("https://meet.google.com/abc-defg-hij"),
                ),
                row("b", "Next #2", now + 600.0, now + 1800.0, None),
            ],
            &CalendarSettings::default(),
        );
        // Old Sync is past 10-min grace, so shown() picks Next #2
        assert_eq!(agenda.shown(now).unwrap().id, "b");
        // join_target() prefers active event with link even past grace
        match agenda.join_target(now) {
            JoinSelection::Join(ev, link) => {
                assert_eq!(ev.id, "a");
                assert_eq!(link.service, "Google Meet");
            }
            _ => panic!("expected JoinSelection::Join"),
        }
    }

    fn segment_map(segments: Vec<(String, StatusValue)>) -> BTreeMap<String, String> {
        segments
            .into_iter()
            .map(|(k, v)| match v {
                StatusValue::Text { value } => (k, value),
                other => panic!("expected text status for {k}, got {other:?}"),
            })
            .collect()
    }

    #[test]
    fn publishes_next_service_and_clears_when_absent() {
        let now = 1_700_000_000.0;
        let with_zoom = Agenda::from_rows(
            vec![row(
                "z",
                "Standup",
                now + 300.0,
                now + 1800.0,
                Some("https://us02web.zoom.us/j/123456789"),
            )],
            &CalendarSettings::default(),
        );
        let segs = segment_map(with_zoom.segments(now));
        assert_eq!(segs["next_service"], "Zoom");
        assert_eq!(segs["next_link"], "https://us02web.zoom.us/j/123456789");

        let without_link = Agenda::from_rows(
            vec![row("n", "Focus Time", now + 300.0, now + 1800.0, None)],
            &CalendarSettings::default(),
        );
        let segs = segment_map(without_link.segments(now));
        assert_eq!(segs["next_service"], "");
        assert_eq!(segs["next_link"], "");

        let empty = segment_map(empty_segments());
        assert_eq!(empty["next_service"], "");
    }

    #[test]
    fn link_only_skips_events_without_meeting_link() {
        let now = 1_700_000_000.0;
        let rows = vec![
            row("focus", "Focus Block", now + 300.0, now + 1800.0, None),
            row(
                "meet",
                "Design Review",
                now + 900.0,
                now + 2700.0,
                Some("https://meet.google.com/abc-defg-hij"),
            ),
        ];

        let default_settings = CalendarSettings::from_config(&BTreeMap::new());
        assert!(!default_settings.link_only);
        let all = Agenda::from_rows(rows.clone(), &default_settings);
        assert_eq!(all.shown(now).unwrap().id, "focus");

        let link_only_settings = CalendarSettings::from_config(&BTreeMap::from([(
            "link_only".into(),
            BinaryValue::Bool(true),
        )]));
        assert!(link_only_settings.link_only);
        let filtered = Agenda::from_rows(rows, &link_only_settings);
        assert_eq!(filtered.events.len(), 1);
        assert_eq!(filtered.shown(now).unwrap().id, "meet");
        let segs = segment_map(filtered.segments(now));
        assert_eq!(segs["next_service"], "Google Meet");
    }
}
