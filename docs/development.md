# Development

The `flash` executable is both the resident app and its CLI. CLI commands
arrive over the resident's Unix domain socket
([IPC protocol](ipc-protocol.md)), connecting socket-first and pipelining
`hello` and `request` in one round trip; native mappings dispatch the same
command definitions in process. The host owns discovery, overlays and
committed mouse events.

Official executable Rust plugins compile as independent standalone
zero-`unsafe` binaries (`#[flash_plugin::main]`, embedding verified `FLSHMETA`
v1 binary metadata and declared with `"binary": "flash-plugin-<id>"` in
`manifest.json`) running in isolated per-plugin Seatbelt sandboxes (unless
`"sandbox": false`) over one-shot `AF_UNIX` Protocol v1 binary sockets
(`FLASH_PLUGIN_SOCK`, authenticated via `LOCAL_PEERPID`), two declarative data
packs (`defaults`, and `emojis` via `sources[].catalog_file`) load with zero
child processes, and third-party Rust crates (compiled and `otool -L` audited
by `RustPluginBuilder`) or prebuilt executables run in isolated per-plugin
sandboxed processes via `"binary"`.

The maintained contracts:

- [Architecture](architecture.md): ownership, coordinates and deterministic hints.
- [Prepared model](prepared-model.md): cache validity and refresh scheduling.
- [Normal mode](normal-mode.md): input routing, latency and mode transitions.
- [Plugin cookbook](plugin-cookbook.md): build a small plugin.
- [Protocol](plugin-protocol.md) and [Rust SDK](plugin-rust-sdk.md): wire contract and SDK examples.
- [IPC protocol](ipc-protocol.md): the socket the CLI and scripts speak, and its JSON Schemas.
- [Plugin performance](plugin-performance.md): subprocess, scheduling and resource guidance.
- [Contributor guide](https://github.com/aymericbeaumet/flash/blob/main/AGENTS.md): repository constraints and required checks.

Flash's local [browser help](help.md) (`flash help show`) exposes
[runtime](/state), [plugins](/plugins) and [logs](/logs) views for the running
process; the loopback server also exposes
`/api/state`, `/api/logs`, `/api/traces` and the `/api/events` stream
([observability](observability.md)), to requests carrying the access token in
`~/Library/Application Support/Flash/help-token` as
`Authorization: Bearer <token>` ([routes](help-internals.md#routes-and-ownership)). `flash resident status` and
`flash resident doctor` return local CLI diagnostics over the same socket,
and `flash events watch` streams the host events. A plugin's help belongs in its manifest; everything else Flash
documents is this documentation.

## Build from source

Development is verified on macOS 26 with Xcode 26.6 and mise; the built app
targets macOS 13+ ([the macOS floor](release.md#the-macos-floor)). mise is the
single developer environment: the repository's `mise.toml` pins Python, Rust
with rustfmt, clippy and both macOS targets, Node, pnpm, Zig and cargo-about
(plus gh for release publication), sets the shared environment, and defines
every entry point as a task.

`mise run <task>` runs a task from the repository root with the pinned tools
first on PATH, whatever the shell's PATH holds, so a different Zig or Node
installed elsewhere never leaks into a build. `mise tasks ls` lists the tasks;
arguments follow `--`.

Every task works on its own from a fresh checkout: it installs the pinned
tools it is missing (`mise.toml` turns task auto-install on, even where a
global mise configuration turned it off) and runs the tasks and builds it
depends on. Outside mise, a build needs only Xcode; the browser fixtures also
need Firefox.

```bash
git clone https://github.com/aymericbeaumet/flash.git
cd flash
mise trust
mise run install:dev
```

Commit `mise.lock` alongside tool pin changes. It records versions, download
URLs and checksums for Apple Silicon, Intel macOS and Linux CI.
`mise run setup` installs the project tools with `--locked`; CI also requires
this lockfile. Other tasks use its recorded downloads during automatic
installation.

Refresh it with `mise lock` after changing `mise.toml`. Swift builds require
`Package.resolved`, Rust builds use `--locked`, and frontend builds use
`pnpm install --frozen-lockfile`. Xcode and browsers used by GUI fixtures and
benchmarks are system applications; mise owns the other development tools. CI
selects Xcode 26.6 explicitly.

Before the first build: install Xcode (the Swift toolchain and `swift format`
come from it; Xcode 26.6 is the verified version, older ones are untested) and
[mise](https://mise.jdx.dev) (2026.11.9 or later, which `mise.toml` requires;
CI uses 2026.11.12).

A task downloads the pinned tools (Python, Rust, Node, pnpm, Zig, cargo-about,
gh) on first use; the first build compiles libghostty-vt from Ghostty's pinned
revision with Zig, which takes several minutes and keeps a few hundred
megabytes of sources and per-architecture outputs under `build/ghostty`.
Plugin crates build into `build/plugin-target`. mise manages tool
installations; its Rust backend uses rustup's toolchain directory. Build
outputs stay in the checkout. `mise run setup` installs project tools and
builds libghostty-vt ahead of time.

The installer builds and signs the app, installs it as
`/Applications/Flash 🧪.app`, starts the resident process, and walks through
the one-time Accessibility grant.
`mise run install:release` installs a clean universal build as
`/Applications/Flash.app` instead; it is never for development.

## Tasks

The implementations live in `Scripts/`; call the task, not the script. There
is no Makefile, justfile, Taskfile or wrapper script: a new entry point is a
task in `mise.toml` with a description, and the guardrails reject anything
else.

| Task | Runs | When |
| --- | --- | --- |
| `setup` | Locked installation of project tools, then `build:ghostty` | Optional: fetch every tool and build libghostty-vt ahead of time |
| `check` | `fmt`, `lint`, `guardrails`, `test:plugins`, `test`, in order | Before every commit: the required checks |
| `check:concurrency` | `Scripts/check-concurrency.py`, after `build:ghostty` | A change to threading in `flash`: its diagnostic count under complete data-race checking against the baseline; `-- --write` records a lower one |
| `fmt` | `swift format format --in-place` over `Sources`, `Tests` and `Package.swift` | Format Swift sources |
| `lint` | `swift format lint --strict` over the same paths | Lint Swift sources |
| `guardrails` | `Scripts/check-guardrails.sh` | The hard-constraint guardrails, this environment's rules included |
| `test` | `swift test`, after `build:ghostty` and `build:plugins` | The Swift suite against real plugin binaries; `-- --filter <name>` narrows it |
| `test:plugins` | `Scripts/test-plugins.sh` | The plugin gate over the `Plugins/` Cargo workspace; `-- --lane lint`, `units`, `build` or `all` (the default) |
| `test:plugin` | `cargo test --manifest-path Plugins/Cargo.toml -p <package> --locked` | One workspace package while iterating: `mise run test:plugin flash-plugin-tmux` or `flash_plugin` |
| `fmt:inspector` | `prettier --write` in `Inspector/` | Format the help UI sources |
| `lint:inspector` | `prettier --check` and `eslint` in `Inspector/` | Lint the help UI sources |
| `test:inspector` | `pnpm lint`, `pnpm check` and `node --test *.test.ts` in `Inspector/` | Help UI and docs changes: the unit tests also build the published site and hold it and the committed help page to their size budgets |
| `test:status-format` | `Scripts/test-status-format-oracle.py`, after `build:tmux-oracle` | Status-language changes; `-- --record` updates the corpus |
| `test:integration` | `test:integration:native`, `:browser`, `:electron`, in turn | Hint discovery or commit changes |
| `test:integration:native` | `Scripts/test-integration-native.sh`, after `install:dev` | AppKit fixture: real host clicks |
| `test:integration:browser` | `Scripts/test-integration-browser.sh`, after `install:dev` | Firefox fixtures: AX targets against reference DOM markers |
| `test:integration:electron` | `Scripts/test-integration-electron.sh`, after `install:dev` | Electron fixture: real host clicks |
| `test:ghostty` | `Scripts/test-build-ghostty.sh` | Ghostty pin changes: a cold bootstrap in a tagged repository |
| `test:app-bundle` | `Scripts/test-app-bundle.py` | Release bundle validator changes |
| `test:notices` | `Scripts/test-third-party-notices.py`, `Scripts/test-ghostty-notices.py` | Notice inventory changes |
| `test:publish` | `Scripts/test-publish-github-release.sh` | Release publication changes |
| `test:cask` | `Scripts/test-update-homebrew-cask.sh` | Homebrew cask changes |
| `test:hints-summary` | `Scripts/test-hints-latency-summary.py` | Latency parser changes |
| `test:log-summary` | `Scripts/test-log-summary.py` | Log summary changes |
| `build` | `swift build`, after `build:ghostty` | A debug build of the package, with the resident's modules optimized (`optimizedInDebug` in `Package.swift`) |
| `build:ghostty` | `Scripts/build-ghostty.sh` | libghostty-vt for this Mac; `-- --release` builds it universal |
| `build:plugins` | `Scripts/build-plugins.sh dev` | Dev `flash-plugin-probe` and standalone `Plugins/<id>/flash-plugin-<id>` binaries, signed with the "Flash Dev" identity once `install:dev` created it, so an unchanged binary is never republished under the running resident; `-- <id>` builds only that plugin |
| `build:protocol` | `Scripts/generate-protocol.py` | Regenerate Protocol v1 IR (`protocol/ir.json`) and Swift/Rust zero-AST binary wire bindings from `protocol/v1.json` |
| `build:emojis` | `Scripts/build-emojis.py` | Compile `Resources/emojis/` tables into the declarative `Plugins/emojis/emojis.json` static catalog |
| `build:inspector` | `Scripts/build-inspector.sh` | Frontend edits: rebuild the committed `inspector.html` |
| `build:schema` | `Inspector/scripts/state-types.ts`, then `ConfigSchemaTests`, `HelpRoutesTests` and the command manual and topic table tests with `FLASH_WRITE_SCHEMA=1` | Config key or default changes: rewrite the committed `docs/schema/flash.schema.json`. A new help page: rewrite `Inspector/src/lib/help-routes.json`. A new command, or a changed syntax or summary: rewrite the rows of the command reference in `docs/commands.md`. A new topic, once it has a category in `URLEventHandler.topicsByCategory`: rewrite `Inspector/src/lib/topic-categories.json`. A change to `docs/schema/inspector/state.schema.json`: rewrite the help's snapshot types, `Inspector/src/lib/state.generated.ts` |
| `build:site` | `Scripts/build-site.sh` | Docs changes: the published documentation and its link check |
| `build:social-card` | `Scripts/build-social-card.sh`, with headless Chrome | After editing `Scripts/social-card.html`: the image a shared link shows, `docs/assets/social-card.jpg` |
| `build:tmux-oracle` | `Scripts/build-tmux-oracle.sh` | The pinned tmux the status-format tests compare against |
| `build:release` | `Scripts/build.sh --release` | The universal release package, as CI builds it |
| `install:dev` | `Scripts/install.sh --dev` | Deploy every verified iteration |
| `install:release` | `Scripts/install.sh --release` | A clean universal release install; never for development |
| `install:fixture-collector` | `Scripts/install-firefox-fixture-collector.sh` | Collecting browser fixtures from Firefox |
| `bench:hints` | `Scripts/benchmark-hints.sh`, after `install:dev` | Hint latency per app class ([performance](performance.md)) |
| `bench:hints-summary` | `Scripts/hints-latency-summary.py` | Latency from any log: `-- --by-bundle ~/Library/Logs/Flash/flash.log*` |
| `bench:log-summary` | `Scripts/log-summary.py` | The first step of performance work: every distribution an audit reads, from the resident's logs ([performance](performance.md#start-with-the-log)) |
| `bench:plugins` | `Scripts/benchmark-plugins.py --build` | Plugin startup, ping, RSS and threads ([plugin performance](plugin-performance.md)) |
| `bench:footprint` | `Scripts/measure-footprint.sh` | The resident's CPU, wakeups and memory before and after a change |
| `bench:cli` | `Scripts/benchmark-cli.py` | The installed `flash` CLI's start-up and its round trip to the running resident over the socket ([performance](performance.md#cli-round-trip)) |
| `bench:help` | `Scripts/benchmark-help.mjs` | The browser help against the running resident: server replies, then load, navigation, typing and stream cost in headless Chrome ([performance](performance.md#browser-help)). `-- --site` measures a build of the published site instead, with no resident: its weight, first visits, a followed link and a search ([the published site](performance.md#the-published-site)) |
| `update:bangs` | `Scripts/update-bangs.sh` | Refresh the vendored Kagi bang list |
| `update:emoji-keywords` | `Scripts/update-emoji-keywords.sh` | Refresh the vendored Unicode CLDR emoji catalog and keywords |
| `update:plugin-dependency` | `Scripts/update-plugin-dependency.py` | One Rust dependency across the `Plugins/` workspace: `-- tokio 1.55.0` sets the requirement and refreshes `Plugins/Cargo.lock` ([dependency updates](#dependency-updates)) |
| `new:plugin` | `Scripts/new-plugin.sh` | Scaffold a bundled Rust plugin |
| `release:publish` | `Scripts/publish-github-release.sh` | CI only: publish the release and its archive |
| `release:cask` | `Scripts/update-homebrew-cask.sh` | CI only: update the Homebrew cask |

`mise.toml`'s `[env]` points every Cargo build at the shared
`build/plugin-target`, outside the plugin trees the dev resident watches, and
quiets pnpm's update notice. `test` sets `FLASH_REQUIRE_PLUGIN_BINARIES=1`, so
an unbuilt plugin fails the suite instead of skipping it; `test:status-format`
sets `FLASH_REQUIRE_TMUX_ORACLE=1`.

CI also requires the oracle in its Swift suite, and sets
`MISE_TASK_RUN_AUTO_INSTALL=false` so each job uses exactly the tools its
`jdx/mise-action` step installs. Every workflow action is pinned to a full
commit with its release in a comment
(`uses: actions/checkout@<sha> # v7.0.1`); the guardrails reject a tag or a
branch.

A test that passes on your Mac and fails in CI usually depends on one of two
things. GitHub's macOS runners start a job's processes clamped to utility
quality of service, so the main queue itself reports a utility class, and they
are several times slower. Reproduce the first with
`taskpolicy -c utility mise run test`.

For the second, wait for an effect (`waitUntilTrue`) instead of reading it
right after the call that causes it, never hand a harness to a queue through
an `unowned` capture, and never ask about a process by a made-up pid:
whichever process holds that pid on the runner answers.

## Dependency updates

Update exact tool pins in `mise.toml`, run `mise lock`, and commit application
lockfiles with dependency changes. Source-built Ghostty, tmux and its Unicode
and event libraries use pinned revisions or releases and verified SHA-256
archives. Ghostty upgrades also require reviewing the linked-license inventory.

All bundled Rust crates share one Cargo workspace at `Plugins/Cargo.toml` with
a single committed `Plugins/Cargo.lock` and root `Plugins/clippy.toml`. The
workspace owns the shared dependency pins (`[workspace.dependencies]`) and the
two build profiles: `plugin-dev` (`opt-level = 2`, `lto = "thin"`,
`panic = "abort"`, line-table debuginfo) for fast local development, and
`release` (`opt-level = "z"`, `lto = true`, `codegen-units = 1`,
`strip = true`, `panic = "abort"`) for compact universal shipped workers.

The plugin gate's `lint` lane checks crate agreement across the workspace (no
per-crate profile overrides or divergent dependency requirements), runs
`cargo fmt --all --check` and runs `cargo clippy --workspace --all-targets
--all-features --locked -- -D warnings`.

Change a shared Rust dependency requirement across the workspace at once:

```bash
mise run update:plugin-dependency -- tokio 1.55.0
```

It rewrites the requirement in the workspace and member manifests that declare
the dependency, updates `Plugins/Cargo.lock`, prints each manifest and lock
change, restores every file when Cargo rejects the requirement, and commits
nothing: run `mise run test:plugins` on the result. Standalone third-party
crates scaffolded by `mise run new:plugin` remain self-contained with their own
`[workspace]` table and matching `plugin-dev` / `release` profiles.

The inspector currently uses TypeScript 6.0.3. TypeScript 7 uses a native
compiler and does not expose the JavaScript API required by svelte-check
4.7.8; its experimental support still needs a second TypeScript 6 install.
Keep the single supported compiler until [svelte-check supports it directly](https://github.com/sveltejs/language-tools/issues/3063).

## Verification

Run the required checks, then install the real app before manual UI verification:

```bash
mise run check                     # fmt, lint, guardrails, plugin gate, Swift suite
mise run test:status-format        # status-language changes: the pinned tmux oracle
mise run bench:plugins             # startup, ping, RSS, threads
mise run install:dev
```

The Swift suite's status drawing tests compare against the pinned tmux in
`build/tmux-oracle` and skip without it; `mise run build:tmux-oracle` builds it.

`FlashCore`, `FlashProviders` and `FlashTerminal` compile under complete
data-race checking (`checkedConcurrency` in `Package.swift`), so a race the
compiler can see fails their build. `flash` compiles under targeted checking:
the compiler checks the code that names a `@Sendable` closure, an actor or
`async`, and nothing else. `mise run check:concurrency` builds `flash` under
`-strict-concurrency=complete` in `build/concurrency` and compares the number
of diagnostics with `Scripts/concurrency-baseline.txt`, which lists them per
file.

The count only falls: more diagnostics fail the task, and fewer fail it until
`mise run check:concurrency -- --write` records the gain. It is not part of
`check`, because it compiles everything from clean, and its CI job reports
without blocking. The count belongs to one compiler version; record a new
baseline with the toolchain bump that changes it.

`swift test` runs on the same desktop as the installed resident, and many
tests drive real Flash windows that production code orders front. Drawn there,
they covered the focused app: the resident then found its window with no
visible region and showed no hints.

`Tests/FlashTests/TestWindowHygiene.swift`, registered for every run by the
`FlashTestsBootstrap` image constructor, makes every window the suite orders
in fully transparent — WindowServer neither draws nor hit-tests it, and Flash
ignores it as an occluder and as the window under the pointer — and fails any
test that leaves a suite window with alpha above zero over a display. Keep
test windows behind it; do not restore their alpha.

Browser, native AppKit, and Electron integration suites are available separately:

```bash
mise run test:integration:browser
mise run test:integration:native
mise run test:integration:electron
```

`mise run test:integration` runs all three in turn.

For tmux hyperlink changes, build the pinned terminal oracle with
`mise run build:tmux-oracle`, then run
`mise run test:integration:native -- --terminal-links`. This also opens an
isolated Alacritty window and tmux server, verifies a hidden OSC 8 URL after
wide text, and checks both URL copying and a real hint click. Its private link
handler records the destination without opening a browser; the fixture restores
the clipboard and removes its own processes. Alacritty must already be installed.

Electron setup installs both the pinned npm package and its binary. The native
oracle drives the resident through the installed `flash` CLI, over the socket;
it needs no Automation permission. Its direct clicks wait for fixture
activation, clear inherited keyboard modifiers, and set an explicit click
count. The activation gate checks the system's focused AX element PID.

Polling
[`NSRunningApplication.isActive`](https://developer.apple.com/documentation/appkit/nsrunningapplication)
from a blocking sleep loop can keep returning a cached value until the main
run loop turns. Before probing the status item, the oracle clicks the known
search field outside the context menu and waits for the fixture's menu-close
callback. This cleanup is independent of the user's Escape mapping, and the
status probe starts after native menu tracking ends.

Menu-bar reveal reaches the exact display edge (Quartz y=0 on the primary),
then follows the warp with a real mouse-moved event before waiting for an
onscreen AX frame. A warp alone does not trigger native tracking. Reveal
failures compare retained and freshly acquired AX frames and report the chosen
display and final pointer.

The same fixtures time the installed resident's hint activations (see
[performance](performance.md)):

```bash
mise run bench:hints -- --class=all --runs=30
mise run test:hints-summary   # parser unit tests
```

`flash resident doctor` checks an installed resident's permissions, key capture, config,
hotkeys and plugins; `flash config check --file=<path>` validates a config file
without it.

`swift build` alone does not update the resident app in `/Applications`. CI
publishes releases; [release.md](release.md) explains versioning, signing and
notarization. The documentation is `docs/`, ordered by `docs/nav.json`: the
browser help serves it from the app bundle at `/docs/<page>`, and
`mise run build:site` builds the published copy into `build/site` (serve that
directory under `/flash/` to preview it).

The build fails on a broken link or anchor and on a page missing from the
navigation; [browser help
internals](help-internals.md#building-the-documentation) covers both copies.
See [AGENTS.md](https://github.com/aymericbeaumet/flash/blob/main/AGENTS.md)
for the architecture, source contracts, and repository guardrails.

`mise run test:inspector` also builds the site, and may run beside
`mise run build:site`: every site build works in its own directory under
`Inspector/dist-site/` and removes it when it ends.

`DocsExampleConfigTests` loads every TOML snippet of `README.md`, the install,
getting-started, tiling and calendar guides and the alternatives pages over
`config.default.toml` and fails on a diagnostic. Modes are opt-in, so the same
test requires a page whose snippets bind NORMAL, layer, TEXT, VISUAL or HOLD
keys to turn them on first: the first such snippet, or an earlier one on the
page, carries `[mode.all.mappings]` entries running `mode normal`
(`"cmd+ctrl+["`) and `mode insert` (`"cmd+ctrl+i"`), so a copied snippet gives
working keys.

A reference page that would only repeat the shortcut writes
`<!-- modes: assumed on -->` on its own line right before that snippet
instead; the help and the site render an HTML comment as nothing.

CI also runs `mise run test:ghostty`: a real cold bootstrap inside
a temporary repository tagged `1.1.0`. Ghostty's archive sits inside Flash's
repository, so the bootstrap passes an explicit upstream version with its
pinned revision rather than detecting Flash's Git tags. Both the framework
and architecture cache stamps include that version. Keep the version beside
the revision and checksum current when updating the Ghostty pin.
