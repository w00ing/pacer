#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "appcast: $*" >&2; exit 1; }
[[ $# == 1 && $1 =~ ^[0-9]+(\.[0-9]+){2}$ ]] || die "Usage: scripts/appcast.sh <version> (e.g. 0.1.0)"
version=$1
dist=${DIST_DIR:-dist}
name="Pacer-$version"
[[ -f $dist/$name.zip ]] || die "Missing $dist/$name.zip"
prefix="https://github.com/w00ing/pacer/releases/download/v$version/"

key=(--account com.wooyeong.pacer)
if [[ ${SPARKLE_KEY_FILE+x} ]]; then
    [[ -f $SPARKLE_KEY_FILE && -s $SPARKLE_KEY_FILE ]] || die "SPARKLE_KEY_FILE must point to a nonempty key file"
    key=(--ed-key-file "$SPARKLE_KEY_FILE")
fi

# Never expose other archives to Sparkle's scanning and pruning.
stage=$(mktemp -d "$dist/.appcast.XXXXXXXX")
trap 'trash "$stage"' EXIT
if [[ -z ${SPARKLE_BIN:-} ]]; then
    tools=build/sparkle-tools
    SPARKLE_BIN="$tools/bin"
    if [[ ! -x $SPARKLE_BIN/generate_appcast ]]; then
        echo "Downloading Sparkle 2.11.0 tools..."
        mkdir -p "$tools"
        curl -fLsS --retry 2 -o "$tools/Sparkle-2.11.0.tar.xz" \
            https://github.com/sparkle-project/Sparkle/releases/download/2.11.0/Sparkle-2.11.0.tar.xz
        checksum=34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e
        echo "$checksum  $tools/Sparkle-2.11.0.tar.xz" | shasum -a 256 -c - ||
            die "Sparkle archive checksum mismatch; refusing to extract it"
        tar -xJf "$tools/Sparkle-2.11.0.tar.xz" -C "$tools"
    fi
fi
[[ -x $SPARKLE_BIN/generate_appcast ]] || die "Set SPARKLE_BIN to Sparkle's bin directory"

cp "$dist/$name.zip" "$stage/"
for file in appcast.xml "$name.md" "$name.html"; do
    if [[ -f $dist/$file ]]; then cp "$dist/$file" "$stage/"; fi
done
"$SPARKLE_BIN/generate_appcast" "${key[@]}" --download-url-prefix "$prefix" \
    --maximum-versions 0 --maximum-deltas 0 --embed-release-notes "$stage"

xpath="count(//enclosure[@url='$prefix$name.zip' and @*[local-name()='edSignature' and string-length(.) > 0]])"
[[ $(xmllint --xpath "$xpath" "$stage/appcast.xml") == 1 ]] ||
    die "Expected one signed enclosure for $name.zip. Check the Sparkle key and build number."
mv "$stage/appcast.xml" "$dist/appcast.xml"
echo "Updated $dist/appcast.xml"
