# Flash and Neverclick

[Neverclick](https://www.neverclick.com) says "Never use a mouse again": a
free Windows 10 and 11 (x64) app that labels whatever looks clickable with
"computer vision that won't melt your laptop", fully offline, with no account.

It is closed source: its [GitHub
repository](https://github.com/LazoVelko/neverclick) hosts the README and the
releases, and v0.4.2 on 21 October 2026 added a Drag Tool, a Text Selection
Tool and firmware keyboard layouts, about a month after v0.4.1. It does not
run on macOS, so this page is for someone who uses Neverclick on a Windows
machine and wants the same hands on a Mac.

Flash is the closest macOS counterpart, with one deliberate priority order:
Accessibility comes first (giving instant, semantic hints without touching
pixels, roughly what Neverclick's optional Clairvoyance mode does), and on
opaque canvases or thin-tree apps Flash offers both an optional 100%-local
Apple Vision OCR fallback (`[hints] ocr_fallback`, macOS 14+) and the keyboard
grid (`F`).

| | Neverclick | Flash |
| --- | --- | --- |
| License, price | Closed source; free, donations welcome | MIT, free |
| Platforms | Windows 10 and 11 (x64); no ARM, macOS or Linux | macOS 13+ (macOS 14+ on Apple Silicon for local Vision OCR & dictation) |
| Permissions | Installs to Program Files to act on elevated apps | Accessibility; Automation per browser for tab lists; optional Screen Recording for local Vision OCR fallback & `:screenshot screen` |
| Hints from | Neverclick Vision (a screen capture, on the CPU); Clairvoyance (accessibility APIs, foreground window) | Accessibility tree first; terminal adapters; optional activation-only local Apple Vision OCR fallback on ANE |
| Tools | Left click, grid, dual, multi and path select, sticky hints, drag, text selection, target snapping | 3-primitive targeting (`f` + live `/` search + `--multi`, `s` text/word jump, `F` grid/bisect), hover-then-rehint, drag, select, pointer mode, and polymorphic `v` HOLD/VISUAL |
| Beyond pointing | Scroll, move windows between monitors and virtual desktops, open apps | NORMAL mode, flashlight (`!claude`/`!chatgpt`), local dictation, Universal Switcher, scratchpad, status bar, widgets, popups, window placement, tiling, plugins |
| Configuration | Settings window with a virtual keyboard; no config files | One TOML file, live reload, `flash config check`, lazy `FlashModule`s |
| Maintenance | v0.4.2, October 2026; releases about monthly | 2.0, actively maintained |

## Where Neverclick is stronger

- **Computer-vision detection of icon-only controls.** Neverclick Vision finds
  unlabeled icon buttons inside games and custom toolkits. Flash's local Apple
  Vision OCR fallback detects visible text and URLs on opaque canvases, while
  unlabeled icon-only spots use the keyboard grid (`F`) or bisect.
- **Nothing runs until you ask.** Its page puts idle CPU at 0%, about 200 MB
  of memory on a 1080p screen and 40 MB on disk. Flash keeps the focused
  window's Accessibility targets prepared in the background so `f` draws in a
  few milliseconds (and leaves every unconfigured `FlashModule` dormant).
- **A settings window.** Keys are assigned on a virtual keyboard, and the
  Key Priority Map is edited by clicking; Flash is a text file.
- **Virtual desktops.** Neverclick moves a window to another desktop.
  macOS has no public API for Spaces, so Flash's `window move` stops at
  displays (its opt-in [tiling](../tiling.md) has workspaces of its own).

## Where Flash is stronger

- **Accessibility first, ephemeral local OCR fallback.** Flash needs only
  Accessibility for day-to-day hints; when you enable Screen Recording, its
  activation-only Vision OCR fallback runs on the Neural Engine, is blocked
  under Secure Input and password managers, and drops its pixel buffer
  immediately in RAM ([privacy](../privacy.md#local-ocr-and-local-ai)).
- **It knows what a target is.** Accessibility says which target is a text
  field, a link or a menu, so a field wins over a button laid on it and
  `mouse target --copy-url` copies a link's address instead of clicking it.
- **Open source and a file.** The configuration lives in your dotfiles,
  reloads on save and is validated by `flash config check`.
- **Everything after the click.** A persistent NORMAL mode, Flashlight, local
  dictation, Universal Switcher, status bar, widgets and popups share the same
  keys — all self-serve via lazy `FlashModule` loading.

## Flash features you might like

- `[hints] label_order = "center"` and `key_priority` reproduce Neverclick's
  centre-weighted labels; `label_order = "zones"` goes one step further and
  makes a label's first key predictable from where the target sits.
- `mouse text --select` highlights between two text positions (type a letter or
  press Space for word starts), and `mouse target --drag` drags between two
  targets.
- The [key mappings](../help.md) page in the browser help draws your
  bindings on your own keyboard layout, one mode at a time.

## Moving from Neverclick

| Neverclick | Flash |
| --- | --- |
| Left Click Tool (`Ctrl+Enter`) | `mouse target`; `f` in NORMAL, or any hotkey in [`[mode.all.mappings]`](config:mode.all.mappings) |
| Clairvoyance (`[`, accessibility hints) | The default (`mouse target`); opaque/thin-tree apps can also fall back to local Apple Vision OCR (`[hints] ocr_fallback`) or `mouse target --ocr` |
| Grid mode (`;`) | `mouse grid`; while labels are up, `Tab` moves the same click to the grid |
| Active window / full screen (`Tab`) | `mouse target --scope=screen` / `--scope=system`; while labels are up, `Shift-Tab` cycles `app → screen → system` |
| Dual Select, Multi Select (`'`, `Shift+'`, `Enter` ends) | `mouse target --multi`: click as you pick, Escape ends |
| Text detection in editors, word boundaries | `mouse text`: type a visible character, or press Space for a label on every visible word |
| Text Selection Tool | `mouse text --select`: pick two text positions |
| Drag Tool | `mouse target --drag`, `mouse grid --drag`, HOLD (`v` outside text or `mode hold`) |
| Scroll | `ctrl+e` / `ctrl+y`, and in a page `ctrl+d` / `ctrl+u` and `gg` / `G` (in a list or a text field they move the selection or the caret); `scroll target` to pick the area |
| Move window between monitors | `window move --screen=+1` |
| Move window between virtual desktops | Not available: macOS exposes no public API for Spaces |
| Window switching while hints are up (`Shift+WASD`) | `window focus --direction=left`, `right`, `up` or `down`, then `f` |
| Cycle overlapping windows, window behind (`Shift+Q/W`, `Shift+Z`) | `window focus --direction=next`, `previous` or `behind` |
| Center-weighted hint keys, Key Priority Map | `[hints] label_order = "center"` and `[hints] key_priority = "fjdk…"` |
| Hints in the keyboard's language; Dvorak, Colemak, firmware layouts | `[app] keyboard_layout = "auto"` reads the input source; `[keyboard] layout = "colemak"` (or `dvorak`, `bepo`) places the labels |
| Multi-monitor, 4K and 8K | Every display, at its own scale |
| Undo a hint key (`Backspace`) | `Backspace` |

[`docs/examples/neverclick/flash.toml`](../examples/neverclick/flash.toml)
binds the Neverclick chords to Flash commands, keeps the centre-weighted
labels, and leaves NORMAL off so nothing changes about typing
([the example's notes](../examples/neverclick/README.md)). Its core:

```toml
[hints]
label_order = "center"
key_priority = "fjdkslaghrueiwotyqp"

[mode.all.mappings]
"ctrl+return" = ["flash", "mouse", "target"]
"ctrl+shift+return" = ["flash", "mouse", "grid"]
"ctrl+alt+return" = ["flash", "mouse", "target", "--scope=screen"]
"ctrl+shift+'" = ["flash", "mouse", "target", "--multi"]
"ctrl+alt+;" = ["flash", "mouse", "text"]
"ctrl+shift+z" = ["flash", "window", "focus", "--direction=behind"]
```

On a Mac keyboard, `ctrl+return` is Control-Return; Windows' Ctrl becomes
Control rather than Command, so the chords stay where your fingers expect
them.

## Using both

Neverclick and Flash never share a machine, but they share your hands: keep
Neverclick on the Windows PC and Flash on the Mac, with the same chords on
both, and the example above keeps the muscle memory. Two habits change.

On an app that exposes nothing to Accessibility, reach for the grid (`Tab`
while labels are up) instead of expecting vision to find the button. And there
is no idle-free mode: Flash prepares targets as windows change, and
`flash resident status` reports the measured latency per app if you want to
see what that buys ([performance](../performance.md)).

*Checked 2026-10-23 against [neverclick.com](https://www.neverclick.com),
the [Neverclick README](https://github.com/LazoVelko/neverclick) and the
[v0.4.2 release notes](https://github.com/LazoVelko/neverclick/releases/tag/v0.4.2).*
