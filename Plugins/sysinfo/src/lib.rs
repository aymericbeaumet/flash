//! System information: CPU and GPU, memory, disks, network and power in one
//! resident plugin. Each domain keeps its own cadence, scoped to the
//! `core:status.observed` segments carrying its prefix (`cpu_`, `memory_`,
//! `disks_`, `network_`), and publishes `<domain>_<segment>` values; power
//! follows `core:power.changed`, disks `core:volumes.changed` and network
//! `core:network.changed`. The `network.addresses` catalog keeps the process
//! resident.

mod common;
mod cpu;
mod disks;
mod memory;
mod network;
mod power;
mod sys;

use flash_plugin::{
    CallCtx, CommandView, Context, Event, PerformOutcome, PerformParams, Plugin, host_events,
};

use common::{domain_segments, matching_segments};

#[derive(Default)]
pub struct Sysinfo {
    cpu: cpu::Cpu,
    memory: memory::Memory,
    disks: disks::Disks,
    network: network::Network,
    power: power::Power,
}

pub fn plugin() -> Sysinfo {
    Sysinfo::default()
}

#[flash_plugin::commands]
impl Sysinfo {
    #[command("sysinfo cpu")]
    async fn cmd_cpu(&self, call: CallCtx) -> PerformOutcome {
        self.cpu.show(&call).await
    }

    #[command("sysinfo memory")]
    async fn cmd_memory(&self, call: CallCtx) -> PerformOutcome {
        self.memory.show(&call).await
    }

    #[command("sysinfo disks")]
    async fn cmd_disks(&self, call: CallCtx) -> PerformOutcome {
        self.disks.show(&call).await
    }

    #[command("sysinfo network")]
    fn cmd_network(&self) -> PerformOutcome {
        self.network.show()
    }

    #[command("sysinfo power")]
    fn cmd_power(&self) -> PerformOutcome {
        self.power.show()
    }

    #[command("sysinfo refresh")]
    async fn cmd_refresh(&self, call: CallCtx) -> PerformOutcome {
        self.refresh(&call).await
    }

    #[command_fallback]
    fn cmd_unknown(&self, cmd: CommandView<'_>) -> PerformOutcome {
        PerformOutcome::fail(format!("unknown subcommand: {}", cmd.subcommand))
    }
}

impl Plugin for Sysinfo {
    fn id(&self) -> &'static str {
        "sysinfo"
    }

    async fn on_start(&self, ctx: Context) {
        tokio::join!(
            self.cpu.start(&ctx),
            self.memory.start(&ctx),
            self.disks.start(&ctx),
            self.network.start(&ctx),
            self.power.start(&ctx),
        );
    }

    async fn on_observed(&self, ctx: Context, segments: Vec<String>) {
        self.cpu
            .observe(&ctx, &matching_segments(&segments, &cpu::SEGMENTS));
        self.memory
            .observe(&ctx, &matching_segments(&segments, &memory::SEGMENTS));
        self.disks
            .observe(&ctx, &domain_segments(&segments, disks::PREFIX));
        self.network
            .observe(&ctx, &domain_segments(&segments, network::PREFIX));
    }

    async fn on_event(&self, ctx: Context, event: Event) {
        match event.name.as_str() {
            host_events::VOLUMES_CHANGED => self.disks.volumes_changed(&ctx),
            host_events::NETWORK_CHANGED => self.network.network_changed(&ctx),
            host_events::POWER_CHANGED => self.power.power_changed(&ctx).await,
            _ => {}
        }
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        self.perform_command(call, params).await
    }
}

impl Sysinfo {
    /// Every domain at once, then one line of their visible summaries.
    async fn refresh(&self, ctx: &Context) -> PerformOutcome {
        tokio::join!(
            self.cpu.refresh(ctx),
            self.memory.refresh(ctx),
            self.disks.refresh(ctx),
            self.network.refresh(ctx),
            self.power.refresh(ctx),
        );
        let summaries: Vec<String> = [
            self.cpu.summary(),
            self.memory.summary(),
            self.disks.summary(),
            self.network.summary(),
            self.power.summary(),
        ]
        .into_iter()
        .flatten()
        .map(|summary| summary.plain())
        .collect();
        if summaries.is_empty() {
            return PerformOutcome::fail("system information unavailable");
        }
        PerformOutcome::ok().message(summaries.join(" · "))
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;
    use std::sync::Arc;
    use std::time::{Duration, Instant};

    use flash_plugin::testing::TestHarness;
    use flash_plugin::{
        Frame, HostWifiReply, MethodTag, StateSetPayload, TimerPriority, TimerSpec,
    };
    use serde_json::Value;
    use tokio::task::JoinHandle;

    use super::*;

    fn published_segments() -> Vec<&'static str> {
        cpu::SEGMENTS
            .iter()
            .chain(memory::SEGMENTS.iter())
            .chain(disks::SEGMENTS.iter())
            .chain(network::SEGMENTS.iter())
            .chain(power::SEGMENTS.iter())
            .copied()
            .collect()
    }

    #[test]
    fn manifest_status_names_are_exactly_the_published_segments() {
        let manifest: Value = serde_json::from_str(include_str!("../manifest.json")).unwrap();
        let declared: Vec<&str> = manifest["status"]
            .as_array()
            .unwrap()
            .iter()
            .map(|name| name.as_str().unwrap())
            .collect();
        let published = published_segments();
        assert_eq!(declared, published);
        assert_eq!(published.len(), 48);
        for (prefix, allowed_prefixes, names) in [
            (cpu::PREFIX, &[cpu::PREFIX, "gpu_"][..], &cpu::SEGMENTS[..]),
            (
                memory::PREFIX,
                &[memory::PREFIX, "swap_"][..],
                &memory::SEGMENTS[..],
            ),
            (disks::PREFIX, &[disks::PREFIX][..], &disks::SEGMENTS[..]),
            (
                network::PREFIX,
                &[network::PREFIX, "net_", "wifi_"][..],
                &network::SEGMENTS[..],
            ),
            ("power_", &["power_"][..], &power::SEGMENTS[..]),
        ] {
            assert!(
                names
                    .iter()
                    .all(|name| allowed_prefixes.iter().any(|p| name.starts_with(p))),
                "{prefix}: {names:?}"
            );
            for suffix in ["summary", "label", "details"] {
                assert!(names.contains(&format!("{prefix}{suffix}").as_str()));
            }
        }
        let subcommands: Vec<&str> = manifest["commands"]
            .as_array()
            .unwrap()
            .iter()
            .map(|command| {
                assert_eq!(command["command"], "sysinfo");
                command["subcommand"].as_str().unwrap()
            })
            .collect();
        assert_eq!(
            subcommands,
            ["cpu", "memory", "disks", "network", "power", "refresh"]
        );
    }

    /// Plays the host for `task`: answers every Wi-Fi read with no network
    /// and delivers each deadline's tick once its delay has elapsed, so
    /// cpu's first-sample bracket spans real ticks.
    async fn drive<T: Send + 'static>(harness: &mut TestHarness, task: JoinHandle<T>) -> T {
        let mut deadlines: Vec<(Instant, String)> = Vec::new();
        let started = Instant::now();
        while !task.is_finished() {
            assert!(
                started.elapsed() < Duration::from_secs(20),
                "the host-driven task did not complete"
            );
            let due = Instant::now();
            for (_, name) in deadlines.extract_if(.., |(at, _)| *at <= due) {
                harness.deliver_timer_tick(&name);
            }
            let Ok(Some(frame)) =
                tokio::time::timeout(Duration::from_millis(50), harness.next_frame()).await
            else {
                continue;
            };
            match frame {
                Frame::Call {
                    id,
                    method: MethodTag::HostWifi,
                    ..
                } => {
                    harness.reply_host_ok(
                        id,
                        &HostWifiReply {
                            authorized: false,
                            ssid: None,
                            bssid: None,
                            rssi: None,
                            noise: None,
                            channel: None,
                            transmit_rate: None,
                        },
                    );
                }
                Frame::Call {
                    id,
                    method: MethodTag::HostHardware,
                    params,
                    ..
                } => {
                    sys::test_support::reply_fake_hardware(harness, id, &params);
                }
                Frame::StateSet(StateSetPayload::Timers { registrations }) => {
                    for (name, spec) in registrations {
                        if let TimerSpec::After { seconds, .. } = spec
                            && !deadlines.iter().any(|(_, pending)| *pending == name)
                        {
                            deadlines
                                .push((Instant::now() + Duration::from_secs_f64(seconds), name));
                        }
                    }
                }
                _ => {}
            }
        }
        task.await.expect("the host-driven task completes")
    }

    async fn started(harness: &mut TestHarness) -> Arc<Sysinfo> {
        let plugin = Arc::new(Sysinfo::default());
        let starting = Arc::clone(&plugin);
        let ctx = harness.context();
        drive(
            harness,
            tokio::spawn(async move { starting.on_start(ctx).await }),
        )
        .await;
        harness.drain();
        plugin
    }

    fn observed(segments: &[&str]) -> Vec<String> {
        segments.iter().map(|name| name.to_string()).collect()
    }

    fn priority_name(priority: TimerPriority) -> &'static str {
        match priority {
            TimerPriority::High => "high",
            TimerPriority::Normal => "normal",
            TimerPriority::Low => "low",
        }
    }

    /// The cadences the last `timers` state frame left registered, as (period,
    /// priority) pairs.
    fn cadences(harness: &mut TestHarness) -> Vec<(f64, String)> {
        let mut cadences: Vec<(f64, String)> = harness
            .drain_timers()
            .pop()
            .expect("a timers frame")
            .values()
            .map(|spec| match spec {
                TimerSpec::Every { seconds, priority } => {
                    (*seconds, priority_name(*priority).to_string())
                }
                TimerSpec::After { .. } => panic!("expected a cadence, got {spec:?}"),
            })
            .collect();
        cadences.sort_by(|a, b| a.partial_cmp(b).unwrap());
        cadences
    }

    /// `core:status.observed` carries every domain's segments in one set;
    /// each domain follows only the names under its prefix.
    #[tokio::test]
    async fn observation_arms_only_the_named_domain() {
        let mut harness = TestHarness::new("sysinfo");
        let plugin = started(&mut harness).await;
        let ctx = harness.context();

        plugin.on_observed(ctx.clone(), observed(&[])).await;
        assert!(
            harness
                .drain_timers()
                .pop()
                .expect("every cadence cancelled")
                .is_empty()
        );

        plugin
            .on_observed(ctx.clone(), observed(&["cpu_percent"]))
            .await;
        assert_eq!(
            cadences(&mut harness),
            [(1.0, "high".to_string()), (15.0, "normal".to_string())],
            "cpu's one-second and GPU cadences, nothing else"
        );

        plugin
            .on_observed(ctx.clone(), observed(&["memory_history"]))
            .await;
        assert_eq!(cadences(&mut harness), [(1.0, "high".to_string())]);

        // A monitor reading the pressure alone, with nothing on screen,
        // keeps a slow sample; a shown segment beside it brings back the
        // one-second cadence, which carries the pressure too.
        plugin
            .on_observed(ctx.clone(), observed(&["memory_pressure"]))
            .await;
        assert_eq!(cadences(&mut harness), [(60.0, "low".to_string())]);
        plugin
            .on_observed(
                ctx.clone(),
                observed(&["memory_pressure", "memory_percent"]),
            )
            .await;
        assert_eq!(cadences(&mut harness), [(1.0, "high".to_string())]);
        plugin
            .on_observed(ctx.clone(), observed(&["memory_pressure"]))
            .await;
        assert_eq!(cadences(&mut harness), [(60.0, "low".to_string())]);

        plugin
            .on_observed(ctx.clone(), observed(&["disks_read_bps"]))
            .await;
        assert_eq!(cadences(&mut harness), [(3.0, "normal".to_string())]);

        plugin
            .on_observed(ctx.clone(), observed(&["network_down_bps"]))
            .await;
        assert_eq!(cadences(&mut harness), [(1.0, "high".to_string())]);

        // `address`, `net_interface`, `wifi_ssid` follow discovery and power follows its event: no cadence.
        plugin
            .on_observed(
                ctx.clone(),
                observed(&[
                    "network_address",
                    "net_interface",
                    "wifi_ssid",
                    "power_percent",
                    "power_health",
                ]),
            )
            .await;
        assert!(cadences(&mut harness).is_empty());

        // Companion segments outside `cpu_`/`memory_` prefixes still arm their owner's cadence.
        plugin
            .on_observed(ctx.clone(), observed(&["gpu_percent"]))
            .await;
        assert_eq!(
            cadences(&mut harness),
            [(1.0, "high".to_string()), (15.0, "normal".to_string())]
        );

        plugin
            .on_observed(ctx.clone(), observed(&["swap_used"]))
            .await;
        assert_eq!(cadences(&mut harness), [(1.0, "high".to_string())]);

        plugin
            .on_observed(ctx.clone(), observed(&["memory_pressure", "swap_total"]))
            .await;
        assert!(harness.drain_timers().is_empty());
    }

    fn command(subcommand: &str) -> PerformParams {
        PerformParams::Command {
            command: "sysinfo".to_string(),
            subcommand: subcommand.to_string(),
            args: Vec::new(),
            context: None,
            count: None,
            confirmed: None,
            variant: None,
            target_pid: None,
        }
    }

    #[tokio::test]
    async fn commands_route_to_their_domain() {
        let mut harness = TestHarness::new("sysinfo");
        let plugin = started(&mut harness).await;

        let mut replies: BTreeMap<&str, PerformOutcome> = BTreeMap::new();
        for subcommand in ["cpu", "memory", "disks", "network", "power"] {
            let p = Arc::clone(&plugin);
            let call = harness.call_ctx();
            let sub = subcommand.to_string();
            let outcome = drive(
                &mut harness,
                tokio::spawn(async move { p.perform(call, command(&sub)).await }),
            )
            .await;
            replies.insert(subcommand, outcome);
        }
        for (subcommand, title) in [
            ("cpu", "CPU"),
            ("memory", "Memory"),
            ("disks", "Disks"),
            ("network", "Network"),
        ] {
            let reply = &replies[subcommand];
            assert!(reply.is_ok(), "{subcommand}: {:?}", reply.error_message());
            assert_eq!(
                reply.message_str().unwrap().lines().next(),
                Some(title),
                "{subcommand}"
            );
        }
        // A Mac without a readable power source answers with its own failure.
        let power = &replies["power"];
        assert!(
            power.is_ok() || power.error_message() == Some("power information unavailable"),
            "{:?}",
            power.error_message()
        );

        let refreshing = Arc::clone(&plugin);
        let refresh_call = harness.call_ctx();
        let refresh = drive(
            &mut harness,
            tokio::spawn(async move { refreshing.perform(refresh_call, command("refresh")).await }),
        )
        .await;
        assert!(refresh.is_ok(), "{:?}", refresh.error_message());
        let line = refresh.message_str().unwrap();
        assert!(line.starts_with("CPU "), "{line}");
        assert!(line.contains(" · MEM "), "{line}");
        assert!(line.contains(" · DSK "), "{line}");
        assert!(line.contains(" · NET"), "{line}");
        assert!(!line.contains("#["), "{line}");

        let unknown = plugin.perform(harness.call_ctx(), command("gpu")).await;
        assert!(!unknown.is_ok());
        assert_eq!(unknown.error_message(), Some("unknown subcommand: gpu"));
    }
}
