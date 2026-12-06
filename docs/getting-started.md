# Getting started

Flash is built like a **self-serve modular shop**: take the one piece you want
today and leave everything else asleep, or grow step by step into a calm,
keyboard-driven Mac — nothing you already know breaks, and your mouse,
trackpad and standard `⌘` shortcuts keep working the whole time.

Flash's lazy `FlashModule` system activates only the subsystems your
`flash.toml` actually configures — verify what is active vs. dormant on your
Mac at any time with `flash resident status`. Once Flash is running, `:help`
(or `flash help show`) opens this documentation locally alongside your live
mappings and setup checklist.

New to modal keyboards? Start with [Coming from macOS](macos.md) to grow into
Flash in five gentle stages, or jump to [Coming from Vim](vim.md) if Vim keys
are already in your fingers.

These instructions describe Flash 2.0 and later. Upgrading from 1.1? Command
and configuration names changed: the
[upgrade notes](https://github.com/aymericbeaumet/flash/blob/main/CHANGELOG.md#upgrading-from-11)
say what to write instead. A nightly tracks `main`; a feature branch
requires a [development build](development.md).

## Install

```sh
brew install --cask aymericbeaumet/tap/flash
```

[Install and update](install.md) covers the requirements, the download from
GitHub, the first launch (allowing Flash to open, then the Accessibility
grant), the `flash` command, updates and uninstalling. Come back once
`flash resident doctor` reports Accessibility granted.

## Build your own Flash (self-serve recipes)

Because unused subsystems never start, you can adopt Flash for a single job
with zero extra overhead and layer on more later. Copy any of these five
minimal `~/.config/flash/flash.toml` setups, save, and run `flash resident
status` to confirm that everything else stays dormant.

### 1. Voice dictation only (replaces VoiceInk)

Fast, 100%-local speech-to-text on Apple Silicon (`Parakeet Ultra` CoreML ANE +
`Silero VAD` + optional local Ollama `ministral-3:8b`). Zero Accessibility
hint walks, zero clipboard polling, and zero plugins start. See
[dictation](dictation.md) for placing or reusing VoiceInk's CoreML models.

```toml
[dictation]
enabled = true
microphones = ["Studio Display Microphone", "MacBook Pro Microphone"]

[mode.all.mappings]
"alt+<space>" = ["flash", "dictate", "toggle"]
```

### 2. Hints only (replaces Homerow / Vimac)

One hotkey for Accessibility hints (plus optional 100%-local Apple Vision OCR
fallback on opaque canvases and the keyboard grid when you need coordinates).
Regular typing stays untouched; NORMAL mode, Flashlight, clipboard history,
and the status bar stay dormant.

```toml
[hints]
ocr_fallback = true

[mode.all.mappings]
"cmd+shift+space" = ["flash", "mouse", "target"]
"cmd+shift+alt+space" = ["flash", "mouse", "grid"]
```

### 3. AI command bar + voice

Turn Flashlight into a voice-enabled command bar: press **⌘Space**, type
`!claude` or `!chatgpt` (or `!cgpt`), press **⌥Space** to speak your prompt,
press **⌥Space** again, and hit **Return** to launch a new desktop conversation
([desktop AI prompting](flashlight.md#claude-and-chatgpt-desktop-prompting)).
Hints, NORMAL mode, and the status bar remain dormant.

```toml
[dictation]
enabled = true

[mode.all.mappings]
"cmd+<space>" = ["flash", "mode", "flashlight"]
"alt+<space>" = ["flash", "dictate", "toggle"]
```

### 4. Status bar + terminal popups only (replaces SketchyBar)

A tmux-format top bar with live system metrics and a hoverable `btop` PTY
popup (`pause_hidden = true` freezes `btop` while hidden so it costs zero idle
CPU). Hints, NORMAL mode, Flashlight, and dictation stay dormant.

```toml
[statusbar]
enabled = true
template = "#[align=left]#[popup=btop]#[label]CPU#[default] #{p-3:flash.sysinfo.cpu_label} #[label]MEM#[default] #{p-3:flash.sysinfo.memory_label}#[nopopup]#[align=right]%a %d %b %H:%M"

[popup.btop]
command = ["btop"]
size = "90%x85%"
persistent = true
pause_hidden = true
```

### 5. Full Linux / Vim macOS workstation

Everything wired together in one file: persistent NORMAL mode with 3-primitive
targeting (`f` / `s` / `F`), Universal Switcher with hold-to-cycle (`⌥Tab`),
single-key floating terminal scratchpad (`⌥Return`), unified `ctrl+w h/j/k/l`
across tmux panes and OS windows, `!claude`/`!chatgpt` Flashlight (`⌘Space`),
local dictation (`⌥Space`), and the top status bar.

```toml
[dictation]
enabled = true

[statusbar]
enabled = true

[mode.all.mappings]
"cmd+ctrl+[" = ["flash", "mode", "normal"]
"cmd+ctrl+i" = ["flash", "mode", "insert"]
"cmd+<space>" = ["flash", "mode", "flashlight"]
"alt+<space>" = ["flash", "dictate", "toggle"]
"alt+tab" = ["flash", "window", "switch"]
"alt+return" = ["flash", "scratchpad", "toggle", "--app=Ghostty"]
```

## Step-by-step walkthrough

Prefer to explore one table at a time from the starter file Flash creates on
first launch? Walk through the sections below in order.

### 1. One hotkey

On first launch Flash creates `~/.config/flash/flash.toml` with one mapping:

```toml
[mode.all.mappings]
"cmd+shift+space" = ["flash", "mouse", "target"]
```

Try it in Finder first:

1. Open a Finder window and leave it focused.
2. Press **⌘⇧Space**. Labels appear on accessible controls.
3. Type the label on a sidebar folder. Flash clicks it and the folder opens.
4. Press the shortcut again, then type `/` to filter visible controls by text,
   `Shift-Tab` to cycle scope (`app → screen → system`), or Escape to cancel.

Your regular typing still works: NORMAL is opt-in. You can keep just this
hotkey and stop here. If nothing appears, check Accessibility and hotkey
conflicts in [troubleshooting](troubleshooting.md); opaque canvases can use
local Vision OCR fallback (`[hints] ocr_fallback`) or the
[grid](mouse-grid.md).

From a terminal, `flash mouse target` does the same job in the focused app.
Open the
file from the menu-bar icon (**Open Configuration**); changes apply as soon as
you save. In Flash's [browser help](help.md) (`?` in NORMAL or `:mappings`),
the [key mappings](/mappings) view lists every binding in effect, including
the ones plugins and your file add. [Hints](hints.md)
covers every way to click, move and select.

### 2. Grid and search

The starter file already lists these shortcuts, commented out: delete the
leading `#` to enable each one. In a file of your own, add them inside the
existing [`[mode.all.mappings]`](config:mode.all.mappings) table; TOML allows each table to be declared
only once.

```toml
[mode.all.mappings]
"cmd+shift+space" = ["flash", "mouse", "target"]                            # hints
"cmd+shift+alt+space" = ["flash", "mouse", "grid"]                          # keyboard grid
"cmd+ctrl+alt+space" = ["flash", "mode", "flashlight"]                      # search
```

In the grid, `1` is the top-left cell and `b` the bottom-right one. Each key
zooms into its cell with the same keys, and the last step clicks. Backspace
steps back, Tab moves to the next display; see [the mouse grid](mouse-grid.md).

Search opens on the flashlight; try `@emojis fire`, `1234 euros in dollars`,
`!claude explain this`, or press **⌘1–⌘9** to jump straight to any visible row.

Pick hotkeys that are free on your Mac. macOS uses Control-Space and
Control-Option-Space to switch input sources, and many editors use
Control-Space for completion.

### 3. Normal mode

Uncomment both entries in the starter's `[mode.all.mappings]` table (or add
them to your own; do not declare the table twice). Enable the entry and exit
shortcuts together:

```toml
[mode.all.mappings]
"cmd+ctrl+[" = ["flash", "mode", "normal"]
"cmd+ctrl+i" = ["flash", "mode", "insert"]
```

Press ⌘⌃[ and the status pill, if the bar is on, reads `NORMAL`. Keys to try
first, in a browser:

| Key | Does |
| --- | --- |
| `f` | Labels accessible controls; press `/` to filter by text, `Shift-Tab` to cycle `app → screen → system`, `Tab` for the grid, Escape cancels |
| `F` | The keyboard grid, for any screen coordinate (primary click on an app window enters INSERT immediately) |
| `s` | Text jump: type a visible character (or `Space` for word starts), then pick its hint |
| `mf` | Move pointer onto a target; if hover reveals new controls (like Slack or GitHub row buttons), Flash re-hints them automatically |
| `h` `j` `k` `l`, `ctrl+d` / `ctrl+u`, `gg` / `G` | Move what has focus (the caret in an engaged field, a list's selection, or scroll the view); half a page; top or bottom |
| `v` / `V` | Polymorphic: spatial HOLD drag/select outside text, Vim VISUAL selection inside an engaged field (`V` for linewise) |
| `gt` / `gT`, `t`, `x` | Next and previous tab, a new tab (enters INSERT), close the tab |
| `/`, then `n` / `N` | The app's own Find (enters INSERT to type) and its next and previous match (stays in NORMAL) |
| `ctrl+w h/j/k/l` | Unified directional focus: moves between tmux panes inside a terminal and crosses seamlessly into adjacent OS windows |
| `<leader>m` | Search the focused app's menu bar (`@menus`) on demand |
| `:` | The command line (`:ls`, `:tab next`, `:q`, `:help`); words abbreviate, `:ta nex` works |
| `?` | The live page of every mapping in effect |

While NORMAL is active, unmapped keys are swallowed instead of becoming stray
text. Flash enters INSERT cleanly whenever your action intends to type:
pressing `i` (or ⌘⌃I), clicking an app window physically or with `F`, clicking
an input or terminal with `f` (links, buttons, tabs, chrome, and terminal URLs
stay in NORMAL), or running typing-intent commands (`/`, `t`, `gi`, pane
splits).

Press your NORMAL shortcut (⌘⌃[) to return to NORMAL at any time; Escape
cancels hints without leaving NORMAL (with none up, it sends the app's own
Escape). NORMAL stays active across app and tab switches. See
[normal mode](normal-mode.md) for every binding, [INSERT](insert-mode.md) for
the exact transition rules, [coming from macOS](macos.md) for a plain-language
translation from everyday Mac shortcuts, [coming from Vim](vim.md) for your
Vim habits, and [troubleshooting](troubleshooting.md) if the keyboard seems
stuck.

### 4. Status bar and widgets

```toml
[statusbar]
enabled = true

[widgets.system]
anchor = "top_right"
template = """
CPU #[meter=20]#{flash.sysinfo.cpu_percent}#[nometer] #[spark]#{flash.sysinfo.cpu_history}#[nospark]
MEM #[meter=20]#{flash.sysinfo.memory_percent}#[nometer]
#{flash.processes.top_cpu}
"""
```

Tools used by terminal popups, such as btop or newsboat, must already be
installed on your login `PATH`; Flash does not install them.

The bar is off until you set `enabled = true`. It takes the top of the
screen, so macOS auto-hides its own menu bar while it is enabled; reaching
for the top edge still reveals it, and turning the bar off restores it.
Widgets sit on the desktop, below your windows. Start from the
[status bar example](examples/statusbar/README.md) or the
[widget examples](examples/widgets/README.md), and see
[widgets](widgets.md) for a conky migration table.

### 5. Remap or remove anything

Every default binding can be changed or removed, including the ones plugins
add; [mapping syntax](mappings.md) spells keys and chords:

```toml
[mode.normal.mappings]
"t" = false                                          # remove a default
"gs" = ["flash", "mouse", "target", "--scope=screen"]   # add your own
```

`flash config check` validates the file without the app running, so it fits in
a dotfiles CI job.

### 6. Plugins

[Plugins](plugins.md) add catalogs, actions, answers and status values. Build
a standalone zero-`unsafe` Rust plugin binary with `#[flash_plugin::main]` and
`#[flash_plugin::commands]` (each running in its own Seatbelt sandbox over a
one-shot `AF_UNIX` socket), write a standalone executable in any language, or
pin someone else's to a commit. Start with the [plugin cookbook](plugin-cookbook.md). If something
fails, start with [troubleshooting](troubleshooting.md) and the
[runtime](/state) view in browser help (`flash help show`).

## Where to next

Go at your own pace: [Coming from macOS](macos.md) translates familiar Mac
habits across five gradual stages, [Coming from Vim](vim.md) maps Vim keys and
ex commands onto NORMAL, [How Flash works](concepts.md) names the modes and
surfaces these steps used, and the [documentation's home](README.md) finds a
page by what you want to do: windows, clipboard history, marks, monitors, the
calendar, macOS settings, scripting Flash from the terminal.

## Coming from Linux?

| You used | In Flash |
| --- | --- |
| keynav, warpd grid | `mouse grid`, keyboard-shaped, or bisect via `[hints] grid_style = "bisect"` |
| Vimium, qutebrowser hints | `mouse target`, in every app |
| warpd normal mode | `mouse pointer` |
| conky | [desktop widgets](widgets.md) |
| polybar, waybar | [`[statusbar]`](config:statusbar) with tmux formats |
| rofi, dmenu | flashlight |
| i3, sway, Hyprland modes | NORMAL / INSERT / COMMAND / TERMINAL with `[mode.*.mappings]` |
| i3 `move`, Hyprland dispatchers | `window move` |
| swaymsg, hyprctl | `flash <topic> <action>`, `flash resident status --json`, `flash events watch` |
| dotfiles | one `flash.toml`, live reload, `flash config check` |

The [Linux section](alternatives/README.md#coming-from-linux) of the
alternatives has a page for each of these window managers, launchers, bars
and keyboard tools, with its configuration translated line by line.

## Quit and uninstall

Quit from the menu-bar icon or with `flash resident quit`. Set `[app] autostart = false`
to stop Flash from starting at login, and `[app] menu_bar_icon = false` to hide
the icon. [Uninstall](install.md#uninstall) lists what to undo before removing
Flash and the files it leaves behind.
