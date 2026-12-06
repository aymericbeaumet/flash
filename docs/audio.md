# Audio devices

Flash can list and select the Mac's default microphone and speaker device.
Open the Flash command bar and run:

```text
:audio input
:audio output
:audio input --device=Studio Microphone
:audio output --device=Studio Speakers
:audio output --next
:audio input --previous
:volume set --percent=50
```

The list marks the current default with `*` and shows each device's UID. A
selection must match a device name or UID exactly. If names are duplicated,
use the UID; an unknown or ambiguous name is rejected.

Pass `--next` or `--previous` instead of `--device` to cycle through available
inputs or outputs (wrapping around) with a confirmation alert showing the new
device name.

The same commands work from a terminal and in a mapping:

```toml
[mode.all.mappings]
"cmd+alt+i" = ["flash", "audio", "input", "--device=Studio Microphone"]
"cmd+alt+o" = ["flash", "audio", "output", "--next"]
"cmd+alt+v" = ["flash", "volume", "set", "--percent=50"]
```

`flash audio input` and `flash audio output` without flags list the devices.
From a terminal they print the list, as `flash media status` prints what is
playing and `flash volume up` the new volume; from a mapping the list shows in
a banner.

Pass at most one of `--device=<name or UID>`, `--next`, or `--previous`.
`--device=` is never blank: Flash refuses anything else before the command
runs, in a mapping when the configuration loads (`flash config check`) and on
the command line and CLI.

`flash volume up` and `flash volume down` move one macOS volume-key tick, the
same 16 steps the keyboard uses between silence and full volume. A value
between ticks lands on the next tick, and the ends stay at 0% and 100%.

`flash volume set --percent=<0..100>` snaps to the nearest native 1/16 volume
step and unmutes when muted. Each step shows a centred alert with `volume`
above the percent for 3 seconds. A NORMAL count steps that many ticks in one
move, and `flash volume mute` toggles the output's mute.

Play, pause and skip are the function-row media keys:
`key system --key=media_play`, `media_next` and `media_previous`, which
HYPER binds to `8`, `9` and `7`. `flash media status` shows what Spotify,
Music, TV and Podcasts are playing, asking only the apps already running, and
the output volume; the first time it asks an app, macOS asks whether Flash may
control it. A player that does not answer within 8 seconds, or that you
refused, is listed as `unknown`.

## The media plugin

`volume`, `audio` and `media` are the commands of the bundled Seatbelt-sandboxed
`media` plugin (`flash-plugin-media`). It controls volume and audio devices
through Flash's `host.audio` RPC (`audio_devices` capability, serialized on
CoreAudio's background queue, never on the keyboard path) and queries running
players through Flash's `host.ae` `media_now_playing` fixed Apple Events
template (`apple_events` capability)
([plugin isolation](privacy.md#plugin-isolation)).
Omitting `media` from `[plugins] enabled` (`flash plugins disable --id=media`)
removes the seven commands; a mapping still
bound to one then runs nothing.
