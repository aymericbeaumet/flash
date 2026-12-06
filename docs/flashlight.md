# Flashlight

Flashlight (`:flashlight`) is Flash's fast, typo-tolerant command bar and
launcher. From one shortcut you can jump to apps (with native macOS icons),
browser tabs, tmux windows, open windows, bookmarks, history, contacts, notes,
reminders, shortcuts, files (`@files` / `!f`), emojis (`@emojis`), clipboard
history (`!clip`), snippets (`@snippets`), system actions (`@system`), running
processes (`!pkill` / `!kill`), menu bar items (`@menus`, bound to `<leader>m`
in NORMAL), inline math/currency answers, and direct **`!claude`, `!chatgpt`,
and `!cgpt`** desktop-app prompting.

## Quick start

Add a launcher shortcut (and optional pre-filtered shortcuts) to
`~/.config/flash/flash.toml`:

```toml
[mode.all.mappings]
"cmd+ctrl+alt+space" = ["flash", "mode", "flashlight"]
"cmd+ctrl+v" = ["flash", "mode", "flashlight", "--query=!clip", "--restore-mode"]
"cmd+ctrl+space" = ["flash", "mode", "flashlight", "--query=@emojis", "--restore-mode"]
"cmd+ctrl+m" = ["flash", "mode", "flashlight", "--query=@menus", "--restore-mode"]
```

Start typing to filter instantly, press `Cmd+1`–`Cmd+9` to jump straight to a
numbered row, press `Return` to open or run the match, or `Escape` to close.
Prefix with a [resource type](#narrow-to-a-resource-type) (`@`) or
[bang](#bangs) (`!`) to focus one category:

```text
:flashlight !claude summarize this architecture
:flashlight !chatgpt explain this stack trace
:flashlight !pkill node
:flashlight @menus export pdf
:flashlight @notes inbox
:flashlight @contacts ada
:flashlight @emojis fire
:flashlight @system
:flashlight @processes safari
:flashlight @windows invoice
```

## `!claude` and `!chatgpt` desktop prompting

Flashlight routes **`!claude`** (Claude Desktop,
`com.anthropic.claudefordesktop`) and **`!chatgpt`** / **`!cgpt`** (ChatGPT
Desktop, `com.openai.codex` / `com.openai.chat`) through its native
[bang](#bangs) mechanism — including bang-anywhere placement (`explain this
!claude`) and purple token highlighting once locked. Type `!claude`,
`!chatgpt`, or `!cgpt` followed by a space (or complete from `!cl` / `!ch` / `!cg`), write or
dictate your prompt, and choose how to deliver it:

| Key | Mode | What it does |
| --- | --- | --- |
| `Return` | **Send** | Activates (or launches) the desktop app, opens a new conversation, pastes your prompt cleanly (borrowing and restoring the clipboard), submits it, and leaves you in INSERT inside the conversation |
| `Shift-Return` | **Draft** | Opens a new conversation and pastes the prompt into the composer **without** submitting so you can attach files or edit first |
| `Option-Return` | **Web** | Opens `https://claude.ai/new?q=…` or `https://chatgpt.com/?q=…` in your browser with the prompt pre-filled |

If the desktop app is not installed on your Mac, `Return` falls back
automatically to the provider's web chat URL with your prompt pre-filled.
Delivery runs cleanly through the bundled AI plugins (`claude`, `codex`,
`antigravity`, and `grok`) using Flash's non-blocking prompt composer, with no
blocking sleeps and no AppleScript System Events.

### Seamless voice-to-AI workflow

Because [native dictation](dictation.md) inserts transcripts straight into an
open Flashlight prompt with zero clipboard round-trip, you can speak a new
Claude or ChatGPT question from anywhere on macOS without touching the mouse:

1. Press **⌘Space** (your `mode flashlight` shortcut).
2. Type `!claude` (or `!chatgpt` / `!cgpt`) and a space.
3. Press **⌥Space** (`dictate toggle`) and speak your prompt.
4. Press **⌥Space** again — Parakeet Ultra + optional Ollama cleanup writes the
   clean text directly into the Flashlight bar.
5. Press **Return** to send (or **Shift-Return** to draft, or **Option-Return**
   for web chat).

All other browser AI bangs (`!mistral <query>`, `!perplexity <query>`, and the
rest of `webai`) work the exact same way through [bangs](#bangs).

`@windows` lists every window the [window switcher](windows.md#switch-to-any-window)
knows, searched by title and by app name, most recently focused first and the
window you are in last; picking one brings it forward as `window switch`
does, unminimizing it and unhiding its app. Minimized windows, hidden apps'
windows and windows on other Spaces are there with the same badges. Rows come
from memory: a query asks no app anything. Map it like any flashlight scope:

```toml
[mode.all.mappings]
"cmd+ctrl+[" = ["flash", "mode", "normal"]  # turns Flash's modes on; once per config
"cmd+ctrl+i" = ["flash", "mode", "insert"]

[mode.normal.mappings]
"<leader>w" = ["flash", "mode", "flashlight", "--query=@windows"]
```

`@system` lists the `system` plugin's actions (`screen lock`, `system sleep`,
`system restart`, …) and `@processes` — also reachable directly via
**`!pkill`** or **`!kill`** — provides smart completions across running GUI
apps (leading the empty list, with native app icons, bundle-ID and binary
aliases, CPU% and IEC memory), grouped multi-process names
(`node (all 6 processes)`), and individual processes (matching by executable
name, PID, or parent app name for helpers), from the `processes` plugin.

Both join bare flashlight's initial snapshot on open and can be narrowed with
`@system`, `@processes`, `!pkill`, or `!kill`; each plugin starts on its first
pull. Picking a restart, shut down, log out or empty-Trash row, or a process
row, always asks first in the centred alert before signalling (`y` confirms,
any other key cancels):

| Key on a `!pkill` / `@processes` row | Action |
| --- | --- |
| `Return` | Send **`SIGTERM`** (graceful quit) to the process or all matching processes in a group |
| `Shift-Return` | Send **`SIGKILL`** (`-9`) to force-kill a frozen app, process, or group |
| `Option-Return` | Send **`SIGTERM`** to the process and all of its descendant child processes |

Every target verifies `(pid, start_abstime)` immediately before signalling,
never lists or signals `pid <= 1` or Flash itself, reads no `argv` or
environment, and reports the result (or failure reason) in the centred alert.

`@menus` lists the menu-bar commands of the app you are in, each under the
menus that lead to it (`File › Export › PDF…`), from the `menus` plugin: the
enabled items that open no submenu, the Apple menu aside. Picking one presses
that menu item through Accessibility, without opening a menu, and brings its
app forward.

`@menus` stays intentionally behind its explicit `@menus` scope — and NORMAL's
`<leader>m` shortcut — so bare Flashlight opens instantly without ever paying
a ~10–150 ms menu-bar AX walk tax. When you enter `@menus`, the menus are read
once per scope and Flash filters the rows as you type; typing `@menus` again
reads them afresh.

Some apps settle which items are enabled only once their menus have been read
(Firefox, for a few of its items after some minutes away), so a first read can
list those as they were; the next one is right.

`@contacts` searches the macOS address book even when Contacts is closed. Use
a first or last name, nickname, email address, phone number, company,
department or job title. Phone searches accept digits with or without
formatting, and matching cards with the same name appear separately.

Press Return to select the card in the main Contacts window. `@notes` and
`@reminders` list your notes and open reminders while their apps run. Once
macOS access is granted for one of these three, its rows also join bare
flashlight results automatically — bare flashlight never shows a macOS
permission prompt on its own.

Each plugin keeps its last list in memory. It reads the list again when its
app launches, when you leave it, and when the flashlight opens if the app is
focused or the list is a minute old. Use `notes refresh`, `reminders refresh`
or `contacts refresh` to reload a list immediately.

A query that arrives while a list is being read waits for it up to 0.2 s, then
shows the previous list (0.7 s when there is none yet). The first `@notes`,
`@reminders` or `@contacts` after launch (or the first bare flashlight open
once access is already granted) starts that plugin and reads its list.

Notes is read by script and can take longer than a query waits. Its rows show
when the read ends, without typing anything. The first explicit `@notes`,
`@reminders` or `@contacts` search (or `refresh`) asks macOS for access
(Automation of Notes, Reminders, Contacts) and lists nothing while that prompt
is up; the rows show once you have answered, if the scope is still on screen.

A list read again while its rows are on screen replaces them where you are:
what you typed and the selected position stay. A refusal leaves it empty. A
row that cannot be shown says so in the centred alert.

Browser bookmarks and history are queried lazily on demand when you narrow with
`@bookmarks` or `@history` (or a browser bang: `!fh`, `!fb`, `!ch`, `!cb`).
The bundled `firefox` and `chromium` plugins snapshot Firefox `places.sqlite`
and Chrome `History` into their private owner-only caches (and read Chrome
`Bookmarks`) only when queried and only when those stores changed — never at
startup or in the background; these sources stay reachable while no browser
runs.

```text
:flashlight @history rust
:flashlight @bookmarks docs
!fh rust      # Firefox history      (!fb bookmarks)
!ch docs      # Chrome history       (!cb bookmarks)
```

Files are found by name through Spotlight, joining bare flashlight once you
type a query or narrowed directly with `!f` or `@files`. The results are the first 200
files and folders with a word in their names starting with each typed word
(ignoring case and accents), in Spotlight's order; selecting one opens it. A
query that runs past `[flashlight] live_query_timeout_ms` lists the files
found so far.

```text
!f quarterly report
:flashlight @files invoice
```

Clipboard history joins bare flashlight and can be narrowed with `!clip` (or
`@clipboard`): pinned entries, then your copies newest first, then the named
registers, ranked by the query once you type one. `<cr>` pastes the entry into
the app the command line covered, `<shift-cr>` pastes its plain text,
`<alt-cr>` only puts it back on the clipboard, and `<cmd-p>` pins or unpins
it.

The rows are kept in memory and prepared once per copy, so typing never waits
on the history: every pinned entry and the newest 1000 others, each searched
by its first line and the start of what follows. See
[clipboard](clipboard.md#paste-from-the-flashlight).

```text
!clip            # the history, newest first
!clip ssh key    # entries mentioning it
```

## Open it

- `flash mode flashlight` from a terminal, or `flash mode flashlight
  --query=@emojis` to open it scoped to one resource type.
- A mapping to `["flash", "mode", "flashlight"]`, with `--query=<text>` to
  pre-fill it (a `@type`, a `!bang` or text) and `--restore-mode` to
  return to the mode it opened from, such as INSERT, once it closes.
- `:flashlight <query>` in the command line.

`:open <args>` is unrelated: it forwards verbatim to `/usr/bin/open` (URLs,
files, `-a App`) with no finder smarts.

## Narrow to a resource type

Add one `@<type>` word *anywhere* in the query to restrict the pool to that
resource type: `:flashlight @notes inbox` searches only notes, and bare
`:flashlight @notes` lists every note. A type is one lowercase word, and it
names what the rows are, whoever feeds them: `@tabs` lists Safari's,
Chrome's and Firefox's tabs together, `@history` every browser's history.
Only the first `@<type>` counts; any other word is search text. A type
nothing feeds lists nothing.

Every row is labelled with its type, the word `@` filters by: `[tabs]`,
`[terminals]`, `[apps]`. When several sources feed a type, the one a row
comes from (`firefox`, `chrome`, `pinned`) is dimmed after it.

A location a plugin lists shows its URL after its title, or its subtitle when
it has no URL: `Gmail · https://mail.google.com/` for a tab,
`flash · scratch:2 · zsh · ~/workspace/flash` for a tmux window. A location
with a web address is also found by its title words under that address's
top-level domain, so `gmail.com` finds the tab titled Gmail at
`mail.google.com`. Both follow from the row's fields, whichever plugin sent
it.

Typing an incomplete type such as `@ta` shows the types that match, each with
what feeds it (`[type] @tabs  chrome, firefox, safari`); `<tab>` or `<cr>`
inserts the selected one. Typing `!`
shows registered bang suggestions the same way, and adding a space locks the
bang for the rest of the query. A bang can be narrower than a type: `!fh`
reads Firefox's history alone, where `@history` reads every browser's.

| Type | Fed by | A row is |
| --- | --- | --- |
| `apps` | Flash | an installed or running app (with its app icon); selecting it opens or activates it |
| `windows` | Flash | a window of a running app (with its app icon); selecting it focuses that window |
| `claude`, `chatgpt` | Flash | a prompt delivered to the Claude or ChatGPT desktop app (`Return` send, `Shift-Return` draft, `Option-Return` web, with automatic web fallback) |
| `clipboard` | Flash | a clipboard history entry, pinned entry or named register; selecting it pastes it |
| `files` | Flash | a file found by name through Spotlight; selecting it opens it |
| `tabs` | chromium, firefox, safari plugins | an open browser tab, with its URL; selecting it switches to it |
| `history`, `bookmarks` | chromium, firefox plugins | a visited page or a bookmark, with its URL; selecting it opens it |
| `terminals` | tmux plugin | a tmux window; selecting it switches to it |
| `system` | system plugin | a system action (lock, sleep, restart…); selecting it runs it, after asking when nothing undoes it |
| `processes` | processes plugin | a running GUI app, grouped multi-process name, or process (`!pkill` / `!kill`); `Return` sends `SIGTERM`, `Shift-Return` sends `SIGKILL`, `Option-Return` kills the process tree, all after asking |
| `menus` | menus plugin | a menu item of the app that owns the menu bar; selecting it presses it |
| `notes`, `reminders`, `contacts` | notes, reminders, contacts plugins | a note, an open reminder or a contact card; selecting it shows it in its app |
| `emojis` | emojis plugin | an emoji, by its CLDR short name, shortcode, emotion/synonym keyword (`grateful`, `mind blown`, `idk`, `hooray`) or emoticon (`:)`, `<3`); scoped to `@emojis` so bare searches stay uncluttered; selecting it types it |
| `bangs` | searchproviders plugin | a `!token` search shortcut; selecting it completes the bang |
| `snippets`, `shortcuts` | snippets, shortcuts plugins | a text snippet to type (supports nested TOML/JSON folder tables flattened with `.` and dynamic UTC placeholders `{date}`, `{iso_date}`, `{time}`, `{datetime}`, `{timestamp}`, `{uuid}`; double braces `{{date}}` stay literal), or a Shortcuts app shortcut to run |
| `network` | sysinfo plugin | a network address of this Mac; selecting it copies it |

Plugins may feed these types and introduce their own; the rules every source
follows, and that Flash checks when a plugin loads, are in the
[plugin protocol](plugin-protocol.md#resource-types).

## Answers

Bare input also runs every pure query evaluator registered for the flashlight.
Evaluators return typed, additive answers rather than claiming inputs with
regular expressions. Flash gathers them for at most 50 ms, accepts up to 16
answers per evaluator, and places them in a fixed lane above fuzzy catalog
matches; `!bang` and `@type` input bypasses that lane.

The bundled `answers` plugin handles arithmetic (`1+1`), units (`2 km to m`),
currencies (`10 euros`, `10 euros + 10 euros`), color conversions (`#ff8800`,
`rgb(255, 136, 0)`), world clocks (`time in tokyo`), and inline developer tools:
`uuid`, `epoch`/`unix`/`timestamp` (or `ts <10-or-13-digit-int>` to ISO-8601
UTC), `b64`/`base64` encode, `b64d`/`unbase64` decode, and `urlenc`/`urldec`.

A currency amount is also converted to each code in
`[plugins.answers] target_currencies` (up to eight three-letter codes, `["USD"]`
by default). It loads cached rates before becoming ready and refreshes them over
the network only in the background. Selecting an answer with `<tab>` or `<cr>`
copies the exact result.

## Selecting a row

- **`Cmd+1` through `Cmd+9`:** jump straight to visible row 1–9 and execute it
  immediately without arrowing down.
- **App and file icons:** Every row that opens or targets a macOS app or file
  (apps, windows, tmux terminals, browser tabs, bookmarks, history, contacts,
  notes, reminders, shortcuts, menus, files, GUI processes in `!pkill`, and
  AI/web bangs) renders its native macOS icon from a bounded in-memory
  `FlashlightIconCache`; non-app rows (`@emojis`, `@snippets`, `@clipboard`,
  `@network`, `@system`, answers, and scope completions) stay cleanly icon-free.
- **Direct finishers:** Location rows are final destinations: `<tab>` or `<cr>`
  submits the selected row directly, the same as `<cmd-cr>`. So are rows that
  act when selected: an emoji or a snippet is typed into the app the flashlight
  covered, a network address is copied. One character is typed as a key event
  and leaves the clipboard alone; longer text is pasted, and the clipboard gets
  its previous content back. App switches and focused-window changes feed
  Flash's movement history with the current location when a source can identify
  it, so `ctrl-o` / `ctrl-i` can walk locations reached through ordinary
  desktop switching.

A row that names one thing to do or to show acts on `<cr>` as well: a
`@system` action, a `@menus` item, a process, a note, a reminder, a contact
card. Any other row is written onto the line first, under its type
(`@<type> <title>` followed by a space), and the next `<cr>` runs it; so is every row once
what you typed is its whole title. `<cmd-cr>` runs the selected row
whichever it is.

Plugin catalogs are push-based: each candidate plugin publishes its full
catalog to the host whenever it changes, and Flash serves the flashlight from
its own in-memory store, so reading it performs no I/O and no plugin round
trip. Both core sources and plugins share the same declarative descriptor,
item, and bang contract (including `default_pool`, `preserve_order`,
`matching`, `frecency`, `default_icon`, `order`, `icon`, `frecency_key`,
submit `variants`, and synchronous `immediateCandidates`), with no host-side
special cases between them.

Flashlight stays instant and O(K)-bounded by visible rows through layered AOT
and JIT work:

- **AOT warm caches:** after launch settles, Flash pre-warms common app/browser/terminal
  icons in `FlashlightIconCache` and builds a resident-persistent
  `BangCompletionIndex` off the main thread so `!` renders on keystroke 1 of
  every session without rebuilding.
- **Instant open:** authoritative in-memory sources (core and plugin alike) seed
  frame 1 immediately with zero duplicate pulls; slower sources settle once
  behind the 150 ms first-paint barrier and merge through a coalesced tick.
- **JIT speculative preloading:** as soon as you are 1 character away from
  completing a bound `!bang` or `@<type>` — or type a unique prefix (such as
  `!pkil` / `!pk` → `!pkill`, `!kil` → `!kill`, `!cli` → `!clip`, `!f` →
  `@files`, `@e` → `@emojis`, `@m` / `@men` → `@menus`) —
  `SpeculativePreloadResolver` starts warming the target source in the
  background. Confirming with `<space>` or `<tab>` consumes the prewarmed
  snapshot (or coalesces onto the in-flight fetch) one-shot with zero duplicate
  walks; permission-gated sources never prewarm until macOS access is already
  granted.
- **Constant-time typing & rendering:** pre-bucketed scope pools and O(1)
  pre-sorted empty views, zero-copy `[Int]` incremental narrowing with a fused
  Top-K min-heap, stale-while-revalidate for `per_query` scopes (`@files` /
  `!f`), and per-slot CoreText row diffing (moving selection re-typesets only
  the 2 changed rows).

## Pick from a list

`menu choose` is a picker for scripts, as `dmenu` and `rofi -dmenu` are on
Linux: the flashlight lists the lines it is given, in their order, filters
them as you type with the same scorer, and the command answers with the line
you pick.

In a terminal, `flash menu choose` reads the lines from standard input (or
`--file=<path>`), prints the pick and exits 0; Escape exits 1, so a script
stops there. Return with no matching line answers with what you typed. While
the list is up, `@`, `!` and `=` are plain text: only the given lines are
listed.

```sh
# Switch git branch.
git branch --format='%(refname:short)' | flash menu choose | xargs git switch

# Ask, and stop when cancelled.
choice=$(printf 'Wi-Fi\nBluetooth\nSound\n' | flash menu choose) || exit 1
open "x-apple.systempreferences:com.apple.$choice-Settings.extension"
```

From the command line or a mapping, `--file` names the list: `:menu choose
--file=~/projects.txt` opens it and shows the pick. A file holds up to 10,000
lines and 4 MB.

## Bangs

`!<bang> <query>` sends the query straight to a site. Alone, a bang opens the
site.

```text
!w rust ownership      # Wikipedia
!gh aymericbeaumet     # GitHub
!yt                    # YouTube's home page
!claude explain this   # a new Claude chat with the question filled in
```

Typing `!` lists the bangs; among equal matches, the ones DuckDuckGo users
pick most come first. A trigger has exactly one owner, tried in this order:

1. Flash's own `!f` and `!clip`, the file search and clipboard history above.
2. A bang a plugin declares by name: `firefox`'s `!fh` and `!fb`, `chromium`'s
   `!ch` and `!cb`, the granular AI plugins (`claude`, `codex`, `antigravity`,
   `grok`), and every web AI chat bang of `webai`.
3. [Your own bangs](#your-own-bangs-and-quicklinks), `[flashlight.bangs]`.
4. The search bangs of `searchproviders`, which answers every other trigger.

### Your own bangs and quicklinks

[`[flashlight.bangs]`](config:flashlight.bangs) adds bangs of your own to
the list: an issue tracker, an internal search, a page you open ten times a
day. A name is one lowercase word of letters and digits; the value is an
http or https URL with `{query}` where the query goes, or a table that also
describes it for the list.

```toml
[flashlight.bangs]
jira = "https://example.atlassian.net/browse/{query}"
docs = { url = "https://docs.example.com/search?q={query}", description = "Search the docs" }
home = "https://intranet.example.com"
```

`!jira ABC-1` opens `https://example.atlassian.net/browse/ABC-1`. The query is
percent-encoded into every `{query}`, as a URL needs: letters, digits and
`-._~` stay, a space becomes `%20`, `&`, `/`, `?` and `+` their `%XX` forms,
so nothing you type can reach the site as URL syntax. With no query the slot
is empty. A URL without `{query}` is a quicklink: `!home` opens it as written,
and so does `!home anything`.

The `!` list shows the description, or the URL when there is none, and a typed
`!jira` followed by a space underlines as known. Braces other than `{query}` are reported, as is
a name that Flash's own `!f` and `!clip` or a bundled plugin's bang already
owns — `flash config check` names the owner. A plugin's search bang has no
such claim: `gh = "https://github.com/{query}"` makes `!gh` open a repository
page instead of GitHub's search.

The granular AI plugins (`claude`, `codex`, `antigravity`, `grok`) own their
own desktop/CLI-first bangs (`!claude`, `!codex`, `!chatgpt`/`!cgpt`,
`!antigravity`/`!agy`, `!grok`), while the strictly sandboxed `webai` plugin
owns every other AI chat bang in DuckDuckGo's and Kagi's lists: Duck.ai as
`!ai`, `!aichat`, `!chat`, `!duckai`, `!ddg-ai` and `!ddg-chat`; `!copilot`,
`!felo`, `!ithy`, `!lechat` (`!mistral`), `!lumo` (`!protonlumo`),
`!perplexity` (`!pplx`, `!ppx`), `!phind`, `!t3`, `!v0`, `!youai`, and
Google's AI Mode as `!gai` (`!googleai`, `!гии`).

It adds `!gemini` and `!kagiassistant`. These open a chat with the query
filled in, then press Return 2.5 seconds later if the app the page opened in
still has focus. `!deepseek`, `!metaai`, `!huggingchat`, `!qwen`, `!kimi`,
`!poeai`, `!piai`, `!lmarena` and `!zai` open the provider's home page; their
URLs take no query. Kagi files OpenRouter's model search (`!opr`) with its
chatbots, but it opens no chat, so it stays a search bang.

`searchproviders` knows every DuckDuckGo bang and every bang in Kagi's
community list, about 14,500 triggers, and turns each into the site's own
search URL on your Mac.
The query never passes through DuckDuckGo's or Kagi's redirect; only a bang
whose site is DuckDuckGo itself, such as `!i` for its image search, opens
there.

- Kagi's list (MIT License) ships with Flash at a pinned commit;
  `mise run update:bangs` refreshes the snapshot.
- DuckDuckGo publishes its list without a licence that allows shipping it.
  The plugin downloads `https://duckduckgo.com/bang.js`, which carries no
  query, and keeps a copy in its data directory. It downloads when the
  flashlight opens and the copy is missing or a week old, and after a failure
  waits an hour before trying again. Until the first download, Kagi's list
  answers alone.
- When both lists define a trigger, DuckDuckGo's wins. Kagi's list fills the
  triggers DuckDuckGo lacks. Kagi bangs that run a Kagi search, which needs a
  Kagi account, are left out.
- A trigger another owner declares is neither listed nor served, so `!fb`
  stays Firefox bookmarks rather than Facebook.
- Triggers ignore case. A DuckDuckGo bang encodes the query the way
  DuckDuckGo's redirect does: letters, digits and `!()*._~` stay, and a space
  becomes `%20`. With no query it opens the bang's domain. A template without
  a query slot opens as written. Kagi bangs follow their own format flags
  (`+` for a space by default). Kagi's three pattern bangs, such as
  `!rsr <subreddit> <query>`, fill each part of the query into its own place
  in the URL.

`@bangs` lists up to 10,000 bangs, the plugin catalog limit,
ranked by DuckDuckGo's usage. Every bang resolves whether it is listed or not.
A rare trigger outside the list still opens its site, but the flashlight
underlines it as unknown while you type it.

## Ranking

Results rank by what the query says about each row's own name first, and by
where the row comes from second:

1. A registered `!bang` the user typed.
2. Match tier against the row's name (title and aliases): exact, then a prefix
   of the name, then a word start inside it or every query word starting one of
   its words in any order (`flash github` finds `GitHub - aymericbeaumet/flash`),
   then a substring, then rows the query only touches through secondary text
   (URL, subtitle, source) or the typo-tolerant fuzzy matcher. Naming a source
   (`tmux` for the tmux windows) counts as an exact hit on its rows. The tier is
   strict: typing a tab's title lands on that tab above every app the query
   matches partially, and `mes` still puts Messages.app above a tab that merely
   contains "mes".
3. Locations band (apps, open tabs, tmux windows) ahead of all other sources
   within the same match tier and on an empty query.
4. Source precedence inside one tier and band: the manifest `sources[].priority`
   (bundled: tmux windows `important`, apps and browser tabs `high`), a bonus
   for rows backed by a running process, and [`[flashlight.precedence]`](config:flashlight.precedence)
   overrides, which weigh resource types (`terminals = 200`). With no query this is the whole order: tmux windows, then running
   apps and open tabs, then installed apps, then other plugin locations, then
   other sources.
5. Match score (how tightly the query fits the field) plus frecency, the
   recency-weighted count of past opens.
6. The source's own order, where it has one: clipboard history lists newest
   first, which is also the whole order of an empty `!clip`.

`app open --name=<text>` resolves app names precisely first, then ranks every
plugin location the same way and opens the first row.

Bare arithmetic, unit conversions, currency conversions, color conversions, and world clocks are answered inline by the bundled `answers` plugin. Use `:plugins` to inspect bundled integrations and their status, or `:about` to open the About Flash window.

The bundled tmux source automatically merges every attached local server.
Remote tmux sessions launched through SSH or Mosh join only for hosts listed
in `[plugins.tmux] ssh_hosts` (destinations as typed, without `user@`). Remote
inventory uses the plugin's own short noninteractive SSH calls, which can
prompt an SSH agent or hardware key and appear in the remote auth log, so
without that setting the plugin never inspects SSH/Mosh processes or runs
`ssh`.

For a listed host it discovers terminal apps, PTYs, transports, tmux paths,
and windows from the live process graph—no terminal-specific configuration is
required. Catalogs refresh in the background, keep their last good remote
snapshot through brief disconnects, then expire it after two minutes without a
successful refresh. The interactive Mosh transport remains independent of
those inventory calls. Otherwise-identical windows are labelled by host.

The tmux source registers no keyboard mappings: terminal-native shortcuts can
send the user's normal tmux prefix bindings with zero Flash round trips. Flash
still resolves any discovered local or remote window from the finder. Tmux
hint discovery recognizes quoted absolute paths (including spaces and
Unicode), slash-separated relative paths, URLs, and ordinary filenames while
excluding dotted source identifiers such as `JumpTarget.isTextInput`.

Committing a terminal link with `f` sends Shift-click; `F` sends Command-Shift
so the terminal can open it in a new context. Flash does not open the value
itself. Pane, window and link hints preserve the requested click modifiers. A
click on any of them keeps the mode: press `i` after a pane click to type into
the terminal.

See [normal mode](normal-mode.md) for shortcuts and mode behavior, and
[plugin configuration](plugin-cookbook.md) for extending the catalog.
