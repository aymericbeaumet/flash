//! Standalone sandboxed zero-unsafe Apple Reminders plugin (`@reminders`, `reminders open`, `reminders refresh`).

use flash_app_items_common::{AppItemSpec, AppItemsPlugin};

pub type RemindersPlugin = AppItemsPlugin;

pub const SPEC: AppItemSpec = AppItemSpec {
    id: "reminders",
    kind: "reminders",
    source: "reminders.tasks",
    command: "reminders",
    bundle_id: "com.apple.reminders",
    row_kind: "reminder",
    default_subtitle: "Reminder",
    requires_running_app: true,
    sort_reminders: true,
    include_aliases: false,
};

pub fn plugin() -> RemindersPlugin {
    AppItemsPlugin::new(SPEC)
}
