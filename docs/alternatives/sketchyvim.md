# Flash and SketchyVim

> **Quick verdict:** Looking for a maintained SketchyVim alternative for macOS? Since SketchyVim has been quiet since March 2024, **Flash** brings actively maintained, MIT-licensed Vim editing inside engaged text fields (operators `d`/`c`/`y`/`>`/`<`/`gu`/`gU`/`g~`, text objects, counts, registers, `a`/`A`/`I`/`o`/`O`, and `VISUAL` edits via native keys that keep Undo intact) alongside system-wide hints, tabs, windows, and a status bar. Keep **SketchyVim** only if you need a full libvim buffer with `:s/foo/bar/` ex commands, `.` insert replay, or `svimrc` remappings.

[SketchyVim](https://github.com/FelixKratz/SketchyVim) "Adds all vim moves and
modes to macOS text fields". It does so with real Vim rather than a
reimplementation: it "turns accessible(!) input fields on macOS into full vim
buffers" by keeping the focused field in sync with a libvim buffer, so every
mode, the command line and the remappings in your `svimrc` behave as Vim's do.

Felix Kratz, who also wrote [SketchyBar](sketchybar.md), publishes it under
GPL-3.0 as the `svim` formula of his Homebrew tap, run as a background
service. It has about 1,000 stars; v1.0.11 came out on 11 February 2024 and
the last commit is from March 2024.

Flash covers both the desktop around the field and everyday Vim editing inside
an **engaged** editable text field (`[mode.text.mappings]`) and
[VISUAL](../visual-mode.md) (`[mode.visual.mappings]`) — using each app's own
native keys (Cut/Delete/Backspace/Return plus transient pasteboard loans,
never writing `AXValue`/`AXSelectedText` directly), so native Undo stays intact
across AppKit, WebKit, Chromium, and Electron ([Coming from Vim](../vim.md)).
Terminals (`@terminals: false`), unengaged pages (`x` still closes tabs, `s`
still jumps to letters, `d`/`c` still double/right-click hints), and IDEs
declaring `own_text_editing` stay untouched. Or disable `[mode.text]` to hand
fields exclusively to SketchyVim.

| | SketchyVim | Flash |
| --- | --- | --- |
| License, price | GPL-3.0, free | MIT, free |
| Platforms | macOS; the minimum version is not stated | macOS 13+ |
| Permissions | Accessibility | Accessibility |
| Where | Accessible text fields, text areas and combo boxes; apps listed in `~/.config/svim/blacklist` are left alone | Every element, window, tab and app on screen |
| Text editing | Vim itself through libvim: every mode, the command line, your `svimrc` | Inside an engaged text field: motions (`w`/`W`/`b`/`B`/`e`/`E`/`$`/`0`/`^`/`gg`/`G`/`f`/`F`/`t`/`T`/`%`/`{`/`}`/`(`/`)`/`h`/`j`/`k`/`l`), operator-pending `d`/`c`/`y`/`>`/`<`/`gu`/`gU`/`g~`, doubled lines (`dd`/`cc`/`yy`/`>>`/`<<`), text objects (`iw`/`aw`/`iW`/`aW`, quotes, nested `()`/`[]`/`{}`/`<>`, `is`/`as`, `ip`/`ap`), counts (`2dw`, `3dd`), registers (`"a`–`"z`, `"_`, `"+`, `"0`, `"1`–`"9`), insert placements (`a`/`A`/`I`/`o`/`O`), direct edits (`x`/`X`/`s`/`S`/`C`/`D`/`Y`/`r{char}`/`~`/`J`), and `VISUAL` operators (`d`/`x`/`c`/`s`/`r{char}`/`~`/`u`/`U`/`>`/`<`/`J`/`y`/`p`/`P`). No `.` replay of typed insert text, no blockwise `ctrl+v`, no `:` ex buffer commands |
| Hooks | `~/.config/svim/svim.sh` runs on every mode or command-line change, with `$MODE` and `$CMDLINE` | `core:mode.changed` via `flash events watch` and event monitors; `flash status set` puts any external hook's value in the bar |
| Configuration | `svimrc`, `blacklist`, `svim.sh` | One TOML file, live reload, `flash config check` |
| Maintenance | v1.0.11, February 2024; quiet since | 2.0.0, November 2026 |

## Where SketchyVim is stronger

- **It is real libvim.** Because the field is synced to a libvim buffer, `.`
  replay of typed insert-mode text, blockwise `ctrl+v`, expression/search
  macros, and the `:` buffer line (`:s/foo/bar/`) are Vim's own, and a
  `noremap` in `svimrc` works as it does in your editor. Flash edits via AX
  selection and native app keys, so it keeps native Undo intact without
  syncing a libvim buffer — trading away `.` insert replay, blockwise visual,
  and `:s` ex substitutions.
- **Your Vim configuration carries over**, up to its known limits: the
  README notes that multi-key remaps such as `jk` for Escape are not
  recognized and that comments break `svimrc`.
- **A shell hook with the live ex command line.** `svim.sh` receives `$MODE`
  and `$CMDLINE` on every change, which is how its author shows them in
  SketchyBar. Flash emits `core:mode.changed` (`mode` and `previous`) through
  `flash events watch` and event monitors, though it has no ex command-line
  hook.
- **Free, open and small**: one binary and three plain files.

## Where Flash is stronger

- **Everything outside the field.** Clicking any control by its label,
  scrolling, tabs, windows, apps and the command line, with a bar to show
  where you are.
- **Fields SketchyVim cannot reach.** Its README notes that Firefox, unlike
  Safari, makes few text fields available to it; Flash's `f`, or the grid
  where a field has no label, still clicks into them, and `i` then types
  there as usual.
- **Selection outside text fields.** HOLD (⌘⌃H) keeps the mouse button
  down so `w`, `b`, `e`, `0` and `$` extend a selection in a web page, a PDF
  or a terminal, and `y` copies it ([HOLD](../hold-mode.md)).
- **Maintained.** SketchyVim has had no commit since March 2024.

## Flash features you might like

- `flash status set` from `svim.sh` puts SketchyVim's mode in Flash's bar
  with nothing polled ([pushed status values](../commands.md#pushed-status-values)).
- Registers across apps: `"ay` yanks a selection into register `a`, `"ap`
  pastes it in another app.
- `mouse text --select` (`Space` for word starts) selects from one visible
  position to another with two labels.
- Per-app tables, `[mode.apps."<bundle id>".insert.mappings]`, for chords
  that only make sense where SketchyVim edits.

## Moving from SketchyVim

For everyday motions, operators (`d`/`c`/`y`/`>`/`<`/`gu`/`gU`/`g~`), text
objects, counts, registers, insert placements (`a`/`A`/`I`/`o`/`O` — with
`o`/`O` refusing Return on single-line inputs), direct edits
(`x`/`X`/`s`/`S`/`C`/`D`/`Y`/`r{char}`/`~`/`J`), and `VISUAL` editing, Flash
can replace SketchyVim outright while keeping each app's native Undo working.
If you still want libvim's `:s` command line or `.` insert replay, run both
and set `[mode.text] enabled = false`:

| SketchyVim | Flash |
| --- | --- |
| Everyday motions, operators, text objects, registers | Flash's engaged text mode (`[mode.text.mappings]`) and [VISUAL](../visual-mode.md) (`d`/`x`/`c`/`s`/`r`/`~`/`u`/`U`/`>`/`<`/`J`/`y`/`p`/`P`), via native app keys |
| `:s/foo/bar/` ex commands, `.` insert replay, blockwise `ctrl+v` | Keep SketchyVim in Flash's INSERT |
| Getting to the field | `f` on it clicks it, `gi` focuses the first one; `i`/`a`/`A`/`I`/`o`/`O` enter INSERT |
| Escape to Vim's normal mode | Your Flash chord for NORMAL (or Escape in SketchyVim when running both) |
| Leaving the field to command the app | Your Flash chord for NORMAL |
| `svim.sh` driving a SketchyBar item | `svim.sh` calling `flash status set`, shown as `#{flash.source.svim}` |
| `blacklist` for terminals and editors | Keep it if running both. Flash stays out of terminals (`@terminals: false`) and IDEs declaring `own_text_editing` (VS Code, JetBrains, Zed, Sublime Text) on its own; `[mode.apps."<bundle id>".text] enabled = false` adds any other app |
| Visual selection outside fields | HOLD (⌘⌃H) |
| Leave every field to SketchyVim | `[mode.text] enabled = false` |

```toml
[mode.all.mappings]
"cmd+ctrl+[" = ["flash", "mode", "normal"]

# Optional: Flash never acts on a field's text; SketchyVim alone is Vim there.
[mode.text]
enabled = false

[statusbar]
enabled = true
template = "#[align=left]#[pill]#{flash.mode}#[nopill] #{flash.source.svim}#[align=right]%H:%M"

# Pushed by ~/.config/svim/svim.sh; runs nothing itself.
[statusbar.sources.svim]
```

with `~/.config/svim/svim.sh`:

```sh
#!/usr/bin/env sh
# SketchyVim sets $MODE to N, I, V or C inside a field, and empties it outside.
if [ -n "$MODE" ]; then
  flash status set --name=svim --value="[$MODE]"
else
  flash status clear --name=svim
fi
```

SketchyVim runs as a Homebrew service with a short `PATH`; if `flash` is not
found there, write its full path (`command -v flash` prints it).

## Using both

The two never compete for a key. Flash's keyboard tap sits earlier in the
macOS session than SketchyVim's, so while NORMAL holds the keyboard
SketchyVim sees nothing, and in INSERT every key, Escape included, goes on to
it. A chord you bind in `[mode.all.mappings]` is Flash's in every mode, so
`cmd+ctrl+[` brings NORMAL back from the middle of a Vim edit without
SketchyVim seeing it.

Inside a field, Escape gives you Vim's normal mode and `i` takes you back to
typing; your Flash chord leaves the field altogether. Keep your terminals and
editors in SketchyVim's `blacklist`, as its example does, so a Vim running in
a terminal is never wrapped in a second one.

If you would rather Flash never touched a field's text, `[mode.text]
enabled = false` turns the engagement off: `v` and `V` do nothing, NORMAL's
keys keep their page meaning in every field, and SketchyVim alone is Vim
inside it ([engage a field](../normal-mode.md#engage-a-field)).

*Checked 2026-10-23 against the SketchyVim
[README](https://github.com/FelixKratz/SketchyVim), its
[releases](https://github.com/FelixKratz/SketchyVim/releases), example
[`svim.sh`](https://github.com/FelixKratz/SketchyVim/blob/master/examples/svim.sh),
source and commit history, and its
[Homebrew formula](https://github.com/FelixKratz/homebrew-formulae/blob/master/svim.rb).*

**Related alternatives:** [kindaVim](kindavim.md) · [SketchyBar](sketchybar.md) · [Vimium](vimium.md) · [Tridactyl](tridactyl.md) · [Hammerspoon](hammerspoon.md)
