# Coming from Vim

Flash's NORMAL mode is Vim's normal mode over every app: the same keys
switch tabs, move between windows, find, yank and repeat, but they act on
the apps you have open instead of a buffer. This page maps the Vim habits
that carry over, and names the few keys that mean something else here.
[Normal mode](normal-mode.md) has every binding in detail.

## Set it up

Bind a key for NORMAL and one for INSERT in `[mode.all.mappings]`; the
starter `flash.toml` has both commented out:

```toml
[mode.all.mappings]
"cmd+ctrl+[" = ["flash", "mode", "normal"]
"cmd+ctrl+i" = ["flash", "mode", "insert"]
```

NORMAL is the base mode, the way Vim's normal mode is. `i` enters INSERT at the
cursor, where keys go to the app.

Once you engage an editable text field, `[mode.text.mappings]` layers full Vim
motions, placed INSERT entries (`a`, `A`, `I`, `gI`, `o`, `O`), direct edits
(`x`, `X`, `s`, `S`, `C`, `D`, `Y`, `r`, `~`, `J`), and operator-pending editing
(`d`, `c`, `y`, `>`, `<`, `gu`, `gU`, `g~` with motions and text objects) on top
of NORMAL, all using the app's native keys so native undo stays intact
([editing text in Vim mode](#editing-text-in-vim-mode)).

Outside engaged text, NORMAL keeps Flash's desktop bindings (`d`/`c` mouse
prefixes, `s` letter jump, `x`/`X` close/reopen tab, `r`/`R` reload).
Typing-intent actions — clicking a text input or declared terminal (with the
mouse, `f`, `F`, `s`, `mouse pointer`, or `mouse repeat`) or running `/`, `t`,
`gi`, pane splits, or a browser/terminal `window new` — also enter INSERT
automatically, while clicks on buttons, links, tabs and chrome keep NORMAL
([enter INSERT](insert-mode.md#enter-insert)).

Escape belongs to the app in INSERT, so your NORMAL shortcut is the way back;
⌘⌃[ above echoes Vim's
Control-[, and from VISUAL it deselects as Escape does. In NORMAL and VISUAL plain `ctrl+[` is Escape, as in Vim. Escape in NORMAL never leaves NORMAL: it first cancels hints or a half-typed key (`g`, a count, `"`), then in a field you engaged gives NORMAL's own keys back, and otherwise it is the app's own Escape (`app cancel`), which closes a popover, a dialog or a search.

## Modes

| Vim | Flash |
| --- | --- |
| Normal | [NORMAL](normal-mode.md): keys run commands, unmapped keys are swallowed; in a field you engaged, Vim's motions too ([Vim motions in text](normal-mode.md#vim-motions-in-text)) |
| Insert | [INSERT](insert-mode.md): keys go to the app |
| Command-line (`:`) | [COMMAND](command-mode.md): `:` opens Flash's command line |
| Visual, Visual line | [VISUAL](visual-mode.md): in the focused field `v` and `V` select characters and lines and engage it, the motions grow the selection, and `y` copies it, `p` pastes over it |
| Visual outside text | [HOLD](hold-mode.md) (`v` outside engaged text, or ⌘⌃H from any mode): a mouse button held down at the pointer, so `h` `j` `k` `l`, `w` `b` `e`, `0` and `$` drag or select in a page, a PDF or a terminal; `y` copies, `p` pastes over it, Escape drops it |
| `:terminal` | [TERMINAL](terminal-mode.md): a [popup](popups.md) running a real terminal (`:ter`) |
| Operator-pending | A mouse prefix: `m` moves, `d` double-clicks, `c` right-clicks, before `f`, `F` or `s` |
| Your own modes (submodes, `:map` layers) | [Layers](layers.md), declared under `[mode.layers.<name>]` |

## Keys that carry over

| Vim | Flash | Does |
| --- | --- | --- |
| `i` | The same | INSERT at the cursor ([where typing starts](insert-mode.md#where-typing-starts)) |
| `h` `j` `k` `l` | The same | The arrow keys: the caret in an engaged field (`h` and `l` never leave the line), a list's selection, a page's view; a terminal scrolls instead ([arrows or scrolling](normal-mode.md#arrows-or-scrolling)) |
| `ctrl+d` / `ctrl+u`, `ctrl+f` / `ctrl+b` | The same, with a count (`3 ctrl+d`) | In an engaged field and in lists, the arrows `move_page_lines` times (15), a page twice that; else scroll `scroll_page_lines` (20 lines), a page twice that |
| `ctrl+e` / `ctrl+y` | The same, with a count (`5 ctrl+e`) | Scroll one line without moving the caret, wherever the focus is |
| `gg` / `G`, `{N}G` | The same | In an engaged field the first / last line's first non-blank, line N with a count; a list's first / last item where the app has a key for it, else the top / bottom |
| `w` `b` `e`, `W` `B` `E`, `ge` `gE` | The same, in text | Vim's word motions over the engaged field's text ([Vim motions in text](normal-mode.md#vim-motions-in-text)) |
| `0` `^` `$` `g_` `\|`, `+` `-` `_`, Return | The same, in text | The line's start, first non-blank, end, last non-blank, a column; the next or previous line's first non-blank |
| `%`, `{N}%`, `{` `}`, `(` `)` | The same, in text | The matching bracket, the line N percent through the text; paragraphs, sentences |
| `H` `M` `L` | The same, in text | The first, middle, last visible line; elsewhere `H` / `L` go back and forward (below) |
| `t` `T`, `;` `,` | The same, in text | Till a character on the line, the last search again or the other way; elsewhere `t` opens a tab |
| `zt` `zz` `zb` | The same, in text | Scroll the cursor's line to the top, middle, bottom |
| `gj` `gk` | The same, in text | Down, up a display row |
| `v`, `V`, `o`, `O` | The same, in text | Select characters (`v` in an engaged field; [HOLD](hold-mode.md) outside text) or whole lines (`V`), engaging the field; motions and text objects (`iw`, `a"`, `i(`, `is`, `ip`, …) shape the selection, `o` / `O` swap its ends ([VISUAL](visual-mode.md)) |
| `gv` | The same, in text | Select the last VISUAL range of the field again |
| `y`, `p` / `P` in Visual | The same | Copy the selection, paste over it; `"ay` and `"ap` with register `a` ([operators](visual-mode.md#operators)) |
| `p` / `P`, `"{x}`, `"+`, `"0` | The same | Paste after the cursor in an engaged field, at it with `P`, and at the insertion point elsewhere with either; `"a` names register `a`–`z` or `0`–`9`, which a yank fills without touching the clipboard, `"+` is the clipboard, `"0` the last bare yank; a count pastes that many times (`3"ap`) |
| `gt` / `gT`, `{N}gt` | The same, and `g1`–`g9` | Next / previous tab; tab N by position (`3gt` is tab 3) |
| `:tabnew`, `:tabclose` | `t` outside an engaged field, `x` (also `:tabnew`, `:tabc`) | Open, close a tab |
| `:tabmove +1` | `]m`, `>>` (also `:tabm +1`) | Move the tab |
| `ctrl+w h` `j` `k` `l` | The same | Focus the window in that direction, across apps |
| `ctrl+w w` / `W`, `ctrl+w q` / `c`, `ctrl+w n` | The same | The app's next / previous window, close it, open one |
| `ctrl+w p` | The same | The window you were in before this one, across apps |
| `ctrl+w H` `J` `K` `L`, `ctrl+w o`, `ctrl+w =` | The same | Move the window to that half of its screen, maximize it, centre it |
| `ctrl+w s` / `v` | The same | Split the pane, in tmux and the terminals that split |
| `''`, ``` `` ``` | The same | Back to where you were before the last jump (`movement back`, as `ctrl+o`) |
| `qA`, `@:`, `@@` | The same | Append to macro `a`; run the last command line again; play the last macro again |
| `:{N}`, `:$` | The same | Line N, the last line, of the field you engaged |
| `:map` | `?`, `:map` | The live page of every mapping in effect |
| `<leader>` | `<leader>` in mappings, `\` by default | Your sequence prefix; holding it enters HYPER |

A count repeats a command, a chord's too: `3]t` moves three tabs on, `3 ctrl+d`
scrolls three half pages and `3.` runs the last command with 3. A count before a
register counts as well (`3"ap`); one before a mark key or `q` is accepted, as
Vim accepts it, and means nothing (`3'a`).

`gt` reads its count as Vim does, the tab to go to, and a motion in text is
measured by it (`3w`, `10G`, `5|`). `]` and `[` pairs follow vim-unimpaired:
after `]t`, each further `t` moves another tab.

A key that continues no sequence abandons it, as in Vim: `gx` closes no tab,
`z.` repeats nothing. A sequence of mapped keys waits for its next key
`sequence_timeout_ms`; a count, a register, a mark or macro name and a character
search wait as long as Vim's do, for the key.

## Same key, different job

Flash's keys act on apps, tabs, windows and controls, so some Vim keys do
what Vimium does with them, and the ones that act on text in Vim act on
what the app holds. Each difference is deliberate:

| Key | In Vim | In Flash |
| --- | --- | --- |
| `f`, `F` | Find a character on the line | Hints on every control, and the [mouse grid](mouse-grid.md), in text too; Vim's find is `cursor next_char` / `previous_char`, unbound ([bind it](normal-mode.md#change-the-text-keys)) |
| `s` | Substitute a character | Jump to a visible letter (EasyMotion), then type its label; `ms`, `ds`, `cs` move the pointer there, double-click, right-click |
| `I` `gI` `a` `A` `o` `O`, `S` `C` `D` `Y` | Insert, change, delete | Work in engaged text (`[mode.text.mappings]`); `o`/`O` refuse Return on single-line inputs; unbound outside text ([editing text in Vim mode](#editing-text-in-vim-mode)) |
| `x`, `X` | Delete a character | Delete char forward / backward in engaged text; close / reopen the tab outside engaged text |
| `r`, `R` | Replace | `r{char}` replaces in engaged text and VISUAL; `R` stays disabled in engaged text so hard-reload cannot wipe typed input; reload / hard-reload outside text |
| `t` | Till a character | The same in an engaged field; elsewhere a new tab |
| `d`, `c` | Delete, change operators | Full operator-pending in engaged text (`dd`, `dw`, `diw`, `ci"`, `df,`, …) and delete / change in VISUAL; double-click and right-click hint prefixes (`df`, `cf`) outside text |
| `y` | An operator waiting for its motion (`yw`, `yy`) | Full operator-pending in engaged text (`yy`, `yw`, `yiw`, `yi"`) and copy in VISUAL; copy the app's selection at once outside text |
| `J` / `gJ` / `K` | Join lines / raw join / keyword lookup | `J` joins lines (with space normalization) and `gJ` joins verbatim in engaged text; `J` / `K` move previous / next tab outside text |
| `ctrl+a` / `ctrl+x` | Increment / decrement number | Increments / decrements the signed decimal integer under or forward of the cursor on the current line in engaged text (preserving leading-zero width on positive numbers) |
| `H` / `L` | Top / bottom of the screen | The same in an engaged field; elsewhere the app's back / forward (Vimium) |
| `<<` / `>>` | Shift the line | Outdent / indent lines in engaged text (`<ip`, `>ip`, `<<`, `>>`) and VISUAL (`<`, `>`); move tab left / right outside text |
| `zi` / `zo` / `z0` | Folds | The app's zoom in, out, actual size (Surfingkeys) |
| `gs` | Sleep | A browser page's source (Vimium) |
| `gi` | Insert where you last left off | Focus the first text input and enter INSERT (Vimium) |
| `gm` | The middle of the screen line | The middle of a display: pick one by its number, and focus follows |
| `?` | Search backward | The live page of every mapping in effect |
| `/`, `n` / `N` | Search the buffer | The app's own Find and its next / previous match; `/` opens Find and enters INSERT, while `n` / `N` stay in NORMAL |
| `m{x}`, `'{x}`, `` `{x} `` | A position in a buffer | An app: `m{x}` saves the focused app, `'{x}` brings it back, kept across restarts ([marks](marks.md)) |
| `mf`, `mF`, `ms` | Marks `f`, `F`, `s` | Move the pointer to a hint, a grid cell, a letter; set those marks with `:mark set --letter=f` |
| `q{x}` … `q`, `@{x}` | Record and replay keys | Record and replay commands, never keys: what NORMAL ran and the `:` lines you submitted ([repeat and macros](normal-mode.md#repeat-and-macros)) |
| `.` | Repeat the last change | Repeat the last command that is not a motion, a mode change or a command line |
| `u`, `ctrl+r` | Undo, redo in Vim's undo tree | The app's own undo and redo |
| `ZZ`, `ZQ` | Write and quit, quit discarding changes | Save and quit the app; quit it, and the app still asks about unsaved work, so `ZQ` discards nothing |
| `:q`, `:qa` | Close the window, quit Vim | Close the tab, or the window of an app without tabs, and quit the app with its last window (`app close`); quit the app |
| `ctrl+o` / `ctrl+i` | The jump list in the buffer | Flash's movement history, across apps, tabs and tmux windows |
| `j` / `k` in text | Logical lines (`gj` / `gk` for display rows) | Display rows: the app's own arrows; the other motions (`+`, `-`, `G`, `$`) count logical lines |
| Escape | Ends a command; in normal mode, nothing | Abandons a half-typed key first; then in an engaged field gives NORMAL's own keys back; else the app's own Escape (`app cancel`), which closes a popover, a dialog or a search |
| A count | Any size | At most 999 |
| `ctrl+v` | Blockwise Visual | Not there yet ([VISUAL](visual-mode.md#what-visual-leaves-out)) |

The letter jump is `s`, the key Vim's jump plugins (sneak, leap,
flash.nvim) take, since Flash never substitutes text. The other keys they
pick mean something here: `z` starts the zoom keys, `;` and `,` repeat
Vim's character search in text, `v` is visual mode and `gs` is Vimium's
page source.

In a field you engaged NORMAL has Vim's motions: Flash computes them from the
text Accessibility gives and puts the caret just before the character Vim's
cursor would be on ([Vim motions in text](normal-mode.md#vim-motions-in-text)).

A field is engaged once you act in it: leave INSERT there, click it, `gi` or
`v`. Escape gives NORMAL's own keys back, and so does the focus moving on; the
command line and a `<leader>` sequence keep the field engaged, so `:42` goes to
its line 42.

A field the page focused on its own, a search box on load or the address bar,
stays a page: `x` closes the tab and the Vim motions wait, though `j` still
sends Down to the box that has the focus
([engage a field](normal-mode.md#engage-a-field)).

The motions count logical lines, as in Vim with `wrap`, while `h` `j` `k` `l`
move the cursor with the app's own keys, so their line is the app's: `j` goes
down a display row, and a soft-wrapped paragraph ends at the visible row.

VISUAL selects with the motions: `v` or `V`, the motions, then `y` copies, `d`
deletes, `c` changes into INSERT, or `p` pastes over the selection, and `gv`
selects the last one again ([VISUAL](visual-mode.md)).

Inside an engaged field, `[mode.text.mappings]` layers full operator-pending
editing (`d`, `c`, `y`, `>`, `<`, `gu`, `gU`, `g~`) and direct edits (`x`, `X`,
`s`, `S`, `r`, `~`, `J`, `gJ`, `ctrl+a`, `ctrl+x`), while keeping `R` disabled
so hard-reloading never loses typed text. Outside engaged text, `d`, `c`, `y`,
`x`, `r`, and `J` keep Flash's desktop meanings.

In a terminal the text table is not read: `i` enters INSERT, leaving the cursor
to the shell or the Vim running in it, and `h` `j` `k` `l` scroll. `.` repeats
commands, not motions, as in Vim: it never repeats a `j` or a `w`.

Registers hold text in the running Flash; the unnamed register is the system
clipboard, which a named yank (`"ay`) leaves alone, matching
`clipboard=unnamedplus`. The app's own ⌘C and ⌘V belong to INSERT: no mode but
INSERT binds them.

## Editing text in Vim mode

Inside an **engaged** editable field (`[mode.text.mappings]`) and in
[VISUAL](visual-mode.md) (`[mode.visual.mappings]`), Flash gives you Vim's
operators, text objects, placed INSERT entries, and line/character edits — all
while keeping the app's native undo stack intact:

| Group | Keys (in engaged text) | Command | Notes |
| --- | --- | --- | --- |
| Placed INSERT | `a`, `A`, `I`, `gI`, `o`, `O` | `mode insert --at=…` / `--open=…` | `o`/`O` refuse Return on single-line inputs so forms do not submit |
| Operators | `d`, `c`, `y`, `>`, `<`, `gu`, `gU`, `g~` | `input operator --op=…` | Pair with motions (`dw`, `df,`, `ct)`, `dG`), doubled line (`dd`, `cc`, `yy`, `>>`, `<<`, `guu`, `gUU`, `g~~`), or text objects (`diw`, `ci"`, `ya(`, `dit`, `cat`, `>ip`, `gUis`), counts (`2d3w`), and registers (`"adiw`, `"_dd`, `"+yy`) |
| Shortcuts | `D`, `C`, `Y`, `S` | `input operator --target=line_end\|line` | `D`=`d$`, `C`=`c$`, `Y`=`y$`, `S`=`cc` |
| Direct edits | `x`, `X`, `s`, `r{char}`, `~`, `J`, `gJ`, `ctrl+a`, `ctrl+x` | `input delete_char`, `change_char`, `replace_char`, `toggle_case`, `join_lines [--raw]`, `increment_number`, `decrement_number` | `r` accepts Option-composed characters and lands on the replaced char; `J` strips joined indentation, `gJ` joins verbatim; `ctrl+a`/`ctrl+x` adjust signed decimal integers |
| Registers | `"0`, `"1`–`"9`, `"a`–`"z`, `"A`–`"Z`, `"_`, `"+`, `"*` | `register paste` / operators | Bare yanks fill `"0`; linewise/multi-line deletes rotate `"1`–`"9` without overwriting `"0` |
| Dot-repeat | `.` | `macro repeat` | Repeats `dw`, `dd`, `di"`, `x`, `r{c}`, `~`, `>>`, `J`, `p` (never yanks or motions) |

**How it stays undo-safe across every macOS app:** writing `AXValue` or
`AXSelectedText` directly fails in WebKit and skips Undo in AppKit and Chromium.
Flash never writes text through Accessibility.

Instead, it selects the computed range via `AXSelectedTextRange` (falling back
to native Shift-selection keys when an app hides its text) and sends the app's
own keys (`input delete_backward`, `clipboard cut`/`copy`/`paste`,
`input newline`) or a transient pasteboard loan tagged
`org.nspasteboard.TransientType` (for `r`, `~`, `gu`/`gU`/`g~`, `>`, `<`, and
`J`) so your clipboard history stays clean and `u` / ⌘Z always undoes cleanly.

**Where Flash stops (honest boundaries):**
- Terminals (`@terminals: false`), unengaged pages, password/uneditable surfaces,
  and IDEs declaring `own_text_editing` (VS Code, JetBrains, Zed, Sublime Text)
  are never edited by default. Override a single app with
  `[mode.apps."<bundle-id>".text] enabled = true` (or disable everywhere with
  `[mode.text] enabled = false` if you prefer [kindaVim](alternatives/kindavim.md)
  or [SketchyVim](alternatives/sketchyvim.md)).
- `.` repeats resolved Flash editing commands (`dd`, `dw`, `rx`, `>>`), not
  freeform text typed while inside INSERT mode.
- Blockwise selection (`ctrl+v`) is not implemented yet.

## The command line

`:` takes Flash's commands (`:tab next`, `:window move --position=lefthalf`),
cut to unique prefixes (`:ta nex`), and Vim's ex commands at their usual
minimums. Every one is in the [alias table](commands.md#vim-command-line-aliases):

| Ex command | Runs |
| --- | --- |
| `:q`, `:wq`, `:x`, `:qa`, `:qa!` | Close the tab, or the window of an app without tabs, quitting the app with its last window; save, then the same; quit the app; force-quit it |
| `:w`, `:up` | Save |
| `:sav`, `:e!`, `:p`, `:ha` | Save as; revert to the last saved version, after asking; print |
| `:opt`, `:hid` | The app's settings; hide the app |
| `:tabn`, `:tabp`, `:tabn 3`, `:tabm +1` | Next, previous, third tab; move the tab |
| `:bn`, `:bp`, `:b 3`, `:bd` | Buffers are tabs: next, previous, third, close |
| `:ls`, `:buffers`, `:files` | The window switcher: every window, most recently used first |
| `:sp`, `:vs`, `:new` | Split the pane; open a window |
| `:winc l` | Any `ctrl+w` key from the command line |
| `:norm 3gt` | Run what typing those keys in NORMAL runs (`3gt` is tab 3, `ma` sets mark a, `@a` plays macro a) |
| `:!git status` | Run a shell command and show its output |
| `:reg`, `:di`, `:mes`, `:checkh`, `:ve` | Clipboard history and registers, logs, `resident doctor`, About |
| `:42`, `:$` | Line 42, the last line, of the field you engaged |
| `:so` | Reload the configuration |
| `:h normal-mode` | Open a page of this documentation |

`!` keeps its meaning where Vim's would matter: `:qa!` force-quits, while
`:q!` and `:w!` run as without it, since Flash holds no unsaved changes. A
topic alone runs its only action only when that action just shows
something (`:logs`, `:mappings`): `:display` is Vim's `:di`, the registers,
never the displays going to sleep (`:display sleep` does that).

The line edits as Vim's does: `ctrl+w` deletes the word before the caret,
`ctrl+u` everything back to the `:`, and `ctrl+r` then a register name
inserts that register (`ctrl+r a`, `ctrl+r +` the clipboard, `ctrl+r :` the
last command line). Up and Down recall only the past lines that start with
what you typed (`:tab` then Up skips `:q`), and `@:` in NORMAL runs the last
one again.

## From the shell

Every command line entry runs from a terminal as the same words:
`flash tab next`, `flash normal 3gt`, `flash '!date'`. Scripts get an exit
code: 0 when the command ran, 1 when it failed or found nothing to act on,
and 2 when the words name no command or more than one
([commands](commands.md)).

## Make it yours

Remap anything in `[mode.normal.mappings]`, and remove a default with
`false`, as `:unmap` would:

```toml
[mode.normal]
leader = "<space>"

[mode.normal.mappings]
"t" = false
"<leader>w" = ["flash", "window", "switch"]
```

Mark keys and `q` / `@` give way to any mapping on the same keys: a `'a`
you bind runs instead of jumping to mark `a`, and `'d` still jumps.

The motions live in `[mode.text.mappings]`, read before NORMAL's table
while a field is engaged: a key mapped there changes it in text alone, and
`"H" = ["flash", "history", "back"]` there gives `H` its NORMAL meaning back
in text ([change the text keys](normal-mode.md#change-the-text-keys)).
`v` in `[mode.text.mappings]` starts charwise VISUAL inside engaged text (while
NORMAL's `v` starts HOLD), `V` in `[mode.normal.mappings]` starts linewise
VISUAL in any focused field, and VISUAL's operators and text objects live in
`[mode.visual.mappings]`, read before the motions
([change the keys](visual-mode.md#change-the-keys)).

## From Vimium

`f` hints and clicks, `<a-f>` (`alt+f`) keeps hinting after each click, `J` /
`K` and `gt` / `gT` switch tabs, `x` / `X` close and reopen, `H` / `L` go back
and forward, `r` reloads, `gi` focuses an input, `/` finds, `gg` / `G` scroll to
the ends, `g0` / `g$` take the first and last tab, `<<` / `>>` move the tab and
`gs` shows the source: the same keys.

HOLD (⌘⌃H) is visual mode in a page; in a text field `v` and `V` are
[VISUAL](visual-mode.md). Hold Command on the last hint key to open a link in a
new tab, with `f` or along an `alt+f` chain. A few Vimium keys ship unbound,
each for a reason:

| Vimium | Why it is not a default | Add it |
| --- | --- | --- |
| `yy`, `yf` (copy the page's, a link's URL) | `y` copies the selection at once; a `yy` would make it wait for `sequence_timeout_ms` | `"yy" = ["flash", "url", "copy"]`, `"yf" = ["flash", "mouse", "target", "--copy-url"]` |
| `T`, `b` (search tabs, bookmarks) | Searching lives in the flashlight, one key away | `"T" = ["flash", "mode", "flashlight", "--query=@tabs"]`, `--query=@bookmarks` |
| `o` / `O` (open a URL) | Opening lives in the flashlight; `o` and `O` stay free, as Vim's open-line keys Flash does not have | `:flashlight`, or the flashlight shortcut you map |
| `F` (open in a new tab) | `F` is the [mouse grid](mouse-grid.md) | `f`, then Command on the last hint key |
| `p` / `P` (open the clipboard's URL) | `p` and `P` paste, as in Vim | `:open <url>` |
| `[[` / `]]`, `gu` / `gU`, `W`, `yt`, `^` | Flash has no command for a page's next link, editing the URL, detaching or duplicating a tab, or the last-used tab | None yet |

[Mapping syntax](mappings.md) spells keys, chords and sequences, and the
[alternatives](alternatives/vimium.md) pages cover Vimium and Surfingkeys
users.
