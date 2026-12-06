# Flash and Superkey

[Superkey](https://superkey.app), by the author of Rectangle, is "Simple
and powerful keyboard enhancement on macOS": a hyper key, remap presets,
and Seek, which finds text anywhere on the screen by OCR and clicks it. It
is closed source for macOS 12+, free for 20 days, then a one-time licence
for three devices (the price loads from the checkout; third-party listings
say about $16). Version 1.66 shipped in June 2026; releases come every one
to three months.

| | Superkey | Flash |
| --- | --- | --- |
| License, price | Closed; one-time licence, 20-day trial | MIT, free |
| Platforms | macOS 12+ | macOS 13+ |
| Permissions | Screen Recording for Seek (it takes a screenshot), Accessibility for keystrokes and clicks | Accessibility; Automation per browser for tab lists; optional Screen Recording for activation-only local Vision OCR fallback (`[hints] ocr_fallback`) and `:screenshot screen` |
| Targets | OCR of the whole screen, plus optional Accessibility parsing | Accessibility tree first, plus optional activation-only local Apple Vision OCR fallback (`AppleVisionOCR` on ANE, macOS 14+) |
| Actions | Seek and click, cycle matches with `;` | 3-primitive targeting (`f` + live `/` search + `--ocr`, `s` text/word jump, `F` grid/bisect), hover-then-rehint, drag, select, multi |
| Beyond pointing | Hyper key, trackpad gesture for hyper, remap presets | NORMAL mode, flashlight (`!claude`/`!chatgpt`), local dictation, Universal Switcher, scratchpad, status bar, widgets, popups, window placement, tiling, plugins |
| Configuration | Preferences window | One TOML file, live reload, CLI |
| Maintenance | 1.66, June 2026 | Actively maintained |

## Where Superkey is stronger

- **Whole-screen OCR seek as the primary workflow.** Seek runs OCR across the
  entire screen on every invocation, including over screenshots and video
  frames. Flash prefers Accessibility first and triggers local Apple Vision OCR
  only as a focused-window fallback (or via `mouse target --ocr`, macOS 14+).
- **Hyper key and remaps** are built in. Flash does not remap hardware keys.
- **Lower macOS floor** (12+) and a tiny footprint.

## Where Flash is stronger

- **Accessibility first, optional ephemeral OCR.** Accessibility
  [hints](../hints.md) do not depend on fonts, need zero Screen Recording
  permission, and know whether a target is a text field, link, or menu. When
  you opt into Screen Recording on macOS 14+, Flash's local Neural Engine OCR
  fallback (`[hints] ocr_fallback`) covers opaque canvases on activation only,
  blocked under Secure Input and password managers, and drops its buffer
  immediately in RAM ([privacy](../privacy.md)).
- **3-primitive targeting (`f` / `s` / `F`) and live `/` search**, plus the
  [mouse grid](../mouse-grid.md) for unlabeled icons, not only text seek.
- **Open source, free, file-configured**, with per-app tables and lazy module
  loading; pairs cleanly with Flash's [HYPER mode](../hyper-mode.md) or
  Superkey's own hyper key.
- **Everything after the click.**

## Flash features you might like

- Press `/` while `f` hints are up (or bind `mouse target --search`) for
  Seek-style fuzzy text search over visible targets, with `Cmd+<label>` hybrid
  picking.
- `mouse text` (`s`) types 1–2 visible characters for an instant jump, or
  presses `Space` to label every visible word start.
- `mouse target --ocr` runs activation-only local Apple Vision OCR directly on
  the focused window when you want OCR on demand.

## Moving from Superkey

| Superkey | Flash |
| --- | --- |
| Seek | `["flash", "mouse", "target", "--search"]` (or press `/` inside `f`); `--scope=screen` for every app |
| Seek on screen text without Accessibility | `[hints] ocr_fallback = true` (automatic on opaque/thin-tree windows) or `["flash", "mouse", "target", "--ocr"]`, plus `mouse grid` for unlabeled icons |
| Hyper key | Keep Superkey or Karabiner-Elements for it; Flash mappings accept hyper chords |
| Remap presets | Keep Superkey or Karabiner-Elements |

Superkey's hyper key and Flash coexist: Flash sees the hyper chord like any
other modifier combination.

```toml
[mode.all.mappings]
"cmd+shift+space" = ["flash", "mouse", "target", "--search"]
```

*Checked 2026-10-14 against
[superkey.app](https://superkey.app) and its update feed.*
