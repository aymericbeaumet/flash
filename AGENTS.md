# Flash contributor guide

Flash is a resident macOS app for keyboard-driven hints, normal/insert/command
modes, a configurable status bar, popups and managed plugins.
The `flash` executable is both CLI and resident. Read the relevant maintained
contracts before changing a subsystem:

- [Runtime ownership and determinism](docs/architecture.md).
- [Prepared hint models and refresh scheduling](docs/prepared-model.md).
- [Configuration and command boundaries](docs/configuration.md), with
  `config.default.toml` as the canonical reference.
- [Modes](docs/modes.md), one page each ([NORMAL](docs/normal-mode.md),
  [INSERT](docs/insert-mode.md), [COMMAND](docs/command-mode.md),
  [TERMINAL](docs/terminal-mode.md), [HYPER](docs/hyper-mode.md),
  [HOLD](docs/hold-mode.md), [layers](docs/layers.md)), and
  [input latency](docs/input-internals.md).
- [Plugin protocol](docs/plugin-protocol.md), [host RPCs](docs/plugin-host-rpcs.md),
  [Rust SDK](docs/plugin-rust-sdk.md), [cookbook](docs/plugin-cookbook.md),
  [performance](docs/plugin-performance.md).
- [Status format](docs/status-format.md), [status plugins](docs/status-plugins.md),
  [popups](docs/popups.md), [desktop widgets](docs/widgets.md),
  [dictation](docs/dictation.md), [help](docs/help.md),
  [telemetry](docs/telemetry.md).
- [Privacy and permissions](docs/privacy.md).
- [Window navigation and placement](docs/windows.md), [tiling](docs/tiling.md),
  [audio devices](docs/audio.md).
- [Performance and latency benchmarks](docs/performance.md).
- [Releases, signing and notarization](docs/release.md); user-facing
  [getting started](docs/getting-started.md), [comparison and FAQ](docs/comparison.md),
  [alternatives](docs/alternatives/README.md) (one page per tool, with a
  migration section), [troubleshooting](docs/troubleshooting.md).
- `docs/*.md`, ordered by `docs/nav.json`, is the one source of the manual and
  of all help prose (plugins keep their manifest `help` topics). New pages
  join `docs/nav.json`, with `aliases` for `:help` short names; the build
  fails on a broken link or anchor. See
  [building the documentation](docs/help-internals.md#building-the-documentation).
- **Systematic documentation updates are mandatory**: every change to
  architecture, protocols, plugins, commands, config keys/defaults, permissions,
  privacy, status variables, security boundaries, or user-visible behavior MUST
  systematically update every affected documentation surface (`docs/*.md`,
  `docs/nav.json`, `config.default.toml`, `docs/schema/*`, `docs/privacy.md`,
  `README.md`, and Inspector help) in the **same commit**, verified with
  `mise run build:site` and `mise run build:schema`. Never leave docs stale for
  a follow-up.

## Assemble great tools

Flash assembles the tools people already trust; it does not replace them.
Before building a dashboard, report or monitor, check whether a maintained CLI
or TUI already does the job (btop, newsboat, calcurse, tokscale). If one does,
show it in a terminal popup and document the configuration: installing and
configuring the tool belongs to the user's system and dotfiles, never to Flash,
its plugins or its installer. Flash adds only what no tool can: keyboard
access, hints, commands, compact status values for the bar, and the popups and
glue that tie the tools together. When a homemade surface duplicates such a
tool, remove it rather than maintain both.

## Hard constraints

1. UI is confined to hint/grid overlays (including the click-through
   `dictationLayer` recording pill inside `OverlayPanel`, with zero new
   `NSWindow`/`NSPanel` subclasses), advanced-mode status/command surfaces,
   help/open-app views, explicit alerts, About, configured popups, native
   notifications posted through `UNUserNotificationCenter` by `notify` and
   monitors that ask for them (authorization asked on the first post, never at
   launch), and configured desktop widgets: a `[widgets.<name>]` status format drawn only in
   a click-through `WidgetWindow` at desktop level (above the wallpaper, below
   Finder icons and every app window), never key or main, with no mouse input,
   chrome or preferences UI.
   The sole `NSStatusItem` belongs to `StatusItemController.swift`, gated by
   `app.menu_bar_icon`, with a state-aware monochrome template icon and dynamic
   zero-polling context menu (status header & health shortcut, Normal/Insert
   mode toggles, Open Flashlight, Dictation toggle when enabled, Show Status
   Bar toggle, Open/Reload Configuration, Help & Inspector, Run Doctor, Check
   for Updates, About, Restart, Quit). No other status items, Dock tile,
   preferences window or `NSAlert`.
2. Global keyboard capture lives only in `KeyboardCaptureTap.swift` (single
   session tap listening to `keyDown`, `keyUp`, and `.flagsChanged` — where
   `.flagsChanged` acts strictly while `window switch` is open for
   hold-to-cycle modifier release, paying zero work during normal typing) and
   Carbon registrations for explicit modified-key mappings.
   The tap only decides whether a keypress is swallowed and routes swallowed keys;
   it never logs, persists or exfiltrates keys, and never requests Input
   Monitoring. Command/modal typing goes through `NSPanel.keyDown`; the
   key-window path also supplies the no-tap fallback.
   No additional event taps or global key monitors.
3. Autolaunch is configuration-owned `AutoLaunch.reconcile` using SMAppService.
   No LaunchAgents, helpers or login-item UI. The installer only cleans up the
   retired LaunchAgent.
4. One resident process, bundle identifier `com.flash.app`. External activation
   is the resident's IPC socket alone (`IPCServer`, [protocol](docs/ipc-protocol.md)):
   one Unix domain socket, never TCP, at
   `~/Library/Application Support/Flash/run/flash.sock` (directory `0700`,
   socket `0600`), answering only peers of the resident's uid (`getpeereid`),
   speaking versioned NDJSON with bounded lines, connections, in-flight
   requests and subscriber queues. A `request` runs its words exactly as
   `:<words>` (`runInvocation`); `subscribe` streams the host-event catalog
   minus plugin plumbing, never keys, typed text, clipboard content or titles.
   The `flash` CLI is the only client Flash ships; it starts the resident
   through Launch Services when none runs, connects socket-first and pipelines
   `hello` + `request` in one round trip. Native mappings dispatch in-process.
   Plugin sandboxes deny the socket. Every executable bundled plugin (all 36
   official Rust plugins) compiles as an independent standalone zero-`unsafe`
   binary (`#[flash_plugin::main]` / `#[flash_plugin::commands]`,
   `[workspace.lints.rust] unsafe_code = "forbid"` / `#![forbid(unsafe_code)]`,
   `[lints] workspace = true`, `panic = "abort"`, declared with
   `"binary": "flash-plugin-<id>"` in `manifest.json` and embedding verified
   `FLSHMETA` v1 binary metadata inside the executable), each running in its own
   OS process — Seatbelt-sandboxed by default (`answers`, `caffeinate`,
   `calendar`, `chromium`, `clipboard`, `contacts`, `feed`, `firefox`, `marks`,
   `media`, `menus`, `notes`, `ollama`, `polisher`, `processes`, `reminders`,
   `safari`, `scratchpad`, `searchproviders`, `shortcuts`, `snippets`, `sysinfo`,
   `system`, `telemetry`, `tiling`, `webai`) or explicitly `"sandbox": false`
   (`antigravity`, `claude`, `codex`, `grok`, `kitty`, `monitors`, `screenshot`,
   `startup`, `tmux`, `wezterm`). Two
   bundled plugins (`defaults`, `emojis` via `sources[].catalog_file`
   `Plugins/emojis/emojis.json`) are zero-process declarative data packs
   (`PluginDataPack`, no `"binary"`). Hardened runtime stays enabled across the
   entire app bundle with zero `disable-library-validation` entitlements
   anywhere. Third-party Rust crates compile via
   `RustPluginBuilder` (`cargo build --release --locked`, audited with
   `/usr/bin/otool -L` to allow only `/System/Library/` and `/usr/lib/`, and
   SHA-256 pinned), and prebuilt third-party executables run in isolated
   per-plugin sandboxed processes declared with `"binary"`.
   Out-of-process plugins speak Protocol v1 over a one-shot per-plugin `AF_UNIX`
   `SOCK_STREAM` socket created mode `0600` and passed via
   `FLASH_PLUGIN_SOCK` (zero inherited extra FDs; host verifies
   `LOCAL_PEERPID == childPID` on accept and immediately `unlink()`s the socket
   path), with a fixed 16-byte little-endian binary frame header
   `[u32 LE payload_len][u16 LE flags=0][u8 frame_kind][u8 method_tag][u64 LE call_id]`
   followed by direct zero-AST binary payloads (zero-copy scatter-gather
   `writev` in `PluginSocketOutbox`), four primitives
   (`call`/`cancel`/`reply_ok`/`reply_unhandled`/`reply_error`, keyed
   `state_set`/`state_patch`, host-filtered `sub`/`event`, pre-gated `log`),
   stderr for diagnostics and `shutdown(SHUT_WR)` EOF for shutdown. Besides the
   socket
   and the loopback help server (`DebugServer`), exactly one listener exists:
   the opt-in OTLP/HTTP receiver inside the Seatbelt-sandboxed `telemetry`
   plugin (`network_listen` capability, `sandbox.loopback_listen_port_setting`,
   `[telemetry.receiver]`, off by default, port 4318, pure OTLP/JSON
   `application/json`), bound to 127.0.0.1 itself with `Host` checks,
   refusing cross-origin requests, sending no CORS headers, and only
   ingesting telemetry. No other custom external IPC, sockets, Mach services,
   Apple Event command handlers, daemonized clients, `flash://` URL scheme,
   separate `flashctl` executable or client library (guardrail-enforced).
5. In-process screen reads are confined strictly to the native hardware-accelerated
   `OCRProvider` (`Sources/FlashProviders/OCR/`, local `AppleVisionOCR` on Apple
   Neural Engine via `SCScreenshotManager` by default, macOS 14+): activation-only
   fallback when Accessibility yields chrome-only/thin targets (`[hints]
   ocr_fallback`) or explicit `mouse target --ocr`, never during background
   refreshes, strictly gated by `CGPreflightScreenCaptureAccess()`, blocked
   under Secure Input and password managers, with every `CVPixelBuffer` released
   immediately in local scope and never persisted, logged, or sent over the
   network. WindowServer metadata is allowed for geometry, occlusion and window
   identity. Clipboard screenshots belong to the `screenshot` plugin, which
   spawns Apple's `screencapture` directly to the clipboard. Accessibility is
   the grant for AX and the keyboard tap; Microphone is requested on demand
   strictly on first dictation trigger (`DictationAudioCapture`); do not add
   Input Monitoring requests.
6. Empty target discovery stays silent. Never show a no-targets banner.
7. No backward-compatibility shims. Renames update code, bundled plugins,
   defaults, tests, docs and affected `~/.config/flash/flash.toml` entries together.
   Reject malformed input; do not add aliases, dual wire readers, old-name type
   aliases, deprecations or transitional accept-both paths.
8. Providers describe target geometry and semantics; `ActionDispatcher` owns
   every committed host mouse event. Hint providers are the universal
   Accessibility walk (including `TerminalAXLinkExtractor` for visible URLs and
   paths in non-tmux Terminal.app, Ghostty, and iTerm2 `AXTextArea` views),
   `OCRHintSource` (activation-only local `OCRProvider` fallback), and the
   `tmux`, `wezterm`, and `kitty` plugins (tmux panes, links,
   copy-mode/zoom/popup-safe geometry, wrapped URLs, and status-bar tabs, plus
   direct WezTerm and Kitty screen adapters when tmux is inactive). Browser content comes through AX web areas;
   do not add DOM bridges or AppleScript-based hint discovery.
   Held-button press, drag and release events clear inherited keyboard flags;
   a modified shortcut must not turn a primary press into a Control-click.
9. NORMAL is persistent. `ModeStateMachine` owns every transition through
   `ModeReducer` (`ModeLifecycle` `.uninitialized`/`.running`, wired
   `.focusedAppChanged(pid:)`, zero `captureOverride`, single-layer
   `leaveMode` peeling terminal/command → active hints → preview popup → mode
   layer, `Mode.hold(_, restoreTo:)` preserving `.insert`, and in-place
   `TERMINAL` popup swaps keeping `returnPID`). INSERT has five explicit typed
   `InsertEntry` paths through `ModeStore.dispatch(.enterInsert(entry))`:
   (1) `.explicitCommand` (`mode insert` / `i` / configured mappings; takes no
   argument and moves/edits nothing first), (2) `.hintInputCommit` — primary
   unmodified `f` (`mouse target`) ONLY when target metadata marks a text input
   (`target.isTextInput` from `EditableTextClassifier`: native roles unless
   explicit `AXEditable == false`, `AXSecureTextField` role/subrole,
   `AXSearchField` subrole, web/Electron `contenteditable`/`AXEditable`) or a
   terminal input pane (`tmux-pane`, `wezterm-pane`, `kitty-pane`; never
   `tmux-window`, `tmux-pane-title`, `FlashTerminalLink`, terminal chrome,
   buttons, rows, or post-click focus-change probing), (3) `.mouseGridInputCommit`
   — primary unmodified `F` (`mouse grid`) enters INSERT unconditionally when
   landing on an external app window (`SmartInsertPolicy.isDirectInsertExternalAppSurface`
   rejecting Flash chrome, layer 24/25 menu bar & status items, layer 17–21
   Dock/Mission Control/Notification Center/Control Center, and bare desktop
   wallpaper); primary unmodified `s` (`mouse text`) follows the exact same
   strict target-metadata text-input rule as `f` (editable AX runs including
   `AXEditable` composer descendants and terminal pane `.text` rows enter
   INSERT; plain static text, read-only fields, links, buttons, and tmux
   status/title `.format` rows stay in NORMAL without probing); `mouse pointer`
   and `mouse repeat` remain smart-probed, (4) `.physicalClick` — an unmodified
   physical primary left-click on an external app window (including when
   clicking through active hints) enters INSERT unconditionally under the same
   `SmartInsertPolicy` surface safety guards (preserving NORMAL on Flash chrome,
   menu bar/status items, Dock/Notification Center/Control Center, desktop
   wallpaper, and non-NORMAL modes such as `.layer`, `.hold`, and `.visual`),
   and (5) `.typingCommand` — typing-intent
   commands once dispatched successfully from NORMAL: `app find` (`/`),
   `tab new` (`t`), `input focus` (`gi`), `pane split_vertical` /
   `pane split_horizontal`, and `window new` (in browsers/terminals or focusing
   an input). Every other transition into
   INSERT only restores a surface, hold or layer opened from INSERT
   (`ModeReducerTests` enumerates them). Failed/unavailable/refused commands,
   navigation commands (`n`/`N`, tab switching, scrolling, `move`,
   `window focus`/`move`, `app open`), `--multi` chains, right/middle/modified
   clicks, and app/focus changes preserve NORMAL. Leaving INSERT (`mode normal`
   / `mode leave`) refreshes `FocusRegionTracker` and engages `TextScope` so
   Vim motions act on the field just typed in.
   Unmapped NORMAL keys and chords are swallowed, except while a native
   context menu or the Dock's Mission Control or App Exposé owns the screen,
   where only mapped keys are, the one mapped to `app cancel` (Escape) aside;
   synthesized input must never become stray terminal text. A frontmost
   full-screen app (native `AXFullScreen`, or a game's covering window behind a
   hidden menu bar) owns the keyboard: tap off, no Carbon registration, no
   capture, and no mode change. See the mode guide.
10. Dev deployment must use `mise run install:dev`, which owns build,
    signing, replacement and restart order. Do not hand-copy/sign/kill the app.
    The dev bundle is `/Applications/Flash 🧪.app`; release is
    `/Applications/Flash.app`. `mise run install:release` is a clean universal
    release install and must not be used for development.
11. Text editing in engaged fields (`mode.text`) and `VISUAL` (`mode.visual`)
    acts only through the app's own editing keys (`clipboard cut`/`copy`/`paste`,
    `input newline`/`delete_backward`/`delete_forward`) and transient pasteboard
    loans (`PasteboardSnapshot`), never by writing `AXValue` or `AXSelectedText`
    directly, so the app's native undo stays intact across AppKit, WebKit,
    Chromium and Electron. Editing commands run only inside engaged editable
    fields (`TextScope`) or `VISUAL`, never in terminals (`@terminals: false`),
    never on unengaged pages, and never by altering `NORMAL` bindings outside
    engaged text. `o`/`O` never send Return to a single-line input.
    `TextEditingSafetyTests` pins terminal exclusion, outside-text `NORMAL`
    preservation, no raw `key send` in defaults, and zero direct AX text writes.
    See `docs/vim.md` ("Editing text in Vim mode").

Surface requests that would violate these constraints before implementing them.

## Change discipline

Each bullet is a rule; the linked page states its detail, cases and reasons.

- Prefer explicit value state, pure transitions and one owner for each resource.
  Invalidate asynchronous ownership before teardown; never let an old callback
  mutate a replacement. Add meaningful failing regression tests for nontrivial
  behavior before implementing its fix.
- Mode entry preserves the focused external app. Mode events and base-mode
  effects carry no activation target; clicks and app commands own focus changes.
  A dismissed Flash surface yields activation only while Flash still owns it.
  A captured picker delivery belongs to the finder session generation, not the
  pending mapping sequence ([lifecycles](docs/architecture.md#other-lifecycles)).
  Command dispatch resolves current app identity before a captured PID; CLI
  and Carbon entrypoints cannot depend on key-tap focus reconciliation.
- Which-key follows the effective interpreter, including built-in selectors and
  count/register interception. Keep complete next-key atoms readable and verify
  real font measurements on small screens; see [NORMAL](docs/normal-mode.md).
- Preserve deterministic complete discovery. AX events invalidate dirty tokens
  — split into `structuralDirtyTokens` (evicting, with a 1.5 s dirty SWR cap
  `staleWhileRevalidatingGraceMs`) and `churnDirtyTokens`
  (stale-while-revalidate across AX churn while a background quiet refresh
  lands) — and configuration changes invalidate revisions. `AppMonitor` retains
  a 4-app prepared-model LRU across focus switches, runs 2-tier parallel AX
  walks (7 lightweight attributes first, Tier-2 metadata for admitted targets
  only) with an in-process `AXUIElementsForSearchPredicate` (`AXVisibleOnly:
  true`, `AXAnyTypeSearchKey`) fast path for `AXWebArea` (falling back seamlessly to
  depth-8 container-chain parallel `walkRootsFlat`), cooperative walk abort via
  `WalkCancellationToken`, reentrant `pthread_rwlock_t` in
  `GeckoAccessibility`, physical trackpad/wheel scroll-start invalidation and
  scroll-end refresh (`PollDeadline("core:pointer_scroll_settle")`), 500 ms
  minimum refresh interval (`backgroundModelMinIntervalMs`), 250 ms post-storm
  quiet settle (`axEventStormQuietSettleMs`), and commits on a dedicated
  `.userInteractive` queue. Walks apply display/bar/notch clipping, ancestor
  viewport clipping (`AXWebArea` incl. iframes, native + Electron
  `AXScrollArea`, keeping web `position: fixed` unpruned), Stage A native/web
  modal & popover scoping (`AXSheet`, `AXPopover`, ARIA/web modals),
  sliver-free 64-fragment `WindowSnapshot` occlusion, Stage B 6-worker
  pre-display hit-testing (`AXUIElementCopyElementAtPosition`), 5-tier
  wrapper-aware dedup, wrapped multiline web link `anchorRect`
  (`boundsForRange(0, 1)`), role-aware interior `hintCommitPoint` decoupled
  from chip dimensions, and pure `HintBadgeLayout` (status-bar-safe bounds,
  role-aware `.corner` anchors, O(N) 64 pt spatial-hash 10-slot collision
  avoidance). New UI-mutating notifications must join
  `AppMonitor.observedNotifications`. Do not deadline-truncate walks or serve
  partial captures. Keep refresh cancellation and maintenance generation-scoped.
  A background-walk cost budget is a fraction of the freshness window
  (`slowAutomaticModelRefreshFraction`), never absolute milliseconds; a slow
  walk lengthens the app's interval, never cancels it
  ([prepared models](docs/prepared-model.md)).
- Cross AX/CGEvent and NSScreen coordinates through FlashCore `ScreenPoint` /
  `ScreenRect` `toAX` / `toNS`, using the primary-screen height. Raw flips stay
  inside `ScreenSpace.swift`. Screen unions start at `.null`. Layer changes
  disable implicit animation and new layer properties join
  `OverlayPanel.noActions` ([coordinates](docs/architecture.md#coordinate-spaces)).
- The status bar draws only in `StatusBarWindow`, above the native menu bar
  and its extras and below transient overlays; never re-parent its layers into
  the overlay panel. It lowers only for a reveal under the pointer, via the
  reveal probe. Flash stays out of a frontmost full-screen app
  (`FullScreenSignals`; native full screen is the focused window's
  `AXFullScreen`). `NativeMenuBarAutoHide` reverses only what Flash set; keep
  that ownership rule when touching any other global preference
  ([status bar window](docs/architecture.md#status-bar-window-and-full-screen)).
- The updater is in-process (`UpdateController`, [updates](docs/updates.md)):
  no helper, installer, Sparkle or launch agent. Only a Developer ID build
  installs on its own, and only at quit or while away and idle; an ad-hoc build
  asks; a development build never updates. Tests inject every network, file
  and signature seam.
- Flash writes no macOS preference but the menu bar's auto-hide
  (guardrail-enforced). Setting the Mac up is the user's `[startup] run`
  commands, executed by the `.onDemand` `startup` plugin (`Plugins/startup`,
  `startup.v1`, `flash startup run`) through `flash_plugin::process::run_step`,
  never on a reload: no curated settings catalog, ledger or password prompt.
  When `[startup] run` is empty, `startup` stays unspawned (zero idle memory).
  Tests inject the executor and never run a user's list
  ([startup](docs/startup.md#how-they-run)).
- Desktop widgets draw only in `WidgetWindow` (one per widget per display,
  owned by `WidgetController`) and render through the shared retained CoreText
  lane painter (`StatusRunRenderer` / `StatusRunPaintLayer`), not a document
  renderer or per-run `CATextLayer` pool. `StatusFormat` AOT-compiles static
  `#[...]` styles, regexes and `%` strftime chunks while keeping 100% tmux
  format and server-object compatibility. Widgets evaluate inside
  `FlashStatusBarController` beside the bar, on its one `PollScheduler`
  deadline: no widget timers, and an occluded widget costs nothing
  ([refresh and cost](docs/widgets.md#refresh-and-cost)). Monitors live in the
  `monitors` plugin (`Plugins/monitors`, `monitors.v1`), scheduling host-clock
  ticks at `TimerPriority::Low` via `PollScheduler`, reading template values
  through `host.status_eval`, alerting only on transitions (`MonitorTracker`)
  through `host.alert` / `host.notify` / `host.command`, and persisting
  cooldowns to `0600` `$FLASH_PLUGIN_DATA_DIR/monitor-runs.json`.
- A plugin value is observed (`core:status.observed`, and `servesUser`)
  only while a surface shows it: the controller's one required set
  (`requiredPluginSegments`, reported through `pluginSegmentsSink` to
  `PluginManager.setShownStatusSegments`), in which a closed text popup and
  an occluded widget count for nothing, though a closed popup's sources and
  jobs still run. Never derive it from the configuration. Whether a
  status-bound plugin runs stays `Config.statusSegmentsRead`, so a popup
  opening spawns nothing. No child hears a set before the controller's
  first report. A value its plugin clears on being told nobody shows it any
  more is kept (`heldStatusSegments`) until the plugin publishes it again,
  `statusRevalidateSeconds` at most once it is shown again
  ([status observation](docs/plugin-protocol.md#status-observation)).
- A system window in front of the focused app is what `f` walks
  (`AppMonitor.coveringInteractionWindow`); an authentication prompt
  (SecurityAgent, LocalAuthentication) refuses hints and is never walked or
  clicked, nor the window behind it
  ([which windows](docs/hints.md#beyond-the-focused-window)).
- Hint commits validate captured target identity off the main thread. A missing,
  changed, or ambiguous target cancels; never fall back to its old coordinates.
- Hot paths never spawn a process where a persistent channel exists: local
  tmux commands go through the control-mode observer (`ControlObservers::run`),
  process trees through `flash_plugin::sys`, fixed AppleScript operations
  through the host's `AppleScriptRunner`; a spawned client is the fallback
  ([hot-path rules](docs/plugin-performance.md#hot-path-rules)). Keep OSA work
  inside the runner's lifetime gate; a caller timeout never releases an
  active runtime.
- Resolve version-manager shims before caching executables used repeatedly on a
  hint hot path. Tmux status hints require exact supported format geometry:
  reject an unknown layout, or one that changes across capture, never
  approximate it. Terminal link captures keep OSC 8 destinations separate
  from display text; escape bytes never count as cells
  ([terminal snapshots](docs/architecture.md#terminal-snapshots)).
- Read-only text hover previews render ANSI VT bytes directly into
  `TerminalPreviewBuffer` (`flash_vt_write`, zero temp file, zero `forkpty`,
  zero `/usr/bin/less`). Every interactive popup — terminal popups and pinned
  or standalone text popups — uses a real PTY session owned by
  `StatusTerminalRegistry`, one per name; do not add a separate native document
  renderer. Keep focused pager input and its snapshot stable
  until explicit refresh, with one exception: a focused or standalone text
  popup that opens on plugin values nobody was showing, and that have no
  current value (none yet, or a kept one), follows its document for
  `StatusPopupController.documentSettle` (1 s), then keeps it
  (`awaitValues`, told by `popupAwaitsValuesSink` alone). Lifecycles are exactly `persistent` and `fresh`,
  with one restart backoff; presentation ends a showing once, through `hide`.
  A hover preview never closes or takes keyboard focus from the focused
  terminal, and only a live one keeps its popup's clock deadline
  ([popup ownership](docs/popups.md#ownership)).
- Prefer events to polling. A window move or resize reads its frame from the AX
  element that fired, never a WindowServer scan, and schedules no settle tick.
- A source that switches tabs or windows replies with the `navigation_url` it
  landed on; the host records that stop per press. Neither a catalog refresh
  nor the observation in flight stands in for it
  ([movement history](docs/normal-mode.md#movement-history)).
- The process-wide AX messaging timeout has one owner: the resident sets it once
  at launch (`AXApp.configureProcessMessagingTimeout`), every system-wide
  element comes from `AXApp.systemWide()`, and nothing else sets a timeout on
  one (guardrail-enforced); per-element bounds go on the element itself.
- Window commands keep AX requests off the main keyboard loop: core windowing
  is split across `WindowGeometry`, `WindowFocusPlanner`, `WindowMover`,
  `HostWindows`, and the unified `WindowLayoutManager` (single AX window store
  feeding directional focus, Universal Switcher, `@windows`, and display
  recovery, with a dedicated `recoveryQueue`). Focused-window state commands
  use `WindowLayoutManager`'s serial AX queue and `WindowMover.resolveWindow`'s
  fallbacks; unified `[[window_rules]]` drive placement and run once per AX
  window identity for each changed rule set so manual moves stay respected.
  `window restore` first uses the most recently minimized window. A
  `WindowLayoutIntent` keeps its home display by UUID; only a placement moves
  home ([windows](docs/architecture.md#windows-and-displays)).
  `MovementHistory` distinguishes multiple windows of the same app
  (`ctrl+o`/`ctrl+i`).
- Tiling, scratchpad windows, and persistent location marks live in three
  Seatbelt-sandboxed Rust plugins (`Plugins/tiling`, `Plugins/scratchpad`,
  `Plugins/marks`) speaking `host.windows`, `host.navigate`, and `host.app`
  over `HostWindows` (`windows` capability, opaque per-session `window_id`s,
  capability-gated `core:windows.*` and `core:screens.changed`):
  - `tiling` (`detect: "opt_in"`, `tiling.v1`) owns the binary split tree and
    layout solver, writes only changed frames, and coordinates with
    `WindowLayoutManager` so layout tracking, recovery and placement rules stand
    aside for tiled windows; stopping, crashing, reloading, or quitting
    automatically unparks every parked window back on screen via `HostWindows`
    ([tiling](docs/architecture.md#tiling)).
  - `scratchpad` (`scratchpad.v1`) parks and recalls windows/apps cleanly,
    with crash-safe auto-unpark in `HostWindows`.
  - `marks` (`marks.v1`) persists full location marks (app, exact window,
    optional tab URL / tmux target) in `$FLASH_PLUGIN_DATA_DIR/marks.json`.
- App-scoped mappings select by the focused app's exact bundle ID. Refresh the
  effective mapping table on focus changes; defer Carbon registration work off
  the key event path.
- Source layout follows clean vertical domains and capability seams:
  `Sources/FlashCore/Capabilities/` (`CapabilityProvider`, `OCRProvider`,
  `STTProvider`, `VADProvider`, `LLMProvider`),
  `Sources/FlashProviders/{Accessibility,OCR,STT,LLM}`, vertical domains under
  `Sources/flash/{AI,Bootstrap,Commands,Config,Diagnostics,Dictation,Flashlight,Hints,Input,Overlay,Plugins,StatusBar,Windows}`
  (mirrored under `Tests/FlashTests/`), and the Rust plugin SDK under
  `Plugins/sdk/{flash-plugin,flash-plugin-macros,probe}`.
  Runtime subsystems are composable lazy `FlashModule`s solved by
  `ModuleDemand` and owned by `ModuleRegistry` (`Sources/flash/Bootstrap/FlashModules.swift`)
  so unconfigured surfaces stay completely dormant until configured or invoked.
- Keep-awake power assertions are brokered by the host (`HostPowerAssertions`
  via `host.power`, `power_assertions` capability), tracked per `pluginID` and
  automatically released whenever `caffeinate` stops, crashes, reloads, or on
  resident shutdown, so `caffeinate` stays zero-`unsafe` under the default
  deny-all Seatbelt profile with no `sandbox.mach`. A status-bound plugin that
  has run a `perform` stays active when its surfaces or mappings go: only a
  reload, a change to its files or settings, being disabled or a quit stops it
  ([activation](docs/plugin-protocol.md#process-model-and-lifecycle)).
- `ManagedPlugin` (`Sources/flash/Plugins/ManagedPlugin.swift`) unifies
  out-of-process `PluginProcess` instances and zero-process `PluginDataPack`
  manifests (`defaults`, and `emojis` via `StaticCatalogLoader` /
  `sources[].catalog_file` `Plugins/emojis/emojis.json` built by
  `mise run build:emojis`). All Apple-TCC and privileged macOS operations run
  in host-owned queue-confined providers behind capability-gated Protocol v1
  `host.*` RPCs (`PluginHostRPC`), so bundled integrations stay zero-`unsafe`
  Seatbelt-sandboxed Rust binaries:
  - `media` (`audio_devices` + `apple_events`): calls `host.audio` over
    `CoreAudioDevices` on the audio queue (never on main) and `host.ae`
    (`media_now_playing` fixed template).
  - `system` (`system_actions`): calls `host.system` over `HostSystemActions`
    (lock chord, IOKit power requests, screen saver, System Events / Finder
    scripts). Destructive actions (`restart`, `shutdown`, `logout`,
    `empty_trash`) claim a user-confirmed perform (`claimConfirmedPerform`) or
    are refused; the resident wires `LiveSystemActions` while tests inject
    `SystemActionPerforming`.
  - `processes` (`process_table` + `process_signal` + `app_control`): calls
    `host.process_table` (`list` with optional `include_names`, `parents`,
    `tree` with `total_memory_bytes` and `bundle_*`) over `HostProcessTable`
    (`LibprocKernel` in resident; tests inject `ProcessKernel` /
    `OwnProcessKernel`) without reading process arguments or environment
    (guardrail-enforced: zero `unsafe` and zero `libproc` calls exist anywhere
    under `Plugins/`; unsandboxed `tmux` also reads process parents through
    `host.process_table`), samples only while `core:status.observed` lists a
    segment, and sends `term` / `kill` via `host.process_signal`
    (`HostProcessSignals`, `LiveProcessSignals` vs `ProcessSignalling`) with
    optional `expected_start_abstime` under one confirmed perform
    (`claimConfirmedPerform`), refusing PID ≤ 1, negative PIDs, and Flash's own
    PID ([top processes](docs/status-plugins.md#top-processes)).
  - `calendar` (`calendar` + `open`): calls `host.calendar` (`access`,
    `request_access`, `list` capped at a 14-day window) over
    `HostCalendarEvents` (`LiveCalendarEvents`, inert under XCTest; tests inject
    `CalendarEventProviding`) on the calendar queue. Raw event notes never cross
    the wire (only extracted `notes_links`), `core:calendar.changed` is gated by
    the `calendar` capability (never streamed over IPC or to monitors), and
    refresh wakes on `PollScheduler` via wire timers
    ([next meeting](docs/status-plugins.md#next-meeting)).
  - `notes`, `reminders`, `contacts` (`app_items` + `open`, manifest
    `app_items_kinds`): call `host.app_items` (`access`, `request_access` gated
    on `servesUser`, `list`, `show`) over `HostAppItems` (`LiveAppItems`, inert
    under XCTest; tests inject `AppItemProviding`), each app on its own queue.
    Only an explicit scoped query or `refresh` asks macOS under `servesUser`; a
    listing never prompts and never launches Notes.
  - `menus` (`accessibility`): calls `host.ax` (`root: "menu_bar"`) over
    `AXBroker` on the menu-bar queue (apart from window walks and Gecko's lock),
    never Flash's own menus; tests inject `MenuBarFixture`
    ([host RPCs](docs/plugin-host-rpcs.md#accessibility)).
  - `ollama` (`network_fetch` + `fetch_loopback`, `llm.v1`) and `polisher`
    (zero capabilities, `dictation.postprocess.v1` calling `llm.v1`): handle
    local-first Ollama inference and EN/FR dictation transcript polishing on
    demand (60 s idle TTL) over `host.fetch` and `service.call`.
  - `tiling`, `scratchpad`, `marks` (`windows` + `app_control`): manage tiling
    layouts, scratchpad parking, and persistent location marks over
    `host.windows` / `host.navigate` / `host.app`.
  - `monitors` (`"sandbox": false`, `notify` + `status_alert` + `host_command` +
    `status_eval`) and `startup` (`"sandbox": false`, `.onDemand`): run
    user-configured monitor alert commands and `[startup] run` shell steps using
    `flash_plugin::process::run_step` (zero-`unsafe` process-group runner).
    `host.command` enforces a strict allowlist refusing shell commands,
    `resident quit`, `config reload`, recursive `startup run`, and
    confirmation-gated destructive verbs.
- A live source's rows are what its last query answered. When rows change
  afterwards (via `ctx.notify_live_source_changed`, an empty `state_set` for
  `catalog:<live_source>`), the host
  pulls again only while a flashlight query shows that source, through
  `refreshLiveCandidates` and the 500 ms bound `LiveSourceChangeGate` holds.
  Never poll a live source, pull one nobody looks at, or keep a change for a
  later session.
- A `listen` beside live sources keeps no process
  (`PluginManifest.isLiveBound`): the events feed rows nobody reads until a
  query asks, and the child hears them from its first query or perform on.
- Read the window list only through `WindowSnapshot.windowList`
  (guardrail-enforced), and never make main wait on a queue that calls it
  ([the deadlock](docs/input-internals.md#input-capture-and-latency)).
- Polling is a last resort and goes through `PollScheduler`, the one clock in
  the process ([the one clock](docs/architecture.md#the-one-clock)); never arm
  a `DispatchSourceTimer`, a `tokio` sleep loop, or a `Timer` for a recurring
  job in core or plugin code (guardrail-enforced on both sides). Use `register`
  for a fixed cadence and `scheduleOnce` (or `PollDeadline`) for an irregular
  or re-arming deadline, debounces, retries and backoffs included; only the
  one-shots that section lists stay plain `asyncAfter`. Plugins register timers
  over the wire with `state_set` key `"timers"` (`TimerPriority`: `high`,
  `normal`, `low`; the Rust SDK's `ctx.every`, `ctx.after`, `ctx.wait`,
  `ObservedCadences` and `Settle`), are ticked with `core:poll:<name>` and
  never sleep to schedule work.
- Every poll registration names its priority — `system` (core input-adjacent
  probes only), `high`, `normal`, `low` — matching how visible lateness is,
  and runs only while it can observe anything, saying so where it is armed.
  The scheduler owns the display-sleep and session-lock gate; clients never
  check it. Use `CLOCK_MONOTONIC_RAW` for sleep-inclusive deadlines; compare
  readings of the same clock in tests, as macOS clock epochs may differ.
- Keep the two polls that back up the session tap
  ([backstop polls](docs/architecture.md#backstop-polls)): `core:hyper-hold`
  (`system`, only while HYPER is latched, reading HID state, never combined
  session state) and `core:secure-input` (`low`, every 2 s, always armed).
  `SecureInputRelease` makes one attempt per episode, with no dialog and no
  lock screen, and leaves a focused secure field, and a text field in the
  holding app, alone.
- A queue's QoS follows who waits on it, and a registration's priority and its
  handler queue's QoS must match: `.userInitiated` for work a keypress, a
  plugin reply or a `system`/`high` wake-up waits on, `.utility` only for work
  nobody waits on, never both on one serial queue (`PollScheduler` asserts it).
- Keep native controls outside the custom layer-hosting drawing view. AppKit owns
  their backing layers; transient recycling may replace only Flash's subtree.
- Keep the main-loop keypress/recapture path free of AX/WindowServer IPC, sleeps,
  subprocesses, filesystem I/O, full layout and Carbon registration churn.
  `KeyboardCaptureTap` uses a fixed 128-bit `KeyCodeBitset`, 2048-bit
  `MappingChordBitset`, unified `SpeculativeTapMode` (`NORMAL↔INSERT`,
  `HYPER→INSERT`, `NORMAL/INSERT/HYPER→COMMAND`), and cached tap key evaluation;
  it keeps only all-mode Carbon hotkeys while the tap is active and routes
  NORMAL through an AOT `KeyTrie`. Hint activation takes a single zero-bridge
  `WindowSnapshot.readEntries()` per activation with cached
  `coveringOwnerCache`, runs the synchronous prepared-hit fast path before
  `applyModeOverlay()`, skips idle `hide()` and redundant
  `StatusBarWindow.orderFrontRegardless()`, renders chips onto launch-warmed
  pooled `CALayer`s (`warmPool(128)`) backed by off-main pre-baked Retina
  `CGImage` sprites inside a flushed non-animated `CATransaction`, and
  synthesizes unmodified non-terminal clicks with 2 ms hover settle / ≤ 3 ms
  hold (terminals and modified clicks keep 20 ms settle and `click_hold_ms`).
  With a live tap, recapture only restores NORMAL routing. Scope-only changes
  call `MappingsCoordinator.apply(scope:)`; full registry rebuilds require
  changed effective mappings. Build command completion inventory once per
  session (cached by monotonic revision).
- Reuse `FlashSource` capabilities, activation/readiness policies and semantic
  `FlashPriority`. Candidate ranking uses AOT `ScoringByteSlab` + per-field
  `UInt64` masks + streaming Top-K min-heap. Per-input computation belongs to
  `FlashQueryEvaluator`, not catalog sources. Sources return global NSScreen
  coordinates and canonical openable URLs when available. `.failed` owns a
  failed command and prevents a duplicate fallback; `.unhandled` permits the
  next source or host fallback.
- Every command is `flash <topic> <action> [--name=value ...]`: exactly two
  words of `[a-z][a-z0-9_]*`, the topic (what is acted on) first. An action
  keeps `_` only when it is a compound (`scroll half_page_down`); `_` never
  joins topic and action. The CLI, mappings, the command line, the queries and
  plugin commands share the shape and one topic namespace. `flash <words>` and
  `:<words>` are one grammar, with one resolver (`resolveCommandWords`) and one
  runner (`runInvocation`); only mappings and config files require exact words
  ([commands](docs/commands.md)).
- A plugin command is `flash <command> <subcommand>`, both words required and
  well-formed, `*` the wildcard subcommand; manifest `verbs` is an unknown key,
  and a name another plugin's own command uses fails the load. An own command
  never takes a topic word: a `commands[]` entry under one of Flash's topics
  declares a core command the plugin performs in its context, must name one
  Flash asks of the focused app (`URLEventHandler.sourceCommandNames`) and
  never registers for dispatch or completion.
- A plugin's named own command takes exactly the `args` its `commands[]`
  entry declares, none without the key (`DeclaredArguments`,
  `protocol/v1.json` `command_args`); only `*` takes its words as typed. The
  host holds the words to the declaration before anything else, with the
  wording of a core command's bad arguments: `PluginGitInvocation`
  (mappings, `flash config check`), `resolveCommandWords` (command line,
  CLI) and `PluginManager.invoke`, and `performPluginCommand` before it
  asks a `confirm`. The plugin receives one canonical spelling, reads it
  by name and type (`CommandView::integer`, `value`, `flag`,
  `positional`) and checks only what it alone can know. Never parse or
  validate a declared argument in a plugin instead, or add an
  accept-anything path.
- A new command adds its `"<topic> <action>"` entry to `URLEventHandler`'s
  table and `docs/commands.md`, and a new topic its category in
  `URLEventHandler.topicsByCategory` (`mise run build:schema` rewrites the
  inspector's `topic-categories.json`); one that
  asks the focused app for something marks `URLCommand.sourceCommand`, whose
  words are its argv tail. `CommandGrammarTests` and the guardrail enforce
  the grammar.
- Plugin Apple Events use typed `host.ae` operations with fixed host
  templates and escaped literal data. Never accept plugin script source or
  treat lexical source inspection as a sandbox boundary. Check each operation's
  actual app target against its declared `apple_events_targets`.
- Validate plugin wire changes across Swift and Rust. The Protocol v1 contract
  lives in `protocol/v1.json` and `protocol/conformance.json`, compiled by
  `mise run build:protocol` into `protocol/ir.json`,
  `Sources/flash/Plugins/Generated/ProtocolV1.swift`, and
  `Plugins/sdk/flash-plugin/src/generated.rs`. Both ends (`PluginSchemaTests`
  in Swift, `src/conformance.rs` and `probe` in Rust) validate all framing,
  `FLASH_PLUGIN_SOCK` + `LOCAL_PEERPID` peer authentication, and the
  bit-for-bit conformance corpus (16 valid + 15 invalid 16-byte framing
  vectors and 7 direct binary payload vectors). A wire bug gets a
  failing vector or test there before its fix; domain behaviour gets a unit test
  in `Plugins/<id>`. Zero `unsafe` Rust code is allowed anywhere in `Plugins/`
  (enforced by `[workspace.lints.rust] unsafe_code = "forbid"`, `[lints]
  workspace = true`, `mise run test:plugins`, and `mise run guardrails`).
- Keep plugin transport frames protocol-only and bound encoded bytes, queue
  admission, requests and shutdown. Catalog publishing is incremental:
  `CatalogTable` tracks item hashes and emits `state_set` on first publish (or
  large diffs) and `state_patch` deltas afterwards on key `catalog:<source>`,
  while volatile and static rows stay in separate sources; the host decodes
  catalogs on a per-plugin queue carrying no replies. A manifest's sources are
  all pushed or all live (`sources[].live`): live rows are pulled with
  `items.query` while a query is scoped to them and never enter the catalog
  store. Fast commit-time target revalidation uses `hints.validate` and falls
  back to `hints.collect` only on `reply_unhandled`. Plugins pre-gate `log`
  frames atomically against the host's `log_level` (sent in `plugin.mount` and
  `core:log_level.changed`) and filter events host-side via `sub`. Third-party
  GitHub refs require a full pinned commit. Capabilities default-deny sensitive
  surfaces (`host.open`, `host.fetch`, `host.app`, `host.ax` columnar,
  `host.ae`, `host.wifi`, `host.power`, `host.process_table`, `host.hardware`),
  enforced strictly per plugin; explicit plugin settings carry credentials
  (delivered via `plugin.mount` and `core:config.changed`, never via
  environment variables or inspector-visible values). Packaged official plugins
  come only from the app bundle, never the working directory. Required
  sandboxes fail closed; every executable plugin runs in its own isolated OS
  process (carving out `(allow system-socket (socket-domain AF_UNIX))` and
  `(allow network-outbound (remote unix-socket (literal "<path>")))` for its
  one-shot `FLASH_PLUGIN_SOCK` alone), while `ManifestIndexCache` (binary
  PropertyList with `FLMC` v1 header) avoids re-parsing unchanged manifests
  across launches and `BinaryMetadataReader` verifies embedded `FLSHMETA` v1
  manifests when `manifest.json` is absent.
  Host fetches validate every redirect and bound bytes while receiving, not
  after buffering the response.
- Clipboard history belongs to the Seatbelt-sandboxed `clipboard` plugin
  (`clipboard_read` + `clipboard_write` capabilities, `core:clipboard.changed`,
  `host.clipboard`, `clipboard.history.v1`, `[plugins.clipboard] history_size`);
  pasteboard capture (`ClipboardMonitor`/`ClipboardCapture`, stripping concealed
  and transient items before emitting), restore (`ClipboardRestore`), and text
  registers (`RegisterStore` / `RegisterFlashlightSource`) stay in core; app
  marks belong to the Seatbelt-sandboxed `marks` plugin (`windows` capability,
  `$FLASH_PLUGIN_DATA_DIR/marks.json`). Keep their command, help and privacy
  surfaces in sync, and migrate stored data (`ClipboardHistoryMigration`) when
  changing its path.
- Seatbelt rule order never carries an exception: one operation's last
  matching filtered rule wins, and a wildcard operation (`file*`) never
  overrides a specific one. `PluginSandbox.q()` escapes backslashes and quotes
  and strips control characters; `sandbox.mach` accepts only validated
  `[A-Za-z0-9._-]+` service names. Sandboxed plugins default-deny reads under
  `$HOME` except explicit carved-out plugin root, own data dir, and validated
  `sandbox.fs_read` / `sandbox.fs_read_settings` paths; an un-reopenable
  `secretsReadDeny` after the home rule always blocks `~/.ssh`, `~/.aws`,
  `~/.config/gh`, `~/.gnupg`, `~/.kube`, `~/.docker`, `~/.netrc`, `~/.npmrc`,
  `~/.pypirc`, `~/.claude`, `~/.grok`, `~/.codex`, `~/Library/Keychains`,
  `~/Library/Application Support/Flash` (outside own data dir), and
  `~/.config/flash/flash.toml`. `network` profiles also deny TCP loopback
  (`localhost:*`) alongside `residentSocketDeny`. Carve permitted children out
  of the deny, write a bounding deny after its allow, canonicalize symlinked
  paths, and retain secret-read denies. Plugin `mappings` may only invoke typed
  Flash commands (never `.shellCommand`), third-party plugins never widen
  `browser_engines`, and `host.ax` / `host.app(post_keys)` refuse Flash's own
  PID and sensitive/credential apps.
  `(deny default)` leaves `process-info*` open:
  `PluginSandbox.processInfoRules` denies other processes by target and by
  each operation's name (the wildcard misses `csops`), the same for every
  plugin process. Never open one, by capability or by manifest key: macOS
  extends `proc_pidinfo` on a process to its `sysctl` nodes, arguments and
  environment included.
  `sysctl-read` is `PluginSandbox.sysctlRules`' allow-list, never a blanket
  allow or a `kern.` or `net.` prefix; a new node needs a measured reader
  ([profile invariants](docs/plugin-protocol.md#seatbelt-profile-invariants)).
  Local socket connections beyond the plugin's one-shot `FLASH_PLUGIN_SOCK`
  socket require network capability. Do not widen the sandbox
  to host credentialed network CLIs that require the subprocess shape.
  Bundled plugins hold no `network` capability and no HTTPS client: a
  download goes through `host.fetch`, allowed by manifest `fetch_urls` or
  `fetch_settings` within `fetch_limits`
  ([trust boundaries](docs/architecture.md#trust-boundaries)).
- Standards ([docs/standards.md](docs/standards.md)): what Flash defines uses
  exactly one modern standard; what it consumes from other tools is accepted
  as they write it. Never add a parallel format or second spelling of a Flash
  setting; record a new decision there. Config keys feed `ConfigSchema`: run
  `mise run build:schema` after changing keys or defaults.
- Config validation is driven by declarative `ConfigField` / `ConfigSpecs`
  descriptors and shared by all layers; `ConfigLoader.load` starts from
  parity-tested Swift defaults without parsing `config.default.toml` at
  runtime. Preserve authored values and derive only after overrides. Only
  executable/working-directory fields receive path resolution; argv tails stay
  opaque. Update whole-section default parity tests.
- `[app] keyboard_layout` is the input source that reads a keypress;
  `[keyboard] layout` is the logical layout for hint positions, the mouse
  grid, bisect, pointer movement and derived HYPER arrows. Do not merge the
  two. With `hints.keys` still the bundled default, a non-QWERTY layout's hint
  alphabet is that layout's letters, so the file does not also set
  `hints.keys`. HYPER arrows are the physical QWERTY ESDF positions, spelled
  as that layout types them
  ([logical layout](docs/configuration.md#logical-layout)).
- NORMAL defaults and bundled plugin mappings bind keys to commands, never to
  raw chords: none uses `key send`, which stays a user escape hatch (a test
  enforces it). A command that asks the focused app for something resolves in
  its context: a source that performs it (a plugin's core `commands[]` entries,
  the AX tab strip), else the winning plugin `bindings` entry, keyed by the
  command line (chord, sequence, menu item or `false`), else nothing;
  terminals never receive a chord they would type. App knowledge — conventions
  included — is plugin `bindings` data (`defaults` carries the macOS ones),
  never host chords or conditionals; a guardrail rejects `kVK_` chord
  synthesis outside the binding dispatcher and the retired action vocabulary
  anywhere.
- `move` resolves by the cached `FocusRegion` (`FocusRegionTracker`, re-read
  off the main loop on each focus change, never AX on the keypress;
  [the table](docs/normal-mode.md#arrows-or-scrolling)); every `move` in a
  terminal is a `scroll`. Vertical scrolls send configurable line-based wheel
  events system-wide, without AX fallback.
- Editable focus alone never makes text: `TextScope`
  (`isActive(for:pid:element:)`, the one text-or-page predicate) is an engaged
  element identity, set and ended only by the transitions
  [the focus region](docs/input-internals.md#the-focus-region) lists. NORMAL's
  table follows the engagement, never a focus reading. While engaged,
  `[mode.text.mappings]` is read before NORMAL's; its `cursor` motions are
  computed off the main loop and set through `AXSelectedTextRange`, the app's
  binding only where it gives no text.
- Flash never writes text through AX (`AXSelectedText`, `AXValue`): it sets
  the caret or the selection, reads it back, then uses the app's own keys.
  VISUAL (`VisualSession`) selects the same way and its operators are the
  app's Copy and paste; Flash writes a named register from the text it read.
  VISUAL ends in NORMAL, and whenever the focused field or app changes or a
  click lands ([VISUAL](docs/visual-mode.md#how-flash-does-it)). Keep guides
  in sync.
- Every centred alert is one `StatusAlert` drawn by `displayAlert`: a message,
  a title over a value, or a confirmation. A destructive command asks through
  it — `alert confirm` wraps a command line, and a plugin declares `confirm`
  on a `commands[]` entry (its own command, or a core one it performs) or on
  a row — as a hint-session phase that owns the keyboard in every mode.
  Plugins never post their own prompt: NORMAL capture would swallow the
  answer. Only a `y` marks a perform `confirmed`, and a host action that
  needs consent claims it through `PluginHostRequestScope`
  ([confirmation](docs/plugin-protocol.md#confirmation)).
- Telemetry ([telemetry](docs/telemetry.md)): the Seatbelt-sandboxed `telemetry`
  plugin (`Plugins/telemetry`, `network_listen` capability,
  `sandbox.loopback_listen_port_setting`, `telemetry.v1`) decodes pure
  OTLP/JSON (`application/json`) off main into its bounded, memory-only store;
  `#{flash.otel…}` values wake only the surfaces reading that metric. Instrument
  core through `FlashTelemetry` (a lock and an append, content-free attributes:
  never keys, bundle ids, titles or typed text); exports send OTLP/JSON on
  `PollScheduler`, carry explicit-only headers and never target the receiver.
- Every host event goes out once through `AppDelegate.emitHostEvent`, to the
  plugins whose `listen` / `sub` rules admit it, the `[monitors]` whose `event`
  does and the socket clients subscribed to it (`IPCEventHub`): one catalog
  (`PluginProtocol.hostEvents`, `protocol/v1.json`, the Rust SDK's `host_events`,
  `docs/schema/ipc/event.schema.json`) and one fan-out. A new wire event joins
  all four (`HostEvent.isStreamed` says whether clients get it); an OS source
  runs only while `hostEventHasSubscriber` says something listens. IPC wire
  changes update `IPCProtocol`, the schemas and `docs/ipc-protocol.md`
  together, with `IPCSchemaTests` validating real encoded messages; a breaking
  one bumps `IPCProtocol.version`, no shims.
- NORMAL's `.` and macros (`MacroState`) record dispatched commands, a
  natively fired chord included, and submitted command lines, never keys.
  `:!` and `:normal` are grammar resolutions, so the CLI runs them too.
- Log events as `[area] event` with values in `fields`, at the level
  [observability](docs/observability.md#levels-and-names) defines; no warn or
  error storms from a persisting condition. Log diagnostics through the serial
  log writer. XCTest disk logging uses only temporary destinations. Never
  capture a handle that rotation can invalidate.
- Test runs never cover the user's screen or take their keyboard
  ([test runs](docs/architecture.md#test-runs-and-the-live-desktop)):
  `TestWindowHygiene` makes every window the suite orders in transparent,
  refuses `makeKey`, and fails a test that leaves one drawn or makes one key.
  Test the logic a key window would run, never `becomeKey()` itself. Flash
  activates itself and changes its activation policy only through
  `AppActivation`, inert under XCTest (guardrail-enforced). Fake-display
  recovery tests inject application discovery; they must never enumerate or
  move the user's real windows.
- Keep this guide actionable and concise; explanations belong in `docs/`.
  Browser help routes, runtime data, and the single-file UI build are
  documented in `docs/help-internals.md`; rebuild the committed inspector
  resource after frontend edits (`mise run build:inspector`). Resumption notes
  belong in transient `.handouts/`, never external memory. Static unused-code
  reports need caller/protocol/dynamic-dispatch review before deletion;
  app-layer declarations can still have runtime consumers.
- `docs/privacy.md` is the public inventory of permission prompts, network
  destinations, stored data, and unsandboxed plugins. Update it in the same
  change that alters any of them, and keep README privacy claims true.
- Browser fixture-collector captures (`Tests/BrowserSnapshots/**/collected-*`)
  are real browsing sessions: keep them local and gitignored. Guardrails reject
  tracked ones.

## Deliberately maintained infrastructure

Extend these implementations instead of replacing them with dependencies:

- `Flashlight/FuzzyMatcher.swift` and `CandidateFinder.swift`: tuned alias/title,
  frecency, short-query mask and top-K ranking contracts.
- `Hints/HintAssigner.swift`: fixed eight-entry, single-writer LRU.
- `Flashlight/FrecencyStore.swift`: ranking-contract decay math.
- `Diagnostics/DebugServer.swift`: loopback HTTP/SSE without a web framework.
- `FlashBrowserTestSupport/MarionetteClient.swift`: Firefox-specific framing and
  reconnect behavior.
- `Input/HotkeySyntax.swift`, `Input/Shortcut.swift`, `Commands/CommandArguments.swift`:
  Flash's key DSL and `<topic> <action>` argv grammar.

A dependency exception needs a concrete unsupported requirement; surface it
before replacing these implementations.

## Build, verify and deploy

Keep exact tool pins and the cross-platform `mise.lock` together. Rust target
installation belongs in `mise.toml`; application builds must retain frozen
lockfile flags. Xcode and browser GUI fixtures are the system prerequisites.

Run inside the current bonsai worktree. Prefix shell commands with `rtk`.
mise is the single developer environment: call `mise run <task>`, never the
`Scripts/` implementations or the toolchain commands they wrap. No Makefile,
justfile, Taskfile or wrapper script: a new entry point is a described task in
`mise.toml` (guardrail-enforced). `mise tasks ls` lists the tasks;
[development](docs/development.md#tasks) describes each one.
Release plugins stage under `build/plugin-release`; never replace binaries in
the live dev plugin tree while building a release. Release assembly copies
declared outputs and validates the complete bundle, including dependency
notices. See [release validation](docs/release.md).
A fresh checkout runs `mise run setup`; the build, install, test and
integration tasks bootstrap Ghostty themselves.

Required checks for relevant changes:

```sh
rtk proxy mise run check
```

It runs `fmt`, `lint`, `guardrails`, `test:plugins` and `test`, in order.
Changes to `docs/` or `Inspector/` also run `rtk proxy mise run build:site`
(the published manual and its link check) and
`rtk proxy mise run test:inspector` (lint, type check, unit tests);
`rtk proxy mise run fmt:inspector` formats `Inspector/` first.

The plugin gate (`mise run test:plugins`) has three lanes over the unified
`Plugins/Cargo.toml` workspace (shared `Plugins/Cargo.lock`,
`[workspace.lints.rust] unsafe_code = "forbid"`, `plugin-dev` and `release`
profiles with `panic = "abort"`, covering
`Plugins/sdk/{flash-plugin,flash-plugin-macros,probe}`,
`Plugins/crates/{flash-ai-common,flash-app-items-common,flash-browser-common,flash-terminal-common}`,
and the 36 standalone Rust plugin binaries): `lint` (workspace crate agreement +
zero-`unsafe` check +
`cargo fmt --all --check` + `cargo clippy --workspace --all-targets
--all-features --locked -- -D warnings`), `units` (plugin-publication +
workspace agreement tests + `cargo test --workspace --all-features --locked`)
and `build` (a dev build of `flash-plugin-probe` and all 36
`flash-plugin-<id>` standalone binaries). Use targeted lanes during development
(`mise run test:plugins -- --lane units`); run every lane before finishing.
Run `mise run build:protocol` after editing `protocol/v1.json` and
`mise run build:emojis` after editing `Resources/emojis/`.
Status-language changes also run `mise run test:status-format` against the
pinned tmux baseline.

Every verified app-code iteration ends with `mise run install:dev` and a local
commit; do not push unless explicitly asked. The installed resident does not
use `.build` directly. Use the commit skill, stage explicit paths only, and
never `git add -A` because the maintainer may edit concurrently. Do not add any
agent/tool attribution. Branches created for work use `ab/<kebab-case-slug>`.
Bonsai alone manages worktree lifecycle.

After installation, verify one resident under `/Applications/Flash 🧪.app` and
that `flash hints dismiss` dispatches. `flash resident quit` quits it. Changes to
hint discovery/commit should run the signed native, browser and Electron fixtures:

```sh
rtk proxy mise run test:integration   # native, browser, then Electron
```

The integration tasks own their fixture processes and cleanup. Native/Electron
oracles verify real host clicks; the browser oracle compares AX targets with
reference DOM markers. The no-tap key-window fallback may dismiss native menus.
Resident native probes require `debug.http_inspector_enabled = true`; restore
the original setting after verification.
GUI probes require an unlocked console session. Check session state before
sending test input and after unexpected delivery failures. While locked,
Workspace lookups may be empty and AX window references may resolve to the app;
neither those results nor missing input events establish an application bug.
Type-checking and pure tests do not verify the visible overlay: report any
remaining manual verification honestly.
CI runs the tests clamped to utility QoS on slower runners: reproduce a
CI-only failure with `taskpolicy -c utility mise run test`
([development](docs/development.md#tasks)).
