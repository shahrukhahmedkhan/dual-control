#!/bin/sh
# Dual Control: the release disk image (D20). Run it yourself, in a plain Terminal, after build-release.sh and
# notarize.sh on the app:
#
#     tools/release/make-dmg.sh <version>
#
# It makes dist/<version>/DualControl-<version>.dmg holding the app and a link to /Applications, in a window with a
# "drag to Applications" background (tools/release/dmg, laid out by dmg-layout.swift), signs it with the
# same identity as the app (DC_SIGN_IDENTITY or the keychain, as in build-release.sh), and checks what is inside.
# A Developer ID app must be notarised and stapled first, so the app in the image opens offline too.
# Next: tools/release/notarize.sh on the DMG.
set -eu
repo=$(cd "$(/usr/bin/dirname "$0")/../.." && /bin/pwd -P)
. "$repo/tools/release/common.sh"

[ $# -eq 1 ] || {
	say "usage: tools/release/make-dmg.sh <version>" >&2
	exit 2
}
version=$1
check_version "$version"
out=$(release_dir "$version")
app="$out/DualControl.app"
dmg="$out/DualControl-$version.dmg"
[ -d "$app" ] || fail "$app is missing; run tools/release/build-release.sh $version first"
[ ! -e "$dmg" ] || fail "$dmg exists; move it away to make it again"

identity=$(signing_identity)
timestamp=$(timestamp_for "$identity")
team=$(verify_app "$app" "$identity")
if [ "$identity" != - ]; then
	/usr/bin/xcrun stapler validate -q "$app" ||
		fail "the app is not stapled; run tools/release/notarize.sh \"$app\" first"
fi

# In /tmp, not TMPDIR: the picture's alias and bookmark record the read-write image's path, and TMPDIR names a folder
# of this Mac's user (D29).
work=$(/usr/bin/mktemp -d /tmp/dc-dmg.XXXXXX)
mounted=""
cleanup() {
	[ -z "$mounted" ] || /usr/bin/hdiutil detach -quiet "$mounted" || true
	/bin/rm -rf "$work"
}
trap cleanup EXIT
/bin/mkdir "$work/stage" "$work/stage/.background" "$work/mount"
/usr/bin/ditto "$app" "$work/stage/DualControl.app"
/bin/ln -s /Applications "$work/stage/Applications"
# The window (D29): the committed background, and a .DS_Store written from fixed values while the image is
# read-write, so the picture's alias points into the image itself. No Finder scripting.
/bin/cp "$repo/tools/release/dmg/background.tiff" "$work/stage/.background/background.tiff"
/usr/bin/hdiutil create -quiet -volname "Dual Control $version" -srcfolder "$work/stage" -fs HFS+ -format UDRW \
	"$work/rw.dmg"
# Where a downloaded copy mounts, so the picture's bookmark holds a path a user's Mac has, not one of this Mac's.
volume="/Volumes/Dual Control $version"
[ ! -e "$volume" ] || fail "$volume is mounted; eject it first"
/usr/bin/hdiutil attach -quiet -readwrite -nobrowse -noautoopen "$work/rw.dmg"
[ -d "$volume" ] || fail "the image did not mount at $volume"
mounted=$volume
/usr/bin/xcrun swift "$repo/tools/release/dmg-layout.swift" "$mounted" >/dev/null ||
	fail "the DMG window's layout could not be written"
/usr/bin/hdiutil detach -quiet "$mounted"
mounted=""
/usr/bin/hdiutil convert -quiet "$work/rw.dmg" -format UDZO -o "$dmg"
/usr/bin/codesign --sign "$identity" "$timestamp" --identifier "$bundle_id.dmg" "$dmg"
/usr/bin/codesign --verify --strict "$dmg" || fail "the DMG's signature does not verify"
/usr/bin/hdiutil verify -quiet "$dmg" || fail "the DMG does not verify"

# Exactly the app, the link and the window's two files, and the app is the one that was signed.
/usr/bin/hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$work/mount" "$dmg"
mounted="$work/mount"
[ "$(/bin/ls -A "$mounted" | /usr/bin/tr '\n' ' ')" = ".DS_Store .background Applications DualControl.app " ] ||
	fail "the DMG holds more than the app, the Applications link and the window layout"
[ "$(/bin/ls -A "$mounted/.background")" = background.tiff ] || fail "the DMG's .background holds more than the picture"
/usr/bin/cmp -s "$repo/tools/release/dmg/background.tiff" "$mounted/.background/background.tiff" ||
	fail "the DMG's background is not tools/release/dmg/background.tiff"
[ "$(/usr/bin/readlink "$mounted/Applications")" = /Applications ] || fail "the Applications link is wrong"
same_tree "$app" "$mounted/DualControl.app" || fail "the app in the DMG differs from $app"
verify_app "$mounted/DualControl.app" "$identity" >/dev/null
/usr/bin/hdiutil detach -quiet "$mounted"
mounted=""

say "Made $dmg (signed by team $team)."
say "SHA-256 $(/usr/bin/shasum -a 256 "$dmg" | /usr/bin/cut -d ' ' -f 1)"
if [ "$identity" = - ]; then
	say "Ad-hoc test image: it cannot be notarised. Do not publish it."
else
	say "Next: tools/release/notarize.sh \"$dmg\""
fi
