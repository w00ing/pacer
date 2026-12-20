#!/usr/bin/env bash
# Regenerates the provider logo PDFs in this directory from the original SVGs in src/.
# Needs rsvg-convert (brew install librsvg). The PDFs are committed; scripts/build.sh only copies them.
#
# Sources (kept unmodified in src/):
#   src/claude.svg        Simple Icons 16.41.0 "claude"        CC0 1.0  https://simpleicons.org
#   src/openai.svg        Simple Icons 16.41.0 "openai"        CC0 1.0  (used for Codex)
#   src/googlegemini.svg  Simple Icons 16.41.0 "googlegemini"  CC0 1.0  (used for Gemini)
#   src/opencode-mark.svg opencode packages/identity/mark.svg  MIT      https://github.com/sst/opencode
# The logos are trademarks of their owners and are used only to identify each provider.
#
# The app loads them as template images, so only the alpha channel matters (fill colour is irrelevant).
set -euo pipefail
cd "$(dirname "$0")"
command -v rsvg-convert >/dev/null || { echo "error: rsvg-convert not found (brew install librsvg)" >&2; exit 1; }

# Fixed timestamp so regenerated PDFs only change when the artwork does.
export SOURCE_DATE_EPOCH=0

rsvg-convert -f pdf -o claude.pdf src/claude.svg
rsvg-convert -f pdf -o codex.pdf src/openai.svg
rsvg-convert -f pdf -o gemini.pdf src/googlegemini.svg

# opencode mark: drop the dark background rect, keep the frame (evenodd) at full opacity and the inner block at 40 %,
# and crop the 512 × 512 canvas to the mark itself (x 128–384, y 96–416).
frame="$(sed -n 's/.*fill-rule="evenodd"[^>]* d="\([^"]*\)".*/\1/p' src/opencode-mark.svg)"
inner="$(sed -n 's/.*<path d="\([^"]*\)" fill="#5A5858".*/\1/p' src/opencode-mark.svg)"
[[ -n "$frame" && -n "$inner" ]] || { echo "error: unexpected opencode mark SVG structure" >&2; exit 1; }
derived="$(mktemp -d)/opencode-go.svg"
cat >"$derived" <<SVG
<svg xmlns="http://www.w3.org/2000/svg" width="256" height="320" viewBox="128 96 256 320">
<path d="$inner" fill="#000" fill-opacity="0.4"/>
<path fill-rule="evenodd" d="$frame" fill="#000"/>
</svg>
SVG
rsvg-convert -f pdf -o opencode-go.pdf "$derived"

echo "wrote claude.pdf codex.pdf gemini.pdf opencode-go.pdf"
