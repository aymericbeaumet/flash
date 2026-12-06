//! Formatting and reporting for `[startup] run` execution results.

use flash_plugin::process::StepResult;

/// Lines of a failed command's output included in the reply; the log keeps the whole tail.
pub const REPLY_OUTPUT_LINES: usize = 5;

/// Refusal text returned when a run is requested while another run is still in progress.
pub const ALREADY_RUNNING_REFUSAL: &str = "The startup commands are already running.";

/// Default cancellation reason when Flash quits during a startup run.
pub const STOP_REASON_QUIT: &str = "Flash quit";

/// Format an argv array as written: `killall Dock`, `flash caffeinate on --minutes=60`.
pub fn describe_command(argv: &[String]) -> String {
    argv.join(" ")
}

/// How one `[startup] run` command ended.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StartupOutcome {
    /// The command as written: `killall Dock`, `flash appearance toggle`.
    pub command: String,
    pub result: StepResult,
    /// The tail of what it wrote, stdout and stderr together.
    pub output: String,
    pub duration_ms: u64,
}

/// One run of `[startup] run`, or why it did not start.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StartupReport {
    pub outcomes: Vec<StartupOutcome>,
    pub timeout_seconds: u64,
    /// Why nothing ran: a run was still going.
    pub refusal: Option<String>,
}

impl StartupReport {
    pub fn empty(timeout_seconds: u64) -> Self {
        Self {
            outcomes: Vec::new(),
            timeout_seconds,
            refusal: None,
        }
    }

    pub fn refused(timeout_seconds: u64, refusal: impl Into<String>) -> Self {
        Self {
            outcomes: Vec::new(),
            timeout_seconds,
            refusal: Some(refusal.into()),
        }
    }

    pub fn failures(&self) -> impl Iterator<Item = &StartupOutcome> {
        self.outcomes
            .iter()
            .filter(|outcome| outcome.result != StepResult::Succeeded)
    }

    pub fn failed_count(&self) -> usize {
        self.failures().count()
    }

    pub fn succeeded(&self) -> bool {
        self.refusal.is_none()
            && self
                .outcomes
                .iter()
                .all(|outcome| outcome.result == StepResult::Succeeded)
    }

    /// One line: what ran and how many failed.
    pub fn summary(&self) -> String {
        if let Some(refusal) = &self.refusal {
            return refusal.clone();
        }
        let count = self.outcomes.len();
        if count == 0 {
            return "[startup] run has no commands.".to_owned();
        }
        let commands = if count == 1 {
            "1 startup command".to_owned()
        } else {
            format!("{count} startup commands")
        };
        let failed = self.failed_count();
        let all = if count == 1 { "it" } else { "all" };
        if failed == 0 {
            return format!("Ran {commands}; {all} succeeded.");
        }
        if failed == count {
            return format!("Ran {commands}; {all} failed.");
        }
        format!("Ran {commands}; {failed} failed.")
    }

    /// The summary, then each command in order: `ok` or `failed` and why,
    /// with the end of a failed command's output beneath it.
    pub fn text(&self) -> String {
        let mut lines = Vec::with_capacity(1 + self.outcomes.len());
        lines.push(self.summary());
        for outcome in &self.outcomes {
            let Some(failure) = outcome.result.failure(self.timeout_seconds) else {
                lines.push(format!("ok      {}", outcome.command));
                continue;
            };
            lines.push(format!("failed  {} ({failure})", outcome.command));
            if !outcome.output.is_empty() {
                let output_lines: Vec<&str> = outcome.output.split('\n').collect();
                let start = output_lines.len().saturating_sub(REPLY_OUTPUT_LINES);
                for line in &output_lines[start..] {
                    lines.push(format!("        {line}"));
                }
            }
        }
        lines.join("\n")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn outcome(command: &str, result: StepResult, output: &str) -> StartupOutcome {
        StartupOutcome {
            command: command.to_owned(),
            result,
            output: output.to_owned(),
            duration_ms: 1,
        }
    }

    #[test]
    fn empty_report_succeeds_with_no_commands_summary() {
        let report = StartupReport::empty(600);
        assert!(report.succeeded());
        assert_eq!(report.failed_count(), 0);
        assert_eq!(report.summary(), "[startup] run has no commands.");
        assert_eq!(report.text(), "[startup] run has no commands.");
    }

    #[test]
    fn refusal_report_fails_and_shows_refusal_only() {
        let report = StartupReport::refused(7, ALREADY_RUNNING_REFUSAL);
        assert!(!report.succeeded());
        assert_eq!(report.summary(), ALREADY_RUNNING_REFUSAL);
        assert_eq!(report.text(), ALREADY_RUNNING_REFUSAL);
    }

    #[test]
    fn single_command_succeeded_and_failed_wording() {
        let ok = StartupReport {
            outcomes: vec![outcome("true", StepResult::Succeeded, "")],
            timeout_seconds: 5,
            refusal: None,
        };
        assert!(ok.succeeded());
        assert_eq!(
            ok.text(),
            "Ran 1 startup command; it succeeded.\nok      true"
        );

        let timed_out = StartupReport {
            outcomes: vec![outcome("true", StepResult::TimedOut, "output of true")],
            timeout_seconds: 5,
            refusal: None,
        };
        assert!(!timed_out.succeeded());
        assert_eq!(timed_out.summary(), "Ran 1 startup command; it failed.");
        assert_eq!(
            timed_out.text(),
            "Ran 1 startup command; it failed.\nfailed  true (timed out after 5 s)\n        output of true"
        );
    }

    #[test]
    fn multiple_commands_all_succeeded_all_failed_and_partial_failed() {
        let all_ok = StartupReport {
            outcomes: vec![
                outcome("killall Dock", StepResult::Succeeded, ""),
                outcome("killall Finder", StepResult::Succeeded, ""),
            ],
            timeout_seconds: 10,
            refusal: None,
        };
        assert!(all_ok.succeeded());
        assert_eq!(
            all_ok.text(),
            "Ran 2 startup commands; all succeeded.\nok      killall Dock\nok      killall Finder"
        );

        let all_failed = StartupReport {
            outcomes: vec![
                outcome("a", StepResult::Killed(9), "killed"),
                outcome("b", StepResult::NotStarted("no executable".into()), ""),
                outcome("c", StepResult::Cancelled(STOP_REASON_QUIT.into()), ""),
            ],
            timeout_seconds: 10,
            refusal: None,
        };
        assert!(!all_failed.succeeded());
        assert_eq!(all_failed.failed_count(), 3);
        assert_eq!(all_failed.summary(), "Ran 3 startup commands; all failed.");
        assert_eq!(
            all_failed.text(),
            concat!(
                "Ran 3 startup commands; all failed.\n",
                "failed  a (was killed by signal 9)\n",
                "        killed\n",
                "failed  b (did not start: no executable)\n",
                "failed  c (was stopped: Flash quit)"
            )
        );

        // Matches StartupTests.testEveryCommandRunsInOrderOneAtATimeEvenAfterAFailure.
        let partial = StartupReport {
            outcomes: vec![
                outcome(
                    "defaults write com.apple.dock autohide -bool true",
                    StepResult::Succeeded,
                    "output of defaults",
                ),
                outcome("false", StepResult::Exited(1), "output of false"),
                outcome(
                    "flash caffeinate on --minutes=60",
                    StepResult::CommandFailed,
                    "output of flash caffeinate on --minutes=60",
                ),
                outcome("killall Dock", StepResult::Succeeded, ""),
            ],
            timeout_seconds: 7,
            refusal: None,
        };
        assert!(!partial.succeeded());
        assert_eq!(partial.failed_count(), 2);
        assert_eq!(
            partial.text(),
            concat!(
                "Ran 4 startup commands; 2 failed.\n",
                "ok      defaults write com.apple.dock autohide -bool true\n",
                "failed  false (exited 1)\n",
                "        output of false\n",
                "failed  flash caffeinate on --minutes=60 (failed)\n",
                "        output of flash caffeinate on --minutes=60\n",
                "ok      killall Dock"
            )
        );
    }

    #[test]
    fn failed_output_keeps_last_five_lines_and_preserves_internal_blank_lines() {
        let nine_lines = (1..=9)
            .map(|n| n.to_string())
            .collect::<Vec<_>>()
            .join("\n");
        let long = StartupReport {
            outcomes: vec![outcome("x", StepResult::Exited(2), &nine_lines)],
            timeout_seconds: 1,
            refusal: None,
        };
        assert_eq!(
            long.text(),
            "Ran 1 startup command; it failed.\nfailed  x (exited 2)\n        5\n        6\n        7\n        8\n        9"
        );

        let with_blank = StartupReport {
            outcomes: vec![outcome("x", StepResult::Exited(1), "first\n\nthird")],
            timeout_seconds: 1,
            refusal: None,
        };
        assert_eq!(
            with_blank.text(),
            "Ran 1 startup command; it failed.\nfailed  x (exited 1)\n        first\n        \n        third"
        );

        let empty_output = StartupReport {
            outcomes: vec![outcome("false", StepResult::Exited(1), "")],
            timeout_seconds: 1,
            refusal: None,
        };
        assert_eq!(
            empty_output.text(),
            "Ran 1 startup command; it failed.\nfailed  false (exited 1)"
        );
    }

    #[test]
    fn describe_command_joins_argv_with_spaces() {
        assert_eq!(
            describe_command(&["flash".into(), "caffeinate".into(), "on".into()]),
            "flash caffeinate on"
        );
        assert_eq!(describe_command(&[]), "");
    }
}
