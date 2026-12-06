//! Standalone sandboxed zero-unsafe Apple Contacts plugin (`@contacts`, `contacts open`, `contacts refresh`).

use flash_app_items_common::{AppItemSpec, AppItemsPlugin};

pub type ContactsPlugin = AppItemsPlugin;

pub const SPEC: AppItemSpec = AppItemSpec {
    id: "contacts",
    kind: "contacts",
    source: "contacts.cards",
    command: "contacts",
    bundle_id: "com.apple.AddressBook",
    row_kind: "contact",
    default_subtitle: "Contact",
    requires_running_app: false,
    sort_reminders: false,
    include_aliases: true,
};

pub fn plugin() -> ContactsPlugin {
    AppItemsPlugin::new(SPEC)
}
