//! Standalone sandboxed zero-unsafe `system` plugin: 9 machine & session
//! actions exposed as commands and `@system` rows, backed by `host.system`.

use flash_plugin::{
    CallCtx, Item, ItemBuilder, ItemsQueryParams, PerformOutcome, PerformParams, Plugin,
};

pub const SOURCE_NAME: &str = "system.actions";

#[derive(Clone, Copy)]
pub struct SystemEntry {
    pub command: &'static str,
    pub subcommand: &'static str,
    pub action: &'static str,
    pub title: &'static str,
    pub subtitle: &'static str,
    pub aliases: &'static [&'static str],
    pub confirm: Option<&'static str>,
}

impl SystemEntry {
    pub fn full_command(&self) -> String {
        format!("{} {}", self.command, self.subcommand)
    }
}

pub const ENTRIES: &[SystemEntry] = &[
    SystemEntry {
        command: "screen",
        subcommand: "lock",
        action: "lock_screen",
        title: "Lock screen",
        subtitle: "Require password and keep apps running",
        aliases: &["lock", "screen", "secure", "password"],
        confirm: None,
    },
    SystemEntry {
        command: "system",
        subcommand: "sleep",
        action: "sleep",
        title: "Sleep Mac",
        subtitle: "Put the machine to sleep",
        aliases: &["sleep", "suspend", "standby"],
        confirm: None,
    },
    SystemEntry {
        command: "display",
        subcommand: "sleep",
        action: "display_sleep",
        title: "Turn display off",
        subtitle: "Sleep the display without sleeping the machine",
        aliases: &["displaysleep", "display", "screen", "off"],
        confirm: None,
    },
    SystemEntry {
        command: "system",
        subcommand: "restart",
        action: "restart",
        title: "Restart Mac",
        subtitle: "Ask macOS to restart",
        aliases: &["restart", "reboot"],
        confirm: Some("Restart this Mac?"),
    },
    SystemEntry {
        command: "system",
        subcommand: "shutdown",
        action: "shutdown",
        title: "Shut down Mac",
        subtitle: "Ask macOS to power off",
        aliases: &["shutdown", "power", "poweroff", "halt"],
        confirm: Some("Shut down this Mac?"),
    },
    SystemEntry {
        command: "system",
        subcommand: "logout",
        action: "logout",
        title: "Log out",
        subtitle: "End the current macOS login session",
        aliases: &["logout", "sign out", "signout"],
        confirm: Some("Log out of macOS?"),
    },
    SystemEntry {
        command: "trash",
        subcommand: "empty",
        action: "empty_trash",
        title: "Empty Trash",
        subtitle: "Ask Finder to empty the Trash",
        aliases: &["trash", "bin", "garbage"],
        confirm: Some("Empty the Trash?"),
    },
    SystemEntry {
        command: "appearance",
        subcommand: "toggle",
        action: "toggle_appearance",
        title: "Toggle dark mode",
        subtitle: "Switch between light and dark appearance",
        aliases: &["dark", "appearance", "light"],
        confirm: None,
    },
    SystemEntry {
        command: "screensaver",
        subcommand: "start",
        action: "screensaver",
        title: "Start screen saver",
        subtitle: "Launch ScreenSaverEngine",
        aliases: &["screensaver", "screen saver", "screensave"],
        confirm: None,
    },
];

pub fn find_entry(full_command: &str) -> Option<&'static SystemEntry> {
    ENTRIES
        .iter()
        .find(|entry| entry.full_command() == full_command)
}

pub fn build_rows() -> Vec<Item> {
    ENTRIES
        .iter()
        .map(|entry| {
            let full = entry.full_command();
            let mut aliases: Vec<String> = entry.aliases.iter().map(|s| (*s).to_owned()).collect();
            aliases.push(full.clone());
            let mut builder = ItemBuilder::new(format!("system:{full}"), entry.title)
                .source(SOURCE_NAME)
                .kind("system_action")
                .subtitle(entry.subtitle)
                .aliases(aliases)
                .payload(full)
                .finishes_command(true);
            if let Some(prompt) = entry.confirm {
                builder = builder.confirm(prompt);
            }
            builder.build()
        })
        .collect()
}

#[derive(Default)]
pub struct SystemPlugin;

impl Plugin for SystemPlugin {
    fn id(&self) -> &'static str {
        "system"
    }

    async fn query(&self, _call: CallCtx, params: ItemsQueryParams) -> Result<Vec<Item>, String> {
        if params.source.as_deref() != Some(SOURCE_NAME) {
            return Ok(Vec::new());
        }
        Ok(build_rows())
    }

    async fn perform(&self, call: CallCtx, req: PerformParams) -> PerformOutcome {
        let entry = match req {
            PerformParams::Command {
                command,
                subcommand,
                ..
            } => {
                let name = format!("{command} {subcommand}");
                match find_entry(&name) {
                    Some(e) => e,
                    None => return PerformOutcome::fail(format!("unknown command: {name}")),
                }
            }
            PerformParams::Resolve { item, .. } => {
                let payload = item
                    .metadata
                    .as_ref()
                    .and_then(|m| m.get("payload"))
                    .map(String::as_str);
                match payload.and_then(find_entry) {
                    Some(e) => e,
                    None => return PerformOutcome::fail("unknown system action"),
                }
            }
            PerformParams::Navigate { .. } | PerformParams::RowAction { .. } => {
                return PerformOutcome::unhandled();
            }
        };

        let full = entry.full_command();
        match call.ctx().host().system_action(entry.action).await {
            Ok(()) => PerformOutcome::ok(),
            Err(error) => PerformOutcome::fail(format!("{full} failed: {}", error.0)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exposes_all_nine_system_actions_with_destructive_confirmations() {
        let rows = build_rows();
        assert_eq!(rows.len(), 9);
        let destructive: Vec<&str> = rows
            .iter()
            .filter(|r| r.confirm.is_some())
            .map(|r| r.title.as_str())
            .collect();
        assert_eq!(
            destructive,
            vec!["Restart Mac", "Shut down Mac", "Log out", "Empty Trash"]
        );
    }
}
