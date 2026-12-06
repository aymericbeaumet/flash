# Plugins

Plugins add flashlight catalogs, inline answers, commands, hints, status
values and their own help. In Flash's [browser help](help.md) (`:help`), the
[Plugins](/plugins) view inspects running processes, health, errors and
capabilities, and [Commands](/commands) lists the commands they contribute.

## Enable and configure

Run `flash plugins audit` to inspect every bundled plugin's zero-TCC `detect`
predicate against the apps and CLIs installed on your Mac, and
`flash plugins audit --write` to commit an explicit flat
`[plugins] enabled = [...]` list into `flash.toml` (leaving comments and all
other sections intact).

Fresh starter configs are seeded automatically by the same audit. Omit
`enabled` to enable every bundled official plugin, or toggle individual
plugins with `flash plugins enable --id=<id>` /
`flash plugins disable --id=<id>`. Plugin groups (`@…`) are deliberately not
supported: `[plugins] enabled` is always an explicit, auditable flat list.

Inspect live runtime state, demand reasons, active modules, idle TTLs, PIDs,
and memory with `flash plugins status [--json]`. Plugin-specific settings live
in `[plugins.<id>]`.

Each plugin's manifest declares the keys it reads, with their types, bounds
and defaults, and Flash checks the table against them: `flash config check`
and a reload report a key the plugin does not declare (naming the nearest
one), a value of the wrong type or out of range, and a table that names no
bundled plugin while no third-party plugin is listed.

A reported key is not delivered, so the plugin keeps its default. `sandbox` is
Flash's own key and is valid in every table
([plugin isolation](privacy.md#plugin-isolation)).

```toml
[plugins]
enabled = ["defaults", "answers", "caffeinate", "sysinfo", "tmux"]
third_party = ["file:./my-plugin"]

[plugins.tmux]
ssh_hosts = ["devbox"]
```

Third-party GitHub references must pin a full commit:
`github:owner/repository@<40-character-commit>`. Review a plugin before
enabling it. Its [permissions and data access](privacy.md#plugin-isolation)
depend on the manifest and any tools it runs. A stopped on-demand plugin is
not necessarily failing; it starts when a matching command needs it, or
shortly after launch when one of your mappings runs its command.

`:plugins reload` blue-green reloads all loaded plugins (pass `--id=<plugin>`
to reload a single plugin without disturbing others): the host captures
optional bounded state via `plugin.snapshot` (`<= 256 KiB`, 200 ms), spawns
and mounts shadow generation `N+1` with that snapshot, atomically swaps the
channel while draining in-flight RPCs on generation `N` (up to 500 ms), and
rolls back automatically leaving generation `N` live if the shadow fails to
mount.

When file watching is enabled, SHA-256 diffing over `manifest.json` and the
plugin binary triggers an in-place blue-green swap on binary updates and full
`NamespaceLedger` reconciliation on manifest changes. Use
`flash plugins load --id=<id>` and `flash plugins unload --id=<id>` to
activate or unload a loaded plugin without modifying `flash.toml`. Running
plugins also participate in `flash resident doctor` via `doctor.check`. A
plugin's own help topics appear in Flash's help next to this documentation
(`:help <topic>`).

## Build an extension

Out-of-process plugins are managed child processes owned by Flash speaking
Protocol v1 over a one-shot per-plugin `AF_UNIX` `SOCK_STREAM` socket created
mode `0600` and passed via `FLASH_PLUGIN_SOCK` (zero extra inherited FDs; the
host verifies `LOCAL_PEERPID == childPID` on accept and immediately
`unlink()`s the socket path) using a fixed 16-byte little-endian binary frame
header `[u32 LE payload_len][u16 LE flags=0][u8 frame_kind][u8 method_tag][u64
LE call_id]` followed by direct zero-AST binary payloads, documented in the
[plugin protocol](plugin-protocol.md).

Flash has two plugin kinds: zero-process declarative data packs (`defaults`,
and `emojis` via `sources[].catalog_file`, omitting `"binary"`), and
standalone executables (`"binary"`). All thirty-six executable official Rust
plugins compile as standalone zero-`unsafe` binaries (`#[flash_plugin::main]`
/ `#[flash_plugin::commands]`, declared with `"binary": "flash-plugin-<id>"`
in `manifest.json` and embedding verified `FLSHMETA` v1 binary metadata inside
the executable), each running in its own OS process under a deny-default
Seatbelt sandbox unless the manifest declares `"sandbox": false`.

Third-party Rust crates compile via `RustPluginBuilder`
(`cargo build --release --locked`, audited with `/usr/bin/otool -L` to allow
only `/System/Library/` and `/usr/lib/`, and SHA-256 pinned), and prebuilt
third-party executables run in the exact same isolated per-plugin process
model by declaring `"binary"` in `manifest.json` (or embedding `FLSHMETA` v1
metadata directly inside the standalone binary). Start with the
[cookbook](plugin-cookbook.md) or the [Rust SDK](plugin-rust-sdk.md); the
authoring guides sit together under Advanced in the navigation.

Each plugin is a directory with a `manifest.json` (or an embedded `FLSHMETA`
v1 manifest read by `BinaryMetadataReader` when `manifest.json` is absent)
declaring what it serves: `sources` (flashlight catalogs, published or pulled
live), `query` (inline answers), `hints`, `status` segments, `listen` event
patterns, `commands` (`flash <command> <subcommand>`, two words like every
Flash command: the plugin's own, with the `args` it takes, or one of Flash's
own commands the plugin performs), `bangs` (`!token`), `mappings`,
`navigation` schemes, `bindings`, `capabilities`, `sandbox` allowances, and
`help` topics.

`binary` names a relative executable filename inside the plugin root (e.g.
`"flash-plugin-answers"`); it runs under a deny-default Seatbelt sandbox
unless the manifest declares `"sandbox": false`. A manifest without `binary`
is a zero-process declarative data pack (mappings, help, bindings, browser
engines, terminal emulators, query aliases, and static
`sources[].catalog_file` catalogs served by the host alone).

A plugin declaring published `sources`, `query`, `hints`, `status`, or
`listen` is resident while demanded; app-scoped plugins (`only_bundle_ids` or
`only_terminals`) stay strictly dormant via `DemandGraph` while none of their
target apps is running, and plugins declaring `modules[].idle_ttl_ms` evict
cleanly back to zero RAM after going idle. One declaring only commands, bangs,
navigation or live sources stays stopped until its first dispatch or the first
flashlight query scoped to it.

Official bundled plugins are controlled via the explicit flat
`[plugins] enabled = [...]` allowlist (or all enabled when omitted);
`NamespaceLedger` enforces deterministic conflict rejection across all 15 Core
and Plugin namespaces at CI, load time, and runtime. Third-party plugins are
listed in `[plugins] third_party` as
`github:user/project@<40-char commit sha>` or `file:<path>` and ship either a
Rust crate built by `RustPluginBuilder`, a ready-to-run executable named by
`binary`, or no `binary` for a declarative data pack.

Flash starts standalone plugin processes with a scrubbed environment plus:

- `FLASH_PLUGIN_SOCK` (path to the one-shot mode-`0600` `AF_UNIX` socket)
- `FLASH_PLUGIN_ID`
- `FLASH_PLUGIN_VERSION`
- `FLASH_PLUGIN_DATA_DIR`

Plugin settings (`[plugins.<id>]`, merged over manifest defaults) are never
passed in environment variables; the host delivers them in the `plugin.mount`
RPC and on subsequent reloads via `core:config.changed`.

Catalogs are push-based: the plugin sends `state_set` / incremental
`state_patch` frames for key `catalog:<source>` whenever its rows change, and
the host serves the flashlight from its own store. A source declared `live` is
pulled instead with `items.query` (`source` set) only while a query is scoped
to it. Status segments arrive via `state_set` key `"status"` and render as
`#{flash.<id>.<segment>}` in `[statusbar].template`.

Host-clock timers register via `state_set` key `"timers"`, event subscriptions
filter host-side via `sub`, and pre-gated structured logs go through `log`
frames (recorded with `source = "plugin:<id>"`). Sensitive host surfaces
(`open`, `network_fetch`, `fetch_loopback`, `app_control`, `input_paste`,
`accessibility`, `apple_events`, `wifi_info`, `power_assertions`,
`process_table`, `hardware_metrics`, `system_actions`, `audio_devices`,
`app_items`, `calendar`, `clipboard_read`, `clipboard_write`,
`process_signal`, `windows`, `network`, `network_listen`) are default-deny and
must be requested via manifest `capabilities`.

Plugin dirs are watched (unless `[plugins] watching_enabled = false`) and
hot-reload on change. `flash plugins show` (`:plugins show`) opens the plugin
dashboard with per-plugin runtime state; `:plugins reload` restarts
everything, including plugins parked in `failed`.
