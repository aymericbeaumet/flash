#!/usr/bin/env bash
set -euo pipefail

# Scaffold a new bundled standalone Rust plugin under Plugins/<id>/: manifest
# declaring `"binary": "flash-plugin-<id>"`, Cargo.toml inheriting workspace
# `[lints]` (`unsafe_code = "forbid"`) and wired to `Plugins/sdk/flash-plugin`,
# `src/lib.rs`, and `src/main.rs` exporting `#[flash_plugin::main]`. Adds `<id>`
# to `Plugins/Cargo.toml` `workspace.members` when present.
#
# Usage: new-plugin.sh <id> "<Display Name>" "<one-line description>"
#   <id>  lowercase [a-z0-9._-], also the crate/binary name suffix.

if [[ $# -lt 3 ]]; then
  echo "usage: $0 <id> \"<Display Name>\" \"<description>\"" >&2
  exit 2
fi

ID="$1"
NAME="$2"
DESCRIPTION="$3"

if [[ ! "$ID" =~ ^[a-z0-9._-]+$ ]]; then
  echo "error: id must match [a-z0-9._-]+ (got: $ID)" >&2
  exit 2
fi

LIB_SUFFIX="${ID//-/_}"
LIB_SUFFIX="${LIB_SUFFIX//./_}"
BINARY_NAME="flash-plugin-$ID"

# Tests may point the scaffold at a temporary repo-shaped root. Normal use
# keeps deriving the real checkout from this script's location.
PROJECT_DIR="${FLASH_PLUGIN_PROJECT_DIR:-$(cd "$(dirname "$0")/.." && pwd)}"
DIR="$PROJECT_DIR/Plugins/$ID"

if [[ -e "$DIR" ]]; then
  echo "error: $DIR already exists" >&2
  exit 1
fi

mkdir -p "$DIR/src"

cat >"$DIR/manifest.json" <<JSON
{
  "id": "$ID",
  "name": "$NAME",
  "version": "0.1.0",
  "description": "$DESCRIPTION",
  "binary": "$BINARY_NAME",
  "commands": [
    {
      "command": "$ID",
      "subcommand": "ping",
      "description": "Smoke-test the $NAME plugin"
    }
  ]
}
JSON

cat >"$DIR/Cargo.toml" <<TOML
[package]
name = "$BINARY_NAME"
version.workspace = true
edition.workspace = true
license.workspace = true

[lints]
workspace = true

[lib]
name = "flash_plugin_${LIB_SUFFIX}"

[[bin]]
name = "$BINARY_NAME"
path = "src/main.rs"

[dependencies]
flash_plugin = { path = "../sdk/flash-plugin" }
TOML

cat >"$DIR/src/lib.rs" <<RUST
use flash_plugin::{CallCtx, PerformOutcome, PerformParams, Plugin};

#[derive(Default)]
pub struct PluginImpl;

impl Plugin for PluginImpl {
    fn id(&self) -> &'static str {
        "$ID"
    }

    async fn perform(&self, _call: CallCtx, params: PerformParams) -> PerformOutcome {
        match params {
            PerformParams::Command { subcommand, .. } => match subcommand.as_str() {
                "ping" => PerformOutcome::ok().message("pong"),
                other => PerformOutcome::fail(format!("unknown subcommand: {other}")),
            },
            _ => PerformOutcome::unhandled(),
        }
    }
}
RUST

cat >"$DIR/src/main.rs" <<RUST
#[flash_plugin::main]
fn plugin() -> flash_plugin_${LIB_SUFFIX}::PluginImpl {
    flash_plugin_${LIB_SUFFIX}::PluginImpl
}
RUST

WS_CARGO="$PROJECT_DIR/Plugins/Cargo.toml"
if [[ -f "$WS_CARGO" ]] && ! grep -Fq "\"$ID\"" "$WS_CARGO"; then
  python3 - "$WS_CARGO" "$ID" <<'PY'
import pathlib, re, sys
path, plugin_id = pathlib.Path(sys.argv[1]), sys.argv[2]
text = path.read_text()
updated, count = re.subn(
    r"(members\s*=\s*\[[^\]]*?)(\n\])",
    rf'\1\n  "{plugin_id}",\2',
    text,
    count=1,
)
if count != 1:
    sys.exit(f"could not insert {plugin_id!r} into {path} workspace.members")
path.write_text(updated)
PY
fi

echo "Created standalone plugin crate Plugins/$ID ($BINARY_NAME)"
echo
echo "Iterate with:"
echo "  mise run build:plugins -- $ID   # build + stage this standalone plugin binary"
echo "  tail -f ~/Library/Logs/Flash/flash.log   # watcher restarts it on the swap"
echo "  flash help show                      # or :$ID ping from the command line"
