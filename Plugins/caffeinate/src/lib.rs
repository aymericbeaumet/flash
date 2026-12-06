//! Keep the Mac awake via host-brokered IOKit power assertions
//! (`caffeinate on|off|toggle|extend|status`).

mod power;
mod state;

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::{Duration, Instant};

use flash_plugin::status::StatusValue as RichStatusValue;
use flash_plugin::{
    Alert, BinaryValue, CallCtx, CommandView, Context, Deadline, PerformOutcome, PerformParams,
    Plugin, TimerHandle, TimerPriority,
};
use tokio::sync::Mutex;

use power::{AssertionId, HostPower, Power, PowerError};
use state::{Effect, Request, State};

const MAX_DEADLINE_SECONDS: u64 = 86_400;
const REMAINING_TICK_INTERVAL: Duration = Duration::from_secs(30);
const MAX_EXTEND_MINUTES: u32 = 1_440;
const MAX_DEFAULT_MINUTES: u32 = 1_440;

#[derive(Clone, Debug, PartialEq, Eq)]
struct PublishedStatus {
    on: bool,
    remaining: String,
    remaining_minutes: String,
}

impl PublishedStatus {
    fn for_hold(on: bool, expires_at: Option<Instant>, now: Instant) -> Self {
        let (remaining, remaining_minutes) = if on {
            format_remaining(remaining_seconds_at(expires_at, now))
        } else {
            (String::new(), String::new())
        };
        Self {
            on,
            remaining,
            remaining_minutes,
        }
    }

    fn emit(&self, ctx: &Context) {
        let state = if self.on {
            RichStatusValue::text("on")
        } else {
            RichStatusValue::empty()
        };
        let remaining = if self.remaining.is_empty() {
            RichStatusValue::empty()
        } else {
            RichStatusValue::text(&self.remaining)
        };
        let remaining_minutes = if self.remaining_minutes.is_empty() {
            RichStatusValue::empty()
        } else {
            RichStatusValue::text(&self.remaining_minutes)
        };
        ctx.status([
            ("state", state),
            ("remaining", remaining),
            ("remaining_minutes", remaining_minutes),
        ]);
    }
}

struct Keeper {
    state: State,
    held: Vec<AssertionId>,
    power: Arc<dyn Power>,
    expiry: Option<Deadline>,
    /// Armed only while a timed hold is active so `remaining` and
    /// `remaining_minutes` stay fresh; cancelled when off or indefinite.
    ticker: Option<TimerHandle>,
    expires_at: Option<Instant>,
    default_minutes: Option<u32>,
    last_published: Option<PublishedStatus>,
}

type Shared = Arc<Mutex<Keeper>>;

pub struct Caffeinate {
    keeper: Shared,
}

pub fn plugin() -> Caffeinate {
    Caffeinate::new(Arc::new(HostPower))
}

impl Caffeinate {
    fn new(power: Arc<dyn Power>) -> Self {
        Self {
            keeper: Arc::new(Mutex::new(Keeper {
                state: State::default(),
                held: Vec::new(),
                power,
                expiry: None,
                ticker: None,
                expires_at: None,
                default_minutes: None,
                last_published: None,
            })),
        }
    }

    async fn handle_request(&self, ctx: &Context, request: Request) -> PerformOutcome {
        match apply(&self.keeper, ctx, |state| state.apply(request)).await {
            Ok(on) => reply(request, on),
            Err(error) => PerformOutcome::fail(error.to_string()),
        }
    }

    async fn handle_timed(
        &self,
        ctx: &Context,
        cmd: &CommandView<'_>,
        make: fn(Option<u32>) -> Request,
    ) -> PerformOutcome {
        let name = cmd.name();
        let explicit = match minutes(cmd, &name) {
            Ok(mins) => mins,
            Err(usage) => return PerformOutcome::fail(usage),
        };
        let effective = match explicit {
            Some(mins) => Some(mins),
            None => self.keeper.lock().await.default_minutes,
        };
        self.handle_request(ctx, make(effective)).await
    }
}

#[flash_plugin::commands]
impl Caffeinate {
    #[command("caffeinate on")]
    async fn cmd_on(&self, call: CallCtx, cmd: CommandView<'_>) -> PerformOutcome {
        self.handle_timed(&call, &cmd, Request::On).await
    }

    #[command("caffeinate toggle")]
    async fn cmd_toggle(&self, call: CallCtx, cmd: CommandView<'_>) -> PerformOutcome {
        self.handle_timed(&call, &cmd, Request::Toggle).await
    }

    #[command("caffeinate extend")]
    async fn cmd_extend(&self, call: CallCtx, cmd: CommandView<'_>) -> PerformOutcome {
        let mins = match extend_minutes(&cmd) {
            Ok(mins) => mins,
            Err(usage) => return PerformOutcome::fail(usage),
        };
        match apply_extend(&self.keeper, &call, mins).await {
            Ok(on) => reply(Request::Extend(mins), on),
            Err(message) => PerformOutcome::fail(message),
        }
    }

    #[command("caffeinate off")]
    async fn cmd_off(&self, call: CallCtx) -> PerformOutcome {
        self.handle_request(&call, Request::Off).await
    }

    #[command("caffeinate status")]
    async fn cmd_status(&self, call: CallCtx) -> PerformOutcome {
        self.handle_request(&call, Request::Status).await
    }
}

fn minutes(cmd: &CommandView<'_>, name: &str) -> Result<Option<u32>, String> {
    if cmd.value("minutes").is_none() {
        if cmd.flag("minutes") {
            return Err(format!("usage: {name} [--minutes=<n>]"));
        }
        return Ok(None);
    }
    cmd.integer("minutes")
        .and_then(|minutes| u32::try_from(minutes).ok())
        .filter(|minutes| *minutes > 0)
        .map(Some)
        .ok_or_else(|| format!("usage: {name} [--minutes=<n>]"))
}

fn extend_minutes(cmd: &CommandView<'_>) -> Result<u32, String> {
    cmd.integer("minutes")
        .and_then(|minutes| u32::try_from(minutes).ok())
        .filter(|&minutes| (1..=MAX_EXTEND_MINUTES).contains(&minutes))
        .ok_or_else(|| format!("usage: caffeinate extend --minutes=<1..{MAX_EXTEND_MINUTES}>"))
}

fn parse_default_minutes(config: &BTreeMap<String, BinaryValue>) -> Option<u32> {
    config
        .get("default_minutes")
        .and_then(BinaryValue::as_i64)
        .and_then(|v| u32::try_from(v).ok())
        .filter(|&v| (1..=MAX_DEFAULT_MINUTES).contains(&v))
}

fn remaining_seconds_at(expires_at: Option<Instant>, now: Instant) -> u64 {
    let Some(deadline) = expires_at else {
        return 0;
    };
    let rem = deadline.saturating_duration_since(now);
    rem.as_secs()
        .saturating_add(u64::from(rem.subsec_nanos() > 0))
}

/// Formats remaining timed-hold seconds into `(remaining, remaining_minutes)`.
/// Both strings are empty when `remaining_secs == 0` (off or indefinite).
fn format_remaining(remaining_secs: u64) -> (String, String) {
    if remaining_secs == 0 {
        return (String::new(), String::new());
    }
    if remaining_secs < 60 {
        return ("<1m".to_string(), "0".to_string());
    }
    let minutes = remaining_secs.div_ceil(60);
    let label = if minutes < 60 {
        format!("{minutes}m")
    } else {
        let hours = minutes / 60;
        let rem = minutes % 60;
        if rem == 0 {
            format!("{hours}h")
        } else {
            format!("{hours}h {rem:02}m")
        }
    };
    (label, minutes.to_string())
}

fn reply(request: Request, on: bool) -> PerformOutcome {
    let state = if on { "on" } else { "off" };
    let response = PerformOutcome::ok().message(format!("caffeinate {state}"));
    if request == Request::Status {
        return response;
    }
    response.alert(Alert::value("caffeinate", state).widest_value("off"))
}

fn cancel_timers(keeper: &mut Keeper) {
    if let Some(expiry) = keeper.expiry.take() {
        expiry.cancel();
    }
    if let Some(ticker) = keeper.ticker.take() {
        ticker.cancel();
    }
    keeper.expires_at = None;
}

fn publish_if_changed(keeper: &mut Keeper, ctx: &Context, now: Instant) {
    let next = PublishedStatus::for_hold(keeper.state.is_on(), keeper.expires_at, now);
    if keeper.last_published.as_ref() != Some(&next) {
        next.emit(ctx);
        keeper.last_published = Some(next);
    }
}

async fn apply_effects(
    keeper: &mut Keeper,
    shared: &Shared,
    ctx: &Context,
    was_on: bool,
    effects: Vec<Effect>,
) -> Result<bool, PowerError> {
    let power = Arc::clone(&keeper.power);
    let mut failure = None;
    for effect in effects {
        match effect {
            Effect::Release => {
                cancel_timers(keeper);
                let held = std::mem::take(&mut keeper.held);
                power.release(ctx, held).await;
            }
            Effect::Acquire(hold) => match power.acquire(ctx, hold.seconds).await {
                Ok(held) => {
                    keeper.held = held;
                    if let Some(seconds) = hold.seconds {
                        keeper.expires_at =
                            Instant::now().checked_add(Duration::from_secs(seconds));
                        arm(keeper, shared, ctx, hold.generation, seconds);
                        arm_ticker(keeper, shared, ctx, hold.generation);
                    } else {
                        cancel_timers(keeper);
                    }
                }
                Err(error) => {
                    keeper.state.acquisition_failed(hold.generation);
                    cancel_timers(keeper);
                    failure = Some(error);
                }
            },
        }
    }
    let is_on = keeper.state.is_on();
    publish_if_changed(keeper, ctx, Instant::now());
    if is_on != was_on {
        ctx.info(if is_on {
            "[caffeinate] on"
        } else {
            "[caffeinate] off"
        });
    }
    match failure {
        Some(error) => Err(error),
        None => Ok(is_on),
    }
}

async fn apply(
    shared: &Shared,
    ctx: &Context,
    change: impl FnOnce(&mut State) -> Vec<Effect>,
) -> Result<bool, PowerError> {
    let mut keeper = shared.lock().await;
    let was_on = keeper.state.is_on();
    let effects = change(&mut keeper.state);
    apply_effects(&mut keeper, shared, ctx, was_on, effects).await
}

async fn apply_extend(shared: &Shared, ctx: &Context, add_minutes: u32) -> Result<bool, String> {
    let mut keeper = shared.lock().await;
    let was_on = keeper.state.is_on();
    let rem = keeper
        .expires_at
        .map(|deadline| remaining_seconds_at(Some(deadline), Instant::now()));
    let effects = keeper
        .state
        .extend(u64::from(add_minutes) * 60, rem)
        .map_err(str::to_string)?;
    apply_effects(&mut keeper, shared, ctx, was_on, effects)
        .await
        .map_err(|error| error.to_string())
}

fn arm(keeper: &mut Keeper, shared: &Shared, ctx: &Context, generation: u64, remaining: u64) {
    let step = remaining.min(MAX_DEADLINE_SECONDS);
    let left = remaining - step;
    let shared = shared.clone();
    keeper.expiry = Some(ctx.after(
        Duration::from_secs(step),
        TimerPriority::Low,
        move |ctx| async move {
            if left == 0 {
                let _ = apply(&shared, &ctx, |state| state.expire(generation)).await;
                return;
            }
            let mut keeper = shared.lock().await;
            if keeper.state.hold().map(|hold| hold.generation) == Some(generation) {
                arm(&mut keeper, &shared, &ctx, generation, left);
            }
        },
    ));
}

/// Keeps `remaining` and `remaining_minutes` updated while a timed hold runs.
/// Cancelled immediately in `cancel_timers` when the hold ends or turns
/// indefinite.
fn arm_ticker(keeper: &mut Keeper, shared: &Shared, ctx: &Context, generation: u64) {
    if let Some(previous) = keeper.ticker.take() {
        previous.cancel();
    }
    let shared = shared.clone();
    keeper.ticker = Some(
        ctx.every(REMAINING_TICK_INTERVAL, TimerPriority::Low, move |ctx| {
            let shared = shared.clone();
            async move {
                let mut keeper = shared.lock().await;
                if keeper.state.hold().map(|hold| hold.generation) == Some(generation) {
                    publish_if_changed(&mut keeper, &ctx, Instant::now());
                }
            }
        }),
    );
}

impl Plugin for Caffeinate {
    fn id(&self) -> &'static str {
        "caffeinate"
    }

    async fn on_start(&self, ctx: Context) {
        let mut keeper = self.keeper.lock().await;
        keeper.default_minutes = parse_default_minutes(&ctx.config_all());
        publish_if_changed(&mut keeper, &ctx, Instant::now());
    }

    async fn on_config(&self, _ctx: Context, config: BTreeMap<String, BinaryValue>) {
        self.keeper.lock().await.default_minutes = parse_default_minutes(&config);
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        self.perform_command(call, params).await
    }

    async fn on_shutdown(&self, ctx: Context) {
        let _ = apply(&self.keeper, &ctx, |state| state.apply(Request::Off)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex as StdMutex;

    use flash_plugin::{StatusValue, TimerSpec, testing::TestHarness};
    use power::BoxFuture;
    use serde_json::json;

    #[derive(Default)]
    struct Calls {
        acquired: Vec<Option<u64>>,
        released: Vec<Vec<AssertionId>>,
        next_id: AssertionId,
        failure: Option<PowerError>,
    }

    struct StubPower(Arc<StdMutex<Calls>>);

    impl Power for StubPower {
        fn acquire<'a>(
            &'a self,
            _ctx: &'a Context,
            seconds: Option<u64>,
        ) -> BoxFuture<'a, Result<Vec<AssertionId>, PowerError>> {
            Box::pin(async move {
                let mut calls = self.0.lock().unwrap();
                if let Some(failure) = calls.failure.clone() {
                    return Err(failure);
                }
                calls.acquired.push(seconds);
                calls.next_id += 1;
                Ok(vec![calls.next_id])
            })
        }

        fn release<'a>(
            &'a self,
            _ctx: &'a Context,
            assertions: Vec<AssertionId>,
        ) -> BoxFuture<'a, ()> {
            Box::pin(async move {
                self.0.lock().unwrap().released.push(assertions);
            })
        }
    }

    fn fixture() -> (Caffeinate, Arc<StdMutex<Calls>>, TestHarness) {
        let calls = Arc::new(StdMutex::new(Calls::default()));
        let plugin = Caffeinate::new(Arc::new(StubPower(calls.clone())));
        (plugin, calls, TestHarness::new("caffeinate"))
    }

    fn status_text(value: &StatusValue) -> &str {
        match value {
            StatusValue::Text { value } => value.as_str(),
            other => panic!("expected text status, got {other:?}"),
        }
    }

    async fn invoke(
        plugin: &Caffeinate,
        harness: &TestHarness,
        subcommand: &str,
        args: &[&str],
    ) -> PerformOutcome {
        plugin
            .perform(
                harness.call_ctx(),
                PerformParams::Command {
                    command: "caffeinate".to_string(),
                    subcommand: subcommand.to_string(),
                    args: args.iter().map(ToString::to_string).collect(),
                    context: None,
                    count: None,
                    confirmed: None,
                    variant: None,
                    target_pid: None,
                },
            )
            .await
    }

    #[test]
    fn remaining_formats_subminute_minutes_and_zero_padded_hours() {
        assert_eq!(format_remaining(0), ("".into(), "".into()));
        assert_eq!(format_remaining(1), ("<1m".into(), "0".into()));
        assert_eq!(format_remaining(59), ("<1m".into(), "0".into()));
        assert_eq!(format_remaining(60), ("1m".into(), "1".into()));
        assert_eq!(format_remaining(61), ("2m".into(), "2".into()));
        assert_eq!(format_remaining(24 * 60), ("24m".into(), "24".into()));
        assert_eq!(format_remaining(60 * 60), ("1h".into(), "60".into()));
        assert_eq!(format_remaining(65 * 60), ("1h 05m".into(), "65".into()));
        assert_eq!(format_remaining(135 * 60), ("2h 15m".into(), "135".into()));
    }

    #[tokio::test]
    async fn lifecycle_on_off_toggle_expiry_and_shutdown() {
        let (plugin, calls, mut harness) = fixture();
        plugin.on_start(harness.context()).await;
        let status = harness.drain_status();
        assert_eq!(status.len(), 1);
        assert_eq!(status_text(&status[0]["state"]), "");
        assert_eq!(status_text(&status[0]["remaining"]), "");
        assert_eq!(status_text(&status[0]["remaining_minutes"]), "");

        let res = invoke(&plugin, &harness, "on", &["--minutes=5"]).await;
        assert!(res.is_ok());
        assert_eq!(res.message_str(), Some("caffeinate on"));
        assert_eq!(calls.lock().unwrap().acquired, vec![Some(300)]);

        let frames = harness.drain();
        let last_status = frames
            .iter()
            .rev()
            .find_map(|f| match f {
                flash_plugin::Frame::StateSet(flash_plugin::StateSetPayload::Status {
                    segments,
                }) => Some(segments),
                _ => None,
            })
            .expect("status published");
        assert_eq!(status_text(&last_status["state"]), "on");
        assert_eq!(status_text(&last_status["remaining"]), "5m");
        assert_eq!(status_text(&last_status["remaining_minutes"]), "5");

        let last_timers = frames
            .iter()
            .rev()
            .find_map(|f| match f {
                flash_plugin::Frame::StateSet(flash_plugin::StateSetPayload::Timers {
                    registrations,
                }) => Some(registrations),
                _ => None,
            })
            .expect("timers registered");
        let timer_name = last_timers
            .iter()
            .find_map(|(name, spec)| match spec {
                TimerSpec::After {
                    seconds,
                    priority: TimerPriority::Low,
                } if (*seconds - 300.0).abs() < f64::EPSILON => Some(name.clone()),
                _ => None,
            })
            .expect("expiry deadline registered");
        assert!(
            last_timers.values().any(|spec| matches!(
                spec,
                TimerSpec::Every {
                    seconds,
                    priority: TimerPriority::Low,
                } if (*seconds - 30.0).abs() < f64::EPSILON
            )),
            "remaining ticker should run while timed hold is active: {last_timers:?}"
        );

        assert!(harness.deliver_timer_tick(&timer_name));
        tokio::task::yield_now().await;
        assert_eq!(calls.lock().unwrap().released, vec![vec![1]]);
        assert!(
            harness
                .drain_timers()
                .pop()
                .expect("timers cleared on expiry")
                .is_empty(),
            "expiry cancels both deadline and remaining ticker"
        );

        // Indefinite hold publishes `state=on`, clears `remaining`, and arms no ticker.
        let res = invoke(&plugin, &harness, "toggle", &[]).await;
        assert_eq!(res.message_str(), Some("caffeinate on"));
        let status = harness.drain_status().pop().expect("indefinite status");
        assert_eq!(status_text(&status["state"]), "on");
        assert_eq!(status_text(&status["remaining"]), "");
        assert_eq!(status_text(&status["remaining_minutes"]), "");
        assert!(
            harness.drain_timers().is_empty(),
            "indefinite hold arms no timers"
        );

        plugin.on_shutdown(harness.context()).await;
        assert_eq!(calls.lock().unwrap().released.len(), 2);
    }

    #[tokio::test]
    async fn extend_starts_new_hold_adds_minutes_and_validates_bounds() {
        let (plugin, calls, mut harness) = fixture();
        plugin.on_start(harness.context()).await;
        harness.drain();

        for bad in [
            &[][..],
            &["--minutes=0"][..],
            &["--minutes=-5"][..],
            &["--minutes=1441"][..],
            &["--minutes=abc"][..],
        ] {
            let res = invoke(&plugin, &harness, "extend", bad).await;
            assert!(!res.is_ok(), "expected failure for {bad:?}");
        }

        // Extending while off starts a new timed hold.
        let res = invoke(&plugin, &harness, "extend", &["--minutes=10"]).await;
        assert!(res.is_ok());
        assert_eq!(calls.lock().unwrap().acquired, vec![Some(600)]);
        let status = harness.drain_status().pop().unwrap();
        assert_eq!(status_text(&status["remaining"]), "10m");
        assert_eq!(status_text(&status["remaining_minutes"]), "10");

        // Extending while on a timed hold adds to remaining seconds.
        let res = invoke(&plugin, &harness, "extend", &["--minutes=15"]).await;
        assert!(res.is_ok());
        let acquired = calls.lock().unwrap().acquired.clone();
        assert_eq!(acquired.len(), 2);
        let extended_secs = acquired[1].expect("timed extension");
        assert!(
            (1_495..=1_500).contains(&extended_secs),
            "expected ~1500s, got {extended_secs}"
        );
        let status = harness.drain_status().pop().unwrap();
        assert_eq!(status_text(&status["remaining"]), "25m");
        assert_eq!(status_text(&status["remaining_minutes"]), "25");

        // Extending an indefinite hold is refused without releasing it.
        assert!(invoke(&plugin, &harness, "on", &[]).await.is_ok());
        let res = invoke(&plugin, &harness, "extend", &["--minutes=5"]).await;
        assert!(!res.is_ok());
        assert!(
            res.error_message()
                .unwrap_or_default()
                .contains("indefinite")
        );
    }

    #[tokio::test]
    async fn default_minutes_applies_when_command_omits_minutes() {
        let calls = Arc::new(StdMutex::new(Calls::default()));
        let plugin = Caffeinate::new(Arc::new(StubPower(calls.clone())));
        let mut harness =
            TestHarness::with_json_config("caffeinate", json!({ "default_minutes": 45 }));
        plugin.on_start(harness.context()).await;
        harness.drain();

        let res = invoke(&plugin, &harness, "on", &[]).await;
        assert!(res.is_ok());
        assert_eq!(calls.lock().unwrap().acquired, vec![Some(45 * 60)]);
        let status = harness.drain_status().pop().unwrap();
        assert_eq!(status_text(&status["remaining"]), "45m");
        assert_eq!(status_text(&status["remaining_minutes"]), "45");

        // Explicit --minutes overrides default_minutes.
        let res = invoke(&plugin, &harness, "on", &["--minutes=5"]).await;
        assert!(res.is_ok());
        assert_eq!(calls.lock().unwrap().acquired[1], Some(5 * 60));

        // Setting default_minutes = 0 returns to indefinite holds.
        plugin
            .on_config(
                harness.context(),
                BTreeMap::from([("default_minutes".into(), BinaryValue::Int(0))]),
            )
            .await;
        let res = invoke(&plugin, &harness, "on", &[]).await;
        assert!(res.is_ok());
        assert_eq!(calls.lock().unwrap().acquired[2], None);
    }

    #[tokio::test]
    async fn status_returns_plain_message_without_alert() {
        let (plugin, _calls, harness) = fixture();
        let res = invoke(&plugin, &harness, "status", &[]).await;
        match res {
            PerformOutcome::Ok(reply) => {
                assert_eq!(reply.message.as_deref(), Some("caffeinate off"));
                assert!(reply.alert.is_none());
            }
            other => panic!("unexpected {other:?}"),
        }
    }
}
