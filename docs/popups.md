# Popups

A popup is a small window Flash opens right over your apps: anchored below a
status-bar label on hover, pinned with a right-click, or launched centered on
screen via `mode terminal`. Every popup renders on Flash's built-in Ghostty
terminal surface, declared under `[popup.<name>]` as one of two kinds:

- a **text popup** sets `text`, using the same [status format](status-format.md),
  sources, and plugins as the status bar. Hovering draws a fast, lightweight
  read-only preview in memory with no background subprocess; pinning, focusing,
  or opening it standalone hands it to an interactive `less` pager with
  scrolling and `/` search.
- a **terminal popup** sets `command`, an argv array Flash runs inside a real
  interactive terminal session: `btop`, a shell, `newsboat`, `calcurse`, or any
  CLI/TUI you already use.

## Quick start

Define a popup and attach it to a status-bar segment or key binding in
`~/.config/flash/flash.toml`:

```toml
[popup]                      # the chrome every popup shares
bg = "#242933"
padding = 10

[popup.date]                 # a text popup
text = "#{flash.calendar}"

[popup.btop]                 # a terminal popup
command = ["btop"]
size = "90%x85%"
persistent = true

[statusbar]
enabled = true
template = "#[align=right]#[popup=btop]CPU MEM#[nopopup] #[popup=date]%H:%M#[nopopup]"

[mode.all.mappings]
"cmd+ctrl+[" = ["flash", "mode", "normal"]  # turns Flash's modes on; once per config
"cmd+ctrl+i" = ["flash", "mode", "insert"]

[mode.normal.mappings]
"'t" = ["flash", "mode", "terminal"]               # the built-in terminal popup
"'b" = ["flash", "mode", "terminal", "--name=btop"]
```

See the [example status strip](examples/statusbar/README.md) for a complete
configuration. Install and configure the tool yourself; Flash provides its
popup, keyboard access and lifecycle. If a command is missing, install it on
your login `PATH` and press Command-R; `flash resident doctor` reports missing
popup commands, and [logs](/logs) in [browser help](help.md) (`:help`) say why
a popup stopped.

## Style

[`[popup]`](config:popup) holds the style keys every popup shares, hover previews and
standalone windows alike. Every other `[popup]` key is a table, a named popup;
TOML types tell the two apart, and an unknown scalar key is diagnosed with the
closest style key.

| Key | Default | Meaning |
| --- | --- | --- |
| `fg` | `#D8DEE9` | Default text colour; `#[fg=…]` in a text popup overrides it |
| `bg` | `#2E3440` | Surface and terminal background |
| `border` | `#4C566A` | Border colour |
| `border_size` | `1` | Border width, 0–12 points |
| `corner_radius` | `8` | 0–64 points |
| `padding` | `8` | Space around the terminal, 0–64 points |
| `min_width` | `480` | Narrowest a text popup gets, 80–2000 points |
| `max_width` | `750` | Widest a text popup grows, 80–2000 points |
| `offset` | `8` | Gap between the status bar and a hover popup, 0–64 points |

Colours are `#RRGGBB` or `#RRGGBBAA`. The default background is opaque; an
alpha byte on `bg` still shows through. A terminal popup whose program paints
its own background over at least half the screen, as btop and tokscale do,
gets that colour in the padding around its grid too, so it never sits inside a
frame of `bg`; `bg` stays the terminal's default background, which the
program's own colours were chosen against.

Terminal text is opaque, so a translucent `fg` is mixed over `bg`. At the
13-point font with 10-point padding and a one-point border, the 480-point
`min_width` fits 50 content columns and the 750-point `max_width` 80, enough
for the framed three-month [calendar](calendar.md)'s 79.

## Declaring popups

A popup name uses letters, digits, `_` and `-`. Each `[popup.<name>]` sets
exactly one of `text` or `command`; a later file's `[popup.<name>]` replaces
the whole definition. An invalid declaration is diagnosed and keeps the
previous file's definition; on reload, a terminal popup whose new declaration
is invalid keeps running on its last good one until it is fixed or removed.

A text popup takes only `text`. Its body keeps its newlines and supports the
whole status format: colours, bold, italics, underline, dim, reverse, links.
It reads the values the bar already collects, so opening it starts no
collector.

A plugin value is the exception: one that only the popup reads is sampled only
while the popup is open, hovered, pinned or standalone, so its plugin is told
when the popup opens and the value lands a moment later (the `processes`
plugin's focused-app figures: a placeholder at once, the figures 0.15 s later,
each on the bar's next evaluation). Until then the popup shows what the value
last was, if it was shown before.

A value the bar or a widget also shows is already there.
`#[popup=inline:<percent-encoded-body>]` lets a dynamic row carry its own body
instead of naming a popup. A text popup is as wide as its widest line, from
`min_width` up to `max_width` and the screen; longer lines wrap and taller
content scrolls in the pager. The floor leaves room for the pager's `/` search
prompt and for wider values after Command-R.

A terminal popup takes:

| Key | Meaning |
| --- | --- |
| `command` | argv array; required |
| `cwd` | working directory |
| `env` | table of extra environment variables |
| `size` | `"COLUMNSxROWS"`, default `"100x28"` |
| `persistent` | `true` for one long-lived process; default `false` |
| `pause_hidden` | `true` stops a persistent process while hidden; default `false`, needs `persistent = true` |

Commands use the shared [environment and path
resolution](configuration.md#executables-and-opaque-arguments): the
login-shell environment, `$VAR` and a leading `~` expanded on every argument
and `cwd`, and only the executable and `cwd` resolved against the defining
file. Set `cwd = "."` for arguments relative to that file. Shell syntax needs
an explicit shell, for example `["/bin/sh", "-c", "exec btm"]`.

A fresh popup whose command contains `$FLASH_STATUS_LINK` is not prewarmed.
When a hover starts it, that variable is the `#[link]` on the hovered span,
and `$FLASH_STATUS_LINK` in an argument expands to it. A persistent popup
starts before any hover, so it does not receive the hovered link.

Every session exports `TERM=xterm-256color` and `COLORTERM=truecolor`; the
inherited `NO_COLOR` is removed, and an explicit `env = { NO_COLOR = "1" }`
opts that popup out. The configured colours apply before the process starts,
so its first terminal queries see the popup's palette. A popup has a
controlling PTY with ordinary job control, terminal responses, input modes,
alternate screens, and resize notifications.

Each side of `size` is a cell count from 1 to 1000 or a percentage from 1% to
100% of the visible frame of the screen the popup shows on, for example
`"120x36"`, `"90%x85%"` or `"120x80%"`. A percentage may be fractional, such
as `"78.615%"`; a cell count stays a whole number.

A percentage sizes the whole popup, padding and border included. Every grid is
clamped to the screen. A popup sized in percentages resizes its PTY when it
shows on another screen and when its screen's visible frame changes (a display
change, the menu bar, the Dock); hidden ones refit to the main screen.

A popup that is already showing is placed again on that new geometry: one
hanging from a label follows the label, and a standalone one recentres on the
screen that still contains it. Changing `size`, colours or fonts keeps the
process, and so does `pause_hidden`, which pauses or continues it in place;
changing `command`, `cwd`, `env` or `persistent` replaces it. Removing a
declaration stops it.

### The terminal popup

`config.default.toml` declares one terminal popup, `terminal`: a fresh login
shell, `["$SHELL", "-l"]`, in the home directory. `mode terminal` without
a name opens it. Redeclare [`[popup.terminal]`](config:popup.terminal) to change it.

## Lifecycles

A terminal popup has one of two lifecycles; there is one instance per name
either way.

**Persistent** (`persistent = true`) popups start once the login environment
resolves, even with the status bar disabled or no label referring to them.
Showing attaches to the running process, and hiding keeps it, with its screen
and history; its output is parsed while hidden.

When the process exits, Flash restarts it: the first retry waits 100 ms, and
repeated exits within a second back off to 1, 2, 4, 8, 16, then at most 30
seconds. Running for a second resets the delay; ten consecutive failed starts
park it until an explicit restart or a definition change. The last screen
stays visible, with an `Exited (N) · restarting automatically` footer, while
it waits.

A persistent program runs while hidden, and its CPU counts on your Mac even
though it is not Flash's: btop redraws on its own interval whether or not its
popup shows. `pause_hidden = true` stops the process group (SIGSTOP) whenever
the popup is hidden and continues it (SIGCONT) when the popup shows, so it
costs nothing in the background and keeps its state: no restart, no reload of
its data.

The trade-off is what you see first: the screen a shown popup opens on is the
one the program drew before it was paused, stale until the program redraws on
its own interval or on the resize a size change queued meanwhile; a process
paused from its start, never shown yet, draws its first screen when first
shown, as a fresh popup does.

A stopped process reads no input, answers no signal and no network, and holds
whatever it holds: a program that others connect to, a sync client, a download
in flight does not belong in a paused popup.

A stop, quit or restart continues the process first, so it can act on its
hangup and leave on its own terms. `pause_hidden` needs `persistent = true`: a
fresh popup's process stops when it hides, so pausing it is a contradiction
the loader reports.

```toml
[popup.btop]
command = ["btop"]
size = "90%x85%"
persistent = true
pause_hidden = true
```

A command that cannot start at all fails the same way on every retry, so it
skips the backoff and waits: a bare name no directory of the login `PATH`
holds (`btop: command not found · install it, then
Command-R`), an executable `execve` refuses, or a working directory that
cannot be entered.

No child is forked for a missing command. Command-R (`popup restart`) first
rereads the login environment, so a tool installed since Flash started is
found, and a configuration reload retries every such persistent popup once the
environment is reread. `flash resident doctor` lists popup commands missing
from the login `PATH`.

**Fresh** popups (the default) run one process per showing, and dismissing the
popup stops it. A process you end by typing into it (`exit` in a shell, `q` in
btop) closes the popup. One that ends by itself before any key, paste or mouse
report reached it leaves the popup open on its last screen until you dismiss
it as usual, with an `Exited (N)` footer when the status is not 0; scrolling
its history does not count.

That screen is final, so the popup drops its blank trailing rows and its
cursor and fits the output. No process is left to read keys, so a focused one
closes on a key press (Command-C still copies, and Command-V does nothing);
`popup restart` (Command-R) runs it again in place.

A fresh popup a user can open is **prewarmed**: Flash keeps its next process
running hidden, so showing it attaches to a live screen instead of waiting for
the program to start. The next process starts once the previous one is gone,
so a program holding a lock (newsboat's cache) can start again.

A popup counts as openable when it appears in a `#[popup=<name>]` marker of
the enabled bar's template or text popups, in a
[`[statusbar.click]`](config:statusbar.click) `mode terminal` action, or in a
`mode terminal` mapping of any scope (`mode terminal` without a name counts
for `terminal`).

Any other fresh popup starts when it is opened: on `mode terminal`, or on
hover after a 150 ms dwell with the pointer still on its label, so sweeping
across the bar never forks one child per label.

A prewarmed process that ends before it is ever shown is a one-shot report:
started ahead, it would be stale by the time it shows. Flash does not replace
it; until the popup's `command`, `cwd`, `env` or `persistent` changes, that
popup starts when opened, like one nothing refers to, so each showing runs a
current report.

[tokscale](https://github.com/junhoyeo/tokscale)'s `usage` prints your AI
subscriptions' quotas and exits, so it makes a one-shot report popup. It is
yours to install, for example with `npm i -g tokscale`, mise or bun; Flash does
not install it.

```toml
[popup.ai-usage]             # a one-shot report
command = ["tokscale", "usage"]
size = "68x16"
```

When the tool has an interactive view of its own, prefer it in a persistent
popup: it shows at once, keeps its state, and refreshes itself. The
[example status strip](examples/statusbar/flash.toml) runs tokscale's TUI that
way.

A text popup's hover preview spawns no child process at all: it renders
directly into `TerminalPreviewBuffer` in memory. When pinned, focused, or
opened standalone, its `less` pager is fresh too: it starts on focus and stops,
removing its snapshot file, when it closes.

## Showing popups

**Hover** previews the label's popup, placed once from the label, not the
pointer: centred on the label's text (the span the hover wash covers, without
its outer separator spaces), its top `offset` points below the bar, and
clamped to the screen that bar is on. Moving the pointer along the label never
moves it; moving onto another label switches to that label's popup, hung from
that label.

While the label only changes width, one edge staying put (a carousel line, a
value growing), a refresh or a size change keeps the popup where it is, so it
never slides sideways under you; when the bar re-lays out and the label moves,
it follows the label.

Leaving the label hides the preview immediately, and so do a click anywhere
outside Flash's status bar, a change of focused app or window, a bare Escape
(swallowed while a preview shows, except in the command line, during hints, or
while a focused terminal owns the keyboard), and `mode normal`; the preview
then stays closed until the pointer leaves the label.

Hover works anywhere in the band, its top point row included, where a pointer
thrown at the bar comes to rest. The native menu bar owns the band only while
it is revealed under the pointer: the bar then shows no wash, preview or
pointing hand, a reveal clears any already showing, and hover resumes when the
native bar folds away.

A hovered text popup refreshes as its values change, rendering directly into
`TerminalPreviewBuffer` on the spot so its first frame is ready immediately.
For a terminal popup, the panel appears with its first frame, so a program
still starting never shows an empty box; it waits 150 ms at most. A persistent
popup kept parsing its output while hidden, and showing it draws that current
screen at once rather than the one it had when it was hidden.

**Right-click** a popup label to pin it and focus its terminal; repeated
clicks keep it open, and right-clicking another label switches the focused
popup. A separate hover preview can appear beside it without taking keyboard
focus; clicking or pinning that preview makes it the focused popup. Left-click
follows a link or configured click action when present; otherwise it leaves
the hover preview unchanged.

Pinning leaves a preview where it is, and a pinned popup stays hung from its
label while the pointer moves. When that popup loses focus — another app comes
forward, a click lands outside Flash, or the panel loses key, as when newsboat
opens an article in the browser — it leaves the screen instead of floating
above the new window.

A focused popup makes Flash the active app, so bringing any app forward
counts, the one the popup covers included (clicking back into the browser
behind it, or `open` raising it). A persistent popup is hidden and keeps its
process; a fresh one is closed and its process stops. A popup is otherwise
only up while the pointer hovers its label.

**`mode terminal --name=<name>`** shows a popup standalone, centred on the
focused application's screen and focused. Without a name it opens `terminal`.
A text popup shows the document the status bar last evaluated, so it needs
`[statusbar] enabled = true`; without it Flash logs a warning and shows
nothing. One popup owns keyboard focus at a time: entering another hides a
persistent one and stops a fresh one, and entering the popup already focused
does nothing.

Other labels can show one separate hover preview while the standalone terminal
stays open and keeps its keyboard input. Leaving the label hides only that
preview. Hovering the focused popup's own label keeps its existing window and
session in place rather than showing it twice. Clicking or pinning a different
preview transfers focus to it; leaving TERMINAL or switching to another app
closes both presentations.

A focused popup, whether entered with `mode terminal`, pinned from the
bar or clicked, puts Flash in TERMINAL mode (the mode label is
`mode.labels.terminal`): its terminal receives every key its
[`[mode.terminal.mappings]`](config:mode.terminal.mappings) leave alone, and plain Escape reaches the program.
`mode leave` leaves TERMINAL like any other mode: it closes the popup and
restores the previous mode and application. The default mappings are:

```toml
[mode.terminal.mappings]
"cmd+q" = ["flash", "popup", "quit"]    # stop the process
"cmd+r" = ["flash", "popup", "restart"] # restart it now
"cmd+w" = ["flash", "mode", "leave"]    # close the popup
```

| Command | Effect |
| --- | --- |
| `mode terminal [--name=N]` | Show `N` (default `terminal`) standalone and focus it |
| `mode leave` | Close the focused popup and restore the previous mode and app |
| `popup restart [--name=N]` | Restart the focused or named popup's process now |
| `popup quit [--name=N]` | End the focused or named popup's process |

`popup restart` works for every kind: a text popup reevaluates its format at
the current time with the latest collected values. `popup quit` ends a
persistent process, which then restarts automatically; a fresh popup or a
pager closes. Only effective INSERT mappings for `mode normal` or `mode leave`
are inherited as terminal exit mappings; explicit terminal mappings override
them.

Exiting through an inherited NORMAL mapping restores the previously focused
application; losing focus to another app does not steal it back. Menu reveal,
focus loss, removed labels and other Flash surfaces dismiss a hover or pinned
popup. See [popup input](terminal-mode.md) for sequences and key routing.

A focused text popup holds its content and search stable: reopen it or press
Command-R to consume the latest values. Selecting text and Command-C work in
every popup. Shift-click opens HTTP(S) links, including printed URLs and OSC 8
hyperlinks, without forwarding the click to the program; wrapped URLs stay one
link, and Shift-drag selects even when a TUI requests mouse reporting.

The terminal reads only `http` and `https` hyperlinks with a host, and the
open goes through the same door as a `#[link]` on the bar
([status bar](statusbar.md#turn-a-label-into-an-action)), so
`[statusbar] link_schemes` never widens what a popup's program can have macOS
open. Command-V uses Ghostty's paste encoder and respects bracketed paste.
macOS input-method composition stays local to the popup.

## Diagnostics

Set `[debug] log_level = "debug"` (or `"trace"`) to record popup diagnostics in
`~/Library/Logs/Flash/flash.log`:

- `[statusbar] hover_regions_changed` and `[statusbar] hover_target_changed`:
  hover regions, pointer targets, whether the window passes mouse input
  through and whether the native menu bar suppressed the hover.
- `[popup] presentation_changed` / `[popup] layout_changed`: dismissal
  reason, terminal grid, frame readiness, rendering state and panel
  visibility.
- `[popup] terminal_state`: PID, exit status, and spawn failure category and
  reason, under `core:StatusTerminalRegistry.lifecycle` (`warn` for a
  failure). `[popup] restart_parked` is an `error`: a persistent process that
  kept failing waits for `popup restart` or a configuration change.
- `[popup] restart_scheduled`: attempt and delay of a persistent restart,
  under `core:StatusTerminalRegistry.restart`; `[popup] prewarmed` marks each
  prewarmed start, and `[popup] starts_on_show` a prewarmed process that ended
  before any showing.
- `[statusbar] menu_reveal_changed`, `[statusbar] hover_eligibility_changed`
  and `[statusbar] inline_popup_rejected`.

Records carry a hashed popup ID; they exclude popup names, text, URLs, terminal
contents and command arguments. A healthy plugin with no hover target points to
hit regions or input routing; a target with no visible panel points to
presentation.

## Internals

### Ownership

`StatusTerminalRegistry` owns every popup session on the main thread, keyed by
popup name, with an explicit kind: `pager` (a text or inline popup's `less`
over a private snapshot file) or `terminal` (a configured command).

A terminal popup's lifecycle is `persistent` or `fresh`, and a persistent one
may be paused while hidden (`pause_hidden`): the registry records which popups
a showing is attached to and which processes it stopped, and
`StatusPopupPause.action`, a pure function of the definition, the session
state, whether the popup shows and whether its process is paused, decides the
one SIGSTOP or SIGCONT the registry sends on `open`, `hide`, a process
reaching `running` while hidden, or a policy change in place.

`StatusPopupController` owns presentation through two surfaces: one focused or
standalone popup and one hover preview. A popup name occupies at most one
surface, and promotion moves the existing preview and its session into the
focused role. Only that role owns keyboard input.

Each surface places a label's popup with `OverlayPanel.statusBarPopupFrame`, a
pure function of the label's span, the popup size, the screen's visible frame
and `offset`; a refresh re-hangs a shown popup from the nearest span of the
same name. It tells the registry when a showing starts (`open`,
`preparePager`) and, exactly once, when it ends (`hide`); the registry decides
from the kind and lifecycle whether that stops the process.

One restart mechanism, a per-name backoff with one pending work item, revives
a persistent process. A fresh process that ends by itself while showing stays
registered, exited, until `hide`; `TerminalSession.receivedInput` tells a
typed exit, which releases it at once, from a report. Removing, replacing or
reloading a declaration, and quitting Flash, cancel pending restarts; replies
carry the session and restart generation, so a late callback never mutates a
replacement.

Each terminal run also owns a generation. A stop, restart or shutdown
invalidates queued state, frame and input publications before teardown starts;
cancelled PTY sources and frame coalescing work cannot read from a replacement
process. A restart publishes the new run's initial frame even when its blank
screen matches the old one. Frame generations also prevent an older queued
publication from overwriting the synchronous snapshot used when a view binds.
Cleanup completions and diagnostics still identify the retired process.

The configuration reload computes one set of terminal popup names
(`Config.terminalPopupNames`) for the status bar's hover regions and the
hover handlers, and one prewarm set (`Config.prewarmedPopupNames`).

### Sessions and frames

`FlashTerminal` owns a serial worker queue per terminal. The queue performs
PTY I/O, VT parsing, input encoding, resize, and immutable frame extraction. A
C-only `forkpty`/`execve` boundary prepares the controlling terminal; Swift
never runs in the post-fork child.

The child resets signal dispositions and closes unrelated inherited
descriptors: the parent enumerates its open descriptors before `fork`, and the
child closes every number up to the highest plus 64 of slack for descriptors
other threads open meanwhile, using only `close`. It never sweeps the whole
descriptor table, which a raised `RLIMIT_NOFILE` (184,320 descriptors under a
login shell's unlimited `ulimit -n`) made cost about 165 ms per spawn. Flash
reports executable or working-directory failures through the session state.

Hidden sessions keep running and their output is parsed, but no frame is built
for it: a session only snapshots its grid and hops to the main thread while a
visible view wants frames (`TerminalSession.setWantsFrames`), and re-showing
publishes one frame immediately.

Frames publish on the leading edge: output after a quiet period is snapshotted
at once, and only a burst inside the 16 ms interval waits for its end, so a
keystroke echo never pays a coalescing window and continuous output settles at
about 60 Hz.

Viewport scrolls share the same coalescing. A snapshot visits only the rows
libghostty reports dirty and reads each with one bulk getter per cell
(`ghostty_cell_get_multi` over the row's raw cells) plus style, grapheme, and
hyperlink lookups only where the row's flags call for them.

Rows are shared copy-on-write values of 20-byte cells with per-row grapheme
and hyperlink tables and their own wrap and blink flags; a reread row equal to
its predecessor keeps the previous storage, and a snapshot with nothing
visible moved is not published at all. Reapplying the colours already in
effect, which every view bind and configuration apply does, is free. Hidden
views do not draw. There is no PTY polling loop and no redraw timer.

Scrollback depends on the kind: persistent popups keep about 2,000 lines and
4 MiB, fresh popups 1,000 lines, and pagers none, since `less` pages on the
alternate screen; libghostty applies the caps at its page boundaries. The input
queue is bounded at 4 MiB; an input batch exceeding available capacity reports
rejection without recording its contents. Key and mouse encoding reuse one
libghostty event each and reread terminal modes only after output or a reset
changed them.

### Pagers and direct hover previews

A text popup's document becomes terminal escape sequences — styled runs and
OSC 8 links, with literal control characters made inert — through
`StatusPopupController.documentVT`. What consumes those bytes depends on
whether the showing is interactive:

- **Read-only hover preview (`TerminalPreviewBuffer`).** Non-interactive hover
  previews feed the VT bytes straight into a reusable in-memory
  `libghostty-vt` terminal (`TerminalPreviewBuffer`, calling `flash_vt_write`)
  and display the resulting `TerminalFrame` directly on `TerminalView`
  (`display(frame:sourceID:)`). No temporary snapshot file is written, no
  `forkpty` runs, and `/usr/bin/less` is never spawned, making hover first
  frames roughly 19.7× faster while rendering through the exact same terminal
  grid, font, colour and hyperlink pipeline.
- **Focused or standalone pager (`/usr/bin/less`).** Pinning a hover preview
  (right-click or click) or opening a text popup standalone hands off to a
  real `StatusTerminalRegistry` `pager` session running
  `/usr/bin/less -R --mouse` over a private registry-owned snapshot file,
  keeping the preview's current frame on screen (`preserveCurrentFrame: true`)
  until `less` paints its first frame.

  Snapshot files are written on a utility queue only when their bytes change;
  dismissal, startup failure and shutdown remove them with their temporary
  directories. The pager grid is measured from the document: printable ASCII
  takes one cell per byte without sanitizing, and anything else goes through
  `CFlashTerminal`'s width tables (`flash_unicode_width`). `less` keeps its
  last row for the prompt; a hover preview clips it, a focused pager keeps it
  for `/` search and messages.

  A refresh reloads the snapshot with `gR`, and `less` repaints the page by
  scrolling each line up from the bottom over several writes, so a frame
  between two of them shows the page shifted. The session holds the frames
  that redraw causes (`TerminalSession.sendRedraw`) until its output has been
  quiet for three frame intervals, half a second at most, and publishes the
  finished page once; typed keys and scrolls keep their leading-edge frames.

A focused or standalone pager keeps the document it has until Command-R. One
exception covers a popup that opens on plugin values nobody was showing and
that have no current value: none yet, or the last one Flash kept when their
plugin stopped sampling. Their plugins start sampling at that moment, so the
document it opens with lacks them.

The status controller says so (`popupAwaitsValuesSink`), and for one second
(`StatusPopupController.documentSettle`) that showing follows its document as
a hover preview does, then keeps it. A kept value is gone within half a second
of the opening, so the document a popup keeps never holds one. A popup whose
values were already shown or are published by a plugin that never stopped, or
that reads no plugin value, never follows.

### Stopping

Flash owns the child and its terminal process groups. Stop continues a paused
process group first (a stopped process handles no signal but kill), then sends
hangup and termination, allows a bounded grace period, escalates to kill, then
closes the PTY before a bounded nonblocking reap. Both 200 ms waits block on
the kernel's exit event (`kqueue`) rather than sleeping between polls, so a
stop returns as soon as the child is gone.

Application shutdown stops every active and retiring session at once through
`TerminalSession.shutdown(_:)`, each on its own queue, so quitting takes as
long as the slowest child rather than the sum. Exceptional kernel exit delays
are tracked by an in-process reaper, which reaps the child when the kernel
reports its exit (a process-exit dispatch source, no retry timer), and logged;
they never block the main thread indefinitely.

A child's exit event is followed by a blocking reap, which waits out the
moment between the kernel's report and the child becoming reapable instead of
re-checking on a timer. The registry retains retiring sessions until their
asynchronous stop completes. Commands should remain in the foreground; popups
are not a mechanism for launching detached services.

### Drawing

The terminal view draws each row in its own Core Animation layer and repaints
exactly the rows whose contents, selection, or configuration changed; a
layer-backed view would merge several dirty rects into their bounding box. Row
layers are opaque and draw asynchronously, so a repaint is recorded on the
main thread and rasterised off it.

Backgrounds paint as merged runs of one colour and cells on the terminal's own
background need no fill at all. Every glyph is placed at `column × cellWidth`
with `CTFontDrawGlyphs`, one call per run of a font variant and colour, from a
per-variant scalar-to-glyph cache; a scalar the monospaced font lacks resolves
once to a fallback font's glyph (including colour emoji), clipped to its
cells.

Only grapheme clusters and scalars no font covers use a cached Core Text line
in their own clipped cell. Text therefore never drifts from the integral cell
grid that backgrounds, selection, the cursor, and hit testing share. Glyph,
line, and colour caches are bounded and retire their older half instead of
wiping when full.

The cursor is its own layer drawn as an inverted cell, and blinking text draws
in a transparent layer over its row; both blink through an opacity animation
that Core Animation runs in the render server, without a timer or a redraw.
The `FlashTerminal` and `CFlashTerminal` modules compile optimized in the
incremental dev build too, so the daily-driver bundle runs the same per-cell
code as a release build.

### Build and verification

The backend pins libghostty-vt to `4dd09c4688ada3315daf235135b6cb15cacfa9a2`
and Zig 0.17.1, built ReleaseFast. `mise run build:ghostty` downloads the
pinned source with a SHA-256 check, removes retired revisions, and caches a
native macOS static XCFramework under `build/ghostty`. `--release` builds the
arm64 and x86_64 slices in parallel and combines them into the macOS slice.

Finished slices are stamped per architecture and reused without invoking Zig,
and a universal framework for the pinned revision already satisfies `--dev`,
so alternating release and development builds does not rewrite the framework
or relink SwiftPM products.

The x86_64 slice uses Zig's macOS baseline (core2): Ghostty's build replaces a
macOS target with its generic macOS target on macOS hosts, so a `-Dcpu` model
has no effect. CI caches only the stamped XCFramework. The script does not
build or depend on the Ghostty application. The Ghostty MIT notice ships in
the application resources.

A fresh checkout bootstraps it with `mise run setup`; the build, test and integration tasks build it first:

```sh
mise run setup
mise run test -- --filter TerminalTests
```

The app build, CI, plugin conformance, and GUI integration tasks bootstrap this dependency automatically. Development deployment remains `mise run install:dev`.

`TerminalTests`, `TerminalLinkTests`, `TerminalSnapshotTests`, and
`TerminalRenderingTests` exercise real PTY startup, styled and Unicode output,
link interaction, redraws, hidden-frame suppression, session rebinding,
controlling-terminal dimensions, retained exit screens, input and what counts
as received input, resize, explicit restart, failed spawn, and bounded
shutdown and reaping.

Direct VT tests cover incremental snapshots, terminal queries, application
cursor input, Ctrl-C, Kitty modifiers and releases, bracketed paste, alternate
screens, and scrollback. `TerminalBenchmarkTests` prints `[bench] terminal`
throughput lines for VT parsing, snapshots, drawing, and PTY spawns
(`FLASH_TERMINAL_BENCH_MB` scales the parsed workload).

`StatusTerminalRegistryTests` cover both lifecycles, prewarming and one-shot
reports started on show, the persistent backoff, typed exits, kinds changing
on reload, screen refits, the exported terminal environment and parallel
shutdown; `StatusPopupControllerTests` and `OneShotTerminalTests` cover pager
ownership and cleanup, placement, percentage sizes across screens, standalone
text popups, preview dismissal, pinned focus, kept report screens and their
exit footers, and crash recovery in every presentation.
`StatusPopupPlacementTests` keep a label's popup on its label through pointer
moves, label switches, refreshes, resizes, relayouts, pinning and clamping at
both screen edges.
