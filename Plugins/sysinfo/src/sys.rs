//! Zero-unsafe hardware telemetry wrappers backed by `ctx.host().hardware_*()` RPCs.

use flash_plugin::Context;

pub(crate) use flash_plugin::{
    HardwareBlockStorage as BlockStorageStatistics, HardwareDefaultRoute as DefaultRoute,
    HardwareGpu as GpuStatistics, HardwareInterfaceCounters as InterfaceCounters,
    HardwareLocalVolume as LocalVolume, HardwarePowerSources as PowerSources,
    HardwareRouteFamily as RouteFamily, HardwareSmartBattery as SmartBattery,
    HostHardwareMemoryReply as MemoryStats,
};

#[cfg(test)]
pub(crate) use flash_plugin::HardwarePowerSource as PowerSource;

/// Cumulative scheduler ticks summed over every core.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) struct CpuTicks {
    pub(crate) user: u64,
    pub(crate) system: u64,
    pub(crate) idle: u64,
    pub(crate) nice: u64,
}

/// Share of the ticks accumulated between two samples, in percent.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct CpuPercentages {
    /// User plus nice, matching `iostat`'s `us` column.
    pub(crate) user: f64,
    pub(crate) system: f64,
    pub(crate) idle: f64,
}

impl CpuTicks {
    /// Percentages over the interval from `previous` to `self`; `None` when no
    /// tick elapsed or a counter went backwards (reboot-scale wrap).
    pub(crate) fn percentages_since(&self, previous: &CpuTicks) -> Option<CpuPercentages> {
        let user = self.user.checked_sub(previous.user)?;
        let nice = self.nice.checked_sub(previous.nice)?;
        let system = self.system.checked_sub(previous.system)?;
        let idle = self.idle.checked_sub(previous.idle)?;
        let total = user + nice + system + idle;
        if total == 0 {
            return None;
        }
        let percent = |value: u64| value as f64 / total as f64 * 100.0;
        Some(CpuPercentages {
            user: percent(user + nice),
            system: percent(system),
            idle: percent(idle),
        })
    }
}

pub(crate) async fn cpu_sample(ctx: &Context) -> Option<(CpuTicks, [f64; 3])> {
    let reply = ctx.host().hardware_cpu().await.ok()?;
    let ticks = CpuTicks {
        user: reply.user,
        system: reply.system,
        idle: reply.idle,
        nice: reply.nice,
    };
    Some((ticks, [reply.load1, reply.load5, reply.load15]))
}

pub(crate) async fn gpu_statistics(ctx: &Context) -> Option<Vec<GpuStatistics>> {
    ctx.host()
        .hardware_gpu()
        .await
        .ok()
        .map(|reply| reply.accelerators)
}

pub(crate) async fn memory_stats(ctx: &Context) -> Option<MemoryStats> {
    ctx.host().hardware_memory().await.ok()
}

pub(crate) async fn storage_sample(
    ctx: &Context,
    include_volumes: bool,
) -> Option<(Vec<BlockStorageStatistics>, Option<Vec<LocalVolume>>)> {
    ctx.host()
        .hardware_storage(include_volumes)
        .await
        .ok()
        .map(|reply| (reply.block_drivers, reply.volumes))
}

pub(crate) async fn interface_counters(ctx: &Context) -> Option<Vec<InterfaceCounters>> {
    ctx.host()
        .hardware_interfaces()
        .await
        .ok()
        .map(|reply| reply.interfaces)
}

pub(crate) async fn default_routes(
    ctx: &Context,
    family: RouteFamily,
) -> Option<Vec<DefaultRoute>> {
    ctx.host()
        .hardware_routes(family)
        .await
        .ok()
        .map(|reply| reply.routes)
}

pub(crate) async fn power_sample(
    ctx: &Context,
    include_smart_battery: bool,
) -> Option<(PowerSources, Option<SmartBattery>)> {
    ctx.host()
        .hardware_power(include_smart_battery)
        .await
        .ok()
        .map(|reply| (reply.sources, reply.smart_battery))
}

#[cfg(test)]
pub(crate) mod test_support {
    use std::collections::BTreeMap;
    use std::sync::atomic::{AtomicU64, Ordering};

    use flash_plugin::{
        BinaryDecode, HardwareBlockStorage, HardwareDefaultRoute, HardwareGpu,
        HardwareInterfaceCounters, HardwareLocalVolume, HardwarePowerSource, HardwarePowerSources,
        HardwareRouteFamily, HostHardwareCpuReply, HostHardwareGpuReply,
        HostHardwareInterfacesReply, HostHardwareMemoryReply, HostHardwareParams,
        HostHardwarePowerReply, HostHardwareRoutesReply, HostHardwareStorageReply,
        testing::TestHarness,
    };

    static CPU_STEP: AtomicU64 = AtomicU64::new(0);

    pub(crate) fn reply_fake_hardware(harness: &TestHarness, id: u64, params: &[u8]) {
        let Ok(req) = HostHardwareParams::decode_binary(params) else {
            harness.reply_host_err(id, "invalid host.hardware params");
            return;
        };
        match req {
            HostHardwareParams::Cpu => {
                let step = CPU_STEP.fetch_add(1, Ordering::Relaxed) + 1;
                harness.reply_host_ok(
                    id,
                    &HostHardwareCpuReply {
                        user: step * 100,
                        system: step * 50,
                        idle: step * 800,
                        nice: step * 50,
                        load1: 1.25,
                        load5: 1.10,
                        load15: 0.95,
                    },
                );
            }
            HostHardwareParams::Gpu => {
                harness.reply_host_ok(
                    id,
                    &HostHardwareGpuReply {
                        accelerators: vec![HardwareGpu {
                            name: "AGXAccelerator".to_string(),
                            model: Some("Apple M4".to_string()),
                            performance: BTreeMap::from([(
                                "Device Utilization %".to_string(),
                                12.0,
                            )]),
                        }],
                    },
                );
            }
            HostHardwareParams::Memory => {
                harness.reply_host_ok(
                    id,
                    &HostHardwareMemoryReply {
                        total_bytes: 32 * 1024 * 1024 * 1024,
                        page_size: 16_384,
                        free_pages: 500_000,
                        speculative_pages: 50_000,
                        wired_pages: 200_000,
                        compressor_pages: 100_000,
                        swap_total_bytes: 2 * 1024 * 1024 * 1024,
                        swap_used_bytes: 256 * 1024 * 1024,
                        pressure_level: Some(68),
                    },
                );
            }
            HostHardwareParams::Storage { include_volumes } => {
                let volumes = include_volumes.unwrap_or(false).then(|| {
                    vec![HardwareLocalVolume {
                        mount_point: "/".to_string(),
                        block_size: 4096,
                        blocks: 250_000_000,
                        blocks_available: 120_000_000,
                    }]
                });
                harness.reply_host_ok(
                    id,
                    &HostHardwareStorageReply {
                        block_drivers: vec![HardwareBlockStorage {
                            registry_id: 1,
                            bytes_read: Some(1_000_000),
                            bytes_written: Some(500_000),
                        }],
                        volumes,
                    },
                );
            }
            HostHardwareParams::Interfaces => {
                harness.reply_host_ok(
                    id,
                    &HostHardwareInterfacesReply {
                        interfaces: vec![
                            HardwareInterfaceCounters {
                                name: "lo0".to_string(),
                                received_bytes: 10_000,
                                sent_bytes: 10_000,
                            },
                            HardwareInterfaceCounters {
                                name: "en0".to_string(),
                                received_bytes: 500_000,
                                sent_bytes: 250_000,
                            },
                        ],
                    },
                );
            }
            HostHardwareParams::Routes { family } => {
                let routes = match family {
                    HardwareRouteFamily::Ipv4 => vec![HardwareDefaultRoute {
                        interface_index: 4,
                        interface: Some("en0".to_string()),
                    }],
                    HardwareRouteFamily::Ipv6 => Vec::new(),
                };
                harness.reply_host_ok(id, &HostHardwareRoutesReply { routes });
            }
            HostHardwareParams::Power { .. } => {
                harness.reply_host_ok(
                    id,
                    &HostHardwarePowerReply {
                        sources: HardwarePowerSources {
                            providing: Some("AC Power".to_string()),
                            sources: vec![HardwarePowerSource {
                                state: Some("AC Power".to_string()),
                                current_capacity: Some(85),
                                max_capacity: Some(100),
                                is_charging: Some(false),
                                is_charged: Some(false),
                                is_finishing_charge: Some(false),
                                time_to_empty: Some(-1),
                                time_to_full_charge: Some(-1),
                            }],
                        },
                        smart_battery: None,
                    },
                );
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cpu_percentages_sum_to_one_hundred_and_reject_backwards() {
        let first = CpuTicks {
            user: 100,
            system: 50,
            idle: 800,
            nice: 50,
        };
        let second = CpuTicks {
            user: 120,
            system: 60,
            idle: 860,
            nice: 60,
        };
        let pct = second.percentages_since(&first).expect("elapsed");
        let sum = pct.user + pct.system + pct.idle;
        assert!((sum - 100.0).abs() < 0.01, "sum {sum}");
        assert!(second.percentages_since(&second).is_none());
        assert!(first.percentages_since(&second).is_none());
    }
}
