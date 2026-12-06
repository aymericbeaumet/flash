//! Dynamic host-side event subscription builder, typed event accessors,
//! application watch helper, and replacement-slot event coalescing mailbox.

use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;

use crate::generated::{BinaryValue, EventRule, constants};

// ---------------------------------------------------------------------------
// EventFilter — builder for `Frame::Sub`
// ---------------------------------------------------------------------------

/// Ergonomic builder for host-side predicated `Frame::Sub` rules.
#[derive(Debug, Default, Clone, PartialEq)]
pub struct EventFilter {
    rules: Vec<EventRule>,
}

impl EventFilter {
    pub fn new() -> Self {
        Self::default()
    }

    /// Subscribe to an exact `core:*` event name or trailing wildcard glob (`core:apps.*`).
    pub fn event(mut self, event: impl Into<String>) -> Self {
        self.rules.push(EventRule {
            event: event.into(),
            pid: None,
            bundle_id: None,
            notifications: None,
        });
        self
    }

    /// Subscribe to `core:ax.changed` filtered by optional pid, bundle ID, and AX notifications.
    pub fn ax(
        mut self,
        pid: Option<i32>,
        bundle_id: Option<String>,
        notifications: &[&str],
    ) -> Self {
        self.rules.push(EventRule {
            event: host_events::AX_CHANGED.to_owned(),
            pid,
            bundle_id,
            notifications: if notifications.is_empty() {
                None
            } else {
                Some(notifications.iter().map(|s| (*s).to_owned()).collect())
            },
        });
        self
    }

    /// Append a raw [`EventRule`].
    pub fn rule(mut self, rule: EventRule) -> Self {
        self.rules.push(rule);
        self
    }

    pub fn into_rules(self) -> Vec<EventRule> {
        self.rules
    }
}

// ---------------------------------------------------------------------------
// Vocabulary constants
// ---------------------------------------------------------------------------

pub mod host_events {
    pub const APPS_CHANGED: &str = "core:apps.changed";
    pub const APPS_LAUNCHED: &str = "core:apps.launched";
    pub const APPS_TERMINATED: &str = "core:apps.terminated";
    pub const FOCUS_CHANGED: &str = "core:focus.changed";
    pub const WINDOW_FOCUS_CHANGED: &str = "core:window.focus.changed";
    pub const WINDOWS_CATALOG: &str = "core:windows.catalog";
    pub const WINDOWS_FOCUSED: &str = "core:windows.focused";
    pub const WINDOWS_REMOVED: &str = "core:windows.removed";
    pub const WINDOWS_DRAG_SETTLED: &str = "core:windows.drag_settled";
    pub const WINDOWS_RULES_CHANGED: &str = "core:windows.rules_changed";
    pub const SCREENS_CHANGED: &str = "core:screens.changed";
    pub const AX_CHANGED: &str = "core:ax.changed";
    pub const CONFIG_CHANGED: &str = "core:config.changed";
    pub const POWER_CHANGED: &str = "core:power.changed";
    pub const NETWORK_CHANGED: &str = "core:network.changed";
    pub const VOLUMES_CHANGED: &str = "core:volumes.changed";
    pub const LOG_LEVEL_CHANGED: &str = "core:log_level.changed";
    pub const CALENDAR_CHANGED: &str = "core:calendar.changed";
    pub const CLIPBOARD_CHANGED: &str = "core:clipboard.changed";
    pub const STATUS_OBSERVED: &str = "core:status.observed";
    pub const SESSION_OPENED: &str = "core:session.opened";
    pub const SYSTEM_SLEPT: &str = "core:system.slept";
    pub const SYSTEM_WOKE: &str = "core:system.woke";
    pub const DISPLAYS_SLEPT: &str = "core:displays.slept";
    pub const DISPLAYS_WOKE: &str = "core:displays.woke";
    pub const SCREEN_LOCKED: &str = "core:screen.locked";
    pub const SCREEN_UNLOCKED: &str = "core:screen.unlocked";
    pub const DISPLAYS_CHANGED: &str = "core:displays.changed";
    pub const SPACE_CHANGED: &str = "core:space.changed";
    pub const USER_IDLE: &str = "core:user.idle";
    pub const USER_ACTIVE: &str = "core:user.active";
    pub const USB_ATTACHED: &str = "core:usb.attached";
    pub const USB_DETACHED: &str = "core:usb.detached";
    pub const CLOCK_MINUTE: &str = "core:clock.minute";
    pub const MODE_CHANGED: &str = "core:mode.changed";
    pub const HINTS_SHOWN: &str = "core:hints.shown";
    pub const HINTS_COMMITTED: &str = "core:hints.committed";
    pub const HINTS_CANCELLED: &str = "core:hints.cancelled";
    pub const MONITOR_TRIGGERED: &str = "core:monitor.triggered";
}

pub mod ax_notifications {
    pub const FOCUSED_UI_ELEMENT_CHANGED: &str = "AXFocusedUIElementChanged";
    pub const FOCUSED_WINDOW_CHANGED: &str = "AXFocusedWindowChanged";
    pub const MAIN_WINDOW_CHANGED: &str = "AXMainWindowChanged";
    pub const LAYOUT_CHANGED: &str = "AXLayoutChanged";
    pub const SELECTED_CHILDREN_CHANGED: &str = "AXSelectedChildrenChanged";
    pub const SELECTED_ROWS_CHANGED: &str = "AXSelectedRowsChanged";
    pub const VALUE_CHANGED: &str = "AXValueChanged";
    pub const WINDOW_RESIZED: &str = "AXWindowResized";
    pub const WINDOW_MOVED: &str = "AXWindowMoved";
    pub const WINDOW_CREATED: &str = "AXWindowCreated";
    pub const WINDOW_MINIATURIZED: &str = "AXWindowMiniaturized";
    pub const WINDOW_DEMINIATURIZED: &str = "AXWindowDeminiaturized";
    pub const APPLICATION_HIDDEN: &str = "AXApplicationHidden";
    pub const APPLICATION_SHOWN: &str = "AXApplicationShown";
    pub const TITLE_CHANGED: &str = "AXTitleChanged";
    pub const CREATED: &str = "AXCreated";
    pub const UI_ELEMENT_DESTROYED: &str = "AXUIElementDestroyed";
    pub const ROW_EXPANDED: &str = "AXRowExpanded";
    pub const ROW_COLLAPSED: &str = "AXRowCollapsed";
    pub const MENU_OPENED: &str = "AXMenuOpened";
    pub const MENU_CLOSED: &str = "AXMenuClosed";
}

// ---------------------------------------------------------------------------
// RunningApplication & typed Event
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct RunningApplication {
    pub bundle_id: String,
    pub pid: i32,
    #[serde(default)]
    pub localized_name: String,
}

/// A host event delivered to `Plugin::on_event`.
#[derive(Debug, Clone, PartialEq)]
pub struct Event {
    pub name: String,
    pub payload: BinaryValue,
    pub bundle_id: Option<String>,
    pub pid: Option<i32>,
    pub notification: Option<String>,
    pub segments: Option<Vec<String>>,
}

impl Event {
    pub fn from_wire(name: String, payload: BinaryValue) -> Self {
        let bundle_id = payload
            .get("bundle_id")
            .and_then(BinaryValue::as_str)
            .map(ToOwned::to_owned);
        let pid = payload
            .get("pid")
            .and_then(BinaryValue::as_i64)
            .and_then(|v| i32::try_from(v).ok());
        let notification = payload
            .get("notification")
            .and_then(BinaryValue::as_str)
            .map(ToOwned::to_owned);
        let segments = payload
            .get("segments")
            .and_then(BinaryValue::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(BinaryValue::as_str)
                    .map(ToOwned::to_owned)
                    .collect()
            });
        Self {
            name,
            payload,
            bundle_id,
            pid,
            notification,
            segments,
        }
    }

    pub fn is_ax_change(&self, notifications: &[&str]) -> bool {
        self.name == host_events::AX_CHANGED
            && self
                .notification
                .as_deref()
                .is_some_and(|n| notifications.contains(&n))
    }

    /// Parse `running_applications` array from `core:apps.changed` payloads.
    pub fn running_applications(&self) -> Option<Vec<RunningApplication>> {
        self.payload
            .get("running_applications")
            .and_then(parse_running_applications)
    }
}

pub(crate) fn parse_running_applications(value: &BinaryValue) -> Option<Vec<RunningApplication>> {
    let apps = value.as_array()?;
    let mut out = Vec::with_capacity(apps.len());
    for entry in apps {
        let bundle_id = entry.get("bundle_id").and_then(BinaryValue::as_str)?;
        let pid = entry
            .get("pid")
            .and_then(BinaryValue::as_i64)
            .and_then(|v| i32::try_from(v).ok())?;
        let localized_name = entry
            .get("localized_name")
            .and_then(BinaryValue::as_str)
            .unwrap_or_default();
        out.push(RunningApplication {
            bundle_id: bundle_id.to_owned(),
            pid,
            localized_name: localized_name.to_owned(),
        });
    }
    Some(out)
}

// ---------------------------------------------------------------------------
// AppWatch — filters host focus/app events to a plugin's target bundle IDs
// ---------------------------------------------------------------------------

#[derive(Default)]
struct AppWatchState {
    focused: Option<String>,
    running: Option<Vec<(String, i32)>>,
}

/// Tracks focus transitions and running app diffs for a family of bundle IDs.
pub struct AppWatch(Mutex<AppWatchState>);

impl Default for AppWatch {
    fn default() -> Self {
        Self::new()
    }
}

impl AppWatch {
    pub const fn new() -> Self {
        Self(Mutex::new(AppWatchState {
            focused: None,
            running: None,
        }))
    }

    pub fn touches(
        &self,
        event: &Event,
        running: &[RunningApplication],
        ours: impl Fn(&str) -> bool,
    ) -> bool {
        let mut state = self.0.lock().unwrap_or_else(|e| e.into_inner());
        match event.name.as_str() {
            host_events::SESSION_OPENED => true,
            host_events::FOCUS_CHANGED | host_events::WINDOW_FOCUS_CHANGED => {
                let prev = std::mem::replace(&mut state.focused, event.bundle_id.clone());
                prev.as_deref().is_some_and(&ours) || state.focused.as_deref().is_some_and(&ours)
            }
            host_events::APPS_LAUNCHED | host_events::APPS_TERMINATED => {
                event.bundle_id.as_deref().is_some_and(ours)
            }
            host_events::APPS_CHANGED => {
                let mut current: Vec<(String, i32)> = running
                    .iter()
                    .filter(|app| ours(&app.bundle_id))
                    .map(|app| (app.bundle_id.clone(), app.pid))
                    .collect();
                current.sort();
                let changed = state.running.as_ref() != Some(&current);
                state.running = Some(current);
                changed
            }
            _ => false,
        }
    }
}

// ---------------------------------------------------------------------------
// EventMailbox — replacement-slot coalescing queue
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct ReplacementKey {
    name: String,
    pid: Option<i32>,
    notification: Option<String>,
}

/// Bounded event queue that coalesces replacement-class host events in place
/// (e.g., `core:focus.changed`, `core:ax.changed`, `core:status.observed`)
/// instead of letting stale snapshots pile up behind an async consumer.
#[derive(Debug, Default)]
pub struct EventMailbox {
    queue: VecDeque<Event>,
    slots: HashMap<ReplacementKey, usize>,
    generation: usize,
}

impl EventMailbox {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn push(&mut self, event: Event) {
        if constants::host_events::REPLACEMENT.contains(&event.name.as_str()) {
            let key = ReplacementKey {
                name: event.name.clone(),
                pid: if event.name == host_events::AX_CHANGED {
                    event.pid
                } else {
                    None
                },
                notification: if event.name == host_events::AX_CHANGED {
                    event.notification.clone()
                } else {
                    None
                },
            };
            if let Some(&slot_gen) = self.slots.get(&key) {
                let idx = slot_gen.saturating_sub(self.generation);
                if let Some(existing) = self.queue.get_mut(idx) {
                    *existing = event;
                    return;
                }
            }
            if self.slots.len() >= constants::transport_limits::PLUGIN_REPLACEMENT_SLOTS {
                self.pop();
            }
            let pos = self.generation + self.queue.len();
            self.queue.push_back(event);
            self.slots.insert(key, pos);
            return;
        }
        if self.queue.len() >= constants::transport_limits::PLUGIN_EVENT_FRAMES {
            self.pop();
        }
        self.queue.push_back(event);
    }

    pub fn pop(&mut self) -> Option<Event> {
        let ev = self.queue.pop_front()?;
        self.generation = self.generation.wrapping_add(1);
        if constants::host_events::REPLACEMENT.contains(&ev.name.as_str()) {
            let key = ReplacementKey {
                name: ev.name.clone(),
                pid: if ev.name == host_events::AX_CHANGED {
                    ev.pid
                } else {
                    None
                },
                notification: if ev.name == host_events::AX_CHANGED {
                    ev.notification.clone()
                } else {
                    None
                },
            };
            if self.slots.get(&key).copied() == Some(self.generation.wrapping_sub(1)) {
                self.slots.remove(&key);
            }
        }
        Some(ev)
    }

    pub fn is_empty(&self) -> bool {
        self.queue.is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mailbox_coalesces_replacement_events_in_place() {
        let mut mb = EventMailbox::new();
        mb.push(Event::from_wire(
            host_events::FOCUS_CHANGED.into(),
            BinaryValue::from_json_value(serde_json::json!({"bundle_id": "a.first", "pid": 1})),
        ));
        mb.push(Event::from_wire(
            host_events::SESSION_OPENED.into(),
            BinaryValue::empty_map(),
        ));
        mb.push(Event::from_wire(
            host_events::FOCUS_CHANGED.into(),
            BinaryValue::from_json_value(serde_json::json!({"bundle_id": "b.second", "pid": 2})),
        ));
        let first = mb.pop().unwrap();
        assert_eq!(first.name, host_events::FOCUS_CHANGED);
        assert_eq!(first.bundle_id.as_deref(), Some("b.second"));
        let second = mb.pop().unwrap();
        assert_eq!(second.name, host_events::SESSION_OPENED);
        assert!(mb.pop().is_none());
    }
}
