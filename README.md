# flash [![CI](https://github.com/aymericbeaumet/flash/actions/workflows/ci.yml/badge.svg)](https://github.com/aymericbeaumet/flash/actions/workflows/ci.yml) [![Latest release](https://img.shields.io/github/v/release/aymericbeaumet/flash)](https://github.com/aymericbeaumet/flash/releases/latest) [![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**Your keyboard, all of macOS.**

Click macOS controls from your keyboard: press **⌘⇧Space**, type the label on
a button or link, and Flash clicks it. Like Vimium, across apps that expose
their controls to Accessibility — with an optional 100%-local Apple Vision OCR
fallback on the Neural Engine and a keyboard grid for canvases or opaque apps.
No browser extension is needed.

Flash is built as a **self-serve modular desktop**: start with a single hotkey
(just hints, or just local voice dictation, or just a status bar) and add a
Vim-like normal mode, Flashlight command bar with `!claude` / `!chatgpt`
prompting, window switching/tiling, a tmux-style status bar, desktop widgets,
or terminal popups whenever you want, all from one TOML file. Lazy
`FlashModule` loading means surfaces you do not configure stay completely
dormant at runtime.

One app covers the ground that usually takes a hint tool, a Vim layer, a
launcher, a local speech-to-text app, a window switcher/manager and a status
bar — and [the comparison](#how-it-compares) says honestly where the tools you
already use are better.

[Get started](docs/getting-started.md) · [Manual](https://aymericbeaumet.github.io/flash/) ·
[Compare tools](docs/comparison.md) · [Privacy](docs/privacy.md) ·
[Report a bug](https://github.com/aymericbeaumet/flash/issues/new/choose)

<p align="center">
  <img src="docs/assets/hints-calculator.gif" width="320" alt="Flash labels every button of Calculator; typing a label presses its button, here 7 × 6 = 42">
</p>

*Hints on Calculator: every button gets a label, and typing `O`, `C`, `X`
then `Y` presses 7, ×, 6 and =. The same hotkey labels the controls of any
app that exposes them to Accessibility.*

<!-- Recorded media, listed in docs/assets/README.md, goes here.
![Hints in Safari, System Settings and the Dock](docs/assets/hero.gif)

*Press the hotkey, labels appear on every link, button and field, type one and
it is clicked: the same keys in Safari, System Settings and the Dock.*
-->

Flash is free and open source (MIT), written in Swift with standalone zero-`unsafe`
Rust plugins. It needs macOS 13 or later on Intel or Apple Silicon and the
Accessibility permission (native local dictation and local Vision OCR fallback
use Apple Silicon / macOS 14+).

## Install

```sh
brew install --cask aymericbeaumet/tap/flash
```

The cask opens Flash once it is installed. Releases are not notarized yet,
so macOS first asks you to allow it: **System Settings → Privacy & Security →
Open Anyway**. Flash then opens the **Accessibility** pane; turn Flash on.
Open a Finder window, press **⌘⇧Space**, and type the label on a sidebar
folder to open it. Escape cancels the hints. Regular typing continues as
usual; normal mode is opt-in.

[Install and update](docs/install.md) covers the direct download from GitHub
Releases, the nightly cask, the `flash` command without Homebrew, updates and
uninstalling. Current builds are ad-hoc signed, so an update asks for
Accessibility again ([permissions after an update](docs/install.md#permissions-after-an-update)).

## First five minutes

**Only want keyboard clicks? You are already set.** Keep the starter hotkey
and skip the rest. If a control has no label, the [keyboard grid](docs/mouse-grid.md)
reaches its screen position; Flash can only label what an app exposes to
Accessibility. [Troubleshooting](docs/troubleshooting.md) covers missing
hints, shortcut conflicts and permissions after updates.

Flash wrote `~/.config/flash/flash.toml` with one mapping and, commented out,
the next three: the keyboard grid, search, and normal mode. Open it from the
menu-bar icon (**Open Configuration**), uncomment a shortcut, save.

Enable both NORMAL and INSERT shortcuts together: while NORMAL is on, keys you
have not mapped are swallowed rather than typed; pressing `i`, clicking an app
window physically or with `F`, clicking an input or terminal with `f`, or
running a typing-intent command (`/`, `t`, `gi`) hands the keyboard back to
INSERT, and your NORMAL shortcut (⌘⌃[ below) brings NORMAL back.

Escape cancels hints, else it is the app's own Escape (a popover or a dialog
closes); it does not leave NORMAL. Changes apply on save. Add entries to the
existing table instead of declaring `[mode.all.mappings]` again. Run
`flash help show` for this Mac's setup checklist.

```toml
[mode.all.mappings]
"cmd+shift+space" = ["flash", "mouse", "target"]                            # hints
"cmd+shift+alt+space" = ["flash", "mouse", "grid"]                          # keyboard grid
"cmd+ctrl+alt+space" = ["flash", "mode", "flashlight"]                      # search
"cmd+ctrl+[" = ["flash", "mode", "normal"]                                  # normal mode
"cmd+ctrl+i" = ["flash", "mode", "insert"]
```

[Getting started](docs/getting-started.md) continues from there: the status
bar, widgets, remapping defaults, plugins, and a table for people coming from
i3, sway or Hyprland with keynav, conky, polybar and rofi.
[Coming from macOS](docs/macos.md) walks through growing into Flash in five
gentle stages from everyday Mac shortcuts, [Coming from Vim](docs/vim.md) maps
Vim's modes, keys and ex commands onto NORMAL, and
[How Flash works](docs/concepts.md) names the pieces.

## What you get

<!-- Recorded media, listed in docs/assets/README.md, goes here.
![Normal mode in Firefox](docs/assets/normal-mode.gif)

*NORMAL mode in Firefox: `f` then a label clicks, `]t` changes tab, `ctrl+d`
scrolls, `/` opens Find and `i` switches to INSERT while you type.*
-->

- **3-primitive keyboard targeting (`f` / `s` / `F`).** `f` labels accessible
  buttons, links, tabs, and fields — with live `/` fuzzy search right inside
  the overlay, `Shift-Tab` cycling `app → screen → system` (Dock, menu bar,
  Notification Center), hover-then-rehint on `mf`, airtight occlusion filtering
  (Stage A modal scoping + Stage B 6-worker pre-display hit-testing), and
  optional 100%-local Apple Vision OCR fallback on the Neural Engine for opaque
  canvases and GPU apps. `s` jumps straight to any visible letter or (`Space`)
  word start. `F` opens the keyboard-shaped grid or bisect box.
- **Normal mode.** A persistent, Vim-like layer over all of macOS with clear
  `NORMAL · TEXT` feedback, polymorphic `v` (`HOLD` spatial drag outside text,
  `VISUAL` selection inside text), and per-app commands (`]t` switches tabs in
  browsers, Finder, or tmux; `ctrl+w h/j/k/l` moves seamlessly from tmux panes
  across OS windows).
- **Native local voice dictation.** Hardware-accelerated **Parakeet Ultra**
  (INT8 CoreML on Apple Neural Engine, ~100× real-time / ~46 ms per 5 s
  speech) + **Silero VAD** (`256 ms` chunker) + optional local Ollama
  (`ministral-3:8b`) bilingual EN/FR cleanup — reusing VoiceInk's local model
  directory with zero extra resident or floating window
  ([dictation](docs/dictation.md)).
- **Terminal hints.** The bundled `tmux`, `wezterm`, and `kitty` plugins label
  tmux panes (safe in copy-mode, zoomed panes, and popups), wrapped URLs, file
  paths, and status-bar tabs, plus direct WezTerm/Kitty screens and native AX
  link extraction in Terminal.app, Ghostty, and iTerm2.
- **Windows, switcher, scratchpad and tiling.** Universal Switcher (`:ls` /
  `window switch`) with hold-to-cycle, `Cmd+1..9` instant jump, and hint
  labels; single-key floating `scratchpad toggle`; unified `ctrl+w h/j/k/l`;
  full location marks (`m{x}` / `'{x}`) and window-level `ctrl+o`/`ctrl+i`
  jump-list; unified `[[window_rules]]`; and opt-in AeroSpace-style
  [tiling](docs/tiling.md).
- **flashlight + `!claude` & `!chatgpt`.** One command bar over apps (with app
  icons), browser tabs, tmux windows, open windows, clipboard history, emoji,
  inline math/currency answers, DuckDuckGo/Kagi bangs, `Cmd+1..9` instant jump,
  and direct **`!claude` / `!chatgpt` / `!cgpt`** desktop-app prompting —
  including seamless `Cmd+Space` → `!claude` → `Alt+Space` speak → `Return`
  voice-to-AI workflow ([flashlight](docs/flashlight.md)).
- **Status bar, widgets and popups.** tmux-format templates with meters,
  sparklines and shell jobs, fed by system plugins or any command; hover a
  segment for a terminal popup running btop, newsboat or calcurse.
- **Standalone Rust plugins.** Independent zero-`unsafe` Rust binaries built with
  `#[flash_plugin::main]` and `#[flash_plugin::commands]` (embedding verified
  `FLSHMETA` v1 manifest metadata), each running in its own Seatbelt-sandboxed
  OS process over a one-shot `AF_UNIX` binary Protocol v1 socket
  (`FLASH_PLUGIN_SOCK`, authenticated with `LOCAL_PEERPID`) while keeping the
  hardened runtime intact everywhere
  ([plugin performance](docs/plugin-performance.md)).

<!-- Recorded media, listed in docs/assets/README.md, goes here.
| | |
| --- | --- |
| ![Keyboard grid](docs/assets/grid.gif) | ![tmux hints](docs/assets/tmux-hints.png) |
| *The grid in an app with no Accessibility tree: one key zooms, the next clicks.* | *tmux: hints on panes, the URL and path in a `git log`, and the window tabs.* |
| ![flashlight](docs/assets/flashlight.png) | ![Status bar and widgets](docs/assets/statusbar-widgets.png) |
| *flashlight ranking browser tabs and tmux windows, with `1234 eur in usd` answered inline.* | *The bar from `docs/examples/statusbar` and two desktop widgets, drawn below every window.* |

![A terminal popup running btop under the CPU segment](docs/assets/popup-btop.png)

*Hovering the bar's CPU segment opens a popup: a real terminal running btop.*
-->

Everything reloads live when you save. There is no preferences window; the
state-aware menu-bar icon reflects live mode, dictation, and health status with
a dynamic quick-action menu (mode toggles, Flashlight, dictation, status bar,
configuration, Help & Inspector, Doctor, updates, Restart, and Quit).

## How it compares

Flash covers ground that usually takes several apps. Each line is one of
those areas, the tools people use for it, and a page that says honestly
where they are better and how to move over.

| Area | In Flash | Tools it compares with |
| --- | --- | --- |
| Clicking by keyboard | 3-primitive targeting (`f` + live `/` search + local Vision OCR fallback, `s` text/word jump, `F` grid/bisect), hover-then-rehint, drag, selection | [Neru](docs/alternatives/neru.md) · [Homerow](docs/alternatives/homerow.md) · [Shortcat](docs/alternatives/shortcat.md) · [Scoot](docs/alternatives/scoot.md) · [Vimac](docs/alternatives/vimac.md) · [Mouseless](docs/alternatives/mouseless.md) · [Wooshy](docs/alternatives/wooshy.md) · [Superkey](docs/alternatives/superkey.md) · [warpd](docs/alternatives/warpd.md) · [Neverclick](docs/alternatives/neverclick.md) · [mousemaster](docs/alternatives/mousemaster.md) |
| Voice dictation | Local Parakeet Ultra (CoreML ANE ~100× RT) + Silero VAD + optional local Ollama `ministral-3:8b`, direct Flashlight insertion | [VoiceInk](docs/alternatives/voiceink.md) · [Superwhisper](docs/alternatives/superwhisper.md) · [MacWhisper](docs/alternatives/macwhisper.md) · [Wispr Flow](docs/alternatives/wispr-flow.md) · [whisper.cpp](docs/alternatives/whisper-cpp.md) |
| Vim keys everywhere | NORMAL, INSERT, COMMAND and TERMINAL modes across every app | [Vimium](docs/alternatives/vimium.md) · [Surfingkeys](docs/alternatives/surfingkeys.md) · [Tridactyl](docs/alternatives/tridactyl.md) · [Vimium C](docs/alternatives/vimium-c.md) · [Vimari](docs/alternatives/vimari.md) · [kindaVim](docs/alternatives/kindavim.md) · [SketchyVim](docs/alternatives/sketchyvim.md) |
| Keyboard automation | Mappings to any command or executable, per app, and layers of your own (skhd modes, modal hotkeys) | [Hammerspoon](docs/alternatives/hammerspoon.md) · [Karabiner-Elements](docs/alternatives/karabiner-elements.md) · [skhd](docs/alternatives/skhd.md) · [Hyperkey](docs/alternatives/hyperkey.md) · [Leader Key](docs/alternatives/leader-key.md) · [Keyboard Maestro](docs/alternatives/keyboard-maestro.md) · [BetterTouchTool](docs/alternatives/bettertouchtool.md) |
| Search and launching | flashlight: apps with icons, tabs, windows, tmux, emoji, math, currency, `!claude`/`!chatgpt` desktop prompting, `Cmd+1..9` jump | [Raycast](docs/alternatives/raycast.md) · [Alfred](docs/alternatives/alfred.md) · [Spotlight](docs/alternatives/spotlight.md) · [LaunchBar](docs/alternatives/launchbar.md) · [Kando](docs/alternatives/kando.md) |
| Status bar | tmux-format templates fed by plugins, shell jobs and SwiftBar, xbar, i3blocks or waybar scripts | [SketchyBar](docs/alternatives/sketchybar.md) · [SwiftBar](docs/alternatives/swiftbar.md) · [xbar](docs/alternatives/xbar.md) · [Ice](docs/alternatives/ice.md) · [Bartender](docs/alternatives/bartender.md) · [Hidden Bar](docs/alternatives/hidden-bar.md) · [MeetingBar](docs/alternatives/meetingbar.md) · [Itsycal](docs/alternatives/itsycal.md) |
| Desktop widgets | The same templates, drawn below your windows | [Übersicht](docs/alternatives/uebersicht.md) · [conky](docs/alternatives/conky.md) |
| Terminal popups | Any TUI in a real PTY under a bar segment | None; Flash shows btop, newsboat or calcurse instead of rebuilding them |
| System monitoring | Bar values and widgets, thresholds that raise an alert, btop in a popup; no temperature or fan sensors | [iStat Menus](docs/alternatives/istat-menus.md) · [Stats](docs/alternatives/stats.md) · [iStatistica](docs/alternatives/istatistica.md) · [TG Pro](docs/alternatives/tg-pro.md) · [eul](docs/alternatives/eul.md) · [MenuMeters](docs/alternatives/menumeters.md) · [btop](docs/alternatives/btop.md) · [htop](docs/alternatives/htop.md) · [Activity Monitor](docs/alternatives/activity-monitor.md) · [Glances](docs/alternatives/glances.md) · [Netdata](docs/alternatives/netdata.md) · [coconutBattery](docs/alternatives/coconutbattery.md) · [AlDente](docs/alternatives/aldente.md) · [Macs Fan Control](docs/alternatives/macs-fan-control.md) · [Sensei](docs/alternatives/sensei.md) |
| Window switching | Universal Switcher with hold-to-cycle, hint labels and `Cmd+1..9`, single-key scratchpad, `@windows` search; no thumbnails | [AltTab](docs/alternatives/alttab.md) · [Witch](docs/alternatives/witch.md) · [Contexts](docs/alternatives/contexts.md) · [rcmd](docs/alternatives/rcmd.md) |
| Clipboard history | `!clip`: pins, images, plain-text paste, terminal-aware paste | [Maccy](docs/alternatives/maccy.md) · [Paste](docs/alternatives/paste.md) · [Clipy](docs/alternatives/clipy.md) · [CopyQ](docs/alternatives/copyq.md) |
| Window placement | Named positions kept through display changes, unified `[[window_rules]]`, unified `ctrl+w` focus, full location marks, full screen, and opt-in AeroSpace-style [tiling and workspaces](docs/tiling.md) | [AeroSpace](docs/alternatives/aerospace.md) · [yabai](docs/alternatives/yabai.md) · [Rectangle](docs/alternatives/rectangle.md) · [Amethyst](docs/alternatives/amethyst.md) · [Loop](docs/alternatives/loop.md) · [Magnet](docs/alternatives/magnet.md) · [Moom](docs/alternatives/moom.md) · [Swish](docs/alternatives/swish.md) · [Phoenix](docs/alternatives/phoenix.md) |
| Plugins | Standalone zero-`unsafe` Rust plugin binaries (`flash-plugin` SDK, embedded `FLSHMETA` v1 metadata) in isolated Seatbelt-sandboxed processes over `AF_UNIX` Protocol v1 binary sockets (`FLASH_PLUGIN_SOCK`), plus third-party Rust crates compiled and audited by `RustPluginBuilder` | Raycast's store, Hammerspoon's Spoons |

What Flash will not do: record keystrokes, persist or upload screen pixels or
audio, run on Linux or Windows, remap hardware keys or expand text. The [alternatives index](docs/alternatives/README.md)
says more, [coming from Linux](docs/alternatives/README.md#coming-from-linux) has a
page for each i3, Hyprland, rofi or Waybar setup, the [comparison table and FAQ](docs/comparison.md) is the one-screen
summary, and [troubleshooting](docs/troubleshooting.md) starts with `flash resident doctor`.

## What Flash will not do

These are design rules, enforced by tests and a guardrail script, not plans.

- **Never persist or upload screen content or audio.** Accessibility comes
  first. When an opaque canvas or GPU app exposes no controls, the optional
  local Apple Vision OCR fallback (`[hints] ocr_fallback`) captures a single
  activation-only frame into an in-memory `CVPixelBuffer` on the Neural Engine
  and releases it immediately — never during background refreshes, never under
  Secure Input or password managers, and never written to disk or sent over the
  network (and gated on `CGPreflightScreenCaptureAccess()`). Likewise, native
  dictation keeps audio strictly in RAM and discards it on stop or cancel, and
  `:screenshot screen` runs Apple's `screencapture` straight to the clipboard.
- **Never record keys.** One keyboard tap, in one file, decides whether a key
  is swallowed or passed through (plus modifier release strictly while
  `window switch` is open for hold-to-cycle). It never logs, stores or sends
  keystrokes, and never requests Input Monitoring.
- **No SIP changes, no injected code, no helper daemons.** One process,
  autostart through the standard login item, public frameworks plus three
  private interfaces looked up at run time (the Dock's request entry point for
  Mission Control and its siblings, a window-server property that hides the
  pointer behind hints, gesture event fields), each behind a fallback that
  only disables what needs it ([architecture](docs/architecture.md#coordinates-and-rendering)).
- **No preferences window, no accounts, no analytics, no crash reports.**
  Nothing reports on you: the requests a default install makes (GitHub's
  releases API, daily, for [updates](docs/updates.md); the ECB's daily
  exchange rates for inline currency answers; DuckDuckGo's public bang list
  when the flashlight opens) carry no data of yours, and the
  [privacy page](docs/privacy.md#network) lists every
  destination with the line that turns it off. OpenTelemetry export goes
  only to an endpoint you configure. The configuration file is the whole
  interface; `flash config check` validates it in CI.
- **Assemble, don't replace.** When a maintained tool already does the job
  (btop, newsboat, calcurse, Ollama), Flash connects to it instead of growing a
  copy of it.

## Privacy

Hints and clicks need Accessibility. Flash never requests Input Monitoring,
sends no analytics, and sends no telemetry unless you point its OpenTelemetry
exporter at an endpoint. It checks GitHub daily for its own releases
(`[app] updates = "off"` stops it). Optional features and bundled plugins can
request other permissions; every prompt, request and file is listed on the
[privacy page](docs/privacy.md).

- **Screen.** Accessibility is primary. If you grant Screen Recording, the
  activation-only `OCRHintSource` fallback (`AppleVisionOCR` on Apple Neural
  Engine, macOS 14+) can label opaque canvases when Accessibility yields only
  window chrome — strictly in RAM, released immediately, blocked under Secure
  Input and password managers, and configurable off via `[hints] ocr_fallback =
  false`. `:screenshot screen` spawns macOS `screencapture` straight to the
  clipboard.
- **Microphone and local AI.** Native [dictation](docs/dictation.md) is off by
  default. When enabled, Microphone permission is requested on first dictation
  trigger (never at launch) and hardware capture stops immediately on stop or
  cancel. CoreML Parakeet Ultra and Silero VAD run locally from
  `[dictation] model_dir`, and optional Ollama cleanup runs in the sandboxed
  `polisher` and `ollama` plugins, restricted to loopback
  (`http://127.0.0.1:11434`) unless you explicitly opt in with
  `[plugins.ollama] allow_remote = true`.
- **Keyboard.** One session keyboard tap decides whether to swallow or pass
  each key (and observes modifier release strictly while `window switch` is
  open). It never records what you type in other apps. Queries submitted in
  Flash's own command bar are kept in a local history.
- **Other prompts.** Listing browser tabs asks for Automation of that browser.
  The first flashlight search of Notes, Reminders or Contacts asks for
  Automation of Notes, or for Reminders or Contacts access. Showing the next
  meeting in the bar, or `calendar join`, asks for Calendars access. A command
  you configure yourself, such as a calendar CLI in a widget, triggers its own
  prompt, attributed to Flash.

  Releasing a stuck secure-input flag can also request Automation of its
  holding app or System Events. Restarting, shutting down, logging out or
  toggling dark mode through the `system` plugin asks for Automation of System
  Events, and emptying the Trash for Finder; Flash sends those requests
  itself, and the four that cannot be undone only after you confirm them.
- **macOS settings.** Flash changes none beyond the menu bar's auto-hide
  while its status bar is on. The [startup commands](docs/startup.md) you
  list (`defaults write`, `killall Dock`) run once at each launch, as you,
  and change exactly what they change.
- **Network.** By default, `answers` fetches daily exchange rates from the
  ECB, `searchproviders` downloads DuckDuckGo's public bang list at most once
  a week when you open the flashlight. Search bangs open the site directly,
  never through a search engine's redirect. Feeds, local-only Ollama cleanup,
  and remote tmux over SSH are off until you configure them.

  AI-provider quota reads start only when their status segments are displayed;
  they use the sign-in Claude Code, Codex or Grok already holds, talk to that
  provider alone, never refresh or store a token, and what they read is
  detailed in the privacy inventory.

  Configured third-party plugins download their pinned commit from GitHub;
  browser help serves a local loopback page; the `flash` command's socket is a
  local file only your account can use, never a network port. The
  OpenTelemetry receiver (loopback only, memory only) and exporter (to the
  endpoint you set) are off until you configure them. Control enabled official
  plugins explicitly with `[plugins] enabled = [...]` (or run
  `flash plugins audit --write` / `flash plugins disable --id=<id>`).
- **Local data.** Clipboard history, command history, ranking data, full
  location marks, and a copy of your Chrome and Firefox history (for the
  `chromium` and `firefox` history sources) stay in
  `~/Library/Application Support/Flash`,
  readable only by you. Clipboard history skips items that password managers
  mark as concealed or transient.

## Modular, and loaded on demand

Flash is a **self-serve modular app**: one small resident process whose
runtime subsystems are composable lazy `FlashModule`s (`hints`, `normal_mode`,
`dictation`, `status_bar`, `widgets`, `tiling`, `flashlight`, `clipboard`,
`plugins`, `monitors`). Only modules demanded by your `flash.toml` (or woken
on demand by a CLI command) start; everything else stays completely dormant —
verify live with `flash resident status`.

Official Rust plugins run on demand as standalone zero-`unsafe` binaries in
per-plugin Seatbelt sandboxes (keeping macOS Hardened Runtime and strict
library validation intact across the entire bundle), while declarative data
packs (`defaults` and `emojis`) load with zero child processes.

| You configure | Flash activates | Otherwise |
| --- | --- | --- |
| Only `[dictation]` + a toggle hotkey | `dictation` alone (CoreML models + on-demand mic) | Zero AX hint walks, zero clipboard poll, zero plugins |
| Only a hint hotkey (`mouse target`) | `hints` (plus `tmux`, `wezterm`, or `kitty` if enabled) | No NORMAL mode, no Flashlight, no clipboard poll, no bar |
| `mode flashlight` (`!claude`, `!chatgpt`, search) | `flashlight`, `clipboard`, and needed catalog plugins | No hints, no NORMAL mode, no dictation, no bar |
| `[statusbar] enabled = true` | `status_bar`, its clock, and only the plugins its template names | No bar polling, native menu bar untouched |
| `[widgets.<name>]` | `widgets` (one desktop window per widget per display) | No windows |
| `[tiling] enabled = true` | `tiling` engine and workspaces | Zero tiling mutations |
| `[monitors.<name>]` (or default monitors in NORMAL) | `monitors` evaluation beside the bar | Nothing evaluated |
| A terminal popup | A PTY process when opened (persistent popups start ahead) | No PTY |
| `:help` or `[debug] http_inspector_enabled` | The local help server | No listener |
| `[startup] run` | Those commands, once after launch, in order | Nothing run, no macOS setting touched |

See [Getting started](docs/getting-started.md#build-your-own-flash-self-serve-recipes)
for five minimal, copy-pasteable setups (dictation-only, hints-only, AI command
bar + voice, status bar + popups, or the full Vim workstation), and
[runtime ownership](docs/architecture.md#what-starts-at-launch) for what each
module owns and costs.

## Status

Flash is used daily by its author on macOS 26 on Apple Silicon. CI builds and
validates every release as a universal binary with a macOS 13 minimum; reports
from macOS 13, 14, 15 and Intel Macs are welcome. Every push to `main` that
passes the full test and plugin gate publishes a build: a tagged release when
the version changed, the rolling `flash@nightly` cask otherwise.

Renamed configuration keys get no compatibility shims; `flash config check`
rejects the old ones, names the command an old name most likely meant, and the
[changelog](CHANGELOG.md) says what to write instead.
[Troubleshooting](docs/troubleshooting.md#known-limitations) lists what is a
limitation rather than a bug.

## Community

Bug reports with the app name and version, new plugins, and your bar and
widget setups are all welcome: open an
[issue](https://github.com/aymericbeaumet/flash/issues/new/choose) or send a
pull request adding your setup to [`docs/examples`](docs/examples). See
[CONTRIBUTING.md](CONTRIBUTING.md) before changing code, and
[SECURITY.md](SECURITY.md) for private reports. Development runs entirely
through mise: `mise run setup` bootstraps a checkout, `mise run check` runs the
required checks, and [development](docs/development.md#tasks) lists every task.

## Documentation

- **Using Flash:** [install and update](docs/install.md) ·
  [getting started](docs/getting-started.md) ·
  [coming from macOS](docs/macos.md) · [coming from Vim](docs/vim.md) ·
  [configuration](docs/configuration.md) ·
  [full default reference](config.default.toml) · [commands](docs/commands.md) ·
  [normal mode](docs/normal-mode.md) · [flashlight](docs/flashlight.md) ·
  [windows](docs/windows.md) · [audio devices](docs/audio.md) ·
  [from Hammerspoon](docs/alternatives/hammerspoon.md) · [from Neverclick](docs/alternatives/neverclick.md) ·
  [from mousemaster](docs/alternatives/mousemaster.md) · [privacy](docs/privacy.md) ·
  [comparison and FAQ](docs/comparison.md) · [troubleshooting](docs/troubleshooting.md)
- **Status bar and widgets:** [format](docs/status-format.md) ·
  [widgets](docs/widgets.md) ·
  [example](docs/examples/statusbar/README.md) · [calendar](docs/calendar.md) ·
  [popups](docs/popups.md)
- **Integrations and plugins:** [writing a plugin](docs/plugin-cookbook.md) ·
  [plugin protocol](docs/plugin-protocol.md) · [Rust SDK](docs/plugin-rust-sdk.md)
- **Contributing:** [development and tests](docs/development.md) ·
  [releases and notarization](docs/release.md) ·
  [architecture](docs/architecture.md) · [observability](docs/observability.md) ·
  [performance](docs/performance.md)

## License

Flash is released under the [MIT License](LICENSE).
