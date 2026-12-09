#!/bin/bash
# Renders background.html to background.tiff (1x + 2x) for the DMG window. Needs Google Chrome.
set -euo pipefail
cd "$(dirname "$0")"
chrome="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
tmp=$(mktemp -d)
"$chrome" --headless=new --disable-gpu --hide-scrollbars --window-size=600,380 --force-device-scale-factor=1 \
	--screenshot="$tmp/bg.png" "file://$PWD/background.html" 2>/dev/null
"$chrome" --headless=new --disable-gpu --hide-scrollbars --window-size=600,380 --force-device-scale-factor=2 \
	--screenshot="$tmp/bg@2x.png" "file://$PWD/background.html" 2>/dev/null
tiffutil -cathidpicheck "$tmp/bg.png" "$tmp/bg@2x.png" -out background.tiff
rm -rf "$tmp"
