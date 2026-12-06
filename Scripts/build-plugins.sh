#!/usr/bin/env bash
set -euo pipefail

# Build the unified Plugins/ Cargo workspace into standalone self-contained
# Rust executables:
#   - Plugins/<id>/flash-plugin-<id>        (dev profile)
#   - build/plugin-release/<id>/<binary>    (universal release profile)
# plus the dev-only wire probe fixture (`Plugins/sdk/probe/flash-plugin-probe`).
#
# Usage: build-plugins.sh [dev|release] [plugin-id…]
#   dev       — native-arch `plugin-dev` build, signed with the stable dev
#               identity so TCC grants persist across rebuilds.
#   release   — optimized universal Mach-O binaries (x86_64 + arm64) via lipo.

MODE="${1:-release}"
if [[ $# -gt 0 ]]; then shift; fi
ONLY=("$@")

source "$(cd "$(dirname "$0")" && pwd)/_common.sh"
cd "$PROJECT_DIR"

TARGET_DIR="$PROJECT_DIR/build/plugin-target"
RELEASE_DIR="$PROJECT_DIR/build/plugin-release"
export CARGO_TARGET_DIR="$TARGET_DIR"
export MACOSX_DEPLOYMENT_TARGET="$MACOS_MINIMUM"
mkdir -p "$TARGET_DIR"

if [[ ! -f "$PROJECT_DIR/Plugins/Cargo.toml" ]]; then
  echo "missing workspace manifest: Plugins/Cargo.toml" >&2
  exit 1
fi

manifest_string_field() {
  local manifest="$1" key="$2"
  awk -v k="$key" '
    $0 ~ "\"" k "\"[[:space:]]*:[[:space:]]*\"" {
      line = $0
      sub("^.*\"" k "\"[[:space:]]*:[[:space:]]*\"", "", line)
      sub("\".*$", "", line)
      print line
      exit
    }
  ' "$manifest"
}

crate_package_name() {
  local cargo="$1" fallback="$2" name
  name="$(awk '
    /^\[package\]/ { in_pkg = 1; next }
    /^\[/ { in_pkg = 0 }
    in_pkg && $0 ~ /^[[:space:]]*name[[:space:]]*=/ {
      line = $0
      sub(/^[^"]*"/, "", line)
      sub(/".*$/, "", line)
      if (line != "") { print line; exit }
    }
  ' "$cargo" 2>/dev/null)"
  printf '%s\n' "${name:-$fallback}"
}

plugin_ids=()
plugin_bins=()
plugin_pkgs=()

for manifest in Plugins/*/manifest.json; do
  [[ -e "$manifest" ]] || continue
  dir="$(dirname "$manifest")"
  id="$(basename "$dir")"

  for retired in worker dylib exec install; do
    if grep -Eq "\"$retired\"[[:space:]]*:" "$manifest"; then
      echo "plugin $id declares obsolete \"$retired\" field in $manifest — migrate to \"binary\"" >&2
      exit 1
    fi
  done

  if ((${#ONLY[@]})); then
    keep=0
    for want in "${ONLY[@]}"; do
      if [[ "$want" == "$id" ]]; then
        keep=1
      fi
    done
    ((keep)) || continue
  fi

  bin_name="$(manifest_string_field "$manifest" "binary")"
  if [[ -n "$bin_name" ]]; then
    if [[ ! -f "$dir/Cargo.toml" ]]; then
      echo "plugin $id declares binary ($bin_name) but has no Cargo.toml — nothing builds its binary" >&2
      exit 1
    fi
    plugin_ids+=("$id")
    plugin_bins+=("$bin_name")
    plugin_pkgs+=("$(crate_package_name "$dir/Cargo.toml" "flash-plugin-$id")")
  fi
done

if ((${#ONLY[@]})); then
  for want in "${ONLY[@]}"; do
    if [[ ! -f "Plugins/$want/manifest.json" ]]; then
      echo "unknown plugin id: $want" >&2
      exit 1
    fi
  done
fi

cargo_pkg_args=()
for pkg in ${plugin_pkgs[@]+"${plugin_pkgs[@]}"}; do
  cargo_pkg_args+=(-p "$pkg")
done

build_probe_bin=0
if [[ "$MODE" != "release" && ${#ONLY[@]} -eq 0 ]]; then
  if [[ -f "Plugins/sdk/probe/Cargo.toml" ]]; then
    build_probe_bin=1
    cargo_pkg_args+=(-p "flash-plugin-probe")
  fi
fi

if ((${#cargo_pkg_args[@]} == 0)); then
  echo "no standalone plugin targets selected to build" >&2
  exit 1
fi

echo "==> Building workspace packages (${cargo_pkg_args[*]}) ($MODE)"

if [[ "$MODE" == "release" ]]; then
  cargo build --manifest-path "Plugins/Cargo.toml" --release --locked \
    --target x86_64-apple-darwin \
    --target aarch64-apple-darwin \
    "${cargo_pkg_args[@]}"
else
  cargo build --manifest-path "Plugins/Cargo.toml" --profile plugin-dev --locked \
    "${cargo_pkg_args[@]}"
fi

# Stage every Mach-O outside Plugins/, sign staged copies, then swap atomically.
stage_dir="$(mktemp -d "$TARGET_DIR/plugin-stage.XXXXXX")"
trap 'rm -rf "$stage_dir"' EXIT
staged_paths=()
destinations=()
stage_seq=0

stage_artifact() {
  local artifact="$1" dest="$2"
  stage_seq=$((stage_seq + 1))
  local staged="$stage_dir/${stage_seq}-${artifact}"
  if [[ "$MODE" == "release" ]]; then
    lipo -create \
      "$TARGET_DIR/x86_64-apple-darwin/release/$artifact" \
      "$TARGET_DIR/aarch64-apple-darwin/release/$artifact" \
      -output "$staged"
  else
    cp "$TARGET_DIR/plugin-dev/$artifact" "$staged"
  fi
  chmod 755 "$staged"
  staged_paths+=("$staged")
  destinations+=("$dest")
}

if [[ "$MODE" == "release" ]]; then
  rm -rf "$RELEASE_DIR"
  mkdir -p "$RELEASE_DIR"
else
  # Remove retired runner and dylib artifacts from dev trees if present.
  rm -f "$PROJECT_DIR/Plugins/flash-plugins" \
    "$PROJECT_DIR/Plugins/flash-plugins-host" \
    "$PROJECT_DIR/Plugins/flash-plugin-runner"
  rm -f "$PROJECT_DIR"/Plugins/*/*.dylib "$PROJECT_DIR"/Plugins/sdk/probe/*.dylib
fi

for ((i = 0; i < ${#plugin_ids[@]}; i++)); do
  id="${plugin_ids[$i]}"
  bin_name="${plugin_bins[$i]}"
  if [[ "$MODE" == "release" ]]; then
    mkdir -p "$RELEASE_DIR/$id"
    stage_artifact "$bin_name" "$RELEASE_DIR/$id/$bin_name"
  else
    stage_artifact "$bin_name" "$PROJECT_DIR/Plugins/$id/$bin_name"
  fi
done

if ((build_probe_bin)); then
  stage_artifact "flash-plugin-probe" "$PROJECT_DIR/Plugins/sdk/probe/flash-plugin-probe"
fi

if [[ "$MODE" != "release" && -z "${DEV_PLUGIN_SIGN_IDENTITY:-}" ]] && has_signing_identity; then
  DEV_PLUGIN_SIGN_IDENTITY="$DEV_SIGN_IDENTITY"
fi
if [[ "$MODE" != "release" && -n "${DEV_PLUGIN_SIGN_IDENTITY:-}" ]] &&
  ((${#staged_paths[@]} > 0)); then
  if [[ "${FLASH_HARDENED_RUNTIME:-0}" == "1" ]]; then
    entitlements="$PROJECT_DIR/Resources/Flash.entitlements"
    for staged in "${staged_paths[@]}"; do
      codesign --force --sign "$DEV_PLUGIN_SIGN_IDENTITY" \
        --options runtime --timestamp --entitlements "$entitlements" \
        "$staged" >/dev/null
    done
  else
    codesign --force \
      --sign "$DEV_PLUGIN_SIGN_IDENTITY" \
      ${staged_paths[@]+"${staged_paths[@]}"} >/dev/null
  fi
fi

signature_fingerprint() {
  local details
  details="$(codesign -d --verbose=4 -r- "$1" 2>&1)" || return 1
  [[ "$details" == *"CandidateCDHashFull sha256="* ]] || return 1
  printf '%s\n' "$details" | awk \
    '/^(CandidateCDHashFull sha256=|Authority=|TeamIdentifier=|designated =>)/'
}

same_dev_artifact() {
  local staged_signature installed_signature
  [[ -f "$2" ]] || return 1
  cmp -s "$1" "$2" && return 0
  staged_signature="$(signature_fingerprint "$1")" || return 1
  installed_signature="$(signature_fingerprint "$2")" || return 1
  [[ "$staged_signature" == "$installed_signature" ]] || return 1
  codesign --verify --strict "$2" >/dev/null 2>&1
}

for ((i = 0; i < ${#staged_paths[@]}; i++)); do
  staged="${staged_paths[$i]}"
  destination="${destinations[$i]}"
  if [[ "$MODE" != "release" ]] && same_dev_artifact "$staged" "$destination"; then
    continue
  fi
  mv -f "$staged" "$destination"
done

# Post-condition: every built standalone plugin binary exists and is executable.
missing=0
for ((i = 0; i < ${#plugin_ids[@]}; i++)); do
  id="${plugin_ids[$i]}"
  bin_name="${plugin_bins[$i]}"
  published="$PROJECT_DIR/Plugins/$id/$bin_name"
  [[ "$MODE" != "release" ]] || published="$RELEASE_DIR/$id/$bin_name"
  if [[ ! -x "$published" ]]; then
    echo "plugin $id declares binary but $published is missing after the build" >&2
    missing=1
  fi
done
((missing == 0)) || exit 1
exit 0
