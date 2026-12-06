# Plugin cookbook

Graded, real Rust exemplars — read them in order. Each bundled Rust plugin is
an independent zero-`unsafe` binary crate inside the unified
`Plugins/Cargo.toml` workspace (`[workspace.lints.rust] unsafe_code =
"forbid"`, `[lints] workspace =
true`) using `#[flash_plugin::main]` and `#[flash_plugin::commands]` (declared with `"binary":
"flash-plugin-<id>"` in `manifest.json` and automatically embedding verified `FLSHMETA`
v1 binary metadata inside the executable) that runs in its own OS process over
a one-shot `AF_UNIX` Protocol v1 binary socket (`FLASH_PLUGIN_SOCK`,
authenticated with `LOCAL_PEERPID`).

Third-party Rust crates use the exact same `"binary"` shape
(`#[flash_plugin::main]` / `run` / `run_sync`) — compiled from source via
`RustPluginBuilder` (`cargo build --release --locked`, audited with
`/usr/bin/otool -L` to allow only `/System/Library/` and `/usr/lib/`, and
SHA-256 pinned) — and any standalone binary speaking Protocol v1 over
`FLASH_PLUGIN_SOCK` works too. Rust (`flash_plugin`) is the sole maintained
SDK for Flash plugins.

All twenty-seven executable bundled plugins (including Apple-TCC and system
integrations such as `notes`, `reminders`, `contacts`, `calendar`, `processes`,
`media`, `system`, and `menus`) run out-of-process as standalone zero-`unsafe`
Rust binaries calling Flash's capability-gated `host.*` RPCs, while pure data
packs (`defaults`, and `emojis` via `sources[].catalog_file`) load with zero
child processes.

## Rust exemplars

1. **Command wrapper + host app query — `Plugins/screenshot` (unsandboxed).**
   The smallest useful plugin: manifest `commands` + `#[flash_plugin::commands]`
   mapping `CommandView` subcommands to Apple's `screencapture` via
   `run_command`, with the argv plan kept pure and unit-tested, and one
   `ctx.host().focused()` call (`host.app op="focused"`, `app_control`
   capability) returning `window_id` to capture the focused window without any
   CoreGraphics FFI.
2. **Host-brokered power assertions + bounded expiry timer — `Plugins/caffeinate`
   (default deny-all sandbox).** Takes `caffeinate on [--minutes=N]`, `off`,
   `toggle`, and `status` via `CommandView::integer("minutes")`, acquires and
   releases host-owned IOKit keep-awake assertions via `ctx.host().power_acquire`
   / `power_release` (`host.power`, `power_assertions` capability — auto-released
   on plugin stop or crash, needing zero `unsafe` and no `sandbox.mach`), arms a
   one-shot `ctx.after(..., TimerPriority::Low, ...)` deadline for bounded holds,
   publishes `state` via `ctx.status`, and returns `Alert::value("caffeinate", state)`.
3. **File-backed catalog with incremental diffing — `Plugins/snippets`
   (sandboxed).** Reads the TOML/JSON file named by
   `[plugins.snippets] file` (declared in `settings`, `watch_settings`, and
   `sandbox.fs_read_settings`),
   builds `ItemBuilder` rows with `.insert_text(...)`, and calls
   `ctx.catalog_publish("snippets.items", items)`. `CatalogTable` emits
   `state_set` initially and minimal `state_patch` deltas on subsequent edits;
   a broken file publishes an authoritative empty catalog via
   `ctx.catalog_clear` and warns once.
4. **Event-refreshed catalog + typed Apple Events + `host.open` —
   `Plugins/shortcuts` (sandboxed).** Lists macOS shortcuts via
   `ctx.host().ae(HostAeParams::ShortcutsList { .. })` (`apple_events` with
   `apple_events_targets = ["com.apple.shortcuts.events"]`), runs picked rows
   with `HostAeParams::ShortcutRun { name, .. }`, and launches Shortcuts via
   `ctx.host().open_app(...)` (`open` capability). Refreshes only on
   `core:session.opened`, `core:focus.changed`, and `core:config.changed`
   behind a `SingleFlight` (`RefreshGate`), skipping unchanged libraries via a
   cheap database size/mtime stamp.
5. **Host-fetched RSS carousel — `Plugins/feed` (default deny-all sandbox).**
   Fetches an allowlisted `https://` feed through `ctx.host().fetch_text(url)`
   (`network_fetch` + `fetch_settings = ["url"]` + `fetch_limits`), keeping the
   child network-denied. Publishes a host-rotated `StatusCarousel` with inline
   `Preview` hover documents and schedules refreshes via `ctx.every(...,
   TimerPriority::Low, ...)`.
6. **Observed system monitors + `host.hardware` + `host.wifi` — `Plugins/sysinfo`
   (default deny-all sandbox).** Samples CPU, GPU, memory, disks, network, and
   battery through `ctx.host().hardware_*()` (`host.hardware`, `hardware_metrics`
   capability — zero `unsafe`, zero `libc`, no `sandbox.mach`) and CoreWLAN
   metadata via `ctx.host().wifi(request_authorization)`. Uses `ObservedCadences`
   in `on_observed` so each domain's `ctx.every` timers run only while a surface
   actually displays one of its segments, and listens to `core:network.changed`,
   `core:volumes.changed`, and `core:power.changed` instead of polling mounts
   or interfaces.
7. **Query evaluator with background `host.fetch` — `Plugins/answers`
   (default deny-all sandbox).** Three synchronous, CPU-only engines (calculator,
   colors, timezones) behind `Plugin::evaluate` (`query.prefixes = ["="]`).
   Loads ECB exchange rates from `ctx.data_dir()` in `on_start` and refreshes
   every 6 hours via `ctx.host().fetch_text` + `ctx.every(...,
   TimerPriority::Low, ...)`.
8. **Event-driven multi-browser tabs, live history/bookmarks & navigation —
   `Plugins/chromium`, `Plugins/firefox`, and `Plugins/safari` (sandboxed,
   sharing `Plugins/crates/flash-browser-common`).** `chromium` and `safari`
   use `ctx.host().ae` (`safari` runs with zero `fs_read` and no SQLite), while
   `firefox` uses `ctx.host().ax_snapshot` (columnar `AxColumnarSnapshot`) +
   `ax_perform` plus Firefox's `recovery.jsonlz4` with no Apple Events. They
   install dynamic host-side AX filters via `ctx.subscribe(EventFilter::new()...)`,
   coalesce bursts with `Settle`, publish per-browser tab sources via
   `ctx.catalog_publish` (minimal `state_patch` deltas), serve `per_query` live
   history and bookmarks (`!ch`/`!cb`, `!fh`/`!fb`), handle core `tab` commands
   with the `PerformOutcome` trichotomy, and restore `flash-chromium://`,
   `flash-firefox://`, and `flash-safari://` routes in `PerformParams::Navigate`.
9. **Hints, fast commit-time revalidation, letter-search text grids, and
   persistent control-mode IPC — `Plugins/tmux`, `Plugins/wezterm`, and
   `Plugins/kitty` (unsandboxed, sharing
   `Plugins/crates/flash-terminal-common`).** Implements `Plugin::hints`,
   `Plugin::validate_hint` (`hints.validate` for fast commit-time single-target
   revalidation), `Plugin::text_grid`, and unified `window focus` / `tab` /
   `pane` commands over persistent tmux control-mode connections in
   `Plugins/tmux` (safe in copy-mode, zoomed panes, and popups, plus wrapped
   URLs) with direct WezTerm (`Plugins/wezterm`) and Kitty (`Plugins/kitty`)
   screen adapters when tmux is inactive, and maps terminal PIDs via
   `ctx.host().process_parents()` (`host.process_table`, `process_table`
   capability — zero `libproc` in the plugin).

Protocol conformance lives in `protocol/v1.json` and
`protocol/conformance.json` (compiled by `mise run build:protocol`) and is
verified across Swift (`PluginSchemaTests`) and Rust
(`Plugins/sdk/flash-plugin/src/conformance.rs` and `Plugins/sdk/probe`).
`mise run test:plugins` is the one-command Rust gate.

## Overriding what an app does for a command

No code needed: a manifest-only plugin (no `binary`) declares
`bindings`, keyed by the command line, and its entries win over the `defaults`
conventions for the apps it names:

```json
{
  "id": "example-app",
  "name": "Example App",
  "version": "0.1.0",
  "description": "What Example App does for Flash's commands",
  "bindings": {
    "tab new": { "com.example.app": "cmd+shift+n" },
    "tab close": { "com.example.app": ["cmd+k", "cmd+w"] },
    "window new": { "com.example.app": { "menu": ["File", "New Window"] } },
    "app print": { "com.example.app": false }
  }
}
```

Drop it in a directory, list it as `file:<path>` in `[plugins] third_party`,
and `t` in that app now sends Cmd-Shift-N. A bundle-id entry beats any
plugin-wide `""` entry; to cover a family of apps with `""` instead, scope the
plugin with `only_bundle_ids` (or `only_terminals`) and, between plugins that
both match, raise `priority`.

A plugin with a process goes one step further by performing a command itself:
a `commands[]` entry under Flash's topic
(`{"command": "tab", "subcommand": "close"}`) puts it in the source chain
ahead of every binding, with `confirm` on the entry when the command is
destructive, as on one of the plugin's own commands. The inspector's Mappings
page ("How commands resolve in <App>") shows which source or binding won and
which plugin declared it.

## The loop

```bash
mise run new:plugin -- myplugin "My Plugin" "What it does"   # standalone Rust scaffold
mise run build:plugins -- myplugin                           # build + sign standalone binary
tail -f ~/Library/Logs/Flash/flash.log                       # watcher restart + plugin logs
mise run test:plugin flash-plugin-myplugin                   # unit tests for one package
```

Drive the real Protocol v1 serve loop in tests over an in-memory duplex stream
with `flash_plugin::testing::WireHarness::standalone(plugin)`, and inspect
plugin logs, traces, and `doctor.check` diagnostics via `flash resident doctor`
and `[debug] log_level = "trace"`.

Contracts you must not break — the full statements live in
[plugin protocol](plugin-protocol.md) and `AGENTS.md`: publish through
`ctx.catalog_publish` (hash-only `state_set` / `state_patch`) and keep volatile
and static rows in separate sources; on transient failure don't publish (the
host keeps last-good) and clear only when a source is truly empty; keep
`evaluate` synchronous and I/O-free; check `call.is_cancelled()` in long
handlers; register timers through `ctx.every` / `ctx.after` / `ctx.wait` with
an explicit `TimerPriority`; filter noisy events host-side via `ctx.subscribe`;
and keep `plugin.mount` instant — startup work belongs in `on_start`.
