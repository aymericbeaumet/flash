# Runtime ownership and determinism

Flash is one resident macOS application. Its executable also implements the
CLI: `FlashCLI` connects socket-first to the running resident's Unix domain
socket (`IPCServer`, [IPC protocol](ipc-protocol.md)) before loading plugin
manifests and pipelines `hello` + `request` in one round trip; no arguments
start the resident.

The resident resolves the command words with the command line's resolver and
revision-cached `CommandLineInventory` and runs them through its one runner
(`AppDelegate.runInvocation`), then replies with the result as JSON: output,
status (the CLI's exit code) and message. `flash config check` spelled out
never leaves the CLI, and an abbreviated one comes back from the resident to
run there; `flash events watch` subscribes on the same connection.

With no resident running, the CLI opens the app bundle it lives in through
Launch Services and waits for the socket (`ResidentConnector`). Configured
mappings resolve exact words through the same command definitions and dispatch
in-process. Configuration loads from parity-tested Swift defaults using
declarative `ConfigField` / `ConfigSpecs` descriptors without parsing
`config.default.toml` at runtime. Other mapping executables receive an argv
array.

## What starts at launch

Flash is built from **composable lazy runtime modules** (`FlashModuleID`,
solved purely from the active configuration by `ModuleDemand` and reconciled by
`ModuleRegistry` in `Sources/flash/Bootstrap/FlashModules.swift`). Every
subsystem stays completely dormant until your configuration demands it or a CLI
command wakes it on demand — inspect live active vs. dormant modules with
`flash resident status`:

| Module (`FlashModuleID`) | Activated when | Stays dormant when absent |
| --- | --- | --- |
| `hints` | Any hint/mouse/scroll-target mapping or NORMAL mode | Zero `AppMonitor` AX observers or prepared-model walks |
| `normal_mode` | `mode normal` / `mode leave` mapping or custom `[mode.layers.*]` | Pure hotkey/dictation/bar resident without modal capture |
| `dictation` | `[dictation] enabled = true` or a `dictate` mapping | Zero CoreML model loads, zero microphone access, zero Ollama warmups |
| `status_bar` | `[statusbar] enabled = true`, custom `[popup.*]`, or popup/status mapping | No bar window, no clock ticks, native menu bar untouched |
| `widgets` | Any enabled `[widgets.<name>]` | Zero `WidgetWindow`s |
| `flashlight` | NORMAL mode or a `flashlight`/`command`/`menu choose` mapping | No app-directory kqueue scan or catalog warming |
| `clipboard` | `flashlight` active or `clipboard` mapping (with the `clipboard` plugin enabled) | No 500 ms pasteboard polling |
| `plugins` | Any active module, template, monitor, third-party entry, or plugin mapping needs plugins | Zero out-of-process plugin spawns |
| `monitors` | User-customized `[monitors.*]`, built-in monitors under NORMAL mode, or `monitors show` mapping | Zero monitor evaluations or background `sysinfo` sampling |

A minimal configuration (such as dictation-only or hints-only) therefore starts
only the resident shell (`IPCServer` Unix socket, `KeyboardCaptureTap`,
configured Carbon hotkeys, and the Dock Mission Control observer) plus the
exact modules demanded.

When `plugins` is active, declarative data packs (`defaults`, `emojis` via
`sources[].catalog_file`) load with zero child processes. All thirty-four
executable official Rust plugins compile as independent standalone
zero-`unsafe` binaries (`#[flash_plugin::main]` / `#[flash_plugin::commands]`,
`[workspace.lints.rust] unsafe_code = "forbid"`, `panic = "abort"`, declared
with `"binary": "flash-plugin-<id>"` in `manifest.json` and embedding verified
`FLSHMETA` v1 binary metadata).

Each plugin runs in its own OS process over a one-shot mode-`0600` `AF_UNIX`
Protocol v1 binary socket (`FLASH_PLUGIN_SOCK`, authenticated via
`LOCAL_PEERPID`). They are Seatbelt-sandboxed by default (`answers`,
`caffeinate`, `calendar`, `chromium`, `contacts`, `feed`, `firefox`, `media`,
`menus`, `notes`, `processes`, `reminders`, `safari`, `searchproviders`,
`shortcuts`, `snippets`, `sysinfo`, `system`, `webai`) or explicitly
`"sandbox": false` (`antigravity`, `claude`, `codex`, `grok`, `kitty`,
`monitors`, `screenshot`, `startup`, `tmux`, `wezterm`).

`ManifestIndexCache` (binary PropertyList with `FLMC` v1 header) caches parsed
plugin manifests by `(path, mtime, ctime, size, inode)` so unchanged manifests
do not re-parse across launches, while `BinaryMetadataReader` falls back to
embedded `FLSHMETA` v1 binary metadata when `manifest.json` is absent.
Third-party Rust crates compile via `RustPluginBuilder`
(`cargo build --release --locked`, audited with `/usr/bin/otool -L` to allow
only `/System/Library/` and `/usr/lib/`, and SHA-256 pinned), and prebuilt
executables use the same isolated per-plugin `"binary"` model.

A status-only plugin runs while a configured surface reads one of its
segments; a command- or live-source-only plugin starts on first `perform` or
`items.query`; a manifest without `binary` never spawns. A mapping that runs a
plugin command prewarms that plugin ten seconds after reconcile ([warm
plugins](plugin-performance.md#process-creation-and-warm-plugins)).

Always-on resident infrastructure (minimal baseline across every configuration):

| Component | Why it is eager | Cost |
| --- | --- | --- |
| `KeyboardCaptureTap` | The swallow decision must exist before the first mapped key; the no-tap fallback is slower | One session tap on main (fixed 128-bit `KeyCodeBitset`, 2048-bit `MappingChordBitset`, AOT `KeyTrie`, tap-active Carbon suppression, `.flagsChanged` active strictly while `window switch` is open), plus the 2 s secure-input probe |
| `IPCServer` socket | `flash <command>` and scripts must reach the resident without starting anything | One Unix domain socket and an accept source, idle until a client connects; no timer |
| Dock view observer (`SystemSurfaceController`) | `missioncontrol hide` must know a view that opened before it ran, which only an observer installed before that has seen; `f` labels Mission Control and NORMAL lets its unmapped keys reach the Dock from the same reports | One AXObserver on the Dock for four notifications it posts only as Mission Control, App Exposé or Show Desktop opens or closes |

Demand-loaded subsystems (active only when their `FlashModule` is demanded):

| Component | Demanding module(s) | Cost while active |
| --- | --- | --- |
| `AppMonitor` AX observer & prepared model | `hints`, `normal_mode` | One AXObserver per focused app, 2-tier parallel walk per focus change, 4-app prepared-model LRU, stale-while-revalidate on AX churn |
| Unified AX window catalog (`WindowLayoutManager`) | `hints`, `normal_mode`, `flashlight`, `tiling` | Single prepared AX window store serving directional focus, Universal Switcher (`window switch`), `@windows`, display recovery, and tiling (`kAXWindows` + batched window reads on the navigation-build queue) |
| `ApplicationSource`, frecency, command history & `ClipboardMonitor` | `flashlight`, `clipboard` | Installed-apps kqueue scan, command/frecency files, 500 ms pasteboard watcher emitting `core:clipboard.changed` to the sandboxed `clipboard` plugin |
| `DictationController` & `DictationPipeline` | `dictation` | CoreML `ParakeetUltraSTT` + `SileroVAD` prewarmed in background; CoreAudio mic opened only during active recording |
| `PluginManager` & `PluginProcess` | `plugins` | Zero-process declarative data packs (`PluginDataPack`) + isolated standalone plugin binaries over one-shot `AF_UNIX` Protocol v1 binary sockets (`FLASH_PLUGIN_SOCK`; zero spawn for dormant plugins) |
| Built-in monitors (`battery`, `disk`, `memory`, `plugin_errors`, `plugin_spawn`) | `monitors` | Evaluated beside the status controller; `enabled = false` drops any monitor individually |

## Source layout and boundaries

The Swift package is organized into clean capability contracts, provider
implementations, and vertical feature domains:

- **`Sources/FlashCore/Capabilities/`:** pure, testable capability protocols
  (`CapabilityProvider`, `OCRProvider`, `STTProvider`, `VADProvider`,
  `LLMProvider`) plus immutable target/candidate values, visible-region
  finalization, `ScreenSpace`, `EditableTextClassifier`, and `TextMotion`.
- **`Sources/FlashProviders/`:** concrete hardware-accelerated and OS
  implementations with zero UI coupling:
  - `Accessibility/` (`AccessibilityProvider`, `BigramTextCollector`,
    `TerminalAXLinkExtractor`)
  - `OCR/` (`AppleVisionOCR`, `OCRHintSource`, `OCRLinkExtractor`)
  - `STT/` (`ParakeetUltraSTT`, `SileroVAD`, `DictationPipeline`)
- **`Sources/flash/`** (mirrored one-to-one under `Tests/FlashTests/`): vertical
  feature domains — `Bootstrap`, `Commands`, `Config`, `Diagnostics`,
  `Dictation`, `Flashlight`, `Hints`, `Input`, `Overlay`, `Plugins`,
  `StatusBar`, and `Windows`.
- **`Plugins/sdk/`:** zero-`unsafe` Rust plugin SDK workspace crates —
  `flash-plugin`, `flash-plugin-macros` (`#[flash_plugin::main]`,
  `#[flash_plugin::commands]`), and `probe`.

## Boundaries

| Owner | Responsibility |
| --- | --- |
| `FlashCore` | Capability protocols (`CapabilityProvider`, `OCRProvider`, `STTProvider`, `VADProvider`, `LLMProvider`, `DictationPostProcessor`), source/evaluator protocols, immutable target/candidate values, visible-region finalization |
| `FlashProviders` | Universal Accessibility discovery (`TerminalAXLinkExtractor` included), local `AppleVisionOCR` / `OCRHintSource`, and CoreML `ParakeetUltraSTT` + `SileroVAD` + `DictationPipeline` |
| `ModuleDemand` / `ModuleRegistry` | Pure demand solver from `Config` to active `FlashModuleID`s and on-demand wakeups for CLI/IPC invocations (`Sources/flash/Bootstrap/FlashModules.swift`) |
| `AppMonitor` | Focus observation, provider selection, complete prepared models, Stage A/B visibility & occlusion, scroll-start/scroll-end invalidation, and refresh scheduling |
| `ModeStore` / `ModeReducer` | Serialized mode transitions and ordered effects |
| `ActivationLifecycle` | Discovery, delayed commit, active gesture, hover-then-rehint (`HoverRehintTracker`), and replacement ownership |
| `HintSession` | Hint/search/bigram/pointer/switcher/confirmation interaction state and reset; live `/` search pivot; `MouseGrid.Navigation` |
| `KeyboardLayoutMonitor` | `[app] keyboard_layout`'s reference table, rebuilt on input-source changes and config loads |
| `CandidateFinderSession` | Catalog, query, source context, `Cmd+1..9` quick pick, app icons (`FlashlightIconCache`), and selection; AOT `ScoringByteSlab` + per-field `UInt64` masks + streaming Top-K min-heap ranking |
| `HostPromptInput` | `PollScheduler`-driven generic `host.input` (`borrow_paste_and_submit`) primitive delivering plugin prompts into desktop composers (clipboard save/restore, optional new-chat shortcut, paste, optional Return) without exposing clipboard reads to plugins |
| `DictationController` / `DictationAudioCapture` | Toggle dictation lifecycle, prioritized non-mutating CoreAudio capture, inline mode-pill swap (`NORMAL` → `● 0:04` → `✦ …`, fixed width / active mode color) with `#{flash.dictation}` token and `dictationLayer` overlay pill fallback, `PasteboardSnapshot` transient paste, and direct Flashlight insertion |
| `CandidateLiveQuery` | Generation-scoped live results, separate from warmed catalog rows |
| `HostAppItems` | Notes, Reminders and Contacts provider behind `host.app_items` (`app_items` capability + manifest `app_items_kinds`, used by sandboxed `notes`, `reminders`, `contacts`). Each app has its own serial read queue; only an explicit scoped query or `refresh` asks macOS under `servesUser`, and Notes reads require the app to be running |
| `HostCalendarEvents` | EventKit provider behind `host.calendar` (`calendar` capability, used by sandboxed `calendar`): access checks, prompts, 14-day window reads on one serial queue (stripping raw notes to `notes_links`), and `calendar`-capability-gated `core:calendar.changed` bursts from `EKEventStoreChanged` |
| `AppleScriptRunner` | Persistent serialized OSA worker in process with bounded LRU script caching (no per-call 8 MiB thread spawn or recompilation). At most eight background workers wait or run; admission and Apple Events share the caller's deadline; a timed-out caller never releases a live component; callers stay off main |
| `ClipboardMonitor` / `RegisterFlashlightSource` / `Plugins/clipboard` | Host pasteboard capture (`ClipboardMonitor` / `ClipboardCapture`, stripping concealed and transient entries and staging images directly into `Plugins/clipboard/images/`), host restore (`ClipboardRestore` via `host.clipboard`), core named Vim registers (`RegisterFlashlightSource`), and the Seatbelt-sandboxed `clipboard` plugin owning persistence, pins, `!clip` / `@clipboard` pushed rows, and `clipboard.history.v1` |
| `FileSearchSource` / `SpotlightNameSearch` | `!f` and `@files`: one in-process Spotlight name query at a time on its own run-loop thread, superseded by the next request, stopped at 200 results or the live-query deadline |
| `SystemSurfaceController` | `desktop`, `missioncontrol`, `appwindows`, `launchpad`, `notificationcenter`, `controlcenter` and the gestures and Hyper+3 that toggle them: one serial queue running one request at a time, the Dock's view from its own reports, the only `CoreDockSendNotification` caller |
| `WindowLayoutManager` / `HostWindows` / `MovementHistory` | Unified prepared AX window store serving directional focus, Universal Switcher (with hold-to-cycle & `Cmd+1..9`), `@windows`, display recovery, unified `[[window_rules]]`, and the `host.windows` HAL (opaque `window_id` table + crash-safe parked-window auto-unpark backing the sandboxed `tiling`, `scratchpad`, and `marks` plugins); window-distinguishing `ctrl+o`/`ctrl+i` jump-list |
| `ActionDispatcher` | Host mouse synthesis and completion of every owned gesture; the one held mouse button behind HOLD (`mouse button`, pointer mode's `v`) and smooth-scroll steps |
| `PluginManager` / `ManifestIndexCache` / `BinaryMetadataReader` / `RustPluginBuilder` / `PluginProcess` / `PluginDataPack` / `StaticCatalogLoader` | Binary PropertyList (`FLMC` v1) manifest caching and verified `FLSHMETA` v1 embedded binary metadata reading, third-party Rust crate compilation and `otool -L` dylib auditing, unified `ManagedPlugin` (`Sources/flash/Plugins/ManagedPlugin.swift`) dispatch across zero-process declarative data packs (`defaults`, `emojis` via `sources[].catalog_file`) and isolated standalone `"binary"` child processes (official zero-`unsafe` Rust binaries and third-party executables); one-shot `FLASH_PLUGIN_SOCK` (`LOCAL_PEERPID`) Protocol v1 16-byte direct binary transport (scatter-gather `writev`) and capability-gated `host.*` RPCs (`HostPowerAssertions`, `HostProcessTable`, `HostProcessSignals`, `HostHardwareMetrics`, `HostSystemActions`, `CoreAudioDevices`, `HostAppItems`, `HostCalendarEvents`, `AXBroker`, `AppleScriptRunner`, `PluginHostFetch`, `HostPromptInput`) |
| `FlashStatusBarController` | Evaluation of the bar and desktop widgets (with AOT-compiled `StatusFormat` static styles, regexes and strftime chunks; closed popups evaluated on demand), background template dependency watching + `host.status_eval` for value monitors, retained CoreText lane painting (`StatusRunPaintLayer`), direct `TerminalPreviewBuffer` hover previews, unified `ManagedSubprocess` jobs, and one `PollScheduler` deadline |
| `Plugins/monitors` | `[monitors.<name>]` threshold and event monitoring: pure rise-only alert state machines (`unknown`/`ok`/`warning`/`error`, per-level 5-minute cooldown), host-event glob/app/USB/idle/clock matching, sequential `run` steps with private `0600` `monitor-runs.json` cooldown ledger, and `monitors.v1` / `monitors:snapshot` / `monitors:triggered` driving Inspector `/monitors`, `host.alert`, `host.notify`, and `host.command` ([monitors](monitors.md)) |
| `WidgetController` / `WidgetWindow` | One click-through desktop-level window per enabled widget per display, placed in the Flash-usable frame; occlusion reported back so a covered widget stops refreshing |
| `IPCServer` / `IPCEventHub` | The resident's Unix domain socket: the CLI's requests into `runInvocation`, and the host events its subscribers asked for ([IPC protocol](ipc-protocol.md)) |
| `IPCClient` / `ResidentConnector` | The CLI's end: socket-first connect with 1-RT pipelined `hello` + `request`, launching the bundle through Launch Services when no resident runs and waiting for the socket on a directory kqueue |
| `DebugServer` | The help and inspector HTTP server: one loopback listener, on demand or with `[debug] http_inspector_enabled` |
| `TelemetryCoordinator` / `Plugins/telemetry` | The opt-in OTLP/HTTP JSON receiver and in-memory telemetry store run inside the Seatbelt-sandboxed `telemetry` plugin (`network_listen` capability bound strictly to `127.0.0.1:<port>`, zero outbound network), pushing `telemetry:state` and observed `telemetry:values` raw state to the host (`TelemetryPluginBridge`) for zero-IPC `#{flash.otel…}` bar/monitor reads and serving `GET /api/telemetry` via internal `telemetry.v1` ([telemetry](telemetry.md)) |
| `UpdateController` | `[app] updates` and the `updates` commands: the GitHub release check, the download verified against GitHub's SHA-256 digest and the bundle's code signature, the staged bundle under `Updates/`, and the one `RENAME_SWAP` that installs it, on its own serial queue; the resident relaunches into a process that waits for the resident lock ([updates](updates.md)) |
| `Plugins/startup` | [`[startup] run`](config:startup.run): executed on demand once per launch (`startup.v1` `run_at_launch`) and on `flash startup run`, running each command in order inside its own process group (`host.command` for typed Flash verbs), continuing past failures, one run at a time ([startup commands](startup.md)) |
| `TelemetryRecorder` / `TelemetryExporter` | Flash's own metrics, logs and spans (`FlashTelemetry`), aggregated under one lock and sent to the configured OTLP/HTTP endpoint from the exporter's queue |

An asynchronous operation captures an ownership token before dispatch.
Completion must validate that token before mutating shared state, and again
after additional asynchronous preparation. Cancellation invalidates ownership
before cancelling resources. Resource completion and permission to apply an
outcome are distinct: an obsolete gesture must still post its mouse-up even
though its outcome is ignored.

Ownership is a lifetime, not a PID or reused object: prepared-model walks
carry rebuild tickets, queued AX events retain revocable observer contexts,
host RPC queue hops carry the requesting child transport's scope, and terminal
publications carry their process generation. Validate before consuming a
waiter, changing host state or notifying a subscriber. Within one terminal
run, a queued frame must also be at least as new as the snapshot already
displayed.

## Trust boundaries

Flash holds Accessibility, a session keyboard tap and, through the
`screenshot` plugin, Screen Recording, so anything that can steer it borrows
those grants. [SECURITY.md](https://github.com/aymericbeaumet/flash/blob/main/SECURITY.md)
states the policy; this table is where each boundary is enforced. Code that
adds a listener, an opener or a new way for outside text to reach a command
joins it.

| Who | Reaches Flash through | Enforced by |
| --- | --- | --- |
| A program running as you | The IPC socket, `~/.config/flash`, the help token file | Nothing, by design: it already has your account |
| A sandboxed plugin | The IPC socket, which would run commands outside its sandbox | `PluginSandbox.residentSocketDeny`: every sandboxed plugin profile denies connecting into the socket's directory, after every allow |
| Another account or a system daemon | The IPC socket and the loopback listeners | `IPCServer` refuses every peer whose `getpeereid` uid is not the resident's, in a `0700` directory it refuses when it is a link or another account's; `DebugServer` answers its data endpoints only with `HelpAccess`'s token, from a `0600` file it refuses to trust when it is not private; the `telemetry` plugin's OTLP/HTTP receiver refuses senders without `[telemetry.receiver] token` once one is set, and `Doctor.telemetryReceiverCheck` warns when it runs without one while a monitor runs commands from a received metric (`Config.monitorsRunOnReceivedMetrics`) |
| A web page | The help server, via fetch, DNS rebinding or framing | The `Host` check (own host and port only), the cross-site change refusal, the access token, `Cross-Origin-Resource-Policy` and frame headers |
| An out-of-process plugin | Protocol v1 direct binary frames (16-byte fixed header + zero-AST binary payload) over a one-shot `AF_UNIX` socket (`FLASH_PLUGIN_SOCK`, mode `0600`), its manifest (or verified `FLSHMETA` v1 embedded binary metadata) | `LOCAL_PEERPID == childPID` peer verification followed by immediate `unlink()`, zero extra inherited FDs, `otool -L` system-library-only audit for compiled third-party Rust binaries, per-plugin capabilities and isolated per-plugin Seatbelt profiles (with full Hardened Runtime and strict library validation across every binary in the bundle); `host.open` and item `open` effects never accept a `file:` URL, so a plugin cannot have LaunchServices run what it wrote outside its sandbox |
| Local OCR fallback (`AppleVisionOCR`) | Activation-only window pixel buffer (`SCScreenshotManager`) | Strictly macOS 14+, gated on `CGPreflightScreenCaptureAccess()`, blocked under Secure Input and password managers, never run in background refreshes; every `CVPixelBuffer` is released in local scope and never persisted, logged, or transmitted |
| Local dictation (`DictationPipeline` + `polisher` / `ollama` plugins) | CoreAudio microphone input and host-mediated Ollama HTTP cleanup | Microphone opens on demand only during active recording and releases immediately on stop/cancel; audio stays strictly in RAM; `polisher` (zero capabilities) calls `ollama`'s `llm.v1` via `host.service_call`, and `ollama` refuses non-loopback `[plugins.ollama] url` unless `allow_remote = true` while `host.fetch` blocks Flash's own loopback ports |
| A sandboxed plugin | Other processes: their arguments and environment hold tokens | `PluginSandbox.processInfoRules` and `sysctlRules` deny direct kernel reads of every other process in every profile; `HostProcessTable` serves `host.process_table` (`process_table` capability, used by sandboxed `processes` and unsandboxed `tmux`) without ever reading process arguments or environment |
| Text another app controls (titles, app names, AX values, clipboard, feeds, tmux output) | Status values, rows, popups, alerts | Values are escaped (`FlashStatusBarTemplateEngine.escapedLiteral` in the host, `Markup::text` in a plugin) before they reach a format, so they never become a style, a range or a link; every `#[link]` a plugin, source or program did write leaves through the overlay's one `StatusLinkOpener`, which `StatusLinkPolicy` limits to `http`, `https`, `mailto` and `[statusbar] link_schemes` (a refusal logs the scheme alone and reaches `resident doctor`); terminal popups read only `http`/`https` hyperlinks, through the same opener, and ignore clipboard writes (OSC 52); concealed and transient pasteboard types never enter clipboard history |
| A network attacker | Update checks, feeds, plugin downloads | HTTPS, the GitHub digest and code-signature checks of `UpdateController`, full pinned commits for third-party plugins, bounded fetches |

Loopback is not a boundary: every account on the Mac shares it, so a listener
must authenticate its callers. Browser-only signals (`Origin`,
`Sec-Fetch-Site`) stop pages but not local clients. A listener also bounds
what an unauthenticated peer can hold: the help server closes a connection
that has not finished its request within 10 seconds and accepts at most 32
such connections at once.

The IPC socket needs no token, because the kernel names its peer: it holds at
most 32 connections, closes one that has not said `hello` within 5 seconds,
and bounds each connection's line length, requests in flight and unread events
([limits](ipc-protocol.md#limits-and-timeouts)).

No bundled plugin carries an HTTPS client: what `answers`, `feed` and
`searchproviders` download, the host downloads for them through `host.fetch`,
against the manifest's allowlist and limits, and their sandboxes deny the
network. A sandboxed plugin that does open its own connections (the `network`
capability) verifies against roots bundled with it: the platform verifier
needs the trust service and the keychains, and the seatbelt profile denies
both, so it fails every handshake under the sandbox while passing every unit
test outside it.

## Hint activation

Discovery captures focused-app context and a generation. Provider ordering is
priority descending, with stable identity tie-breaking. A provider may fall
through on empty output only when its policy explicitly permits it; sources
are not merged.

Accessibility is the universal provider (augmented with
`TerminalAXLinkExtractor` for visible URLs/paths in non-tmux Terminal.app,
Ghostty, and iTerm2); the `tmux`, `wezterm`, and `kitty` plugins supply
volatile terminal targets (tmux panes/links/tabs safe in copy-mode, zoomed
panes, and popups, plus wrapped URLs, and direct WezTerm and Kitty screen
adapters when tmux is inactive; `hints` with `fallback_on_empty`); and
`OCRHintSource` (`AppleVisionOCR` on Apple Neural Engine) runs strictly as an
activation-only fallback when Accessibility yields chrome-only/thin targets
(`[hints] ocr_fallback = true`) or on explicit `mouse target --ocr`.

Visibility and occlusion filtering runs display/bar/notch clipping, ancestor
viewport clipping, Stage A native/web modal & popover scoping, sliver-free
64-fragment `WindowSnapshot` subtraction, and Stage B 6-worker parallel
pre-display hit-testing (`AXUIElementCopyElementAtPosition`), with physical
scroll-start invalidation dropping stale prepared models before a scrolled
activation can draw stale chips.

Tmux keeps its window catalog and status segments warm from tmux's own
control-mode notifications, through one output-free control client per local
server a user's client is attached to, never from a timer
([plugin performance](plugin-performance.md)). The same client carries the
plugin's local commands, so commands and hint captures never wait on an exec;
only a server without one gets a spawned client.

Tmux discovers pane anchors and every identified link in the visible pane
grids; there is no per-pane link cap. Its executable is resolved once,
including mise shims, so version-manager startup never consumes each hint
query's deadline. Client metadata and pane geometry are queried concurrently
and must agree on the server, session and window identity.

Single-row, mouse-enabled status bars also receive window-tab hints when their
expanded format exposes numeric `range=window|N` or `range=user|N` spans in a
left-aligned row. These indices are bound to live window IDs before
publication. Scrolling lists, other alignments, overflow and multi-row status
layouts omit tab hints; pane and link hints remain available.

Tab selection uses the same host mouse-click path as pane selection. An
activation asks a plugin for its hints without holding the AX queue: the
request leaves, the queue serves other walks, and the reply returns to it to
be finalized and labelled, on the window frame read before the request.

The exclusive chain decides as before: the first provider with targets owns
the context, and only an explicit empty result asks the next. A plugin that is
slow to answer delays its own hints, up to the 500 ms deadline, and no other
app's. A screen-scope walk and a commit revalidating its target still wait on
their queue for the reply.

Letter search in a terminal with no accessibility text asks the same hint
providers for a `text_grid`: tmux answers with this same client grid,
including the status line and each pane-border title, from the same layout
read and captures, with the cell geometry its hints use, and the host lays it
on the same window rectangle without reading any terminal's configuration.

The request is asynchronous; its reply returns to the AX queue and is dropped
unless the search's generation is still current. `f` and `cf` label that
grid's panes, links, window tabs and pane titles; they also label the same
status-bar spans.

### Terminal snapshots

The `tmux` plugin captures only each visible pane's current grid with
`capture-pane -p -e`. It recognizes HTTP(S) OSC 8 links even when their labels
are ordinary words, preserves the destination separately from the label, and
keeps regex URL/path hints outside those spans. Wrapped OSC 8 labels yield one
target per visible row.

SGR and OSC metadata never enter the text-search grid; OSC 52 is ignored and
no captured control sequence is executed. Captures are bounded to 1 MiB per
pane, retained link destinations to 1 MiB, control sequences to 8 KiB and grid
dimensions to 16,384 cells. Malformed controls, tabs whose cell widths are
unknown, ambiguous script ligatures and grids exceeding the captured pane size
reject the read.

Unicode display-cell widths place wide and combining text. Layout is read
again after all panes: a changed server, session, window, pane geometry or
client grid cancels discovery. Commit repeats discovery off the main thread
and matches both the displayed label and actual destination. Copy-mode panes
and zoomed tmux windows decline discovery because the base capture and
ordinary pane layout do not describe their visible grid.

Alacritty geometry uses the attached tmux client's reported cell dimensions
and the captured display scale, accepting both physical-pixel (`scale`) and
logical-point (`1.0`, Alacritty 0.17+) `TIOCGWINSZ` units by validating the
1-cell `window.dynamic_padding` fit beyond `[window.padding]`. The supported
window is undecorated (`window.decorations = "None"`) with
`window.dynamic_padding = true`; padding is centered in physical pixels.

Font metrics are not guessed. Configuration reads are bounded to 256 KiB. A
focused process's unambiguous absolute `--config-file` path is honored;
otherwise its ordinary launch uses Flash's HOME default configuration search
paths. Imports, ambiguous paths containing spaces, unsupported launch
overrides, alternate `XDG_CONFIG_HOME`, missing cell metrics and unsupported
window layouts decline Alacritty discovery.

Launching the GUI with a different unreported environment is outside this
default-HOME contract; use an explicit configuration path. Other terminals
retain their existing window/grid geometry. No terminal output stream is
monitored, and no scrollback history is captured. Window title arguments are
allowed; arguments after `-e`/`--command` belong to the child command and are
never interpreted as Alacritty configuration.

A walk resolves the window it covers once: the frame step keeps the focused
window element (`AppContext.walkedWindow`) and the walk starts there instead
of asking the app for its focused window again, scoping to an active modal
`AXSheet` (preferring visible `AXSheets` entries before direct `AXSheet`
children) when one is open.

`AccessibilityProvider` uses 2-tier attribute batching — reading 7 lightweight
walk attributes first, with an in-process `AXUIElementsForSearchPredicate`
(`AXVisibleOnly: true`, `AXAnyTypeSearchKey`) fast path for browser
`AXWebArea`s that falls back seamlessly to a depth-8 container-chain parallel
`walkRootsFlat` (6 workers, hidden-subtree pruning, container-only
missing-children retry), cooperative abort via `WalkCancellationToken`, and
Tier-2 metadata fetched only for admitted targets.

Hit-test classification (`classifyHitTest`, shared by Stage B pre-display
filtering and commit-time verification) matches non-interactive ancestor
containers up to 32 hops (covering virtualized Electron/web lists and
outlines) and AppKit `NSTabView` shadow `AXSegment` peers under the same
`AXTabGroup`, fails open on Chromium `AXGroup/AXEmptyGroup` and full-pane
non-modal generic `AXGroup` layers that ignore CSS `pointer-events: none`, and
rejects opaque overlays (compact headers, banners, toolbars, text, modals,
foreign controls).

Walks enforce ancestor viewport clipping (`AXWebArea` including iframes, plus
native and Electron `AXScrollArea` while leaving web `position: fixed`
elements unpruned) and anchor wrapped multiline web links to their first glyph
(`boundsForRange(0, 1)`). Per node, the batched attribute array is read in
place by type id (`AXBatchValues`); strings are bridged only for an admitted
node, and the extension-document test is a scheme prefix check, not a `URL`
parse.

An activation takes one zero-bridge `WindowSnapshot.readEntries()` call for
the frontmost app's top window, cached covering-owner checks
(`coveringOwnerCache`), and occlusion validation, checking the synchronous
prepared-hit fast path before `applyModeOverlay()` so warm hits draw hints in
one pass with no intermediate empty `.hints` frame.

Label lists use an incremental status-bar assigner (`assignAppending`) and
128-bit `AlphabetFingerprint` cache. The overlay skips no-op idle `hide()`
calls, guards `StatusBarWindow.orderFrontRegardless()` to real
visibility/level/sublayer changes, and renders hint chips inside a flushed,
non-animated `CATransaction` onto launch-warmed pooled `CALayer`s
(`warmPool(128)`) backed by off-main pre-baked Retina `CGImage` sprites
(`ResolvedOverlayPalette`).

Prepared models contain a complete finalized target set and assigned labels,
retained in a 4-app prepared-model LRU across focus switches. Dirty tokens are
split into `structuralDirtyTokens` (evicting, with a 1.5 s dirty SWR cap
`staleWhileRevalidatingGraceMs`) and `churnDirtyTokens`
(stale-while-revalidate across AX churn while a background quiet refresh
lands). Reads require matching PID, structural dirty token (or within the
tight 1.5 s dirty SWR grace), configuration revision, freshness and the
window's visible region.

AX notifications, physical scroll-end settles
(`PollDeadline("core:pointer_scroll_settle")`), focus, Space, display and
configuration changes invalidate them and cancel superseded background walks
cooperatively via `WalkCancellationToken`. Stale completed walks are
discarded. Walks are never served as partial captures; an activation miss
obtains a complete walk. Model refresh timers have independent ownership so a
cancelled timer cannot consume a later request for the same PID.

AX event storms and slow speculative walks suspend background warming while
leaving explicit activation available. A degenerate background walk of an app
that has shown a healthy tree is owed a readiness re-walk, which neither
suspension withholds; an app whose volatile provider owns its hints and whose
own tree keeps walking empty stops being warmed at all (see
[prepared hint models](prepared-model.md)).

Maintenance refreshes run before the freshness ceiling and do not inherit the
longer noisy-AX throttle. The active window border has its own event-driven
lifecycle and bounded recovery checks; it does not poll continuously or retain
a frame when the focused window disappears, and an activation's checks end at
the first that finds the window where the stroke already is.

A move or resize names the window that changed, so its frame comes from one AX
read on that element and is applied with no settle tick — the border rides a
drag rather than trailing a WindowServer scan. Only events that change which
window is on top fall back to a window-list pass and schedule bounded recovery
checks.

Those events update the border whenever they come from the active app, judged
by identity: a closed or minimized window leaves its app active with another
app's window on top, so matching the event against the window list dropped it
and left the stroke on a window that was gone. An app focused while still
launching refuses AX registrations (`kAXErrorCannotComplete`); they are
retried on a bounded ladder, or the app would stay unobserved for its life.

Overlay states that exclude one another are one value, never parallel flags.
The overlay owns the border's drawn frame and derives its stroke from the
badge style the status-bar pill is painted from, re-stroking when that style
changes, so the border and the pill cannot show different modes.

A hint session's phase (typing a search letter, typing labels, searching,
adjusting, steering the pointer) is one enum; the overlay's key route is its
projection, pushed on every session change together with the border's
visibility, which is hidden for the whole session.

A toast is its own layer above everything else: it never recycles hint chips
or closes the command line, and its expiry removes only itself. One resident
runs per user; a second one finds the resident lock held and exits.

Flash listens on three sockets at most. The IPC socket (`IPCServer`) is a Unix
domain socket in `~/Library/Application Support/Flash/run/`, never a TCP port,
for the user's own processes only. The other two are bound to the loopback
address itself and check each request's `Host`: the help server
(`DebugServer`) and, when `[telemetry.receiver] enabled`, the OTLP/HTTP
receiver inside the Seatbelt-sandboxed `telemetry` plugin (`network_listen`
capability, 127.0.0.1:4318 by default, pure OTLP/JSON `application/json`).

Out-of-process plugins talk Protocol v1 direct binary frames over per-plugin
one-shot `AF_UNIX` `SOCK_STREAM` sockets (`FLASH_PLUGIN_SOCK`, mode `0600`,
peer-verified via `LOCAL_PEERPID` and immediately `unlink()`ed); there is no
other external socket, Mach service, Apple Event handler or URL scheme.

The IPC socket's I/O is event-driven on its own `.userInitiated` queue (the
CLI waits on it): one read source accepts, one per connection reads, and a
connection's write source runs only while the socket has not taken everything
it is owed.

A request hops to main to run and its result hops back; a subscription updates
`IPCEventHub`, the main-thread mirror that `emitHostEvent` and
`hostEventHasSubscriber` consult, so with no subscriber nothing is encoded and
no OS source runs on a client's account. The hub encodes an event once,
numbers it, and hands it to the server for every subscriber, whose bounded
queue coalesces state signals and disconnects a reader that still falls
behind.

### The one clock

What genuinely cannot be driven by an event goes through `PollScheduler`, the
one periodic clock in the process — there is no second timer. Core watchers
and plugins register there instead of arming their own, so twenty pollers cost
one wake-up rather than twenty; deadlines snap to a multiple of each interval
so clients sharing a period also share a tick, a client whose previous run has
not returned is skipped rather than queued, and the timer stops entirely when
nothing is registered.

A registration is either a fixed cadence (`register`) or a one-shot deadline
(`scheduleOnce`), which is how a client whose wake-ups are irregular still
rides the shared clock: the status controller re-registers its next deadline —
the earliest of the user's per-source intervals, cycle rotations, each status
surface's clock and pending output — each time one lands, for the bar, desktop
widgets and monitors alike.

`PollDeadline` wraps one re-armable deadline for a queue-confined owner: a
trailing debounce re-arms it per event, a backoff per attempt, and a fire
already on its way is dropped once it is re-armed or cancelled. It releases
only the registration it armed, so a successor under the same id keeps its
wake-up. Plugins register timers over the wire with `state_set` key `"timers"`
(`TimerPriority`: `high`, `normal`, `low`) — cadences and one-shot deadlines —
and are ticked with a `core:poll:<name>` event.

Everything that re-arms itself rides the clock: the update check
(`core:updates`, `low`: a minute after launch, then daily), prepared-model
debounce, readiness, physical scroll-end settle (`core:pointer_scroll_settle`)
and maintenance wakes, the activation readiness ladder, Mission Control's
readiness reads, a click chain's refresh after its app changed, the yank's
pasteboard wait, AX observer registration retries, and plugin and popup
restart backoffs.

It also owns the config, plugin-file, plugin-state, application-directory and
ambient-location debounces, the network and volume change coalescers, the
catalog notify throttle, the inspector's publish window, a covered widget's
grace, the latched hyper key, the window switcher's burst of window events, a
panel press's confirmation reads (`core:surface_confirm`), the telemetry
export flush and its retry backoff, and a received series going quiet.

A plain one-shot `asyncAfter` remains only where no clock is involved:

- **Per-operation timeout bounds:** request and perform deadlines, the kill
  escalation of a stopped child, the first-paint budget, a focus hand-off, the
  OTLP receiver's per-connection request timeout, the IPC socket's handshake
  deadline and its closing connection's grace, a system-surface command's wait
  for the Dock's report, a monitor run's timeout and its kill escalation, and
  a startup command's backstop.
- **Fixed timing of an interaction in progress:** synthesized key, scroll and
  click spacing, sequence and hover-dwell timeouts, recapture and caret re-arm
  turns, toast and click-feedback expiry, a popup's first frame, and terminal
  frame pacing.
- **Bounded settle fan-out after one event:** screen-change recovery,
  window-border reconciliation, last-window-close focus recovery, the
  Accessibility-grant re-check, and the held button's catch-up after a scroll
  in HOLD.

The guardrails (`mise run guardrails`) reject any other timer source, and
blocking sleeps outside the three single operations it names.

Nothing a poll produces can be seen while the displays sleep, the session is
switched out, the login window (a locked screen) or screen saver is in front,
or the system is going to sleep, so the scheduler holds every registration —
plugin cadences, status jobs and clocks, the clipboard watcher — while any of
those holds (`PollScheduler.Gate`, fed by the same workspace notifications
that hide the window border).

Registrations keep changing while held; the last release runs each one that
fell due meanwhile exactly once, then repeating ones return to their grid. The
scheduler's clock counts time spent asleep (`CLOCK_MONOTONIC_RAW`), so a wake
finds those deadlines overdue rather than each waiting out its interval again.
Clients never check the gate themselves.

Each registration carries a priority — there is no default — which sets how
much slack its wake-up allows: `system` (5 ms) for input-adjacent probes whose
lateness is visible, `high` (25 ms) for a value on screen that the user
watches change, `normal` (100 ms) for ordinary sampling, settles and
refreshes, `low` (1 s) for background upkeep, remote pulls, retries and
backoffs.

Generous slack is what lets the kernel slide a tick onto an interrupt it was
already taking, and the tightest priority riding a wake-up sets it, so a lax
client can never loosen a demanding one. Plugins choose among `high`, `normal`
and `low`; `system` is core-only.

Priority is only the wake-up's slack: the handler runs on the queue it was
registered with, at that queue's quality of service, and the clock itself
(`flash.poll`, `.userInitiated`) only plans and dispatches. A queue's QoS
follows who waits on it.

Work a keypress, a plugin reply or a `system` or `high` wake-up waits on runs
`.userInitiated` — the plugin lifecycle, reader, writer and deadline queues,
the AX broker, the reveal probe, the process table; `.utility` is for work
nobody waits on — catalog decode, logs, persistence, telemetry,
materialization — and a serial queue never mixes the two, because under CPU
load the kernel starves utility-class threads first: a `system` probe planned
from one fired at 150–1,800 ms gaps, and the same catalog decode took nine
times longer.

`PollScheduler` checks the pairing at every registration: a `system` or `high`
one on a `.utility` or `.background` queue stops a debug build there and logs
`[poll] starved_registration` in a release build. The main queue is not
judged: it declares no class, and the one it reports is how the process was
launched (a CI runner starts the tests at utility).

| Owner · registration | Cadence or deadline | Priority | Why |
| --- | --- | --- | --- |
| Status controller · `core:status_bar` | Next clock boundary or carousel rotation | high | The change on screen is the deadline |
| Status controller · `core:status_bar` | Job or source re-run, placeholder, throttled publish | normal | Output lands when the command ends; tightened to high when a clock deadline falls inside its slack |
| Status controller · `core:status_bar` | A job or source only monitors read | low | Nobody watches a monitor's value land; a monitor never ticks the clock |
| Host calendar · `core:calendar_events_changed` | 500 ms after the first `EKEventStoreChanged` of a burst, while a `calendar`-capable plugin listens | normal | A sync posts bursts of changes; one `calendar`-gated `core:calendar.changed` follows |
| Menu-bar reveal probe · `core:menu_bar_reveal` | 80 ms while the pointer is in the band | system | Lowering the bar late hides the native menu |
| Activation repair · `core:activation_repair:<n>` | Readiness ladder 50–750 ms, or one 150 ms retry | system | The user is waiting on the hints |
| Mission Control readiness · `core:mission_control_ready` | 50–400 ms steps, about 750 ms in all, while `f` waits on a Mission Control tree the Dock is still building | high | The user is looking at the view and waiting on its labels |
| Click chain refresh · `core:click_chain_refresh` | 120 ms after the chain's app last reported a change, while a `--multi` chain waits for its next pick | high | The labels on screen follow the change |
| Yank · `core:pasteboard_wait:<n>` | 15 ms probes, at most 20 | system | The yank waits on each probe |
| Popup restart · `core:popup_restart:<id>` | 0.1 s first step, then 1–30 s | high, then low | A quit popup is on screen; a crash loop is not |
| Prepared model · `core:prepared_model_refresh:<pid>`, `…_readiness:<pid>` | 80 ms debounce; readiness ladder | normal | Warms a model ahead of an activation nobody asked for yet |
| Prepared model · `core:prepared_model_maintenance` | Before the 1.5–30 s freshness ceiling | normal | Slack stays inside the 250 ms lead |
| Clipboard watcher · `core:clipboard` | 0.5 s for the life of the resident | normal | No pasteboard notification; a late copy reaches the core clipboard history late |
| Secure input · `core:secure-input` | 2 s for the life of the resident | low | The tap receives no keys while the flag is on, so this poll is what sees a stuck hold |
| Secure input release · `core:secure-input-fix` | 0.2–0.7 s steps of one release | normal | Spacing an activate, blur or restore already in progress |
| AX observer retry · `core:ax_observer_retry:<pid>` | 60 ms–3 s ladder | normal | Events go unobserved until it lands |
| Dock observer retry · `core:dock_observer_retry` | 60 ms–3 s ladder, while a launching Dock refused a registration | normal | Its view reports go unseen until it lands |
| Debounces · `core:config_reload`, `core:plugin_state_refresh`, `core:app_directories`, `core:ambient_location`, `core:plugin_reload:<id>:<n>` | 100–750 ms after the last event | normal | Someone is about to look, nobody is watching the instant |
| Change coalescers · `core:network_changed`, `core:volumes_changed` | 500 ms window | normal | Plugins re-read what changed |
| Catalog notify · `core:catalog_notify:<id>` | At most once a second | normal | An open flashlight re-reads the store on it |
| Flashlight live refresh · `core:flashlight_live_changed` | The rest of 500 ms after a live source's change notification last pulled a query's live sources, while that query shows the changed source | normal | It replaces rows already on screen |
| Inspector publish · `core:inspector_publish:<id>` | 100 ms window while a stream is open | normal | A diagnostic page |
| Telemetry export · `core:telemetry_export` | `[telemetry.exporter] interval` after the first record since the last send; 1 s while more than one batch is queued | low | Nothing is sent while nothing changed; a backend reading a minute late is invisible |
| Telemetry retry · `core:telemetry_retry:<signal>` | 1 s doubling to 5 min, or the server's `Retry-After`, at most six attempts | low | Retries and backoffs are background upkeep |
| Received series quiet · `core:telemetry_stale:<id>` | When the next series a surface or monitor reads goes quiet (2.5 reporting intervals) | low | Its `rate` drops to 0; armed only while a surface reads a received metric |
| Plugin restart · `core:plugin_restart:<id>:<n>` | 1–30 s backoff | low | Catalogs survive a restart |
| Plugin prewarm · `core:plugin_prewarm` | 10 s after each plugin reconcile | low | A perform that comes first spawns its plugin itself |
| Plugin status grace · `core:plugin_status_grace:<id>:<n>` | 10 s after a planned reload | low | A stale label blanking late is not watched |
| Liveness sweep · `core:plugin_liveness` | 30 s while a plugin runs | low | Background upkeep |
| Covered widget · `core:widget_hidden:<name>` | 30 s grace | low | Nobody can see a covered widget |
| Tiling drag settle · `core:tiling_settle` | 200 ms after a tiled window's last move or resize, re-armed while the left button is down, armed only by a hand move of a window Flash tiles | high | Once the drag ends the window swaps with the tile it was dropped on, joins another display's workspace, keeps the edge it was resized to, or snaps back to its tile |
| Plugin cadences and deadlines · `plugin:<id>:<name>` | Plugin-chosen | Plugin-chosen: high, normal or low | See the [status plugins](status-plugins.md#scheduling) table |

Registrations are also scoped to when they can observe anything at all: a
plugin's samplers only while a surface or a monitor reads one of its segments
(the `processes` plugin's [process values](status-format.md#process-values),
`sysinfo`'s figures), a received metric's quiet deadline only while a surface
or a monitor reads that metric, the telemetry export flush only while
something new is queued, and the menu-bar reveal probe only while the pointer
is in the band.

Secure input is the exception that stays registered: the tap receives nothing
while the flag is on, so `core:secure-input` is how a stuck hold is noticed at
all. A tick that finds the flag off reads the flag alone: nothing else the
poll gathers decides anything then. Main-thread stalls and hitches need no
poll at all: the run loop reports each busy stretch itself, and the HTTP
inspector pushes its state on the changes it shows.

The active-window stroke reads the window list on main (see
`scheduleActiveWindowBorderRead`), so it reads only when a window may have
changed: every border-relevant AX notification, activation, quit, Space and
display change bumps the event epoch of `ActiveWindowBorderState`, each read
records the epoch it saw, and a mode change repaints the cached frame without
reading while the two agree.

### Backstop polls

Two registrations exist because the session tap can miss what they watch.

The hyper hold watch (`core:hyper-hold`, priority `system`) is the backstop
for a key-up the tap dropped. It is armed only while HYPER is latched, and
HYPER leaves once `CGEventSource.keyState(.hidSystemState)` has reported the
chord up for two ticks ([HYPER](hyper-mode.md)). Combined session state can
report a swallowed key as up, so the watch never reads it.

Secure input (`core:secure-input`, priority `low`, every 2 s for the life of
the resident) stays armed for the same reason: while the flag is on the tap
gets no keys, so only this poll can see a hold that outlived the password
field. `SecureInputRelease` makes one release attempt per episode, with no
dialog and no lock screen, and leaves a focused secure field, and a text
field in the app holding the flag, alone.

### Visible regions, readiness and commits

Visible regions subtract every higher window from the active one, except fully
transparent windows, via `WindowSnapshot`'s sliver-free 64-fragment
subtraction (discarding sub-2 pt rounding slits and coalescing/trimming to at
most 64 largest fragments without stopping subtraction, so higher-z occluders
never leak through).

The frontmost app's window can sit under another app's normal-level window
only while the window list lags an activation, so when that leaves it fully
covered the regions are recomputed without those windows
(`[discover] frontmost_window_covered`); floating layers still cover it.

A system dialog that never becomes the frontmost app — Gatekeeper's card
(`CoreServicesUIAgent`), an authentication panel — is still the surface `f`
and EasyMotion walk: an elevated dialog-sized window, or a normal-level window
of a non-regular process, in front of the focused app. Picture in Picture,
Stage Manager, menu-bar status strips, and another regular app's ordinary
window are not that surface.

The walk hints a window's close button when it has one, and a dialog's
default, cancel, and help buttons. A click on an agent that cannot become
frontmost is posted immediately. A walk that leaves the window no visible
region is never cached as a prepared model (see [prepared
models](prepared-model.md#windows-that-are-covered)).

An activation result that is empty, or collapsed below a tenth of the app's
last trusted count, is degenerate, and a cached model judged the same way is a
miss. A degenerate activation walk is walked once more and the fuller result
is served.

An app that builds its tree on demand is re-walked after 150 ms. A runtime
that builds it asynchronously (Chromium, Flutter, Gecko) climbs a readiness
ladder instead: after 50, 100, 200 and 400 ms a bounded probe
(`AccessibilityReadiness`: a web area with content, or more than a decorated
window) decides whether the tree is there, and the one extra walk runs as soon
as it is, or after a final 750 ms.

The waits are `system` deadlines on the shared clock, never sleeps, and the
activation going away ends the climb.

When a volatile provider (tmux) declined and the app's own tree has never
produced targets, the empty walk is the answer and is not repeated. Empty
endings stay silent in the UI and are logged (`[latency] hints_empty`).

The core reasons about an app's traits, read once from its bundle
(`AppTraits`), never about its name: a web browser declares the `http` and
`https` URL schemes; Gecko ships `Contents/MacOS/XUL`; Chromium (browsers,
Electron and CEF apps) ships renderer helper apps, and a browser's installed
web app (PWA) is a shim whose executable is `app_mode_loader` or whose
Info.plist carries `CrAppModeShortcutID`; Flutter ships
`FlutterMacOS.framework`.

App-specific knowledge — shortcuts, which apps are terminal emulators — is
plugin data. Browser pages keep a Vimium-style semantic allowlist. Inside any
other app's web view, a control-sized `AXGroup` or `AXListItem` with a press
action is a target too — the cards and rows those apps build from clickable
divs.

Chromium and Flutter build their accessibility tree only after an assistive
client sets the enhanced-UI flags, so Flash sets them at launch, on each focus
change (the focus walk then waits for the readiness probe) and on each walk;
every other app builds its tree on demand and never gets them.

Gecko turns its accessibility mode on when its tree is read; while the mode is
on, programmatic window moves become a slow, often incomplete animation, and
switching it off discards the tree, which the next read finds empty while it
is rebuilt.

`GeckoAccessibility` owns the mode for every Flash AX client, under a
per-process reentrant `pthread_rwlock_t` (allowing concurrent tree walks/reads
while serializing window-management writes exclusively), and records which
processes have it on because Flash turned it on. That mode stays on after a
walk, probe or commit while the app is focused, and lingers for 30 s after
focus loss so rapid tab/app switches return to a warm tree.

It is switched off, away from the main thread, after that linger expires, on a
Space change, and when the monitor stops (at quit, which waits for it,
bounded); its lock-store entry is pruned when the app quits; and
`withWindowManagement` switches it off immediately before every window
geometry write, lingering or not, until the next tree operation turns it on
again.

Without focus reports nothing lingers. A mode another assistive client turned
on (VoiceOver) is never switched off. A third-party window manager moving a
focused Gecko window meets the same flag Flash already leaves on in every
Chromium app, and VoiceOver in every app.

Inside UIKit content (the `iOSContentGroup` a Mac Catalyst or iPad app's
window hosts, as in Messages and WhatsApp), each conversation row or message
is one leaf `AXStaticText`, and every element there carries a press action; a
control-sized leaf is a target, ranked like a generic container. A text-input
role there is a typing surface (`JumpTarget.isTextInput`) only when its focus
is settable, which excludes read-only message bubbles.

Finalization rejects invalid geometry, filters visible regions and deduplicates
overlap with a 5-tier wrapper-aware semantic ranker before area (typing
surfaces beat explicit interactive controls, which beat `AXImage`,
`AXCell`/`AXRow`, and generic containers/UIKit text cells over the same area).
Visual rows anchor their vertical tolerance to the row's topmost target, then
sort horizontally with stable tie-breakers.
A pairwise “within eight pixels” comparator is not transitive and must not be
used as a sorting predicate.

Pure `HintBadgeLayout` places chips inside status-bar-safe display bounds using
role-aware `.corner` anchors and an O(N) 64 pt spatial-hash 10-slot collision
ladder (1 pt clearance), while `AppDelegate.hintCommitPoint` aims at the
rendered hint chip's centre clamped inside `target.effectiveAnchorRect` (keeping
glyph-edge caret precision for `mouse text` bigram and word hints).

See [prepared hint models](prepared-model.md) for scheduling priorities,
maintenance deadlines and suppression thresholds.

Activation progresses through `idle`, `discovering`, `pendingCommit`, and
`committing`. Discovery and a not-yet-started commit may be replaced
immediately. An active gesture retains ownership until release; the latest
replacement waits behind it. Old completions neither clear a newer activation
nor apply stale mode or navigation effects.

A commit whose target is not frontmost raises it and waits for that app's
activation before posting; the commit carries that pid as its handoff, so the
activation it waits for, Flash resigning key and the Space change the raise
can cause are the handoff, not a cancellation, before and during the gesture
alike. Activating any other app still cancels, and the handoff timeout still
posts. Pointer-session reset consumes a held-button release once. Shutdown
lets already-started finite mouse synthesis finish.

Hints retain the target captured by discovery. Before a commit (on a dedicated
`.userInteractive` commit queue, using children-free snapshot reads and
batched `[kAXRole, kAXParent]` hit-test hops), AX targets re-read the retained
element's identity, properties and geometry; scrolling can move the click with
that element, while a replaced, hidden or changed control cancels the
selection.

The final hit must still belong to that element. Dock items and scroll
containers retain the same AX identity; native menu-bar items retain their
owner PID and WindowServer window ID as their positions change. Plugin targets
use a bounded fresh `hints.collect` request and require one matching role,
label, URL and optional source `context_id` in the same captured application
window.

Tmux supplies backend, client, server-lifetime, session, window and pane
identity, so another server's `%1` cannot replace the selected pane. Missing
or ambiguous matches cancel instead of falling back to the old coordinates.
Resolution runs off the main loop and its result belongs to the activation
generation. Configuration changes cancel existing hints before changing layout
or actions.

Every click sends a mouse-move event with the same modifiers before mouse-down
and mouse-up, even when the pointer is already at the target. Declared
terminals (`terminal_emulators`, which rely on cached hover state for links and
nonzero button holds for modified clicks) and modified clicks keep the 20 ms
hover settle and configured `click_hold_ms`; unmodified clicks on browsers and
native apps use crisp 2 ms hover settle and at most 3 ms mouse-down hold.

Flash holds status-bar publications while status hints are visible and until a
selected host click finishes. A popup-only hint retains its captured content
and anchor until the pointer leaves it. The latest queued status model is then
applied. Live mode labels still bind to the current mode; a running terminal's
own output remains live. External targets still receive a real host mouse
event: Flash cannot freeze another application's state atomically with its
click, or distinguish objects that expose identical reused AX/plugin data.

## Coordinates and rendering

Flash uses two private interfaces, each looked up at run time, so a macOS
without one only loses what needs it: the undocumented gesture fields of
`CGEvent` (`TrackpadGesture`) and the Dock's `CoreDockSendNotification`
(`SystemSurfaceController`). It also reads a few undocumented Accessibility
attributes and notifications of macOS's own processes, named below. No SIP
change, no injected code, no scripting addition.

`TrackpadGesture` emulates trackpad gestures through private interfaces resolved
at run time. Zoom, rotate and smart zoom post gesture
CGEvents with the undocumented gesture fields set (event type 29, the gesture
subtype, magnification, rotation and phase); a macOS that drops them only
makes those gestures do nothing.

`SystemSurfaceController` asks the Dock for Show Desktop, Mission Control, App
Exposé and Launchpad (the Apps view on macOS 26) through the private
`CoreDockSendNotification`, looked up with `dlsym` once; it is the one caller,
for the commands, their gestures and Hyper+3 alike.

Each request toggles, and one made while a Dock view shows returns to the
windows rather than switching, so `show` and `hide` plan from the Dock's view:
the undocumented `AXExposeShowAllWindows`, `AXExposeShowFrontWindows`,
`AXExposeShowDesktop` and `AXExposeExit` notifications the Dock posts on its
application element, observed from launch and again whenever another Dock
process reports or a command finds one (a relaunch).

A request waits for the report confirming it before the next one plans,
bounded by a 1.5 s timeout that fails a `show` or `hide` and leaves the Dock
silent (its view unknown, `toggle` blind) until it reports again.

Notification Center and Control Center are pressed through Control Center's
undocumented `AXExtrasMenuBar` items, found by `AXIdentifier`; their panels
and Spotlight's are read as `AXSystemDialog` windows of their processes. A
macOS without the symbol fails the Dock commands; one whose Dock posts no
reports leaves its first request unconfirmed and then runs only `toggle`.

The same reports tell the resident which view is up (`dockViewChanged`, on
main). While it is Mission Control or App Exposé, every `mouse target`
activation reads that view's group of the Dock's Accessibility tree on the AX
queue instead of walking the focused app (`MissionControlSurface`): `mc` →
`mc.display` → `mc.windows` (thumbnails) and `mc.spaces` (`mc.spaces.list`,
`mc.spaces.add`), or `appexpose`.

The Dock builds those elements as the view's animation ends, so a tree whose
Spaces bar is missing is read again on `core:mission_control_ready` and never
served partially. Targets carry no pid (the Dock never becomes the frontmost
app), are validated against the live element before the click like any
captured target, and are clicked at their centre by `ActionDispatcher`.

The tap decision takes the view too: over NORMAL it swallows only the keys a
mapping claims, and never the one mapped to `app cancel`, so Mission Control
reads Escape. A view change ends a target session drawn for the other side of
it.

### Coordinate spaces

Targets use global NSScreen coordinates: primary-screen bottom-left origin,
positive Y upward. Accessibility and CGEvent use the primary-screen top-left
origin, positive Y downward. Convert with the primary screen's height, never the
maximum screen extent. Screen unions start at `CGRect.null`, preserving negative
origins on displays to the left or below the primary display.

`FlashCore` carries the space in the type: `ScreenPoint<Space>` and
`ScreenRect<Space>`, with `AXSpace` (Accessibility attributes, `CGEvent`
locations, the window list's bounds, cursor warps) and `NSSpace` (`NSScreen`,
the overlays, `JumpTarget.frame`, `AppContext.frontWindowFrame`, the mouse
grid, the plugin wire).

The only way between them is `toAX(primaryHeight:)` / `toNS(primaryHeight:)`,
and the only Y arithmetic is `ScreenSpace.flip` behind those. The raw flip is
file-private; guardrails reject direct calls and inline flips elsewhere.
Window moves, hint discovery and validation, Mission Control, notification
surfaces, and scrolling all use these boundaries.

A plain `CGPoint` / `CGRect` lives inside the wrappers and at the AppKit,
CoreGraphics or AX call that produces or consumes one (`.cgPoint`, `.cgRect`);
a value read from such a call is wrapped in its space at once, so a point
cannot be flipped twice or not at all. The height is
`ScreenSpace.primaryHeight`, read on main and cached, which callers read
before hopping to a queue; `WindowMover.primaryHeight(in:)` derives the same
from a screen layout.

All overlay layer mutations disable implicit Core Animation actions. Add new
animated properties to `OverlayPanel.noActions` as well as using disabled-action
transactions. An empty discovery result stays silent.

### Status bar window and full screen

The persistent status bar draws in its own click-through `StatusBarWindow`,
which shares the overlay panel's union-of-screens frame and hosts only the bar
layers. It is ordered above the native menu bar and its extras, so a reveal
Flash did not ask for (a menu key equivalent flashing its title, Flash
becoming active, a wake) slides those windows in behind the bar instead of
painting over it for a second.

The pointer is the exception: while the reveal probe sees the native menu bar
actually revealed under the pointer, the bar window drops below it and the
click windows turn click-through, so reaching for the top edge still gets the
real menu bar and its clicks.

Hover goes with it: `StatusBarHoverState` silences the wash, previews and
pointing hand for as long as the reveal lasts, and only then; the top point
row, where a pointer thrown at the bar rests, hovers like the rest of the
band. Enabling the bar also asks macOS to auto-hide the native menu bar, and
disabling it restores only a menu bar Flash itself hid. Flash stays out of a
frontmost full-screen app.

Neither the bar window nor its click windows is a full-screen auxiliary, so
WindowServer leaves them off a native full-screen Space and the app keeps the
clicks in the band. Two signals say the frontmost app is full screen
(`FullScreenSignals`). A window that covers the display without its own Space,
as games use, hides the menu bar through the app's presentation options, which
`FullScreenPresentationObserver` follows in
`NSApp.currentSystemPresentationOptions` by key-value observation.

Native full screen, a browser's video included, shows no presentation option
to another process, so the focused window's `AXFullScreen` is read on the
window-layout AX queue whenever the answer can change: the app's activation, a
Space change, and a resize into a whole display's frame or while full screen;
the latest read wins.

While either holds the mode surface takes the bar off screen (its reserved
band stays, so no window moves), the focus border's visibility gate hides it,
and `displayAlert` holds an alert until the app leaves, the latest one
winning; only a confirmation, which owns the keyboard for the command that
asked, shows at once.

The same state hands that app the keyboard: the session tap is switched off,
so its input never waits on the main run loop the tap callback runs on, the
Carbon registration sets are emptied, and NORMAL capture and recapture stand
down.

The mode is untouched, and a suspended tap's timeout self-heal never switches
it back on. The overlay panel keeps the focus border at `.floating` and
transient surfaces at the screen-saver level, so status hints still render
above the bar and transient teardown never detaches it.

On each display the bar is as tall as that display's own native menu bar, read
by level and bounds from WindowServer's main-menu window, and `window move`
slots reserve the same band: both take it from one screen snapshot
(`ScreenSnapshot.statusBarHeight`), never from a live visible frame, which
moves as soon as Flash auto-hides the native menu bar.

The click windows cover exactly the painted bands, and the focus border
outlines a window only below any band it runs under, so its stroke is never
drawn beneath the bar. AppKit's app-wide `menuBarHeight` follows whichever
display last hosted the active menu bar, so it is only the last resort.

The heights are re-read on display changes and before every recovery pass
after one, never on a Space switch or wake, so a restored window lands exactly
where the next `window move` would put it. Restores and moves accept a
placement only within a point of its slot; the two-point tolerance recognises
slots, it does not accept placements.

Accessibility cannot read or move windows while the session is locked or
asleep, which is when a wake reports new displays, so restores wait for the
session: a window counts as restored only once its frame was read back in its
slot, and one whose frame was unreadable stays pending until the session
resumes or the window is focused.

### Layer hosting and mode projection

The overlay's AppKit-owned content view contains a layer-hosting drawing view
and the native command editor as siblings. Flash replaces only the drawing
view's `contentLayer.sublayers`; replacing the native container's sublayers
detaches AppKit's editor backing layers during transient cleanup. The drawing
view has no native subviews and resizes with the panel. This follows AppKit's
[layer-hosting ownership contract](https://developer.apple.com/documentation/appkit/nsview/wantslayer).

Mode projection describes render/input state without changing mode as a
drawing side effect; `ModeStateMachine` owns `ModeState` (`mode` plus
`ModeLifecycle` `.uninitialized`/`.running`, ignoring pre-startup reloads
until `.startup` prepares the keyboard tap), wires `.focusedAppChanged(pid:)`
(exiting VISUAL and refreshing recapture without flipping INSERT↔NORMAL),
removes every `captureOverride`, peels one layer per `leaveMode` call
(terminal/command → active hints → preview popup → mode layer/INSERT),
preserves `.insert` on `Mode.hold(_, restoreTo:)`, and swaps `TERMINAL` popups
in place while keeping the original `returnPID`.

Reentrant effects enqueue events behind the current transition. Transient
surfaces preserve their return state and obey advanced-mode eligibility.

INSERT is entered only through the five typed `InsertEntry` origins in
`ModeReducer` (`.explicitCommand`, `.hintInputCommit`, `.mouseGridInputCommit`,
`.physicalClick`, `.typingCommand`); every other transition landing in INSERT
restores a surface, hold, or layer opened from INSERT. `KeyboardCaptureTap`
uses a unified synchronous `SpeculativeTapMode` (`NORMAL↔INSERT`,
`HYPER→INSERT`, `NORMAL/INSERT/HYPER→COMMAND`) to close run-loop races across
rapid mode-changing keystrokes ([clicks and mode](input-internals.md#clicks-and-mode)).
See [input capture](input-internals.md) for the input latency contracts and
[INSERT](insert-mode.md#enter-insert) for the mode transitions.

## Windows and displays

No window command sends an Accessibility request from the main keyboard loop
([windows](windows.md)). Window management in Flash Core is split cleanly
across four components: `WindowGeometry` (pure frame/slot/display geometry),
`WindowFocusPlanner` (directional focus selection over the prepared catalog),
`WindowMover` (AX resolution and frame writes with `resolveWindow` fallbacks),
and the unified `WindowLayoutManager` (single prepared AX window store serving
directional focus, Universal Switcher, `@windows`, display recovery, and
non-tiling `[[window_rules]]`, plus a dedicated `recoveryQueue` with
`PollScheduler` generation-scoped display-change recovery over main-captured
AppKit snapshots and batched geometry restores) bridged to plugins through
`HostWindows` (`host.windows` + `host.navigate`).

Higher-level workflows live as standalone, Seatbelt-sandboxed Rust plugins:
`Plugins/tiling` (opt-in tree tiling & emulated workspaces),
`Plugins/scratchpad` (on-demand floating drop-down app toggle coordinating
with `tiling.v1` when enabled), and `Plugins/marks` (on-demand Vim
`m{x}`/`'{x}` location marks). Inside a terminal running tmux,
`ctrl+w h/j/k/l` (`window focus --direction=...`) asks the `tmux` plugin to
focus the adjacent tmux pane first, delegates to `tiling.v1`
`focus_directional` when tiling manages the window, and crosses seamlessly
into the neighboring OS window at the pane edge.

Native full screen is the window's `AXFullScreen` attribute, while
`window move --position=maximized` remains a resize to the usable frame.
`window restore` first uses the manager's most recently minimized window,
because minimizing an app's last window can move focus to a different
process: the focused app is then no longer the one that owns the window.

Placement rules run once per AX window identity for each changed rule set, so
a window moved by hand afterwards stays where it was put. A semantic layout
(`WindowLayoutIntent`) keeps its home display by UUID: display-change
recovery only changes where the window sits, and returns it home when that
display reconnects. Only a placement moves home.

## Tiling, scratchpad, and marks plugins

- **`Plugins/tiling`** ([tiling](tiling.md), `detect: "opt_in"`, Seatbelt-sandboxed,
  zero `unsafe`) runs AeroSpace-style container tree layout, solver, workspace
  pool, and `tiling.json` persistence in its own process over `host.windows`
  (`windows` capability) and `core:windows.*` / `core:screens.changed` events.
  - **Drag settle:** `WindowLayoutManager` keeps the 200 ms HID mouse-button
    settle (`core:tiling_settle`) in host code and emits one
    `core:windows.drag_settled` event with the final AX frame and pointer once
    the button releases.
  - **Ownership & crash safety:** `HostWindows` tracks every window parked by a
    plugin alongside its pre-park frame. If `tiling` crashes, unloads, disables,
    or Flash quits (`applicationWillTerminate` waits up to 2 s), `HostWindows`
    unconditionally unparks every parked window back onto screen.
  - **Status & events:** `tiling` publishes `#{flash.tiling.workspace}` and
    `#{flash.tiling.workspaces}` through the standard plugin status surface and
    emits `tiling:workspace.changed` on the host event bus.
  - **Inter-plugin coordination:** exposes public `tiling.v1` (`float_scratchpad`
    for `Plugins/scratchpad`; `route_window_move` and `focus_directional` for
    `WindowLayoutManager`).
- **`Plugins/scratchpad`** (`detect: "universal"`, on-demand, Seatbelt-sandboxed)
  owns `scratchpad toggle`, remembers the previous focused app per scratchpad
  key across blue-green reloads, retries newly launched window placement on the
  host clock (`ctx.after`), and calls `tiling.v1` `float_scratchpad` best-effort.
- **`Plugins/marks`** (`detect: "universal"`, on-demand, Seatbelt-sandboxed)
  owns `mark set` and `mark jump` (invoked directly by Vim `m{x}` / `'{x}` /
  `` `{x} `` NORMAL keys), persists `marks.json` (`0600`) in its private data
  directory, matches windows via `host.windows`, and restores `tmux://` or tab
  URLs via `host.navigate`.

## Other lifecycles

The finder warms catalog snapshots independently of query-specific work. A
live search result belongs to its session, query generation and source; a
timeout or late preparation from an older query cannot replace current rows.
Rendering a new query starts from the catalog plus only the current live
result set.

A pick the finder captured for delivery belongs to the finder session
generation, not to the pending mapping sequence: focus returning to the app
refreshes the mappings without cancelling the pick, and closing or replacing
the session still cancels it.

Waiting for a child process always ends on its kernel exit event
(`ProcessExit`, a `kqueue` `NOTE_EXIT` or a process dispatch source), never a
sleep loop: plugin stops, status-job shutdown and deferred terminal reaping
return the moment the process is gone, and deadlines only bound one that is
not.

Plugins, status jobs and persistent popups start once the login environment
resolves, since a child keeps the environment it spawned with; a resolution
that fails keeps the seeded one. Status jobs retain their running process and
value when effective definitions are unchanged. Replacements invalidate tokens
before stopping children in one bounded batch.

The scheduler arms only evaluated jobs, active cycles, the next boundary of
the finest time unit a visible surface shows, and pending output publication.
A popup contributes its clock deadline only while a live hover preview shows
it: a hidden popup and a focused pager's snapshot keep no clock ticking.
Inactive shell jobs and their output are discarded; inactive named sources
retain last-good values without wakeups. See
[status formats](status-format.md) and [popup ownership](popups.md#internals).

Plugin manifests are immutable runtime definitions. A changed manifest replaces
its process/adapter registration; a settings-only update reconciles the existing
definition. Host RPC replies are tied to the child generation that issued them.
Transport queues, encoded payloads and request admission are bounded. Details,
limits and the conformance suite live in the
[protocol](plugin-protocol.md) and [Rust SDK](plugin-rust-sdk.md) documents.

## Test runs and the live desktop

The suite runs on the maintainer's desktop, beside their work, so two guards
keep it from touching what they see or type
([verification](development.md#verification)).

- `TestWindowHygiene` makes every window the suite orders in transparent,
  refuses `makeKey`, and fails a test that leaves a window drawn or makes one
  key. A key test window steals typing from the frontmost app, so tests
  exercise the logic a key window would run, never `becomeKey()` itself.
- `AppActivation` is the one place Flash activates itself or changes its
  activation policy, and it does nothing under XCTest: an `xctest` process that
  activates sends the user's keys to its transparent windows.

Display-change recovery tests use fake displays and inject application
discovery, so they never enumerate or move a real window.
