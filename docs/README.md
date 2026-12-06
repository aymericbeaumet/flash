# Your keyboard, all of macOS.

Flash is a free, open-source macOS app that lets you control your Mac from the
keyboard and voice — click buttons and links with keyboard hints, search apps
and prompt `!claude`/`!chatgpt` desktop apps, dictate offline on Apple Silicon,
navigate and edit text with Vim modes, switch or tile windows, and run a
status bar, desktop widgets, and terminal popups. Everything lives in one
plain `flash.toml` file, and every feature you leave unconfigured stays
completely dormant.

## What Flash does

- **[Hints](hints.md) and [mouse grid](mouse-grid.md)** Press **⌘⇧Space** (or
  `f` in NORMAL) to label accessible buttons, links, tabs, menus and Dock
  icons — with live `/` fuzzy search, `Shift-Tab` cycling `app → screen →
  system`, hover-then-rehint on `mf`, airtight occlusion filtering, and an
  optional 100%-local Apple Vision OCR fallback on the Neural Engine for opaque
  canvases. Jump to text with `s` (`mouse text`) or raw coordinates with `F`
  (`mouse grid`), and label tmux panes, URLs and paths inside terminals.
- **[Native local dictation](dictation.md)** Hardware-accelerated **Parakeet
  Ultra** (INT8 CoreML on Apple Neural Engine, ~100× real-time) + **Silero
  VAD** + optional local Ollama (`ministral-3:8b`) cleanup — zero extra
  resident or floating recorder window, delivering straight into any app or
  into Flashlight.
- **[Persistent Vim modes](modes.md)** Turn on an opt-in
  [NORMAL](normal-mode.md) layer over all of macOS, alongside polymorphic `v` ([HOLD](hold-mode.md) outside
  text, [VISUAL](visual-mode.md) inside text), Vim text editing inside engaged
  text fields (motions, operators, text objects, counts, and registers via each
  app's native keys so Undo stays intact), [COMMAND](command-mode.md),
  [HYPER](hyper-mode.md), and custom [layers](layers.md). Keys adapt to the
  focused app — `gt` switches browser tabs, Finder tabs or tmux windows, and
  `ctrl+w h/j/k/l` moves seamlessly from tmux panes across OS windows.
- **[Flashlight](flashlight.md)** One command bar over apps (with app icons),
  browser tabs, windows, tmux sessions, contacts, emoji,
  [clipboard history](clipboard.md), `@menus` (`<leader>m`), `Cmd+1..9` instant
  jump, inline math/currency answers, DuckDuckGo/Kagi bangs, and direct
  **`!claude` / `!chatgpt`** desktop-app prompting (including voice-to-AI).
- **[Windows](windows.md) and [tiling](tiling.md)** Universal Switcher (`:ls` /
  `window switch`) with hold-to-cycle, hint labels and `Cmd+1..9`; single-key
  floating `scratchpad toggle`; full location [marks](marks.md); unified
  `[[window_rules]]`; and opt-in AeroSpace-style tiling and workspaces.
- **[Status bar](statusbar.md), [widgets](widgets.md) and [popups](popups.md)**
  Draw tmux-format templates with meters, sparklines, shell jobs and threshold
  [monitors](monitors.md) across the top bar or desktop widgets below your
  windows. Hover a segment to open `btop`, `newsboat` or `calcurse` in a real
  terminal popup.
- **[Sandboxed plugins](plugins.md)** Standalone, memory-safe Rust plugin
  executables running in their own macOS Seatbelt-sandboxed processes over a
  private local binary socket ([plugin protocol](plugin-protocol.md)), plus
  third-party Rust crates and executables ([Rust SDK](plugin-rust-sdk.md)).

## Start small, grow in one file

You never have to adopt everything at once — your mouse, trackpad, and familiar
macOS shortcuts keep working unchanged. Because Flash loads each feature only
when you configure it, you can start with just local dictation, just keyboard
hints, just Flashlight + voice, or just the status bar, and add more whenever
curiosity strikes (`flash resident status` shows what is active vs. dormant).
See the five copy-pasteable
[self-serve recipes](getting-started.md#build-your-own-flash-self-serve-recipes).

```toml
[mode.all.mappings]
"cmd+shift+space" = ["flash", "mouse", "target"]       # keyboard hints
"cmd+shift+alt+space" = ["flash", "mouse", "grid"]     # keyboard grid
"cmd+ctrl+alt+space" = ["flash", "mode", "flashlight"] # search bar
```

Every edit reloads live on save, and `flash config check` validates your file
without the app running. There is no preferences window and no hidden state.

1. [Install and update](install.md) — Homebrew cask or GitHub download,
   Accessibility setup, CLI and updates.
2. [Getting started](getting-started.md) — five self-serve recipes plus the
   step-by-step walkthrough.
3. [How Flash works](concepts.md) — the config file, `<topic> <action>`
   commands, modes and surfaces.
4. [Coming from macOS](macos.md), [coming from Vim](vim.md), or
   [another tool](alternatives/README.md) — gradual onboarding from everyday
   Mac shortcuts, Vim key maps, and honest migration guides for macOS, STT and
   Linux setups.

## Built on strict boundaries

- **Local and ephemeral by default.** Accessibility is primary. The optional
  Apple Vision OCR fallback runs locally on the Neural Engine only on
  activation (never in background refreshes, never under Secure Input or
  password managers) and drops its pixel buffer immediately in RAM; native
  dictation keeps audio strictly in RAM and restricts Ollama cleanup to
  loopback unless opted in.
- **Never records keys.** One session keyboard tap decides whether to swallow
  or pass each keypress (and watches modifier release strictly while
  `window switch` is open for hold-to-cycle). It never logs, stores or sends
  keystrokes, and never requests Input Monitoring.
- **One native process, no SIP changes.** Swift core with standalone
  zero-`unsafe` Rust plugins, standard login item, no code injection, no helper
  daemons, no accounts and no analytics.
- **Assemble, don't replace.** When a maintained tool already does the job
  (`btop`, `newsboat`, `calcurse`, `ollama`), Flash connects to it instead of
  rebuilding it.

See [Privacy and permissions](privacy.md) for the complete inventory of
permissions, network requests and local files.

## Find a page by task

| I want to | Read |
| --- | --- |
| Click anything from the keyboard | [Hints](hints.md), [mouse grid](mouse-grid.md) |
| Dictate locally on Apple Silicon | [Dictation](dictation.md) |
| Grow into Flash from standard macOS shortcuts | [Coming from macOS](macos.md) |
| Drive every app with Vim-like keys | [Normal mode](normal-mode.md), [coming from Vim](vim.md) |
| Find apps, tabs, windows, emoji, or prompt `!claude`/`!chatgpt` | [flashlight](flashlight.md) |
| Switch, scratchpad, move, place or tile windows | [Windows](windows.md), [tiling](tiling.md) |
| Paste from clipboard history | [Clipboard](clipboard.md) |
| Jump back to a window, tab or tmux pane by letter | [Marks](marks.md) |
| Build a status bar, desktop widgets or terminal popups | [Status bar](statusbar.md), [widgets](widgets.md), [popups](popups.md) |
| Get an alert or run a command when a metric changes | [Monitors](monitors.md) |
| See the next meeting and join it | [Calendar](calendar.md) |
| Run commands when Flash starts (`defaults write`, `killall Dock`) | [Startup commands](startup.md) |
| Switch audio devices | [Audio devices](audio.md) |
| Drive Flash from scripts and the terminal | [Commands](commands.md), [IPC protocol](ipc-protocol.md) |
| Change or remove a key binding | [Mapping syntax](mappings.md#add-replace-or-remove-a-binding), [configuration](configuration.md#find-the-setting) |
| Add search catalogs, answers or status values | [Plugins](plugins.md) |
| Inspect key maps, config, plugins and logs locally | [Browser help](help.md) |
| Know what Flash can see and keep | [Privacy](privacy.md) |
| Compare Flash with other macOS and Linux tools | [Comparison and FAQ](comparison.md), [alternatives](alternatives/README.md) |
| Fix something | [Troubleshooting](troubleshooting.md), starting with `flash resident doctor` |

## Reference and going deeper

- **Reference:** [Configuration](configuration.md),
  [mapping syntax](mappings.md), [commands](commands.md),
  [status format](status-format.md), [status plugins](status-plugins.md),
  [browser help](help.md) (Flash's local docs and live inspector, opened with
  `:help` or `?` in NORMAL), and the
  [full default configuration](https://github.com/aymericbeaumet/flash/blob/main/config.default.toml).
- **Plugins and scripting:** [Plugin cookbook](plugin-cookbook.md),
  [plugin protocol](plugin-protocol.md),
  [plugin host RPCs](plugin-host-rpcs.md), [Rust SDK](plugin-rust-sdk.md) and
  [IPC protocol](ipc-protocol.md).
- **Contributing and internals:** [Architecture](architecture.md),
  [input capture](input-internals.md), [browser help internals](help-internals.md),
  [development](development.md), [performance](performance.md) and
  [releases](release.md).
