# Flash and Raycast

> **Quick verdict:** Looking for a free, open-source Raycast alternative for macOS? Choose **Flash** if you want a local, dotfile-configured launcher (with `!claude`/`!chatgpt` desktop prompting, clipboard history, emoji, math, window management, local voice dictation, and keyboard hints across every app) with no account or $10/month Pro tier. Keep **Raycast** if you rely on its extension store, polished AI chat UI, notes, or cloud sync — the two run cleanly side by side.

[Raycast](https://www.raycast.com) is "Your shortcut to everything": a
launcher with clipboard history, snippets, window management, notes, AI and
an extension store with thousands of entries. It is closed source, free for
the core, with Pro at $10/month (AI, cloud sync, custom themes). Raycast 2,
released in 2026 and updated weekly, requires macOS Tahoe and Apple Silicon
and is built on native shells around system web views. It is not a hint
tool; the overlap with Flash is the flashlight, window placement and
clipboard history.

| | Raycast | Flash |
| --- | --- | --- |
| License, price | Closed; free core, Pro $10/month | MIT, free |
| Platforms | macOS 26 on Apple Silicon, Windows, iOS | macOS 13+, Intel and Apple Silicon |
| Permissions | Accessibility for windows and menu search; Screen Recording optional for AI screen awareness | Accessibility; Automation per browser for tab lists; optional Screen Recording for local Vision OCR fallback & `:screenshot screen`; optional Microphone for `[dictation]` |
| Launcher | Apps, files, calculator, extensions, AI chat | flashlight: apps (with icons), files, browser tabs, tmux windows, emoji, math, units, currency, `@menus` (`<leader>m`), `Cmd+1..9` jump, `!claude` & `!chatgpt` desktop prompting (with voice-to-AI), plugin data |
| Hints, modes | None | 3-primitive targeting (`f` / `s` / `F` + local OCR fallback), NORMAL mode |
| Windows | Built-in window management; custom commands need Pro | Named positions, proportional frames, unified `[[window_rules]]`, single-key scratchpad, Universal Switcher, directional focus, opt-in tiling |
| Clipboard | History, 3 months free | Built-in history, 1000 entries by default, local |
| Extensions | TypeScript and React store, "thousands" | Standalone zero-`unsafe` Rust plugin binaries in isolated Seatbelt sandboxes |
| Configuration | GUI; cloud sync in Pro | One TOML file in your dotfiles, composable lazy `FlashModule`s |
| Footprint | 350 to 450 MB of memory for v2, by Raycast's own figure | One resident Swift app with lazy `FlashModule`s; see [performance](../performance.md) |

## Where Raycast is stronger

- **The extension store.** Thousands of ready integrations (Jira, GitHub,
  Spotify, Notion, calendars) with a polished UI. Flash ships 38 bundled
  plugins (36 standalone zero-`unsafe` Rust binaries + 2 zero-process
  declarative data packs, `defaults` and `emojis`), and third-party plugins are
  pinned by commit, not browsed.
- **Built-in AI chat UI, notes, and cloud sync** inside a single GUI product
  with design polish Flash does not aim for.
- **Window management with a GUI** and cloud-synced settings.
- **A company and a release every week.**

## Where Flash is stronger

- **It acts on what is on screen.** Raycast launches things; Flash clicks
  the button in front of you, and keeps a modal layer on top of every app.
- **Direct `!claude` & `!chatgpt` desktop prompting + local voice dictation.**
  No $10/month AI subscription: type or speak into `!claude` / `!chatgpt` (or
  `!cgpt`) bangs (powered by Flash's native CoreML ANE
  [dictation](../dictation.md)) to send or draft straight into your own
  Claude.app or ChatGPT.app conversation.
- **Free, open source, local.** No account, no subscription, no sync, and
  every network destination listed on the [privacy page](../privacy.md).
- **Runs on macOS 13 and on Intel Macs** (macOS 14+ Apple Silicon for native
  dictation and local Vision OCR).
- **A bar and widgets** on the desktop, fed by the same plugins as search.
- **Dotfiles and lazy modules.** One file, validated in CI, with unused
  `FlashModule` subsystems staying completely dormant.

## Flash features you might like

- `:flashlight` with `!claude` / `!chatgpt` (`!cgpt`) desktop prompting
  (`Return` send, `Shift-Return` draft, `Option-Return` web), `Cmd+1..9`
  instant jump, native app icons, `1234 euros in dollars`, `@emojis fire`,
  `@menus` (`<leader>m`), and DuckDuckGo/Kagi bangs
  ([flashlight](../flashlight.md)).
- Seamless voice-to-AI: `cmd+<space>` → `!claude` → `alt+<space>` speak →
  `alt+<space>` → `Return`.
- `window move --position=`, single-key `scratchpad toggle`, and unified
  `[[window_rules]]`.
- Clipboard history with pins, searched and pasted with `!clip` in the
  flashlight and listed on the `/clipboard` help page.
- Terminal popups: a bar segment that opens btop or newsboat under it.

## Moving from Raycast

| Raycast | Flash |
| --- | --- |
| Launcher hotkey | `["flash", "mode", "flashlight"]` |
| Raycast AI Quick AI | `!claude` or `!chatgpt` (`!cgpt`) bangs in Flashlight (sends/drafts in Claude.app / ChatGPT.app, or web fallback), plus `[dictation]` for local voice-to-AI |
| Calculator, unit conversion | Type the expression in flashlight |
| Emoji picker | `:flashlight @emojis` |
| Quicklinks | `[flashlight.bangs]` |
| Snippets | `[plugins.snippets]` (`@snippets`) |
| Window management commands | `window move --position=<name>`, `scratchpad toggle`, `[[window_rules]]` |
| Clipboard history | `!clip` in the flashlight ([moving over](../clipboard.md#moving-from-maccy-or-clipy)) |
| Switch windows | `window switch` (hold-to-cycle / `Cmd+1..9` / hint labels), `:flashlight @windows`, `window focus --direction=` |
| Extensions | Bundled plugins, or write one ([cookbook](../plugin-cookbook.md)) |
| Raycast Notes, Store extensions, Cloud Sync | Keep Raycast, or a dedicated tool |

A minimal `flash.toml` starter covering Raycast's launcher, clipboard history,
emoji picker, and window snapping hotkeys:

```toml
[mode.all.mappings]
"alt+space" = ["flash", "mode", "flashlight"]
"cmd+ctrl+v" = ["flash", "mode", "flashlight", "--query=!clip", "--restore-mode"]
"cmd+ctrl+space" = ["flash", "mode", "flashlight", "--query=@emojis", "--restore-mode"]
"ctrl+alt+left" = ["flash", "window", "move", "--position=lefthalf"]
"ctrl+alt+right" = ["flash", "window", "move", "--position=righthalf"]
"ctrl+alt+return" = ["flash", "window", "move", "--position=maximized"]
```

Running both is common: Raycast as the launcher, Flash for hints, modes and
the bar. Give them different hotkeys.

*Checked 2026-10-14 against
[raycast.com](https://www.raycast.com), its
[pricing](https://www.raycast.com/pricing) and
[changelog](https://www.raycast.com/changelog).*

**Related alternatives:** [Alfred](alfred.md) · [Spotlight](spotlight.md) · [LaunchBar](launchbar.md) · [Maccy](maccy.md) · [Rectangle](rectangle.md)
