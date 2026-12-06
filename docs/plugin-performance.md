# Plugin performance

Flash uses a two-kind plugin runtime that balances strict OS-process isolation,
hardened-runtime security, cold-start latency, and steady-state footprint:

1. **Declarative data packs (`PluginDataPack`, no `"binary"`):** zero-process
   bundled packs (`defaults` for app action bindings, browser engines, terminal
   emulators, and hint metadata; `emojis` serving `Plugins/emojis/emojis.json` via
   `sources[].catalog_file` plus `query_aliases`) load directly in host memory
   via `StaticCatalogLoader` — zero child processes, zero socket framing.
2. **Isolated standalone child processes (`"binary"`):** every executable
   official and third-party plugin runs in its own OS process — Seatbelt-sandboxed
   by default (`answers`, `caffeinate`, `calendar`, `chromium`, `contacts`,
   `feed`, `firefox`, `media`, `menus`, `notes`, `processes`, `reminders`,
   `safari`, `searchproviders`, `shortcuts`, `snippets`, `sysinfo`, `system`,
   `webai`) or explicitly `"sandbox": false` (`antigravity`, `claude`, `codex`,
   `grok`, `kitty`, `screenshot`, `tmux`, `wezterm`) — communicating over a one-shot
   per-plugin `AF_UNIX` Protocol v1 binary socket (`FLASH_PLUGIN_SOCK`, mode
   `0600`, authenticated via `LOCAL_PEERPID` and immediately `unlink()`ed, with
   zero-copy scatter-gather `writev` in `PluginSocketOutbox`):
   - Every official Rust plugin compiles as a standalone zero-`unsafe` binary
     (`#[flash_plugin::main]`, `[workspace.lints.rust] unsafe_code = "forbid"`,
     `panic = "abort"`, single-threaded `current_thread` Tokio runtime or
     zero-Tokio `SyncPlugin`), embedding verified `FLSHMETA` v1 manifest
     metadata while isolating faults strictly at OS process boundaries and
     keeping Hardened Runtime and library validation intact across every binary
     in the bundle.
   - `ManifestIndexCache` stores parsed manifests in a binary PropertyList
     cache (`FLMC` v1 header) keyed by `(path, mtime, ctime, size, inode)` so
     unchanged manifests skip JSON parsing across launches, while
     `BinaryMetadataReader` verifies embedded `FLSHMETA` v1 binary metadata
     when `manifest.json` is absent.
   - Third-party Rust crates compile via `RustPluginBuilder`
     (`cargo build --release --locked`, audited with `/usr/bin/otool -L` to
     allow only `/System/Library/` and `/usr/lib/`, and SHA-256 pinned), and
     prebuilt third-party executables use the exact same `"binary"` shape over
     Protocol v1 with identical Seatbelt isolation, capability gating,
     independent crash recovery, and bounded admission queues.

## Baseline and target

Historical progression across the plugin architecture:

- **Pre-Rust baseline:** nine resident non-Rust children used roughly 84 MiB
  RSS / 117 MiB physical footprint (188–190 MiB total with Flash).
- **Per-plugin Rust baseline (2026-09):** 28–33 standalone Rust children
  settled at 126.3–126.5 MiB physical total, with per-plugin cold startups
  at 1.8–7.6 ms p95 and idle pings at 0.12–0.35 ms p95.
- **Declarative data packs + Protocol v1 zero-AST binary + standalone
  zero-`unsafe` binaries (current):** `defaults` and `emojis`
  (`sources[].catalog_file` `Plugins/emojis/emojis.json`) load with zero child
  processes, while all twenty-seven executable official Rust plugins compile as
  compact standalone zero-`unsafe` binaries (`panic = "abort"`, single-threaded
  `current_thread` Tokio runtime) speaking Protocol v1 direct zero-AST binary
  frames (16-byte fixed little-endian header + direct binary payload, zero
  intermediate AST allocations, scatter-gather `writev`) over a one-shot
  `AF_UNIX` socket (`FLASH_PLUGIN_SOCK`). Keeping all privileged macOS and
  Apple-TCC surfaces behind typed capability-gated host RPCs (`host.power`,
  `host.process_table`, `host.process_signal`, `host.hardware`, `host.system`,
  `host.audio`, `host.app_items`, `host.calendar`, `host.ax`, `host.ae`,
  `host.input`, `host.fetch`) eliminated every `unsafe` block and `sandbox.mach`
  entry from `Plugins/` while preserving per-plugin OS-process and Seatbelt
  boundaries, on-demand spawning, and `modules[].idle_ttl_ms` eviction back to
  zero RAM when idle. `CatalogTable` emits incremental
  `state_patch` deltas instead of full catalog rewrites, `hints.validate`
  revalidates a single committed hint target without a full `hints.collect`
  walk, `sub` drops noisy AX events host-side before serialization, and atomic
  `log_level` gating suppresses disabled log frames before formatting.

Running and sampling are still decided apart. A status-bound plugin stays
active while the configuration reads one of its segments (including closed
text popups, so opening a popup never waits on activation), and samples only
while a surface visibly displays a segment
([status observation](plugin-protocol.md#status-observation)).

Use these regression budgets when changing the runtime or an official plugin:

| Metric | Budget |
| --- | ---: |
| direct cold `plugin.mount`, p95 | 100 ms |
| idle `ping` round trip, p95 | 5 ms |
| synchronous `items.query` evaluator round trip | 50 ms protocol deadline |
| catalog decode/store | warn at 50 ms |
| host queued outbound transport | 256 frames / 20 MiB |
| host queued raw input / decoded frames | 256 entries / 20 MiB each |
| host outstanding requests / host RPCs | 64 / 64 |
| plugin outbound transport | 64 frames / 16 MiB |
| full installed steady-state footprint | 130 MiB physical |

The transport and outstanding-call limits are enforced admission caps from
`protocol/v1.json`. The timing and footprint budgets are regression tripwires.
Hardware, signing, seatbelt compilation, TCC state, and `plugin-dev` versus
`release` builds all affect absolute startup numbers.

## Process creation and warm plugins

Starting a child costs more than its `plugin.mount` round trip. The host execs
`sandbox-exec`, which execs the plugin, and a bare runtime name resolves
through `mise which` first. While `syspolicyd` is saturated each of those
execs can stall for seconds, so an on-demand plugin used to make the
keypress that first needed it wait for every one of them, sometimes past its
perform deadline.

- **Resolution is remembered.** `PluginSandbox.resolveExecutable` keeps each
  bare-name answer (the plugin's own runtime, the tmux grid capture's
  `tmux`) for the life of the resident. The key is the
  name, the directory `mise which` runs in and the login `PATH` the fallback
  walk reads. A remembered path is served only while it is still an
  executable file; otherwise it is dropped and resolved again. A failed
  resolution is never remembered, so a tool installed later is found on the
  next lookup. A miss still spawns `mise`, so callers stay off the main
  thread (a guardrail allowlists them).
- **Mapped plugins are warm.** A plugin is warm when a configured mapping can
  run one of its commands. That covers every mode and app scope, an enabled
  status-bar click and a plugin's own `mappings`. A command reference
  resolves the way dispatch does: the exact `(command, subcommand)` owner,
  else the command's `*` wildcard. App selectors are ignored. Ten seconds
  after each reconcile (`core:plugin_prewarm`, priority `low`), every warm
  on-demand plugin that is still idle is spawned. That includes a
  status-bound one that no surface shows. A warm status-bound plugin then
  keeps its child when its segments go off screen, and so does one a command
  started. Unobserved, a monitor that follows `core:status.observed` stops
  its cadences and only answers commands.
  `PluginWarmPolicy` holds these rules as pure, unit-tested functions.
- **Everything else is unchanged.** A command that no mapping runs, whether
  typed on the command line, sent with `flash <command> <subcommand>` or
  given as a bang, still spawns its plugin on first use. The plugin then
  stays running. A status plugin that nothing maps still follows its
  surfaces. A configuration with no plugin mappings starts no extra process.

A warm plugin costs an idle child, about 2–4 MiB RSS for an official Rust
plugin, from launch instead of from first use. Its one-time startup work,
such as a status monitor's first sample, also moves to launch. Remove the
mapping, or disable the plugin, to give that back.

## Live sources

A pushed source keeps a catalog in host memory, which makes the flashlight's
first paint a memory read. A source nobody sees until they ask for it by type
does not need a persistent catalog. Declared `live`
([manifest `sources`](plugin-protocol.md#manifest)), it is pulled with
`items.query` (`source` set) only while a query targets it, and an
out-of-process plugin whose sources are all live stays on demand until first
use.

- **Cold start.** For an out-of-process live plugin, the first scoped query
  starts it and waits up to the `startup` deadline before its 1 s `search`
  deadline begins. While starting, only the newest query waits.
- **`per_scope` vs `per_query`.** `per_scope` asks once (with an empty query)
  and lets the host filter rows as the user types; `per_query` asks on each
  keystroke, dropping superseded replies.
- **On-demand sandboxed live sources.** The bundled `system`, `menus`,
  `processes`, `notes`, `reminders`, and `contacts` plugins run as on-demand
  Seatbelt-sandboxed Rust binaries speaking Protocol v1 direct binary over
  `FLASH_PLUGIN_SOCK` (`host.system`, `host.ax`, `host.process_table`,
  `host.app_items`), declaring `per_scope` live sources with
  `modules[].idle_ttl_ms` (60 s) so they stay at zero RAM until queried and
  evict cleanly when idle. When cached rows change after a query answers,
  `ctx.notify_live_source_changed(source)` (an empty `state_set` on
  `catalog:<source>`) triggers `LiveSourceChangeGate` (at most twice per second)
  only while that scope is still open.

## Publish-then-exit plugins

A standalone third-party plugin that only provides static data can declare
`"lifecycle": "publish_then_exit"`
([process model](plugin-protocol.md#process-model-and-lifecycle)): the child
answers `plugin.mount`, publishes its catalog via `state_set` from `on_start`, and
exits `0`. The host drains its transport to EOF, retains the catalog, reports
`published`, and spawns the child again only when its settings, a
`watch_settings` file, its files, or `plugins reload` change it.

Among bundled plugins, `emojis` is a pure declarative static catalog pack
backed by `Plugins/emojis/emojis.json` (`mise run build:emojis`) via
`sources[].catalog_file`, so it needs no child process, while `snippets` runs
as a lightweight standalone sandboxed binary with `watch_settings: ["file"]`.

## Measuring

The benchmark builds the native-architecture plugin binaries it measures, then reports:

```bash
mise run bench:plugins -- --samples 5
mise run bench:plugins -- --samples 10 --json > plugin-benchmark.json
mise run bench:plugins -- --plugin chromium --samples 20
```

`mise run bench:footprint -- [sample-seconds] [log-window-minutes]` is the
whole-system counterpart: it samples the running resident and its plugin child
processes (CPU, idle wakeups, memory, descriptors, threads) and summarises
watchdog stalls, tap re-enables, and log lines per minute over the window. It
is read-only and expects one installed Flash to be running.

The plugin benchmark launches binaries from a clean data directory over a real
`FLASH_PLUGIN_SOCK` Unix socket, measures the Protocol v1 `plugin.mount` round
trip, lets `on_start` settle, measures an idle `ping`, samples RSS/thread count,
and shuts the process down via `shutdown(SHUT_WR)` EOF. Compare like-for-like
builds and machines; the installed-app measurement is the final authority for
total footprint.

Host logs provide phase data for real launches: `resolution_ms`, `sandbox_ms`,
`spawn_ms`, `plugin.mount` `elapsed_ms`, and `startup_total_ms`. Catalog publication
logs only when decode/store takes at least 50 ms.

## Hot-path rules

- Plugin socket framing (`PluginSocketTransport`), zero-AST binary decoding
  (`ProtocolV1`), catalog application, and zero-copy scatter-gather `writev`
  (`PluginSocketOutbox`) stay off the lifecycle queue. Input and output queues
  are bounded; a stalled or flooding child is restarted instead of freezing
  lifecycle operations. An unsent replacement event is superseded by the next
  one with its coalescing key (`(plugin, event)`, plus `(pid, notification)`
  for `core:ax.changed`), so bursts never exhaust outbound budgets
  ([event coalescing](plugin-protocol.md#event-coalescing)). Deadlines include
  queue admission time, and teardown invalidates work from the old generation.
  Stderr drains on its pipe callback without scheduling lifecycle work.
- Host → plugin fan-out resolves listeners once per published plugin set,
  evaluates each plugin's dynamic `sub` (`EventRule`) predicates *before*
  serializing frames, and derives coalescing keys once per target.
  `core:ax.changed` carries the bundle ID recorded at observer install, never
  a LaunchServices lookup per notification. `core:log_level.changed` updates
  each running plugin, and plugins pre-gate `log` frames atomically before
  formatting. Unchanged `status` updates schedule no re-evaluation.
- `flash_plugin::run` uses a single-threaded `current_thread` Tokio runtime per
  process (zero-Tokio `SyncPlugin` uses `SyncTransport`). Blocking I/O is
  banned by `Plugins/clippy.toml` (`std::fs::*`, `std::process::Command`), and
  scheduling goes exclusively through `HostClock` (`ctx.every`, `ctx.after`,
  `ctx.wait`, `Settle`, `ObservedCadences`).
- **Incremental catalog deltas:** volatile and static rows live in separate
  sources. `CatalogTable` keeps only FNV-1a 64-bit hashes per item ID and
  emits `state_set` on first publish (or diffs > 2,048 ops) and minimal
  `state_patch` (`upsert` + `remove`) deltas afterwards, suppressing no-ops
  completely ([protocol](plugin-protocol.md#plugin-host-notifications)). The
  host decodes catalogs on a per-plugin `.utility` catalog queue carrying no
  replies, while lifecycle, reader, writer, and deadline queues run
  `.userInitiated`. Semantically unchanged catalog updates do not advance the
  store generation or notify subscribers.
- Browser refreshes are single-flight (`SingleFlight`), install host-side
  `EventFilter` rules via `ctx.subscribe` to ignore noisy AX notifications
  such as `AXValueChanged`, coalesce bursts with `Settle`, and publish minimal
  per-browser `state_patch` deltas.
- `tmux` never polls local tmux servers: each attached local server is
  followed by one persistent control-mode client (`no-output`, `ignore-size`),
  carrying both notifications (100 ms settle) and local commands/hint captures
  without per-command `tmux` fork/exec. Process ancestry comes from the host
  via `ctx.host().process_parents()` (`host.process_table`), not `ps` or in-plugin
  `libproc`, and Alacritty config parsing and tmux `ClientLayout` are cached
  against `ControlStream` `layout_gen`.
- Plugin AppleScript runs in the resident through `ctx.host().ae` (`host.ae`):
  browser tab operations, Shortcuts, media player status (`media_now_playing`),
  and AI-provider chat submit share Flash's persistent serialized OSA worker
  (`AppleScriptRunner` with bounded LRU script caching). No plugin loads an OSA
  runtime or spawns `osascript`. `chromium`, `safari`, `media`, `shortcuts`, and
  `webai` stay inside their Seatbelt-sandboxed standalone processes; `claude`,
  `codex`, `antigravity`, and `grok` run unsandboxed (`"sandbox": false`)
  strictly for their own CLI/quota helpers.
- Debug plugin logs remain available in the log file without invalidating
  status/inspector snapshots.

Keep every executable plugin — official and third-party alike — strictly
out-of-process in its own OS process (deny-default Seatbelt-sandboxed unless
`"sandbox": false`); only pure declarative data packs (`defaults`, `emojis`)
load without a child process.
