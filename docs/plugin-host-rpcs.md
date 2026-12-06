# Plugin host RPCs

The requests an out-of-process plugin makes of the host over Protocol v1
(`MethodTag` `64..=88`): what each method takes, what it answers and what bounds
it. The [plugin protocol](plugin-protocol.md#host-rpcs) covers the
`call`/`cancel`/`reply_ok`/`reply_unhandled`/`reply_error` binary envelope,
capability gate, and typed binary payloads; `protocol/v1.json` and the
[specification](plugin-protocol.md#schemas-and-constants) pin every tag, type,
and bound here.

Protocol v1 exposes **twenty-five host RPCs**, gated strictly per plugin by
its declared manifest capabilities so out-of-process Rust plugins hold zero
`unsafe` Mach, IOKit, CoreAudio, EventKit, `libproc`, or CoreGraphics FFI.

Twenty-two are capability-gated host surfaces (`host.open` `64`, `host.fetch`
`65`, `host.app` `66`, `host.ax` `67`, `host.ae` `68`, `host.wifi` `69`,
`host.power` `70`, `host.process_table` `71`, `host.hardware` `72`,
`host.input` `76`, `host.system` `77`, `host.audio` `78`, `host.app_items`
`79`, `host.calendar` `80`, `host.process_signal` `81`, `host.clipboard` `82`,
`host.windows` `83`, `host.navigate` `84`, `host.notify` `85`, `host.alert`
`86`, `host.command` `87`, and `host.status_eval` `88`), alongside three
built-in inter-plugin and status RPCs (`host.service_call` `73`, `host.emit`
`74`, and `host.status_read` `75`).

All Apple-TCC and privileged macOS operations (`HostAppItems`,
`HostCalendarEvents`, `HostProcessTable`, `HostProcessSignals`,
`HostSystemActions`, `CoreAudioDevices`, `AXBroker`, `AppleScriptRunner`,
`HostPowerAssertions`, `HostHardwareMetrics`, `HostPromptInput`,
`HostWindows`) remain in Flash's queue-confined host providers behind these
RPCs.

## Opening URLs and apps

`host.open` (`open` capability) takes `{"url"}` or `{"bundle_id"}`, never both:

- `{"url": "https://…", "if_handled"?: true}` opens a non-`file:` URL through
  LaunchServices and returns `{"opened": true, "bundle_id"?: "…"}` naming the
  resolved handler bundle ID when known. Setting `"if_handled": true` checks
  whether an application is registered for the URL first and returns an error
  (`no application opens the URL`) without invoking LaunchServices if none is
  (useful for trying an app-specific scheme such as `zoommtg:` before a web
  fallback).
- `{"bundle_id": "com.example.app"}` activates or launches that application
  and returns `{"opened": true, "bundle_id": "com.example.app"}`.

A `file:` URL is always refused (`host.open does not open local files`), and
only allowlisted schemes (`https:`, `http:`, `mailto:`, plus safe meeting deep
links `zoommtg:`, `msteams:`, `webex:`, `facetime:`, `facetime-audio:` when
`"if_handled": true`) are permitted so a sandboxed plugin cannot write a script
into its data directory or launch arbitrary local protocol handlers
(`shortcuts:`, `ssh:`, `smb:`, `javascript:`).

## Fetching HTTP(S) URLs

`host.fetch` (`network_fetch` capability) performs an allowlisted HTTP `GET` or
`POST` inside the host on behalf of a network-denied plugin. Params: `{"url",
"method"?, "body"?, "content_type"?, "timeout_ms"?, "max_bytes"?}`.

- Every URL and every HTTP redirect target must match either a prefix in the
  manifest's `fetch_urls` or a configured URL setting in `fetch_settings`.
  By default only `https://` URLs on public hosts are accepted; loopback,
  RFC1918 private, link-local, and cloud-metadata hosts/IPs are blocked.
- Adding the `fetch_loopback` capability (which requires `network_fetch`) also
  permits loopback `http://` and `https://` (`127.0.0.1`, `localhost`, `[::1]`)
  for local daemons such as Ollama (`127.0.0.1:11434`), while keeping RFC1918 /
  link-local / cloud-metadata hosts, non-loopback `http://`, and Flash's own
  internal loopback ports (`debug.http_inspector_port`,
  `telemetry.receiver.port`) strictly blocked on both initial requests and
  redirects.
- `method` defaults to `"GET"` and accepts `"GET"` or `"POST"`. `body` (at most
  256 KiB) and `content_type` (single-line header value) are allowed on `"POST"`
  only. Cancelling the calling RPC aborts the in-flight `URLSessionDataTask`.
- Bounds default to 1 MiB (`quotas.fetch_response_bytes`) and 8 s
  (`quotas.fetch_timeout_ms`), raiseable via manifest `fetch_limits` up to
  4 MiB and 30 s, with at most 4 concurrent fetches per plugin. Bytes are
  bounded while streaming, not after buffering.
- Each plugin gets a pooled ephemeral `URLSession` (no cookies or ambient
  credentials) torn down when the plugin stops.
- Reply (`HostFetchReply`): `{status: u16, body: bytes, content_type?: string}`.
  `body` travels directly as a length-prefixed raw binary byte slice
  (`[u32 LE len][bytes]`) with zero base64 encoding overhead. `host.fetch`
  succeeds for any HTTP status; the Rust SDK's `ctx.host().fetch_text(url)`
  convenience checks for HTTP 2xx and UTF-8, and `ctx.host().fetch_post(...)`
  sends typed POST requests.

## App control

`host.app` (`app_control` capability) carries a required discriminator `op`:

- `{"op": "activate", "pid": <i32>}` — raises the application with positive
  `pid`. Reply: `{"ok": true}`.
- `{"op": "focused"}` — returns the focused non-Flash target application:
  `{"pid"?: <i32>, "bundle_id"?: "<id>", "window_id"?: <u32>, "front_window_frame"?: {x, y, width, height}}`,
  where `window_id` is the WindowServer window ID (`CGWindowID`, used by
  `screenshot` without CoreGraphics FFI) and `front_window_frame` is in global
  NSScreen coordinates.
- `{"op": "post_keys", "pid": <i32>, "keys": [{"key_code": <u16>, "modifiers": [...]}], "interval_ms"?: <u32>}`
  — synthesizes 1 to 32 modified key chords (`key_code < 128`, at least one of
  `"command"`, `"control"`, or `"option"` alongside optional `"shift"`).
  Refuses Shift-only typing, refuses Flash's own PID and protected credential /
  auth apps, and aborts pending delayed chords if the plugin stops or reloads.
  Reply: `{"ok": true}`.
- `{"op": "running", "bundle_id": "<id>"}` — reports whether a macOS
  application with `bundle_id` is currently running (`{"running": <bool>, "pid"?: <i32>}`).
- `{"op": "installed", "bundle_id": "<id>"}` — reports whether LaunchServices
  resolves an installed application bundle for `bundle_id` (`{"installed": <bool>}`).
- `{"op": "launch", "bundle_id": "<id>"}` — launches or activates `bundle_id`
  via `NSWorkspace` (requires an active user action `servesUser` and refuses
  Flash's own bundle ID). Reply: `{"ok": true}`.

## Composer paste and submit

`host.input` (`input_paste` capability, tag `76`) delivers a user-authored
prompt into a target desktop application's composer without exposing clipboard
reads to the plugin:

- `{"op": "borrow_paste_and_submit", "bundle_id": "<id>", "text": "<prompt>", "new_chat_keys"?: [...], "submit"?: <bool>}`
  — requires an active user action (`servesUser`), refuses Flash's own bundle
  ID and protected credential/auth apps (`PluginSensitiveTarget`), rejects empty
  text or payloads above `64 KiB`, activates or waits for `bundle_id`, saves
  the host's `NSPasteboard` items, optionally sends up to 4 modified
  `new_chat_keys` chords, writes `text` transiently, pastes with Cmd+V,
  optionally presses Return when `submit` is `true`, and restores the previous
  pasteboard contents once the target settles (driven by `PollScheduler`, never
  blocking the main thread). Reply: `{"ok": true}`.

## Accessibility

`host.ax` (`accessibility` capability) brokers `AXUIElement` trees across the
process boundary via a discriminator `op`:

- `{"op": "snapshot", "root": "windows" | "menu_bar", "pid"?: <i32>, "follow"?: [...], "collect"?: [...], "prune_roles"?: [...], "max_nodes"?: <u32>}`
  — BFS-walks the target tree (default `max_nodes = 3000`, hard cap `4096`, 5 s
  host budget including queue admission), refusing Flash's own PID, protected
  credential/auth apps, and sensitive text-content attributes (`AXValue`,
  `AXSelectedText`, `AXSelectedTextRange`, `AXNumberOfCharacters`,
  `AXSharedCharacterRange`, `AXDocument`, `AXPlaceholderValue`), and returns an
  **`AxColumnarSnapshot`** of equal-length parallel arrays instead of nested
  objects:

  ```json
  {
    "pid": 512,
    "handles": [1, 2, 3],
    "roles": ["AXWindow", "AXTabGroup", "AXRadioButton"],
    "titles": ["Inbox", null, "Tab 1"],
    "frames": [{"x": 0, "y": 0, "width": 1200, "height": 800}, null, {"x": 12, "y": 760, "width": 120, "height": 28}],
    "parents": [-1, 0, 1],
    "enabled": [true, true, true],
    "extra": {"AXURL": [null, null, "https://example.com"]}
  }
  ```

  `parents[i]` is `-1` for roots or a parent index in `0..<N`. `"windows"`
  requires a positive `pid`. `"menu_bar"` walks the menu bar of the app that
  owns it (returning that app's `pid`, never Flash's own menus). Snapshots
  supersede previous handles for that app/root and fail atomically on expiry
  or AX timeout (never returning partial handles). `windows` and `menu_bar`
  walks use separate host queues, and menu-bar reads never contend on Gecko's
  process lock.
- `{"op": "perform", "handle": <u64>, "action"?: "<AXAction>"}` — invokes an
  AX action on a live handle (default `AXPress`). Stale or retired handles
  return an error (`stale ax handle`). Reply: `{"ok": true}`.
- `{"op": "set", "handle": <u64>, "attribute": "<AXAttr>", "value": <bool>}`
  — sets a boolean AX attribute (such as `AXFocused`); non-boolean values are
  rejected. Reply: `{"ok": true}`.
- `{"op": "select_child", "parent": <u64>, "child": <u64>}` — selects `child`
  inside `parent`. Reply: `{"ok": true}`.

## Apple Events

`host.ae` (`apple_events` capability) runs fixed host-owned AppleScript
templates off the main thread on Flash's persistent serialized OSA worker
(`AppleScriptRunner`, with bounded LRU script caching). It never accepts
plugin-supplied script source; every supplied string becomes an escaped
literal. Params carry a required `op` and optional `timeout_ms` (1–30,000 ms,
default 10,000 ms):

| `op` | Fields | Purpose |
| --- | --- | --- |
| `browser_tabs` | `bundle_id` | List open tabs of a declared Chromium or WebKit browser |
| `browser_select` | `bundle_id`, `url?`, `title?`, `window?`, `tab?` | Select a tab in a declared Chromium or WebKit browser |
| `browser_tab_index` | `bundle_id`, `index` | Select the 1-based tab `index` |
| `browser_tab_move` | `bundle_id`, `forward` | Reorder the active tab in a WebKit browser |
| `shortcuts_list` | — | List shortcuts via Shortcuts Events (`com.apple.shortcuts.events`) |
| `shortcut_run` | `name` | Run a shortcut by exact name via Shortcuts Events |
| `chat_submit` | `bundle_id` | Send Return via System Events while the declared browser stays frontmost |
| `media_now_playing` | `bundle_id`, `artist` | Read `player state` and current track (plus artist when `artist` is `true`) of a running media player in `apple_events_targets` |

Every target app must appear in the manifest's `apple_events_targets` (and, for
browser ops, in an official manifest's [`browser_engines`](plugin-protocol.md#manifest)).
`shortcut_run` additionally requires an active user action (`servesUser`), so a
background plugin cannot run macOS Shortcuts silently.
`protocol/v1.json` bounds generated source to 64 KiB, result to 1 MiB, and
in-flight concurrency to 4 per plugin (enforced asynchronously without blocking
GCD threads). Reply: `{"result": "<string>"}` (with a single trailing newline
stripped). Operation inputs and results never enter logs.

## Wi-Fi

`host.wifi` (`wifi_info` capability) reads active CoreWLAN interface metadata
inside the host. Params: `{"request_authorization"?: <bool>}` (defaults to
`false`).

- Pass `false` for passive reads; pass `true` only from an explicit user
  action (such as `:sysinfo refresh`) permitted to show macOS's Location
  prompt (the host suppresses `request_authorization: true` whenever the call
  is not serving an active user action). An undetermined authorization request
  returns immediately after starting the prompt without holding the RPC open.
- Reply: `{"authorized": <bool>, "ssid"?: "<name>", "bssid"?: "<mac>", "rssi"?: <i32>, "noise"?: <i32>, "channel"?: <i32>, "transmit_rate"?: <f64>}`.

## Power assertions

`host.power` (`power_assertions` capability) acquires and releases host-owned
IOKit keep-awake assertions (equivalent to `caffeinate -dimsu`: display sleep,
user idle system sleep, disk idle, system sleep, plus a user-activity wake) so
plugins such as `caffeinate` need zero `unsafe` IOKit FFI and no `sandbox.mach`
entry. Params carry a required discriminator `op`:

- `{"op": "acquire", "seconds"?: <u64>}` — acquires a set of keep-awake
  assertions (omit `seconds` or pass `0` for indefinite duration). Reply:
  `{"ids": [<u32>, ...]}`.
- `{"op": "release", "ids": [<u32>, ...]}` — releases assertion IDs owned by the
  calling plugin (one plugin can never release another plugin's assertions).
  Reply: `{"ok": true}`.

The host's `HostPowerAssertions` registry tracks assertion IDs per `pluginID`
and automatically releases every assertion held by a plugin when that plugin
stops, crashes, reloads, or when the resident shuts down.

## Process table

`host.process_table` (`process_table` capability) reads process ancestry and
resource snapshots on the host's dedicated serial `.userInitiated` queue via
`HostProcessTable` (`LibprocKernel`) so plugins such as `processes` and
`tmux` never call `libproc` directly. The host never reads or returns
process arguments (`argv`) or environment (`envp`). Params carry a required
discriminator `op`:

- `{"op": "parents"}` — returns the visible process parent table as equal-length
  columnar arrays `{"pids": [<i32>, ...], "ppids": [<i32>, ...]}` (bounded to
  `4,096` processes).
- `{"op": "list", "pids"?: [<i32>, ...], "include_names"?: <bool>}` — snapshots
  every visible process the user may measure (omitting executable basenames
  unless `include_names` is `true`) or up to `4,096` specified `pids` (always
  including executable basename `name`). Reply:
  `{"at_ns": <u64>, "processes": [{"pid": <i32>, "cpu_ns": <u64>, "resident_bytes": <u64>, "disk_read_bytes": <u64>, "disk_write_bytes": <u64>, "start_abstime": <u64>, "name"?: "<str>", "threads"?: <i32>, "sockets"?: <i32>}], "path"?: "<str>", "started_at"?: <i64>, "truncated": <bool>}`.
- `{"op": "tree", "root": <i32>}` — breadth-first snapshot of positive `root`
  and its reachable descendants (bounded to `4,096` processes), adding per-row
  `name`, `threads`, and `sockets` counts alongside the root's executable
  `path`, `started_at` Unix timestamp, host `total_memory_bytes`, and (when the
  executable sits in an `.app` bundle) `bundle_path`, `bundle_id`, and
  `bundle_version`. Reply shares the `list` snapshot schema.

## Hardware metrics

`host.hardware` (`hardware_metrics` capability) reads aggregate macOS kernel
and IOKit telemetry counters on the host's dedicated serial `.utility` queue
via `HostHardwareMetrics` — never touching user files, process arguments, or
screen pixels — allowing `sysinfo` to run with zero `unsafe`, zero `libc`, and
no `sandbox.mach` entry. Params carry a required discriminator `op`:

- `{"op": "cpu"}` — aggregate CPU ticks and load averages:
  `{"user": <u64>, "system": <u64>, "idle": <u64>, "nice": <u64>, "load1": <f64>, "load5": <f64>, "load15": <f64>}`.
- `{"op": "gpu"}` — IOKit `IOAccelerator` entries:
  `{"accelerators": [{"name": "<str>", "model"?: "<str>", "performance": {"<metric>": <f64>}}]}`.
- `{"op": "memory"}` — VM, swap, and memory-pressure counters:
  `{"total_bytes": <u64>, "page_size": <u64>, "free_pages": <u64>, "speculative_pages": <u64>, "wired_pages": <u64>, "compressor_pages": <u64>, "swap_total_bytes": <u64>, "swap_used_bytes": <u64>, "pressure_level"?: <i32>}`.
- `{"op": "storage", "include_volumes"?: <bool>}` — IOKit block-storage driver
  byte counters and (when `include_volumes` is `true`) mounted local volumes:
  `{"block_drivers": [{"registry_id": <u64>, "bytes_read"?: <u64>, "bytes_written"?: <u64>}], "volumes"?: [{"mount_point": "<str>", "block_size": <u32>, "blocks": <u64>, "blocks_available": <u64>}]}`.
- `{"op": "interfaces"}` — network interface byte counters:
  `{"interfaces": [{"name": "<str>", "received_bytes": <u64>, "sent_bytes": <u64>}]}`.
- `{"op": "routes", "family": "ipv4" | "ipv6"}` — default routes for the
  requested address family:
  `{"routes": [{"interface_index": <u16>, "interface"?: "<str>"}]}`.
- `{"op": "power", "include_smart_battery"?: <bool>}` — `IOPowerSources`
  snapshot plus optional `AppleSmartBattery` diagnostics (`cycle_count`,
  `design_capacity`, `raw_max_capacity`, `nominal_charge_capacity`,
  `temperature`, `adapter_watts`, `health_condition`):
  `{"sources": {"providing"?: "<str>", "sources": [...]}, "smart_battery"?: {...}}`.

## System actions

`host.system` (`system_actions` capability, tag `77`) runs one named host-owned
macOS session or power action via `HostSystemActions` (lock chord on main; power
requests, screen saver, and fixed System Events / Finder scripts on
`flash.system-actions`). Params: `{"action": "<name>"}` where `<name>` is one
of `"lock_screen"`, `"sleep"`, `"display_sleep"`, `"screensaver"`,
`"toggle_appearance"`, `"restart"`, `"shutdown"`, `"logout"`, or
`"empty_trash"`.

- Destructive actions (`"restart"`, `"shutdown"`, `"logout"`, `"empty_trash"`)
  claim an active user-confirmed `perform` (`claimConfirmedPerform`); calling
  one outside a confirmed perform (or a second time in the same perform) is
  refused with `confirmation required`.
- Reply: `{"ok": true}`.

## Audio devices

`host.audio` (`audio_devices` capability, tag `78`) controls CoreAudio output
volume, mute, and default input/output devices on `flash.host.audio` via
`CoreAudioDevices`. Params carry a required discriminator `op`:

- `{"op": "step_volume", "ticks": <i32>}` — steps output volume by non-zero
  `ticks` (bounded to `±16`). Reply: `{"percent": <i32>, "muted": false}`.
- `{"op": "toggle_mute"}` — toggles output mute. Reply:
  `{"percent": 0, "muted": <bool>}`.
- `{"op": "output_volume"}` — reads current volume and mute state. Reply:
  `{"percent": <i32>, "muted": <bool>}`.
- `{"op": "list", "direction": "input" | "output"}` — lists audio devices for
  that direction. Reply: `{"devices": [{"uid": "<str>", "name": "<str>", "is_default": <bool>}]}`.
- `{"op": "select", "direction": "input" | "output", "uid": "<str>"}` — selects
  the default device for `direction`. Reply: `{"ok": true}`.

## Apple app items

`host.app_items` (`app_items` capability + manifest `app_items_kinds`, tag `79`)
reads and reveals Apple Notes, Reminders, or Contacts items through host-owned
`HostAppItems` queues (one serial queue per app). Every call names
`"kind": "notes" | "reminders" | "contacts"`, which must be listed in the
calling plugin's manifest `app_items_kinds` (otherwise refused):

- `{"op": "access", "kind": "<kind>"}` — checks TCC access without prompting.
  Reply: `{"access": "granted" | "denied" | "undetermined", "can_request": <bool>}`.
- `{"op": "request_access", "kind": "<kind>"}` — asks macOS for access when
  undetermined; strictly gated on an active user action (`servesUser`) so a
  background plugin can never raise a TCC prompt. Reply shares the `access`
  schema.
- `{"op": "list", "kind": "<kind>"}` — lists items when access is granted (never
  prompts and never launches Notes). Reply:
  `{"access": "<state>", "items"?: [{"id": "<str>", "title": "<str>", "list"?: "<str>", "list_index"?: <i32>, "created_unix"?: <f64>, "search_aliases": "<str>"}], "truncated"?: <bool>}`.
- `{"op": "show", "kind": "<kind>", "id": "<str>"}` — reveals a validated item
  ID in its owning app. Reply: `{"ok": true}`.

## Calendar

`host.calendar` (`calendar` capability, tag `80`) reads EventKit calendars on
`flash.calendar` through `HostCalendarEvents` (and the `calendar` capability
likewise gates delivery of the `core:calendar.changed` wire event). Params carry
a required discriminator `op`:

- `{"op": "access"}` — checks Calendars access without prompting. Reply:
  `{"access": "granted" | "denied" | "undetermined"}`.
- `{"op": "request_access"}` — requests Calendars access when undetermined.
  Reply shares the `access` schema.
- `{"op": "list", "from_unix": <f64>, "to_unix": <f64>, "calendars": [<str>, ...]}`
  — reads events overlapping `[from_unix, to_unix)` across the named calendar
  titles (empty reads every event calendar; bounded to a 14-day window, 64
  calendars, and 1,000 events). Raw event notes never cross the wire — only
  link-shaped runs extracted host-side (`notes_links`, at most 32 per event).
  Reply:
  `{"access": "<state>", "events"?: [{"id": "<str>", "title": "<str>", "start_unix": <f64>, "end_unix": <f64>, "is_all_day": <bool>, "calendar": "<str>", "declined": <bool>, "canceled": <bool>, "url"?: "<str>", "location"?: "<str>", "notes_links": ["<str>", ...]}], "truncated"?: <bool>}`.

## Process signals

`host.process_signal` (`process_signal` capability, tag `81`) sends a POSIX
signal to 1–256 processes on `flash.process-signals` via `HostProcessSignals`.
Params:
`{"signal": "term" | "kill", "targets": [{"pid": <i32>, "expected_start_abstime"?: <u64>}, ...]}`.

- Requires an active user-confirmed `perform` (`claimConfirmedPerform`),
  claiming the confirmation once for the whole batch.
- Unconditionally refuses PID ≤ 1 (`launchd`, process groups), negative PIDs,
  and Flash's own PID.
- When `expected_start_abstime` is set, verifies each PID's start time against
  live `HostProcessTable` state immediately before signalling so a recycled PID
  is reported `not_found: true` instead of signalling an unrelated process.
- Reply:
  `{"results": [{"pid": <i32>, "ok": <bool>, "not_found": <bool>, "error"?: "<str>"}]}`.

## Peer services, events, and status reads

Three always-allowed RPCs (no extra capability required) connect plugins with
peer services, the host `EventBus`, and live status snapshots:

- **`host.service_call` (tag `73`)** — `HostServiceCallParams { service, method, payload: bytes, timeout_ms? }`
  invokes a declared peer plugin service mediated by the host `ServiceRegistry`,
  forwarding raw binary bytes untouched (zero-decode relay) along with a
  host-constructed `ServiceCallContext` (`origin`, `call_chain`, `depth`,
  monotonic `deadline_ns`, `confirmed_token`, `taint`) to the target plugin's
  `service.call` handler (`MethodTag` `10`). `ServiceRegistry` enforces
  `visibility` (`internal` is host-only), cycle rejection against `call_chain`,
  max depth 4, monotonic deadline clamping, recursive cancel-tree propagation,
  automatic on-demand wake of dormant providers, information-flow taint gates
  (blocking `external` and `destructive` services under `untrusted_web` /
  `clipboard` / `user_query` taint without user confirmation), and mandatory
  confirmation on `destructive` services. Accepts either a bare interface
  (`"llm.v1"`) or an explicit `"<plugin_id>/<interface>"` target. Reply:
  `ServiceCallReply { payload: bytes }`.
- **`host.emit` (tag `74`)** — `HostEmitParams { event, payload: BinaryValue }`
  publishes a plugin-scoped `<plugin>:<event>` notification onto the host
  `EventBus` for subscribed plugins and monitors. Enforces strict `<plugin_id>:`
  prefix ownership, manifest `emits` declaration, a 64 KiB payload cap, and a
  200 events / 10 s sliding-window rate limit. Reply: `OkReply { ok: true }`.
- **`host.status_read` (tag `75`)** — `HostStatusReadParams { key }` reads a
  live status bar variable (`<plugin>.<segment>`, `flash.<plugin>.<segment>`,
  or `flash.plugins.{loaded,running,error}_count`) directly from the host's
  in-memory status snapshot without waking or spawning its owning plugin. Reply:
  `HostStatusReadReply { value?: StatusValue }`.

## Capabilities

A plugin may call a `host.*` method only when its manifest `capabilities` list
declares the matching capability:

| Capability | Opens |
| --- | --- |
| `open` | `host.open` (non-`file:` URLs and app bundle IDs) and `host.navigate` (restore navigation to a registered source URL such as `tmux://` or a browser tab URL) |
| `network_fetch` | `host.fetch` (allowlisted HTTPS GET/POST via `fetch_urls` / `fetch_settings` within `fetch_limits`; keeps the child network-denied) |
| `fetch_loopback` | Requires `network_fetch`; additionally allows loopback HTTP(S) (`127.0.0.1`, `localhost`, `[::1]`) on `host.fetch`, `fetch_urls`, and `fetch_settings`, while blocking Flash's own inspector and OTLP ports |
| `network_listen` | Composes loopback-only `AF_INET` `network-bind` and `network-inbound` rules (`localhost:<port>`) into the deny-default Seatbelt profile when enabled (`sandbox.loopback_listen_port_setting` + optional `sandbox.loopback_listen_enabled_setting`); zero outbound network and zero DNS |
| `app_control` | `host.app` (`activate`, `focused` including `window_id`, `post_keys`, `running`, `installed`, `launch`, `running_all`, `hide`, `unhide`, `launch_query`) |
| `input_paste` | `host.input` (`borrow_paste_and_submit`, host-owned clipboard save/restore + paste + optional Return, `servesUser`-gated) |
| `accessibility` | `host.ax` (`snapshot`, `perform`, `set`, `select_child`) |
| `apple_events` | `host.ae` (typed templates scoped to `apple_events_targets`) |
| `wifi_info` | `host.wifi` (CoreWLAN metadata behind host-owned Location grant) |
| `power_assertions` | `host.power` (host-owned IOKit keep-awake assertions auto-released on stop/crash) |
| `process_table` | `host.process_table` (`parents`, `list`, `tree` via host libproc; never exposes `argv` or `envp`) |
| `hardware_metrics` | `host.hardware` (`cpu`, `gpu`, `memory`, `storage`, `interfaces`, `routes`, `power` telemetry) |
| `system_actions` | `host.system` (named macOS session/power/appearance/Trash actions; destructive ones require a confirmed perform) |
| `audio_devices` | `host.audio` (`step_volume`, `toggle_mute`, `output_volume`, `list`, `select` over CoreAudio) |
| `app_items` | `host.app_items` (`access`, `request_access` `servesUser`-gated, `list`, `show` scoped to manifest `app_items_kinds`) |
| `calendar` | `host.calendar` (`access`, `request_access`, `list` with notes stripped to `notes_links`) plus `core:calendar.changed` delivery |
| `clipboard_read` | Receive host-captured `core:clipboard.changed` events (concealed/transient pasteboard entries stripped by host; implicitly taints caller with `clipboard` in `ServiceRegistry`) |
| `clipboard_write` | `host.clipboard` (`write`, `servesUser`-gated pasteboard restore + optional paste into non-sensitive target app with host-owned image loading) |
| `process_signal` | `host.process_signal` (confirmed-perform batch `term`/`kill` with optional `expected_start_abstime`; refuses PID ≤ 1 and Flash itself) |
| `windows` | `host.windows` (`screens`, `list`, `focused`, `apply_batch` with automatic crash-safe unpark on plugin stop/shutdown, `raise`, `place_app_window`, `set_managed`, `window_rules`) plus `core:windows.*` and `core:screens.changed` delivery |
| `notify` | `host.notify` (`send` / `clear` native macOS Notification Center alerts with length/ID validation and no arbitrary click URL or shell injection) |
| `status_alert` | `host.alert` (centred Flash `StatusAlert` with `info`/`warning`/`error` styles, deferred while an interactive confirmation owns the alert) |
| `host_command` | `host.command` (allowlisted typed `["flash", ...]` verb execution in-process; rejects shell commands, `resident quit`, `config reload`, `startup run`, and confirmation-gated destructive verbs) |
| `status_eval` | `host.status_eval` (batch-evaluate up to 256 status-format templates against `StatusBarController` and return trimmed plain-text values) |
| `network` | Sandbox-only: adds `network-outbound` to a sandboxed plugin's Seatbelt profile (still denying loopback and the resident's IPC socket); opens no host RPC |

Omitted capabilities are default-denied (`missing <capability> capability`).
Direct kernel process inspection remains closed inside every Seatbelt profile
(`PluginSandbox.processInfoRules` and `sysctlRules`,
[profile invariants](plugin-protocol.md#seatbelt-profile-invariants)), no
capability ever exposes process arguments or environment, and signalling other
processes requires both `process_signal` and an active user-confirmed `perform`.

## SDK convention

In Rust, `ctx.host()` borrows a typed `HostClient<'_>` with one async method
per RPC (`open_url`, `open_url_if_handled`, `open_app`, `open`, `fetch`,
`fetch_with`, `fetch_text`, `activate`, `focused`, `post_keys`, `app_running`,
`app_installed`, `app_launch`, `input_borrow_paste_and_submit`, `ax_snapshot`,
`ax_perform`, `ax_set`, `ax_select_child`, `ae`, `wifi`, `power_acquire`,
`power_release`, `process_parents`, `process_list`, `process_list_with_names`,
`process_tree`, `hardware_cpu`, `hardware_gpu`, `hardware_memory`,
`hardware_storage`, `hardware_interfaces`, `hardware_routes`,
`hardware_power`, `service_call`, `emit`, `status_read`, `system_action`,
`audio_step_volume`, `audio_toggle_mute`, `audio_output_volume`, `audio_list`,
`audio_select`, `app_items_access`, `app_items_request_access`,
`start_app_items_request_access`, `app_items_list`, `app_items_show`,
`calendar_access`, `calendar_request_access`, `calendar_list`,
`process_signal`, `clipboard_write`, `app_running_all`, `app_hide`,
`app_unhide`, `app_launch_query`, `windows_screens`, `windows_list`,
`windows_focused`, `windows_apply_batch`, `windows_raise`,
`windows_place_app_window`, `windows_set_managed`, `windows_rules`,
`navigate`, plus low-level `call_raw`).

Every method returns `Result<T, HostError>`, automatically propagates the
active request `trace`, and emits `Frame::Cancel` if the client timeout fires
first. Capability denials, malformed-param refusals, transport closure
(`host closed transport`), and timeouts (`host call timed out`) all surface
uniformly as `Err(HostError)`.
