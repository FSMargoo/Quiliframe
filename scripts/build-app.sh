#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/build-env.sh"

case "${1:-}" in
  --reuse-engine) ;;
  "") build_engine ;;
  *) printf 'Usage: bash scripts/build-app.sh [--reuse-engine]\n' >&2; exit 2 ;;
esac
if [[ ! -f "$ENGINE" ]]; then
  printf 'No compiled Typst library at %s. Run without --reuse-engine.\n' "$ENGINE" >&2
  exit 1
fi

swift build "${SWIFT_ARGS[@]}" --configuration release --product Quillframe
SWIFT_BIN="$(swift build "${SWIFT_ARGS[@]}" --configuration release --show-bin-path)"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$ROOT/packaging/Info.plist")"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  printf 'Invalid bundle version: %s\n' "$VERSION" >&2; exit 1
fi
# Keep extracted releases out of Spotlight's Apps results. ZIPs stay in dist.
BUILDS="$ROOT/dist/Builds.noindex"
if [[ -L "$ROOT/dist" || -L "$BUILDS" ]]; then
  printf 'Refusing to use a symbolic-link build directory.\n' >&2; exit 1
fi
APP_ROOT="$BUILDS/$VERSION"
APP="$APP_ROOT/Quillframe.app"
if [[ -L "$APP_ROOT" || -L "$APP" || ( -e "$APP" && ! -f "$APP/Contents/Resources/Quillframe.build" ) ]]; then
  printf 'Refusing to overwrite an unrecognized bundle at %s.\n' "$APP" >&2
  exit 1
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
printf 'Quillframe app bundle, built from the local source tree.\n' > "$APP/Contents/Resources/Quillframe.build"
/usr/bin/install -m 0755 "$SWIFT_BIN/Quillframe" "$APP/Contents/MacOS/Quillframe"
/usr/bin/install -m 0755 "$ENGINE" "$APP/Contents/Frameworks/libquillframe_typst.dylib"
/usr/bin/install -m 0644 "$ROOT/packaging/Info.plist" "$APP/Contents/Info.plist"
/usr/bin/plutil -lint -- "$APP/Contents/Info.plist"

build_icon "$CACHE/Quillframe.iconset" "$APP/Contents/Resources/Quillframe.icns"
build_notices "$CACHE/engine-metadata.json" "$APP/Contents/Resources/Third-Party Notices.txt"

/usr/bin/codesign --force --sign - "$APP/Contents/Frameworks/libquillframe_typst.dylib"
/usr/bin/codesign --force --sign - "$APP"
/usr/bin/codesign --verify --deep --strict "$APP"

# Running the verification executable can register this build as a launch target.
# Remove just this registration on success or failure, never the installed app.
unregister_build() {
  local register=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  if [[ -x "$register" && -d "$APP" && ! -L "$APP" && "$(cd "$APP" && pwd -P)" == "$APP" ]]; then
    "$register" -u "$APP" || printf 'Could not unregister build: %s\n' "$APP" >&2
  fi
}
trap unregister_build EXIT
"$APP/Contents/MacOS/Quillframe" --verify-engine
"$APP/Contents/MacOS/Quillframe" --verify-workbench
ZIP="$ROOT/dist/Quillframe-$VERSION-macOS-arm64.zip"
if [[ -L "$ZIP" ]]; then printf 'Refusing to write to a symlink: %s\n' "$ZIP" >&2; exit 1; fi
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
printf '\nApp: %s\nArchive: %s\n' "$APP" "$ZIP"
