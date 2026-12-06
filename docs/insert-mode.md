# INSERT

INSERT gives the keyboard back to the app: every key types or reaches the
app as if Flash were not there, and only your chords act. It is the mode you
type in, as NORMAL is the one you command from. The pill reads
`mode.labels.insert` (default `INSERT`) in light blue.

## Enter INSERT

Every transition into INSERT passes through `ModeReducer` (`ModeStore.dispatch(.enterInsert(entry))`) under one of five typed `InsertEntry` origins:

1. **Explicit command (`.explicitCommand`).** Bare `mode insert` — NORMAL's `i` or any mapping you configure. It takes no argument and types at the cursor: Flash never moves the cursor or deletes text first, so Vim's `I`, `a`, `A`, `o`, `O`, `s`, `S` and `C` are not ways in (see [where typing starts](#where-typing-starts)).
2. **Hint click on a text input (`.hintInputCommit`).** A primary, unmodified `f` (`mouse target`) enters INSERT strictly when the target's own metadata marks an editable text input:
   - a text input (`EditableTextClassifier`: native roles `AXTextField`, `AXSearchField`, `AXTextArea`, `AXComboBox`, `AXSecureTextField` unless explicitly read-only `AXEditable == false`, subroles `AXSearchField` and `AXSecureTextField`, or web/Electron `contenteditable`/`AXEditable` surfaces); or
   - a terminal input pane (`tmux-pane`, `wezterm-pane`, `kitty-pane`).
   Links, `FlashTerminalLink`, `tmux-window` status tabs, `tmux-pane-title` headers, terminal chrome, buttons, rows, and every other non-input target stay in NORMAL without any post-click focus-change probe.
3. **Grid & text clicks (`.mouseGridInputCommit`).**
   - A primary, unmodified **`F` (`mouse grid`)** click on an external app window enters INSERT **unconditionally**, because you explicitly targeted raw coordinates in an app (often a canvas, custom editor, or non-AX input). Surface safety guards (`SmartInsertPolicy.isDirectInsertExternalAppSurface`) preserve NORMAL whenever the click lands on Flash chrome, the menu bar or layer-25 status items, Dock / Mission Control / Notification Center / Control Center (layers 17–21), or bare desktop wallpaper.
   - A primary, unmodified **`s` (`mouse text`)** click follows the same strict text-input rule as `f`: it enters INSERT only when the chosen text run belongs to an editable text input (including `AXEditable` composer descendants and terminal pane content rows) and stays in NORMAL on plain static text, read-only text areas, links, buttons, and tmux status/title format rows, with no post-click focus-change probe.
   - **`mouse pointer`** and **`mouse repeat`** stay smart-probed (entering INSERT on declared terminals or newly-focused/editable targets).
4. **Physical left-click on an external app window (`.physicalClick`).** Reaching for the mouse or trackpad to perform an unmodified primary left-click on an external app window while in NORMAL (including when dismissing active hints or a grid) enters INSERT **unconditionally**, under the exact same surface safety guards: clicking Flash's own UI, the menu bar or layer-25 status items, Dock / Mission Control / Notification Center / Control Center, bare desktop wallpaper, or clicking while a mode layer (`.layer`), spatial drag (`.hold`), or selection (`.visual`) is active stays out of INSERT. Right, middle, and modifier-held clicks also keep NORMAL.
5. **Typing-intent commands (`.typingCommand`).** Commands that open or focus a typing surface enter INSERT once dispatched successfully from NORMAL: `app find` (`/`), `tab new` (`t`), `input focus` (`gi`), `pane split_vertical` / `pane split_horizontal` (`ctrl+w v` / `ctrl+w s`), and `window new` (`ctrl+w n`) in browsers and declared terminals (or when it focuses an editable field).

Every other action preserves NORMAL:

- Failed, unavailable, or refused commands never enter INSERT.
- Navigation and non-typing commands — `n` / `N` (`app find_next` / `app find_previous`), tab switching, scrolling, `move` (`h` `j` `k` `l`), `cursor` motions, `window focus` / `window move`, `app open`, and HOLD's and VISUAL's operators — stay in NORMAL.
- Right, middle, and modifier-held clicks (`--secondary`, `--middle`, `--move`, `cmd`/`ctrl`/`opt`/`shift`) and `--multi` click chains preserve NORMAL: clicking an input in an `alt+f` chain keeps the chain running until Escape ([click several targets](hints.md#click-several-targets)).
- App activation and passive focus changes (such as a page autofocusing its search box on load) never change the mode.

Entering a mode preserves the focused external app. Mode events carry no activation target: a NORMAL capture can outlive an app switch, so its captured PID must never be reactivated on INSERT entry. Committed clicks and app commands own their focus changes; the mode change only releases or restores capture.
Use `mode leave` / `mode normal` to return from INSERT to NORMAL.

## Where typing starts

Bare `mode insert` (`i`) hands the keyboard over right where the cursor sits.
Inside an **engaged** editable field (`[mode.text.mappings]`), Flash also binds
Vim's placed INSERT entries and change operators
([editing text in Vim mode](vim.md#editing-text-in-vim-mode)):

| Key | Command | Does |
| --- | --- | --- |
| `i` | `mode insert` | Enter INSERT at the cursor (anywhere in NORMAL) |
| `a` | `mode insert --at=after_cursor` | Step past the character under the cursor, then INSERT |
| `A` | `mode insert --at=line_end` | Move to end of line, then INSERT |
| `I` | `mode insert --at=first_nonblank` | Move to first non-blank on the line, then INSERT |
| `gI` | `mode insert --at=line_start` | Move to column 0, then INSERT |
| `o` / `O` | `mode insert --open=below` / `above` | Open a line below / above in multi-line text, then INSERT (refuses single-line fields so forms never submit) |
| `s`, `S`, `C`, `c{motion}`, VISUAL `c`/`s` | `input change_char` / `input operator --op=change` / `selection change` | Delete the span via native keys (undo-safe), then INSERT |

Outside an engaged field, only `i` enters INSERT — `a`, `A`, `I`, `o`, `O`, `S`
and `C` remain unbound, and `s` stays the letter jump.

## Leave INSERT

There is no default way back: bind `mode normal` or `mode leave` to a chord
in [`[mode.all.mappings]`](config:mode.all.mappings), which is also what
turns the modes on ([advanced mode](modes.md#advanced-mode)):

```toml
[mode.all.mappings]
"cmd+ctrl+i" = ["flash", "mode", "insert"]
"cmd+ctrl+[" = ["flash", "mode", "normal"]
"alt+space" = ["flash", "mode", "terminal"]
```

Leaving INSERT (`mode normal` or `mode leave`, directly or after closing a command line opened from INSERT) invalidates `FocusRegionTracker`'s cache for the focused app and engages `TextScope` on the focused field, so NORMAL's Vim motions act immediately on the field you just typed in ([engage a field](normal-mode.md#engage-a-field)).

Closing a command line or a popup, releasing a [HOLD](hold-mode.md) drag, or leaving a [layer](layers.md) that you opened from INSERT restores INSERT. That restores where you were; it is not a new way in.

## Keys in INSERT

- Every key goes to the app except a chord bound in
  [`[mode.insert.mappings]`](config:mode.insert.mappings) or
  [`[mode.all.mappings]`](config:mode.all.mappings). A bare key or a
  sequence in either table is never read here: INSERT does not hold the
  keyboard, so bind chords with a modifier.
- [`[mode.insert.mappings]`](config:mode.insert.mappings) is empty by default. A chord there overrides the
  same chord in [`[mode.all.mappings]`](config:mode.all.mappings) while INSERT is on.
- With advanced mode off, Flash reads these two tables the whole time.

## Who owns activation

INSERT's keys belong to the focused app, so Flash never stays the active app
in INSERT. If Flash still owns activation after closing a surface or no-tap
capture, it schedules a handback to the latest observed focused app and checks
that Flash still owns activation before yielding. Another app already active
keeps activation. Otherwise every key the tap
passes, Command chords included, would reach Flash instead. About and a
hint session keep it.
