//! Standalone sandboxed zero-unsafe `media` plugin: output volume/mute,
//! CoreAudio input/output device listing & selection (`host.audio`), and
//! `media status` now-playing reporting (`host.ae` `media_now_playing`).

use flash_plugin::{
    Alert, CallCtx, Context, HostAeParams, HostAudioDevice, HostAudioVolumeReply, PerformOutcome,
    PerformParams, Plugin,
};

const VOLUME_TICKS: i32 = 16;
const NOW_PLAYING_TIMEOUT_MS: u32 = 8_000;

#[derive(Clone, Copy)]
pub struct Player {
    pub name: &'static str,
    pub bundle_id: &'static str,
    pub has_artist: bool,
}

pub const PLAYERS: &[Player] = &[
    Player {
        name: "Spotify",
        bundle_id: "com.spotify.client",
        has_artist: true,
    },
    Player {
        name: "Music",
        bundle_id: "com.apple.Music",
        has_artist: true,
    },
    Player {
        name: "TV",
        bundle_id: "com.apple.TV",
        has_artist: false,
    },
    Player {
        name: "Podcasts",
        bundle_id: "com.apple.podcasts",
        has_artist: false,
    },
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NowPlaying {
    pub state: String,
    pub track: String,
}

#[derive(Default)]
pub struct MediaPlugin;

impl Plugin for MediaPlugin {
    fn id(&self) -> &'static str {
        "media"
    }

    async fn perform(&self, call: CallCtx, req: PerformParams) -> PerformOutcome {
        let PerformParams::Command {
            command,
            subcommand,
            args,
            count,
            ..
        } = req
        else {
            return PerformOutcome::unhandled();
        };

        let full_name = format!("{command} {subcommand}");
        let ctx = call.ctx();
        let count_i32 = i32::try_from(count.unwrap_or(1))
            .unwrap_or(1)
            .clamp(1, VOLUME_TICKS);

        match full_name.as_str() {
            "volume up" => step_volume(ctx, count_i32).await,
            "volume down" => step_volume(ctx, -count_i32).await,
            "volume set" => set_volume(ctx, &args).await,
            "volume mute" => match ctx.host().audio_toggle_mute().await {
                Ok(_) => PerformOutcome::ok(),
                Err(error) => PerformOutcome::fail(error.0),
            },
            "audio input" => handle_audio(ctx, "input", &full_name, &args).await,
            "audio output" => handle_audio(ctx, "output", &full_name, &args).await,
            "media status" => handle_status(ctx).await,
            _ => PerformOutcome::fail(format!("unknown command: {full_name}")),
        }
    }
}

async fn step_volume(ctx: &Context, ticks: i32) -> PerformOutcome {
    match ctx.host().audio_step_volume(ticks).await {
        Ok(reply) => volume_alert_outcome(reply.percent),
        Err(error) => PerformOutcome::fail(error.0),
    }
}

fn volume_alert_outcome(percent: i32) -> PerformOutcome {
    let text = format!("{percent}%");
    PerformOutcome::ok()
        .message(format!("volume {text}"))
        .alert(Alert::value("volume", text).widest_value("100%"))
}

pub fn volume_tick_delta(current_percent: i32, target_percent: i32) -> i32 {
    let current_tick = (current_percent.clamp(0, 100) * VOLUME_TICKS + 50) / 100;
    let target_tick = (target_percent.clamp(0, 100) * VOLUME_TICKS + 50) / 100;
    target_tick - current_tick
}

async fn set_volume(ctx: &Context, args: &[String]) -> PerformOutcome {
    let Some(raw) = option_value("percent", args) else {
        return PerformOutcome::fail("usage: volume set --percent=<0..100>");
    };
    let Ok(target) = raw.trim().parse::<i32>() else {
        return PerformOutcome::fail("volume set --percent must be an integer between 0 and 100");
    };
    if !(0..=100).contains(&target) {
        return PerformOutcome::fail("volume set --percent must be between 0 and 100");
    }
    let current = match ctx.host().audio_output_volume().await {
        Ok(reply) => reply,
        Err(error) => return PerformOutcome::fail(error.0),
    };
    let delta = volume_tick_delta(current.percent, target);
    if delta == 0 {
        if current.muted {
            let _ = ctx.host().audio_toggle_mute().await;
        }
        return volume_alert_outcome(current.percent);
    }
    step_volume(ctx, delta).await
}

pub fn cycle_device<'a>(
    devices: &'a [HostAudioDevice],
    direction: &str,
    step: isize,
) -> Result<&'a HostAudioDevice, String> {
    if devices.is_empty() {
        return Err(format!("no audio {direction} devices"));
    }
    let len = devices.len() as isize;
    let current = devices.iter().position(|d| d.is_default).unwrap_or(0) as isize;
    let next = (current + step).rem_euclid(len) as usize;
    Ok(&devices[next])
}

async fn handle_audio(
    ctx: &Context,
    direction: &str,
    full_name: &str,
    args: &[String],
) -> PerformOutcome {
    let device_arg = option_value("device", args);
    let next_flag = has_flag("next", args);
    let prev_flag = has_flag("previous", args);
    let mode_count =
        usize::from(device_arg.is_some()) + usize::from(next_flag) + usize::from(prev_flag);
    if mode_count > 1 {
        return PerformOutcome::fail(format!(
            "usage: {full_name} [--device=<name or UID> | --next | --previous]"
        ));
    }

    if next_flag || prev_flag {
        let list = match ctx.host().audio_list(direction).await {
            Ok(list) => list,
            Err(error) => return PerformOutcome::fail(error.0),
        };
        let step = if next_flag { 1 } else { -1 };
        let chosen = match cycle_device(&list, direction, step) {
            Ok(device) => device,
            Err(msg) => return PerformOutcome::fail(msg),
        };
        return match ctx.host().audio_select(direction, &chosen.uid).await {
            Ok(()) => PerformOutcome::ok()
                .message(format!("{direction} device: {}", chosen.name))
                .alert(Alert::value(
                    format!("audio {direction}"),
                    chosen.name.clone(),
                )),
            Err(error) => PerformOutcome::fail(error.0),
        };
    }

    if let Some(raw) = device_arg {
        let query = raw.trim();
        if query.is_empty() {
            return PerformOutcome::fail(format!(
                "usage: {full_name} [--device=<name or UID> | --next | --previous]"
            ));
        }
        let list = match ctx.host().audio_list(direction).await {
            Ok(list) => list,
            Err(error) => return PerformOutcome::fail(error.0),
        };
        let matched = match match_device(query, &list) {
            Ok(device) => device,
            Err(msg) => return PerformOutcome::fail(msg),
        };
        return match ctx.host().audio_select(direction, &matched.uid).await {
            Ok(()) => PerformOutcome::ok().message(format!("{direction} device: {}", matched.name)),
            Err(error) => PerformOutcome::fail(error.0),
        };
    }

    match ctx.host().audio_list(direction).await {
        Ok(list) => PerformOutcome::ok().message(format_devices(&list, direction)),
        Err(error) => PerformOutcome::fail(error.0),
    }
}

async fn handle_status(ctx: &Context) -> PerformOutcome {
    let running_bundles: Vec<String> = ctx
        .running_applications()
        .into_iter()
        .map(|app| app.bundle_id)
        .collect();
    let running: Vec<Player> = PLAYERS
        .iter()
        .copied()
        .filter(|p| running_bundles.iter().any(|b| b == p.bundle_id))
        .collect();

    let mut tasks = Vec::with_capacity(running.len());
    for player in running {
        let ctx_clone = ctx.clone();
        tasks.push(tokio::spawn(async move {
            let output = ctx_clone
                .host()
                .ae(HostAeParams::MediaNowPlaying {
                    bundle_id: player.bundle_id.to_owned(),
                    artist: player.has_artist,
                    timeout_ms: Some(NOW_PLAYING_TIMEOUT_MS),
                })
                .await
                .ok();
            let parsed = output.as_deref().and_then(parse_now_playing);
            (player, parsed)
        }));
    }

    let volume = ctx.host().audio_output_volume().await.ok();
    let mut answers = Vec::with_capacity(tasks.len());
    for task in tasks {
        if let Ok(entry) = task.await {
            answers.push(entry);
        }
    }
    PerformOutcome::ok().message(format_status(&answers, volume.as_ref()))
}

pub fn format_devices(devices: &[HostAudioDevice], direction: &str) -> String {
    if devices.is_empty() {
        return format!("no audio {direction} devices");
    }
    devices
        .iter()
        .map(|device| {
            let mark = if device.is_default { "*" } else { " " };
            format!("{mark} {} [{}]", device.name, device.uid)
        })
        .collect::<Vec<_>>()
        .join("\n")
}

pub fn match_device<'a>(
    query: &str,
    devices: &'a [HostAudioDevice],
) -> Result<&'a HostAudioDevice, String> {
    if let Some(by_uid) = devices.iter().find(|d| d.uid == query) {
        return Ok(by_uid);
    }
    let by_name: Vec<&HostAudioDevice> = devices.iter().filter(|d| d.name == query).collect();
    match by_name.as_slice() {
        [single] => Ok(single),
        [] => Err(format!("audio device not found: {query}")),
        _ => Err(format!(
            "audio device name is ambiguous, use its UID: {query}"
        )),
    }
}

fn has_flag(name: &str, args: &[String]) -> bool {
    let bare = format!("--{name}");
    let truthy = format!("--{name}=true");
    args.iter().any(|arg| arg == &bare || arg == &truthy)
}

fn option_value<'a>(name: &str, args: &'a [String]) -> Option<&'a str> {
    let prefix = format!("--{name}=");
    let mut result = None;
    for arg in args {
        if let Some(rest) = arg.strip_prefix(&prefix) {
            result = Some(rest);
        }
    }
    result
}

pub fn parse_now_playing(output: &str) -> Option<NowPlaying> {
    let mut parts = output.splitn(2, '\n');
    let state = parts.next().unwrap_or("").trim().to_ascii_lowercase();
    if state.is_empty() {
        return None;
    }
    let track = parts.next().unwrap_or("").trim().to_owned();
    Some(NowPlaying { state, track })
}

pub fn format_status(
    answers: &[(Player, Option<NowPlaying>)],
    volume: Option<&HostAudioVolumeReply>,
) -> String {
    let mut lines = Vec::new();
    if answers.is_empty() {
        lines.push("no media app is running".to_owned());
    } else {
        for (player, playing) in answers {
            let state = playing
                .as_ref()
                .map(|p| p.state.as_str())
                .unwrap_or("unknown");
            if let Some(track) = playing
                .as_ref()
                .map(|p| p.track.as_str())
                .filter(|t| !t.is_empty())
            {
                lines.push(format!("{} [{state}]: {track}", player.name));
            } else {
                lines.push(format!("{} [{state}]", player.name));
            }
        }
    }
    if let Some(vol) = volume {
        let suffix = if vol.muted { " (muted)" } else { "" };
        lines.push(format!("volume {}%{suffix}", vol.percent));
    }
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_and_matches_devices() {
        let devices = vec![
            HostAudioDevice {
                uid: "uid-1".into(),
                name: "Speakers".into(),
                is_default: true,
            },
            HostAudioDevice {
                uid: "uid-2".into(),
                name: "Headphones".into(),
                is_default: false,
            },
        ];
        assert_eq!(
            format_devices(&devices, "output"),
            "* Speakers [uid-1]\n  Headphones [uid-2]"
        );
        assert_eq!(format_devices(&[], "input"), "no audio input devices");
        assert_eq!(match_device("uid-2", &devices).unwrap().name, "Headphones");
        assert_eq!(match_device("Speakers", &devices).unwrap().uid, "uid-1");
        assert!(
            match_device("missing", &devices)
                .unwrap_err()
                .contains("not found")
        );
    }

    #[test]
    fn parses_and_formats_now_playing_status() {
        let parsed = parse_now_playing("playing\nSong — Artist").unwrap();
        assert_eq!(parsed.state, "playing");
        assert_eq!(parsed.track, "Song — Artist");
        let text = format_status(
            &[(PLAYERS[0], Some(parsed))],
            Some(&HostAudioVolumeReply {
                percent: 45,
                muted: true,
            }),
        );
        assert_eq!(text, "Spotify [playing]: Song — Artist\nvolume 45% (muted)");
        assert_eq!(format_status(&[], None), "no media app is running");
    }

    #[test]
    fn cycles_devices_and_computes_volume_tick_delta() {
        let devices = vec![
            HostAudioDevice {
                uid: "uid-1".into(),
                name: "Speakers".into(),
                is_default: false,
            },
            HostAudioDevice {
                uid: "uid-2".into(),
                name: "Headphones".into(),
                is_default: true,
            },
            HostAudioDevice {
                uid: "uid-3".into(),
                name: "Monitor".into(),
                is_default: false,
            },
        ];
        assert_eq!(cycle_device(&devices, "output", 1).unwrap().uid, "uid-3");
        assert_eq!(cycle_device(&devices, "output", -1).unwrap().uid, "uid-1");
        assert_eq!(cycle_device(&devices, "output", 2).unwrap().uid, "uid-1");
        assert!(cycle_device(&[], "input", 1).is_err());

        assert_eq!(volume_tick_delta(0, 50), 8);
        assert_eq!(volume_tick_delta(50, 50), 0);
        assert_eq!(volume_tick_delta(100, 25), -12);
        assert_eq!(volume_tick_delta(0, 100), 16);
    }
}
