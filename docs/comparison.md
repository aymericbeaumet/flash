# How Flash compares, and FAQ

This is the one-screen summary. The [alternatives](alternatives/README.md)
pages take each tool in turn, with where it is stronger than Flash, where
Flash is stronger, and how to move a setup over.

| | License | Hints / input from | Also has | Flash adds |
| --- | --- | --- | --- | --- |
| [Neru](https://github.com/y3owk1n/neru) | MIT | Accessibility, optional OCR and contour detection | Grid, bisect, scroll mode, Linux and Windows | Accessibility + optional local Apple Vision OCR fallback, persistent NORMAL mode with per-app commands, Flashlight (`!claude`/`!chatgpt`), local dictation, status bar, widgets, popups, plugins |
| [Homerow](https://www.homerow.app) | Paid, closed | Accessibility | Scroll, search | Free, file-configured, live `/` search inside `f`, local Vision OCR fallback, hover-then-rehint, and everything past clicking |
| [Shortcat](https://shortcat.app) | Closed | Accessibility, by typing visible text | | Labels first plus live `/` search inside `f` (and `mouse target --search`), `@menus` (`<leader>m`), local Vision OCR fallback |
| [Scoot](https://github.com/mjrusso/scoot) | BSD-3 | Accessibility | Grid | Normal mode, terminal hints (tmux/WezTerm/Kitty/Terminal/Ghostty/iTerm2), local OCR fallback, search, plugins |
| [Vimac](https://github.com/nchudleigh/vimac) | GPL, unmaintained | Accessibility | Scroll | Homerow's open-source predecessor; Flash is actively maintained |
| Wooshy, Mouseless, Superkey | Paid | Accessibility or OCR text seek | | Accessibility first with optional activation-only local Vision OCR fallback, 3-primitive targeting (`f`/`s`/`F`), and everything past clicking; see [Wooshy](alternatives/wooshy.md), [Mouseless](alternatives/mouseless.md) and [Superkey](alternatives/superkey.md) |
| [Vimium](https://github.com/philc/vimium), Surfingkeys, Tridactyl, Vimium C, Vimari | MIT, Apache-2.0 | The DOM, in the browser | | Every app, no extension; see [Vimium](alternatives/vimium.md), [Surfingkeys](alternatives/surfingkeys.md), [Tridactyl](alternatives/tridactyl.md), [Vimium C](alternatives/vimium-c.md) and [Vimari](alternatives/vimari.md) |
| [Neverclick](https://www.neverclick.com) | Free, closed, Windows only | A screen capture | Grid, multi select, drag, text selection | Accessibility first + optional local Apple Vision OCR fallback on macOS, 3-primitive targeting (`f` / `s` / `F`), hover-then-rehint, drag and selection; see [Neverclick](alternatives/neverclick.md) |
| [mousemaster](https://github.com/petoncle/mousemaster) | No license stated; Windows, and macOS as root | Accessibility, screen grids, a screen capture | Combos and remapping, continuous movement, position history, zoom | Native macOS hints + local Vision OCR fallback, grid/bisect, pointer mode and screen selection without root or a virtual HID driver; remapping stays with Karabiner or kanata; see [mousemaster](alternatives/mousemaster.md) |
| [Hammerspoon](https://www.hammerspoon.org) | MIT | | Lua automation of everything | A ready-made keyboard layer in TOML; see [Hammerspoon](alternatives/hammerspoon.md). Hammerspoon can drive Flash with `flash <topic> <action>` |
| [SketchyBar](https://github.com/FelixKratz/SketchyBar) | GPL | | Scriptable bar | tmux formats, and one plugin feeds the bar, hints, search and widgets; see [SketchyBar](alternatives/sketchybar.md) |
| [Übersicht](https://github.com/felixhageloh/uebersicht), conky | GPL | | Web-view widgets; conky needs XQuartz | Native text widgets fed by the bar's collectors; see [Übersicht](alternatives/uebersicht.md) and [conky](alternatives/conky.md) |
| [iStat Menus](https://bjango.com/mac/istatmenus/), iStatistica, TG Pro | Paid, closed | | Menu-bar monitors with SMC sensors, fan control and notifications | Thresholds on any bar value in the same file, and btop in a popup; no sensors or fans, so keep them for those; see [iStat Menus](alternatives/istat-menus.md), [iStatistica](alternatives/istatistica.md) and [TG Pro](alternatives/tg-pro.md) |
| [Stats](https://github.com/exelban/stats), eul, MenuMeters | MIT, GPL | | Free menu-bar monitors; Stats notifies on thresholds | Monitors over plugin values and any command, keyboard access to the bar; Stats still reads sensors Flash does not; see [Stats](alternatives/stats.md), [eul](alternatives/eul.md) and [MenuMeters](alternatives/menumeters.md) |
| btop, htop, Activity Monitor, Glances, Netdata | Apache, GPL, built in, LGPL, GPL | | Terminal, window and web monitors; Glances and Netdata alert | Shows the terminal ones in popups and alerts on this Mac; history and remote alerts stay with Glances or Netdata; see [btop](alternatives/btop.md), [htop](alternatives/htop.md), [Activity Monitor](alternatives/activity-monitor.md), [Glances](alternatives/glances.md) and [Netdata](alternatives/netdata.md) |
| [AltTab](https://alt-tab.app) | GPL, Pro paid | | Hold-to-cycle window switcher with thumbnails | Universal Switcher with hold-to-cycle, hint labels, `Cmd+1..9` instant jump, and no Screen Recording; no window thumbnails, so keep AltTab if you want live previews; see [AltTab](alternatives/alttab.md) |
| Raycast, Alfred | Closed | | Launchers | flashlight covers apps (with icons), tabs, emoji, math, `Cmd+1..9`, and direct `!claude`/`!chatgpt` (`!cgpt`) desktop prompting (with voice-to-AI), plus hints and modes; runs fine next to them; see [Raycast](alternatives/raycast.md) and [Alfred](alternatives/alfred.md) |
| Spotlight (macOS 26), LaunchBar, Kando | Built in, closed, MIT | | Launchers with actions and Quick Keys | The flashlight adds tabs, windows, bangs (including `!claude`/`!chatgpt`/`!cgpt` desktop prompting), and every Flash command; see [Spotlight](alternatives/spotlight.md), [LaunchBar](alternatives/launchbar.md) and [Kando](alternatives/kando.md) |
| Witch, Contexts, rcmd | Paid, closed | | App and window switchers with search | Universal Switcher (`:ls` / `window switch`) with hold-to-cycle, hint labels, `Cmd+1..9`, single-key `scratchpad toggle`, and `@windows` search, no Screen Recording; see [Witch](alternatives/witch.md), [Contexts](alternatives/contexts.md) and [rcmd](alternatives/rcmd.md) |
| Maccy, Paste, Clipy, CopyQ | MIT, closed, MIT, GPL | | Clipboard managers | `!clip`: history, pins, images, plain-text paste that terminals accept; no sync; see [Maccy](alternatives/maccy.md), [Paste](alternatives/paste.md), [Clipy](alternatives/clipy.md) and [CopyQ](alternatives/copyq.md) |
| Ice, Bartender, Hidden Bar | GPL, closed, MIT | | Tidy the native menu bar | Its own bar over the band, and `mouse target --scope=system` labels every status item; see [Ice](alternatives/ice.md), [Bartender](alternatives/bartender.md) and [Hidden Bar](alternatives/hidden-bar.md) |
| SwiftBar, xbar | MIT | | Script output in the menu bar | The same scripts as sources with `output = "xbar"`, refreshed by `flash status refresh`; see [SwiftBar](alternatives/swiftbar.md) and [xbar](alternatives/xbar.md) |
| Karabiner-Elements, skhd, Hyperkey, Leader Key, Keyboard Maestro | Unlicense, MIT, closed, MIT, closed | | Remapping, hotkeys, Hyper, sequences, macros | Modes, sequences and layers for actions; keep Karabiner or Hyperkey for remapping keys; see [Karabiner-Elements](alternatives/karabiner-elements.md), [skhd](alternatives/skhd.md), [Hyperkey](alternatives/hyperkey.md), [Leader Key](alternatives/leader-key.md) and [Keyboard Maestro](alternatives/keyboard-maestro.md) |
| [BetterTouchTool](https://folivora.ai) | Closed | | Gestures, shortcuts, snapping, clipboard, widgets | The keyboard side, plus hints; keep it for gestures; see [BetterTouchTool](alternatives/bettertouchtool.md) |
| kindaVim, SketchyVim | Subscription, GPL | | Vim inside text fields | Flash covers both the desktop and everyday Vim editing inside engaged text fields (operators, text objects, counts, registers, `VISUAL` edits via native keys keeping Undo intact); keep kindaVim/SketchyVim for `.` insert replay, blockwise `ctrl+v`, or a libvim buffer; see [kindaVim](alternatives/kindavim.md) and [SketchyVim](alternatives/sketchyvim.md) |
| [i3](alternatives/i3.md), [sway](alternatives/sway.md), [Hyprland](alternatives/hyprland.md), [bspwm](alternatives/bspwm.md), [xmonad](alternatives/xmonad.md), [Qtile](alternatives/qtile.md), [awesome](alternatives/awesome.md), [river](alternatives/river.md) | Free software, Linux | | Tiling window managers and compositors, with modes and IPC | Opt-in tiling with emulated workspaces, single-key `scratchpad toggle`, unified `[[window_rules]]`, binding modes as layers, the bar built in; no master, dwindle or tag layouts and no animations, which macOS reserves for WindowServer |
| [sxhkd](alternatives/sxhkd.md), [KMonad](alternatives/kmonad.md), [kanata](alternatives/kanata.md), [keyd](alternatives/keyd.md), [xremap](alternatives/xremap.md), [Interception Tools](alternatives/interception-tools.md) | Free software; KMonad and kanata also on macOS | | Hotkey daemons and remapping below the apps | Chords, sequences, layers and per-app tables for commands; what a key sends stays with kanata, KMonad or Karabiner-Elements |
| [rofi](alternatives/rofi.md), [dmenu](alternatives/dmenu.md), [wofi](alternatives/wofi.md), [fuzzel](alternatives/fuzzel.md), [Ulauncher](alternatives/ulauncher.md), [Albert](alternatives/albert.md), [KRunner](alternatives/krunner.md) | Free software, Linux; Albert source-available, also on macOS | | Launchers, modi and stdin pickers | The flashlight with `@types`, bangs (including `!claude`/`!chatgpt`), answers, and `menu choose` for dmenu scripts |
| [polybar](alternatives/polybar.md), [Waybar](alternatives/waybar.md), [eww](alternatives/eww.md), [i3blocks](alternatives/i3blocks.md), [i3status](alternatives/i3status.md) | Free software, Linux | | Script-fed bars and widgets | tmux formats over plugin values and command sources; i3blocks and Waybar scripts read unchanged; desktop widgets |
| [keynav](alternatives/keynav.md), [hints](alternatives/hints.md), [warpd](alternatives/warpd.md) | Free software; warpd also on macOS | hints: AT-SPI, or OpenCV contours; warpd: screen positions; keynav: a grid | Keyboard pointer, grid and labels | Accessibility hints + optional local Vision OCR fallback in every app, the grid, bisect and pointer mode in one maintained app |
| [dunst](alternatives/dunst.md), [mako](alternatives/mako.md), [greenclip](alternatives/greenclip.md), [clipmenu](alternatives/clipmenu.md), [cliphist](alternatives/cliphist.md), [xdotool](alternatives/xdotool.md), [ydotool](alternatives/ydotool.md), [wtype](alternatives/wtype.md), [wmctrl](alternatives/wmctrl.md), [swayidle](alternatives/swayidle.md), [xss-lock](alternatives/xss-lock.md) | Free software, Linux | | Notification daemons, clipboard history, input and window scripting, idle hooks | `notify send` to Notification Center, `!clip`, the `flash` CLI for keys, clicks and windows, monitors on idle, lock and wake; see [coming from Linux](alternatives/README.md#coming-from-linux) |

## Window tiling

Flash handles everyday window placement (`window move`), unified
`ctrl+w h/j/k/l` navigation across tmux panes and OS windows, single-key
`scratchpad toggle`, and `[[window_rules]]` out of the box, plus opt-in
AeroSpace-style tree [tiling](tiling.md) (`tiling` plugin) with emulated
workspaces and zero SIP changes:

| Tool | License & price | Layout model | Workspaces / Spaces | SIP change? | Strongest at | Page |
| --- | --- | --- | --- | --- | --- | --- |
| **AeroSpace** | MIT, free | Tree (tiles & accordion) | Emulated workspaces (multi-monitor pool) | No | Dedicated, battle-tested tiler with deeper dialog heuristics, per-monitor gaps, and richer `on-window-detected` scripting | [AeroSpace](alternatives/aerospace.md) |
| **yabai** | MIT, free | Binary space partitioning, stack, float | Native macOS Spaces | Optional (partial SIP off for scripting addition) | Native Spaces control, animations, opacity, and signals; hotkeys live in skhd | [yabai](alternatives/yabai.md) |
| **Rectangle** | MIT, free; Pro paid | Snap areas & keyboard halves/thirds/quarters | None | No | Drag-to-edge mouse snapping, resize cycling, and a visual shortcut UI | [Rectangle](alternatives/rectangle.md) |
| **Amethyst** | MIT, free | Automatic preset layouts (tall, wide, bsp, fullscreen) | Native macOS Spaces | No | Zero-config dynamic layouts inspired by xmonad | [Amethyst](alternatives/amethyst.md) |
| **Flash** | MIT, free | Snap/rules by default; opt-in tree tiling (tiles & accordion) | Emulated workspaces (when `tiling` is enabled) | No | One TOML file combining placement, tiling, scratchpad, built-in hotkeys, status bar workspace pill, hints, and Vim modes | [Tiling](tiling.md) |

Also compared individually: [Loop](alternatives/loop.md),
[Magnet](alternatives/magnet.md), [Moom](alternatives/moom.md),
[Swish](alternatives/swish.md) and [Phoenix](alternatives/phoenix.md).

## Voice dictation and speech-to-text

Flash ships native, hardware-accelerated local [dictation](dictation.md) on
Apple Silicon (Parakeet Ultra INT8 CoreML on the Apple Neural Engine at ~100×
real-time / ~46 ms per 5 s speech + Silero VAD 256 ms streaming chunker +
optional local `polisher` / `ollama` plugins running `ministral-3:8b` for
cleanup).

By default dictation swaps inline into the status-bar mode pill (`NORMAL` →
`● 0:04` → `✦ …`), keeping the active mode's color and exact width with zero
bar shift, while `#{flash.dictation}` remains available for widgets or custom
templates. Because Flash loads subsystems lazily on demand, you can run Flash
purely for dictation with zero AX hint walks, zero clipboard polling, and zero
extra plugins loaded.

| Tool | License & price | Processing | Speech engines & AI cleanup | Strongest at | Page |
| --- | --- | --- | --- | --- | --- |
| **VoiceInk** | GPL-3.0 (free from source); signed app $25–$49 one-time | Local + BYOK cloud | `whisper.cpp`, FluidAudio Parakeet, Apple Speech, SenseVoice, cloud APIs; Ollama or cloud per-app Modes + screen context | ~100-language Whisper zoo, per-app Modes with screen context, push-to-talk, transcript history; Flash reuses VoiceInk's exact CoreML model folder with zero re-download | [VoiceInk](alternatives/voiceink.md) |
| **Superwhisper** | Closed; Free (local Whisper, 2 modes, no AI); Pro $8.49/mo, $84.99/yr, $249.99 lifetime | Local + cloud | Whisper, Parakeet/Cohere (Pro), cloud ASR; custom per-app AI Modes, Meetings, file transcription | Cross-platform (macOS/Windows/iOS/Android), Intel Macs, Meetings & file transcription, rich custom Modes | [Superwhisper](alternatives/superwhisper.md) |
| **MacWhisper** | Closed; Free (Tiny/Base files), Pro €64 one-time | Local + BYOK cloud LLM | Whisper family (~100 languages), cloud engines in Pro; BYOK summaries & translation | Drag-and-drop audio/video/YouTube transcription, watch folders, speaker diarization, SRT/VTT/DOCX/PDF export | [MacWhisper](alternatives/macwhisper.md) |
| **Wispr Flow** | Closed; Free (~2,000 words/wk), Pro $15/mo ($12/mo annual) | Cloud-only (uploads audio & app context) | Cloud ASR + cloud rewriting, per-app tone, Command Mode editing on highlighted text, meeting notes | Zero local setup, Command Mode spoken edits, per-app tone, cross-device sync, Intel & mobile | [Wispr Flow](alternatives/wispr-flow.md) |
| **whisper.cpp** | MIT, free | 100% local (Metal, CoreML, CPU) | Full GGML Whisper family (~100 languages, custom fine-tunes); DIY Ollama/scripts | Batch audio/video CLI pipelines, subtitles, `--translate`, embeddable C API, Intel/Linux/Windows | [whisper.cpp](alternatives/whisper-cpp.md) |
| **macOS Dictation** | Built into macOS, free | On-device (Apple Silicon) or Apple servers | Apple Speech; basic punctuation, no LLM cleanup | Zero installation, built into every Mac; Flash adds ~100× RT Parakeet ANE, prioritized mics without changing system default, NFC vocabulary/replacements, Ollama cleanup, and direct Flashlight insertion | [Dictation](dictation.md) |
| **Flash** | MIT, free | 100% local on Apple Silicon (macOS 14+); Ollama loopback-only unless opted in | `ParakeetUltraSTT` (ANE) + `SileroVAD` + sandboxed `polisher` / `ollama` plugins (`ministral-3:8b`) | Sub-50 ms local ANE latency, dotfiles TOML config, zero floating recorder window (inline mode pill by default; `#{flash.dictation}` for widgets/custom templates), transient clipboard restore, direct `!claude`/`!chatgpt` (`!cgpt`) Flashlight insertion, self-serve dictation-only footprint | [Dictation](dictation.md) |

Accessibility comes first for hints; when a canvas-drawn interface or opaque
GPU window exposes no controls, Flash can either run its activation-only local
Apple Vision OCR fallback (`[hints] ocr_fallback = true`, macOS 14+) or drop
straight to the keyboard grid (`F`).

## Performance

Flash prepares each focused window's targets in the background as it changes,
so most activations draw hints without walking the app. Every activation logs
its latency from the keypress to the frame that shows the hints;
[performance](performance.md) has the method, the benchmark script, and
measurements.

## FAQ

**Is it Vim?** It borrows Vim's modal idea (NORMAL, INSERT, VISUAL, COMMAND)
so one keyboard can both command apps and type in them. Outside text fields
the bindings follow Vimium and your own shortcuts; inside engaged editable text
fields (`[mode.text.mappings]`) and `VISUAL`, Flash includes Vim motions,
operators, text objects, counts, and registers — see the text-editing question
below and [Coming from Vim](vim.md).

**Does Flash support Vim text editing inside macOS text fields?** Yes. Inside
an engaged editable text field (`[mode.text.mappings]`) and
[VISUAL](visual-mode.md) (`[mode.visual.mappings]`), Flash supports
operator-pending edits (`d`, `c`, `y`, `>`, `<`, `gu`, `gU`, `g~`) with motions
and doubled lines (`dd`/`cc`/`yy`/`>>`/`<<`), text objects (`iw`/`aw`/`iW`/`aW`,
quotes, nested `()`/`[]`/`{}`/`<>`, `is`/`as`, `ip`/`ap`), counts (`2dw`,
`3dd`), registers (`"a`–`"z`, `"_`, `"+`, `"0`, `"1`–`"9`), insert placements
(`a`, `A`, `I`, `o`, `O` — refusing Return on single-line inputs so forms do
not accidentally submit), direct edits (`x`, `X`, `s`, `S`, `C`, `D`, `Y`,
`r{char}`, `~`, `J`), and `VISUAL` operators. Every edit uses each app's native
keys (Cut/Delete/Backspace/Return plus transient clipboard loans, never writing
`AXValue`/`AXSelectedText` directly), so native Undo stays intact across
AppKit, WebKit, Chromium, and Electron. Terminals (`@terminals: false`),
unengaged pages (`x` still closes tabs, `s` still jumps to letters), and IDEs
declaring `own_text_editing` stay untouched. It is not a full Vim engine: there
is no `.` replay of typed insert-mode text, no blockwise `ctrl+v`, and no
Vim-register expression/search macros.

**Does it work in Electron apps and Chrome?** Yes, through the Accessibility
tree Chromium exposes once an assistive client asks for it. Flash prepares a
window's targets in the background as it changes; a prepared window shows
hints in a fraction of a millisecond, and a cold walk of a small page takes
10 to 25 ms on an M4 Pro. For opaque canvases, games, or remote desktops that
expose no controls, turn on the optional 100%-local Apple Vision OCR fallback
(`[hints] ocr_fallback = true`, macOS 14+ on Apple Silicon) or drop straight to
the [mouse grid](mouse-grid.md) (`F`).

**Is Flash really free and open source — how does it compare to paid tools?**
Yes: MIT-licensed, completely free, with no account, subscription, trial nag,
or telemetry. It replaces paid apps like Homerow, Wispr Flow, Superwhisper,
kindaVim, or parts of Raycast Pro if you enjoy plain-text TOML config and
local-first software. Paid tools can still win on GUI preferences, cloud sync,
large extension stores, cross-platform apps, or deep single-purpose polish —
each [alternatives page](alternatives/README.md) says so openly.

**Do I have to use normal mode or everything at once?** No. Flash loads each
subsystem lazily only when configured: you can use just local voice dictation,
just hints, just Flashlight + `!claude`/`!chatgpt`, just a status bar, or the
full Vim workstation — everything else stays completely dormant at runtime
([self-serve recipes](getting-started.md#build-your-own-flash-self-serve-recipes)).

**What languages and models does offline voice dictation support?** Native
[dictation](dictation.md) runs **Parakeet Ultra** (INT8 CoreML on the Apple
Neural Engine, ~100× real-time) with automatic language detection across
English, French, and European languages, paired with optional **Silero VAD**
silence trimming and optional local Ollama cleanup (such as `ministral-3:8b`,
loopback-only by default). Flash does not bundle 600 MB+ weights; drop the
model files into `~/Library/Application Support/FluidAudio/Models` (if you
already use VoiceInk, Flash reuses that exact folder with zero re-download).
For ~100 languages or audio/video file transcription, see
[VoiceInk](alternatives/voiceink.md), [MacWhisper](alternatives/macwhisper.md),
or [whisper.cpp](alternatives/whisper-cpp.md).

**Why might Flash ask for Screen Recording, and is my screen ever shared?**
No pixel data ever leaves your Mac. Day-to-day Accessibility hints, window
switching, menus, the status bar, and voice dictation never request Screen
Recording. Flash only uses it for two opt-in features: `:screenshot` (which
invokes Apple's `screencapture` straight to the clipboard) and the optional
activation-only local Apple Vision OCR fallback (`[hints] ocr_fallback = true`,
macOS 14+), which runs only when you trigger hints on an opaque window, blocks
itself under Secure Input and password managers, and drops its pixel buffer
immediately in RAM. See [privacy and permissions](privacy.md).

**Does it phone home?** No analytics or crash reports, ever. A default
install makes three requests that carry nothing of yours: Flash asks GitHub
daily for its newest release so it can [update itself](updates.md)
(`[app] updates = "off"` stops it), the `answers` plugin fetches the ECB's
daily exchange rates for inline currency conversions (at start, then every
six hours) and `searchproviders` downloads DuckDuckGo's public bang list when
the flashlight opens, at most once a week. Omitting `answers` and
`searchproviders` from `[plugins] enabled` (or running
`flash plugins disable --id=answers` and `flash plugins disable --id=searchproviders`)
stops those two.
Every other destination — feeds, remote tmux, AI quotas, third-party plugins,
OpenTelemetry — is off until you configure it; the
[privacy page](privacy.md#network) is the full list.

**Is the key tap a keylogger?** No. One session event tap, in one file
(`KeyboardCaptureTap.swift`; a guardrail rejects any other tap or global
key monitor), is installed at launch because the swallow decision must
exist before the first mapped key. For each key-down it decides from mode
state alone: in INSERT a plain key passes to the app with no lookup at all
and a modified chord is taken only when a mapping claims it; in NORMAL or
with hints up the key is swallowed and handed to Flash's interpreter.
Nothing is stored, logged or sent, Flash never requests Input Monitoring,
and macOS hides password-field keys from every tap anyway. The
[privacy page](privacy.md#keyboard) has the details.

**Why does macOS say it cannot verify Flash?** The downloads are ad-hoc
signed and not notarized yet. **System Settings → Privacy & Security →
Open Anyway** lets it run, and an update may need Accessibility re-granted;
[install and update](install.md#first-launch) has the steps and
[releases](release.md#signing-and-notarization) the signed pipeline.

**Intel Macs? Which macOS?** Every release is a universal binary with a
macOS 13 minimum for core features (hints, modes, Flashlight, windows, status
bar, widgets, and popups), validated by CI for both slices. Native local
[dictation](dictation.md) and the optional local Apple Vision OCR fallback
require **macOS 14 or later on Apple Silicon**. The author runs macOS 26 on
Apple Silicon daily; reports from macOS 13, 14, 15 and Intel are welcome.

**How are plugins sandboxed?** Flash ships **38 official bundled plugins**:
**36** standalone, memory-safe Rust executables running in isolated OS
processes over a private per-plugin binary socket
([plugin protocol](plugin-protocol.md)), plus **2** zero-process declarative
data packs (`defaults` and `emojis`). Of the 36 executables, **26** run inside
deny-by-default macOS Seatbelt sandboxes — no `~/.ssh`, `~/.aws`,
`~/.config/gh`, Keychains, or other plugins' data, writes limited to their own
data directory, and no network unless routed through declared host RPCs. The
remaining **10** explicitly declare `"sandbox": false` because they talk to
local CLIs, credentials, or user commands (`antigravity`, `claude`, `codex`,
`grok`, `kitty`, `monitors`, `screenshot`, `startup`, `tmux`, `wezterm`).
Third-party Rust crates and prebuilt executables run under the same isolated
sandbox model, and GitHub plugins must pin a full 40-character commit SHA. See
[plugin isolation](privacy.md#plugin-isolation) for the complete technical
details.

**Karabiner-Elements, kanata, skhd?** They run alongside. Flash does not
remap hardware keys; it reads keys as those tools deliver them, so keep
Caps Lock to Hyper where it is and map the result in `flash.toml`. skhd and
Hammerspoon can call `flash <topic> <action>` from their own bindings, and
their modes move into Flash as [layers](layers.md).

**Vimium in the browser?** Both can run. In NORMAL Flash swallows `f`
before the extension sees it, so unmap in one what you use in the other:
`"f" = false` under `[mode.apps."org.mozilla.firefox".normal.mappings]`
leaves hints to Vimium there. The [Vimium page](alternatives/vimium.md)
has the key-by-key mapping.

**Why no Mac App Store build, and why a TOML file?** Accessibility and the
keyboard tap are unavailable to a sandboxed app, so Flash ships as a direct
download and a Homebrew cask. The file is the interface because it reloads
on save, lives in dotfiles, and `flash config check` validates it in CI;
the help's runtime page edits it in a browser if you prefer.

**What is Flash's resource footprint (CPU, memory, battery)?** Hints follow
Accessibility events and tmux follows its control client, so nothing polls for
them. Every unconfigured feature stays completely dormant (and on-demand
plugins unload after sitting idle). Whatever must poll (CPU, battery, a feed)
shares one coalesced scheduler that pauses while displays sleep or the Mac is
locked. Measured memory, latency budgets, and the benchmark script live in
[performance](performance.md).

**Why not Hammerspoon, Karabiner, SketchyBar and a tiler?** You can keep
them. Flash is the part that wants a single modal layer and a single file:
hints, modes and the bar sharing one set of plugins. Its tiling is opt-in and
younger than a dedicated tiler's, and it does not remap hardware keys or run
Lua.

**Does it replace iStat Menus or Stats?** For the figures in a bar and an
alert when one crosses a threshold, often: `[monitors.<name>]` watches any
value the bar can show. For temperatures, fans, S.M.A.R.T. and stored
history, no; Flash reads none of them, and those apps run beside it. The
[monitoring comparison](alternatives/README.md#monitoring) has the details.

**Non-QWERTY keyboard?** Yes. Flash keeps physical input source and logical
layout separate: `[app] keyboard_layout` chooses the macOS input source used to
read keypresses (`auto` or `com.apple.keylayout.*`), while `[keyboard] layout`
(`qwerty` by default, plus `colemak`, `dvorak`, and `bepo`) adapts hint labels,
the mouse grid, bisect, pointer movement, and derived HYPER arrows to the
letters your layout types — with no need to override `[hints] keys`.

**Several displays?** Hints cover the focused window; `--scope=screen` labels
every app on the screen. Tab moves the grid to the next display, and `gm`
(`mouse screens`) numbers each display and moves the pointer, and keyboard
focus, to the one you type. The bar sits on every display or the primary one
(`[statusbar] monitor`), and each widget can sit on one display or all of
them.

**How do I pause, quit, or uninstall Flash?** To pass plain keys straight to
your apps, press `i` (or run `flash mode insert`) — and remember modes stay off
entirely unless you bind `mode normal` or `mode leave`. To quit, run
`flash quit` or choose **Quit** from the menu bar icon. To uninstall cleanly,
run `brew uninstall --cask flash` (or move `/Applications/Flash.app` to the
Trash) and optionally delete `~/.config/flash/` and
`~/Library/Application Support/Flash/`. Flash makes no SIP changes and installs
no LaunchAgents or helper daemons; see [install and update](install.md).

