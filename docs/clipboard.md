# Clipboard history and registers

Flash keeps a searchable local clipboard history (text, images, and files) plus
Vim-style text registers (`"0`, `"1`–`"9`, `"a`–`"z`, `"_`, `"+`, `"*`). Open the
picker anywhere with `!clip` in [Flashlight](flashlight.md), or view the full
[Clipboard](/clipboard) page with `flash clipboard show`.

## Quick start

Add a global shortcut to open clipboard history and adjust retention in
`~/.config/flash/flash.toml` (`--restore-mode` returns to INSERT after pasting):

```toml
[plugins.clipboard]
history_size = 1000                # 1–10000 retained entries
ignored_apps = ["com.1password.1password"]
ignored_types = []                 # extra pasteboard UTIs to ignore
ignore_regex = ""                  # regex matching text copies to skip
ignore_universal_clipboard = false # skip Handoff / Universal Clipboard copies

[mode.all.mappings]
"cmd+ctrl+v" = ["flash", "mode", "flashlight", "--query=!clip", "--restore-mode"]
```

Control recording or clear history on demand from a key, `:command`, or CLI:

```sh
flash clipboard pause                # stop recording (never backfills on resume)
flash clipboard resume               # resume recording
flash clipboard skip_next            # ignore the very next copy, then keep recording
flash clipboard clear --keep-pinned  # erase unpinned entries and staged images
flash clipboard clear                # erase every entry, including pins
```

Delete a single entry from the Clipboard page or run
`flash clipboard delete --id=<id>`. Concealed, transient
(`org.nspasteboard.TransientType`, including Flash's own pasteboard loans for
Vim text transforms), and auto-generated pasteboard items are always excluded.
[Privacy](privacy.md#data-stored-on-your-mac) lists what is stored and where.

The same page shows the text registers NORMAL, engaged text, and VISUAL use:
the unnamed register (the system clipboard), `"0` for the latest bare yank,
`"1`–`"9` for the rotating ring of linewise/multi-line deletes, `"_"` for the
black hole (discards deletes without touching the clipboard), and `"a`–`"z`
(uppercase `"A`–`"Z` appends). Press `"` and a register name before `y`, `d`,
`c`, `x`, `s`, or `p`; a named register leaves the clipboard and `"0` untouched,
matching Vim's `clipboard=unnamedplus`. `:reg` or `:di` opens this page.

⌘C, ⌘X and ⌘V belong to INSERT mode so native app shortcuts act directly while
typing; inside NORMAL, engaged text, and [VISUAL](visual-mode.md#operators),
use `y`, `d` / `x`, `c` / `s`, and `p` / `P`
([editing text in Vim mode](vim.md#editing-text-in-vim-mode)).

## Paste from the flashlight

`!clip` in the [flashlight](flashlight.md) lists the history: pinned entries
first, then the rest newest first, then the named registers. Type to narrow it:
an entry's first line is its title, and the next 120 characters are searched
too.

A row reads `Image 1280×800 PNG` for an image, the file name for a file copy,
and the first line for text. The flashlight lists every pinned entry and the
newest 1000 others, so a keystroke stays fast however large `history_size` is;
the Clipboard page searches every entry.

Map a key to open the list from any mode; `--restore-mode` returns to INSERT
after a paste made while typing:

```toml
[mode.all.mappings]
"cmd+ctrl+v" = ["flash", "mode", "flashlight", "--query=!clip", "--restore-mode"]
```

| Key | Does |
| --- | --- |
| `<cr>`, `<cmd-cr>` | Paste the entry into the app the command line covered, in the formats it was copied with |
| `<shift-cr>` | Paste its plain text only |
| `<alt-cr>` | Put it back on the clipboard without pasting |
| `<cmd-p>` | Pin or unpin it; the list stays open |

Flash gives the keyboard back to that app, puts the entry on the clipboard and
runs the app's own `clipboard paste`, so a terminal receives its paste shortcut
rather than typed text, and the mode does not change. The entry moves to the top
of the history instead of being recorded a second time.

A register row borrows the clipboard for one paste, as `register paste` does:
Flash puts the register's text on it, marked transient so no clipboard history
records it, runs the app's paste, and puts your copy back 400 ms later unless
you copied something else meanwhile. Snippets and inserted flashlight answers
paste the same way, so they never replace your clipboard or land in its history.

`@clipboard` lists the same rows: pinned entries, the history and the named
registers are three sources of the one `clipboard` resource type.

## Pins

A pinned entry lists first, in the flashlight and on the Clipboard page, and
trimming never drops it. Pins count toward `history_size`; they may fill all
but one of its entries, so a new copy always has room, and a lower
`history_size` trims only unpinned entries. Pin with `<cmd-p>` in the
flashlight, with `p` or the pin button on the Clipboard page, or by id:

```sh
flash clipboard pin --id=<id>
flash clipboard unpin --id=<id>
flash clipboard restore --id=<id> --paste   # paste it; --plain for its text only
```

`clipboard show --offset=0` prints a page of entries and their ids as JSON,
pinned entries first.

## Moving from Maccy or Clipy

Flash's history covers the everyday part of a clipboard manager: it keeps
text, formatted copies, images and file copies, skips what password managers
mark, and searches and pastes from the keyboard. Quit the other manager once
you have moved over, so that only one of them records your copies.

| Maccy or Clipy | Flash |
| --- | --- |
| Open the history (Shift-Command-C in Maccy, the history menu in Clipy) | A mapping to `:flashlight !clip`, as above |
| Type to search | The same |
| Return copies, Option-Return pastes | `<cr>` pastes, `<alt-cr>` only copies |
| Option-Shift-Return pastes without formatting | `<shift-cr>` |
| Option-P pins or unpins | `<cmd-p>`, or `p` on the Clipboard page |
| Option-Delete deletes an item | `⌫` on the Clipboard page, or `clipboard delete --id=` |
| History size | `[plugins.clipboard] history_size` |
| Ignore password managers | Built in: concealed, transient and auto-generated items are never recorded |
| Clipy snippets | The snippets plugin, or a pinned entry |
