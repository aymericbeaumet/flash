# Flash and Wooshy

[Wooshy](https://wooshy.app), by the author of kindaVim, "searches the whole
macOS UI, including the Dock, the left menu bar and the right status bar,
and clicks." It is closed source Swift for macOS 14.6+, full-featured for
free "but takes some random naps", with a $3.88/month or $46.28/year
subscription to remove them. Version 51 shipped on 2026-10-08, after about
twenty releases since January 2025.

| | Wooshy | Flash |
| --- | --- | --- |
| License, price | Closed; free with naps, or subscription | MIT, free |
| Platforms | macOS 14.6+ (older builds for Ventura and Monterey) | macOS 13+ |
| Permissions | Accessibility | Accessibility; Automation per browser for tab lists; optional Screen Recording for activation-only local Vision OCR fallback (`[hints] ocr_fallback`) and `:screenshot screen` |
| Targets | Fuzzy search over the whole UI: windows, Dock, menu bar, status bar; role search; `*` lists all | Labels over the focused window; `--scope=screen` for every app; `--scope=system` for Dock, menu bar and notifications |
| Actions | Click, Ctrl-Return right-click, Fn-Return double-click, modifier clicks, move without clicking, ⌘C copies the target's text | Click, right, double, move, drag, select, hover-then-rehint, text/word jump (`mouse text`), multi |
| Integration | Karabiner `WsInputStatus` variable, `wooshy://` URL scheme, distributed notifications | `flash <topic> <action>` CLI, `[mode.apps]` per bundle |
| Beyond pointing | The Inspector shows which terms reach an element | NORMAL mode, flashlight, status bar, widgets, popups, window placement, plugins |
| Maintenance | Version 51, October 2026; monthly | 2.0.0, November 2026 |

## Where Wooshy is stronger

- **Search across the whole UI at once.** Dock, menu bar, status items and
  every window are one search space; Flash labels one surface per command.
- **Role search and `*`** list everything an app exposes, which is also a
  good debugging tool.
- **Yank a target's metadata** (role, identifiers) with ⌘C; Flash copies
  its text or URL only.
- **Designed for fast typists** and for pairing with kindaVim, by the same
  author, so Vim keys drive the result list.
- **Karabiner integration** through a shared variable.

## Where Flash is stronger

- **Labels and a grid.** Wooshy has neither (a label-mode request, #146, is
  open), so an unlabeled control or a canvas is out of reach.
- **Free, open source, no naps.**
- **A file, a CLI and per-app tables**; Wooshy configures through its GUI
  and Karabiner conditions.
- **A built-in modal layer** rather than a separate Vim app.
- **Everything after the click.**
- **Lower macOS floor** for current releases (13 against Wooshy's 14.6).

## Flash features you might like

- `mouse target --search` is Wooshy's input over the focused window, and
  `mouse target --scope=screen` labels every app on the screen.
- `:flashlight @menus` finds menu items by name; `@system` lists
  system actions ([flashlight](../flashlight.md)).
- `mouse target --copy-text` labels the targets with text and copies the one
  you pick, as Wooshy's ⌘C does; `--copy-url` copies a link's URL, and
  `mouse text --select` selects text between two visible positions (`Space` for
  word starts).
- NORMAL's `y` copies immediately.

## Moving from Wooshy

| Wooshy | Flash |
| --- | --- |
| Open the input | `["flash", "mouse", "target", "--search"]` in the focused window; `mouse target --scope=screen` labels every app |
| Dock, menu bar, status bar targets | `mouse target --scope=system` (or `Shift-Tab` inside `f`) |
| Ctrl-Return right-click | `mouse target --secondary`, or `cf` in NORMAL |
| Shift-Cmd-Return move only | `mouse target --move` |
| ⌘C yank | `mouse target --copy-text`; `--copy-url` for a link's URL |
| `wooshy://openTheInput` | `flash mouse target --search` |
| kindaVim for Vim keys | NORMAL mode ([normal mode](../normal-mode.md)) |

```toml
[mode.all.mappings]
"cmd+shift+space" = ["flash", "mouse", "target", "--search"]
"cmd+shift+alt+space" = ["flash", "mouse", "target", "--scope=screen"]
```

*Checked 2026-10-14 against
[wooshy.app](https://wooshy.app), its
[docs](https://docs.wooshy.app) and the
[release notes](https://github.com/godbout/Wooshy.blahblah).*
