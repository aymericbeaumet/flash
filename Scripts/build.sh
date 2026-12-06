#!/usr/bin/env bash
set -euo pipefail

# Build Flash.app into build/Flash.app without installing it.
#
# Usage: build.sh [--dev|--release]   (default: --release)
#   --release  optimized universal build (x86_64 + arm64) for both the app
#              and the bundled plugins, then zipped + checksummed. Always
#              cleans first so every artifact is rebuilt from scratch.
#   --dev      incremental build for the current arch only — debug Swift
#              build, standalone official plugin binaries under the
#              `plugin-dev` cargo profile (opt-level=2, lto=thin,
#              line-tables-only), no clean, no universal lipo. Plugins are
#              symlinked from the live tree and the bundle is signed with the
#              dev identity.
#
# The three independent toolchains — Rust plugins, the Swift app, and the
# Svelte inspector — build in parallel to use every core. In dev all three are
# independent (the inspector is staged into the bundle after assembly). In
# release the inspector must finish before the Swift build (which bundles the
# optimized inspector resource), so the plugins build overlaps that chain.

source "$(cd "$(dirname "$0")" && pwd)/_common.sh"
parse_mode "$@"

SCRIPTS="$PROJECT_DIR/Scripts"
"$SCRIPTS/build-ghostty.sh" "--$MODE"

if [[ "$MODE" == "release" ]]; then
  # Release is always a from-scratch build: drop the swift release products
  # and the cargo target dir so nothing stale survives into a shipped bundle.
  echo "==> Cleaning (release: full rebuild)"
  swift package clean
  rm -rf "$PROJECT_DIR/build/plugin-target" "$PROJECT_DIR/build/plugin-release"

  # Plugins are independent of the inspector→swift chain, so build them
  # alongside it.
  echo "==> Building Rust plugins (release) [parallel]"
  "$SCRIPTS/build-plugins.sh" release &
  plugins_pid=$!

  # The universal swift build bundles the optimized inspector, so stage it
  # into the committed resource first.
  echo "==> Building inspector (release, optimized)"
  "$SCRIPTS/build-inspector.sh" --release

  # SwiftPM's multi-arch plan omits the Ghostty library path when linking
  # CFlashTerminal. Build each architecture separately, then combine the app.
  for architecture in arm64 x86_64; do
    echo "==> Building flash (release, $architecture)"
    swift build --force-resolved-versions -c release --arch "$architecture" --product flash
  done
  arm_bin="$(swift build --force-resolved-versions -c release --arch arm64 --show-bin-path)"
  x86_bin="$(swift build --force-resolved-versions -c release --arch x86_64 --show-bin-path)"
  BIN_PATH="$PROJECT_DIR/build/flash-universal"
  rm -rf "$BIN_PATH"
  mkdir -p "$BIN_PATH"
  lipo -create "$arm_bin/flash" "$x86_bin/flash" -output "$BIN_PATH/flash"
  lipo "$BIN_PATH/flash" -verify_arch arm64 x86_64
  cp -R "$arm_bin/Flash_flash.bundle" "$BIN_PATH/Flash_flash.bundle"
  SIGN_IDENTITY="${FLASH_SIGN_IDENTITY:--}"

  wait "$plugins_pid" || {
    echo "==> Rust plugins build FAILED" >&2
    exit 1
  }
else
  # Dev: plugins, the swift app, and the inspector are fully independent — build
  # all three at once. Materialise the dev signing identity first so
  # build-plugins.sh can codesign each binary with the stable cert (ad-hoc-signed
  # cargo output gets a fresh TCC prompt every time, killing Reminders/Notes/etc.
  # grants).
  ensure_signing_identity
  echo "==> Building plugins + flash + inspector in parallel (dev)"
  DEV_PLUGIN_SIGN_IDENTITY="$DEV_SIGN_IDENTITY" "$SCRIPTS/build-plugins.sh" dev &
  plugins_pid=$!
  swift build --force-resolved-versions --product flash &
  flash_pid=$!
  "$SCRIPTS/build-inspector.sh" --dev &
  inspector_pid=$!

  fail=0
  wait "$plugins_pid" || {
    echo "==> Rust plugins build FAILED" >&2
    fail=1
  }
  wait "$flash_pid" || {
    echo "==> flash build FAILED" >&2
    fail=1
  }
  wait "$inspector_pid" || {
    echo "==> inspector build FAILED" >&2
    fail=1
  }
  [[ "$fail" -eq 0 ]] || exit 1

  # `--show-bin-path` is a cheap metadata query against the build we just
  # finished (no recompile), and runs after the background build exited so the
  # two swift invocations never overlap.
  BIN_PATH="$(swift build --force-resolved-versions --show-bin-path)"
  SIGN_IDENTITY="$DEV_SIGN_IDENTITY"
fi

if [[ "$MODE" == "release" ]]; then
  python3 "$SCRIPTS/build-third-party-notices.py"
fi
assemble_app "$MODE" "$BIN_PATH" "$SIGN_IDENTITY"

if [[ "$MODE" == "dev" ]]; then
  # The inspector was built in parallel above; just drop its output into the
  # assembled bundle (leaving the committed resource pristine so a `--dev`
  # install never dirties the working tree) and re-sign.
  echo "==> Staging dev inspector into the app bundle"
  inspector_html="$STAGING_PATH/Contents/Resources/Flash_flash.bundle/inspector.html"
  if [[ -f "$inspector_html" ]]; then
    cp "$PROJECT_DIR/Inspector/dist/index.html" "$inspector_html"
    # The resource changed after assemble_app signed the bundle, so re-sign.
    sign_app "$STAGING_PATH" "$SIGN_IDENTITY"
  else
    echo "WARNING: $inspector_html missing; inspector not refreshed" >&2
  fi
fi

if [[ "$MODE" == "release" ]]; then
  MARKETING_VERSION="${FLASH_MARKETING_VERSION:-}"
  BUNDLE_VERSION="${FLASH_BUNDLE_VERSION:-}"
  if [[ -n "$MARKETING_VERSION" ]]; then
    /usr/libexec/PlistBuddy \
      -c "Set :CFBundleShortVersionString $MARKETING_VERSION" \
      "$STAGING_PATH/Contents/Info.plist"
  fi
  if [[ -n "$BUNDLE_VERSION" ]]; then
    /usr/libexec/PlistBuddy \
      -c "Set :CFBundleVersion $BUNDLE_VERSION" \
      "$STAGING_PATH/Contents/Info.plist"
  fi
  # Re-sign after editing the plist so the signature stays valid.
  sign_app "$STAGING_PATH" "$SIGN_IDENTITY"

  bundle_checks=()
  if [[ "${FLASH_HARDENED_RUNTIME:-0}" == "1" ]]; then
    bundle_checks+=(--require-hardened-runtime)
  fi
  python3 "$SCRIPTS/check-app-bundle.py" "$STAGING_PATH" ${bundle_checks[@]+"${bundle_checks[@]}"}

  ZIP_PATH="${FLASH_ZIP_PATH:-$PROJECT_DIR/build/$APP_NAME.zip}"
  package_zip() {
    rm -f "$ZIP_PATH" "$ZIP_PATH.sha256"
    echo "==> Creating $ZIP_PATH"
    (
      cd "$(dirname "$STAGING_PATH")"
      ditto -c -k --keepParent "$APP_NAME.app" "$ZIP_PATH"
    )
    shasum -a 256 "$ZIP_PATH" | awk '{print $1}' >"$ZIP_PATH.sha256"
  }
  package_zip

  # FLASH_NOTARIZE=1 submits the zip to Apple's notary service, staples the
  # ticket to the bundle and zips again, so the shipped archive carries the
  # ticket (docs/release.md). It needs a Developer ID signature with the
  # hardened runtime and an App Store Connect API key.
  if [[ "${FLASH_NOTARIZE:-0}" == "1" ]]; then
    if [[ "$SIGN_IDENTITY" == "-" || "${FLASH_HARDENED_RUNTIME:-0}" != "1" ]]; then
      echo "FLASH_NOTARIZE=1 requires FLASH_SIGN_IDENTITY (a Developer ID Application certificate) and FLASH_HARDENED_RUNTIME=1" >&2
      exit 1
    fi
    : "${FLASH_NOTARY_KEY_PATH:?FLASH_NOTARY_KEY_PATH (App Store Connect API .p8 key) is required}"
    : "${FLASH_NOTARY_KEY_ID:?FLASH_NOTARY_KEY_ID is required}"
    : "${FLASH_NOTARY_ISSUER_ID:?FLASH_NOTARY_ISSUER_ID is required}"
    echo "==> Notarizing $ZIP_PATH"
    submission="$(xcrun notarytool submit "$ZIP_PATH" \
      --key "$FLASH_NOTARY_KEY_PATH" \
      --key-id "$FLASH_NOTARY_KEY_ID" \
      --issuer "$FLASH_NOTARY_ISSUER_ID" \
      --wait --timeout 30m --output-format json)"
    submission_id="$(printf '%s' "$submission" | sed -n 's/.*"id" *: *"\([^"]*\)".*/\1/p' | head -1)"
    if ! printf '%s' "$submission" | grep -q '"status" *: *"Accepted"'; then
      echo "==> Notarization was not accepted:" >&2
      printf '%s\n' "$submission" >&2
      if [[ -n "$submission_id" ]]; then
        xcrun notarytool log "$submission_id" \
          --key "$FLASH_NOTARY_KEY_PATH" \
          --key-id "$FLASH_NOTARY_KEY_ID" \
          --issuer "$FLASH_NOTARY_ISSUER_ID" >&2 || true
      fi
      exit 1
    fi
    echo "==> Stapling the notarization ticket"
    xcrun stapler staple "$STAGING_PATH"
    package_zip
  fi
  echo "zip=$ZIP_PATH"
  echo "sha256=$(cat "$ZIP_PATH.sha256")"
fi

echo "Built: $STAGING_PATH"
