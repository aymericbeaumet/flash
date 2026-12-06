# Coming from macOS

You do not need to know Vim, memorize a wall of shortcuts, or put your mouse
away to get real value from Flash. Think of Flash as a quiet set of keyboard
and voice upgrades you can turn on one piece at a time, inside a single plain
text file (`~/.config/flash/flash.toml`).

If you have not installed Flash yet, start with
[Install and update](install.md) (`brew install --cask aymericbeaumet/tap/flash`)
and grant Accessibility when prompted.

## Nothing you already know breaks

Every habit you have built on macOS stays intact from day one:

- `⌘C`, `⌘V`, `⌘W`, `⌘T`, `⌘Tab`, `⌘Space`, trackpad gestures, and your mouse
  keep working exactly as they always have.
- Flash activates only the subsystems (`FlashModule`s) your `flash.toml` asks
  for. Everything else stays dormant with zero background work — run
  `flash resident status` at any time to see what is active and what is asleep.
- Every edit reloads live as soon as you save. Open your config from the
  menu-bar icon (**Open Configuration**), browse your live bindings visually in
  [browser help](help.md) (`flash help show`), and stop at whichever stage
  below feels right for you — even stage 1.

Each snippet below uses standard TOML. When you combine ideas from different
stages into one `flash.toml`, merge their lines under a single
[`[mode.all.mappings]`](config:mode.all.mappings) header rather than declaring
the same table twice.

## Stage 1 — Start with one everyday win

Pick the single itch you want to scratch today and leave everything else out of
your file. You can live happily at stage 1 forever.

### Local on-device voice dictation (`⌥Space`)

Speak into any app on Apple Silicon (macOS 14+) with `Parakeet Ultra` CoreML
and `Silero VAD` running locally on the Apple Neural Engine — no cloud upload,
no floating recorder window, and audio stays strictly in RAM. List your
preferred microphones in priority order without changing macOS's system input;
Flash skips whichever ones are unplugged. See
[dictation](dictation.md#quick-setup) for placing models (or reusing VoiceInk's
model folder).

```toml
[dictation]
enabled = true
microphones = ["Studio Display Microphone", "MacBook Pro Microphone"]

[mode.all.mappings]
"alt+<space>" = ["flash", "dictate", "toggle"]
```

### Click any link or button with hints (`⌘⇧Space`)

Press **⌘⇧Space** and Flash stamps short labels over every button, link, tab,
and text field in the focused window. Type the label to click it — in Safari,
Finder, Mail, Slack, System Settings, or any app that talks to macOS
Accessibility.

While hints are up, type `/` to filter visible controls by text, press
`Shift-Tab` to widen the scope (`app → screen → system`, reaching the Dock and
menu bar), or press `Escape` to cancel. This is the one mapping Flash includes
in your starter file; see [hints](hints.md).

```toml
[mode.all.mappings]
"cmd+shift+space" = ["flash", "mouse", "target"]
```

### Crisp half and full window tiling (`⌥H/J/K/L/M`)

Snap the focused window to either half, top or bottom, or fill the usable frame
— no extra window-snapping utility needed. Option chords leave every `⌘` app
shortcut untouched (if you use Option to type accented letters, swap `alt+` for
`ctrl+alt+`). Add `--position=centered` or `--screen=+1` to send a window to
the next display; see [windows](windows.md).

```toml
[mode.all.mappings]
"alt+h" = ["flash", "window", "move", "--position=lefthalf"]
"alt+j" = ["flash", "window", "move", "--position=bottomhalf"]
"alt+k" = ["flash", "window", "move", "--position=tophalf"]
"alt+l" = ["flash", "window", "move", "--position=righthalf"]
"alt+m" = ["flash", "window", "move", "--position=maximized"]
```

### Flashlight command bar (`⌘Space`)

Open one search bar across your apps (with icons), open browser tabs, windows,
emoji (`@emojis`), inline math and currency (`1234 eur in usd`), search bangs,
and direct `!claude` / `!chatgpt` desktop prompting — even combining with
`⌥Space` to dictate your prompt straight in. If you want to keep `⌘Space` for
Spotlight while trying Flash, bind `cmd+ctrl+alt+space` first; see
[flashlight](flashlight.md).

```toml
[mode.all.mappings]
"cmd+<space>" = ["flash", "mode", "flashlight"]
```

## Stage 2 — Stay on the keyboard a little longer

Once your first shortcut feels natural, add a few everyday helpers under the
same `[mode.all.mappings]` table:

- **Mouse grid for unlabelled spots.** When a canvas, chart, or custom widget
  has no Accessibility label (or no Screen Recording grant for local Vision OCR
  fallback), `mouse grid` divides the screen like the left half of your
  keyboard (`1` top-left to `b` bottom-right). Each keypress zooms deeper into
  that cell and the last step clicks; `Backspace` steps back, `Tab` moves to
  the next display ([mouse grid](mouse-grid.md)).
- **Fast app and window switching.** Bind `alt+tab` to the Universal Switcher
  (`window switch`) for a hold-to-cycle list of every window across every app
  and Space, with hint labels and `⌘1–⌘9` instant jump, while macOS's `⌘Tab`
  stays untouched. Bind `app open` for an app you reach for constantly, or
  `scratchpad toggle` for a centered drop-down window that hides back out of
  your way on the next press.
- **Clipboard history.** Search and paste anything you copied earlier with
  `!clip`, pin favourites with `⌘P`, paste plain text cleanly into terminals,
  and rely on automatic skipping of password-manager secrets
  ([clipboard](clipboard.md)).
- **System, media and audio actions.** Toggle light and dark appearance, keep
  your Mac awake with `caffeinate toggle` (no separate menu-bar utility), run
  media controls, or switch output devices with `audio output`
  ([audio devices](audio.md)).

```toml
[mode.all.mappings]
"cmd+shift+space" = ["flash", "mouse", "target"]                                  # click by label
"cmd+shift+alt+space" = ["flash", "mouse", "grid"]                                # keyboard grid
"alt+tab" = ["flash", "window", "switch"]                                         # window switcher
"alt+return" = ["flash", "scratchpad", "toggle", "--app=Ghostty"]                 # drop-down window
"cmd+ctrl+n" = ["flash", "app", "open", "--name=Notes"]                           # jump to Notes
"cmd+ctrl+v" = ["flash", "mode", "flashlight", "--query=!clip", "--restore-mode"] # clipboard history
"cmd+ctrl+d" = ["flash", "appearance", "toggle"]                                  # light / dark mode
"cmd+ctrl+c" = ["flash", "caffeinate", "toggle"]                                  # keep Mac awake
"cmd+ctrl+p" = ["flash", "key", "system", "--key=media_play"]                     # play / pause
```

## Stage 3 — Shape your workspace

Whenever you want less menu-bar clutter and quick visibility without leaving
what you are reading, Flash can draw a top bar, hover popups, desktop widgets,
and quiet threshold alerts from the exact same file:

- **Optional status bar.** Setting `enabled = true` under
  [`[statusbar]`](config:statusbar) places a crisp tmux-format bar along the
  top edge and auto-hides macOS's native menu bar. Move your pointer to the top
  edge whenever you want Apple's menu bar back, or set `enabled = false` to
  restore it cleanly ([status bar](statusbar.md)).
- **Terminal popups for tools you already trust.** Flash connects to maintained
  CLI tools instead of rebuilding them. Wrap a bar label in `#[popup=btop]` to
  hover-open `btop` — or do the same for `tokscale`, `calcurse`, or `newsboat`
  — inside a real terminal. Install those tools on your `PATH` however you
  prefer (for example with `mise` or Homebrew). With `pause_hidden = true`, a
  persistent monitor like `btop` freezes while hidden so it uses zero idle CPU
  ([popups](popups.md)).
- **Desktop widgets.** Passive, click-through status lines rendered above your
  wallpaper and below Finder icons and every app window. When an app window
  covers a widget, Flash pauses its sampling automatically
  ([desktop widgets](widgets.md)).
- **Threshold monitors.** Built-in alerts watch low battery, startup-disk
  usage, and memory pressure, and you can tune any threshold or add `notify =
  true` to send rises to Notification Center ([monitors](monitors.md)).

```toml
[statusbar]
enabled = true
template = """
#[align=left]#[pill]#{flash.mode}#[nopill] #{flash.focused_app_name}
#[align=right]#{?flash.calendar.next,#{flash.calendar.next} · ,}#[popup=btop]#[label]CPU#[default] #{p-3:flash.sysinfo.cpu_label} #[label]MEM#[default] #{p-3:flash.sysinfo.memory_label}#[nopopup] · %a %d %b %H:%M
"""

[popup.btop]
command = ["btop"]
size = "90%x85%"
persistent = true
pause_hidden = true

[widgets.system]
anchor = "top_right"
template = """
CPU #[meter=20]#{flash.sysinfo.cpu_percent}#[nometer] #[spark]#{flash.sysinfo.cpu_history}#[nospark]
MEM #[meter=20]#{flash.sysinfo.memory_percent}#[nometer]
"""

[monitors.disk]
warning = 80
notify = true
```

## Stage 4 — Try resting in NORMAL mode when you're curious

Stages 1 through 3 never take over plain letter keys. Stage 4 is optional —
and for many people, the moment Flash clicks into something genuinely joyful.

### Two gears for one keyboard

Instead of stretching across `⌘` plus two modifiers or hopping to the trackpad
every few seconds, your keyboard shifts between two clear gears:

- **Typing gear (`INSERT`)** is ordinary macOS. Every letter types text,
  `⌘C`/`⌘V` copy and paste, and `Escape` closes popovers and dialogs.
- **Navigation gear (`NORMAL`)** turns single letters into calm, uniform
  actions across every app: `f` clicks any link or button, `j` and `k` scroll,
  `t` opens a tab, `x` closes it, `/` searches the page. Any key without a
  binding is safely swallowed instead of scattering stray letters into an open
  document.

Turn the modes on by adding both shortcuts together (pick any free chords you
like — `⌘⌃[` and `⌘⌃I` are easy defaults):

```toml
[mode.all.mappings]
"cmd+ctrl+[" = ["flash", "mode", "normal"]
"cmd+ctrl+i" = ["flash", "mode", "insert"]
```

You almost never have to babysit the gear shift:

- **Dropping into typing gear is automatic when you intend to type.** Click any
  app window with your mouse or trackpad, click a text field or terminal with
  `f` (or anywhere in an app with `F`), press `i`, or run a typing command like
  `/` (Find), `t` (new tab), or `gi` (focus the first text box). Clicking
  links, buttons, or tabs keeps you smoothly in navigation gear.
- **Stepping back to navigation gear is always yours.** Because bare `Escape`
  belongs to the focused app while you are typing (so closing sheets, dropdowns,
  and autocomplete still feels native), press your `mode normal` shortcut
  (`⌘⌃[` above) whenever you finish typing and want navigation gear back.
  Inside navigation gear itself, `Escape` cancels hints, the mouse grid, or a
  half-typed sequence, steps out of a text field back to page keys, and once
  nothing is open passes `Escape` straight through to the app.
- **Zero-stress safety net.** If keys ever seem to stop typing, you are simply
  in `NORMAL` — click the window or press `⌘⌃I` (or `i`) to return to typing at
  once. The menu-bar icon and status-bar pill always show the active gear. If
  you decide you prefer plain chords, delete those two lines and save.

See [normal mode](normal-mode.md) and [INSERT](insert-mode.md) for the exact
rules, and [keyboard layouts](configuration.md#find-the-setting) if you type on
Colemak, Dvorak, Bépo, or switch to a non-Latin input source.

### Familiar macOS actions in NORMAL mode

| On macOS | In Flash (`NORMAL`) | Notes |
| --- | --- | --- |
| Click a link or button | `f` then its label | `cf` right-clicks, `df` double-clicks, `mf` hovers (and re-hints revealed buttons), `s` jumps to visible text, `F` opens the grid |
| Drag or highlight with mouse | `v` (`V` for whole lines) | Outside text: drags with the mouse button held ([HOLD](hold-mode.md)); inside a text field you engaged: selects text ([VISUAL](visual-mode.md)) |
| Two-finger scroll | `j` / `k`, `ctrl+d` / `ctrl+u` | Down/up or half a page; `gg` and `G` jump to top and bottom |
| Focus address bar (`⌘L`) | `f` on the bar, or `:url edit` | `gi` focuses the first text input and enters typing gear; you can also bind `url edit` to any key (see Stage 5) |
| New tab (`⌘T`) | `t` | Opens a tab and enters typing gear right away |
| Close tab (`⌘W`) | `x` | `X` reopens the last closed tab; `ctrl+w q` closes the whole window |
| Switch tabs (`⌘⇧[` / `⌘⇧]`) | `gT` / `gt` (or `J` / `K`) | `g1`–`g9` jumps by position; works in browsers, Finder, and tmux |
| Back / forward (`⌘[` / `⌘]`) | `H` / `L` | Uses the app's own history outside an engaged text field |
| Switch apps (`⌘Tab`) | `]a` / `[a` | `⌘Tab` still works in typing gear, or bind `alt+tab` to `window switch` |
| Switch windows (`` Cmd-` ``) | `]w` / `[w` | `:ls` opens the Universal Switcher; `ctrl+w h/j/k/l` moves focus by direction |
| Copy / paste (`⌘C` / `⌘V`) | `y` / `p` | Uses the system clipboard; `⌘C` and `⌘V` stay unchanged in typing gear |
| Undo / redo (`⌘Z` / `⌘⇧Z`) | `u` / `ctrl+r` | Runs the focused app's own undo stack |
| Find (`⌘F`, `⌘G` / `⌘⇧G`) | `/`, then `n` / `N` | `/` enters typing gear for your query; `n` and `N` stay in navigation gear |
| Search app menu bar | `<leader>m` | Searches every menu item in the focused app (`\` is the default `<leader>`) |
| See every active key | `?` | Opens the interactive keyboard map in [browser help](help.md) |

## Stage 5 — Make it unmistakably yours

As your workflow settles, trim anything that gets in your way and tune the
rest:

- **Remap or turn off any default.** Under
  [`[mode.normal.mappings]`](config:mode.normal.mappings), bind any key to a
  two-word command (`["flash", "<topic>", "<action>"]`) or set it to `false` to
  disable an inherited default completely ([mapping syntax](mappings.md)).
- **Per-app exceptions and window rules.** Override a single key inside one app
  by its bundle ID under `[mode.apps."<bundle-id>".normal.mappings]`, and add
  `[[window_rules]]` entries to place matching windows the first time they open
  — if you drag a window elsewhere later, Flash respects your move.

```toml
[mode.all.mappings]
"cmd+ctrl+[" = ["flash", "mode", "normal"]
"cmd+ctrl+i" = ["flash", "mode", "insert"]

[mode.normal]
leader = "<space>"

[mode.normal.mappings]
"x" = false                                      # never close a tab on a single key
"go" = ["flash", "url", "edit"]                  # focus the browser address bar
"<leader>w" = ["flash", "window", "switch"]      # open the Universal Switcher

[mode.apps."com.apple.Safari".normal.mappings]
"r" = false                                      # disable single-key reload in Safari

[[window_rules]]
bundle_id = "com.apple.Notes"
position = "righthalf"
```

- **Enable only the plugins you actually use.** Bundled plugins run as isolated
  per-plugin processes (most inside a macOS Seatbelt sandbox). Audit which ones
  match the apps and CLIs installed on your Mac, and write an explicit flat
  [`[plugins]`](config:plugins) `enabled` list when you are ready:

```sh
flash plugins audit            # preview detected apps and matching plugins
flash plugins audit --write    # write [plugins] enabled = [...] to flash.toml
flash config check             # validate flash.toml without restarting
flash resident status          # see active vs. dormant modules
flash resident doctor          # check permissions, hotkeys and plugin health
```

Run `flash plugins disable --id=<id>` or `flash plugins enable --id=<id>` any
time you want to toggle one plugin ([plugins](plugins.md)). Whenever something
behaves unexpectedly, `flash resident doctor` is the fastest first stop
([troubleshooting](troubleshooting.md)).

## Honest boundaries — what stays macOS

Flash is opinionated about what it leaves alone so your Mac still feels like a
Mac:

- **Native text editing stays in your apps.** In `INSERT`, your apps own every
  keystroke. Even in `NORMAL`, Flash reads, moves, selects, copies, and pastes
  without deleting, cutting, or rewriting text behind an app's back — so native
  undo, autocorrect, and formatting never break.
- **System shortcuts stay yours.** Flash never takes over `⌘Space`, `⌘Tab`,
  `` Cmd-` ``, `⌘C`, `⌘V`, or `Escape` unless you write that mapping yourself.
  Your trackpad gestures and mouse remain first-class at all times.
- **Full-screen apps, canvases, and games stay untouched.** Apps that expose no
  Accessibility tree (games, remote desktops, custom GPU canvases) are never
  scraped in the background. Use your mouse, drop onto any coordinate with the
  [mouse grid](mouse-grid.md), or grant Screen Recording only if you want the
  on-demand, strictly in-RAM local Apple Vision OCR fallback
  ([`[hints] ocr_fallback`](config:hints.ocr_fallback)).
- **Private by construction.** One native process, no System Integrity
  Protection (SIP) changes, no accounts, no analytics, no Input Monitoring
  permission, and no keystroke logging ([privacy](privacy.md)).
- **Great tools stay welcome.** Flash happily runs alongside Karabiner-Elements,
  BetterTouchTool, Raycast, Alfred, iStat Menus, or dedicated tilers, and hosts
  CLI tools like `btop`, `newsboat`, `calcurse`, and `tokscale` right inside
  popups. Keep whatever already works well for you
  ([comparison and FAQ](comparison.md)).

## Where to next

- [Getting started](getting-started.md) — compact copy-pasteable recipes and
  the quick walkthrough.
- [How Flash works](concepts.md) — one-page map of the config file, two-word
  commands, modes, and surfaces.
- [Coming from Vim](vim.md) — if you later want counts, registers, marks,
  macros, or text motions.
- [Alternatives](alternatives/README.md) — fair side-by-side comparisons and
  migration guides for other macOS and Linux tools.
- [Troubleshooting](troubleshooting.md) — permissions, shortcut conflicts, and
  recovering quickly with `flash resident doctor`.
