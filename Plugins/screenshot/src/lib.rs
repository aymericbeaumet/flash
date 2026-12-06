//! Capture the screen, the focused window, or an interactive region straight to
//! the clipboard via Apple's `/usr/sbin/screencapture`. No pixel data ever
//! enters Flash.

use std::time::Duration;

use flash_plugin::{
    CallCtx, CommandOutput, CommandView, PerformOutcome, PerformParams, Plugin, run_command,
    shorten,
};

const SCREENCAPTURE: &str = "/usr/sbin/screencapture";
const MAX_DELAY_SECONDS: u8 = 60;
const BASE_TIMEOUT: Duration = Duration::from_secs(10);
const REGION_TIMEOUT: Duration = Duration::from_secs(120);
const DENIED: &str = "could not create image";
const DENIED_HINT: &str =
    "grant Flash Screen Recording in System Settings > Privacy & Security, then try again";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum CaptureMode {
    Screen,
    Window(i64),
    Region,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct CaptureOptions {
    delay: Option<u8>,
    cursor: bool,
    shadow: bool,
    sound: bool,
}

pub struct Screenshot;

pub fn plugin() -> Screenshot {
    Screenshot
}

#[flash_plugin::commands]
impl Screenshot {
    #[command("screenshot screen")]
    async fn capture_screen(&self, call: CallCtx, cmd: CommandView<'_>) -> PerformOutcome {
        let options = match parse_options(&cmd) {
            Ok(options) => options,
            Err(usage) => return PerformOutcome::fail(usage),
        };
        let timeout = timeout_for(CaptureMode::Screen, options);
        finish(run_command(&call, &argv(CaptureMode::Screen, options), timeout).await)
    }

    #[command("screenshot window")]
    async fn capture_window(&self, call: CallCtx, cmd: CommandView<'_>) -> PerformOutcome {
        let options = match parse_options(&cmd) {
            Ok(options) => options,
            Err(usage) => return PerformOutcome::fail(usage),
        };
        let Ok(focused) = call.host().focused().await else {
            return PerformOutcome::fail("no focused window to capture");
        };
        let Some(window_id) = focused.window_id.filter(|id| *id > 0) else {
            return PerformOutcome::fail("no focused window to capture");
        };
        let mode = CaptureMode::Window(i64::from(window_id));
        let timeout = timeout_for(mode, options);
        finish(run_command(&call, &argv(mode, options), timeout).await)
    }

    #[command("screenshot region")]
    async fn capture_region(&self, call: CallCtx, cmd: CommandView<'_>) -> PerformOutcome {
        let options = match parse_options(&cmd) {
            Ok(options) => options,
            Err(usage) => return PerformOutcome::fail(usage),
        };
        let timeout = timeout_for(CaptureMode::Region, options);
        finish(run_command(&call, &argv(CaptureMode::Region, options), timeout).await)
    }
}

impl Plugin for Screenshot {
    fn id(&self) -> &'static str {
        "screenshot"
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        self.perform_command(call, params).await
    }
}

fn parse_options(cmd: &CommandView<'_>) -> Result<CaptureOptions, String> {
    let delay = parse_delay(cmd)?;
    Ok(CaptureOptions {
        delay,
        cursor: cmd.flag("cursor"),
        shadow: cmd.flag("shadow"),
        sound: cmd.flag("sound"),
    })
}

fn parse_delay(cmd: &CommandView<'_>) -> Result<Option<u8>, String> {
    let raw = match cmd.value("delay") {
        Some(raw) => raw,
        None if cmd.flag("delay") => {
            return Err(format!("usage: {} [--delay=<0..60>]", cmd.name()));
        }
        None => return Ok(None),
    };
    if raw.is_empty() || !raw.bytes().all(|b| b.is_ascii_digit()) {
        return Err(format!(
            "invalid --delay={raw:?}: expected an integer between 0 and {MAX_DELAY_SECONDS}"
        ));
    }
    let seconds: u8 = raw
        .parse()
        .ok()
        .filter(|value| *value <= MAX_DELAY_SECONDS)
        .ok_or_else(|| {
            format!(
                "invalid --delay={raw:?}: expected an integer between 0 and {MAX_DELAY_SECONDS}"
            )
        })?;
    Ok(Some(seconds))
}

fn timeout_for(mode: CaptureMode, options: CaptureOptions) -> Duration {
    let base = match mode {
        CaptureMode::Region => REGION_TIMEOUT,
        CaptureMode::Screen | CaptureMode::Window(_) => BASE_TIMEOUT,
    };
    base + Duration::from_secs(u64::from(options.delay.unwrap_or(0)))
}

fn argv(mode: CaptureMode, options: CaptureOptions) -> Vec<String> {
    let mut argv = vec![SCREENCAPTURE.to_string()];
    if !options.sound {
        argv.push("-x".to_string());
    }
    argv.push("-c".to_string());
    if options.cursor {
        argv.push("-C".to_string());
    }
    if let Some(delay) = options.delay {
        argv.push(format!("-T{delay}"));
    }
    match mode {
        CaptureMode::Screen => {}
        CaptureMode::Window(window_id) => {
            if !options.shadow {
                argv.push("-o".to_string());
            }
            argv.push(format!("-l{window_id}"));
        }
        CaptureMode::Region => {
            argv.push("-i".to_string());
            argv.push("-s".to_string());
        }
    }
    argv
}

fn finish(output: CommandOutput) -> PerformOutcome {
    if output.ok {
        return PerformOutcome::ok();
    }
    let combined = format!("{}{}", output.stdout, output.stderr);
    let message = combined.trim();
    if message.is_empty() {
        return PerformOutcome::fail("screencapture failed");
    }
    if message.contains(DENIED) {
        return PerformOutcome::fail(format!("{}: {DENIED_HINT}", shorten(message)));
    }
    PerformOutcome::fail(shorten(message))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn view<'a>(subcommand: &'a str, args: &'a [String]) -> CommandView<'a> {
        CommandView {
            command: "screenshot",
            subcommand,
            args,
            context: None,
            count: None,
            confirmed: false,
            variant: None,
            target_pid: None,
        }
    }

    fn owned(args: &[&str]) -> Vec<String> {
        args.iter().map(ToString::to_string).collect()
    }

    #[test]
    fn screen_capture_takes_the_whole_display_to_the_clipboard() {
        let argv = argv(CaptureMode::Screen, CaptureOptions::default());
        assert_eq!(argv[0], SCREENCAPTURE);
        assert!(argv.contains(&"-c".to_string()), "must reach the clipboard");
        assert!(argv.contains(&"-x".to_string()), "must stay silent");
        assert!(!argv.iter().any(|arg| arg.starts_with("-l")));
        assert!(!argv.contains(&"-w".to_string()));
        assert!(!argv.contains(&"-i".to_string()));
        assert!(!argv.contains(&"-C".to_string()));
        assert!(!argv.iter().any(|arg| arg.starts_with("-T")));
    }

    #[test]
    fn window_capture_names_its_window_instead_of_asking_for_a_click() {
        let argv = argv(CaptureMode::Window(4321), CaptureOptions::default());
        assert!(argv.contains(&"-l4321".to_string()));
        assert!(argv.contains(&"-o".to_string()), "drop the window shadow");
        assert!(argv.contains(&"-c".to_string()));
        assert!(argv.contains(&"-x".to_string()));
        assert!(!argv.contains(&"-w".to_string()));
        assert!(!argv.contains(&"-i".to_string()));
    }

    #[test]
    fn region_capture_uses_interactive_selection_to_clipboard() {
        let argv = argv(CaptureMode::Region, CaptureOptions::default());
        assert_eq!(argv, vec![SCREENCAPTURE, "-x", "-c", "-i", "-s"]);
    }

    #[test]
    fn optional_flags_map_to_screencapture_arguments() {
        let options = CaptureOptions {
            delay: Some(5),
            cursor: true,
            shadow: true,
            sound: true,
        };
        let window = argv(CaptureMode::Window(99), options);
        assert_eq!(window, vec![SCREENCAPTURE, "-c", "-C", "-T5", "-l99"]);
        assert!(!window.contains(&"-x".to_string()), "--sound omits -x");
        assert!(!window.contains(&"-o".to_string()), "--shadow omits -o");

        let screen = argv(CaptureMode::Screen, options);
        assert_eq!(screen, vec![SCREENCAPTURE, "-c", "-C", "-T5"]);

        let region = argv(CaptureMode::Region, options);
        assert_eq!(region, vec![SCREENCAPTURE, "-c", "-C", "-T5", "-i", "-s"]);

        let zero_delay = argv(
            CaptureMode::Screen,
            CaptureOptions {
                delay: Some(0),
                ..CaptureOptions::default()
            },
        );
        assert_eq!(zero_delay, vec![SCREENCAPTURE, "-x", "-c", "-T0"]);
    }

    #[test]
    fn parses_valid_options_and_rejects_invalid_delay() {
        let args = owned(&["--delay=0", "--cursor", "--shadow", "--sound"]);
        assert_eq!(
            parse_options(&view("window", &args)).unwrap(),
            CaptureOptions {
                delay: Some(0),
                cursor: true,
                shadow: true,
                sound: true,
            }
        );

        let max = owned(&["--delay=60"]);
        assert_eq!(
            parse_options(&view("screen", &max)).unwrap().delay,
            Some(60)
        );

        for bad in [
            &["--delay=-1"][..],
            &["--delay=61"][..],
            &["--delay=999"][..],
            &["--delay=abc"][..],
            &["--delay=1.5"][..],
            &["--delay=+5"][..],
            &["--delay="][..],
            &["--delay"][..],
            &["--delay", "--cursor"][..],
        ] {
            let args = owned(bad);
            assert!(
                parse_options(&view("screen", &args)).is_err(),
                "expected rejection for {bad:?}"
            );
        }
    }

    #[test]
    fn timeout_accounts_for_delay_and_interactive_region() {
        assert_eq!(
            timeout_for(CaptureMode::Screen, CaptureOptions::default()),
            Duration::from_secs(10)
        );
        assert_eq!(
            timeout_for(
                CaptureMode::Window(1),
                CaptureOptions {
                    delay: Some(45),
                    ..CaptureOptions::default()
                }
            ),
            Duration::from_secs(55)
        );
        assert_eq!(
            timeout_for(
                CaptureMode::Region,
                CaptureOptions {
                    delay: Some(10),
                    ..CaptureOptions::default()
                }
            ),
            Duration::from_secs(130)
        );
    }

    #[test]
    fn capture_failures_surface_the_tools_own_reason() {
        assert!(
            finish(CommandOutput {
                ok: true,
                ..CommandOutput::default()
            })
            .is_ok()
        );

        let denied = finish(CommandOutput {
            stderr: "could not create image from display\n".to_string(),
            status: 1,
            ..CommandOutput::default()
        });
        let denied = denied.error_message().unwrap_or_default().to_string();
        assert!(
            denied.starts_with("could not create image from display"),
            "{denied}"
        );
        assert!(denied.contains("Screen Recording"), "{denied}");

        let other = finish(CommandOutput {
            stderr: "invalid window id\n".to_string(),
            status: 1,
            ..CommandOutput::default()
        });
        assert_eq!(other.error_message(), Some("invalid window id"));

        let silent = finish(CommandOutput {
            status: 1,
            ..CommandOutput::default()
        });
        assert_eq!(silent.error_message(), Some("screencapture failed"));
    }
}
