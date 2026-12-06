# Flash and AltTab

> **Quick verdict:** Looking for a lightweight AltTab alternative for macOS that never asks for Screen Recording? Choose **Flash** if you want hold-to-cycle `Option-Tab` switching *plus* one-key hint labels, `Cmd+1..9` instant jump, and `@windows` search in one free MIT app with zero Screen Recording permission for window switching. Keep **AltTab** if you want live window thumbnails and full-size previews.

[AltTab](https://alt-tab.app) brings "Windows alt-tab on macOS": hold a
modifier, press Tab to walk through every window of every app, release to
switch. It is free GPL-3.0 software for macOS 12 and later, about 16,000
GitHub stars, very active (361 releases since 2018), with a paid AltTab Pro
that adds search, more styles, auto-size and extra shortcuts.

It shows each window as a thumbnail, an app icon or a title, with a full-size
preview of the selected one, and lists minimized windows, hidden apps' windows
and windows on other Spaces with a badge saying where each one is.

Flash's Universal Switcher (`window switch`) gives you both worlds: bind a
modified chord like `alt+tab` for classic **hold-to-cycle** (hold `Option`, tap
`Tab`, release `Option` to switch), or open it with `:ls` / a NORMAL sequence
and jump directly to any window via its one-key hint label or `Cmd+1..9`. Flash
binds no Option-Tab by default, so AltTab keeps it if you run both.

| | AltTab | Flash |
| --- | --- | --- |
| License, price | GPL-3.0, free; Pro paid | MIT, free |
| Platforms | macOS 12+ | macOS 13+ |
| Permissions | Accessibility; Screen Recording for thumbnails and previews | Accessibility (zero Screen Recording for window switching) |
| Default chord | Option-Tab, configurable | None; `:ls`, or bind `alt+tab` for hold-to-cycle |
| Rows | Thumbnails, app icons or titles; a full-size preview | App icon, app name, window title, a badge; no thumbnails |
| Windows listed | Every app, minimized, hidden and other Spaces | Every app, minimized, hidden and other Spaces Flash has seen |
| Picking | Hold and Tab, arrows, the mouse; search in Pro | Hold-to-cycle modifier release, one hint label key, `Cmd+1..9`, or Tab/arrows + Return |
| Configuration | GUI preferences | TOML, live reload, `flash window switch` CLI |
| Hints, modes, bar | None | Yes |

## Where AltTab is stronger

- **Thumbnails and a live preview.** Flash captures no window thumbnails for
  the switcher, so its rows are an icon and a title; telling two windows of one
  app apart takes a distinct title.
- **Windows on other Spaces from the start.** AltTab lists them the moment
  it runs; Flash lists a window on another Space once it has seen it: you
  focused it, or its Space was active, since Flash started.
- **Mouse support, styles, and blacklists.** AltTab offers pointer selection,
  custom visual themes, Space-only filtering, and an app blacklist in a
  preferences window. Flash supports per-shortcut filters (`--app=current`,
  `--screen=current`, `--sort=mru|title|app`) and in-panel row actions
  (`Cmd+W` close, `Cmd+M` minimize, `Cmd+H` hide, `Cmd+Q` quit).
- **Older macOS**, back to 12.

## Where Flash is stronger

- **Hold-to-cycle plus one-key jumps.** Hold `Option` and tap `Tab` just like
  AltTab, OR hit any row's hint label or `Cmd+1..9` to jump to the fifth window
  in one keystroke instead of four Tabs.
- **No Screen Recording permission for switching**, and nothing about your
  windows leaves memory: the unified catalog is held in Flash's process and
  never written to disk.
- **Single-key scratchpad and unified `ctrl+w`.** `scratchpad toggle` toggles a
  centered floating drop-down app on one hotkey, and `ctrl+w h/j/k/l` moves
  seamlessly across tmux panes and OS windows.
- **It is part of the same keyboard layer**: the switcher sits next to
  `window focus --direction`, `app previous`, full location marks, hints,
  local dictation and the flashlight, all in one file.

## Flash features you might like

- `window focus --direction=left|right|up|down` and `ctrl+w h|j|k|l` in
  NORMAL move across tmux panes and OS windows by position ([windows](../windows.md)).
- `scratchpad toggle --app=Ghostty` toggles a floating drop-down window on one
  hotkey ([scratchpad](../windows.md#single-key-floating-scratchpad)).
- `app previous` / `app next` (`[a` and `]a`) flip between apps; full location
  marks (`m{x}` / `'{x}`) bring back an exact window, tab or tmux target by
  letter.
- The flashlight (`:flashlight`, `@windows`, `Cmd+1..9`) searches windows,
  apps, browser tabs and more by name.

## Moving from AltTab

| AltTab | Flash |
| --- | --- |
| Hold Option, press Tab | Bind `"alt+tab" = ["flash", "window", "switch"]` in `[mode.all.mappings]` (or `:ls` without a hold) |
| Shift-Tab, arrows | The same while the list is up |
| Release Option to switch | Release the held chord modifier, or press Return, `Cmd+1..9`, or the row's hint label |
| Escape to cancel | The same, or a click |
| Click a thumbnail | Type the row's hint label or `Cmd+1..9` |
| Search (Pro) | The flashlight: `:flashlight @windows` |
| Shortcut for this app's windows only | `window next` / `window previous` (`]w` / `[w` in NORMAL) |
| Close, minimize, hide or quit the selected window | Switch to it, then `window close`, `window minimize`, `app quit` |
| Shortcut on Command-Tab | Not available: Command-Tab stays the system's app switcher; use `alt+tab` or any other chord |

Both run side by side: Flash binds no Option-Tab by default, so AltTab keeps it
unless you map `alt+tab` in Flash. To use Flash's Universal Switcher with
hold-to-cycle and a NORMAL sequence:

```toml
[mode.all.mappings]
"cmd+ctrl+[" = ["flash", "mode", "normal"]  # turns Flash's modes on; once per config
"cmd+ctrl+i" = ["flash", "mode", "insert"]
"alt+tab" = ["flash", "window", "switch"]

[mode.normal.mappings]
"<leader>w" = ["flash", "window", "switch"]
```

*Checked 2026-10-22 against the AltTab [site](https://alt-tab.app) and
[repository](https://github.com/lwouis/alt-tab-macos).*

**Related alternatives:** [Contexts](contexts.md) · [Witch](witch.md) · [rcmd](rcmd.md) · [Rectangle](rectangle.md) · [Raycast](raycast.md)
