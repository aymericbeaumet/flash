# Flash and Shortcat

> **Quick verdict:** Looking for an open-source, actively maintained Shortcat alternative for macOS? Choose **Flash** if you want fast hint labels first with instant `/` fuzzy text search (or `mouse target --search`), optional local Apple Vision OCR fallback, `@menus` search, a full launcher, and Vim modes under MIT. Keep **Shortcat** if you prefer a search-only palette that also includes minimized and background windows.

[Shortcat](https://shortcat.app) is "The universal command palette for your
Mac": type what you see, fuzzy-matched over the Accessibility tree, and
labels appear after a configurable delay. It is closed source by chendo,
free while in beta (the expiry was pushed to 2030 in v0.12.1), needs macOS
13+, and had one release in 2025 (v0.12.2, July) after a two-year gap.

| | Shortcat | Flash |
| --- | --- | --- |
| License, price | Closed; free beta | MIT, free |
| Platforms | macOS 13+ | macOS 13+ |
| Permissions | Accessibility | Accessibility; Automation per browser for tab lists; optional Screen Recording for activation-only local Vision OCR fallback & `:screenshot screen` |
| Hints from | Accessibility tree, search first | Accessibility tree (with optional local Vision OCR fallback on ANE), labels first with instant `/` live search pivot |
| Pointer modes | Search, labels after a delay, click/right/double/modifier click, continuous mode (alpha), arrows and scrolling (alpha) | 3-primitive targeting (`f` + live `/` search + `--multi`, `s` text/word jump, `F` grid/bisect), hover-then-rehint, pointer mode, drag, select |
| Beyond pointing | Menu-command search, window switching, emoji with `:` | NORMAL mode, flashlight (`@menus`, `@windows`, `@emojis`, `!claude`/`!chatgpt`), local dictation, Universal Switcher, scratchpad, status bar, widgets, popups, window placement, tiling, plugins |
| Configuration | Settings window | One TOML file, live reload, CLI, composable lazy `FlashModule`s |
| Maintenance | v0.12.2, July 2025; sparse | Actively maintained |

## Where Shortcat is stronger

- **Search as the primary interaction.** One palette finds buttons, menu
  items, windows (including minimized ones) and emoji. For people who would
  rather type a word than read labels, it is the more direct tool.
- **Minimized and background windows** are reachable from the same palette.
- **Zero configuration.**

## Where Flash is stronger

- **Labels first, search second.** Flash shows labels immediately;
  `--search` types visible text. Shortcat shows labels only after a delay
  (two seconds by default); Flash's cold activations measure 9 to 26 ms on
  an M4 Pro ([performance](../performance.md)).
- **Open source, actively released, documented privacy.** Shortcat users
  complained in 2022 that diagnostics collection had no opt-out.
- **A file, a CLI and a modal layer.** Shortcat has no file, CLI, API or
  per-app configuration documented.
- **Grid, pointer mode, drag and selection** for what search cannot reach.
- **Everything after the click** (bar, widgets, popups, plugins).

## Flash features you might like

- Press `/` while `f` labels are up to pivot instantly into live fuzzy search
  with `Cmd+<label>` hybrid picking, or bind `mouse target --search` directly.
- `<leader>m` (or `:flashlight @menus print`) searches the frontmost app's menu
  items on demand without slowing down bare Flashlight opens
  ([flashlight](../flashlight.md)).
- `:flashlight @emojis fire` replaces the `:` emoji search.
- `mouse text` (`s`) types 1–2 visible characters (or `Space` for word starts)
  then a short label.
- `--multi` keeps hints up for several clicks, the continuous mode Shortcat
  marks alpha.

## Moving from Shortcat

| Shortcat | Flash |
| --- | --- |
| Palette hotkey | `["flash", "mouse", "target", "--search"]` |
| Labels | `["flash", "mouse", "target"]` |
| Menu commands | `["flash", "mode", "flashlight", "--query=@menus"]` |
| Emoji `:` | `:flashlight @emojis <name>` |
| Continuous mode | `mouse target --multi` |
| Scrolling (alpha) | NORMAL mode scroll keys |

```toml
[mode.all.mappings]
"cmd+shift+space" = ["flash", "mouse", "target", "--search"]
"cmd+ctrl+alt+space" = ["flash", "mode", "flashlight"]
```

*Checked 2026-10-14 against
[shortcat.app](https://shortcat.app), its
[docs](https://shortcat.app/docs) and
[changelog](https://shortcat.app/changelog-raw).*

**Related alternatives:** [Homerow](homerow.md) · [Wooshy](wooshy.md) · [Vimac](vimac.md) · [Superkey](superkey.md) · [Scoot](scoot.md)
