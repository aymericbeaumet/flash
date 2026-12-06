//! Pure scratchpad argument parsing, screen selection, centered-frame geometry,
//! application matching, and toggle state machine.

use std::collections::BTreeMap;

use flash_plugin::{CommandView, HostRunningAppEntry, HostWindowScreen, Rect};

/// Default scratchpad width as a percentage of the active screen's usable width.
pub const DEFAULT_WIDTH_PERCENT: f64 = 78.0;

/// Default scratchpad height as a percentage of the active screen's usable height.
pub const DEFAULT_HEIGHT_PERCENT: f64 = 78.0;

/// Parsed arguments for `scratchpad toggle --app=<name|bundle> [--width=78%] [--height=78%]`.
#[derive(Debug, Clone, PartialEq)]
pub struct ScratchpadParams {
    pub app: String,
    pub width_percent: f64,
    pub height_percent: f64,
}

impl ScratchpadParams {
    pub fn new(app: impl Into<String>) -> Self {
        Self {
            app: app.into(),
            width_percent: DEFAULT_WIDTH_PERCENT,
            height_percent: DEFAULT_HEIGHT_PERCENT,
        }
    }
}

/// Decision produced by [`ScratchpadState::decide`].
#[derive(Debug, Clone, PartialEq)]
pub enum ScratchpadAction {
    /// Target app is frontmost and visible: hide it and optionally restore focus.
    HideAndRestore {
        target_pid: i32,
        restore_pid: Option<i32>,
    },
    /// Target app is running: unhide/activate, place at `frame`, and float if tiled.
    ShowRunning {
        target_pid: i32,
        frame: Rect,
        screen_identity: String,
    },
    /// Target app is not running: launch by name or bundle ID, then place and float.
    LaunchAndShow {
        app_query: String,
        frame: Rect,
        screen_identity: String,
    },
}

/// Parses a percentage argument accepting `"78%"` or `"78"` in `1.0..=100.0`.
pub fn parse_percent(raw: &str) -> Option<f64> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let number = trimmed.strip_suffix('%').unwrap_or(trimmed);
    if number.is_empty() || number.bytes().any(|b| b.is_ascii_whitespace()) {
        return None;
    }
    let value: f64 = number.parse().ok()?;
    if !value.is_finite() || !(1.0..=100.0).contains(&value) {
        return None;
    }
    Some(value)
}

/// Parses arguments for `scratchpad toggle`.
pub fn parse_toggle_params(cmd: &CommandView<'_>) -> Result<ScratchpadParams, String> {
    let app = cmd
        .value("app")
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| {
            "usage: scratchpad toggle --app=<name|bundle> [--width=78%] [--height=78%]".to_owned()
        })?
        .to_owned();

    let width_percent = match cmd.value("width") {
        Some(raw) => parse_percent(raw).ok_or_else(|| {
            format!("invalid --width value {raw:?}: expected a percentage between 1% and 100%")
        })?,
        None if cmd.flag("width") => {
            return Err("invalid --width flag: expected a percentage between 1% and 100%".into());
        }
        None => DEFAULT_WIDTH_PERCENT,
    };

    let height_percent = match cmd.value("height") {
        Some(raw) => parse_percent(raw).ok_or_else(|| {
            format!("invalid --height value {raw:?}: expected a percentage between 1% and 100%")
        })?,
        None if cmd.flag("height") => {
            return Err("invalid --height flag: expected a percentage between 1% and 100%".into());
        }
        None => DEFAULT_HEIGHT_PERCENT,
    };

    Ok(ScratchpadParams {
        app,
        width_percent,
        height_percent,
    })
}

/// Picks the target screen: active screen first, then main screen, then first available.
pub fn pick_active_screen(screens: &[HostWindowScreen]) -> Option<&HostWindowScreen> {
    screens
        .iter()
        .find(|screen| screen.is_active)
        .or_else(|| screens.iter().find(|screen| screen.is_main))
        .or_else(|| screens.first())
}

/// Pure single-key scratchpad toggle state machine: remembers which application
/// was focused before each scratchpad opened so hiding it restores focus cleanly.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct ScratchpadState {
    previous_app_by_key: BTreeMap<String, i32>,
}

impl ScratchpadState {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn previous_app_by_key(&self) -> &BTreeMap<String, i32> {
        &self.previous_app_by_key
    }

    pub fn restore_previous_apps(&mut self, map: BTreeMap<String, i32>) {
        self.previous_app_by_key = map;
    }

    /// Computes the centered floating scratchpad rect inside `usable_frame`
    /// (global NSScreen bottom-left coordinates).
    pub fn centered_frame(width_percent: f64, height_percent: f64, usable_frame: &Rect) -> Rect {
        let clamped_w = width_percent.clamp(1.0, 100.0);
        let clamped_h = height_percent.clamp(1.0, 100.0);
        let width = (usable_frame.width * clamped_w / 100.0).round();
        let height = (usable_frame.height * clamped_h / 100.0).round();
        let x = (usable_frame.x + (usable_frame.width - width) / 2.0).round();
        let y = (usable_frame.y + (usable_frame.height - height) / 2.0).round();
        Rect::new(x, y, width, height)
    }

    /// Normalizes a query or app name into a lookup key (trimmed, lowercase,
    /// stripping any trailing `.app` suffix).
    pub fn normalized_key(app_query: &str) -> String {
        let trimmed = app_query.trim().to_lowercase();
        if let Some(stripped) = trimmed.strip_suffix(".app") {
            stripped.to_owned()
        } else {
            trimmed
        }
    }

    /// Resolves a running application matching `query` by exact bundle ID,
    /// exact localized name (with or without `.app`), or case-insensitive prefix.
    pub fn matching_running_app<'a>(
        query: &str,
        running_apps: &'a [HostRunningAppEntry],
        excluding_pid: Option<i32>,
    ) -> Option<&'a HostRunningAppEntry> {
        let raw_lower = query.trim().to_lowercase();
        let normalized = Self::normalized_key(query);
        if normalized.is_empty() {
            return None;
        }

        let candidates = || {
            running_apps
                .iter()
                .filter(|app| Some(app.pid) != excluding_pid)
        };

        if let Some(by_bundle) = candidates().find(|app| {
            app.bundle_id.as_deref().is_some_and(|bundle_id| {
                let bid = bundle_id.trim().to_lowercase();
                bid == raw_lower || bid == normalized
            })
        }) {
            return Some(by_bundle);
        }

        if let Some(by_name) = candidates().find(|app| {
            app.localized_name
                .as_deref()
                .is_some_and(|name| Self::normalized_key(name) == normalized)
        }) {
            return Some(by_name);
        }

        candidates().find(|app| {
            app.localized_name
                .as_deref()
                .is_some_and(|name| Self::normalized_key(name).starts_with(&normalized))
        })
    }

    /// Decides whether to hide, show, or launch the requested scratchpad app
    /// and updates `previous_app_by_key` accordingly.
    pub fn decide(
        &mut self,
        params: &ScratchpadParams,
        frontmost_pid: Option<i32>,
        running_apps: &[HostRunningAppEntry],
        active_screen: &HostWindowScreen,
        flash_pid: i32,
    ) -> ScratchpadAction {
        let key = Self::normalized_key(&params.app);
        let matched = Self::matching_running_app(&params.app, running_apps, Some(flash_pid));

        if let Some(matched) = matched
            && Some(matched.pid) == frontmost_pid
            && !matched.is_hidden
        {
            let saved = self.previous_app_by_key.remove(&key);
            let restore_pid = saved.filter(|&pid| {
                pid != matched.pid
                    && pid != flash_pid
                    && running_apps.iter().any(|app| app.pid == pid)
            });
            return ScratchpadAction::HideAndRestore {
                target_pid: matched.pid,
                restore_pid,
            };
        }

        if let Some(front_pid) = frontmost_pid
            && front_pid != flash_pid
            && matched.map(|app| app.pid) != Some(front_pid)
        {
            self.previous_app_by_key.insert(key, front_pid);
        }

        let frame = Self::centered_frame(
            params.width_percent,
            params.height_percent,
            &active_screen.usable_frame,
        );
        let screen_identity = active_screen.identity.clone();

        if let Some(matched) = matched {
            ScratchpadAction::ShowRunning {
                target_pid: matched.pid,
                frame,
                screen_identity,
            }
        } else {
            ScratchpadAction::LaunchAndShow {
                app_query: params.app.clone(),
                frame,
                screen_identity,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::PerformParams;

    fn make_command(args: &[&str]) -> PerformParams {
        PerformParams::Command {
            command: "scratchpad".to_owned(),
            subcommand: "toggle".to_owned(),
            args: args.iter().map(|arg| (*arg).to_owned()).collect(),
            context: None,
            count: None,
            confirmed: None,
            variant: None,
            target_pid: None,
        }
    }

    fn make_app(
        pid: i32,
        bundle_id: Option<&str>,
        localized_name: Option<&str>,
        is_hidden: bool,
    ) -> HostRunningAppEntry {
        HostRunningAppEntry {
            pid,
            bundle_id: bundle_id.map(ToOwned::to_owned),
            localized_name: localized_name.map(ToOwned::to_owned),
            is_hidden,
        }
    }

    fn make_screen(
        identity: &str,
        frame: Rect,
        usable_frame: Rect,
        is_main: bool,
        is_active: bool,
    ) -> HostWindowScreen {
        HostWindowScreen {
            identity: identity.to_owned(),
            frame,
            usable_frame,
            is_main,
            is_active,
        }
    }

    #[test]
    fn parse_percent_accepts_with_or_without_suffix_and_rejects_invalid() {
        assert_eq!(parse_percent("78%"), Some(78.0));
        assert_eq!(parse_percent("78"), Some(78.0));
        assert_eq!(parse_percent(" 65.5% "), Some(65.5));
        assert_eq!(parse_percent("1%"), Some(1.0));
        assert_eq!(parse_percent("1"), Some(1.0));
        assert_eq!(parse_percent("100%"), Some(100.0));
        assert_eq!(parse_percent("100"), Some(100.0));

        assert_eq!(parse_percent(""), None);
        assert_eq!(parse_percent("%"), None);
        assert_eq!(parse_percent("0%"), None);
        assert_eq!(parse_percent("0"), None);
        assert_eq!(parse_percent("0.5%"), None);
        assert_eq!(parse_percent("100.1%"), None);
        assert_eq!(parse_percent("120%"), None);
        assert_eq!(parse_percent("-10%"), None);
        assert_eq!(parse_percent("NaN"), None);
        assert_eq!(parse_percent("inf"), None);
        assert_eq!(parse_percent("infinity"), None);
        assert_eq!(parse_percent("78%%"), None);
        assert_eq!(parse_percent("78 %"), None);
        assert_eq!(parse_percent("wide"), None);
    }

    #[test]
    fn parse_toggle_params_handles_defaults_custom_sizes_and_errors() {
        let bare = make_command(&["--app=Ghostty"]);
        let view = CommandView::from_params(&bare).unwrap();
        assert_eq!(
            parse_toggle_params(&view),
            Ok(ScratchpadParams {
                app: "Ghostty".to_owned(),
                width_percent: 78.0,
                height_percent: 78.0,
            })
        );

        let sized = make_command(&["--app=com.mitchellh.ghostty", "--width=65%", "--height=80"]);
        let view = CommandView::from_params(&sized).unwrap();
        assert_eq!(
            parse_toggle_params(&view),
            Ok(ScratchpadParams {
                app: "com.mitchellh.ghostty".to_owned(),
                width_percent: 65.0,
                height_percent: 80.0,
            })
        );

        for invalid in [
            &[][..],
            &["--app="],
            &["--app=   "],
            &["--app=Notes", "--width=0%"],
            &["--app=Notes", "--height=120%"],
            &["--app=Notes", "--width=abc"],
            &["--app=Notes", "--height="],
            &["--app=Notes", "--width"],
            &["--app=Notes", "--height"],
        ] {
            let params = make_command(invalid);
            let view = CommandView::from_params(&params).unwrap();
            assert!(
                parse_toggle_params(&view).is_err(),
                "expected error for args {invalid:?}"
            );
        }
    }

    #[test]
    fn pick_active_screen_prefers_active_then_main_then_first() {
        let s1 = make_screen(
            "LEFT",
            Rect::new(0.0, 0.0, 1000.0, 800.0),
            Rect::new(0.0, 0.0, 1000.0, 760.0),
            false,
            false,
        );
        let s2 = make_screen(
            "MAIN",
            Rect::new(1000.0, 0.0, 1000.0, 800.0),
            Rect::new(1000.0, 0.0, 1000.0, 760.0),
            true,
            false,
        );
        let s3 = make_screen(
            "ACTIVE",
            Rect::new(2000.0, 0.0, 1000.0, 800.0),
            Rect::new(2000.0, 0.0, 1000.0, 760.0),
            false,
            true,
        );

        assert_eq!(pick_active_screen(&[]), None);
        assert_eq!(
            pick_active_screen(&[s1.clone(), s2.clone(), s3]).map(|s| s.identity.as_str()),
            Some("ACTIVE")
        );
        assert_eq!(
            pick_active_screen(&[s1.clone(), s2]).map(|s| s.identity.as_str()),
            Some("MAIN")
        );
        assert_eq!(
            pick_active_screen(&[s1]).map(|s| s.identity.as_str()),
            Some("LEFT")
        );
    }

    #[test]
    fn centered_frame_computes_exact_rounded_rect_and_clamps_bounds() {
        let usable = Rect::new(100.0, 50.0, 1000.0, 800.0);
        assert_eq!(
            ScratchpadState::centered_frame(78.0, 78.0, &usable),
            Rect::new(210.0, 138.0, 780.0, 624.0)
        );
        assert_eq!(
            ScratchpadState::centered_frame(150.0, 0.0, &usable),
            Rect::new(100.0, 446.0, 1000.0, 8.0)
        );
    }

    #[test]
    fn matching_running_app_prefers_bundle_then_name_then_prefix_and_excludes_flash() {
        let apps = vec![
            make_app(1, Some("com.flash.app"), Some("Flash"), false),
            make_app(2, Some("com.apple.Notes"), Some("Notes"), false),
            make_app(3, Some("com.mitchellh.ghostty"), Some("Ghostty"), true),
            make_app(4, Some("com.example.notepad"), Some("Notepad"), false),
            make_app(5, Some("com.editor.app"), Some("Editor"), false),
        ];

        assert_eq!(
            ScratchpadState::matching_running_app("com.mitchellh.ghostty", &apps, Some(1))
                .map(|a| a.pid),
            Some(3)
        );
        assert_eq!(
            ScratchpadState::matching_running_app("com.editor.app", &apps, Some(1)).map(|a| a.pid),
            Some(5)
        );
        assert_eq!(
            ScratchpadState::matching_running_app("Notes.app", &apps, Some(1)).map(|a| a.pid),
            Some(2)
        );
        assert_eq!(
            ScratchpadState::matching_running_app("notes", &apps, Some(1)).map(|a| a.pid),
            Some(2)
        );
        assert_eq!(
            ScratchpadState::matching_running_app("ghos", &apps, Some(1)).map(|a| a.pid),
            Some(3)
        );
        assert_eq!(
            ScratchpadState::matching_running_app("note", &apps, Some(1)).map(|a| a.pid),
            Some(2)
        );
        assert_eq!(
            ScratchpadState::matching_running_app("Flash", &apps, Some(1)),
            None
        );
        assert_eq!(
            ScratchpadState::matching_running_app("com.flash.app", &apps, Some(1)),
            None
        );
        assert_eq!(
            ScratchpadState::matching_running_app("  ", &apps, Some(1)),
            None
        );
        assert_eq!(
            ScratchpadState::matching_running_app(".app", &apps, Some(1)),
            None
        );
    }

    #[test]
    fn decide_launches_shows_hides_and_restores_previous_app() {
        let mut state = ScratchpadState::new();
        let screen = make_screen(
            "MAIN",
            Rect::new(0.0, 0.0, 1000.0, 800.0),
            Rect::new(0.0, 0.0, 1000.0, 760.0),
            true,
            true,
        );
        let expected_frame = ScratchpadState::centered_frame(78.0, 78.0, &screen.usable_frame);
        let params = ScratchpadParams::new("Ghostty");

        let editor = make_app(10, Some("com.editor.app"), Some("Editor"), false);

        // 1. Not running -> launches & remembers Editor (pid 10).
        let first = state.decide(&params, Some(10), std::slice::from_ref(&editor), &screen, 1);
        assert_eq!(
            first,
            ScratchpadAction::LaunchAndShow {
                app_query: "Ghostty".to_owned(),
                frame: expected_frame.clone(),
                screen_identity: "MAIN".to_owned(),
            }
        );
        assert_eq!(state.previous_app_by_key().get("ghostty"), Some(&10));

        // 2. Now running & frontmost -> hides Ghostty and restores Editor.
        let ghostty_front = make_app(20, Some("com.mitchellh.ghostty"), Some("Ghostty"), false);
        let second = state.decide(
            &params,
            Some(20),
            &[editor.clone(), ghostty_front.clone()],
            &screen,
            1,
        );
        assert_eq!(
            second,
            ScratchpadAction::HideAndRestore {
                target_pid: 20,
                restore_pid: Some(10),
            }
        );
        assert!(!state.previous_app_by_key().contains_key("ghostty"));

        // 3. Running & hidden while Editor is frontmost -> unhides/shows and remembers Editor.
        let ghostty_hidden = make_app(20, Some("com.mitchellh.ghostty"), Some("Ghostty"), true);
        let third = state.decide(
            &params,
            Some(10),
            &[editor, ghostty_hidden.clone()],
            &screen,
            1,
        );
        assert_eq!(
            third,
            ScratchpadAction::ShowRunning {
                target_pid: 20,
                frame: expected_frame.clone(),
                screen_identity: "MAIN".to_owned(),
            }
        );
        assert_eq!(state.previous_app_by_key().get("ghostty"), Some(&10));

        // 4. Running & hidden even if macOS still reports it frontmost -> shows without clobbering saved prev pid.
        let still_hidden = state.decide(&params, Some(20), &[ghostty_hidden], &screen, 1);
        assert_eq!(
            still_hidden,
            ScratchpadAction::ShowRunning {
                target_pid: 20,
                frame: expected_frame,
                screen_identity: "MAIN".to_owned(),
            }
        );
        assert_eq!(state.previous_app_by_key().get("ghostty"), Some(&10));

        // 5. Hiding when previous app is no longer running yields restore_pid: None cleanly.
        let fourth = state.decide(&params, Some(20), &[ghostty_front], &screen, 1);
        assert_eq!(
            fourth,
            ScratchpadAction::HideAndRestore {
                target_pid: 20,
                restore_pid: None,
            }
        );
    }

    #[test]
    fn decide_ignores_flash_as_previous_app() {
        let mut state = ScratchpadState::new();
        let screen = make_screen(
            "MAIN",
            Rect::new(0.0, 0.0, 1000.0, 800.0),
            Rect::new(0.0, 0.0, 1000.0, 760.0),
            true,
            true,
        );
        let ghostty = make_app(20, Some("com.mitchellh.ghostty"), Some("Ghostty"), true);
        let params = ScratchpadParams::new("Ghostty");

        let action = state.decide(&params, Some(1), &[ghostty], &screen, 1);
        assert!(matches!(
            action,
            ScratchpadAction::ShowRunning { target_pid: 20, .. }
        ));
        assert!(state.previous_app_by_key().is_empty());
    }
}
