//! Standalone zero-unsafe Flash plugin running `[startup] run` once at launch
//! and on demand via `flash startup run` (`startup.v1`).

pub mod config;
pub mod report;

use std::collections::BTreeMap;
use std::time::{Duration, Instant};

use flash_plugin::process::{StepOptions, StepResult, run_step};
use flash_plugin::{
    BinaryValue, CallCtx, CommandView, Context, LogLevel, PerformOutcome, PerformParams, Plugin,
    ServiceCallParams, ServiceCallReply, constants,
};
use serde::{Deserialize, Serialize};
use tokio::sync::{Mutex, watch};

pub use config::{ConfigPatch, DEFAULT_TIMEOUT_SECS, StartupConfig};
pub use report::{
    ALREADY_RUNNING_REFUSAL, REPLY_OUTPUT_LINES, STOP_REASON_QUIT, StartupOutcome, StartupReport,
    describe_command,
};

pub const PLUGIN_ID: &str = "startup";
pub const SERVICE_INTERFACE: &str = "startup.v1";
pub const SERVICE_INTERFACE_QUALIFIED: &str = "startup/startup.v1";

/// Backstop grace period beyond `timeout_s` bounding a host `flash` command
/// that never answers (`MonitorRunner.unansweredStepGraceSeconds`).
pub const DEFAULT_UNANSWERED_GRACE: Duration = Duration::from_secs(10);

#[derive(Debug, Default)]
struct State {
    initialized: bool,
    config: StartupConfig,
    launched: bool,
    running: bool,
    stopped: bool,
    stop_reason: Option<String>,
    active_cancel: Option<watch::Sender<Option<String>>>,
}

/// Ensures `running` and `active_cancel` are cleared even if an in-flight run
/// future is dropped or cancelled mid-step.
struct RunGuard<'a> {
    state: &'a Mutex<State>,
    active: bool,
}

impl<'a> RunGuard<'a> {
    fn new(state: &'a Mutex<State>) -> Self {
        Self {
            state,
            active: true,
        }
    }

    fn disarm(&mut self) {
        self.active = false;
    }
}

impl Drop for RunGuard<'_> {
    fn drop(&mut self) {
        if self.active
            && let Ok(mut guard) = self.state.try_lock()
        {
            guard.running = false;
            guard.active_cancel = None;
        }
    }
}

#[derive(Debug, Default, Deserialize)]
struct StopRequest {
    #[serde(default)]
    reason: Option<String>,
}

#[derive(Debug, Serialize)]
struct OkResponse {
    ok: bool,
}

#[derive(Debug, Serialize)]
struct RunAtLaunchResponse {
    ok: bool,
    started: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    skipped: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    text: Option<String>,
}

enum LaunchAttempt {
    AlreadyLaunched,
    AlreadyRunning {
        timeout_s: u64,
    },
    Empty {
        timeout_s: u64,
    },
    Start {
        config: StartupConfig,
        cancel_rx: watch::Receiver<Option<String>>,
    },
}

enum CommandAttempt {
    AlreadyRunning {
        timeout_s: u64,
    },
    Empty {
        timeout_s: u64,
    },
    Start {
        config: StartupConfig,
        cancel_rx: watch::Receiver<Option<String>>,
    },
}

/// Standalone `startup` plugin executing `[startup] run` commands in order.
pub struct StartupPlugin {
    state: Mutex<State>,
    unanswered_grace: Duration,
}

impl Default for StartupPlugin {
    fn default() -> Self {
        Self::new()
    }
}

pub fn plugin() -> StartupPlugin {
    StartupPlugin::default()
}

impl StartupPlugin {
    pub fn new() -> Self {
        Self::with_unanswered_grace(DEFAULT_UNANSWERED_GRACE)
    }

    pub fn with_unanswered_grace(unanswered_grace: Duration) -> Self {
        Self {
            state: Mutex::new(State::default()),
            unanswered_grace,
        }
    }

    async fn ensure_initialized(&self, ctx: &Context) {
        let mut state = self.state.lock().await;
        if !state.initialized {
            state.initialized = true;
            state.config.apply_binary_map(&ctx.config_all());
        }
    }

    async fn stop_active(&self, reason: String) {
        let mut state = self.state.lock().await;
        state.stopped = true;
        state.stop_reason = Some(reason.clone());
        if let Some(tx) = &state.active_cancel {
            let _ = tx.send(Some(reason));
        }
    }

    async fn finish_run(&self, guard: &mut RunGuard<'_>) {
        {
            let mut state = self.state.lock().await;
            state.running = false;
            state.active_cancel = None;
        }
        guard.disarm();
    }

    async fn run_command_now(&self, ctx: &Context) -> StartupReport {
        let attempt = {
            let mut state = self.state.lock().await;
            if !state.initialized {
                state.initialized = true;
                state.config.apply_binary_map(&ctx.config_all());
            }
            if state.running {
                CommandAttempt::AlreadyRunning {
                    timeout_s: state.config.timeout_s,
                }
            } else if state.config.run.is_empty() {
                CommandAttempt::Empty {
                    timeout_s: state.config.timeout_s,
                }
            } else {
                let config = state.config.clone();
                let cancel_rx = start_run_locked(&mut state);
                CommandAttempt::Start { config, cancel_rx }
            }
        };

        match attempt {
            CommandAttempt::AlreadyRunning { timeout_s } => {
                ctx.log_fields(
                    LogLevel::Info,
                    "[startup] skipped",
                    BTreeMap::from([
                        ("trigger".to_owned(), "command".to_owned()),
                        ("reason".to_owned(), "running".to_owned()),
                    ]),
                );
                StartupReport::refused(timeout_s, ALREADY_RUNNING_REFUSAL)
            }
            CommandAttempt::Empty { timeout_s } => {
                ctx.log_fields(
                    LogLevel::Debug,
                    "[startup] run",
                    BTreeMap::from([
                        ("trigger".to_owned(), "command".to_owned()),
                        ("commands".to_owned(), "0".to_owned()),
                    ]),
                );
                StartupReport::empty(timeout_s)
            }
            CommandAttempt::Start { config, cancel_rx } => {
                let mut guard = RunGuard::new(&self.state);
                let report = self
                    .execute_sequence(ctx, "command", config, cancel_rx)
                    .await;
                self.finish_run(&mut guard).await;
                report
            }
        }
    }

    async fn run_at_launch(
        &self,
        ctx: &Context,
        patch: Option<ConfigPatch>,
    ) -> RunAtLaunchResponse {
        let attempt = {
            let mut state = self.state.lock().await;
            if !state.initialized {
                state.initialized = true;
                state.config.apply_binary_map(&ctx.config_all());
            }
            if state.launched {
                LaunchAttempt::AlreadyLaunched
            } else {
                if let Some(patch) = patch {
                    state.config.apply_patch(patch);
                }
                state.launched = true;
                if state.running {
                    LaunchAttempt::AlreadyRunning {
                        timeout_s: state.config.timeout_s,
                    }
                } else if state.config.run.is_empty() {
                    LaunchAttempt::Empty {
                        timeout_s: state.config.timeout_s,
                    }
                } else {
                    let config = state.config.clone();
                    let cancel_rx = start_run_locked(&mut state);
                    LaunchAttempt::Start { config, cancel_rx }
                }
            }
        };

        match attempt {
            LaunchAttempt::AlreadyLaunched => {
                ctx.log_fields(
                    LogLevel::Debug,
                    "[startup] skipped",
                    BTreeMap::from([
                        ("trigger".to_owned(), "launch".to_owned()),
                        ("reason".to_owned(), "already_launched".to_owned()),
                    ]),
                );
                RunAtLaunchResponse {
                    ok: true,
                    started: false,
                    skipped: Some("already_launched"),
                    text: None,
                }
            }
            LaunchAttempt::AlreadyRunning { timeout_s } => {
                ctx.log_fields(
                    LogLevel::Info,
                    "[startup] skipped",
                    BTreeMap::from([
                        ("trigger".to_owned(), "launch".to_owned()),
                        ("reason".to_owned(), "running".to_owned()),
                    ]),
                );
                let report = StartupReport::refused(timeout_s, ALREADY_RUNNING_REFUSAL);
                RunAtLaunchResponse {
                    ok: false,
                    started: false,
                    skipped: Some("running"),
                    text: Some(report.text()),
                }
            }
            LaunchAttempt::Empty { timeout_s } => {
                ctx.log_fields(
                    LogLevel::Debug,
                    "[startup] run",
                    BTreeMap::from([
                        ("trigger".to_owned(), "launch".to_owned()),
                        ("commands".to_owned(), "0".to_owned()),
                    ]),
                );
                let report = StartupReport::empty(timeout_s);
                RunAtLaunchResponse {
                    ok: report.succeeded(),
                    started: true,
                    skipped: None,
                    text: Some(report.text()),
                }
            }
            LaunchAttempt::Start { config, cancel_rx } => {
                let mut guard = RunGuard::new(&self.state);
                let report = self
                    .execute_sequence(ctx, "launch", config, cancel_rx)
                    .await;
                self.finish_run(&mut guard).await;
                RunAtLaunchResponse {
                    ok: report.succeeded(),
                    started: true,
                    skipped: None,
                    text: Some(report.text()),
                }
            }
        }
    }

    async fn execute_sequence(
        &self,
        ctx: &Context,
        trigger: &str,
        config: StartupConfig,
        mut cancel_rx: watch::Receiver<Option<String>>,
    ) -> StartupReport {
        let count = config.run.len();
        let timeout_s = config.timeout_s;
        let timeout = Duration::from_secs(timeout_s);
        let run_started = Instant::now();

        ctx.log_fields(
            LogLevel::Info,
            "[startup] run",
            BTreeMap::from([
                ("trigger".to_owned(), trigger.to_owned()),
                ("commands".to_owned(), count.to_string()),
                ("timeout_s".to_owned(), timeout_s.to_string()),
            ]),
        );

        let mut outcomes = Vec::with_capacity(count);
        for (index, argv) in config.run.iter().enumerate() {
            if let Some(reason) = cancel_rx.borrow().clone() {
                for remaining in &config.run[index..] {
                    outcomes.push(StartupOutcome {
                        command: describe_command(remaining),
                        result: StepResult::Cancelled(reason.clone()),
                        output: String::new(),
                        duration_ms: 0,
                    });
                }
                ctx.log_fields(
                    LogLevel::Info,
                    "[startup] run_stopped",
                    BTreeMap::from([
                        ("step".to_owned(), format!("{}/{count}", index + 1)),
                        ("reason".to_owned(), "quit".to_owned()),
                    ]),
                );
                break;
            }

            let command_text = describe_command(argv);
            let step_label = format!("{}/{count}", index + 1);
            ctx.log_fields(
                LogLevel::Info,
                "[startup] step",
                BTreeMap::from([
                    ("step".to_owned(), step_label.clone()),
                    ("command".to_owned(), command_text.clone()),
                ]),
            );

            let step_started = Instant::now();
            let (result, output) = self
                .execute_step(ctx, argv, &config.login_env, timeout, &mut cancel_rx)
                .await;
            let duration_ms = u64::try_from(step_started.elapsed().as_millis()).unwrap_or(u64::MAX);

            if let Some(failure) = result.failure(timeout_s) {
                ctx.log_fields(
                    LogLevel::Warn,
                    "[startup] step_failed",
                    BTreeMap::from([
                        ("step".to_owned(), step_label),
                        ("command".to_owned(), command_text.clone()),
                        ("reason".to_owned(), failure),
                        ("duration_ms".to_owned(), duration_ms.to_string()),
                        ("output".to_owned(), output.clone()),
                    ]),
                );
            } else {
                ctx.log_fields(
                    LogLevel::Info,
                    "[startup] step_done",
                    BTreeMap::from([
                        ("step".to_owned(), step_label),
                        ("duration_ms".to_owned(), duration_ms.to_string()),
                    ]),
                );
            }

            outcomes.push(StartupOutcome {
                command: command_text,
                result,
                output,
                duration_ms,
            });
        }

        let report = StartupReport {
            outcomes,
            timeout_seconds: timeout_s,
            refusal: None,
        };
        let total_duration_ms =
            u64::try_from(run_started.elapsed().as_millis()).unwrap_or(u64::MAX);
        ctx.log_fields(
            LogLevel::Info,
            "[startup] run_done",
            BTreeMap::from([
                ("commands".to_owned(), count.to_string()),
                ("failed".to_owned(), report.failed_count().to_string()),
                ("duration_ms".to_owned(), total_duration_ms.to_string()),
            ]),
        );
        report
    }

    async fn execute_step(
        &self,
        ctx: &Context,
        argv: &[String],
        login_env: &BTreeMap<String, String>,
        timeout: Duration,
        cancel_rx: &mut watch::Receiver<Option<String>>,
    ) -> (StepResult, String) {
        if argv.first().map(String::as_str) == Some("flash") {
            execute_flash_command(
                ctx,
                argv.to_vec(),
                timeout,
                self.unanswered_grace,
                cancel_rx,
            )
            .await
        } else {
            let options = StepOptions {
                timeout,
                ..StepOptions::default()
            };
            run_step(argv, login_env, options, Some(cancel_rx.clone())).await
        }
    }
}

impl Plugin for StartupPlugin {
    fn id(&self) -> &'static str {
        PLUGIN_ID
    }

    async fn on_start(&self, ctx: Context) {
        self.ensure_initialized(&ctx).await;
    }

    async fn on_config(&self, _ctx: Context, config: BTreeMap<String, BinaryValue>) {
        let mut state = self.state.lock().await;
        state.initialized = true;
        state.config.apply_binary_map(&config);
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        let Some(cmd) = CommandView::from_params(&params) else {
            return PerformOutcome::unhandled();
        };
        if (cmd.command, cmd.subcommand) != ("startup", "run") {
            return PerformOutcome::unhandled();
        }
        if !cmd.args.is_empty() {
            return PerformOutcome::fail("startup run takes no arguments");
        }
        let report = self.run_command_now(&call).await;
        if report.succeeded() {
            PerformOutcome::ok().message(report.text())
        } else {
            PerformOutcome::fail(report.text())
        }
    }

    async fn on_service_call(
        &self,
        call: CallCtx,
        params: ServiceCallParams,
    ) -> Option<Result<ServiceCallReply, String>> {
        if !is_startup_service(&params.service) {
            return None;
        }
        match params.method.as_str() {
            "configure" => {
                let patch: ConfigPatch = if params.payload.is_empty() {
                    ConfigPatch::default()
                } else {
                    match serde_json::from_slice(&params.payload) {
                        Ok(patch) => patch,
                        Err(err) => {
                            return Some(Err(format!("invalid configure request: {err}")));
                        }
                    }
                };
                let mut state = self.state.lock().await;
                if !state.initialized {
                    state.initialized = true;
                    state.config.apply_binary_map(&call.config_all());
                }
                state.config.apply_patch(patch);
                drop(state);
                Some(encode_json(&OkResponse { ok: true }))
            }
            "run_at_launch" => {
                let patch: Option<ConfigPatch> = if params.payload.is_empty() {
                    None
                } else {
                    match serde_json::from_slice(&params.payload) {
                        Ok(patch) => Some(patch),
                        Err(err) => {
                            return Some(Err(format!("invalid run_at_launch request: {err}")));
                        }
                    }
                };
                let response = self.run_at_launch(&call, patch).await;
                Some(encode_json(&response))
            }
            "stop" => {
                let req: StopRequest = if params.payload.is_empty() {
                    StopRequest::default()
                } else {
                    match serde_json::from_slice(&params.payload) {
                        Ok(req) => req,
                        Err(err) => {
                            return Some(Err(format!("invalid stop request: {err}")));
                        }
                    }
                };
                let reason = req
                    .reason
                    .filter(|r| !r.is_empty())
                    .unwrap_or_else(|| STOP_REASON_QUIT.to_owned());
                self.stop_active(reason).await;
                Some(encode_json(&OkResponse { ok: true }))
            }
            other => Some(Err(format!("unknown startup.v1 method: {other}"))),
        }
    }

    async fn on_shutdown(&self, _ctx: Context) {
        self.stop_active(STOP_REASON_QUIT.to_owned()).await;
    }
}

fn is_startup_service(service: &str) -> bool {
    service == SERVICE_INTERFACE || service == SERVICE_INTERFACE_QUALIFIED
}

fn start_run_locked(state: &mut State) -> watch::Receiver<Option<String>> {
    let initial = if state.stopped {
        Some(
            state
                .stop_reason
                .clone()
                .unwrap_or_else(|| STOP_REASON_QUIT.to_owned()),
        )
    } else {
        None
    };
    let (cancel_tx, cancel_rx) = watch::channel(initial);
    state.running = true;
    state.active_cancel = Some(cancel_tx);
    cancel_rx
}

async fn execute_flash_command(
    ctx: &Context,
    argv: Vec<String>,
    timeout: Duration,
    unanswered_grace: Duration,
    cancel_rx: &mut watch::Receiver<Option<String>>,
) -> (StepResult, String) {
    if let Some(reason) = cancel_rx.borrow().clone() {
        return (StepResult::Cancelled(reason), String::new());
    }
    let outer_timeout = timeout.saturating_add(unanswered_grace);
    let host = ctx.host();
    let host_call = host.command(argv, timeout);
    tokio::select! {
        biased;
        reason = wait_for_cancel(cancel_rx) => {
            (StepResult::Cancelled(reason), String::new())
        }
        res = tokio::time::timeout(outer_timeout, host_call) => match res {
            Ok(Ok(reply)) if reply.ok => (StepResult::Succeeded, String::new()),
            Ok(Ok(_)) => (StepResult::CommandFailed, String::new()),
            Ok(Err(err)) if err.0 == constants::errors::HOST_CALL_TIMEOUT => {
                (StepResult::TimedOut, String::new())
            }
            Ok(Err(_)) => (StepResult::CommandFailed, String::new()),
            Err(_) => (StepResult::TimedOut, String::new()),
        }
    }
}

async fn wait_for_cancel(cancel_rx: &mut watch::Receiver<Option<String>>) -> String {
    loop {
        if let Some(reason) = cancel_rx.borrow().clone() {
            return reason;
        }
        if cancel_rx.changed().await.is_err() {
            std::future::pending::<()>().await;
        }
    }
}

fn encode_json<T: Serialize>(value: &T) -> Result<ServiceCallReply, String> {
    serde_json::to_vec(value)
        .map(|payload| ServiceCallReply { payload })
        .map_err(|err| format!("encode_failed: {err}"))
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use flash_plugin::testing::TestHarness;
    use flash_plugin::{
        BinaryDecode, Frame, HostCommandParams, HostCommandReply, MethodTag, ServiceCallContext,
    };
    use serde_json::{Value, json};

    use super::*;

    fn service_params(service: &str, method: &str, payload: Vec<u8>) -> ServiceCallParams {
        ServiceCallParams {
            service: service.to_owned(),
            method: method.to_owned(),
            payload,
            context: ServiceCallContext {
                origin: "host".to_owned(),
                call_chain: Vec::new(),
                depth: 0,
                deadline_ns: 0,
                confirmed_token: None,
                taint: Vec::new(),
            },
        }
    }

    fn startup_run_params(args: Vec<String>) -> PerformParams {
        PerformParams::Command {
            command: "startup".to_owned(),
            subcommand: "run".to_owned(),
            args,
            context: None,
            count: None,
            confirmed: None,
            variant: None,
            target_pid: None,
        }
    }

    fn decode_reply_json(reply: Option<Result<ServiceCallReply, String>>) -> Value {
        let reply = reply
            .expect("handled service call")
            .expect("ok service reply");
        serde_json::from_slice(&reply.payload).expect("valid json payload")
    }

    #[tokio::test]
    async fn sequential_execution_continues_past_failures_and_routes_flash_vs_executables() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        let plugin = Arc::new(StartupPlugin::default());

        let configure_payload = serde_json::to_vec(&json!({
            "run": [
                ["/bin/sh", "-c", "echo line one; echo line two; exit 3"],
                ["flash", "caffeinate", "on", "--minutes=60"],
                ["/nonexistent/flash-startup-test"],
                ["flash", "appearance", "toggle"],
                ["/bin/sh", "-c", "test \"$STARTUP_TEST_ENV\" = inherited-ok"],
            ],
            "timeout_s": 5,
            "login_env": {
                "PATH": "/usr/bin:/bin",
                "STARTUP_TEST_ENV": "inherited-ok"
            }
        }))
        .expect("encode configure");

        let cfg_reply = decode_reply_json(
            plugin
                .on_service_call(
                    harness.call_ctx(),
                    service_params(SERVICE_INTERFACE, "configure", configure_payload),
                )
                .await,
        );
        assert_eq!(cfg_reply, json!({"ok": true}));

        let run_plugin = Arc::clone(&plugin);
        let run_call = harness.call_ctx();
        let run_task = tokio::spawn(async move {
            run_plugin
                .perform(run_call, startup_run_params(vec![]))
                .await
        });

        // First flash command fails.
        let (id1, method1, raw1) = harness
            .next_host_call()
            .await
            .expect("first host.command call");
        assert_eq!(method1, MethodTag::HostCommand);
        let params1 = HostCommandParams::decode_binary(&raw1).expect("decode HostCommandParams");
        assert_eq!(
            params1.argv,
            vec!["flash", "caffeinate", "on", "--minutes=60"]
        );
        harness.reply_host_ok(
            id1,
            &HostCommandReply {
                ok: false,
                outcome: "failed".to_owned(),
            },
        );

        // Second flash command succeeds after nonexistent executable step.
        let (id2, method2, raw2) = harness
            .next_host_call()
            .await
            .expect("second host.command call");
        assert_eq!(method2, MethodTag::HostCommand);
        let params2 = HostCommandParams::decode_binary(&raw2).expect("decode HostCommandParams");
        assert_eq!(params2.argv, vec!["flash", "appearance", "toggle"]);
        harness.reply_host_ok(
            id2,
            &HostCommandReply {
                ok: true,
                outcome: "performed".to_owned(),
            },
        );

        let outcome = run_task.await.expect("run task finished");
        let text = outcome
            .error_message()
            .expect("overall run failed because 3 steps failed");
        assert_eq!(
            text,
            concat!(
                "Ran 5 startup commands; 3 failed.\n",
                "failed  /bin/sh -c echo line one; echo line two; exit 3 (exited 3)\n",
                "        line one\n",
                "        line two\n",
                "failed  flash caffeinate on --minutes=60 (failed)\n",
                "failed  /nonexistent/flash-startup-test (did not start: no executable)\n",
                "ok      flash appearance toggle\n",
                "ok      /bin/sh -c test \"$STARTUP_TEST_ENV\" = inherited-ok"
            )
        );
    }

    #[tokio::test]
    async fn executable_step_captures_both_stdout_and_stderr() {
        let harness = TestHarness::new(PLUGIN_ID);
        let plugin = StartupPlugin::default();

        let configure_payload = serde_json::to_vec(&json!({
            "run": [["/bin/sh", "-c", "echo from-stdout; echo from-stderr >&2; exit 2"]],
            "timeout_s": 5
        }))
        .expect("encode configure");
        let _ = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(SERVICE_INTERFACE, "configure", configure_payload),
            )
            .await;

        let outcome = plugin
            .perform(harness.call_ctx(), startup_run_params(vec![]))
            .await;
        let text = outcome.error_message().expect("step exited 2");
        assert!(
            text.starts_with("Ran 1 startup command; it failed.\n"),
            "{text}"
        );
        assert!(text.contains("(exited 2)"), "{text}");
        assert!(text.contains("        from-stdout"), "{text}");
        assert!(text.contains("        from-stderr"), "{text}");
    }

    #[tokio::test]
    async fn run_at_launch_runs_exactly_once_while_startup_run_runs_again() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        let plugin = Arc::new(StartupPlugin::default());

        let payload = serde_json::to_vec(&json!({
            "run": [["flash", "caffeinate", "on"]],
            "timeout_s": 5,
            "login_env": {}
        }))
        .expect("encode payload");

        let p1 = Arc::clone(&plugin);
        let call1 = harness.call_ctx();
        let payload1 = payload.clone();
        let launch1 = tokio::spawn(async move {
            p1.on_service_call(
                call1,
                service_params(SERVICE_INTERFACE, "run_at_launch", payload1),
            )
            .await
        });

        let (id, method, _) = harness.next_host_call().await.expect("launch host.command");
        assert_eq!(method, MethodTag::HostCommand);

        // Concurrent second run_at_launch is skipped immediately.
        let launch2 = decode_reply_json(
            plugin
                .on_service_call(
                    harness.call_ctx(),
                    service_params(SERVICE_INTERFACE, "run_at_launch", payload.clone()),
                )
                .await,
        );
        assert_eq!(
            launch2,
            json!({"ok": true, "started": false, "skipped": "already_launched"})
        );

        harness.reply_host_ok(
            id,
            &HostCommandReply {
                ok: true,
                outcome: "performed".to_owned(),
            },
        );
        let first_reply = decode_reply_json(launch1.await.expect("launch1 joined"));
        assert_eq!(
            first_reply,
            json!({
                "ok": true,
                "started": true,
                "text": "Ran 1 startup command; it succeeded.\nok      flash caffeinate on"
            })
        );

        // Subsequent run_at_launch after completion is also skipped.
        let launch3 = decode_reply_json(
            plugin
                .on_service_call(
                    harness.call_ctx(),
                    service_params(SERVICE_INTERFACE, "run_at_launch", payload),
                )
                .await,
        );
        assert_eq!(
            launch3,
            json!({"ok": true, "started": false, "skipped": "already_launched"})
        );

        // Explicit `startup run` still runs again.
        let p2 = Arc::clone(&plugin);
        let call2 = harness.call_ctx();
        let explicit =
            tokio::spawn(async move { p2.perform(call2, startup_run_params(vec![])).await });
        let (id2, method2, _) = harness
            .next_host_call()
            .await
            .expect("explicit host.command");
        assert_eq!(method2, MethodTag::HostCommand);
        harness.reply_host_ok(
            id2,
            &HostCommandReply {
                ok: true,
                outcome: "performed".to_owned(),
            },
        );
        let outcome = explicit.await.expect("explicit run joined");
        assert_eq!(
            outcome.message_str(),
            Some("Ran 1 startup command; it succeeded.\nok      flash caffeinate on")
        );
    }

    #[tokio::test]
    async fn overlapping_startup_run_is_refused_until_first_finishes() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        let plugin = Arc::new(StartupPlugin::default());

        let configure = serde_json::to_vec(&json!({
            "run": [["flash", "caffeinate", "on"]],
            "timeout_s": 5
        }))
        .expect("encode configure");
        let _ = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(SERVICE_INTERFACE, "configure", configure),
            )
            .await;

        let p1 = Arc::clone(&plugin);
        let call1 = harness.call_ctx();
        let first =
            tokio::spawn(async move { p1.perform(call1, startup_run_params(vec![])).await });

        let (id1, _, _) = harness.next_host_call().await.expect("first host.command");

        let overlap = plugin
            .perform(harness.call_ctx(), startup_run_params(vec![]))
            .await;
        assert_eq!(
            overlap,
            PerformOutcome::Error(ALREADY_RUNNING_REFUSAL.to_owned())
        );

        harness.reply_host_ok(
            id1,
            &HostCommandReply {
                ok: true,
                outcome: "performed".to_owned(),
            },
        );
        let first_outcome = first.await.expect("first finished");
        assert!(first_outcome.is_ok());

        // Once finished, another run is accepted.
        let p2 = Arc::clone(&plugin);
        let call2 = harness.call_ctx();
        let third =
            tokio::spawn(async move { p2.perform(call2, startup_run_params(vec![])).await });
        let (id2, _, _) = harness.next_host_call().await.expect("second host.command");
        harness.reply_host_ok(
            id2,
            &HostCommandReply {
                ok: true,
                outcome: "performed".to_owned(),
            },
        );
        assert!(third.await.expect("third finished").is_ok());
    }

    #[tokio::test]
    async fn stop_cancels_active_and_remaining_steps_with_flash_quit() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        let plugin = Arc::new(StartupPlugin::default());

        let configure = serde_json::to_vec(&json!({
            "run": [
                ["flash", "caffeinate", "on"],
                ["flash", "appearance", "toggle"],
                ["/usr/bin/true"]
            ],
            "timeout_s": 10
        }))
        .expect("encode configure");
        let _ = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(SERVICE_INTERFACE, "configure", configure),
            )
            .await;

        let p1 = Arc::clone(&plugin);
        let call1 = harness.call_ctx();
        let run_task =
            tokio::spawn(async move { p1.perform(call1, startup_run_params(vec![])).await });

        // Wait until step 1 is actively in flight.
        let (_id1, method1, _) = harness.next_host_call().await.expect("step 1 host.command");
        assert_eq!(method1, MethodTag::HostCommand);

        let stop_reply = decode_reply_json(
            plugin
                .on_service_call(
                    harness.call_ctx(),
                    service_params(SERVICE_INTERFACE, "stop", b"{}".to_vec()),
                )
                .await,
        );
        assert_eq!(stop_reply, json!({"ok": true}));

        let outcome = run_task.await.expect("stopped run finished");
        assert_eq!(
            outcome.error_message(),
            Some(concat!(
                "Ran 3 startup commands; all failed.\n",
                "failed  flash caffeinate on (was stopped: Flash quit)\n",
                "failed  flash appearance toggle (was stopped: Flash quit)\n",
                "failed  /usr/bin/true (was stopped: Flash quit)"
            ))
        );
    }

    #[tokio::test]
    async fn shutdown_cancels_running_executable_and_skips_remaining_steps() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        let plugin = Arc::new(StartupPlugin::default());

        let configure = serde_json::to_vec(&json!({
            "run": [
                ["flash", "caffeinate", "on"],
                ["/bin/sleep", "30"],
                ["/usr/bin/true"]
            ],
            "timeout_s": 30
        }))
        .expect("encode configure");
        let _ = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(SERVICE_INTERFACE, "configure", configure),
            )
            .await;

        let p1 = Arc::clone(&plugin);
        let call1 = harness.call_ctx();
        let run_task =
            tokio::spawn(async move { p1.perform(call1, startup_run_params(vec![])).await });

        let (id1, _, _) = harness.next_host_call().await.expect("step 1 host.command");
        harness.reply_host_ok(
            id1,
            &HostCommandReply {
                ok: true,
                outcome: "performed".to_owned(),
            },
        );

        // Wait deterministically until step 1 completed and step 2 (`/bin/sleep 30`) started.
        loop {
            let frame = harness
                .next_frame()
                .await
                .expect("expected step 2 log frame before shutdown");
            if let Frame::Log { msg, fields, .. } = frame
                && msg == "[startup] step"
                && fields.get("step").map(String::as_str) == Some("2/3")
            {
                break;
            }
        }
        plugin.on_shutdown(harness.context()).await;

        let outcome = tokio::time::timeout(Duration::from_secs(10), run_task)
            .await
            .expect("shutdown stopped /bin/sleep promptly")
            .expect("run task joined");
        assert_eq!(
            outcome.error_message(),
            Some(concat!(
                "Ran 3 startup commands; 2 failed.\n",
                "ok      flash caffeinate on\n",
                "failed  /bin/sleep 30 (was stopped: Flash quit)\n",
                "failed  /usr/bin/true (was stopped: Flash quit)"
            ))
        );
    }

    #[tokio::test]
    async fn unanswered_flash_command_times_out_and_next_step_runs() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        let plugin = Arc::new(StartupPlugin::with_unanswered_grace(Duration::from_millis(
            50,
        )));

        let configure = serde_json::to_vec(&json!({
            "run": [
                ["flash", "caffeinate", "on"],
                ["/usr/bin/true"]
            ],
            "timeout_s": 1
        }))
        .expect("encode configure");
        let _ = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(SERVICE_INTERFACE, "configure", configure),
            )
            .await;

        let p1 = Arc::clone(&plugin);
        let call1 = harness.call_ctx();
        let run_task =
            tokio::spawn(async move { p1.perform(call1, startup_run_params(vec![])).await });

        // Observe the host.command request and deliberately never answer it.
        let (_id, method, _) = harness.next_host_call().await.expect("host.command");
        assert_eq!(method, MethodTag::HostCommand);

        let outcome = run_task.await.expect("run finished after timeout");
        assert_eq!(
            outcome.error_message(),
            Some(concat!(
                "Ran 2 startup commands; 1 failed.\n",
                "failed  flash caffeinate on (timed out after 1 s)\n",
                "ok      /usr/bin/true"
            ))
        );
    }

    #[tokio::test]
    async fn host_error_and_host_call_timeout_map_to_command_failed_and_timed_out() {
        let mut harness = TestHarness::new(PLUGIN_ID);
        let plugin = Arc::new(StartupPlugin::default());

        let configure = serde_json::to_vec(&json!({
            "run": [
                ["flash", "caffeinate", "on"],
                ["flash", "caffeinate", "off"]
            ],
            "timeout_s": 12
        }))
        .expect("encode configure");
        let _ = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(SERVICE_INTERFACE, "configure", configure),
            )
            .await;

        let p1 = Arc::clone(&plugin);
        let call1 = harness.call_ctx();
        let run_task =
            tokio::spawn(async move { p1.perform(call1, startup_run_params(vec![])).await });

        let (id1, _, _) = harness.next_host_call().await.expect("first host.command");
        harness.reply_host_err(id1, "permission denied");

        let (id2, _, _) = harness.next_host_call().await.expect("second host.command");
        harness.reply_host_err(id2, constants::errors::HOST_CALL_TIMEOUT);

        let outcome = run_task.await.expect("run finished");
        assert_eq!(
            outcome.error_message(),
            Some(concat!(
                "Ran 2 startup commands; all failed.\n",
                "failed  flash caffeinate on (failed)\n",
                "failed  flash caffeinate off (timed out after 12 s)"
            ))
        );
    }

    #[tokio::test]
    async fn mount_config_and_empty_run_and_routing_edge_cases() {
        let projected = json!({
            "run": [["/usr/bin/true"]],
            "timeout_s": 9,
            "login_env": {}
        });
        let harness = TestHarness::with_json_config(
            PLUGIN_ID,
            json!({ "startup_config_json": projected.to_string() }),
        );
        let plugin = StartupPlugin::default();
        plugin.on_start(harness.context()).await;

        let ok = plugin
            .perform(harness.call_ctx(), startup_run_params(vec![]))
            .await;
        assert_eq!(
            ok.message_str(),
            Some("Ran 1 startup command; it succeeded.\nok      /usr/bin/true")
        );

        // `on_config` replaces stored config without running it.
        plugin
            .on_config(
                harness.context(),
                BTreeMap::from([("run".to_owned(), BinaryValue::Array(Vec::new()))]),
            )
            .await;
        let empty = plugin
            .perform(harness.call_ctx(), startup_run_params(vec![]))
            .await;
        assert_eq!(empty.message_str(), Some("[startup] run has no commands."));

        // Extra args are rejected; unknown commands/services return unhandled/error.
        let bad_args = plugin
            .perform(harness.call_ctx(), startup_run_params(vec!["--now".into()]))
            .await;
        assert!(bad_args.error_message().is_some());

        let unknown_cmd = plugin
            .perform(
                harness.call_ctx(),
                PerformParams::Command {
                    command: "other".into(),
                    subcommand: "run".into(),
                    args: vec![],
                    context: None,
                    count: None,
                    confirmed: None,
                    variant: None,
                    target_pid: None,
                },
            )
            .await;
        assert!(unknown_cmd.is_unhandled());

        assert!(
            plugin
                .on_service_call(
                    harness.call_ctx(),
                    service_params("other.v1", "configure", b"{}".to_vec()),
                )
                .await
                .is_none()
        );

        let bad_method = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(SERVICE_INTERFACE_QUALIFIED, "nope", b"{}".to_vec()),
            )
            .await;
        assert!(matches!(bad_method, Some(Err(_))));
    }
}
