#!/usr/bin/env bash
set -euo pipefail

# The one-command plugin gate over the unified Plugins/ Cargo workspace
# (`Plugins/sdk/{flash-plugin,flash-plugin-macros,probe}` and all independent
# standalone Rust plugin binaries, 100% zero-unsafe):
#   lint    workspace agreement + zero-unsafe check (Scripts/check-plugin-crates.py),
#           cargo fmt --all --check, and cargo clippy --workspace --all-targets
#   units   plugin publication test (Scripts/test-build-plugins.py),
#           workspace agreement tests (Scripts/test-plugin-crates.py),
#           and workspace `cargo test --workspace --all-features --locked`
#   build   dev build of all standalone plugin binaries and the wire probe fixture
#
# Usage: test-plugins.sh [--lane lint|units|build|all]…

LANES=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --lane)
      case "${2:-}" in
        lint | units | build | all) LANES+=("$2") ;;
        *)
          echo "unknown lane: ${2:-}" >&2
          exit 2
          ;;
      esac
      shift 2
      ;;
    *)
      echo "usage: test-plugins.sh [--lane lint|units|build|all]..." >&2
      exit 2
      ;;
  esac
done
((${#LANES[@]})) || LANES=(all)

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
export CARGO_TARGET_DIR="$PROJECT_DIR/build/plugin-target"

want() {
  local lane
  for lane in "${LANES[@]}"; do
    [[ "$lane" == "$1" || "$lane" == "all" ]] && return 0
  done
  return 1
}

if want lint; then
  echo "==> lint: workspace crate agreement"
  python3 -I Scripts/check-plugin-crates.py
  echo "==> lint: Rust workspace (fmt + clippy)"
  (
    cd Plugins
    cargo fmt --all --check
    cargo clippy --workspace --all-targets --all-features --locked -- -D warnings
  )
fi

if want units; then
  echo "==> units: plugin publication"
  python3 Scripts/test-build-plugins.py
  echo "==> units: workspace crate agreement"
  python3 -I Scripts/test-plugin-crates.py
  echo "==> units: workspace cargo test"
  (
    cd Plugins
    cargo test --workspace --all-features --locked --quiet
  )
fi

if want build; then
  echo "==> build: runner and official dylibs (dev)"
  ./Scripts/build-plugins.sh dev
fi

echo "test-plugins: done"
