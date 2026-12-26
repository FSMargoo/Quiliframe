#!/bin/bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/build-env.sh"

case "${1:-}" in
  --templates) TEMPLATES=1 ;;
  "") TEMPLATES=0 ;;
  *) printf 'Usage: bash scripts/make-ui-validation.sh [--templates]\n' >&2; exit 2 ;;
esac

if [[ ! -f "$ENGINE" ]]; then printf 'Build the embedded Typst library first.\n' >&2; exit 1; fi
swift build "${SWIFT_ARGS[@]}" --configuration release --product Quillframe
BIN="$(swift build "${SWIFT_ARGS[@]}" --configuration release --show-bin-path)"
BASE="$(mktemp -d "$CACHE/ui-validation-XXXXXX")"
PROJECT="$BASE/Studio Sample"
APP="$BASE/Quillframe Validation.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
/usr/bin/install -m 0755 "$BIN/Quillframe" "$APP/Contents/MacOS/Quillframe"
/usr/bin/install -m 0755 "$ENGINE" "$APP/Contents/Frameworks/libquillframe_typst.dylib"
/usr/bin/install -m 0644 "$ROOT/packaging/Info.plist" "$APP/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleIdentifier -string "app.quillframe.validation.$(basename "$BASE")" "$APP/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleDisplayName -string 'Quillframe Validation' "$APP/Contents/Info.plist"
if [[ "$TEMPLATES" == 0 ]]; then
  mkdir "$PROJECT"
  /usr/bin/plutil -insert QuillframeFixturePath -string "$PROJECT" "$APP/Contents/Info.plist"
fi
/usr/bin/plutil -remove CFBundleDocumentTypes "$APP/Contents/Info.plist"
/usr/bin/plutil -remove UTExportedTypeDeclarations "$APP/Contents/Info.plist"

build_icon "$BASE/Quillframe.iconset" "$APP/Contents/Resources/Quillframe.icns"

if [[ "$TEMPLATES" == 1 ]]; then
  printf '%s\n' '= 个人模板测试' '' '这是一份可以重复新建的自定义模板。' > "$BASE/导入示例.typ"
else
  # Disposable sources exercise multi-file tabs, PDF backdrop color, and source sync.
  python3 - "$PROJECT" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
(root / 'main.typ').write_text('''// Quillframe · validation notebook
#import "palette.typ": *
#set document(title: "Advanced Mathematics")
#set page(width: 184mm, height: 230mm, margin: (x: 19mm, y: 17mm))
#set text(font: "Libertinus Serif", size: 12pt)

#page(margin: 0pt, fill: rgb("#26232f"))[
  #block(width: 100%, height: 35mm, fill: cover)
  #v(16mm)
  #align(center)[
    #text(size: 17pt, fill: teal)[$integral_0^1 x^2 dif x$]
    #v(11mm)
    #text(size: 30pt, fill: rose)[Advanced Mathematics]
    #v(6mm)
    #text(size: 11pt, fill: teal)[Definitions · Examples · Practice]
  ]
]
= Introduction
Begin with the problem you want to solve and why it matters.

= Approximation
The quantity $lim_(n -> infinity) a_n$ is determined by the tail of the sequence.
''', encoding='utf-8')
(root / 'palette.typ').write_text('''// Figure colors for the mathematics notebook.
#let rose = rgb("#f270b2")
#let teal = rgb("#81e0d6")
#let cover = gradient.linear(rgb("#6841b5"), rose, angle: 0deg)
''', encoding='utf-8')
PY
fi
build_notices "$BASE/engine-metadata.json" "$APP/Contents/Resources/Third-Party Notices.txt"
/usr/bin/codesign --force --sign - "$APP/Contents/Frameworks/libquillframe_typst.dylib"
/usr/bin/codesign --force --sign - "$APP"
/usr/bin/codesign --verify --deep --strict "$APP"
printf 'Validation bundle: %s\n' "$APP"
