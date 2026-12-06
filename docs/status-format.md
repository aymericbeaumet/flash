# Status format language

Flash uses the tmux **3.8** format and style language, with values supplied by
Flash. `statusbar.template`, text [popups](popups.md) and
[desktop widgets](widgets.md) share one compiler. There
is no tmux runtime dependency, tmux configuration import, or implicit connection
to a tmux server. Terminal popup commands have a separate lifetime; see
[popups](popups.md#lifecycles).

## Quick reference

| Syntax | Use |
| --- | --- |
| `#{flash.mode}` | Current mode's label (`NORMAL`, `INSERT`, `VISUAL`, `V-LINE`, …), a layer's `label` included |
| `#{flash.focused_app_name}` | Focused app |
| `#{flash.sysinfo.cpu_percent}` | A plugin's declared status value (`flash.<plugin>.<segment>`) |
| `#{flash.plugins.error_count}` | Plugin health aggregates (`flash.plugins.*`) |
| `#{module:user.clock}` | Reusable status-format fragment from `[statusbar.modules]` or plugin `status_modules` |
| `%H:%M` | Local time |
| `#[fg=green,bold]OK#[default]` | Style a span |
| `#[label]Cld#[default]` | Colour a name, then the ordinary foreground |
| `#[align=right]text` | Place a section |
| `#{?flash.secure_input,SECURE,}` | Conditional content |
| `#[meter=12]42#[nometer]` | Numeric bar |
| `#[spark]1 4 2 7 3#[nospark]` | Numeric history |
| `#[shrink]#{flash.focused_app_name}#[noshrink]` | Cut here first on overflow |

Missing values expand to empty text. A plugin's numeric value is empty when
unknown; do not assume that means zero. Time is never polled: `%H:%M`
refreshes on the minute and `%S` every second, whatever `interval` says.
Native `#(command)` runs an asynchronous shell job; for explicit argv, a
separate refresh cadence or numeric history, declare a named
[source](#jobs-sources-and-flash-styles). In [browser help](help.md)
(`:help`), [runtime](/state) shows the effective settings and
[plugins](/plugins) lists the status publishers.

## Authoring

Write the whole format inline in `template`. A long bar can span a multi-line
TOML string, one lane per line:

```toml
[statusbar]
enabled = true
template = """
#[align=left]#[pill]#{flash.mode}#[nopill] · #{flash.focused_app_name}
#[align=right]#{flash.sysinfo.cpu_summary} · %H:%M
"""
```

The bar is one line: a newline the template writes is dropped from the drawn
text, as is one inside a value it shows, so the TOML string above draws as the
single format `#[align=left]…#{flash.focused_app_name}#[align=right]…%H:%M`.
Write the separating space yourself where two lines meet; indentation is text.
Inside a style marker a newline separates tokens, as a space does. Text popups
preserve their interior newlines.

A desktop widget draws each line as its own status line: styles carry across a
line break, alignment starts again on the left. Style and alignment markers
are interpreted **after** format expansion, so a conditional can select an
entire styled/aligned section. Ordinary value substitution does not
recursively execute formats or jobs from the value; intentional re-expansion
uses `E:` or `T:`. Rich plugin/source values may still contain styles, links,
and popup markers.

The outer format performs native `strftime` expansion, so `%H:%M` written in
the template is the time; no `T:` is needed. Write `%%` for a literal percent
sign in authored templates; text inserted through an ordinary value is not
time-expanded. This also matters when authoring percent-encoded inline popup
bodies directly in a template. Plugin-supplied inline bodies arrive as values.

Time is applied to the compiled format, not its source: a template compiles
once, and each clock tick runs `strftime` over its text nodes and the text of
its `#()` commands, never the lexer or parser. A job is keyed by the command
as written in the template, and its output is never time-expanded.

Configuration supplies no tmux user options (`@name`): there is no
`[statusbar.options]` or `[widgets.<name>.options]` table, and a format that
reads `#{@name}` gets an empty value, as with any unset tmux option.

## Native language coverage

The compatibility baseline follows the `format.c`, `style.c`, `format-draw.c`,
`colour.c`, and `utf8.c` implementations at the upstream `3.8` tag. The matrix
covers the parser branches and their evaluation/drawing paths:

| Family | Native syntax and behavior | Verification |
| --- | --- | --- |
| Values and escaping | `#{name}`, `#D/#F/#H/#I/#P/#S/#T/#W/#h`, nested formats, escaped hashes/commas/braces, missing values | Pinned expansion corpus; explicit context tests |
| Literals and conversion | `l:`, `a:`, `b:`, `d:`, `c:` | Expansion corpus, all 256 palette entries and native named colors |
| Conditionals and booleans | `?condition,value,...,fallback`, `!`, `!!`, n-ary `&&`/`\|\|`; unevaluated branches stay inactive | Corpus; job/dependency branch tests |
| Comparisons and patterns | `==`, `!=`, `<`, `>`, `<=`, `>=` compare strings; `m` uses POSIX glob or extended regex, with `i`/`r` flags | Corpus with escapes, captures, invalid patterns, and Unicode |
| Arithmetic | `e` arithmetic/comparison operators, floating flag and precision | Integer/floating matrix, numeric-bound tests |
| Transformation | Ordered `s/pattern/replacement/flags`, shell/style/argument `q` quoting, semicolon modifier chains | Corpus including repeated substitutions and mixed transformations |
| Width and repetition | `=`, optional trim marker, signed `p`, `n`, `w`, `R` | Cell-width/byte-count, styles, hashes, controls, combining/wide text corpus |
| Re-expansion and time | `E:`, `T:`, `t:`, pretty/custom time flags, inherited time expansion | Corpus and fixed-clock context tests |
| Iteration | `S`, `W`, `P`, `L`, sort/reverse flags, active alternatives, `loop_last`, window neighbors | Explicit record-context tests |
| Name/pane lookup | `N` window/session queries; `C` pane substring/glob or POSIX regex search | Explicit context tests; absent context returns `0` |
| Shell output | `#(command)`, expanded command arguments, prior/latest line, output re-expansion with nested jobs disabled | Evaluator tests and owned-process lifecycle tests |
| Appearance | Native foreground/background/underline colors, ANSI/X11/RGB palette; all native attributes and compound attribute sets | Live drawing oracle and typed-run tests |
| Style state | `default`, one saved `push-default`/`pop-default`/`set-default`, attribute negation, transactional invalid-marker rollback, `ignore` | Live drawing oracle |
| Drawing | Left/centre/right/notch, fills, lists/focus/markers, native ranges, wide-cell clipping and combined grid characters | Live grid oracle at several widths and production surface tests |
| Width/pad styles | Native `width=` and `pad=` parse and retain their state; tmux 3.8 status drawing does not consume these fields | Explicit inert-style oracle cases |

A positive `p5` pads the value on its **right**; a negative `p-5` pads on its
left. `n:` measures UTF-8 bytes and `w:` measures native format cells, excluding
styles. Native format width counts scalars; final grid drawing also combines
emoji, variation selectors, flags, and joiners. These operations deliberately
use different width paths.

Native style markers use comma, space, or newline separators. A malformed marker
leaves the previous style intact. `ignore` causes following style markers,
including `#[noignore]`, to be displayed literally. Attributes accumulate;
underline variants are independent native bits. `default` resets appearance to
the current saved default without clearing layout/interaction state. Native
`range=user|name` carries a maximum of 15 UTF-8 bytes.

The matrix and differential cases are regression evidence, not a mathematical
proof for every possible string. When changing the language, add the failing
native case to the corpus and inspect the corresponding pinned parser branch.

## Context supplied by Flash

Flash supplies `flash.mode`, `flash.date`, `flash.focused_app_name`,
`flash.focused_app_bundle_id`, `flash.secure_input`,
the three-month `flash.calendar`,
`flash.<id>.<segment>` (such as [tiling](tiling.md#the-bar-and-plugins)
`flash.tiling.workspace` and `flash.tiling.workspaces`), `flash.plugins.loaded_count`,
`flash.plugins.ready_count`, `flash.plugins.error_count`,
`flash.plugins.errors`, `flash.plugins.spawn_ms`, `flash.plugins.spawn_id`,
`flash.source.<name>`, `flash.history.<name>` for
a source that keeps a `history`, and `flash.otel[.<field>]:<metric>[…]` for
a metric the [OpenTelemetry receiver](telemetry.md#reading-metrics-in-a-status-format)
holds. Inside a desktop widget, `flash.widget.name` and
`flash.widget.columns` name the widget and its width; elsewhere they are
unknown values. Host/user/process values and the process environment are
available through ordinary lookup.

`flash.secure_input` is `1` while secure input is on (a password field has
focus, so the keyboard tap sees no keys and a hint session reads keys through
the key window) and empty otherwise:
`#{?flash.secure_input,#[fg=red]SECURE#[default] ,}`. It is refreshed when the
keyboard tap reads it for a key, when a hint session starts, and by the
secure-input poll. A stuck hold is released automatically; the value stays
`1` until macOS clears the flag.

`flash.plugins.spawn_ms` is how long the most recent plugin launch took to
spawn its process, in whole milliseconds, and `flash.plugins.spawn_id` the
plugin it started; both are empty until a plugin has started.
`flash.plugins.errors` names the plugins `flash.plugins.error_count` counts,
sorted and comma-separated.

`flash.caffeinate.state`, a segment of the bundled `caffeinate` plugin,
is `on` while `caffeinate on` (or `caffeinate toggle`) keeps the Mac awake and
empty otherwise:
`#{?flash.caffeinate.state,#[label]AWAKE#[default] ,}`. A bounded hold
clears it when its `--minutes` run out. A bar, popup or widget that shows it
keeps the plugin's process running; without one the process starts with the
first `caffeinate` command.

The [next meeting](calendar.md#next-meeting) is the `calendar` plugin's:
`flash.calendar.next` reads `Standup in 12m`, then `Standup now`,
with its parts `next_title`, `next_in`, `next_minutes`, `next_start`,
`next_end`, `next_ongoing` and `next_link`
(`flash.calendar.next_minutes`, …). Every one is empty while no event
is next: `#{?flash.calendar.next,#{flash.calendar.next} · ,}`.
Flash reads your calendars for the plugin only while a surface or a monitor
reads one of these values, and macOS asks for Calendars access the first
time.

### Process values

The bundled `processes` plugin publishes three segments.
`flash.processes.top_cpu` and `flash.processes.top_mem` are
conky's `${top}` tables, one row per process, busiest first:

| Value | Rows ranked by | Value column |
| --- | --- | --- |
| `#{flash.processes.top_cpu}` | CPU, as a share of one core averaged over the last sample period | `12.5%` |
| `#{flash.processes.top_mem}` | Resident memory | `1.2 GiB` |

Each row is a name column 15 cells wide (longer names end in `…`) and a
right-aligned value; ties rank by name, then pid, so equal figures never
shuffle rows. The value is a multi-line table, so it reads best in a desktop
widget or a text popup; the bar joins its lines. `[plugins.processes]
top_count` sets the rows of each table, an integer from 1 to 20 (default 5);
any other value is a configuration error.

`flash.processes.focused_app_details` is a compact summary of the
focused app, with bold section headings and the popup's own colours:

- **Identity:** the app name, version and build when available, bundle ID
  and main process ID.
- **Resources:** CPU (100% is one core), resident memory and its share of
  physical RAM, process/thread/socket counts, the main process's running
  time, and cumulative disk reads and writes.
- **Busiest helpers:** up to five descendants, with their process names,
  PIDs, CPU and resident memory. They rank by CPU, then memory, then PID.
- **Application:** bundle and executable paths when available.

Browser and Electron work lives mostly in helpers, so resource totals sum the
app and its currently reachable descendants. Running time belongs to the main
process alone. Disk figures are totals over each current process's lifetime,
not rates; exited helpers are no longer included. The helper rows reuse the
same sample and do not start another collector.

The name is the one macOS shows for the app, the version and build come from
the bundle's `Info.plist`, and the paths are the main process's executable and
the bundle that wraps it, as the kernel names them, with symbolic links
resolved. They are read once per process identity, start time included, so a
reused PID cannot inherit old metadata. Names and paths are literal text,
never status-format instructions or terminal controls.

While figures are being read, or when they cannot be, the value shows the
app's bundle and PID over a state line, never another app's figures. For
interactive process browsing, filtering and graphs, put a maintained TUI
such as [btop](https://github.com/aristocratos/btop) in a
[terminal popup](popups.md); this summary stays focused on the current app.

Sampling is scoped to what reads a value. Flash reads the process table for
the plugin, which is sandboxed and reads no process itself, and only while the
enabled bar's template, a text popup that is open, a visible widget or an
enabled monitor shows one of these values: the tables every 2 seconds, the
focused app every 10 seconds and 300 ms after a focus change.

A value that stops being shown keeps its last figures until it is shown again
and the plugin has read fresh ones, and with none of them shown the plugin
samples nothing; it runs no process at all until one is read, `@processes` is
queried or `process kill` runs. With `processes` omitted from
`[plugins] enabled` the three values are empty and `flash resident doctor`
says so.

Flash has no implicit tmux session, window, pane, client, or pane-history
inventory. Their missing values expand to empty strings, loops over absent
collections produce no text, and name/pane searches return `0`. The pure
`StatusFormatContext` accepts explicit record collections and pane lines to
exercise those language operations. Context absence is distinct from a rejected
format operator. There is no tmux option database: user options (`@name`) are
unset, and the language operations that read options only see ones supplied
explicitly to `StatusFormatContext`, as the conformance corpus does.

## Jobs, sources, and Flash styles

Native `#()` invokes `/bin/sh -c` asynchronously using Flash's environment.
The original command identifies its cached output; changing its expanded
command restarts the job while the previous output remains available. The
latest complete line is published while running, and a final partial line is
accepted on exit. Output is re-expanded as a format with nested jobs and extra
time expansion disabled. Output updates are coalesced to at most once per
second.

A new job with no output can show tmux's not-ready text. Repeated executions
follow Flash's status refresh cadence. Unchanged jobs survive
template/configuration reloads. When a job leaves the evaluated template, its
process and cached output are removed. Reappearing jobs start afresh; changed
expanded commands keep their last output until replacement output arrives.
Completion tokens prevent retired jobs from changing replacement records.

For explicit argv, an independent cadence, environment, working directory, or
rotating lines, declare a source:

```toml
[statusbar]
template = "#[align=right]#{flash.source.news}"

[statusbar.sources.news]
command = ["./news.sh"]
interval = 300
cycle_interval = 60
```

A source declared without a `command` is pushed instead: `flash status set
--name=<source> --value=<text>` sets it from a script or hook, and it runs
nothing ([pushed status values](commands.md#pushed-status-values));
`flash status refresh --name=<source>` runs a source's command now. Only
evaluated source references start jobs.

A source interval of zero runs once; `cycle_interval` rotates the latest
successful nonempty lines independently and marks their typed runs as `#[cyc]`
content for the carousel push. Failed/empty named source output keeps the last
good value. Named sources use the configured timeout; native shell jobs and
PTYs do not inherit that timeout.

Only the executable and explicit working directory resolve against the
defining configuration file; remaining arguments stay opaque. Home/environment
expansion happens at execution. Use `working_directory = "."` (a popup's
`cwd = "."`) for arguments relative to the configuration directory. Inactive
sources retain last-good output without running or rotating; only evaluated
sources and cycles contribute timer deadlines.

`history = N` (2–512) keeps the last N numeric outputs as
`#{flash.history.<name>}`, space-separated and oldest first; a run whose
output is not a number leaves it unchanged, the ring survives while the source
is inactive, and it cannot combine with `cycle_interval`. Reading the history
runs the source like reading its value. `output` reads a script written for
another bar as it is, so a SwiftBar, xbar, i3blocks or waybar script needs no
rewrite:

| `output` | Reads | Keeps |
| --- | --- | --- |
| `"text"` (default) | Any output | All of it; its nonempty lines when the source cycles |
| `"xbar"` | SwiftBar, xbar and BitBar plugins | The header lines before `---`, each without its `\| key=value` parameters; several header lines cycle with `cycle_interval`, as xbar cycles them |
| `"i3blocks"` | i3blocks blocks | The first line, `full_text`; `short_text` and `color` are dropped |
| `"waybar"` | waybar custom modules with `return-type = json` | The `text` of the last JSON line, without Pango markup |

Only the text survives: the dropdown menu, colours, `href` and `bash` actions
of these formats have no Flash equivalent, so style the value in the template
and bind a click with [`[statusbar.click]`](statusbar.md#turn-a-label-into-an-action).

```toml
[statusbar.sources.cpu]
command = ["~/Library/Application Support/SwiftBar/cpu.10s.sh"]
interval = 10
output = "xbar"
```

The bar and desktop widgets share one set of sources and jobs: a source or job
several surfaces show runs once, a job at the fastest of their intervals. Changed/removed jobs
are invalidated before their processes are stopped in one bounded batch.

The additional style tokens are `label/nolabel`, `pill/nopill`,
`shrink/noshrink`, `cyc/nocyc` (the host writes `cyc=<key>` on a carousel it
rotates, naming the one a scroll steps, and `cycback` on a line stepped back
to), `breathing/nobreathing`, `link=URL/nolink`, `popup=name/nopopup` or
`popup=inline:<percent-encoded-rich-text>`, and the numeric drawings
`meter=W[/MAX]/nometer` and `spark[=MIN/MAX]/nospark` described under
[Flash extensions](#flash-extensions).

A `link=URL` opens only `http`, `https` and `mailto` URLs, plus the schemes
listed in [`[statusbar] link_schemes`](config:statusbar): the URL is text a
plugin, a source or a program wrote, so a `file:` or custom-scheme link is
refused, noted in the log by its scheme alone and listed by
`flash resident doctor`
([status bar](statusbar.md#turn-a-label-into-an-action)). Native
`range=user|name` selects a [`[statusbar.click]`](config:statusbar.click)
action.

The status renderer reserves explicit mode-pill space and notch clearance,
resolves overflow (see [Overflow and `#[shrink]`](#overflow-and-shrink)), then
draws the native cell layout. The feed marks only its title `#[shrink]`, so it
folds with an ellipsis while the domain and outbound arrow stay visible.
`#[align=centre]` and `#[align=notch]` are the notch: one housing at the
middle of the bar.

The side lanes stop `[statusbar] notch_margin` short of it, and the label sits
in a gutter inside it. That reservation is drawn as a recessed notch — the bar
fill sunk slightly — tracing the hardware outline: widest flush with the top
edge, flaring inward through the top corners rather than meeting the bezel
square, straight down the sides, and rounded at the two bottom corners.

It is the real housing's width (a connected notched display's, else the
16-inch MacBook Pro's 185 pt) and does not grow or move for a longer label or
a wider side. macOS publishes the notch rect but neither radius, so both are
constants.

A screen with a physical notch hides the centred lane and draws no recess,
since the hardware already supplies the gap. A bar too narrow to hold both
lanes and the notch reservation drops the reservation instead of erasing a
lane. A widget line still lays `#[align=centre]` out with tmux's rule, in the
gap of that line.

A lane re-budget
that only contracts or clamps a carousel row keeps the row in place; the
carousel pushes vertically only for a different article. These host surfaces
do not alter format evaluation.

Bare `#{flash.mode}` references retain their identity through template and
conditional expansion. The renderer resolves their text from the current mode in
the same paint as the pill's foreground, gradient and border. A queued status
update cannot restore an earlier mode label. Mode labels and pills change
immediately and never inherit a metric's crossfade or carousel animation.
Literal text and explicitly transformed format values keep their authored
meaning.

The bar itself is a vertical gradient over the `fill` colour with a hairline
along its bottom edge; default-background cells are transparent so both show
through. Mode pills are lit from the top. A hovered `#[link]` or `#[popup]`
run gets a faint rounded wash that appears, moves, and disappears immediately.

It fits the visible text inside the narrowest interactive span, excluding
outer separator spaces while preserving the span's click and popup targets. A
whole-row popup does not wash the row while the pointer sits on one of its
links, and a span wide enough to cover most of a lane is dimmed further.
Status updates refresh the wash under a stationary pointer using the new
layout.

Hints on the bar label its interactive regions: every `#[link]` run and
`#[range]` click region, plus the visible text of a popup span that no link or
range covers. A hint acts at the centre of its region's visible text, the
bounds the wash hugs, so it does what a physical click there does: a popup
wrapping several links gets one hint per link and none on the space between
them.

Click and move hints (`f`, `mf`) label the same regions at the same points: a
click follows a link or range, while a move, like a click on popup-only text,
puts the pointer on the text and opens the popup it hovers.

`cf` labels those regions and right-clicks, which pins the popup the way a
physical right-click on the bar does. A metric or clock value changing in
place crossfades over 100 ms, short enough that a 1 Hz metric reads as a snap
rather than a smear.

A carousel article change is one vertical push over 450 ms: the old line moves
a full line height up and fades out while the next rises the same distance
from below and fades in, both on the standard ease-in-out curve. All of it
runs on the render server: no host timers, no per-frame CPU work.

Scrolling over a carousel steps it by hand: down for the next article, up for
the previous, wrapping at either end. Down and up are the system's, as in any
scroll view, so under natural scrolling the line moves with your fingers. One
swipe or one wheel notch is one step: the glide after a swipe is ignored, and
no step starts until the last push has played out, so a fast spin moves one
line.

The next article rises from below exactly as on the clock; one stepped back to
plays the same push mirrored, down from above. The line you land on keeps a
full cycle before the clock moves on, and an open popup over the carousel
stays where it is. Only the bar scrolls: a desktop widget takes no mouse
input.

Inline popup identities derive from their source origin and invocation, not the
current text or screen position. A changing source value refreshes an open
popup in place; separate expansions of the same format remain distinct anchors.
The bar, hit regions, and terminal document encoder consume the same typed runs.

## Native drawing

The status bar consumes the ordered typed format document through
`StatusFormatLayout`. Its cells determine painted positions and native
closed-range hit areas, including list focus/markers, fill colors, alignment
clipping, and notch overlays. Flash resolves overflow before native drawing
([Overflow and `#[shrink]`](#overflow-and-shrink)), so native clipping applies
only to what cannot give way further. The mode pill requires explicit
`#[pill]` metadata.

It keeps the original point-based padding and centred label, reserving the
longest configured label of the built-in modes, `VISUAL` and `V-LINE`
included; the transient TERMINAL label of a focused popup uses that same
width, so focusing a popup does not shift adjacent segments. Pill backgrounds
and interaction areas share the same geometry.

Each display uses the same pooled layer renderer. Non-ASCII cells have
independent origins, so font shaping cannot shift subsequent text or
interaction rectangles away from native columns. Notched displays suppress
the notch lane and clip other cells and hit areas around the notch margin.
Blink and breathing effects, carousel transitions, and in-place value
crossfades run on Core Animation without a redraw timer.

`monitor = "primary"` selects the display at desktop origin `(0, 0)`. Moving
keyboard focus to another display does not move the bar or reserve status-bar
space there. `monitor = "all"` draws a bar on every display. Use
`#[align=centre]` or `#[align=notch]` for the notch, at the physical centre of
the screen.

tmux spells that lane `#[align=absolute-centre]`. On a display with no camera,
the lane reserves the 16-inch housing and draws it as a recess. The housing
stays at the middle of the bar: a wider side does not shift it, and a longer
label is cut instead of widening it.

## Flash extensions

Flash adds meters, sparklines, and overflow control to the tmux language. Like
`pill` or `popup=`, they are Flash-only style tokens, which tmux rejects as a
malformed marker. Every other format evaluates as in tmux, which the pinned corpus
verifies: `#{E:@name,a}` reads one option literally named `@name,a`.

`#[label]` sets the foreground to the status-bar name colour (`#EBCB8B`, also
`#[fg=label]`). `#[nolabel]` restores the current default foreground and leaves
every other attribute alone. `#[default]` clears it with the rest of the
appearance. A template can colour a name and leave the following value in the
bar's ordinary foreground: `#[label]Cld#[default] #{flash.claude.quota}`,
`#[label]aggr#[default] #{flash.feed.label}`,
`#[label]CPU#[default] #{p-3:flash.sysinfo.cpu_label}`. The source or plugin prints
the value. The template owns the name, the colour, the width, the link, and the hover.

### Meters and sparklines

`#[meter=W]` … `#[nometer]` replaces the enclosed text with a bar of exactly
`W` cells (1–200) drawn with eighth blocks `▏▎▍▌▋▊▉█`: the first number of the
text over `0…100`, or over `0…MAX` with `#[meter=W/MAX]` (`MAX` > 0, decimals
allowed). The value clamps to the range and rounds to the nearest eighth; the
unfilled cells are spaces, so the marker's `bg=` paints the track.

`#[spark]` … `#[nospark]` replaces every number of the enclosed text with one
of `▁▂▃▄▅▆▇█`: `floor(value / largest × 7)` by default, where `largest` is the
greatest value or 0 (an all-zero series is flat, as the Rust SDK's
`sparkline_scaled`), and over a fixed `MIN…MAX` (`MIN` < `MAX`) with
`#[spark=MIN/MAX]`, clamped.

```text
CPU #[meter=20 fg=#A3BE8C bg=#3B4252]#{flash.sysinfo.cpu_percent}#[nometer default] #[spark=0/100]#{flash.sysinfo.cpu_history}#[nospark]
```

These are style tokens: they follow the marker rules above and combine with
other tokens in one marker, and a malformed one (`meter=0`, `meter=201`,
`meter=4/0`, `spark=5`, `spark=9/1`) rejects the whole marker. Only `nometer`
ends a meter and only `nospark` a sparkline; `default` leaves them open, and a
new `meter=` or `spark` token starts a new drawing.

The drawing happens once the expanded text is parsed into runs: the enclosed
runs are merged line by line, so a number split across values or styles reads
as one, and the result takes the first run's style. Text without a number is
kept unchanged, and a drawing never crosses a line break.

Numbers are ASCII decimals; a `-` is a sign unless it follows a digit or a
point. The typed runs carry the drawn text, so serialization emits no
`meter`/`spark` tokens and hit testing, layout and the terminal document
encoder see ordinary one-cell block characters. The system monospaced font
draws every block glyph at one cell.

### Overflow and `#[shrink]`

Each segment's width comes from the screen. `#[align=centre]` and
`#[align=notch]` are the notch: the camera housing — the connected housing,
otherwise the 16-inch housing (185 pt) — centred on the bar. A longer label
does not widen it, and a wider side does not move it. The left and right
segments then split the remaining width equally, so the two gaps beside the
notch match.

Padding sits inside those widths: the bar's edge inset at the outer edges,
`notch_margin` on each side of the notch, and a two-column gutter inside the
notch around the label. A physical notch hides that lane and the side segments
stop the same margin short of the housing.

Text wider than its segment is cut to fit. The left and the centre lose the
end and finish with `…`. The right loses the start and begins with `…`.
`#[shrink]` … `#[noshrink]` moves that cut onto the last shrink span in the
segment, which ends with `…`, so the text after the span stays:

```text
#[align=centre]#[shrink]#{flash.focused_app_name}#[noshrink]
```

Only once that span is down to the ellipsis does the segment fall back to its
own edge. Mode pills and native list content are never cut. A cut replaces the
tail (or, on the right, the head) of the full text, so a re-budget never
animates as a value change.

This is an extension rather than a tmux list: a notch `#[list=on]`
is trimmed against the full width and drawn over the side lanes, keeps the part
around its focus rather than the head, and allows one list per line, so it
cannot express "fit this label between the lanes".

## Time

Time is read on its own boundaries, never polled on an interval. Each
evaluation reports the finest unit it showed: seconds when a strftime seconds
conversion (`%S`, `%T`, `%s`, `%X`, `%r`, `%c`, `%+`) or the analog clock in
`#{flash.calendar}` was expanded; days when only date conversions were;
minutes for anything else, including `#{flash.date}` and `t:` times.

A literal `%%` is not time, and neither is a plugin's segment, the
`#{flash.calendar.next…}` countdown included: its plugin publishes it at the
instants it changes. The controller wakes at the next boundary of the finest
unit any visible surface shows; a day ends at local midnight or at a
daylight-saving transition inside it.

A text popup contributes its clock only while its hover preview is visible;
pinned and standalone pagers keep their snapshot until explicit refresh.
Setting the clock, a time-zone change, a new calendar day and a wake re-plan
that boundary at once. `[statusbar] interval` and a widget's `interval` govern
only `#()` jobs and named sources.

## Implementation and validation

`StatusFormatProgram` owns the shared byte lexer, nested AST, diagnostics,
source spans, dependencies, and evaluator. `StatusFormatDocument` interprets the
expanded style stream once and retains marker-only transitions.
`StatusFormatLayout` computes native cells and ranges. Production drawing uses
these typed results directly; raw string parsing is an input boundary.

A publish first captures every value, job value, and (for
time-dependent formats) the current second that the previous evaluation read
(`FlashStatusBarTemplateEngine.EvaluationInputs`); an identical capture skips
the evaluation entirely, so a 1 Hz plugin sample that changes nothing the bar
references costs one dictionary comparison. Each text popup is memoized the
same way on its own dependency set, so a changed CPU sample re-evaluates the bar
and the CPU popup, not every popup. Time- and job-dependent popups are never
memoized.

The compiler cache is bounded to 256 entries/1 MiB of source text, and the
POSIX regex cache to 128 entries/256 KiB of patterns. Evaluation limits
recursion to 100 levels and retains tmux's width/repeat bounds. Repeated
output is capped at 16 MiB per operation. Job output buffers retain at most 1
MiB; each read callback drains at most 256 KiB before yielding its utility
queue.

Reload and quit terminate owned process groups with one bounded batch deadline
and reap their leaders; every wait there ends on the kernel's exit events for
each group's members (`ProcessExit`), so the grace period ends as soon as the
groups leave and nothing sleeps between checks. A completed command's residual
group children are terminated before its leader is reaped, while the leader
still holds the group id.

Unicode is pinned to **utf8proc 2.12.0 / Unicode 18.0**, with tmux 3.8's width
overrides. Flash's data is modified into 482 compact non-unit width intervals,
uses tmux's one-cell private-use rule, and applies the 162 tmux overrides first.
This removes macOS-version-dependent `wcwidth` results. The source-data licenses
are retained in [utf8proc-LICENSE](https://github.com/aymericbeaumet/flash/blob/main/Resources/utf8proc-LICENSE) and
[tmux-LICENSE](https://github.com/aymericbeaumet/flash/blob/main/Resources/tmux-LICENSE), and accompany app builds.

The test-only oracle bootstrap pins tmux 3.8 and statically links utf8proc
2.12.0. Each oracle uses a disposable named socket with an empty tmux config;
it does not inspect a user's live server or panes:

```sh
mise run test:status-format   # builds the pinned oracle into build/tmux-oracle first
FLASH_REQUIRE_TMUX_ORACLE=1 mise run test -- \
  --filter 'FormatConformanceTests|FormatCommandJobTests|StatusFormatLayoutTests|NativeStatusBarSurfaceTests'
```

`Tests/StatusFormatFixtures/tmux-3.8.json` stores portable native expansion
results. `mise run test:status-format -- --record` updates that corpus
against the pinned binary. The drawing suite independently compares final text,
cell positions, colors, and attributes against an isolated attached tmux client.
CI requires the exact stamped oracle build; production never invokes tmux.
