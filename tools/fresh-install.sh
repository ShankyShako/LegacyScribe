#!/bin/bash
# Opens the signed Debug app the way a stranger first sees it: an empty data root, no API keys, and
# (with --reset-permissions) no Microphone, Accessibility or Input Monitoring grants for the Debug app.
# The user's own data, keys and the Release app's permissions are never touched.
#
#   tools/fresh-install.sh [--reset-permissions]   start from nothing
#   tools/fresh-install.sh --again                 relaunch on the same scratch data (e.g. after a grant)
#   tools/fresh-install.sh --clean                 delete the scratch data and its test keys
#
# Build first: xcodebuild -scheme Hex -configuration Debug -skipMacroValidation -skipPackagePluginValidation build
set -euo pipefail

bundle_id=com.genovamongalo.LegacyScribe.debug
root=/tmp/legacyscribe-fresh
service=com.genovamongalo.LegacyScribe.rewrite.scratch
mode=${1:-}

case "$mode" in
	"" | --reset-permissions | --again | --clean) ;;
	*) sed -n '2,10p' "$0"; exit 2 ;;
esac

if pgrep -f 'LegacyScribe Debug.app/Contents/MacOS' >/dev/null; then
	echo "Quit LegacyScribe Debug first (menu bar icon > Quit)." >&2
	exit 1
fi

if [[ $mode != --again ]]; then
	rm -rf "$root"
	while security delete-generic-password -s "$service" >/dev/null 2>&1; do :; done
fi
if [[ $mode == --clean ]]; then
	launchctl unsetenv LEGACYSCRIBE_DATA_ROOT
	echo "Scratch data and test keys deleted."
	exit 0
fi

# Both apps would answer the same talk key.
if pgrep -x LegacyScribe >/dev/null; then
	echo "Quit LegacyScribe first (menu bar icon > Quit), so only the test app hears the talk key." >&2
	exit 1
fi

cd "$(dirname "$0")/.."
app=$(xcodebuild -scheme Hex -configuration Debug -showBuildSettings -skipMacroValidation -skipPackagePluginValidation 2>/dev/null |
	awk -F' = ' '/ BUILT_PRODUCTS_DIR = /{print $2; exit}')/"LegacyScribe Debug.app"
[[ -d $app ]] || { echo "No Debug build at $app; build it first." >&2; exit 1; }
codesign --verify --deep --strict "$app"

if [[ $mode == --reset-permissions ]]; then
	for service_name in Microphone Accessibility ListenEvent; do
		tccutil reset "$service_name" "$bundle_id"
	done
fi

# The unsigned test build has the same bundle ID; macOS must not take it for this app when granting.
unsigned="/private/tmp/hex-unsigned/Build/Products/Debug/LegacyScribe Debug.app"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
[[ -d $unsigned ]] && { "$lsregister" -u "$unsigned" || true; }

# Set for the login session, not just this launch: macOS reopens the app itself after an Input Monitoring
# grant, and without this it would come back on the user's real data. Release builds ignore it.
launchctl setenv LEGACYSCRIBE_DATA_ROOT "$root"
open --env LEGACYSCRIBE_DATA_ROOT="$root" "$app"
echo "Running on $root. Delete it afterwards with: tools/fresh-install.sh --clean"
