#!/bin/bash
set -euo pipefail

if [[ $# != 1 || ${1%/} != *.app || ! -d $1 ]]; then
    echo "Usage: scripts/notarize.sh <path-to-existing.app>" >&2
    exit 2
fi
app=${1%/}
[[ $app == /* ]] || app="$PWD/$app"
cd "$(dirname "$0")/.."
NOTARY_PROFILE=${NOTARY_PROFILE:-pacer}

work=$(mktemp -d "${TMPDIR:-/tmp}/pacer-notary.XXXXXXXX")
trap 'trash "$work"' EXIT
ditto -c -k --keepParent "$app" "$work/submission.zip"

echo "Submitting to Apple and waiting for notarization..."
result="$work/result.json"
submitted=true
xcrun notarytool submit "$work/submission.zip" \
    --keychain-profile "$NOTARY_PROFILE" --wait --output-format json >"$result" || submitted=false
id=$(plutil -extract id raw -o - "$result" 2>/dev/null) || {
    echo "No submission ID returned. Check the notary profile and notarytool history." >&2
    exit 1
}
echo "Submission ID: $id"
status=$(plutil -extract status raw -o - "$result" 2>/dev/null) || status=unknown
if [[ $submitted != true || $status != Accepted ]]; then
    echo "Notarization failed (status: $status). Requesting Apple's log:" >&2
    xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2
    exit 1
fi

xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl -a -vv -t exec "$app"
