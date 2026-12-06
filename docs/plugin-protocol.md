# Plugin protocol

This is the complete, language-agnostic **Protocol v1** contract between Flash
and out-of-process plugins: any standalone executable that connects to the
one-shot `AF_UNIX` socket named by `FLASH_PLUGIN_SOCK` and speaks its fixed
16-byte binary header + direct zero-AST binary wire format is a valid plugin.

Official Rust plugins use the single-crate, zero-`unsafe`
[`flash_plugin`](plugin-rust-sdk.md) SDK and compile as independent standalone
binaries (`Plugins/<id>/flash-plugin-<id>`) with embedded `FLSHMETA` v1
manifest metadata, while the [cookbook](plugin-cookbook.md) walks through real
exemplars. Read this page to debug at the wire, implement a custom client, or
know exactly what the SDK does.

## Overview

Three parties take part:

- **The host** is the Flash resident. It spawns plugins, owns their lifetime,
  sends requests and filtered events, stores keyed state (catalogs, status
  segments, host-clock timers), and performs every privileged macOS action on
  their behalf.
- **The plugin** is one of two kinds:
  1. **Declarative data packs (`PluginDataPack`, no `"binary"`):** zero-process
     packs (`defaults` for app bindings, browser engines, terminal emulators,
     and hint metadata;
     `emojis` serving `Plugins/emojis/emojis.json` via `sources[].catalog_file`
     and `query_aliases`) loaded directly by the host with zero child processes.
  2. **Isolated standalone child processes (`"binary"`):** all twenty-seven
     executable official Rust plugins (`#[flash_plugin::main]`, declared with
     `"binary": "flash-plugin-<id>"` in `manifest.json` and embedding verified
     `FLSHMETA` v1 binary metadata) and every third-party Rust crate (compiled
     and `/usr/bin/otool -L` audited by `RustPluginBuilder`) or prebuilt
     executable run in their own OS process — Seatbelt-sandboxed by default
     (`answers`, `caffeinate`, `calendar`, `chromium`, `clipboard`, `contacts`,
     `feed`, `firefox`, `marks`, `media`, `menus`, `notes`, `ollama`,
     `polisher`, `processes`, `reminders`, `safari`, `scratchpad`,
     `searchproviders`, `shortcuts`, `snippets`, `sysinfo`, `system`,
     `telemetry`, `tiling`, `webai`)
     or explicitly `"sandbox": false` (`antigravity`, `claude`, `codex`,
     `grok`, `kitty`, `monitors`, `screenshot`, `startup`, `tmux`, `wezterm`) — speaking Protocol v1 direct binary frames over a one-shot
     per-plugin `AF_UNIX` `SOCK_STREAM` socket (`FLASH_PLUGIN_SOCK`, mode
     `0600`, peer-authenticated via `LOCAL_PEERPID == childPID` and immediately
     `unlink()`ed).
- **The manifest** (`manifest.json` at the plugin's root, or verified embedded
  `FLSHMETA` v1 binary metadata read by `BinaryMetadataReader` when
  `manifest.json` is absent) declares what the plugin provides: flashlight
  sources, an evaluator, hints, commands, bangs, status segments, key mappings
  and app bindings, plus the capabilities, `binary` filename, and sandbox
  allowances it needs. `ManifestIndexCache` stores parsed manifests in a binary
  PropertyList cache (`FLMC` v1 header) keyed by
  `(path, mtime, ctime, size, inode)`.

```
 host                                          plugin
  │ spawn (scrubbed env, FLASH_PLUGIN_SOCK, seatbelt)  │
  │ ◀── connect(FLASH_PLUGIN_SOCK) ────────────────────│  verify LOCAL_PEERPID, unlink()
  │ ── call plugin.mount (tag 1) {v:1, log_level, …} ▶│
  │ ◀── reply_ok (tag 1) {ok:true, v:1, plugin_id} ────│  reply at once
  │ ── event core:apps.changed ───────────────────────▶│  running-apps snapshot
  │ ◀── sub [EventRule…] ──────────────────────────────│  host-side event filters
  │ ◀── state_set / state_patch (catalog:*, status, timers) │  keyed state store
  │ ── call items.query · hints.collect · hints.validate · perform ▶│  cancelable RPCs
  │ ── cancel (call_id) ──────────────────────────────▶│  cooperative cancel
  │ ◀── reply_ok | reply_unhandled | reply_error ──────│  at most one reply each
  │ ◀── call host.* (tags 64..=81) ────────────────────│  18 host RPCs
  │ ── event core:… ──────────────────────────────────▶│  filtered by listen & sub
  │ ◀── log {level, msg, fields, trace?} ──────────────│  pre-gated by log_level
  │ shutdown(SHUT_WR) EOF                              │  clean up, exit 0
```

What the host starts depends on the manifest: a plugin with pushed `sources`,
`query`, `hints`, `status` or `listen` is resident (a status-only plugin runs
while a surface reads its segments), one that only declares `commands`,
`bangs`, `navigation` or live `sources` starts on first use, and a manifest
without `binary` is a declarative data pack that never spawns
([details](#process-model-and-lifecycle)).

## Quick start

A complete Protocol v1 session with a standalone plugin declaring one source
(`example.items`), an evaluator for `=`, a command (`example run`), and the
`open` capability. On the wire, every frame below is a fixed 16-byte
little-endian header
`[u32 LE payload_len][u16 LE flags=0][u8 frame_kind][u8 method_tag][u64 LE call_id]`
followed by its direct zero-AST binary payload (shown schematically below);
`▶` is host → plugin, `◀` is plugin → host:

```text
▶ call       tag=1  (plugin.mount)   id=1  {protocol_version:1, log_level:Info, config:{…}}  deadline_ms=5000
◀ reply_ok   tag=1  (plugin.mount)   id=1  {ok:true, protocol_version:1, plugin_id:"example"}
▶ event      tag=0                   id=0  name="core:apps.changed" payload={running_applications:[…]}
◀ state_set  tag=0                   id=0  Catalog {source:"example.items", items:[Item{id:"home", title:"Example home", url:"https://example.com"}]}
◀ state_set  tag=0                   id=0  Timers  {registrations:{"refresh": Every{seconds:300, priority:Low}}}
▶ call       tag=3  (items.query)    id=2  {query:"=2+2"}  trace="k3x9" deadline_ms=50
◀ reply_ok   tag=3  (items.query)    id=2  {items:[Item{id:"ans:0", title:"4", effect:CopyText("4")}]}
▶ event      tag=0                   id=0  name="core:poll:refresh" payload={}
◀ log        tag=0                   id=0  level=Info msg="refreshed" fields={"rows":"1"}
▶ call       tag=7  (perform)        id=3  Command{command:"example", subcommand:"run", args:[]}  deadline_ms=10000
◀ call       tag=64 (host.open)      id=1  {url:"https://example.com"}
▶ reply_ok   tag=64 (host.open)      id=1  {opened:true, bundle_id:"com.apple.Safari"}
◀ reply_ok   tag=7  (perform)        id=3  {message:"Opened"}
```

Step by step:

1. **Mount.** The host sends `call` `plugin.mount` (`MethodTag` `1`) with
   `protocol_version: 1`, its active `log_level`, optional per-plugin `config`,
   optional reload `snapshot`, and optional `host_context`. The plugin replies
   immediately before starting background work.
2. **Seed.** The host sends `core:apps.changed` with the running-apps snapshot.
3. **Keyed state.** The plugin replaces its catalog (`state_set` on
   `catalog:example.items`, followed by incremental `state_patch` deltas on
   later updates) and registers host-clock timers (`state_set` on `timers`).
4. **Query.** As the user types `=2+2`, the host calls `items.query` (omitting
   `source` for synchronous evaluators; naming `source` for live sources) with
   a 50 ms `deadline_ms` and the interaction's `trace` ID.
5. **Tick & log.** Registered timers fire as `core:poll:<name>` events.
   Diagnostics go out as `log` frames only when `level` passes the host's
   active `log_level`.
6. **Perform & host RPC.** `:example run` arrives as `call` `perform`
   (`MethodTag` `7`). The plugin calls `host.open` (`MethodTag` `64`) using its
   own independent `call_id` counter (`1`), receives `reply_ok`, and finishes
   request `3`.

When Flash quits or reloads the plugin, the host half-closes the socket with
`shutdown(SHUT_WR)`; EOF signals clean shutdown and exit `0`.

## Process model and lifecycle

Out-of-process plugins are Flash-owned standalone child processes. Every
executable official Rust plugin compiles as an independent zero-`unsafe`
binary (`Plugins/<id>/flash-plugin-<id>`, declared with
`"binary": "flash-plugin-<id>"` in `manifest.json` and embedding verified
`FLSHMETA` v1 binary metadata via `#[flash_plugin::main]`, `panic = "abort"`,
`[workspace.lints.rust] unsafe_code = "forbid"`), each running in its own OS
process — Seatbelt-sandboxed by default unless `"sandbox": false` — alongside
zero-process declarative data packs (`defaults`, `emojis`).

Release builds keep macOS Hardened Runtime and strict library validation
enabled across `flash` and every bundled plugin binary. Third-party plugins
are listed in `[plugins] third_party` as `github:user/project@<commit-sha>`
(full 40-character SHA, mandatory — the materializer fetches exactly that
commit and refuses a mismatched or dirty checkout) or `file:<path>`.

Third-party Rust crates are compiled from source by `RustPluginBuilder`
(`cargo build --release --locked`, audited with `/usr/bin/otool -L` to allow
only `/System/Library/` and `/usr/lib/`, and SHA-256 pinned); prebuilt
executables run directly from the relative filename declared in
`manifest.json` `"binary"` (inside the plugin root, refusing path separators,
`..`, and symlink escapes) with no shell wrap and no automatic install script
execution.

Each spawned child receives a scrubbed environment plus:

- `FLASH_PLUGIN_SOCK` — absolute path to a per-plugin one-shot `AF_UNIX`
  `SOCK_STREAM` socket created mode `0600` in a private temporary directory
  (zero extra file descriptors are inherited; stdin/stdout are `/dev/null` and
  stderr is a dedicated diagnostic pipe).
- `FLASH_PLUGIN_ID`
- `FLASH_PLUGIN_VERSION`
- `FLASH_PLUGIN_DATA_DIR`

Plugin settings (`[plugins.<id>]`) are **not** passed via environment variables:
they are delivered inside `plugin.mount` (`PluginMountParams.config`) and
updated live via `core:config.changed`. Flash builds a scrubbed environment
containing only basic locale/path/process keys plus the four variables above;
ambient tokens, agent sockets, SDK search paths, and login-shell secrets are
not inherited — put credentials in the plugin's config table. A child is
spawned only once the host's login environment has resolved, so its `PATH` is
the user's; a resolution that fails keeps the seeded one.

**Activation.** Unless it declares `publish_then_exit` (below), a plugin is
*resident* — started at launch and kept running — iff its manifest declares
pushed `sources`, `query`, `hints`, `status`, or `listen` without live
sources. A plugin declaring only on-demand surfaces (`commands`, `bangs`,
`navigation`, live `sources`) is *on-demand*: it stays inactive until its
first `perform` or `items.query`, which starts it, and then it stays active
normally.

The `perform` deadline comfortably absorbs the startup budget. A live
`items.query` waits for the child up to the `startup` deadline, and its own
`search` (1 s) deadline starts when the request is written: the first query
scoped to a cold plugin is answered, and while the child starts only the
newest query of a source waits. Manifest-only plugins (without `binary`) never
spawn at all.

A *live-bound* plugin — live `sources` with no pushed `sources`, `query`,
`hints` or `status`, its `listen` subscriptions presumed to feed those rows
— is on-demand too: nothing reads its rows until a query is scoped to them,
so the events keep no process. It hears them from its first `items.query` or
`perform` on, starting from the running-apps snapshot every new child gets.

An on-demand plugin is *warm* when a configured mapping (any mode or app
scope, an enabled status-bar click, or a plugin's `mappings`) runs one of
its commands. Ten seconds after each reconcile the host starts every warm
on-demand plugin that is still idle, so the first keypress does not wait on
process creation. See
[warm plugins](plugin-performance.md#process-creation-and-warm-plugins).

A *status-bound* plugin — `status` with no pushed `sources`, `query` or
`hints`, its `listen` subscriptions presumed to feed those segments — is
resident only while the configuration reads one of its segments: on the
enabled status bar, in one of its text popups (open or not, so opening one
spawns nothing), in a desktop widget or in a monitor; otherwise it is
on-demand.

A config reload that starts reading it activates it; one that stops reading it
deactivates it and returns it to on-demand, unless it has run a `perform` or a
mapping keeps it warm: once a command has run, the plugin stays active because
it may hold plugin-lifetime state (such as `caffeinate`'s host-owned
`host.power` assertions, which auto-release when the plugin stops).

It stops only on `plugins reload`, a change to its files or settings, being
disabled, a crash or Flash quitting. `:plugins show` reports the effective
activation.

A *publish-then-exit* standalone plugin (manifest
`"lifecycle": "publish_then_exit"`) provides static data and nothing else:
`binary` and pushed `sources`, none of the surfaces a live child serves
(`hints`, `query`, `status`, `listen`, `commands`, `bangs`, `navigation`, or
`live` sources). It answers `plugin.mount`, publishes its catalog in
`on_start`, and exits `0` on its own.

The host drains its transport to EOF, keeps the catalog as it keeps every
catalog across restarts, reports the plugin as `published`, and counts the
exit as success (no restart, no failure budget spent, no events delivered). A
perform for it is `unhandled`, so its items must carry host effects
(`copy_text`, `insert_text`, `open`).

The host runs it again only when its settings, a `watch_settings` file, its
files, or `plugins reload` change it. (Among bundled plugins, `emojis` is a
pure declarative data pack serving `Plugins/emojis/emojis.json` via
`sources[].catalog_file` with zero process, and `snippets` runs as a
lightweight standalone sandboxed binary with `watch_settings: ["file"]`, so no
bundled plugin uses `publish_then_exit`.)

A standalone third-party manifest for static data can still declare a watched
file without live surfaces:

```json
{
  "id": "catalog",
  "name": "Catalog",
  "version": "0.1.0",
  "description": "Static items from a configured file",
  "binary": "flash-plugin-catalog",
  "lifecycle": "publish_then_exit",
  "settings": {
    "file": { "type": "string", "description": "The file of items to publish." }
  },
  "watch_settings": ["file"],
  "sources": [
    { "name": "catalog.items", "type": "items", "kind": "locations", "priority": "normal" }
  ]
}
```

**Lifecycle state machine.**

```
initial / idle → launching → running
                    │          │
                    └──────────┴── failure → backoff → launching
                                                │
                                       budget exhausted → failed
running → exit 0 (publish_then_exit) → published (catalog kept; reload restarts)
stop → stopped (all attempt work invalidated)
```

`launching` = spawned, awaiting the `FLASH_PLUGIN_SOCK` connect +
`plugin.mount` reply; the host dispatches no other requests and no events
until `running`. Restarts back off linearly (1..30 s); after five retries
within 300 s, another failure parks the plugin in `failed` (recover with
`:plugins reload` or a plugin-file change).

Successful `plugin.mount` does not reset the rolling failure budget; even a
mount-then-crash loop parks, and a status-bound plugin that stops being
observed keeps its budget too. Lifecycle transitions belong to attempt
generations. Stop/reload invalidates pending retries and transport work.
Rejected `plugin.mount` replies park immediately. The published catalog
survives crashes and restarts (see `state_set`) and is dropped on `failed` or
unload.

A planned reload can request `plugin.snapshot` (<= 256 KiB) and pass that
opaque binary state into the replacement process's `plugin.mount`, while
keeping the previous status values for up to ten seconds until each is
republished, measured from the newest replacement; any other teardown clears
them.

In-flight `perform`s settle as errors. A reload restarts only what changed: an
unchanged definition keeps its catalog, a changed one is rebuilt from scratch,
and an invalid replacement keeps the last valid one running and reports its
load error. The details are under
[For Flash contributors](#for-flash-contributors).

**Shutdown.** There is no shutdown RPC. The host half-closes the socket with
`shutdown(SHUT_WR)`; **EOF on the transport is the shutdown signal** — flush
cleanup and exit `0`. The host waits `shutdown_grace` (1 s), then SIGTERM, then
(+0.5 s) SIGKILL.

**Liveness.** There is no periodic heartbeat. The process termination handler
catches child exit; a hung request is caught by its own deadline. The one
residual probe: if the host has received *no frame at all* from a plugin for
`idle_before_ping` (60 s) and has nothing in flight, it sends `ping`; one
missed reply (10 s) tears down and restarts.

Any inbound frame resets the idle clock. A blocking single-threaded plugin
(`SyncPlugin`) is fully conformant: pings never race in-flight requests. The
host checks idleness on one shared low-priority sweep at half that threshold
(registered only while a plugin runs, held while the displays sleep), so the
ping follows 60–90 s of silence; a chatty plugin is never pinged and costs no
wake-up.

## Transport and framing

**Transport.** Transport is exclusively a per-plugin one-shot Unix domain
stream socket (`AF_UNIX`, `SOCK_STREAM`). Before spawning a child, the host
creates a listening socket at a unique path in its private temporary
directory, sets mode `0600`, spawns the child with
`POSIX_SPAWN_CLOEXEC_DEFAULT` (stdin and stdout attached to `/dev/null`,
stderr attached to a pipe, zero extra inherited FDs), and passes the socket
path in `FLASH_PLUGIN_SOCK`.

The child connects to `FLASH_PLUGIN_SOCK` using standard safe socket I/O (zero
raw FDs, zero `unsafe`). On `accept()`, the host reads `LOCAL_PEERPID`
(`getsockopt` on `SOL_LOCAL`), rejects any peer whose PID does not equal
`childPID`, and immediately `unlink()`s the socket path and closes the
listener descriptor.

Both ends batch outbound frames with zero-copy scatter-gather `writev`
(`PluginSocketOutbox` writes `[iovec(header), iovec(payload)]` without copying
payloads into a combined buffer). stderr is always reserved for human-readable
diagnostics (logged as whole lines up to 4 KiB each, at most 20 per 10 s,
never treated as protocol frames or plugin failure).

**Fixed 16-byte binary frame header.** Every frame on the wire has a fixed
16-byte little-endian header followed by `payload_len` bytes of direct zero-AST
binary payload:

```
┌──────────────────┬──────────────┬────────────────┬────────────────┬──────────────────┬─────────────────────────┐
│ payload_len (4B) │ flags (2B)   │ frame_kind (1B)│ method_tag (1B)│ call_id (8B LE)  │ payload (payload_len B) │
│ u32 LE           │ u16 LE = 0   │ u8 (1..=10)    │ u8             │ u64 LE           │ direct binary           │
└──────────────────┴──────────────┴────────────────┴────────────────┴──────────────────┴─────────────────────────┘
```

- `payload_len` (`u32 LE`, bytes `0..4`): payload byte length in
  `0 ..= 10,485,760` (`min_payload_bytes = 0`, `frame_bytes = 10 MiB`). A length
  above 10 MiB is a fatal framing error. `reply_unhandled` and `cancel` MUST
  carry `payload_len = 0`.
- `flags` (`u16 LE`, bytes `4..6`): reserved; MUST be `0`. Any non-zero flag is
  a fatal header error.
- `frame_kind` (`u8`, byte `6`): discriminates the 10 frame kinds across the
  four orthogonal primitives:
  - `1` = `call`
  - `2` = `reply_ok`
  - `3` = `reply_unhandled`
  - `4` = `reply_error`
  - `5` = `cancel`
  - `6` = `state_set`
  - `7` = `state_patch`
  - `8` = `sub`
  - `9` = `event`
  - `10` = `log`
  Any other byte is a fatal header error.
- `method_tag` (`u8`, byte `7`): identifies the RPC method on `call`,
  `reply_ok`, `reply_unhandled`, and `reply_error` frames (`1..=63` Host →
  Plugin, `64..=127` Plugin → Host). MUST be `0` on `cancel`, `state_set`,
  `state_patch`, `sub`, `event`, and `log`. Unknown or non-zero tags where `0`
  is required are fatal header errors.
- `call_id` (`u64 LE`, bytes `8..16`): positive monotonic sender-local ID
  (`>= 1`) on `call`, `reply_ok`, `reply_unhandled`, `reply_error`, and
  `cancel`; MUST be `0` on `state_set`, `state_patch`, `sub`, `event`, and
  `log`.

**Direct zero-AST binary encoding.** Payloads encode directly to and from typed
Swift and Rust structs with no self-describing envelope and zero intermediate
AST allocations:

- Scalars: `bool` (`0x00` / `0x01`), `u8`, little-endian `u16`, `u32`, `u64`,
  `i32`, `i64`, and IEEE-754 little-endian `f64`.
- Strings and byte slices: `[u32 LE byte_len][bytes]` (UTF-8 strictly validated
  on strings).
- Optionals: `0x00` for `None`, `0x01` followed by the encoded value for `Some`.
- Enums and tagged unions: `u8` discriminant tag followed by variant fields.
- Sequences: `[u32 LE count][elem_0 … elem_{n-1}]`.
- Maps: `[u32 LE count]` followed by `[key_string][value]` entries in ascending
  key order; decoders reject duplicate keys atomically.
- Untyped slots (`any` / `BinaryValue`, used only for config maps, event
  payloads, and AX extra attributes): `u8` value tag (`0=Null`, `1=Bool`,
  `2=Int(i64)`, `3=Uint(u64)`, `4=Float(f64)`, `5=String`, `6=Bytes`,
  `7=Array`, `8=Map`), strictly bounded by `max_nesting_depth = 64`.
- Strict consumption: trailing unread bytes after decoding a frame payload are
  a fatal decode error.

**Four orthogonal primitives (`FrameKind`).**

| Primitive | `FrameKind` (tag) | `method_tag` | `call_id` | Payload | Direction |
| --- | --- | --- | --- | --- | --- |
| **RPC** | `call` (`1`) | `1..=127` | `>= 1` | `CallPayload { deadline_ms?, trace?, params_bytes }` | Bidirectional |
| **RPC** | `reply_ok` (`2`) | matches `call` | matches `call` | Method reply struct | Bidirectional |
| **RPC** | `reply_unhandled` (`3`) | matches `call` | matches `call` | Empty (`0` bytes) | Bidirectional |
| **RPC** | `reply_error` (`4`) | matches `call` | matches `call` | `ReplyErrorPayload { message }` | Bidirectional |
| **RPC** | `cancel` (`5`) | `0` | matches `call` | Empty (`0` bytes) | Bidirectional |
| **Keyed state** | `state_set` (`6`) | `0` | `0` | `StateSetPayload` (`Catalog` \| `Status` \| `Timers`) | Plugin → Host |
| **Keyed state** | `state_patch` (`7`) | `0` | `0` | `StatePatchPayload { source, upsert, remove }` | Plugin → Host |
| **Events** | `sub` (`8`) | `0` | `0` | `SubPayload { rules: [EventRule] }` | Plugin → Host |
| **Events** | `event` (`9`) | `0` | `0` | `EventPayload { name, payload: BinaryValue }` | Host → Plugin |
| **Diagnostics** | `log` (`10`) | `0` | `0` | `LogPayload { level, msg, fields, trace? }` | Plugin → Host |

**IDs, cancellation, and tracing.** `call_id` is a positive monotonic `u64`
per sender; host and plugin counters are independent and may overlap. Every
`call` receives at most one reply (`reply_ok`, `reply_unhandled`, or
`reply_error`). Either side may send `cancel` with the same `call_id` to
request cooperative abandonment of an in-flight call (in Rust, this triggers
`CallCtx::is_cancelled()` and wakes `CallCtx::cancelled().await`).

Unknown reply or cancel IDs are ignored. An optional `trace`
(`^[0-9a-z]{1,16}$`) correlates host logs, plugin `log` frames, and
plugin→host RPCs across one user interaction
([observability](observability.md)). All geometry is in global NSScreen
coordinates (AppKit points).

## Mount and versioning

The host's first and once-only request on a new plugin connection is `call`
`plugin.mount` (`MethodTag` `1`), and nothing else is dispatched until it
replies:

```text
▶ call     tag=1 (plugin.mount) id=1 {protocol_version: 1, log_level: Info, config?: {…}, snapshot?: bytes, host_context?: {…}}
◀ reply_ok tag=1 (plugin.mount) id=1 {ok: true, protocol_version: 1, plugin_id: "sysinfo"}
```

- **Reply immediately:** no warm-catalog wait or slow I/O before replying.
  `on_restore` (when `snapshot` is present) and `on_start` run asynchronously
  after the reply and publish when ready.
- **Echo version and plugin ID:** `PluginMountReply` returns `ok: true`,
  `protocol_version: 1`, and `plugin_id` (matching the manifest `id`).
- **Initial log level, config, and reload snapshot:** `PluginMountParams`
  delivers the host's active `log_level` (`off` | `error` | `warn` | `info` |
  `debug` | `trace`) so plugins pre-gate logs from the first millisecond,
  optional `config` settings for that plugin (`BTreeMap<String, BinaryValue>`),
  an optional opaque reload `snapshot` (<= 256 KiB from the prior generation's
  `plugin.snapshot`), and optional `host_context` (carrying host-resolved
  `"browser_engines"` and `"terminal_emulators"` so plugins read the active
  declared apps without duplicating them).
- **A mismatch is terminal:** a mismatched host version gets `reply_error`
  `protocol version mismatch: host v<H>, plugin v1`, and the host parks the
  plugin in `failed` until its binary changes or `:plugins reload` runs.
- **Once only:** a repeated `plugin.mount` returns `reply_error`
  `plugin.mount may only be called once` and keeps serving.
- **On time:** no reply within `startup` (5 s by default,
  `[plugins] startup_timeout`) tears down and restarts with backoff.
- **Then the seed:** right after `plugin.mount`, the host delivers
  `core:apps.changed` (and the initial `core:status.observed` once surfaces
  have evaluated).

The protocol has one integer version, `1`, pinned in `protocol/v1.json`. There
is no per-feature wire negotiation and zero backward-compatibility framing:
features are manifest declarations. See the
[compatibility policy](#compatibility-policy).

## Message reference

| Frame / Method (tag) | Direction | Purpose |
| --- | --- | --- |
| `call` `plugin.mount` (`1`) | host → plugin | First and once-only mount (`protocol_version: 1`, `log_level`, `config?`, `snapshot?`, `host_context?`) |
| `call` `ping` (`2`) | host → plugin | Idle liveness probe after 60 s of inbound silence |
| `call` `items.query` (`3`) | host → plugin | Unified query: omitted `source` = per-keystroke evaluator (50 ms); named `source` = live source (1 s) |
| `call` `hints.collect` (`4`) | host → plugin | Live hint targets in global NSScreen coordinates (500 ms) |
| `call` `hints.text_grid` (`5`) | host → plugin | Live cell-grid text capture for letter search (500 ms) |
| `call` `hints.validate` (`6`) | host → plugin | Fast commit-time single-target revalidation; `reply_unhandled` falls back to `hints.collect` (500 ms) |
| `call` `perform` (`7`) | host → plugin | Execute `resolve`, `command`, or `navigate` (10 s) |
| `call` `plugin.snapshot` (`8`) | host → plugin | Export bounded opaque binary state (<= 256 KiB) before blue-green reload (200 ms) |
| `call` `doctor.check` (`9`) | host → plugin | Self-diagnostic check integrated into `flash resident doctor` (2 s) |
| `call` `service.call` (`10`) | host → plugin | Host-mediated peer plugin service call carrying raw binary payload and `ServiceCallContext` (10 s) |
| `cancel` (`frame_kind = 5`) | bidirectional | Cooperative cancellation of an in-flight `call` by `call_id` |
| `reply_ok` / `reply_unhandled` / `reply_error` (`2` / `3` / `4`) | bidirectional | One outcome for a `call` |
| `state_set` (`6`) | plugin → host | Atomic full replacement of `Catalog`, `Status`, or `Timers` |
| `state_patch` (`7`) | plugin → host | Incremental `upsert`/`remove` delta on `catalog:<source>` (up to 2,048 ops) |
| `sub` (`8`) | plugin → host | Replace dynamic host-side event filter rules (up to 64 rules) |
| `event` (`9`) | host → plugin | Filtered `core:*` host event or `core:poll:<name>` timer tick |
| `log` (`10`) | plugin → host | Pre-gated content-free structured diagnostic line |
| `call` `host.*` (`64..=81`) | plugin → host | 18 host RPCs (`open`, `fetch`, `app`, `ax`, `ae`, `wifi`, `power`, `process_table`, `hardware`, `service_call`, `emit`, `status_read`, `input`, `system`, `audio`, `app_items`, `calendar`, `process_signal`) |

### Host → plugin

- `plugin.mount` (`1`) — see [Mount and versioning](#mount-and-versioning).
- `ping` (`2`) — `PingParams {}` → `PingReply { ok: true }`. See Liveness.
- `event` (`frame_kind = 9`) — `EventPayload { name, payload }`, filtered by
  manifest `listen` globs and narrowed further by any dynamic `sub` rules.

  `protocol/v1.json` `host_events.names` pins all 33 wire events. App, focus
  and AX events cover `core:apps.changed` (`{running_applications:
  [{bundle_id, pid, localized_name}]}`), `core:apps.launched`,
  `core:apps.terminated`, `core:focus.changed`, `core:window.focus.changed`
  (`{pid, bundle_id}`), and `core:ax.changed` (`{pid, notification,
  bundle_id?}` among the 21 `host_events.ax_notifications` — use `sub` rules
  to drop irrelevant PIDs and noisy notifications such as `AXValueChanged`
  before serialization).

  System, config and environment events cover `core:config.changed`,
  `core:power.changed`, `core:network.changed` (empty payload, 500 ms
  coalesced), `core:volumes.changed` (empty payload, 500 ms coalesced),
  `core:log_level.changed` (`{level}` — delivered to running plugins to update
  atomic log gating), `core:calendar.changed` (empty payload, 500 ms coalesced
  from `EKEventStoreChanged`, capability-gated to plugins holding `calendar`),
  and `core:status.observed` (`{segments}` — see
  [Status observation](#status-observation)).

  Session, display and device events cover `core:session.opened`,
  `core:system.slept`, `core:system.woke`, `core:displays.slept`,
  `core:displays.woke`, `core:screen.locked`, `core:screen.unlocked`,
  `core:displays.changed` (`{added, removed, displays}`),
  `core:space.changed`, `core:user.idle` (`{seconds}`), `core:user.active`
  (`{idle_seconds}`), `core:usb.attached` and `core:usb.detached`
  (`{vendor_id?, product_id?, name?}`, never serial numbers), and
  `core:clock.minute` (`{time, weekday, date, late_seconds}`).

  Interaction, monitor and topology events cover `core:mode.changed` (`{mode,
  previous}`), `core:hints.shown` (`{surface, targets}`),
  `core:hints.committed`, `core:hints.cancelled` (`{surface}`),
  `core:monitor.triggered` (`{monitor, level}`), `windows`-capability-gated
  window topology events (`core:windows.catalog`, `core:windows.focused`,
  `core:windows.removed`, `core:windows.drag_settled`,
  `core:windows.rules_changed`, `core:screens.changed`), and timer ticks
  `core:poll:<name>`.

  The same catalog drives event [monitors](monitors.md#runs-and-events) and
  socket clients ([IPC protocol](ipc-protocol.md#events)), minus plugin-only
  and capability-gated plumbing (`core:apps.changed`, `core:ax.changed`,
  `core:calendar.changed`, `core:clipboard.changed`, `core:windows.*`,
  `core:screens.changed`, `core:log_level.changed`, `core:session.opened`,
  `core:status.observed`).
- `items.query` — `{"source"?: "<name>", "query": "<text>", "scoped"?: true}` →
  `{"items": [Item…]}`. Unifies per-keystroke evaluators and live sources:
  - **Omitted `source` (evaluator, `query` 50 ms deadline):** synchronous,
    CPU-only computation over prepared state (no I/O). Unclaimed input answers
    `{"items": []}`. Items omit `source` and may carry `copy_text` or
    `insert_text` effects (never `open` or URLs).
  - **Named `source` (live source, `search` 1 s deadline):** pulled when
    a flashlight query targets that live source (`@<type>` or bound `!bang`,
    `scoped: true`), when `SpeculativePreloadResolver` prewarms a `per_scope`
    source 1 char before completion (`scoped: true`, one-shot coalesced onto the
    subsequent confirmed query, never sent to TCC-gated plugins without an
    existing grant), or on bare open for `default_pool: true` `per_scope`
    sources (`scoped: false` / omitted). `per_scope` is asked once with an
    empty `query` and filtered host-side; `per_query` is asked as the query
    changes (with stale-while-revalidate host-side). Each item carries `source`
    matching the requested source and obeys catalog quotas (10,000 items / 4 MiB).
    Cancelable via `cancel`.
- `hints.collect` — `{"bundle_id", "pid", "front_window_frame",
  "display_scale"?}` → `{"targets": [HintTarget…], "context_pid"?}`. Always
  live (500 ms deadline, cancelable). `display_scale` is physical pixels per
  AppKit point for the display holding the largest part of the window. The host
  owns commit and posts host mouse events directly. Use role `AXLink` for
  native-style semantic links (`f` plain; `F` Command-Shift) or
  `FlashTerminalLink` for terminal links (`f` Shift, `F` Command-Shift).
  `HintTarget`: `{id, frame: {x, y, width, height}, role?, label?, url?, pid?,
  priority?, context_id?}` with finite positive width/height. One malformed
  target rejects the entire reply. `context_id` is checked on commit
  revalidation.
- `hints.text_grid` (`5`) — `HintsTextGridParams { bundle_id, pid, front_window_frame, display_scale? }`
  → `HintsTextGridReply { columns: C, rows: R, lines: [TextGridLine…], cell?: { width, height, pad_x, pad_y } }`
  (500 ms deadline, cancelable). Visible text as a `C × R` cell grid for letter
  search (`s`) in apps without AX text. Each `TextGridLine` is tagged by `kind`:
  `Text { row, column, text }` or `Format { row, column, width, format }`.
  `columns` and `rows` are bounded by `quotas.text_grid_dimension` (10,000).
  Return `reply_unhandled` when no grid applies.
- `hints.validate` (`6`) — `HintsValidateParams { bundle_id, pid, front_window_frame, target_id, context_id?, display_scale? }`
  → `HintsValidateReply { valid, frame? }` (500 ms `hints` deadline,
  cancelable). Fast commit-time single-target revalidation without running a
  full `hints.collect` walk. Return `reply_ok` with `{ valid: true, frame }`
  (updated global NSScreen rect if the target moved) or `{ valid: false }` to
  cancel commit; return `reply_unhandled` so the host falls back to
  `hints.collect`.
- `perform` (`7`) — single cancelable effect RPC (10 s deadline). Three variants
  (`PerformParams`):

  ```text
  Resolve  { item, confirmed?, variant?, target_pid? }
  Command  { command, subcommand, args, context?: { bundle_id, pid, front_window_frame }, count?, confirmed?, variant?, target_pid? }
  Navigate { url }
  ```

  A `command` is one of three things, told apart by its two words: a core
  command the manifest's `commands[]` declares under one of Flash's topics
  (`command: "tab"`, `subcommand: "select"`, `args: ["--index=3"]`,
  `context`), the plugin's own command (`command: "tmux"`,
  `subcommand: "session"`, `args: ["main"]`), or a bang (the plugin id as
  `command`, the typed token as `subcommand`, the query words as `args`).
  `args` are host-validated and canonicalized according to the command's
  `args` declaration (see [`commands`](#manifest)).

  `context` is sent for core commands; own commands and bangs ask `host.app`
  (`op: "focused"`) if they need the focused app. `count` is the NORMAL count
  (1..999, omitted for 1, bangs, and core commands). `confirmed: true` marks a
  perform the user just confirmed (`y`). `variant` (`shift` for Shift-Return,
  `option` for Option-Return) and `target_pid` (the app that owned focus when
  the flashlight opened) are forwarded uniformly for both `resolve` and bang
  `command` dispatches.

  The universal reply trichotomy applies to `perform`:

  - `reply_ok` (`frame_kind = 2`) with `PerformReply { target_pid?, navigation_url?, message?, alert? }`
    = performed (`target_pid` raises that app; `navigation_url` records a stop
    in movement history; `message` is command text output; `alert` draws
    Flash's centred `StatusAlert` with `{ title, value?, widest_value? }`,
    `title` ≤ 256 bytes, `value` / `widest_value` ≤ 64 bytes).
  - `reply_unhandled` (`frame_kind = 3`, 0-byte payload) = "not my context" —
    host MAY fall back (e.g. to app bindings).
  - `reply_error` (`frame_kind = 4`) with `ReplyErrorPayload { message }` =
    "mine, but it broke" — host MUST NOT fall back (double-fire protection);
    timeouts and crashes coerce to `reply_error`.
- `plugin.snapshot` (`8`) — `PluginSnapshotParams {}` →
  `PluginSnapshotReply { data: bytes }` (200 ms `snapshot` deadline,
  cancelable). Exports bounded opaque binary state (`<= 256 KiB`,
  `quotas.snapshot_bytes`) immediately before a blue-green reload; the host
  delivers the bytes to the replacement process inside `plugin.mount.snapshot`.
- `doctor.check` (`9`) — `DoctorCheckParams {}` →
  `DoctorCheckReply { status: Ok | Warn | Error, checks: [DoctorCheckEntry…] }`
  (2 s `doctor` deadline, cancelable). Self-diagnostic check integrated into
  `flash resident doctor`.
- `service.call` (`10`) — `ServiceCallParams { service, method, payload: bytes, context: ServiceCallContext }`
  → `ServiceCallReply { payload: bytes }` (10 s `perform` deadline, cancelable).
  Host-mediated peer plugin service invocation; return `reply_unhandled` if the
  service or method is not handled.

#### Confirmation

A plugin never asks the user a question itself: NORMAL mode's capture would
swallow the answer. It declares the question, and the host asks it through
its one confirmation alert (`[y]es / [n]o`), a phase that owns the keyboard
in every mode. `y` runs what the question gates; any other key closes it and
nothing is sent.

- A manifest `commands[]` entry carries `confirm`: the host asks before it
  dispatches that command's `perform`, whether a key, the command line or
  the CLI ran it, and only once its arguments passed their declaration (see
  [`commands`](#manifest)).
- An `Item` carries `confirm`: the host asks before it acts on the item, which
  means before it sends the item's `resolve`, or before it runs its `effect`.
  An item another key would commit (`<tab>`, `<cmd+cr>`) asks the same way.
- A mapping wraps any command with `alert confirm`; its `y` counts too.

`confirm` is a non-blank question of at most 256 bytes
(`quotas.confirm_bytes`). A blank or longer one rejects the manifest or frame
that carries it.

A `perform` sent after the user answered `y` carries `"confirmed": true`.
The key is never `false`: a perform the user was not asked about leaves it
out, and a `navigate` never has it. The host remembers a confirmed perform
until its reply arrives or its deadline passes, and any destructive host action
claims that consent once (`claimConfirmedPerform`); a second attempt or call
outside a confirmed perform is refused (`requires a perform the user
confirmed`).

#### Event coalescing

The replacement events in `protocol/v1.json` `host_events.replacement`
(`core:apps.changed`, `core:focus.changed`, `core:window.focus.changed`,
`core:windows.catalog`, `core:windows.focused`, `core:windows.rules_changed`,
`core:screens.changed`, `core:ax.changed`, `core:config.changed`,
`core:power.changed`, `core:network.changed`, `core:volumes.changed`,
`core:log_level.changed`, `core:calendar.changed`, `core:status.observed`,
`core:space.changed`, `core:mode.changed`) are state signals: each supersedes
earlier unsent frames with the same coalescing key (`(plugin, event)`, plus
`(pid, notification)` for `core:ax.changed`).

The host queues frames under the 256-frame / 20 MiB outbound budget. Queueing
a replacement event while an unsent one with the same key waits replaces the
older frame, keeping emission order without exhausting the budget during
bursts. Requests, replies, and non-replacement events stay strictly FIFO. The
Rust SDK applies the same 256-slot coalescing on its inbound event mailbox.

#### Status observation

`core:status.observed` tells a plugin which of its own status segments a
status surface currently shows, so work that only feeds a segment runs only
while someone can see it. The `sysinfo` plugin registers its one-second CPU
sample only while one of its cpu segments, such as `cpu_label` or
`cpu_percent`, is observed.

```text
event name="core:status.observed" payload={segments: ["cpu_label", "cpu_percent"]}
```

- **Payload.** `segments` (`StatusObservedPayload`) is required: the complete
  sorted set of this plugin's observed segments as bare manifest `status`
  names (no `flash.<id>.` prefix), each nonempty and unique. `[]` is
  authoritative — nothing is observed. Undeclared or foreign segments never
  appear.
- **Observed.** A segment is observed while a status surface shows it now:
  the enabled bar's template, a text popup while it is open (hovered, pinned
  or standalone), a desktop widget while one of its windows is visible, and
  an enabled monitor. This is narrower than what keeps a status-bound plugin
  active (every reference in configuration, including closed popups).
- **Delivery.** Filtered by `listen` like every other event. Sent once after
  `plugin.mount` (once the status controller has evaluated) and again only when
  that plugin's set changes. Coalesced as a replacement event.
- **Held values on clear.** A plugin that stops sampling when told nobody
  watches a segment clears it (`""`). The host holds the previous value
  (`heldStatusSegments`) until the plugin republishes it — at most
  `statusRevalidateSeconds` (0.5 s) once shown again — so uncovering a widget
  or opening a popup never flashes blank.

### Plugin → host notifications

Protocol v1 models Plugin → Host pushes with three orthogonal primitives:

- **Keyed state (`state_set` and `state_patch`).** Three typed key families:
  - `catalog:<source>` — pushed flashlight rows for one manifest
    `sources[].name`. `state_set` (`StateSetPayload::Catalog`) replaces the
    source atomically (`{ source, items: [Item…] }`; `[]` is an authoritative
    empty; on transient failure don't send so the host keeps last-good across
    crashes and restarts). `state_patch` (`StatePatchPayload`) applies
    incremental updates (`{ source, upsert: [Item…], remove: ["<id>", …]
    }`) up to `quotas.patch_max_ops` (2,048 ops per patch), updating or
    inserting items by `id` and removing listed IDs in one atomic transaction.

    The Rust SDK's `CatalogTable` computes FNV-1a 64-bit item hashes
    automatically, emitting `state_set` on initial publish or large diffs and
    minimal `state_patch` deltas afterwards. The host decodes catalog frames
    on a per-plugin `.utility` queue separate from RPC replies, and notifies
    an open flashlight at most once per second.
  - `status` — `state_set` (`StateSetPayload::Status`) with
    `{ segments: { "<name>": StatusValue } }`. Each `StatusValue` is a tagged
    binary union: `Text { value: "<markup>" }` (`""` clears) or
    `Carousel { prefix?, lines: [...], cycle_seconds: >= 1 }`. Inline hover
    previews embed as `#[popup=inline:<percent-encoded>]` up to 16,384 bytes
    (`quotas.inline_preview_bytes`). Status segments are live state cleared on
    unplanned teardown.
  - `timers` — `state_set` (`StateSetPayload::Timers`) with
    `{ registrations: { "<name>": TimerSpec } }`, replacing the plugin's
    complete timer set on Flash's shared `PollScheduler`. Each `TimerSpec` is a
    tagged binary union: `Every { seconds: f64, priority: High | Normal | Low }`
    or `After { seconds: f64, priority: High | Normal | Low }`. Plugins must
    not arm local timers or sleep to schedule work. The host ticks due timers
    as `event` `core:poll:<name>` (bypassing `listen` and `sub`). Bounds
    (`protocol/v1.json` `timers`): `min_every_ms = 50`, `max_seconds = 86400`,
    `max_registrations = 64`, `max_name_bytes = 64`. All timers pause while
    displays sleep or the session is locked and resume with one catch-up tick.
- **Dynamic host-side event filtering (`sub`).**
  `SubPayload { rules: [EventRule…] }` (at most `quotas.sub_max_rules` = 64
  rules) replaces the plugin's dynamic filter set. Each `EventRule` carries
  `event` (exact `core:*` name or trailing `*` glob) and optional predicates
  `pid`, `bundle_id`, and `notifications` (AX notification allowlist for
  `core:ax.changed`). The host evaluates rules before serializing events,
  dropping unmatched noise without crossing the socket.
- **Pre-gated structured diagnostics (`log`).**
  `LogPayload { level, msg, fields, trace? }` recorded with
  `source = "plugin:<id>"`. Plugins check the host's active `log_level`
  (delivered in `plugin.mount` and `core:log_level.changed`) atomically before
  formatting or sending a `log` frame. Logs must remain content-free (counts,
  stages, durations — never query text, candidate data, clipboard contents,
  config values, or event payloads).

### Host RPCs

Plugin → host `call` frames (`MethodTag` `64..=82`) use the exact same
`call`/`cancel`/`reply_ok`/`reply_unhandled`/`reply_error` machinery, gated
default-deny per plugin against the manifest's `capabilities`. Protocol v1
defines nineteen host RPCs (`protocol/v1.json` `methods.plugin_to_host`):

- `host.open` (`64`, `open`) — open non-`file:` URLs or activate/launch apps by bundle ID.
- `host.fetch` (`65`, `network_fetch`, optional `fetch_loopback`) — allowlisted HTTP(S) GET/POST returning raw binary bytes directly.
- `host.app` (`66`, `app_control`) — `activate`, `focused` (including `window_id`), `post_keys`, `running`, `installed`, `launch`.
- `host.ax` (`67`, `accessibility`) — columnar `snapshot` (`windows` | `menu_bar`), `perform`, `set`, `select_child`.
- `host.ae` (`68`, `apple_events`) — 8 fixed host-owned AppleScript templates (including `media_now_playing`) scoped to `apple_events_targets`.
- `host.wifi` (`69`, `wifi_info`) — CoreWLAN metadata behind host-owned Location authorization.
- `host.power` (`70`, `power_assertions`) — host-owned IOKit keep-awake assertions (`acquire`, `release`), auto-released on stop/crash.
- `host.process_table` (`71`, `process_table`) — `parents`, `list` (optional `include_names`), and `tree` (including `total_memory_bytes` and `bundle_*`) via host libproc without exposing `argv` or `envp`.
- `host.hardware` (`72`, `hardware_metrics`) — aggregate macOS hardware telemetry (`cpu`, `gpu`, `memory`, `storage`, `interfaces`, `routes`, `power`).
- `host.service_call` (`73`, built-in) — invoke a declared peer plugin service mediated by the host `ServiceRegistry`.
- `host.emit` (`74`, built-in) — emit a scoped `<plugin>:<event>` notification onto the host `EventBus`.
- `host.status_read` (`75`, built-in) — read a live status bar variable from the host snapshot without waking its owner.
- `host.input` (`76`, `input_paste`) — `borrow_paste_and_submit` into a non-sensitive desktop composer with host-owned clipboard save/restore (`servesUser`-gated).
- `host.system` (`77`, `system_actions`) — named macOS session/power/appearance/Trash actions; destructive ones require a confirmed perform.
- `host.audio` (`78`, `audio_devices`) — `step_volume`, `toggle_mute`, `output_volume`, `list`, `select` over CoreAudio.
- `host.app_items` (`79`, `app_items` + `app_items_kinds`) — `access`, `request_access` (`servesUser`-gated), `list`, `show` for Notes, Reminders, and Contacts.
- `host.calendar` (`80`, `calendar`) — `access`, `request_access`, `list` (14-day cap, raw notes stripped to `notes_links`) over EventKit.
- `host.process_signal` (`81`, `process_signal`) — confirmed-perform batch `term`/`kill` with optional `expected_start_abstime`, refusing PID ≤ 1 and Flash itself.
- `host.clipboard` (`82`, `clipboard_write`) — `servesUser`-gated `write` restoring a clipboard entry (loading image bytes safely from the plugin's own data directory) and optionally pasting into a non-sensitive target app.

A denied call replies with `reply_error` (`missing <capability> capability`).
Every method's payload decodes strictly into its generated Protocol v1 binary
struct; malformed payloads fail atomically before running.
[Plugin host RPCs](plugin-host-rpcs.md) documents every method, parameter,
reply, and capability in detail.

## Payloads and quotas

All catalogs (`state_set` / `state_patch`), live-source `items.query` replies,
and evaluator `items.query` replies share the unified `Item` struct:

```json
{
  "id": "tab:512:3",
  "source": "chrome.tabs",
  "title": "Flash docs",
  "subtitle": "github.com",
  "url": "https://example.com",
  "metadata": {"entity": "location", "bundle_id": "com.google.Chrome"},
  "effect": {"type": "open", "url": "https://example.com"},
  "confirm": "Close tab?",
  "priority": "normal",
  "order": 0,
  "icon": {"kind": "bundle", "bundle_id": "com.google.Chrome", "fallback_scheme": "https"},
  "frecency_key": "tab:chrome:flash-docs",
  "variants": {
    "shift": {"confirm": "Force close tab?", "payload": "force:512:3"},
    "option": {"effect": {"type": "copy_text", "text": "https://example.com"}}
  }
}
```

- `id` is required and stable within a source (≤ 256 bytes) to power
  `state_patch` upserts/removals and deduplication.
- `source` names a manifest `sources[].name` (required for catalog and
  live-source items; omitted for evaluator answers).
- `order` (`u32`, optional) sets the row's explicit tie-break order (lowest
  first) for empty queries and equal scores; omitted items default to their
  array index when the source declares `preserve_order: true`.
- `icon` (`ItemIcon`, tagged by `kind`, optional) declares how the row's icon
  resolves (`bundle`, `bundles`, `pid` with optional `gui_only`, `file`,
  `scheme`, `terminal`, or `hidden`), giving every plugin full parity with
  core rows.
- `frecency_key` (optional string) overrides the stable key used for frecency
  ranking across sessions.
- `variants` (optional map keyed by `"shift"` / `"option"`) declares per-submit
  overrides (`confirm`, `effect`, `payload`) applied by the host on
  Shift-Return / Option-Return before confirmation or dispatch.
- `effect` (`Effect`, tagged by `type`) runs only after explicit selection:
  `copy_text {text}`, `insert_text {text}`, or — **catalog/live items only** —
  `open {url}` (never `file:` URLs; evaluators reject `open` and `url` so they
  cannot manufacture navigation). `insert_text` of one character types as a
  key event; longer text pastes through a borrowed clipboard. There is no
  `run` effect: side effects belong inside `perform`.
- `metadata.finishes_command: "1"` makes Return act on the item immediately.
- Quotas (`protocol/v1.json` `quotas`, enforced atomically — violations reject
  the whole frame rather than truncating):
  - `frame_bytes`: 10 MiB (10,485,760 B)
  - `snapshot_bytes`: 256 KiB (262,144 B)
  - `catalog_rows`: 10,000 items / `catalog_bytes`: 4 MiB per plugin
  - `id_bytes`: 256 B, `title_bytes`: 4 KiB, `url_bytes`: 16 KiB
  - `metadata_entries`: 64 (`metadata_key_bytes`: 256 B, `metadata_value_bytes`: 64 KiB)
  - `effect_text_bytes`: 64 KiB
  - `answers`: 16 items / `answers_bytes`: 256 KiB / `answer_field_bytes`: 16 KiB
  - `patch_max_ops`: 2,048 (`upsert.len + remove.len`)
  - `sub_max_rules`: 64
  - `inline_preview_bytes`: 16 KiB, `alert_title_bytes`: 256 B, `alert_value_bytes`: 64 B, `confirm_bytes`: 256 B
  - `post_keys_max_chords`: 32, `text_grid_dimension`: 10,000

## Manifest

Required: `id`, `name`, `version`, `description`. Out-of-process plugins
declare:

- `binary` (plain relative executable filename inside the plugin root, e.g.
  `"flash-plugin-answers"` — no path separators, no `..`, symlink escapes
  refused). Retired manifest fields (`dylib`, `exec`, `install`, `worker`,
  `codec`) are rejected by strict manifest validation.

**Embedded binary metadata (`FLSHMETA` v1).** Rust plugins built with
`#[flash_plugin::main]` (or `flash_plugin::metadata!("manifest.json")`) embed
their `<CARGO_MANIFEST_DIR>/manifest.json` safely with zero `unsafe` inside the
compiled binary as a verified `FLSHMETA` v1 envelope:

```
[8B "FLSHMETA"][u32 LE ver=1][u32 LE len][u32 LE flags=0][32B SHA-256(payload)][payload UTF-8 JSON (<= 1 MiB)][8B "ATEMHSLF"]
```

`BinaryMetadataReader` scans and verifies the envelope (including across
universal Mach-O slices), and `PluginManifest.load(from:)` falls back to
embedded `FLSHMETA` v1 metadata automatically when `manifest.json` is absent.

Omitting `binary` declares a **declarative data pack** — no child process
ever runs, and the manifest may carry only host-served surfaces (`mappings`,
`help`, `bindings`, `terminal_emulators`, `own_text_editing`,
`on_demand_hints`, `browser_engines`, `query_aliases`, and static
`sources[].catalog_file` JSON catalogs; `defaults` and `emojis` are the
exemplars). Loading is strict: unknown top-level or nested keys and malformed
fields fail the load.

```json
{
  "id": "example",
  "name": "Example",
  "version": "0.1.0",
  "description": "Example plugin",
  "binary": "flash-plugin-example",
  "sandbox": { "fs_read": ["~/Library/Example"] },
  "capabilities": ["app_control"],
  "listen": ["core:apps.*"],
  "only_bundle_ids": ["org.mozilla.firefox"],
  "priority": 25,
  "sources": [
    { "name": "example.items", "type": "items", "kind": "locations", "priority": "normal" }
  ],
  "query": { "prefixes": ["="] },
  "commands": [
    { "command": "example", "subcommand": "run", "description": "Run example" },
    { "command": "resource", "subcommand": "archive", "confirm": "Archive it?" }
  ],
  "bangs": [
    { "token": "ex", "description": "Search example", "source": "example.items" },
    { "token": "*" }
  ],
  "hints": { "fallback_on_empty": true },
  "navigation": ["example"],
  "status": ["state"],
  "bindings": {
    "tab next": { "": "cmd+shift+]" },
    "clipboard copy": { "": ["cmd+a", "cmd+c"] },
    "window new": { "": { "menu": ["File", "New Window"] } },
    "app print": { "": false }
  },
  "mappings": [
    {
      "key": "ge",
      "mode": "normal",
      "command": ["flash", "resource", "archive"],
      "only_bundle_ids": ["org.mozilla.firefox"]
    }
  ],
  "help": { "topics": [] }
}
```

Section semantics:

- **`sandbox`** — every out-of-process plugin, third-party ones included, runs
  in its own OS process under a deny-default Seatbelt profile: everything is
  denied except loading its binary and system libraries, reads outside `$HOME`
  (with `$HOME` default-denied except the plugin root, own data dir, and
  explicit `fs_read` / `fs_read_settings` carve-outs, followed by
  un-reopenable secret-read denies), a fixed allow-list of `sysctl` nodes
  describing the system, connecting to its one-shot `FLASH_PLUGIN_SOCK`
  (`(allow system-socket (socket-domain AF_UNIX))` and `(allow
  network-outbound (remote unix-socket (literal "<path>")))`), and writes
  inside the plugin's own data dir.

  An object adds allowances (`fs_read`, `fs_read_settings`, or validated
  `mach` service names); without `sandbox` the plugin gets none. (No bundled
  plugin declares `sandbox.mach`: `caffeinate` uses `host.power` and `sysinfo`
  uses `host.hardware`.) The `network` capability composes `network-outbound`
  (still denying TCP loopback `localhost:*` and the resident's IPC socket); an
  unsandboxed plugin declaring it fails to load, since it has no profile to
  widen.

  Nothing opens direct kernel reads of another process (plugins that need
  process ancestry or figures — including `processes` and `tmux` — declare
  `process_table` and call `host.process_table`, and `processes` signals
  confirmed targets through `host.process_signal`). `"sandbox": false` spawns
  an unsandboxed child for external, credentialed, or user-command helpers, as
  `antigravity`, `claude`, `codex`, `grok`, `kitty`, `monitors`, `screenshot`,
  `startup`, `tmux`, and `wezterm` require.

  `chromium`, `safari`, `media`, `shortcuts`, and `webai` stay strictly
  sandboxed: their fixed AppleScript operations run in the host through
  `host.ae` (`apple_events`), `firefox` stays sandboxed using Accessibility
  (`host.ax`, no Apple Events), just as `calendar`, `contacts`, `menus`,
  `notes`, `processes`, `reminders`, and `system` call host-owned providers
  through capability-gated `host.*` RPCs. Any other sandbox value is rejected,
  and a declarative data pack without `binary` cannot declare `sandbox`.
  `[plugins.<id>] sandbox = false` is the user's per-plugin fail-open kill
  switch.
- **`listen`** — event-name patterns; `*` wildcard. Declaring `listen` makes
  the plugin resident (unless its sources are all live). Plugins can further
  narrow delivery at runtime with `sub` rules.
- **`lifecycle`** — how the run ends. Absent, the surfaces decide (see
  [Activation](#process-model-and-lifecycle)). The one value,
  `"publish_then_exit"`, declares a catalog-only plugin whose run is
  `on_start`: it needs `binary` and pushed `sources`, allows nothing
  a live child serves (`hints`, `query`, `status`, `listen`, `commands`,
  `bangs`, `navigation` reject the manifest, naming the keys to remove),
  publishes, exits 0, and is run again only when its data can have changed.
  Any other spelling is rejected; the default has none.
- **`settings`** — the `[plugins.<id>]` keys the plugin reads, by name
  (lowercase `[a-z0-9_]`): `{ "type", "description", "default"?, "enum"?,
  "min"?, "max"?
  }`. `type` is `string`, `integer`, `number`, `boolean` or `string_array`. `description`
  is required and is the key's entry in the generated config schema. `enum`
  lists the values a `string` takes; `min` and `max` are the inclusive bounds
  of an `integer` or a `number`.

  `default` is what the plugin receives when no file sets the key, and must be
  a value the setting takes. Another field, an `enum` or a bound on the wrong
  type, and a declared `sandbox` (the host's own key, valid in every plugin's
  table) reject the manifest; so does `settings` without `binary`.

  `plugin.mount` (`PluginMountParams.config`) and `core:config.changed` hold
  only declared keys whose value passes: an undeclared key and a value of the
  wrong type or out of range are left out. For a bundled plugin,
  `flash config check` and a reload report each at its file position, along
  with a `[plugins.<id>]` table that names no bundled plugin while
  `[plugins] third_party` is empty. For a third-party plugin the host logs the
  key, never its value, when the plugin loads.
- **`fetch_urls`** — URL prefixes the plugin may request through `host.fetch`
  (`https://` by default, or loopback `http://`/`https://` when the manifest
  also declares `fetch_loopback`). A prefix admits itself and what continues it
  at a URL boundary (`/`, `?` or `#`): `https://api.example.com/v1` admits
  `https://api.example.com/v1/items`, not `https://api.example.com/v1beta`.
  Another scheme or a non-loopback `http://` rejects the manifest.
- **`fetch_settings`** — names of declared string `settings` holding a URL the
  user chooses, which the plugin may request like a `fetch_urls` prefix.
  `flash config check` and a reload report a value that is not an `https://`
  URL (or loopback `http(s)://` with `fetch_loopback`) without credentials; an
  empty value is unset, and the generated config schema carries the same rule.
- **`fetch_limits`** — `{ "max_bytes"?, "timeout_ms"? }`, the bounds of one
  `host.fetch` response when they are not the standard 1 MiB and 8 seconds:
  at most 4 MiB and 30 seconds (`quotas.fetch_response_bytes_max` and
  `quotas.fetch_timeout_ms_max` in `protocol/v1.json`), so a body at the
  ceiling still fits one frame. An object that sets neither, a bound outside
  the range, or `fetch_limits` without the `network_fetch` capability rejects
  the manifest.
- **`watch_settings`** — names of declared string `settings` whose value is
  a file path the host watches (requires `binary`, such as
  `snippets`'s `file`). `~` expands to the home and a relative path is under
  the plugin root.
- **`app_items_kinds`** — list of Apple app-item stores (`"notes"`,
  `"reminders"`, `"contacts"`) a plugin declaring the `app_items` capability may
  query or reveal via `host.app_items`. Calls naming a kind outside this list
  are refused, and bare flashlight open skips live `per_scope` pulls for those
  kinds until macOS access is already granted.
- **`sources`** — the plugin's flashlight sources. `name` is the source's
  internal name: the `source` its items carry, what a bang's `source` binds,
  and the key ranking reads. `type` (required) is the
  [resource type](#resource-types) users narrow to with `@<type>`.

  `kind` is `"default"` (default) or `"locations"`; `priority` is the semantic
  salience enum `low | normal | high | important | urgent` and sets the
  source's precedence weight in the flashlight (see
  [flashlight ranking](flashlight.md#ranking)): it orders rows against other
  sources inside one match tier and never lifts a partial hit above an exact
  one. Bundled: `tmux.windows` is `important`, apps and browser tabs `high`.

  A source is *pushed* unless it says otherwise: a catalog the plugin updates
  via `state_set` / `state_patch` on `catalog:<source>`, which the flashlight
  reads from host memory. `catalog_file` names a relative JSON file inside a
  declarative data pack's root (no path separators or `..`, cannot combine
  with `live`; used by `emojis` for `emojis.json`), loaded directly by
  `StaticCatalogLoader`. `live` makes a source *live* instead: the plugin
  publishes nothing for it, and the host pulls it with
  [`items.query`](#host-plugin).

  `"live": "per_query"` is pulled on every change of the query text while a
  query is scoped to it (`@<type>` or a bound `!bang`); `"live": "per_scope"`
  is pulled once on bare flashlight open (frozen in the initial snapshot so
  bare typing stays synchronous with no async refreshes) and once per explicit
  `@<type>` or bound `!bang` scope, for a list the host filters itself.

  Permission-gated `per_scope` plugins declaring `app_items_kinds` (`notes`,
  `reminders`, `contacts`) join bare flashlight only once macOS access is
  already granted and never prompt from an unscoped search or speculative
  prewarm.

  Plugins share the same descriptor granularity as core sources: a manifest
  may mix pushed, `per_scope`, and `per_query` sources, declare `live` sources
  with `kind: "locations"`, and set per-source `default_pool` (default `true`;
  `false` excludes a source from bare open until scoped, as `emojis`, `menus`
  and `searchproviders.bangs` do), `preserve_order` (default `false`; stamps
  row index as `order`), `matching` (`["preserve_emails", "compact_digits"]`),
  `frecency` (default `true`), `default_icon` (`ItemIcon`), and `row_actions`
  (`["toggle_pin"]`).

  A `publish_then_exit` plugin still declares no live sources. The bundled
  `system`, `menus`, `processes`, `contacts`, `notes` and `reminders` plugins
  all declare `per_scope`. A `listen` beside live sources keeps no process
  (see [activation](#process-model-and-lifecycle)).
- **`query`** — registers the per-input evaluator. `prefixes` are exact
  literal markers (never regexes) that route matching input only to this
  evaluator; without one, evaluators are additive. Evaluator ordering is the
  manifest root `priority`, ties broken by plugin id.
- **`commands`** — `flash <command> <subcommand>` registrations, the same
  words as `:command subcommand` and the same shape as Flash's own
  `flash <topic> <action>`. Both words are required and each is
  `[a-z][a-z0-9_]*`. An empty subcommand is rejected; there is no one-word
  `flash <name>` (a `verbs` key is unknown). Every command shares the
  `perform` deadline. Declaring the same pair twice fails the load. The first
  word decides what an entry is:
  - outside Flash's topics it is one of the **plugin's own commands**
    (`tmux session`, `screenshot window`): it registers for dispatch and
    command-line completion, takes the arguments its `args` declares (below),
    and a name another plugin's own command uses fails the load of every
    plugin that claims it; subcommand `"*"` takes every other second word
    with the words after it as typed, undeclared and unchecked;
  - under one of Flash's topics (`tab`, `pane`, `scroll`, `app`, …) it is a
    **core command the plugin performs** where its root selector matches
    (`{"command": "tab", "subcommand": "close"}`), and it must name one Flash
    asks of the focused app (the list under `bindings` below, without the
    flag variant): `tab *`, `tab sideways`, `mode insert` or `resident quit`
    fail the load. Such an entry never registers as a plugin command — a
    topic word is always Flash's — and dispatches as `perform {kind:
    "command"}` with `context`, first in the source chain, before any
    binding (see **Resolution** under `bindings` below). `description` is
    allowed on a core entry but unused: the host's catalog describes its
    own commands.

  `args` on a named own entry lists what the command takes, in the order
  its syntax shows; an entry without it takes no argument:

  ```json
  { "command": "process", "subcommand": "kill", "confirm": "Kill this process?",
    "args": [{ "name": "pid", "type": "integer", "min": 2, "required": true,
               "description": "The process to terminate" }] }
  ```

  | `type` | Written | Accepts |
  | --- | --- | --- |
  | `integer` | `--pid=4242` | a whole number, within `min` and `max` when given |
  | `string` | `--device=Studio Speakers` | any text that is not blank |
  | `enum` | `--mode=fast` | one of `values`, 1 to 64 words |
  | `flag` | `--force` | on (also `=1`, `=true`) or absent (also `=0`, `=false`) |

  `name` is `[a-z][a-z0-9_]*`, unique in its command, each `_` written `-`.
  `required: true` refuses an invocation without the argument; a flag cannot
  be required. `positional: true` makes a string the command's one bare word
  (`tmux session main`). `description` is one line of at most 256 bytes.

  A command declares at most 16 arguments, and neither a core entry (Flash
  holds those to its own table) nor `*` declares any; any other key, type or
  combination rejects the manifest. The host holds every invocation to the
  declaration before anything else: a mapping when the configuration loads
  (`flash config check` reports it), the command line and the CLI when the
  words resolve (`unknown command or invalid arguments: …`, exit 2), and
  before `confirm` is asked.

  Words it refuses send nothing and start no process. The plugin receives
  `args` in declaration order and one spelling: the positional as a bare word,
  `--name=value` with a number in plain decimal, `--name` for a flag that is
  on. What only the plugin knows (a pid that is gone) stays its own check.

  Command-line completion, the command catalog and mapping explanations read
  the declaration, and so do `flash cli completion` and the man page for a
  bundled plugin. `protocol/v1.json` `command_args` pins the rules (`integer`,
  `string`, `enum`, `flag`; up to 16 args, 64 enum values, 256-byte
  descriptions).

  `confirm` on an entry is the question the host asks before the command
  (`{"command": "tab", "subcommand": "close", "confirm": "Close this tmux
  window?"}`): the host shows the prompt as its confirmation alert
  (`[y]es / [n]o`, keys in the hint colour) and dispatches the command only on
  `y`, marked `confirmed`; the plugin then performs it without a prompt of its
  own (see [confirmation](#confirmation)).

  On one of the plugin's own commands it gates that pair wherever it runs, a
  key, the command line and the CLI alike, and the `*` wildcard cannot carry
  one. On a core command it gates the command in the apps the root selector
  matches; across plugins, a matching selector beats an unscoped one, then the
  higher `priority`, then the plugin id.

  An empty prompt or one over 256 bytes rejects the manifest. The bundled
  `tmux` plugin gates `tab close` and `pane close` this way, the `system`
  plugin its own `system restart`, `system shutdown`, `system logout` and
  `trash empty`, and the `processes` plugin its `process kill`; a mapping
  gates any command the same way with `["flash", "alert", "confirm",
  "--prompt=…", "--command=<topic> <action> [--arg=value]"]`, and a command
  asked through it is not asked again.
- **`bangs`** — the list of flashlight bangs, each dispatched as
  `perform {kind: "command"}` with the plugin id as `command`, the typed token
  as `subcommand`, the query words as `args`, and optional `variant` /
  `target_pid`, so no `commands` entry is needed. `token: "*"` is the
  catch-all.

  A bang may bind a candidate scope with either `source` (one of the plugin's
  `sources`) or `type` (a resource type, mutually exclusive with `source`),
  whose rows the flashlight lists once the bang is confirmed — and
  speculatively preloads 1 char before completion. Each bang may also declare
  `icon` (`ItemIcon`, falling back to manifest-level `default_bang_icon`) and
  `bypasses_initial_barrier: true` for instant-dispatch prompt bangs.

  A token Flash itself owns (`!f`, the core file search, and `!clip`,
  clipboard history) fails the load. Bangs ignore the root selector: the
  flashlight is one surface in every app, so a plugin scoped to its apps still
  serves its bangs from any other, and a `kind: "default"` source it declares
  stays reachable by name while none of its apps runs (only `locations` rows,
  hints and core commands follow the selector).
- **`hints`** — opts in as a hint provider (always live). Selection is
  exclusive; set `fallback_on_empty: true` only when applicability is
  discovered dynamically and empty means "not applicable". A hint provider
  may also answer `text_grid`; the default answers no grid.
- **`navigation`** — durable route schemes restorable from movement history,
  dispatched as `perform {kind: "navigate"}`.
- **`status`** — status-bar segment names fed by the `status` notification.
- **`permissions`** — the macOS privacy grants the plugin's work depends on,
  from a closed set: `screen_recording`. `flash resident doctor` reports one
  row per declared grant (`screen_recording`), naming the loaded plugins
  that declare it, and warns while the resident does not hold it. A
  declaration grants and asks for nothing: macOS asks when the plugin first
  uses the protected service. An unknown name fails the load, and so does
  `permissions` on a manifest without `binary`. The bundled `screenshot`
  plugin declares `screen_recording`.
- **`bindings`** — what each app does for Flash's commands: binding key →
  target → binding. The key is the command line users type, with the bool
  flags that change what the app does (`"tab new"`, `"app reload --force"`);
  the target is an exact bundle id, `"@terminals"` for every declared terminal
  emulator (the union of `terminal_emulators`), or `""` covering every app the
  root selector matches. A binding is one of:
  - `"cmd+t"` — a chord;
  - `["cmd+k", "cmd+w"]` — chords sent in order, `[mode]
    send_key_interval_ms` apart;
  - `{ "menu": ["File", "New Tab"] }` — the menu-bar item at that title path
    (menu, then item, then any submenu item), pressed through Accessibility
    off the main thread; a missing or disabled item fails the command with no
    fallback;
  - `false` — the app has no such command: nothing happens.

  A command with an `--index` parameter (`tab select`) may name it with
  `{index}` (`"cmd+{index}"`, `{ "menu": ["Window", "Tab {index}"] }`); a
  chord that doesn't exist for the index (`cmd+10`) sends nothing.

  Validation is strict: a key that is not one of the lines below (an
  underscore spelling, a value argument, a flag the command does not take, a
  plugin's own command, a command Flash performs itself), an unparseable or
  empty chord (`""` is not "none", write `false`), an empty array, `true`, a
  menu path shorter than two titles, an object other than `{"menu": [...]}`,
  or `{index}` outside a command with `--index` rejects the manifest.

  **Resolution.** A command first goes to the sources that perform it in the
  focused app (a plugin's core `commands[]` entries, the built-in
  Accessibility tab strip); a source that claims it and fails stops there.

  Otherwise one binding wins, by a pure, deterministic ranking: an entry for
  the app's bundle id beats `"@terminals"`, which beats any plugin-wide `""`
  entry; then a plugin whose root selector (`only_bundle_ids`,
  `only_terminals`) matches the app beats an unscoped one (a plugin whose
  selector doesn't match contributes nothing); then the higher manifest
  `priority`; then the plugin id, alphabetically first.

  With no binding nothing happens, except that `resource next` /
  `resource previous`, `scroll top` / `scroll bottom` and `move top` /
  `move bottom` fall back to Flash's own scrolling and `window close` tries
  the window's close button before its binding.

  In a terminal emulator a chord the emulator would type as text is refused,
  unless a plugin binds that chord for that emulator specifically (its bundle
  id or a matching selector); a menu press is never refused. The inspector's
  Mappings page shows the resolution for the focused app.

  Binding keys (grouped by topic):

  - *App & clipboard:* `app cancel`, `app developer_tools`, `app downloads`,
    `app find`, `app find_next`, `app find_previous`, `app help`,
    `app look_up`, `app print`, `app redo`, `app reload`,
    `app reload --force`, `app save`, `app select_all`, `app settings`,
    `app stop`, `app undo`, `app view_source`, `app zoom_in`, `app zoom_out`,
    `app zoom_reset`, `clipboard copy`, `clipboard paste`.
  - *Cursor:* `cursor big_word_end`, `cursor column`, `cursor first_line`,
    `cursor first_nonblank`, `cursor last_line`, `cursor last_nonblank`,
    `cursor line_end`, `cursor line_nonblank`, `cursor line_start`,
    `cursor matching_bracket`, `cursor next_big_word`, `cursor next_line`,
    `cursor next_paragraph`, `cursor next_sentence`, `cursor next_word`,
    `cursor previous_big_word`, `cursor previous_big_word_end`,
    `cursor previous_line`, `cursor previous_paragraph`,
    `cursor previous_sentence`, `cursor previous_word`,
    `cursor previous_word_end`, `cursor screen_bottom`,
    `cursor screen_middle`, `cursor screen_top`, `cursor word_end`.
  - *Document & history:* `document duplicate`, `document export_pdf`,
    `document open`, `document page_setup`, `document rename`,
    `document revert`, `document save_as`, `history back`, `history forward`,
    `history show`.
  - *Input:* `input char_left`, `input char_right`, `input document_end`,
    `input document_start`, `input line_down`, `input line_end`,
    `input line_start`, `input line_up`, `input select_document_end`,
    `input select_document_start`, `input select_down`, `input select_left`,
    `input select_line_end`, `input select_line_start`, `input select_right`,
    `input select_up`, `input select_word_left`, `input select_word_right`.
  - *Move, pane, resource & scroll:* `move bottom`, `move down`, `move left`,
    `move right`, `move top`, `move up`, `pane close`, `pane next`,
    `pane previous`, `pane split_horizontal`, `pane split_vertical`,
    `resource archive`, `resource next`, `resource previous`, `scroll bottom`,
    `scroll top`.
  - *Tab, URL & window:* `tab close`, `tab detach`, `tab duplicate`,
    `tab first`, `tab last`, `tab move_next`, `tab move_previous`, `tab mute`,
    `tab new`, `tab next`, `tab pin`, `tab previous`, `tab reopen`,
    `tab select`, `url bookmark`, `url edit`, `window close`,
    `window close_all`, `window new`, `window new --private`, `window zoom`.

  Each is the Flash command that asks the focused app for it, as a mapping
  writes it (`flash tab next`); `app reload --force` and
  `window new --private` are those commands with their flag, the two flag
  variants: a browser's hard reload and its private window. Flash itself asks
  before `document revert` and `window close_all` wherever an app binds them,
  since both can lose unsaved work; a binding needs no `confirm` of its own.

  The `move` keys are what an app does in a list, table, outline or column
  browser, where NORMAL's `h` `j` `k` `l` and `gg` / `G` move the selection;
  `move half_page_down` and the other page moves are not keys, since they
  repeat the one-step binding. The `input` keys act only in focused editable
  text.

  An `input select_*` key is what VISUAL extends the app's own selection with
  where the focused text gives Flash nothing to measure, Shift and an arrow by
  default ([without the text](visual-mode.md#without-the-text)). A `cursor`
  key is what a Vim motion runs where the focused text gives Flash nothing to
  measure (a secure field, an app without Accessibility text); elsewhere Flash
  computes the motion from the text and sets the caret itself, so the binding
  is not asked.

  The character searches, `cursor line` and `scroll cursor_top`,
  `cursor_middle` and `cursor_bottom` are not keys. Every one but the flag
  variants is also a core command a plugin may declare in `commands[]`. The
  bundled `defaults` plugin declares the macOS conventions as `""` bindings;
  disabling it leaves those commands unbound. Manifest-only plugins may
  declare `bindings`. App knowledge lives here, never in the host.
- **`terminal_emulators`** — bundle ids of apps this plugin declares as
  terminal emulators. No protocol identifies one, so the host learns them as
  data: across plugins the union gets the terminal rules (an unbound Command
  chord is refused rather than typed, and pixel wheels are refused) and
  matches `only_terminals`. The bundled `defaults` plugin declares the
  common emulators.
- **`own_text_editing`** — bundle ids of apps with their own modal editing
  or partial Accessibility text: an editor with a Vim mode of its own, an
  IDE whose editor exposes no text. No protocol identifies one either, so
  the host learns them as data: across plugins the union is never engaged
  ([engage a field](normal-mode.md#engage-a-field)), so NORMAL's keys keep
  their page meaning there, `v` / `V` do nothing and the text table never
  applies, unless the user's `[mode.apps."<bundle id>".text] enabled = true` forces
  the app. The bundled `defaults` plugin declares VS Code and its forks
  (VSCodium, Cursor, Windsurf), the JetBrains IDEs, Zed and Sublime Text.
- **`on_demand_hints`** — bundle ids of apps whose accessibility tree costs
  too much to warm in the background. Across plugins, the union is walked
  only when hints are requested and observed with the reduced notification
  set that drives mode, border and focus. The bundled `defaults` plugin
  declares Notes.
- **`query_aliases`** — `{ "<token>": "<words>" }`: flashlight query tokens
  the plugin's rows are not indexed under, and the words scored in their
  place. The flashlight keeps only letters and digits of a query, so a token
  of punctuation would match nothing; the bundled `emojis` plugin declares the
  emoticons (`":)": "slightly_smiling_face"`), which is why `@emojis :)` finds
  🙂.

  A whitespace-delimited token of the query that equals a declared one,
  whatever its case, is replaced; the rest of the query is scored as written,
  in every scope.

  A token is lowercase, without whitespace, at most 16 bytes, and carries a
  character that is neither a letter nor a digit, so no plugin rewrites an
  ordinary word; its words are lowercase letters, digits and `_`, at most 64
  bytes; a manifest declares at most 256. Across plugins the tables merge and
  a token an earlier plugin declared keeps its words. Flash itself knows no
  emoticon: with `emojis` disabled a query is scored as written.
- **`browser_engines`** — the browsers this plugin declares, as bundle ids
  under their engine: `{"chromium": [...], "webkit": [...], "gecko": [...]}`.
  The host names no browser, so the engine is how it knows one: the `host.ae`
  tab operations serve `chromium` and `webkit` browsers in that engine's
  dialect, `chat_submit` serves any declared browser, and a stuck secure-input
  hold is released by blurring a `chromium` browser's focused element or by
  focusing a `webkit` or `gecko` browser's address bar
  ([privacy](privacy.md#keyboard)).

  An engine outside those three, an entry that is not a bundle id and a
  browser listed twice each fail the load. Across plugins the tables merge,
  and a browser an earlier plugin declared keeps its engine.

  The bundled `defaults` plugin declares Chrome, Chromium, Brave, Edge, Arc,
  Vivaldi and Opera with their channels, Safari and Safari Technology Preview,
  and Firefox with its Developer Edition and Nightly; a plugin for another
  browser declares its own, along with the `apple_events_targets` its
  operations need.
- **`mappings`** — key bindings in any mode a config can map: `all | normal |
  insert | terminal | command | hyper | hold | text |
  visual` (default `normal`; `text` is the table NORMAL reads first in a field
  the user engaged, see
  [Vim motions in text](normal-mode.md#vim-motions-in-text), and `visual` the
  keys on a [VISUAL](visual-mode.md) selection), under the config's key rules
  (a `command` key is one modified chord); `command` is an argv array with
  config-mapping syntax; entries may scope with `only_bundle_ids`, and
  `repeat: true` repeats the sequence when its final key is pressed again, as
  in config.

  Map keys to commands; an app's own chord for one belongs in `bindings`, and
  no bundled mapping uses `key send`. Terminal mappings are local to a focused
  popup. Every global mapping registration is suspended while that view owns
  input; only winning INSERT-active `mode normal` bindings are inherited as
  terminal defaults, and explicit terminal bindings override them. Terminal
  sequences use the shared key syntax without `<leader>`, implicit counts, or
  register prefixes. See [popup input](terminal-mode.md).

`only_bundle_ids` and `only_terminals` may appear at the root and on mapping
entries; root and entry selectors compound. `only_terminals: true` scopes to
the declared terminal emulators (the union of every plugin's
`terminal_emulators`, see below) so a plugin never carries its own terminal
allowlist; the registry instantiates such a plugin only while a known terminal
runs, and its `hints` provider is consulted only in those apps, keeping hint
activation elsewhere on the zero-hop prepared-model path.

The numeric manifest `priority` (default 25) is scheduling/collision
arbitration — do not confuse it with the semantic `sources[].priority`
salience enum.

## Resource types

Users never type a source's name: they narrow the flashlight to a resource
type, one word naming what the rows are (`@tabs`, `@history`, `@emojis`),
and see every source of it together. Every `sources[]` entry declares one
`type`, and these rules hold for all of them. `protocol/v1.json`'s
`source_types` pins them, and Flash validates every manifest when it loads.

- A type is one lowercase word: a letter, then letters or digits
  (`^[a-z][a-z0-9]*$`). No dots: `emojis.glyphs` is a source name, `emojis`
  its type.
- Flash feeds some types itself (`apps`, `windows`, `clipboard`, `files`):
  their rows carry behaviour only the host provides. A plugin declaring one
  fails to load.
- A shared type has one contract: every source of it declares the same
  `kind`, and its rows are what the type says. A source of another kind fails
  to load.
- A plugin may introduce a new type. Every plugin declaring the same new type
  must agree on its `kind`; when they do not, each of them fails to load,
  whatever the load order.

| Shared type | `kind` | A row is |
| --- | --- | --- |
| `tabs` | `locations` | an open browser tab, with its URL; selecting it switches to the tab |
| `history` | `default` | a visited page, with its URL; selecting it opens the URL |
| `bookmarks` | `default` | a bookmark, with its URL; selecting it opens the URL |
| `emojis` | `default` | an emoji or symbol in the title; selecting it types it |
| `bangs` | `default` | a `!token` search shortcut; selecting it completes the bang |
| `snippets` | `default` | a text snippet; selecting it types its text |
| `shortcuts` | `default` | a Shortcuts app shortcut; selecting it runs it |
| `terminals` | `locations` | a terminal session (a tmux window); selecting it switches to it |
| `network` | `default` | a network address of this Mac; selecting it copies it |
| `system` | `default` | a system action (lock, sleep, restart…); selecting it runs it, after asking when nothing undoes it |
| `processes` | `default` | a running process; selecting it terminates it, after asking |
| `menus` | `default` | a menu item of the app that owns the menu bar; selecting it presses it |
| `notes` | `default` | a note in Notes; selecting it shows it in Notes |
| `reminders` | `default` | an open reminder; selecting it shows it in Reminders |
| `contacts` | `default` | a contact card; selecting it shows it in Contacts |

Prefer an existing type when your rows are what it describes: a new browser
plugin's tabs are `tabs`, so `@tabs` lists them beside Safari's. A new type
is a lowercase plural noun (`recipes`, `tickets`).

## Errors

**The reply law.** Every RPC reply uses one of three `FrameKind` tags:
`reply_ok` (`2`, typed binary reply payload), `reply_unhandled` (`3`, empty
0-byte payload), or `reply_error` (`4`, `ReplyErrorPayload { message }`).
Protocol-level errors use the exact canonical strings from `protocol/v1.json`
`errors`; domain errors are free-form but never contain query text, candidate
data, clipboard content, or config values.

| Constant (`protocol/v1.json` `errors`) | Exact string | When |
| --- | --- | --- |
| `unknown_method` | `unknown method: <method>` | A `call` names an unimplemented method |
| `unknown_plugin` | `unknown plugin: <plugin>` | A call targets an unknown plugin ID |
| `protocol_mismatch` | `protocol version mismatch: host v<H>, plugin v1` | `plugin.mount` with another protocol version; terminal |
| `mount_repeated` | `plugin.mount may only be called once` | A second `plugin.mount`; the plugin keeps serving |
| `host_closed` | `host closed transport` | A host RPC outstanding when the host closed the transport |
| `host_call_timeout` | `host call timed out` | A host RPC without a reply before its deadline |
| `frame_overflow` | `frame exceeded maximum byte limit` | A frame larger than the 10 MiB cap |
| `capability_denied` | `missing <capability> capability` | A `host.*` call not permitted by the plugin's manifest `capabilities` |
| `request_capacity` | `plugin request capacity exceeded` | More than 16 concurrent host calls admitted by a plugin |
| `host_call_capacity` | `host call capacity exceeded` | More than 64 concurrent outbound host RPCs |
| `deadline_exceeded` | `deadline exceeded` | A handler timed out past `deadline_ms` |
| `cancelled` | `request cancelled` | A call cooperatively cancelled via `cancel` |
| `confirmation_required` | `requires a perform the user confirmed` | A destructive action invoked outside a confirmed perform |
| `user_request_required` | `requires the user to be using the plugin` | An interactive permission prompt requested from the background |

## Limits and deadlines

Every bound below rejects or drops the whole frame or payload; nothing is
silently truncated. The [payload quotas](#payloads-and-quotas) bound catalogs,
patches, and answers.

### Deadlines

One table in `protocol/v1.json` `deadlines_ms`, compiled into both Swift and
Rust:

| name | value | applies to |
| --- | --- | --- |
| `startup` | 5 s (config `[plugins] startup_timeout`) | `plugin.mount` |
| `query` | 50 ms | `items.query` (omitted `source`, evaluator) |
| `hints` | 500 ms (fixed; activation waits on it ahead of the prepared model) | `hints.collect`, `hints.validate` |
| `text_grid` | 500 ms (fixed; asked asynchronously for letter search) | `hints.text_grid` |
| `search` | 1 s (from the request being written; cold plugins first wait up to `startup`) | `items.query` (named live `source`) |
| `perform` | 10 s | `perform`, `service.call` |
| `ping` | 10 s | `ping` reply |
| `idle_before_ping` | 60 s | inbound silence before a `ping` |
| `shutdown_grace` | 1 s | `shutdown(SHUT_WR)` → SIGTERM (+0.5 s → SIGKILL) |
| `snapshot` | 200 ms | `plugin.snapshot` |
| `doctor` | 2 s | `doctor.check` |

One-way frames (`state_set`, `state_patch`, `sub`, `event`, `log`, `cancel`)
have no deadlines.

### Transport limits

Per-connection/per-plugin admission bounds from `protocol/v1.json`
`transport_limits`:

| Bound | Value |
| --- | --- |
| Frame payload size, both directions | `0 ..= 10 MiB` (`frame_bytes`) |
| Maximum binary nesting depth | `64` (`max_nesting_depth`) |
| Concurrent host requests a plugin admits | 16 (32 MiB) |
| Concurrent host RPCs from a plugin | 64 |
| Plugin outbound queue | 64 frames / 16 MiB |
| Plugin event backlog | 256 frames / 16 MiB, plus 256 replacement slots |
| Host pending requests per plugin | 64 |
| Host concurrent host RPCs | 64 |
| Host outbound queue | 256 frames / 20 MiB |
| Host inbound queue | 256 frames / 20 MiB |
| stderr | whole lines, 4 KiB each, at most 20 per 10 s |

A plugin that stops reading its socket while requests or ordinary events fill
the host's queue is restarted; replacement events coalesce instead (see
[event coalescing](#event-coalescing)).

## Security

- **Sandbox.** Every out-of-process plugin runs in its own OS process under a
  deny-default Seatbelt profile unless its manifest says `"sandbox": false`;
  the user can force any plugin unsandboxed with `[plugins.<id>] sandbox =
  false`. See `sandbox` under [Manifest](#manifest), and [privacy](privacy.md)
  for the thirty-six standalone bundled binaries (twenty-six Seatbelt-sandboxed
  and ten unsandboxed) and two zero-process declarative data packs (`defaults`
  and `emojis`).
- **Socket authentication.** Each child connects to its one-shot mode-`0600`
  `AF_UNIX` socket (`FLASH_PLUGIN_SOCK`); the host checks
  `LOCAL_PEERPID == childPID` on accept and immediately `unlink()`s the path.
- **Zero `unsafe`, `otool -L` audit & Hardened Runtime.** All official Rust
  plugins and SDK crates compile under `[workspace.lints.rust]
  unsafe_code = "forbid"` with `panic = "abort"`, and macOS Hardened Runtime
  with strict library validation stays enabled across every binary in the app
  bundle. Third-party Rust crates compiled by `RustPluginBuilder` run
  `cargo build --release --locked`, pass `/usr/bin/otool -L` auditing (only
  `/System/Library/` and `/usr/lib/` allowed), and pin their SHA-256 digest.
- **Capabilities.** Host RPCs are default-deny and checked per plugin against
  the manifest; see [capabilities](plugin-host-rpcs.md#capabilities).
- **Environment.** Processes receive a scrubbed environment: no ambient tokens,
  agent sockets or login-shell secrets. Credentials go in `[plugins.<id>]` and
  arrive over `plugin.mount` and `core:config.changed` (never in environment
  variables).
- **Content-free errors and logs.** Errors and `log` frames never carry query
  text, candidate data, clipboard content, config values or event payloads.
- **No escape through effects.** There is no `run` effect, and neither items,
  `host.open` nor `open` effects accept `file:` URLs.
- **Third-party code.** A plugin from GitHub is pinned to a full 40-character
  commit SHA (verified clean against tampering), builds reproducibly via
  `RustPluginBuilder` or ships a ready-to-run `binary` (no automatic install
  script execution), and runs in its own Seatbelt sandbox.

## Schemas and constants

Protocol v1 has a single machine-readable source of truth at the repository
root:

- **`protocol/v1.json`** — transport, 16-byte header and binary encoding
  constants, the 4 primitives, deadlines, host↔plugin RPC methods and tags,
  capabilities, host events, timer bounds, AX/AE limits, quotas, transport
  admission caps, canonical error strings, and every wire payload type.
- **`protocol/conformance.json`** — language-agnostic bit-for-bit wire vectors
  verified identically by Swift and Rust: 16 valid + 15 invalid 16-byte framing
  vectors and 7 direct binary payload vectors.
- **`mise run build:protocol`** — compiles `protocol/v1.json` into:
  - `protocol/ir.json` (normalized intermediate representation),
  - `Sources/flash/Plugins/Generated/ProtocolV1.swift` (Swift constants and
    zero-AST binary codecs), and
  - `Plugins/sdk/flash-plugin/src/generated.rs` (zero-`unsafe` Rust constants
    and direct binary codecs).

Where this prose and `protocol/v1.json` disagree, `protocol/v1.json` is right
and this page has a bug.

## Compatibility policy

Protocol v1 locks these invariants (zero backward compatibility — single
version `1`):

1. One integer `protocol_version` (`1`), echoed in `plugin.mount`; **never**
   per-feature wire negotiation — features are manifest declarations.
2. Fixed 16-byte `[u32 LE payload_len][u16 LE flags=0][u8 frame_kind][u8 method_tag][u64 LE call_id]`
   framing, direct zero-AST binary payloads, `0 ..= 10 MiB` payload bounds,
   `max_nesting_depth = 64`, and global NSScreen geometry.
3. The four orthogonal primitives
   (`call`/`cancel`/`reply_ok`/`reply_unhandled`/`reply_error`,
   `state_set`/`state_patch`, `sub`/`event`, `log`).
4. Universal 3-way reply outcome (`reply_ok` / `reply_unhandled` /
   `reply_error`) and canonical error strings in `protocol/v1.json`, including
   "error must not fall back".
5. Atomic quota rejection and strict manifest unknown-key rejection.
6. The capability registry: granular, default-deny, enforced per plugin ID.
7. Content-free logging and pre-gated `log_level`.
8. Normativity order: `protocol/v1.json` + `protocol/conformance.json` > this
   prose > any implementation.

## For Flash contributors

### Host internals

- **Transport & mount:** `PluginSocketTransport` creates a one-shot mode-`0600`
  `AF_UNIX` `SOCK_STREAM` listener and manages non-blocking framed transport
  with incremental 16-byte header parsing (`PluginFrameReader`), zero-copy
  scatter-gather `writev` (`PluginSocketOutbox` writing
  `[iovec(header), iovec(payload)]`), and `PollScheduler` deadlines.
  `PluginChildConnection` wraps one standalone child process (`posix_spawn`
  with `POSIX_SPAWN_CLOEXEC_DEFAULT`, zero inherited extra FDs, passing
  `FLASH_PLUGIN_SOCK`), verifies `LOCAL_PEERPID == childPID` on `accept()`,
  immediately `unlink()`s the socket path, dispatches direct zero-AST
  `ProtocolV1` frames, and performs graceful `shutdown(SHUT_WR)` teardown.
- **Declarative data packs:** `PluginDataPack`
  (`Sources/flash/Plugins/PluginManager.swift`) and `StaticCatalogLoader`
  (`Sources/flash/Plugins/StaticCatalogLoader.swift`) implement the same
  `ManagedPlugin` protocol (`Sources/flash/Plugins/ManagedPlugin.swift`) as
  `PluginProcess`, so `PluginManager` and `PluginFlashSource` treat standalone
  child processes and zero-process data packs identically across commands,
  scopes, status observation, settings, reloads, and diagnostics.
- **Metadata, builds, caching & reconciliation:** `ManifestIndexCache` stores
  parsed manifests in a binary PropertyList cache (`FLMC` v1 header, zero
  `Unsafe*`) keyed by `(path, mtime, ctime, size, inode)` to avoid re-parsing
  unchanged manifests across launches. `BinaryMetadataReader` verifies embedded
  `FLSHMETA` v1 manifests directly from standalone or universal Mach-O binaries
  when `manifest.json` is absent. `RustPluginBuilder` builds third-party Rust
  crates with `cargo build --release --locked`, audits linked libraries via
  `/usr/bin/otool -L`, and pins their SHA-256 digest. Every host-RPC queue hop
  checks `PluginHostRequestScope.isCurrent()` so replies and side effects from
  a retired generation are discarded. `PluginManager` reconciles desired state
  from one lock-owned value, keeping catalogs across unchanged restarts and
  replacing changed manifests cleanly.

### Conformance workflow

`protocol/v1.json` and `protocol/conformance.json` are verified bit-for-bit by
both ends from the same files:

- **Rust:** `Plugins/sdk/flash-plugin/src/conformance.rs` verifies all 16 valid
  and 15 invalid 16-byte framing vectors plus all 7 binary payload vectors, and
  drives `WireHarness` tests. The `probe` (`Plugins/sdk/probe`) crate exercises
  a real standalone Protocol v1 binary end to end over `FLASH_PLUGIN_SOCK`.
- **Swift:** `Tests/FlashTests/Plugins/PluginSchemaTests.swift` verifies that
  `ProtocolV1` matches `protocol/v1.json`, encodes and decodes every valid
  framing and binary payload vector bit-for-bit, rejects every invalid vector,
  and validates manifest rules.
- **Sandbox tests:** `PluginSandboxExecTests` compiles every Seatbelt profile
  and boots built standalone binaries under them.

For any wire change: edit `protocol/v1.json` and `protocol/conformance.json`,
run `mise run build:protocol`, and verify with:

```bash
mise run test:plugins
mise run test -- --filter PluginSchemaTests
```

Domain behavior for one Rust plugin lives in its crate's `cargo test` using
`flash_plugin::testing::TestHarness` (`mise run test:plugin flash-plugin-<id>`).

### Seatbelt profile invariants

Rule order must never carry an exception. Among one operation's filtered rules
the last match decides, and a rule on a wildcard operation (`file*`) never
overrides one on the operation itself: after `(deny file-read* …)`, a later
`(allow file* …)` reopens nothing and a later `(allow file-read* …)` does
(measured on macOS 26).

When a denied parent contains an allowed child, carve the child out inside the
deny filter with `require-all` and `require-not`: `PluginSandbox.homeReadDeny`
default-denies all reads under `$HOME` except the plugin's root, own data dir,
and validated `sandbox.fs_read` / `sandbox.fs_read_settings` paths, and
`PluginSandbox.secretsReadDeny` follows it with un-reopenable denies on
`~/.ssh`, `~/.aws`, `~/.config/gh`, `~/.gnupg`, `~/.kube`, `~/.docker`,
`~/.netrc`, `~/.npmrc`, `~/.pypirc`, `~/.claude`, `~/.grok`, `~/.codex`,
`~/Library/Keychains`, `~/Library/Application Support/Flash` (carving only
`<ownDataDir>`), `~/.config/flash/flash.toml`, and `baseDataDir`.

For the one-shot plugin socket, every sandboxed profile adds `(allow
system-socket (socket-domain AF_UNIX))` and `(allow network-outbound (remote
unix-socket (literal "<path>")))` scoped to that exact path (and its
symlink-resolved path). `PluginSandbox.q()` escapes quotes/backslashes and
strips control characters, `sandbox.mach` validates `[A-Za-z0-9._-]+`, and
`network` profiles append `(deny network-outbound (remote ip
"localhost:*"))` alongside `residentSocketDeny`. Write a deny that bounds an
allow after it.

`(deny default)` does not cover every operation family. A profile with no
`process-info*` rule reads every process through libproc, so
`PluginSandbox.processInfoRules` writes that denial out, the same for every
sandboxed plugin process: other processes by target and by each operation's
name (the wildcard leaves `csops`, the code signature, open) and the pid list
by name.

No capability and no manifest key opens direct kernel process inspection in
the sandbox. `(deny default)` does cover `sysctl-read`, by name and by MIB, so
`PluginSandbox.sysctlRules` is an allow-list of the system-description names
Apple's `container.sb` gives every containerized process plus the `hw.`
subtree. The process list (`kern.proc.all`) and other processes' arguments and
environment (`kern.procargs2`) are denied by prefix after the allow.

Because macOS also serves one pid's sysctl nodes to whoever may `proc_pidinfo`
it, both denials stay closed together
(`testOpeningPidinfoWouldAlsoServeArgumentsAndEnvironment`). Plugins that need
process ancestry or figures — including the sandboxed `processes` plugin and
unsandboxed `tmux` — request `process_table` and call `host.process_table`
(`HostProcessTable`), which never reads process arguments or environment.

Seatbelt matches canonical vnode paths. Resolve symlinked executables before
putting them in a profile, and canonicalize temporary fixture roots
(`/var/folders/...` commonly resolves beneath `/private/var/folders/...`). For
diagnostics, `sandbox-exec` exit 65 means the profile did not compile, while
exit 71 means the target could not be executed under it.

### Debugging

Use `flash_plugin::testing::WireHarness::standalone(plugin)` in `cargo test` to
script Protocol v1 binary exchanges in-process over an in-memory duplex stream,
and set `[debug] log_level = "trace"` alongside `flash resident doctor` to
inspect live request timings, traces, and plugin `doctor.check` results.
