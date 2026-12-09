#!/bin/bash
# Builds a drag-to-install disk image of a built app.
# Usage: tools/dmg/make-dmg.sh <LegacyScribe.app> <out.dmg>
# dmgbuild (Python) lays out the window without driving Finder; it is installed on first use into
# a venv under ~/Library/Caches/LegacyScribe. (grep reads all of pip's output: with -q it would quit early,
# pip would die of SIGPIPE and pipefail would rebuild the venv on every run.)
set -euo pipefail
app="${1:?usage: $0 <app> <out.dmg>}"
out="${2:?usage: $0 <app> <out.dmg>}"
here="$(cd "$(dirname "$0")" && pwd)"
venv="$HOME/Library/Caches/LegacyScribe/dmgbuild-venv"
dmgbuild_version="2.0.0"
if [[ ! -x "$venv/bin/dmgbuild" ]] || ! "$venv/bin/pip" list --format=freeze 2>/dev/null | grep -x "dmgbuild==$dmgbuild_version" >/dev/null; then
	python3 -m venv "$venv"
	"$venv/bin/pip" install -q "dmgbuild==$dmgbuild_version"
fi
rm -f "$out"
"$venv/bin/dmgbuild" -s "$here/settings.py" -D app="$app" -D background="$here/background.tiff" "LegacyScribe" "$out"
hdiutil verify -quiet "$out"
