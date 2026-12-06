# Hints and mouse actions

Flash consolidates keyboard targeting into **three clean primitives**:

1. **`f` (`mouse target`)** — labels clickable controls in the focused app from
   Accessibility, terminal adapters, and (when an app exposes only window
   chrome or an opaque canvas) an optional 100%-local Apple Vision OCR fallback
   on the Apple Neural Engine. Press `/` while labels are up to pivot instantly
   into fuzzy text search with zero re-walk, or `Shift-Tab` to cycle scope
   (`app → screen → system`).
2. **`s` (`mouse text`)** — jumps straight to any visible text: type 1–2
   characters (a bigram) for an instant jump, or press `Space` on an empty
   query to label word starts directly.
3. **`F` (`mouse grid`)** — keyboard-shaped grid or bisect box for any raw
   screen coordinate ([mouse grid](mouse-grid.md)).

The pointer hides while labels are up and returns when it moves. In NORMAL the
defaults are `f`, `s`, and `F`. Terminal content comes from both the bundled
`tmux`, `wezterm`, and `kitty` plugins (tmux panes, copy-mode/zoom/popup-safe
geometry, wrapped URLs, file paths, status-bar tabs, and direct WezTerm and
Kitty adapters when tmux is inactive) and native Accessibility link extraction
for non-tmux Terminal.app, Ghostty, and iTerm2.

## Quick start

Add a global shortcut to `~/.config/flash/flash.toml` (works even without
NORMAL mode enabled), save the file, and press it in any app:

```toml
[hints]
ocr_fallback = true # optional: local Apple Vision OCR on opaque canvases (macOS 14+)

[mode.all.mappings]
"cmd+shift+space" = ["flash", "mouse", "target"]
"cmd+shift+m" = ["flash", "mouse", "target", "--scope=system"]
"cmd+shift+s" = ["flash", "mouse", "text"]
```

Type a label to click, press `/` while labels are up to filter by visible text,
press `Shift-Tab` to cycle `app → screen → system` (Dock, menu bar, and
notifications), `Tab` to switch to the [mouse grid](mouse-grid.md), or
`Escape` to cancel. In NORMAL mode, `f`, `s`, and `F` are already bound for
you.

## Choose an action

A mouse action is one prefix and one finisher. `c` is the right-click (the
context menu). It is the operator Vim and Vimium leave free. `r` reloads
and `s` is the text finisher, so neither is that prefix.

| | Target `f` | Grid `F` | Text `s` |
| --- | --- | --- | --- |
| Primary | `f` | `F` | `s` |
| Move `m` | `mf` | `mF` | `ms` |
| Double `d` | `df` | `dF` | `ds` |
| Right-click `c` | `cf` | `cF` | `cs` |

| Goal | CLI |
| --- | --- |
| Primary click | `flash mouse target` |
| Secondary click | `flash mouse target --secondary` |
| Double click | `flash mouse target --double` |
| Move the pointer (with hover-then-rehint) | `flash mouse target --move` |
| Jump to text (1–2 chars, or `Space` for word starts) | `flash mouse text` |
| Find by visible text or role | `flash mouse target --search` (matches labels, URLs, and AX roles like `button` or `checkbox`) |
| Window-scoped grid | `flash mouse grid --window` |
| Absolute pointer warp | `flash mouse move --x=640 --y=360` |
| Force local Apple Vision OCR hints (macOS 14+) | `flash mouse target --ocr` |
| Keep choosing targets (`alt+f`) | `flash mouse target --multi` |
| Label Dock, menu bar and notifications | `flash mouse target --scope=system` |
| Drag between targets | `flash mouse target --drag` |
| Select between points | `flash mouse target --select` |
| Pick a display by its number | `flash mouse screens` (NORMAL `gm`) |
| Step one text line or character | `flash mouse step --direction=down` |

While `f` labels are up:

- **`/`** pivots instantly into **live fuzzy search** over the already-discovered
  targets (zero AX re-walk), showing a compact search HUD (`query · N/M`).
  Type text to narrow matches, use `Tab` / `Shift-Tab` or arrows to step,
  press `Return` to click the highlighted match, or hold `Cmd+<label>` for a
  hybrid instant label pick. `Backspace` on an empty query returns straight to
  the full label set.
- **`Tab`** restarts the same click on the grid.
- **`Shift-Tab`** cycles scope: `app → screen → system → app`.
- **`Backspace`** with nothing typed returns to the surface before.

## Hover-then-rehint (`mf`)

Modern web and Electron apps (Slack message actions, GitHub PR buttons, Linear
row toolbars) hide action buttons until the pointer hovers over a row. After
`mf` (`mouse target --move`) moves the pointer onto a target, Flash arms a
short 300 ms observation window (`HoverRehintTracker`) watching for a
structural Accessibility mutation in the hovered region.

When new interactive controls appear near the hovered row, Flash automatically
overlays clickable hints over only those newly revealed buttons — press a
label to click one, or press any other key (or move the pointer) to cancel
cleanly.

## Local Apple Vision OCR fallback

Accessibility is always primary, because it gives exact semantics (text fields
vs. links vs. menus) and runs with zero pixel access. For apps that expose only
window chrome or an opaque canvas (Figma, bare GPU terminals, remote desktops),
Flash includes an optional **100%-local Apple Vision `OCRProvider`**
(`AppleVisionOCR` / `OCRHintSource`, macOS 14+):

- **Activation-only:** runs only on activation when `[hints] ocr_fallback =
  true` (the default) and Accessibility yields only window chrome or a thin
  tree, or when you invoke `flash mouse target --ocr` directly. It never runs
  during background refreshes.
- **Privacy & security gates:** gated by `CGPreflightScreenCaptureAccess()`,
  hard-blocked while Secure Input is active or a password manager is focused,
  captures one window-scoped `CVPixelBuffer` via `SCScreenshotManager` pinned
  to the Apple Neural Engine, and releases the buffer immediately in local
  scope — never persisted, logged, or sent over the network ([privacy](privacy.md#local-ocr-and-local-ai)).
- **Configurable:** set `[hints] ocr_fallback = false` to disable automatic OCR
  fallback altogether, and `[hints] ocr_recognition_level = "accurate"` (default)
  or `"fast"` to tune fidelity vs. latency on very large windows.

Hold a configured magic modifier on the final hint key to include it in the
click; Shift is always available. Terminal link hints add Shift so your
terminal opens the link, and that click stays in NORMAL. The
[command reference](commands.md#command-reference) lists every flag and scope,
and `:commands` opens the [command catalog](/commands) for every installed
mouse command.

## Click several targets

`alt+f` (`mouse target --multi`) is a click chain, Vimium's `<a-f>`: after
each click the labels come back for the next one, until Escape. A click can
change what is on screen, so the app is walked again after every click, and
again whenever it reports a change while the chain waits for your next pick (a
page still loading, a list filling in, a sheet sliding down).

A control that is still there keeps its label; new ones get labels and gone
ones lose theirs. A modifier held on the final label key rides that one click,
so Command opens each link in a new tab, as Vimium's `<a-f>` does. `--double`
and `--middle` chain those clicks instead.

The chain ends where a single click would hand the keyboard on: a
Control-click, or a click into the menu bar, leaves the keyboard to the menu
it opens, as `cf` does. Another app coming forward ends it too.

A click on an input keeps the chain going: `--multi` chains always preserve
NORMAL and never trigger automatic INSERT, so Escape ends the chain in the
mode it started in. A pick whose control changed or went away clicks nothing,
and the chain labels the app again. Because a secondary click always opens a
menu, `--multi` refuses `--secondary` and a `ctrl` modifier.

## Beyond the focused window

When something of the system's sits in front of the app you are in, `f`
labels that instead, with no other command to learn:

| In front of the app | What `f` labels |
| --- | --- |
| Notification Center's panel | Its notifications (open, expand, Show Less, Clear) and its widgets' buttons and links |
| Control Center's panel or a module (Wi-Fi, Sound, Focus…) | Its toggles, sliders, menus and buttons |
| A menu extra's popover or menu, Apple's or another app's | Its controls and menu items |
| Spotlight and the Apps view | The search results and apps |
| A Dock stack, the Dock's menus | The stack's items, the menu items |
| A dialog from a system agent: Gatekeeper's "downloaded from the Internet" card, an alert, Force Quit, the Character Viewer | Its buttons and fields |
| The screenshot toolbar (⇧⌘5) | Its buttons |
| Mission Control | Its window thumbnails, the Spaces bar's desktops and its add-desktop button, on every display |
| App Exposé | The app's windows |

A notification banner never takes `f` from your app; `mouse target --scope=system`
labels banners, alerts, the panel, menu bar items and the Dock together. A system window with nothing to
press (the volume or brightness display) gives `f` back to the app it covers.
A password or Touch ID prompt (SecurityAgent, LocalAuthentication) is never
labelled or clicked, nor the window behind it, so no mapping or script can
answer it for you: `f` does nothing until it closes.

### Mission Control

While Mission Control or App Exposé is up, `f` labels the Dock's view instead
of the windows it shrank. The windows get the easiest labels, then the
desktops, then the add button. Committing a label clicks it: a window or a
desktop leaves Mission Control, while the add button keeps it open, so an
`alt+f` chain carries on there.

`mouse target --drag` picks a window, then the desktop to drop it on. Flash
knows Mission Control is open from the Dock's own Accessibility reports, never
by polling or looking at the screen, and reads only the view's Accessibility
tree. A view the Dock is still building (its opening animation) is read again
for up to 750 ms, and stays silent if it never completes.

Open it however you like (Hyper+3 is `missioncontrol toggle`, or the
trackpad), then press `f` in NORMAL. NORMAL keeps only the keys it maps
while the view is up and lets every other key reach the Dock, so Escape
closes Mission Control as it does without Flash. The keys arrive
through the session tap, as every NORMAL key does; from INSERT an all-mode
chord bound to `mouse target` works the same way, and so does
`flash mouse target` from a launcher.

Use `mouse target --scope=screen` for visible apps across the screen,
including supported Picture in Picture and Stage Manager controls, and
`mouse target --scope=system` (or `Shift-Tab` while `f` is up) for the Dock,
menu bar and Notification Center. When an app does not expose a control through
Accessibility, the [grid](mouse-grid.md) can click its screen position.

## Tune labels and pointer behavior

`[hints] keys` selects a layout or alphabet; `min_length` sets the label
length floor.

Labels come from a depth-capped, cost-weighted prefix-free tree (strict
`ceil(log_K(N))` width parity, with no fallback cliffs past `K²` targets)
scored across `Alphabet.KeyGeometry` — an ANSI-staggered 4×10 physical matrix
(`row`, `column`, `hand`, `finger 0..7`, `isInnerColumn`, `effort`) covering
`qwerty`, `colemak`, `dvorak`, and `bepo` where top index/middle keys beat
bottom `z`/`x`/`b`, resting ring beats inward index reach, and mirrored keys
carry zero left-hand bias — and a unified `K×K` `TransitionTable` rewarding
hand alternation (with zero cross-hand row penalty) and home inward rolls
while penalizing same-finger, lateral-stretch, scissor, trigram-redirect and
skip-same-finger bigrams.

Bounded local-window spatial dispersion prevents adjacent targets from
receiving transposed pairs such as `tn`/`nt` or `fj`/`jf`.

`label_order` decides which targets receive the easiest labels: `reading`
(top to bottom, left to right), `center` (upper-center visual focus combined
with target salience — prioritizing `.urgent`/`.important` targets, text inputs
and primary controls while softly demoting extreme top/bottom chrome edges), or
`zones` (first key names the keyboard-shaped zone of the window, with remaining
keys prefix-conditioned on that zone key so no label repeats it, e.g. no
`ff`/`tt`). `key_priority` lists keys handed out first.

Discovery applies airtight visibility and occlusion filtering before showing a
single chip:

- **Display, status-bar, notch, and viewport clipping:** targets are clipped to
  the usable display area, status bar / notch band, and ancestor viewports
  (`AXWebArea` including iframes, plus native and Electron `AXScrollArea`,
  keeping web `position: fixed` elements unpruned).
- **Stage A modal & popover scoping:** when a native modal (`AXSheet`,
  `AXPopover`) or active web/ARIA modal covers the window, discovery scopes
  exclusively to that overlay so controls behind the backdrop never receive
  ghost labels.
- **Window occlusion & Stage B 6-worker pre-display hit-testing:** higher
  windows are subtracted via sliver-free 64-fragment `WindowSnapshot` occlusion,
  followed by parallel 6-worker pre-display `AXUIElementCopyElementAtPosition`
  hit-testing so targets hidden behind opaque CSS overlays, sticky headers, or
  sibling panes are dropped before chips render while deep virtualized
  containers, click-through `pointer-events: none` portal layers, and native
  `NSTabView` tabs remain reachable.
- **Scroll-start invalidation:** physical trackpad or mouse-wheel scroll starts
  immediately invalidate the focused app's prepared model so pressing `f`
  mid-scroll never displays stale pre-scroll labels.
- **Deduplication and chip placement:** a 5-tier wrapper-aware ranker collapses
  duplicate nested wrappers, wrapped multiline web links anchor to their first
  glyph (`boundsForRange(0, 1)`), `HintBadgeLayout` places chips inside
  status-bar-safe bounds with role-aware `.corner` anchors and O(N) 64 pt
  spatial-hash 10-slot collision avoidance, and committed clicks move to the
  rendered hint chip's centre (clamped inside `effectiveAnchorRect` when a chip
  overhangs or is nudged outside its target).

[`[overlay]`](config:overlay) controls font, colors and `hint_placement`;
[`[overlay.dark]`](config:overlay.dark) supplies dark-mode overrides;
`click_feedback` draws a short ring where each click lands.
[Hint labels](configuration.md#hint-labels) covers the details.

Clicks normally leave the pointer on the selected target. Set
`[hints] restore_pointer = true` to return it after clicks, drags and
selections. Move-only commands still move it. NORMAL scrolling acts at the
pointer while it is inside the focused window (automatically escaping if a
prior hint click parked the pointer on top-chrome toolbars or tab strips), so
this choice also determines where scrolling lands
([where a scroll lands](normal-mode.md#where-a-scroll-lands)).

Unmodified primary `F` (`mouse grid`) clicks on external app windows enter
INSERT directly (with surface guards keeping Flash UI, menu bar/status items,
Dock/Notification Center, and bare desktop wallpaper in NORMAL); unmodified
primary `f`, `s`, `mouse pointer`, and `mouse repeat` clicks stay smart-probed
— entering INSERT on text inputs, declared terminals (`tmux-pane` included;
`FlashTerminalLink` excluded so terminal URLs stay in NORMAL), or non-link
wrappers that focus an editable field, while keeping links, buttons, tabs,
chrome, modified/secondary/middle clicks, and `--multi` chains in NORMAL
([enter INSERT](insert-mode.md#enter-insert)).

Discovery with no targets stays silent. Check `flash resident doctor`, the
[runtime](/state) and [logs](/logs) views in [browser help](help.md), or
[troubleshooting](troubleshooting.md) for diagnostics.
[Normal mode](normal-mode.md) has the complete mouse bindings.
