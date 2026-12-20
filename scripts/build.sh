#!/usr/bin/env bash
# Builds a signed, arm64-only build/Pacer.app with SwiftPM only (no Xcode project, no xcodebuild).
#
# usage: scripts/build.sh [--debug]
#
# Steps: swift build PacerApp + pacer → assemble the bundle by hand (executables, Info.plist with version/build,
# AppIcon.icns via iconutil, provider logo PDFs, Sparkle.framework from the SwiftPM artifacts) → fix rpaths → strip → thin universal
# binaries to arm64 → re-sign inside-out with the hardened runtime and a secure timestamp → verify → print size.
#
# Environment:
#   PACER_SIGN_IDENTITY  codesign identity (default: "Developer ID Application")
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"

CONFIG=release
for arg in "$@"; do
  case "$arg" in
    --debug) CONFIG=debug ;;
    -h|--help)
      echo "usage: scripts/build.sh [--debug]"
      exit 0
      ;;
    *)
      echo "unknown argument: $arg" >&2
      exit 64
      ;;
  esac
done

IDENTITY="${PACER_SIGN_IDENTITY:-Developer ID Application}"
BUILD_DIR="$ROOT/build"
APP="$BUILD_DIR/Pacer.app"
CONTENTS="$APP/Contents"

die() {
  echo "error: $*" >&2
  exit 1
}

[[ -f Sources/PacerCore/Version.swift ]] || die "Sources/PacerCore/Version.swift is missing"
VERSION="$(sed -n 's/.*version = "\(.*\)".*/\1/p' Sources/PacerCore/Version.swift)"
[[ -n "$VERSION" ]] || die "could not read the version from Sources/PacerCore/Version.swift"
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

SWIFT_FLAGS=(-c "$CONFIG" --arch arm64)

echo "==> swift build PacerApp and pacer ($CONFIG, arm64, version $VERSION, build $BUILD_NUMBER)"
swift build "${SWIFT_FLAGS[@]}" --product PacerApp
swift build "${SWIFT_FLAGS[@]}" --product pacer
BIN_DIR="$(swift build "${SWIFT_FLAGS[@]}" --show-bin-path)"
[[ -x "$BIN_DIR/PacerApp" && -x "$BIN_DIR/pacer" ]] || die "build products not found in $BIN_DIR"

# The CLI must stay dependency-free.
if otool -L "$BIN_DIR/pacer" | grep -q Sparkle; then
  die "the pacer CLI links Sparkle"
fi

SPARKLE_SRC="$(find "$ROOT/.build/artifacts" -type d -path '*/Sparkle.xcframework/macos-*/Sparkle.framework' -prune -print 2>/dev/null | head -1)"
[[ -n "$SPARKLE_SRC" && -d "$SPARKLE_SRC" ]] || die "Sparkle.framework not found under .build/artifacts"

echo "==> assemble build/Pacer.app"
mkdir -p "$BUILD_DIR"
if [[ -e "$APP" ]]; then
  trash "$APP"
fi
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources" "$CONTENTS/Frameworks"
ditto "$BIN_DIR/PacerApp" "$CONTENTS/MacOS/PacerApp"
# The app executable is PacerApp, so the CLI name does not collide on case-insensitive volumes.
ditto "$BIN_DIR/pacer" "$CONTENTS/MacOS/pacer"
ditto "$SPARKLE_SRC" "$CONTENTS/Frameworks/Sparkle.framework"

cp Resources/Info.plist "$CONTENTS/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$CONTENTS/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$CONTENTS/Info.plist"
plutil -lint -s "$CONTENTS/Info.plist"
printf 'APPL????' > "$CONTENTS/PkgInfo"
iconutil -c icns Resources/AppIcon.iconset -o "$CONTENTS/Resources/AppIcon.icns"
mkdir -p "$CONTENTS/Resources/ProviderLogos"
for logo in claude codex gemini opencode-go; do
  [[ -f "Resources/ProviderLogos/$logo.pdf" ]] || die "Resources/ProviderLogos/$logo.pdf is missing (run Resources/ProviderLogos/make-logos.sh)"
  cp "Resources/ProviderLogos/$logo.pdf" "$CONTENTS/Resources/ProviderLogos/"
done

# Keep only /usr/lib/swift (and the Frameworks rpath for the app); drop SwiftPM's @loader_path and toolchain paths.
prune_rpaths() {
  local binary="$1"
  local rpath
  while IFS= read -r rpath; do
    case "$rpath" in
      /usr/lib/swift | @executable_path/../Frameworks) ;;
      *) install_name_tool -delete_rpath "$rpath" "$binary" 2>/dev/null ;;
    esac
  done < <(otool -l "$binary" | awk '/cmd LC_RPATH/ { getline; getline; print $2 }')
}

echo "==> rpaths, strip"
prune_rpaths "$CONTENTS/MacOS/PacerApp"
prune_rpaths "$CONTENTS/MacOS/pacer"
if ! otool -l "$CONTENTS/MacOS/PacerApp" | grep -q "path @executable_path/../Frameworks "; then
  install_name_tool -add_rpath @executable_path/../Frameworks "$CONTENTS/MacOS/PacerApp" 2>/dev/null
fi
if [[ "$CONFIG" == release ]]; then
  strip -x "$CONTENTS/MacOS/PacerApp" "$CONTENTS/MacOS/pacer" 2>/dev/null
fi

echo "==> thin universal binaries to arm64"
while IFS= read -r -d '' file; do
  archs="$(lipo -archs "$file" 2>/dev/null || true)"
  [[ -n "$archs" ]] || continue
  if [[ "$archs" != "arm64" && " $archs " == *" arm64 "* ]]; then
    lipo -thin arm64 "$file" -output "$file.thin"
    chmod "$(stat -f '%Lp' "$file")" "$file.thin"
    mv -f "$file.thin" "$file"
    echo "    thinned ${file#"$APP"/} ($archs → arm64)"
  fi
done < <(find "$APP" -type f -print0)

echo "==> sign (inside-out, hardened runtime, timestamp)"
SIGN=(codesign --force --sign "$IDENTITY" --options runtime --timestamp)
FW="$CONTENTS/Frameworks/Sparkle.framework"
SPARKLE_B="$FW/Versions/B"
# Order documented by Sparkle for Developer ID distribution.
if [[ -d "$SPARKLE_B/XPCServices/Installer.xpc" ]]; then
  "${SIGN[@]}" "$SPARKLE_B/XPCServices/Installer.xpc"
fi
if [[ -d "$SPARKLE_B/XPCServices/Downloader.xpc" ]]; then
  "${SIGN[@]}" --preserve-metadata=entitlements "$SPARKLE_B/XPCServices/Downloader.xpc"
fi
"${SIGN[@]}" "$SPARKLE_B/Autoupdate"
"${SIGN[@]}" "$SPARKLE_B/Updater.app"
"${SIGN[@]}" "$FW"
"${SIGN[@]}" --identifier com.wooyeong.pacer.cli "$CONTENTS/MacOS/pacer"
"${SIGN[@]}" "$APP"

echo "==> verify"
codesign --verify --deep --strict --verbose=2 "$APP"
"$CONTENTS/MacOS/pacer" --version

echo "==> done: $APP"
du -sh "$APP"
