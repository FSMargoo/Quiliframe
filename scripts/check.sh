#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/build-env.sh"

# Test with Swift Testing only, so a full Xcode / XCTest install isn't required.
SWIFT_TEST_ARGS=(--disable-xctest --enable-swift-testing)
CLT_TEST_PLUGINS="$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
if [[ -d "$CLT_TEST_PLUGINS" ]]; then
  SWIFT_TEST_ARGS+=(-Xswiftc -plugin-path -Xswiftc "$CLT_TEST_PLUGINS")
fi
CARGO_TEST_ARGS=(--release --locked)
case "${1:-}" in
  --offline) CARGO_TEST_ARGS+=(--offline) ;;
  "") ;;
  *) printf 'Usage: bash scripts/check.sh [--offline]\n' >&2; exit 2 ;;
esac
swift test "${SWIFT_ARGS[@]}" "${SWIFT_TEST_ARGS[@]}"
TMPDIR="$ROOT/engine/.tmp" cargo test --manifest-path "$CARGO_MANIFEST" "${CARGO_TEST_ARGS[@]}"
