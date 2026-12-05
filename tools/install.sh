#!/bin/sh
# Dual Control: build from source and install (D21). Run it as yourself, from a checkout:
#
#     tools/install.sh [--yes]
#
# It checks the Mac (Apple silicon, macOS 26 or newer, Xcode 26 or newer), builds the Release app from this checkout,
# installs it as ~/Applications/DualControl.app, checks it, registers it with Launch Services and opens it on Setup.
# It never uses sudo. If Dual Control is running, it asks before quitting it, and installs only once it has quit.
# --yes quits it without asking. Without a terminal to ask on, and without --yes, it stops instead of waiting.
#
# Signing: with DC_DEVELOPMENT_TEAM set to your Team ID, Xcode signs with your own Apple Development certificate.
# Otherwise the app is signed ad-hoc: it then has no Team ID, so the app can trust its shim by your user ID only,
# and Sparkle (updates) is not loaded. Either way a build from source never updates itself: run this again to update.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

yes=no
for arg in "$@"; do
	case $arg in
	--yes) yes=yes ;;
	*)
		printf 'Dual Control install: unknown option %s (usage: tools/install.sh [--yes])\n' "$arg" >&2
		exit 1
		;;
	esac
done

bundle_id=dev.dualcontrol.app
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

say() { printf '%s\n' "$1"; }
fail() {
	printf 'Dual Control install: %s\n' "$1" >&2
	exit 1
}

[ "$(/usr/bin/id -u)" -ne 0 ] || fail "run this as yourself, not with sudo; it needs no admin rights"
here=$(cd "$(/usr/bin/dirname "$0")" && /bin/pwd -P)
repo=$(/usr/bin/dirname "$here")
[ -d "$repo/App/DualControl.xcodeproj" ] || fail "run this from a checkout of the Dual Control repository"
owner=$(/usr/bin/id -un)
home=$(/usr/bin/dscl . -read "/Users/$owner" NFSHomeDirectory | /usr/bin/awk '{print $2}')
[ -d "$home" ] || fail "your home folder could not be found"
dest="$home/Applications/DualControl.app"

# The Mac.
[ "$(/usr/bin/uname -m)" = arm64 ] || fail "Dual Control runs on Apple silicon Macs only"
macos=$(/usr/bin/sw_vers -productVersion)
[ "${macos%%.*}" -ge 26 ] 2>/dev/null || fail "Dual Control needs macOS 26 or newer (this Mac has $macos)"
developer=$(/usr/bin/xcode-select -p 2>/dev/null || true)
case $developer in
*/Contents/Developer) ;;
*) fail "Xcode is needed to build Dual Control (the command line tools alone are not enough). Install Xcode 26 or newer, then: sudo xcode-select -s /Applications/Xcode.app" ;;
esac
xcode=$(/usr/bin/xcrun xcodebuild -version 2>/dev/null | /usr/bin/awk 'NR == 1 {print $2}')
[ "${xcode%%.*}" -ge 26 ] 2>/dev/null || fail "Dual Control needs Xcode 26 or newer (found ${xcode:-none})"

# A second copy in /Applications would answer the same bundle id; doctor flags it.
[ ! -e /Applications/DualControl.app ] ||
	fail "/Applications/DualControl.app exists. Quit it and move it to the Trash first, so only one copy is installed."

team=${DC_DEVELOPMENT_TEAM:-}
if [ -n "$team" ]; then
	case $team in
	*[!A-Z0-9]*) fail "DC_DEVELOPMENT_TEAM must be a Team ID (10 letters and digits)" ;;
	esac
	[ "${#team}" -eq 10 ] || fail "DC_DEVELOPMENT_TEAM must be a Team ID (10 letters and digits)"
	say "Signing with your Apple Development certificate for team $team."
	signing="CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=$team"
	provisioning=-allowProvisioningUpdates
else
	say "No DC_DEVELOPMENT_TEAM set: signing ad-hoc. The app then has no Team ID, so it can trust its shim by your"
	say "user ID only, and it does not load Sparkle. Set DC_DEVELOPMENT_TEAM to your Team ID to sign with your own."
	signing="CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM="
	provisioning=""
fi

work=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/dc-install.XXXXXX")
old=""
installed=no
restore() {
	# An install that failed half-way puts the old app back.
	if [ "$installed" = no ] && [ -n "$old" ] && [ -d "$old" ]; then
		/bin/rm -rf "$dest"
		/bin/mv "$old" "$dest"
	fi
	/bin/rm -rf "$work"
}
trap restore EXIT

say "Building Dual Control (Release, arm64). The first build downloads and builds tmux; it takes a few minutes…"
# shellcheck disable=SC2086 # $signing and $provisioning are lists of build settings and options.
if ! /usr/bin/xcrun xcodebuild -project "$repo/App/DualControl.xcodeproj" -scheme DualControlApp \
	-configuration Release -derivedDataPath "$work/derived" -destination 'generic/platform=macOS' \
	-disableAutomaticPackageResolution $provisioning ARCHS=arm64 ONLY_ACTIVE_ARCH=NO $signing \
	build >"$work/xcodebuild.log" 2>&1; then
	/usr/bin/tail -40 "$work/xcodebuild.log" >&2
	fail "the build failed (the end of Xcode's log is above)"
fi
built="$work/derived/Build/Products/Release/DualControl.app"
[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$built/Contents/Info.plist")" = "$bundle_id" ] ||
	fail "the build is not $bundle_id"
/usr/bin/codesign --verify --strict --deep "$built" || fail "the build's signature does not verify"
version=$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$built/Contents/Info.plist")

# Swap only while no Dual Control runs: a running app keeps the old binaries.
if /usr/bin/pgrep -U "$owner" -x DualControl >/dev/null 2>&1; then
	if [ "$yes" = yes ]; then
		say "Dual Control is running; quitting it (--yes). Everything the agent runs ends, as with ⌘Q."
	elif [ -t 0 ]; then
		printf 'Dual Control is running. Quit it now? Everything the agent runs ends, as with ⌘Q. [y/N] '
		read -r answer
		case $answer in
		[yY]*) ;;
		*)
			say "Nothing was installed. Quit Dual Control with ⌘Q and run this again."
			exit 0
			;;
		esac
	else
		fail "Dual Control is running and there is no terminal to ask on. Nothing was installed. Quit it with ⌘Q and run this again, or pass --yes to quit it."
	fi
	/usr/bin/osascript -e "tell application id \"$bundle_id\" to quit" >/dev/null 2>&1 || true
	waited=0
	while /usr/bin/pgrep -U "$owner" -x DualControl >/dev/null 2>&1; do
		[ "$waited" -lt 30 ] || fail "Dual Control did not quit; quit it with ⌘Q and run this again"
		/bin/sleep 1
		waited=$((waited + 1))
	done
fi

/bin/mkdir -p "$home/Applications"
if [ -e "$dest" ]; then
	old="$work/DualControl.app.old"
	/bin/mv "$dest" "$old"
fi
/usr/bin/ditto "$built" "$dest"
# Only you may change the app: Dual Control refuses a bundle others can write.
/bin/chmod -R go-w "$dest"
/usr/bin/codesign --verify --strict --deep "$dest" || fail "the installed app does not verify; the old one was put back"
# Links are compared as links: following them loops on the framework's Versions/Current.
/usr/bin/diff -r -q --no-dereference "$built" "$dest" >/dev/null || fail "the installed app differs from the build; the old one was put back"
installed=yes
"$lsregister" -f "$dest" || say "Launch Services did not register $dest; open it once from Finder."

say ""
say "Installed Dual Control $version in $dest."
say "If the window asks for it, quit Claude Desktop with ⌘Q and open it again: it then loads the new connector."
/usr/bin/open "$dest" --args --show-setup
