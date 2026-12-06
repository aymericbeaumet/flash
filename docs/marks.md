# Marks

Marks are single-key bookmarks (`a`–`z` and `0`–`9`) that let you jump straight
back to an exact spot on your Mac — not just an app, but the specific window,
browser tab, or tmux window you were working in. Because marks are saved to
disk, they survive both app restarts and Flash restarts.

Each slot stores a full location mark (`LocationMark`): the focused app's
process ID and bundle identifier, the exact window (`window_number` and
`window_title`) so multiple windows of the same app stay distinct, and any
active in-app context (`tab_url` for a browser tab, `tmux_target` for a tmux
window).

## Quick start

In NORMAL mode, Vim's mark keys work out of the box:

- Press **`m{x}`** (for example `ma`) to save your current window, browser tab,
  or tmux window as mark `a`.
- Press **`'{x}`** or **`` `{x} ``** (for example `'a`) to jump right back.
- Press **`''`** to toggle back to where you jumped from (or `ctrl+o` /
  `ctrl+i` to step through window movement history).

Prefer global shortcuts without NORMAL mode, or dedicated `<leader>` bindings?
Add them in `~/.config/flash/flash.toml`:

```toml
[mode.all.mappings]
"cmd+ctrl+1" = ["flash", "mark", "jump", "--letter=1"]
"cmd+ctrl+shift+1" = ["flash", "mark", "set", "--letter=1"]
```

## Commands

```text
flash mark set --letter=a
flash mark jump --letter=a
```

The same words run from the command line (`:mark set --letter=a`) and in a
mapping. A letter is one ASCII letter or digit; `A` is the mark `a`, and
anything else is rejected, so a typo never makes a mark.

`mark set` saves the window location you were working in, never Flash itself,
even when you run it from Flash's command line. `mark jump` restores the exact
window (by `window_number` first, then `window_title`) and any saved browser
tab or tmux target; if that window or process is gone, Flash raises another
running copy of the app (updating the mark) or launches it. A jump joins
Flash's window-level movement history (`ctrl+o` / `ctrl+i`), so `movement back`
returns to the exact window you came from. Neither command changes mode.

## Keys

NORMAL reads Vim's mark keys: `m{x}` saves the focused window location as mark
`x`, and `'{x}` or `` `{x} `` jumps right back to it (`''` jumps back to before
the last jump). They give way to any mapping on the same
keys: `mf`, `mF` and `ms` stay the mouse moves (set those three marks with
`mark set --letter=f` and so on), and a `'a` your configuration binds runs
instead of jumping to mark `a`, while `'d` still jumps. Bind other keys like
any command:

```toml
[mode.all.mappings]
"cmd+ctrl+[" = ["flash", "mode", "normal"]  # turns Flash's modes on; once per config
"cmd+ctrl+i" = ["flash", "mode", "insert"]

[mode.normal.mappings]
"<leader>a" = ["flash", "mark", "jump", "--letter=a"]
```

## Storage

The 36 slots are owned by the Seatbelt-sandboxed, on-demand `marks` plugin and
persist (`0600`) to
`~/Library/Application Support/Flash/Plugins/marks/marks.json`. Flash migrates
any legacy `Flash/marks.json` (or `Plugins/marks/share/marks.json`) there
automatically before spawning the plugin, and decodes both full location marks
and older app-only JSON entries cleanly.
[Privacy](privacy.md#data-stored-on-your-mac) lists everything Flash stores.
