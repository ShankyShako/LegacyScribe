#!/bin/bash
# Writes Hex/Resources/Data/acknowledgements.txt: LegacyScribe's own licence (which carries Hex's
# copyright notice) followed by the licence and NOTICE files of every Swift package the app resolves.
# The app shows it from About > Models and libraries > Show Credits > Licence Texts. MIT and Apache-2.0
# both ask that these notices ship with the binary, so re-run this after adding or bumping a package.
#
# Usage: tools/acknowledgements.sh [path/to/SourcePackages/checkouts]
set -euo pipefail
cd "$(dirname "$0")/.."

checkouts="${1:-}"
if [[ -z "$checkouts" ]]; then
	checkouts=$(ls -d ~/Library/Developer/Xcode/DerivedData/Hex-*/SourcePackages/checkouts 2>/dev/null | head -1 || true)
fi
if [[ -z "$checkouts" || ! -d "$checkouts" ]]; then
	echo "No package checkouts found. Build the app once in Xcode, or pass the checkouts folder." >&2
	exit 1
fi

# Build-time only: macros run in the compiler and nothing of them ships in the app.
skip=" swift-syntax "

out=Hex/Resources/Data/acknowledgements.txt
{
	echo "LegacyScribe"
	echo "============"
	echo
	cat LICENSE
	for dir in "$checkouts"/*/; do
		name=$(basename "$dir")
		[[ "$skip" == *" $name "* ]] && continue
		files=$(find "$dir" -maxdepth 1 -type f \( -iname 'LICENSE*' -o -iname 'NOTICE*' -o -iname 'COPYING*' \) | sort)
		[[ -z "$files" ]] && { echo "warning: no licence file in $name" >&2; continue; }
		echo
		echo
		echo "$name"
		printf '%*s\n' "${#name}" '' | tr ' ' '='
		for f in $files; do
			echo
			cat "$f"
		done
	done
} > "$out"
echo "Wrote $out ($(wc -l < "$out" | tr -d ' ') lines)"
