//! Standalone sandboxed zero-unsafe Apple Notes plugin (`@notes`, `notes open`, `notes refresh`).

use flash_app_items_common::{AppItemSpec, AppItemsPlugin};

pub type NotesPlugin = AppItemsPlugin;

pub const SPEC: AppItemSpec = AppItemSpec {
    id: "notes",
    kind: "notes",
    source: "notes.notes",
    command: "notes",
    bundle_id: "com.apple.Notes",
    row_kind: "note",
    default_subtitle: "Note",
    requires_running_app: true,
    sort_reminders: false,
    include_aliases: false,
};

pub fn plugin() -> NotesPlugin {
    AppItemsPlugin::new(SPEC)
}
