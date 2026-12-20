#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

usage="Usage: scripts/release.sh [--skip-notarize]"
skip=false
case "$#:${1:-}" in
    0:) ;;
    1:--skip-notarize) skip=true ;;
    1:--help|1:-h) echo "$usage"; exit 0 ;;
    *) echo "$usage" >&2; exit 2 ;;
esac

die() { echo "release: $*" >&2; exit 1; }
changes=$(git status --porcelain --untracked-files=all)
[[ -z $changes ]] || die "Working tree is not clean. Review git status before releasing."
version=$(sed -n 's/.*version = "\(.*\)".*/\1/p' Sources/PacerCore/Version.swift)
[[ $version =~ ^[0-9]+(\.[0-9]+){2}$ ]] || die "Expected a single x.y.z version in Version.swift"
tag="v$version"
existing=$(git tag --list "$tag")
[[ -z $existing ]] || die "$tag is already tagged. Bump PacerInfo.version first."
commit=$(git rev-parse HEAD)
export DIST_DIR=${DIST_DIR:-dist}
zip="$DIST_DIR/Pacer-$version.zip"
feed="$DIST_DIR/appcast.xml"
if [[ ! -f $feed ]]; then
    echo "Starting a new feed. For subsequent releases, seed $feed first (see docs/RELEASING.md)." >&2
    previous=$(git tag --list 'v[0-9]*')
    [[ -z $previous ]] || die "Previous tags exist but the cumulative appcast is missing."
fi

scripts/build.sh
if [[ $skip == true ]]; then
    echo "Dry run: skipping notarization. Do not publish these artifacts." >&2
else
    scripts/notarize.sh build/Pacer.app
fi
mkdir -p "$DIST_DIR"
work=$(mktemp -d "$DIST_DIR/.release.XXXXXXXX")
trap 'trash "$work"' EXIT
ditto -c -k --sequesterRsrc --keepParent build/Pacer.app "$work/Pacer.zip"
mv "$work/Pacer.zip" "$zip"
scripts/appcast.sh "$version"

if [[ $skip == true ]]; then
    echo "Dry run complete. Do not publish; rerun without --skip-notarize."
else
    echo "Review the artifacts, then run from the repository root:"
    printf 'gh release create %q %q %q --repo w00ing/pacer --target %q --title %q --generate-notes --latest\n' \
        "$tag" "$zip" "$feed" "$commit" "Pacer $version"
fi
