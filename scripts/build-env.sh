#!/bin/bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
CACHE="$ROOT/.cache"
CARGO_MANIFEST="$ROOT/engine/Cargo.toml"
export CARGO_HOME="$ROOT/engine/.cargo-home"
export CARGO_TARGET_DIR="$ROOT/engine/target"
export MACOSX_DEPLOYMENT_TARGET=14.0
export CLANG_MODULE_CACHE_PATH="$CACHE/swift-modules"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
  printf '%s\n' 'This build targets Apple silicon macOS. Run it on an Apple silicon Mac.' >&2
  exit 1
fi

mkdir -p "$CACHE/tmp" "$CLANG_MODULE_CACHE_PATH" "$ROOT/engine/.tmp"
export TMPDIR="$CACHE/tmp"
SWIFT_ARGS=(--package-path "$ROOT" --scratch-path "$ROOT/.build" --manifest-cache none --disable-dependency-cache)
# SwiftPM's nested sandbox cannot start under some already-sandboxed dev hosts.
# The caller's outer sandbox still applies; only opt out for this trusted local manifest.
if [[ "${QUILLFRAME_NESTED_SANDBOX:-1}" == 0 ]]; then
  SWIFT_ARGS+=(--disable-sandbox)
fi

build_engine() {
  TMPDIR="$ROOT/engine/.tmp" cargo build --manifest-path "$CARGO_MANIFEST" --release --locked
}

build_icon() {
  local iconset="$1" destination="$2"
  swift -module-cache-path "$CLANG_MODULE_CACHE_PATH" "$ROOT/packaging/make-icon.swift" "$iconset"
  /usr/bin/iconutil -c icns "$iconset" -o "$destination"
}

build_notices() {
  local metadata="$1" destination="$2"
  TMPDIR="$ROOT/engine/.tmp" cargo metadata --manifest-path "$CARGO_MANIFEST" --format-version 1 --locked \
    --offline --filter-platform aarch64-apple-darwin > "$metadata"
  python3 "$ROOT/packaging/notices.py" "$metadata" "$ROOT/packaging/font-licenses" "$destination"
}

ENGINE="$CARGO_TARGET_DIR/release/libquillframe_typst.dylib"
