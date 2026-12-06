# Rust plugin SDK (`flash_plugin`)

The single-crate, zero-`unsafe` Protocol v1 runtime, direct binary codec, host
RPC client, and procedural macros for standalone Flash Rust plugin binaries.
Wire types, codecs, and constants are generated ahead of time from
`protocol/v1.json` into `Plugins/sdk/flash-plugin/src/generated.rs`
(`mise run build:protocol`), while `Plugins/sdk/flash-plugin-macros` (re-exported
directly by `flash_plugin`) supplies four compile-time attributes and derives:

- `#[flash_plugin::main]` / `#[flash_plugin::main(sync)]` — generates a
  standalone `fn main()` entrypoint and automatically embeds a verified
  `FLSHMETA` v1 manifest envelope from `<CARGO_MANIFEST_DIR>/manifest.json`
  inside the binary with zero `unsafe`.
- `flash_plugin::metadata!("manifest.json")` — constructs the `FLSHMETA` v1
  magic-framed, SHA-256-verified byte slice directly for custom entrypoints.
- `#[flash_plugin::commands]` + `#[command("topic subcommand")]` — generates
  typed `dispatch_command` / `perform_command` routers with compile-time
  two-word command validation.
- `#[derive(FlashSettings)]` — generates typed `from_config` decoders over
  `&BTreeMap<String, BinaryValue>`.

```toml
# Bundled plugins (inside the Plugins/ workspace):
[lints]
workspace = true

[dependencies]
flash_plugin = { path = "../sdk/flash-plugin" }

# External third-party plugins — pin a full commit SHA:
flash_plugin = { git = "https://github.com/aymericbeaumet/flash", rev = "<40-char-sha>" }
```

All bundled Rust plugins and SDK crates live in one Cargo workspace at
`Plugins/Cargo.toml`
(`Plugins/sdk/{flash-plugin,flash-plugin-macros,probe}`, `Plugins/crates/{flash-ai-common,flash-app-items-common,flash-browser-common,flash-terminal-common}`,
plus the 36 official plugin crates) with a single `Plugins/Cargo.lock`,
`[workspace.lints.rust] unsafe_code =
"forbid"` inherited by every crate via `[lints] workspace =
true`, a root `Plugins/clippy.toml`, and two workspace profiles (`plugin-dev` with `opt-level
= 2`, `lto = "thin"`, `panic = "abort"`; `release` with `opt-level =
"z"`, `lto = true`, `codegen-units = 1`, `strip = true`, `panic = "abort"` —
isolating faults at OS process boundaries).

Each official plugin builds as an independent standalone binary
(`Plugins/<id>/flash-plugin-<id>`, declared with
`"binary": "flash-plugin-<id>"` in `manifest.json` and carrying embedded
`FLSHMETA` v1 metadata), connecting back to the host's one-shot `AF_UNIX`
Protocol v1 socket (`FLASH_PLUGIN_SOCK`, verified via `LOCAL_PEERPID`).
Third-party Rust crates are compiled from source via `RustPluginBuilder`
(`cargo build --release --locked`, audited with `/usr/bin/otool -L` to link
only `/System/Library/` and `/usr/lib/`, and SHA-256 pinned).

Scaffold a new plugin with
`mise run new:plugin -- <id> "<Name>" "<description>"` — it generates
`manifest.json` (`"binary": "flash-plugin-<id>"`), a `Cargo.toml` inheriting
`[lints] workspace = true`, `src/lib.rs`, and `src/main.rs` exporting
`#[flash_plugin::main]`.

## Authoring shape

Implement the async [`Plugin`](#async-plugin-trait) trait, route commands with
`#[flash_plugin::commands]`, and generate `fn main()` with
`#[flash_plugin::main]` (default async `Plugin` on a `current_thread` Tokio
runtime via `flash_plugin::run`, or `#[flash_plugin::main(sync)]` for blocking
zero-Tokio `SyncPlugin` via `flash_plugin::run_sync`):

```rust
use flash_plugin::{CallCtx, CommandView, PerformOutcome, Plugin};

#[derive(Default)]
pub struct MyPlugin;

#[flash_plugin::commands]
impl MyPlugin {
    #[command("myplugin ping")]
    async fn ping(&self, _call: CallCtx, _cmd: CommandView<'_>) -> PerformOutcome {
        PerformOutcome::ok().message("pong")
    }
}

impl Plugin for MyPlugin {
    fn id(&self) -> &'static str {
        "myplugin"
    }

    async fn perform(&self, call: CallCtx, params: flash_plugin::PerformParams) -> PerformOutcome {
        self.dispatch_command(call, params).await
    }
}
```

In `src/main.rs` (or directly on a `Default` struct):

```rust
#[flash_plugin::main]
fn plugin() -> flash_plugin_myplugin::MyPlugin {
    flash_plugin_myplugin::MyPlugin
}
```

Plugins can also call `flash_plugin::run(MyPlugin)` or
`flash_plugin::run_sync(MyPlugin)` directly in `fn main()`.

### Async `Plugin` trait

Every method except `id` has a default no-op implementation:

- `id(&self) -> &'static str` — matches `manifest.json` `id`.
- `on_restore(&self, ctx: Context, snapshot: Vec<u8>)` — optional state restore
  invoked right after `plugin.mount` delivers a reload snapshot from the prior
  generation, before `on_start`.
- `on_start(&self, ctx: Context)` — runs asynchronously *after* `plugin.mount`
  has replied (and after `on_restore`, if a snapshot was present), so startup
  work never slows mounting.
- `on_snapshot(&self, ctx: Context) -> Option<Vec<u8>>` — optional bounded
  opaque binary state export (`<= 256 KiB`) invoked by `plugin.snapshot`
  immediately before a blue-green reload.
- `on_event(&self, ctx: Context, event: Event)` — receives host events matching
  the manifest `listen` globs and any dynamic `ctx.subscribe(...)` rules.
  (`core:poll:<name>` ticks dispatch automatically to registered timers;
  `core:log_level.changed` updates the atomic log level automatically.)
- `on_config(&self, ctx: Context, config: BTreeMap<String, BinaryValue>)` —
  called when plugin settings arrive in `plugin.mount` or update via
  `core:config.changed`. Decode typed config structs cleanly with
  `#[derive(FlashSettings)]`.
- `on_observed(&self, ctx: Context, segments: Vec<String>)` — called on
  `core:status.observed` with the plugin's currently visible segment names.
- `evaluate(&self, query: &str) -> Vec<Item>` — synchronous CPU-only
  per-keystroke evaluator (`items.query` with `source: None`, 50 ms deadline).
- `query(&self, call: CallCtx, params: ItemsQueryParams) -> Result<Vec<Item>, String>`
  — unified `items.query` handler (defaults to calling `evaluate` when
  `params.source` is `None`; override for live sources with `params.source`).
- `hints(&self, call: CallCtx, params: HintsCollectParams) -> HintsCollectReply`
  — live hint targets in global NSScreen coordinates.
- `text_grid(&self, call: CallCtx, params: HintsTextGridParams) -> Option<HintsTextGridReply>`
  — live cell-grid text capture for letter search (`s`).
- `validate_hint(&self, call: CallCtx, params: HintsValidateParams) -> Option<HintsValidateReply>`
  — fast commit-time single-target revalidation (`hints.validate`). Returning
  `None` replies `reply_unhandled` so the host falls back to `hints.collect`.
- `perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome` —
  handles `PerformParams::Resolve`, `PerformParams::Command`, and
  `PerformParams::Navigate` with the universal trichotomy:
  - `PerformOutcome::ok()` (+ `.target_pid()`, `.navigation_url()`,
    `.message()`, `.alert(Alert::message(...) | Alert::value(...).widest_value(...))`)
  - `PerformOutcome::unhandled()` — not my context; host may fall back
  - `PerformOutcome::fail(msg)` — mine, but it broke; host must not fall back
- `doctor_check(&self, call: CallCtx) -> DoctorCheckReply` — self-diagnostic
  check (`doctor.check`) integrated into `flash resident doctor`.
- `on_service_call(&self, call: CallCtx, params: ServiceCallParams) -> Option<Result<ServiceCallReply, String>>`
  — host-mediated peer service handler (`service.call`); returning `None`
  replies `reply_unhandled`.
- `on_shutdown(&self, ctx: Context)` — runs on `shutdown(SHUT_WR)` EOF before
  exit.

`CommandView::from_params(&params)` borrows a `PerformParams::Command` and
exposes typed accessors for host-validated arguments: `name()`, `query()`,
`value(flag)`, `integer(flag)`, `flag(flag)`, `positional()`, `count`,
`context`, `confirmed`, `variant()` (`Option<SubmitVariant>`), and
`target_pid()`.

### Standalone binaries, embedded `FLSHMETA` v1 metadata, and `SyncPlugin`

Official and third-party Rust plugins declare `"binary": "flash-plugin-<id>"`
in `manifest.json` and run as isolated OS processes connecting to the host's
one-shot mode-`0600` `AF_UNIX` socket (`FLASH_PLUGIN_SOCK`).

- **`#[flash_plugin::main]` (`flash_plugin::run`):** runs an async `Plugin` on a
  single-threaded `current_thread` Tokio runtime with buffered 64 KiB `AF_UNIX`
  reads, direct zero-AST Protocol v1 binary framing, and vectored `writev`
  writes — 100% safe Rust with zero raw file descriptors and zero `unsafe`. It
  also embeds `<CARGO_MANIFEST_DIR>/manifest.json` safely inside the compiled
  binary as a SHA-256-verified `FLSHMETA` v1 envelope so `BinaryMetadataReader`
  can inspect or load the plugin even when `manifest.json` is absent.
- **`#[flash_plugin::main(sync)]` (`flash_plugin::run_sync`):** simple blocking
  plugins that need no async runtime can implement `SyncPlugin` (`id`,
  `on_start`, `on_event`, `evaluate`, `query`, `perform`, `on_shutdown`) and
  connect directly over blocking `std::os::unix::net::UnixStream` without
  initializing Tokio.

## `Context` and `CallCtx`

`Context` is `Arc`-backed and cheap to clone across tasks. Request handlers
(`query`, `hints`, `text_grid`, `validate_hint`, `perform`, `doctor_check`,
`on_service_call`) receive `CallCtx`, which dereferences directly to `Context`
and adds request-scoped cancellation and tracing:

- `call.is_cancelled()` / `call.cancelled().await` — fires when the host sends
  `Frame::Cancel` or the request reaches `deadline_ms`.
- `call.trace()` — active interaction trace ID (also propagated automatically
  through Tokio task-local storage into `ctx.log*` and `ctx.host().*`).
- `call.deadline()` / `call.remaining()` — remaining wall-clock budget.

Key `Context` surfaces:

- **Incremental catalogs (`CatalogTable`):** `ctx.catalog_publish(source, items)`
  diffs `items` against a hash-only `HashMap<id, u64>` (FNV-1a 64-bit, never
  retaining a duplicate `Vec<Item>`). It emits `state_set` on key
  `catalog:<source>` for the first publish or diffs larger than
  `PATCH_MAX_OPS` (2,048), emits minimal `state_patch` (`upsert` + `remove`)
  deltas on subsequent changes, and suppresses no-ops completely.
  `ctx.catalog_clear(source)` publishes an authoritative empty catalog. Build
  rows with `ItemBuilder::new(id, title)` (`.source()`, `.subtitle()`,
  `.url()`, `.metadata()`, `.kind()`, `.location()`, `.current_location()`,
  `.finishes_command()`, `.navigation_url()`, `.bundle_id()`, `.pid()`,
  `.payload()`, `.payload_json()`, `.aliases()`, `.keywords()`, `.copy_text()`,
  `.insert_text()`, `.open_url_effect()`, `.confirm()`, `.priority()`,
  `.order()`, `.icon(ItemIcon)`, `.frecency_key()`, and
  `.variant(SubmitVariant, ItemVariant)`) or
  `Item::copy_answer(id, title, subtitle)` via `ItemExt`.
- **Status (`StatusPublisher`):** `ctx.status(entries)` deduplicates by hash
  and emits `state_set` on key `"status"` only for changed segments.
  `ctx.observed_segments()` and `ctx.is_segment_observed(name)` inspect the
  latest `core:status.observed` set. `Markup`, `Preview`, `Style`, `Color`,
  `Table`, `History`, `Published`, `StatusCarousel`, `StatusSegment`, and
  IEC/rate/duration/sparkline formatters are built directly into `flash_plugin`
  for styled text and inline hover previews (bounded by
  `MAX_INLINE_PREVIEW_ENCODED_BYTES` = 16,384 bytes).
- **Dynamic host-side event filtering (`EventFilter`):**
  `ctx.subscribe(EventFilter::new().event(...).ax(pid, bundle_id, notifications))`
  (or `ctx.subscribe_rules(rules)`) emits `Frame::Sub` (deduplicated against
  the last sent rule set) so the host drops unmatched events (for instance,
  noisy `AXValueChanged` notifications or unrelated PIDs) before serialization.
  `ctx.running_applications()` reads the host-maintained app snapshot, and
  `AppWatch` filters app/focus events to a plugin's target bundle IDs.
- **Host clock (`HostClock`):** plugins never arm local timers or sleep to
  schedule work.
  - `ctx.every(period, TimerPriority::High | Normal | Low, cb) -> TimerHandle`
    registers a repeating timer (`set_period`, `cancel`).
  - `ctx.after(delay, priority, cb) -> Deadline` registers a one-shot deadline
    (`is_pending`, `cancel`).
  - `ctx.wait(delay, priority).await` awaits a one-shot host-clock delay and
    cancels automatically if dropped early.
  - `ObservedCadences` gates repeating timers behind `core:status.observed`
    (`every`, `observe`, `observed`).
  - `Settle<K>` implements trailing-edge debounce with a max-wait ceiling on
    the host clock (`new`, `schedule`, `schedule_arc`).
  - `SingleFlight` (alias for `RefreshGate`) serializes overlapping refreshes
    (`run`, `try_run`) and snapshots `running_applications()` after acquiring
    the lock.
  Every timer update publishes the plugin's active timer map via `state_set`
  key `"timers"`; ticks arrive as `event` `core:poll:<name>` and dispatch
  straight to the registered closure.
- **Pre-gated atomic logging:** `ctx.log_enabled(level)` checks an `AtomicU8`
  populated from `plugin.mount` and `core:log_level.changed`. When a level is
  suppressed, `ctx.log`, `ctx.log_fields`, `ctx.error`/`warn`/`info`/`debug`/`trace`,
  and zero-allocation `ctx.log_lazy` / `debug_lazy` / `trace_lazy` return
  immediately without formatting or emitting a `log` frame.
- **Typed host RPCs (`ctx.host()`):** borrows `HostClient<'_>` covering all
  twelve Protocol v1 host RPCs (`open_url`, `open_url_if_handled`, `open_app`,
  `open`, `fetch`, `fetch_with`, `fetch_text`, `activate`, `focused`,
  `post_keys`, `ax_snapshot(AxSnapshotRequest)`, `ax_perform`, `ax_set`,
  `ax_select_child`, `ae(HostAeParams)`, `wifi`, `power_acquire`,
  `power_release`, `process_parents`, `process_list`, `process_tree`,
  `hardware_cpu`, `hardware_gpu`, `hardware_memory`, `hardware_storage`,
  `hardware_interfaces`, `hardware_routes`, `hardware_power`, `service_call`,
  `emit`, `status_read`, and `call_raw`). See
  [Plugin host RPCs](plugin-host-rpcs.md).
- **Config, host context & directories:** `ctx.data_dir()`, `ctx.cache_dir()`,
  `ctx.host_context_value(key)`, `ctx.browser_engines()`
  (`BTreeMap<String, String>` from `host_context["browser_engines"]`),
  `ctx.terminal_emulators()` (`Vec<String>` from
  `host_context["terminal_emulators"]`), `ctx.config_value(key)`
  (`Option<BinaryValue>`), `ctx.config_str(key)`,
  `ctx.config_bool(key)`, `ctx.config_i64(key)`, `ctx.config_f64(key)`,
  `ctx.config_json::<T>(key)`, `ctx.config_all()`
  (`BTreeMap<String, BinaryValue>`), or derive `#[derive(FlashSettings)]`.
- **Bounded subprocesses:** `run_command(&ctx, argv, timeout)` and
  `run_command_with_slow_threshold` run a child with 2 MiB stdout/stderr caps,
  process-group termination on timeout, and a `slow subprocess` warning past
  the threshold.

## Async rules and admission limits

`flash_plugin::run` builds a single-threaded `current_thread` Tokio runtime.
Zero `unsafe` code is enforced workspace-wide (`[workspace.lints.rust]
unsafe_code = "forbid"`, `[lints] workspace = true`, plus lexical checks in
`mise run guardrails` and `mise run test:plugins -- --lane lint`), blocking I/O
is banned via `Plugins/clippy.toml` (`std::fs::*`, `std::process::Command`),
and the host-clock rule is enforced via `mise run guardrails` (no
`tokio::time::sleep`, `sleep_until`, or `interval` outside tests). Keep
`evaluate` synchronous and CPU-only (< 10 ms against the 50 ms deadline).

Per-plugin admission bounds are generated from `protocol/v1.json`
`transport_limits`:

- Frame cap: 10 MiB (`FRAME_BYTES`) in both directions.
- Concurrent host requests per plugin: 16 (`PLUGIN_REQUESTS`, 32 MiB budget);
  excess requests receive `plugin request capacity exceeded`.
- Concurrent outbound host RPCs: 64 (`PLUGIN_HOST_CALLS`).
- Outbound write queue: 64 frames / 16 MiB, flushed in batches with vectored
  `writev`.
- Event mailbox: 256 frames / 16 MiB plus 256 coalescing replacement slots for
  state-signal events (`host_events.replacement` in `protocol/v1.json`).

## Testing

`flash_plugin::testing::TestHarness` tests plugin logic in-process with zero
sockets or subprocesses:

```rust
#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::testing::TestHarness;

    #[tokio::test]
    async fn refresh_publishes_catalog() {
        let mut harness = TestHarness::new("shortcuts");
        let ctx = harness.context();
        // call your handler, inspect emitted frames:
        let _catalogs = harness.drain_catalog();
    }
}
```

`TestHarness` helpers: `with_json_config`, `with_config`, `context()`,
`call_ctx()`, `data_dir()`, `drain()`, `next_frame()`, `next_host_call()`,
`reply_host_ok(id, &val)`, `reply_host_raw(id, bytes)`, `reply_host_err(id, msg)`,
`deliver_timer_tick(name)`, `drain_status()`, `drain_timers()`, `drain_subs()`,
and `drain_catalog()`.

`flash_plugin::testing::WireHarness` runs the full Protocol v1 serve loop over
an in-memory duplex stream speaking 16-byte direct binary frames via
`WireHarness::standalone(plugin)`, with `send`, `recv`, `recv_reply`, and
`close`.

Protocol wire conformance lives in `protocol/conformance.json` and runs in
both Rust (`Plugins/sdk/flash-plugin/src/conformance.rs` and `Plugins/sdk/probe`)
and Swift (`Tests/FlashTests/Plugins/PluginSchemaTests.swift`). Run the full
Rust gate with `mise run test:plugins`, or test a single workspace package with
`mise run test:plugin flash-plugin-tmux` (or `mise run test:plugin flash_plugin`).

## Iteration loop

```bash
mise run build:plugins -- <id>               # rebuild + sign that plugin's standalone binary
mise run test:plugin flash-plugin-<id>       # unit tests for one workspace package
mise run test:plugins -- --lane all          # full lint, units and dev binary builds
```

`mise.toml` sets `CARGO_TARGET_DIR = build/plugin-target`, keeping build
artifacts outside the watched `Plugins/` tree. `build:plugins` swaps signed
`Plugins/<id>/flash-plugin-<id>` binaries atomically, which the dev resident
detects and reloads automatically (~300 ms debounce) while retaining catalogs
across reloads.
