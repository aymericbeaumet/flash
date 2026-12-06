//! Pure formatting and candidate-row construction for `flash-plugin-processes`.
//! Zero `unsafe`.

use std::collections::{BTreeMap, HashMap};

use flash_plugin::{Item, ItemBuilder, ItemIcon, ItemVariant, RunningApplication, SubmitVariant};

pub const SOURCE_NAME: &str = "processes.processes";
pub const MIN_TOP_COUNT: usize = 1;
pub const MAX_TOP_COUNT: usize = 20;
const NAME_WIDTH: usize = 15;
const LABEL_WIDTH: usize = 14;
const HELPER_NAME_WIDTH: usize = 24;
const HELPER_ROWS: usize = 5;
const MAX_GROUP_MEMBERS: usize = 64;
const MAX_CONFIRM_NAME_BYTES: usize = 160;

#[derive(Clone, Debug)]
pub struct SampledProcess {
    pub pid: i32,
    pub name: String,
    pub cpu_percent: f64,
    pub resident_bytes: u64,
    pub start_abstime: u64,
}

#[derive(Clone, Debug)]
pub struct ProcessTreeMetrics {
    pub name: String,
    pub cpu_percent: f64,
    pub resident_bytes: u64,
    pub process_count: usize,
    pub thread_count: i64,
    pub socket_count: i64,
    pub uptime_seconds: u64,
    pub disk_read_bytes: u64,
    pub disk_write_bytes: u64,
    pub descendants: Vec<SampledProcess>,
}

#[derive(Clone, Debug, Default)]
pub struct AppMetadata {
    pub name: String,
    pub version: String,
    pub bundle_path: String,
    pub executable_path: String,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum TopKind {
    Cpu,
    Memory,
}

pub fn one_line(text: &str) -> String {
    text.chars()
        .map(|ch| {
            if ch == '\u{2028}' || ch == '\u{2029}' || ch.is_control() {
                '?'
            } else {
                ch
            }
        })
        .collect()
}

pub fn escaped(text: &str) -> String {
    text.replace('#', "##")
}

fn cell_name(process: &SampledProcess, width: usize) -> String {
    let clean = one_line(process.name.trim());
    let base = if clean.is_empty() {
        format!("[{}]", process.pid)
    } else {
        clean
    };
    let chars: Vec<char> = base.chars().collect();
    if chars.len() <= width {
        base
    } else {
        let mut s: String = chars[..width.saturating_sub(1)].iter().collect();
        s.push('…');
        s
    }
}

fn right_pad(text: &str, width: usize) -> String {
    let count = text.chars().count();
    let pad = width.saturating_sub(count);
    format!("{text}{}", " ".repeat(pad))
}

fn left_pad(text: &str, width: usize) -> String {
    let count = text.chars().count();
    let pad = width.saturating_sub(count);
    format!("{}{text}", " ".repeat(pad))
}

pub fn bytes_iec(bytes: u64) -> String {
    const UNITS: [&str; 6] = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"];
    let mut value = bytes as f64;
    let mut unit = 0usize;
    while value >= 1024.0 && unit < UNITS.len() - 1 {
        value /= 1024.0;
        unit += 1;
    }
    if unit == 0 || value >= 10.0 {
        format!("{value:.0} {}", UNITS[unit])
    } else {
        format!("{value:.1} {}", UNITS[unit])
    }
}

pub fn duration_uptime(seconds: u64) -> String {
    let days = seconds / 86_400;
    let hours = (seconds % 86_400) / 3_600;
    let minutes = (seconds % 3_600) / 60;
    if days > 0 {
        format!("{days}d {hours}h")
    } else if hours > 0 {
        format!("{hours}h {minutes}m")
    } else if minutes > 0 {
        format!("{minutes}m")
    } else {
        format!("{seconds}s")
    }
}

pub fn format_top_table(kind: TopKind, processes: &[SampledProcess], count: usize) -> String {
    if processes.is_empty() {
        return String::new();
    }
    let limit = count.clamp(MIN_TOP_COUNT, MAX_TOP_COUNT);
    let mut sorted = processes.to_vec();
    sorted.sort_by(|lhs, rhs| {
        let primary = match kind {
            TopKind::Cpu => rhs.cpu_percent.total_cmp(&lhs.cpu_percent),
            TopKind::Memory => rhs.resident_bytes.cmp(&lhs.resident_bytes),
        };
        primary
            .then_with(|| lhs.name.as_bytes().cmp(rhs.name.as_bytes()))
            .then_with(|| lhs.pid.cmp(&rhs.pid))
    });
    let slice = &sorted[..sorted.len().min(limit)];
    let figures: Vec<String> = slice
        .iter()
        .map(|proc| match kind {
            TopKind::Cpu => format!("{:.1}%", proc.cpu_percent.max(0.0)),
            TopKind::Memory => bytes_iec(proc.resident_bytes),
        })
        .collect();
    let floor_width = if kind == TopKind::Cpu { 6 } else { 8 };
    let figure_width = figures
        .iter()
        .map(|f| f.chars().count())
        .max()
        .unwrap_or(floor_width)
        .max(floor_width);
    let lines: Vec<String> = slice
        .iter()
        .zip(figures.iter())
        .map(|(proc, figure)| {
            let name = right_pad(&cell_name(proc, NAME_WIDTH), NAME_WIDTH);
            let fig = left_pad(figure, figure_width);
            format!("{name}  {fig}")
        })
        .collect();
    escaped(&lines.join("\n"))
}

pub fn focused_placeholder(pid: i32, bundle_id: &str, state: &str) -> String {
    let bundle = if bundle_id.trim().is_empty() {
        "Unavailable"
    } else {
        bundle_id.trim()
    };
    let lines = [
        format!("{}{}", right_pad("Bundle", LABEL_WIDTH), one_line(bundle)),
        format!("{}{pid}", right_pad("PID", LABEL_WIDTH)),
        state.to_owned(),
    ];
    escaped(&lines.join("\n"))
}

pub fn format_focused_details(
    pid: i32,
    bundle_id: &str,
    tree: &ProcessTreeMetrics,
    metadata: &AppMetadata,
    physical_memory: u64,
) -> String {
    let heading = |title: &str| format!("#[bold]{}#[nobold]", escaped(&one_line(title)));
    let row = |label: &str, value: &str| {
        escaped(&format!(
            "{}{}",
            right_pad(label, LABEL_WIDTH),
            one_line(value)
        ))
    };

    let memory_percent = (tree.resident_bytes as f64) / (physical_memory.max(1) as f64) * 100.0;
    let title = if metadata.name.is_empty() {
        tree.name.as_str()
    } else {
        metadata.name.as_str()
    };
    let bundle = if bundle_id.trim().is_empty() {
        "Unavailable"
    } else {
        bundle_id.trim()
    };

    let mut sections = Vec::new();

    let mut identity = vec![heading(title)];
    if !metadata.version.is_empty() {
        identity.push(row("Version", &metadata.version));
    }
    identity.push(row("Bundle", bundle));
    identity.push(row("PID", &pid.to_string()));
    sections.push(identity.join("\n"));

    let resources = [
        heading("Resources · app + descendants"),
        row(
            "CPU",
            &format!("{:.1}% · 100% = 1 core", tree.cpu_percent.max(0.0)),
        ),
        row(
            "Memory",
            &format!(
                "{} ({memory_percent:.1}% of RAM)",
                bytes_iec(tree.resident_bytes)
            ),
        ),
        row(
            "Processes",
            &format!("{} · {} threads", tree.process_count, tree.thread_count),
        ),
        row("Sockets", &tree.socket_count.to_string()),
        row(
            "Running",
            &format!("{} · main process", duration_uptime(tree.uptime_seconds)),
        ),
        row(
            "Disk read",
            &format!("{} cumulative", bytes_iec(tree.disk_read_bytes)),
        ),
        row(
            "Disk written",
            &format!("{} cumulative", bytes_iec(tree.disk_write_bytes)),
        ),
    ];
    sections.push(resources.join("\n"));

    if !tree.descendants.is_empty() {
        let mut sorted_helpers = tree.descendants.clone();
        sorted_helpers.sort_by(|lhs, rhs| {
            rhs.cpu_percent
                .total_cmp(&lhs.cpu_percent)
                .then_with(|| rhs.resident_bytes.cmp(&lhs.resident_bytes))
                .then_with(|| lhs.pid.cmp(&rhs.pid))
        });
        let top_helpers = &sorted_helpers[..sorted_helpers.len().min(HELPER_ROWS)];
        let mut helper_lines = vec![heading(&format!(
            "Busiest helpers · {} of {}",
            top_helpers.len(),
            tree.descendants.len()
        ))];
        let header = format!(
            "{}{} {} {}",
            right_pad("Process", HELPER_NAME_WIDTH),
            left_pad("PID", 7),
            left_pad("CPU", 8),
            left_pad("Memory", 10)
        );
        helper_lines.push(escaped(&header));
        for helper in top_helpers {
            let name = right_pad(&cell_name(helper, HELPER_NAME_WIDTH), HELPER_NAME_WIDTH);
            let pid_text = left_pad(&helper.pid.to_string(), 7);
            let cpu_text = left_pad(&format!("{:.1}%", helper.cpu_percent.max(0.0)), 8);
            let mem_text = left_pad(&bytes_iec(helper.resident_bytes), 10);
            helper_lines.push(escaped(&format!("{name}{pid_text} {cpu_text} {mem_text}")));
        }
        sections.push(helper_lines.join("\n"));
    }

    if !metadata.bundle_path.is_empty() || !metadata.executable_path.is_empty() {
        let mut app_lines = vec![heading("Application")];
        if !metadata.bundle_path.is_empty() {
            app_lines.push(row("Bundle path", &metadata.bundle_path));
        }
        if !metadata.executable_path.is_empty() {
            app_lines.push(row("Executable", &metadata.executable_path));
        }
        sections.push(app_lines.join("\n"));
    }

    sections.join("\n\n")
}

fn confirm_label(raw: &str) -> String {
    let clean = one_line(raw.trim());
    if clean.len() <= MAX_CONFIRM_NAME_BYTES {
        return clean;
    }
    let mut end = 0;
    for (idx, ch) in clean.char_indices() {
        if idx + ch.len_utf8() > MAX_CONFIRM_NAME_BYTES {
            break;
        }
        end = idx + ch.len_utf8();
    }
    format!("{}…", &clean[..end])
}

pub fn build_candidate_rows(
    processes: &[SampledProcess],
    running_apps: &[RunningApplication],
    parent_app_by_pid: &HashMap<i32, RunningApplication>,
    host_pid: i32,
) -> Vec<Item> {
    let eligible: Vec<&SampledProcess> = processes
        .iter()
        .filter(|p| p.pid > 1 && p.pid != host_pid)
        .collect();
    let mut app_by_pid: HashMap<i32, &RunningApplication> = HashMap::new();
    for app in running_apps {
        app_by_pid.entry(app.pid).or_insert(app);
    }

    let mut gui_apps: Vec<(&SampledProcess, &RunningApplication)> = Vec::new();
    let mut others: Vec<&SampledProcess> = Vec::new();
    for &proc in &eligible {
        if let Some(&app) = app_by_pid.get(&proc.pid) {
            gui_apps.push((proc, app));
        } else {
            others.push(proc);
        }
    }

    let mut groups_map: BTreeMap<String, (String, Vec<&SampledProcess>)> = BTreeMap::new();
    for &proc in &eligible {
        let trimmed = proc.name.trim();
        if trimmed.is_empty() {
            continue;
        }
        let key = trimmed.to_ascii_lowercase();
        let entry = groups_map
            .entry(key)
            .or_insert_with(|| (trimmed.to_owned(), Vec::new()));
        if entry.1.len() < MAX_GROUP_MEMBERS {
            entry.1.push(proc);
        }
    }

    gui_apps.sort_by(|(pa, aa), (pb, ab)| {
        pb.cpu_percent
            .total_cmp(&pa.cpu_percent)
            .then_with(|| pb.resident_bytes.cmp(&pa.resident_bytes))
            .then_with(|| {
                let na = if aa.localized_name.trim().is_empty() {
                    pa.name.as_str()
                } else {
                    aa.localized_name.as_str()
                };
                let nb = if ab.localized_name.trim().is_empty() {
                    pb.name.as_str()
                } else {
                    ab.localized_name.as_str()
                };
                na.to_ascii_lowercase().cmp(&nb.to_ascii_lowercase())
            })
            .then_with(|| pa.pid.cmp(&pb.pid))
    });

    let mut groups: Vec<(String, Vec<&SampledProcess>, f64, u64)> = groups_map
        .into_values()
        .filter(|(_, members)| members.len() >= 2)
        .map(|(name, mut members)| {
            members.sort_by_key(|m| m.pid);
            let total_cpu: f64 = members.iter().map(|m| m.cpu_percent.max(0.0)).sum();
            let total_mem: u64 = members.iter().map(|m| m.resident_bytes).sum();
            (name, members, total_cpu, total_mem)
        })
        .collect();
    groups.sort_by(|a, b| {
        b.2.total_cmp(&a.2)
            .then_with(|| b.3.cmp(&a.3))
            .then_with(|| a.0.to_ascii_lowercase().cmp(&b.0.to_ascii_lowercase()))
    });

    others.sort_by(|a, b| {
        b.cpu_percent
            .total_cmp(&a.cpu_percent)
            .then_with(|| b.resident_bytes.cmp(&a.resident_bytes))
            .then_with(|| {
                a.name
                    .to_ascii_lowercase()
                    .cmp(&b.name.to_ascii_lowercase())
            })
            .then_with(|| a.pid.cmp(&b.pid))
    });

    let mut rows = Vec::with_capacity(gui_apps.len() + groups.len() + others.len());
    let mut order = 0u32;

    // Tier 1: GUI apps
    for (proc, app) in gui_apps {
        let title = if !app.localized_name.trim().is_empty() {
            app.localized_name.trim().to_owned()
        } else if !proc.name.trim().is_empty() {
            proc.name.trim().to_owned()
        } else {
            format!("[{}]", proc.pid)
        };
        let label = confirm_label(&title);
        let subtitle = format!(
            "App · pid {} · {:.1}% CPU · {}",
            proc.pid,
            proc.cpu_percent.max(0.0),
            bytes_iec(proc.resident_bytes)
        );
        let mut aliases = vec![proc.pid.to_string()];
        if !proc.name.trim().is_empty() && !aliases.iter().any(|a| a == proc.name.trim()) {
            aliases.push(proc.name.trim().to_owned());
        }
        if !app.bundle_id.trim().is_empty() && !aliases.iter().any(|a| a == app.bundle_id.trim()) {
            aliases.push(app.bundle_id.trim().to_owned());
        }
        let icon = if !app.bundle_id.trim().is_empty() {
            ItemIcon::Bundle {
                bundle_id: app.bundle_id.trim().to_owned(),
                fallback_scheme: None,
            }
        } else {
            ItemIcon::Pid {
                pid: proc.pid,
                gui_only: Some(true),
            }
        };
        let mut builder =
            ItemBuilder::new(format!("proc:{}:{}", proc.pid, proc.start_abstime), &title)
                .source(SOURCE_NAME)
                .kind("process")
                .subtitle(subtitle)
                .aliases(aliases)
                .payload(format!("{}:{}", proc.pid, proc.start_abstime))
                .finishes_command(true)
                .order(order)
                .icon(icon)
                .confirm(format!("Kill {label} (pid {})?", proc.pid))
                .variant(
                    SubmitVariant::Shift,
                    ItemVariant {
                        confirm: Some(format!(
                            "Force kill {label} (pid {}) with SIGKILL?",
                            proc.pid
                        )),
                        effect: None,
                        payload: None,
                    },
                )
                .variant(
                    SubmitVariant::Option,
                    ItemVariant {
                        confirm: Some(format!(
                            "Kill {label} (pid {}) and its child processes?",
                            proc.pid
                        )),
                        effect: None,
                        payload: None,
                    },
                );
        if !app.bundle_id.trim().is_empty() {
            builder = builder.bundle_id(app.bundle_id.trim());
        }
        rows.push(builder.build());
        order += 1;
    }

    // Tier 2: Multi-process groups
    for (name, members, total_cpu, total_mem) in groups {
        let count = members.len();
        let label = confirm_label(&name);
        let title = format!("{name} (all {count} processes)");
        let pid_preview = if count <= 3 {
            members
                .iter()
                .map(|m| m.pid.to_string())
                .collect::<Vec<_>>()
                .join(", ")
        } else {
            format!(
                "{}, {}, {}…",
                members[0].pid, members[1].pid, members[2].pid
            )
        };
        let subtitle = format!(
            "pids {pid_preview} · {total_cpu:.1}% CPU · {}",
            bytes_iec(total_mem)
        );
        let mut aliases = vec!["all".to_owned(), "pkill".to_owned()];
        for m in &members {
            aliases.push(m.pid.to_string());
        }
        let payload = format!(
            "group:{}",
            members
                .iter()
                .map(|m| format!("{}:{}", m.pid, m.start_abstime))
                .collect::<Vec<_>>()
                .join(",")
        );
        rows.push(
            ItemBuilder::new(format!("proc-group:{}", name.to_ascii_lowercase()), title)
                .source(SOURCE_NAME)
                .kind("process")
                .subtitle(subtitle)
                .aliases(aliases)
                .payload(payload)
                .finishes_command(true)
                .order(order)
                .confirm(format!("Kill all {count} {label} processes?"))
                .variant(
                    SubmitVariant::Shift,
                    ItemVariant {
                        confirm: Some(format!(
                            "Force kill all {count} {label} processes with SIGKILL?"
                        )),
                        effect: None,
                        payload: None,
                    },
                )
                .build(),
        );
        order += 1;
    }

    // Tier 3: Other processes
    for proc in others {
        let title = if proc.name.trim().is_empty() {
            format!("[{}]", proc.pid)
        } else {
            proc.name.trim().to_owned()
        };
        let label = confirm_label(&title);
        let subtitle = format!(
            "pid {} · {:.1}% CPU · {}",
            proc.pid,
            proc.cpu_percent.max(0.0),
            bytes_iec(proc.resident_bytes)
        );
        let mut aliases = vec![proc.pid.to_string()];
        if let Some(parent) = parent_app_by_pid.get(&proc.pid) {
            if !parent.localized_name.trim().is_empty() {
                aliases.push(parent.localized_name.trim().to_owned());
            }
            if !parent.bundle_id.trim().is_empty() {
                aliases.push(parent.bundle_id.trim().to_owned());
            }
        }
        rows.push(
            ItemBuilder::new(format!("proc:{}:{}", proc.pid, proc.start_abstime), &title)
                .source(SOURCE_NAME)
                .kind("process")
                .subtitle(subtitle)
                .aliases(aliases)
                .payload(format!("{}:{}", proc.pid, proc.start_abstime))
                .finishes_command(true)
                .order(order)
                .icon(ItemIcon::Pid {
                    pid: proc.pid,
                    gui_only: Some(true),
                })
                .confirm(format!("Kill {label} (pid {})?", proc.pid))
                .variant(
                    SubmitVariant::Shift,
                    ItemVariant {
                        confirm: Some(format!(
                            "Force kill {label} (pid {}) with SIGKILL?",
                            proc.pid
                        )),
                        effect: None,
                        payload: None,
                    },
                )
                .variant(
                    SubmitVariant::Option,
                    ItemVariant {
                        confirm: Some(format!(
                            "Kill {label} (pid {}) and its child processes?",
                            proc.pid
                        )),
                        effect: None,
                        payload: None,
                    },
                )
                .build(),
        );
        order += 1;
    }

    rows
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_bytes_uptime_and_top_tables() {
        assert_eq!(bytes_iec(512), "512 B");
        assert_eq!(bytes_iec(2048), "2.0 KiB");
        assert_eq!(bytes_iec(15 * 1024 * 1024), "15 MiB");
        assert_eq!(duration_uptime(45), "45s");
        assert_eq!(duration_uptime(3_700), "1h 1m");
        assert_eq!(duration_uptime(90_000), "1d 1h");

        let table = format_top_table(
            TopKind::Cpu,
            &[SampledProcess {
                pid: 10,
                name: "a#b".into(),
                cpu_percent: 12.34,
                resident_bytes: 1024,
                start_abstime: 1,
            }],
            5,
        );
        assert_eq!(table, "a##b               12.3%");
    }

    #[test]
    fn builds_three_tier_rows_excluding_host_and_pid_1() {
        let procs = vec![
            SampledProcess {
                pid: 1,
                name: "launchd".into(),
                cpu_percent: 0.0,
                resident_bytes: 100,
                start_abstime: 1,
            },
            SampledProcess {
                pid: 99,
                name: "flash".into(),
                cpu_percent: 0.1,
                resident_bytes: 100,
                start_abstime: 2,
            },
            SampledProcess {
                pid: 100,
                name: "Safari".into(),
                cpu_percent: 5.0,
                resident_bytes: 10_000,
                start_abstime: 10,
            },
            SampledProcess {
                pid: 200,
                name: "worker".into(),
                cpu_percent: 2.0,
                resident_bytes: 5_000,
                start_abstime: 20,
            },
            SampledProcess {
                pid: 201,
                name: "worker".into(),
                cpu_percent: 3.0,
                resident_bytes: 6_000,
                start_abstime: 21,
            },
        ];
        let apps = vec![RunningApplication {
            pid: 100,
            bundle_id: "com.apple.Safari".into(),
            localized_name: "Safari".into(),
        }];
        let rows = build_candidate_rows(&procs, &apps, &HashMap::new(), 99);
        assert_eq!(rows.len(), 4);
        assert_eq!(rows[0].title, "Safari");
        assert_eq!(rows[1].title, "worker (all 2 processes)");
        assert_eq!(rows[2].title, "worker");
    }
}
