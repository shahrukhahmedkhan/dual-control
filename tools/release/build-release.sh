#!/bin/sh
# Dual Control: build a release (D20). Run it yourself, in a plain Terminal, from a checkout: never from an agent
# and never in CI, because it signs with your Developer ID.
#
#     tools/release/build-release.sh <version> [<commit>]
#
# It builds the Release app for arm64 from <commit> (default HEAD) as committed (git archive: nothing uncommitted
# gets in), thins Sparkle (which ships universal) to arm64, then signs it inside-out: Sparkle's XPC services,
# Autoupdate, Updater.app and framework, dualcontrol-shim, tmux, then the app, each with the hardened runtime, a
# secure timestamp and no entitlements (never --deep). <version> must be the version that commit already carries.
# The Sparkle public key comes from tools/release/sparkle-public-key.txt at that commit; a Developer ID build stops
# if it is still the placeholder.
#
# Signing identity: DC_SIGN_IDENTITY (its SHA-1 or name), else the one Developer ID Application identity in your
# keychain. DC_SIGN_IDENTITY=- makes an ad-hoc test build, which cannot be notarised.
# Output: dist/<version>/DualControl.app and build-info.txt (or under DC_RELEASE_DIR).
# Next: tools/release/notarize.sh on the app, then make-dmg.sh, then notarize.sh on the DMG (tools/release/README.md).
set -eu
repo=$(cd "$(/usr/bin/dirname "$0")/../.." && /bin/pwd -P)
. "$repo/tools/release/common.sh"

[ $# -eq 1 ] || [ $# -eq 2 ] || {
	say "usage: tools/release/build-release.sh <version> [<commit>]" >&2
	exit 2
}
version=$1
check_version "$version"
commit=$(/usr/bin/git -C "$repo" rev-parse --verify --quiet "${2:-HEAD}^{commit}") || fail "no commit ${2:-HEAD}"

# The commit must already say this version, in the core (what the shim reports) and in every build configuration.
/usr/bin/git -C "$repo" show "$commit:Sources/DualControlCore/DualControlCore.swift" |
	/usr/bin/grep -Fqx "    public static let version = \"$version\"" ||
	fail "DualControlCore.version at $commit is not $version"
project=$(/usr/bin/git -C "$repo" show "$commit:App/DualControl.xcodeproj/project.pbxproj")
all=$(printf '%s\n' "$project" | /usr/bin/grep -c 'MARKETING_VERSION = ' || true)
matching=$(printf '%s\n' "$project" | /usr/bin/grep -Fc "MARKETING_VERSION = $version;" || true)
[ "$all" -gt 0 ] && [ "$all" -eq "$matching" ] || fail "MARKETING_VERSION at $commit is not $version everywhere"

identity=$(signing_identity)
timestamp=$(timestamp_for "$identity")

# The public half of the owner's update key. A release that could not update would strand its users.
key=$(/usr/bin/git -C "$repo" show "$commit:tools/release/sparkle-public-key.txt") ||
	fail "tools/release/sparkle-public-key.txt is missing at $commit"
if ! usable_key "$key"; then
	[ "$identity" = - ] ||
		fail "tools/release/sparkle-public-key.txt at $commit is not a Sparkle public key; run Sparkle's generate_keys once, commit the key it prints, then build that commit (tools/release/README.md)"
	say "No Sparkle key at $commit: this test build never checks for updates."
	key=""
fi
out=$(release_dir "$version")
[ ! -e "$out" ] || fail "$out exists; move it away to build $version again"

work=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/dc-release.XXXXXX")
trap '/bin/rm -rf "$work"' EXIT
/bin/mkdir "$work/src"
/usr/bin/git -C "$repo" archive --format=tar -o "$work/src.tar" "$commit"
/usr/bin/tar -x -f "$work/src.tar" -C "$work/src"

say "Building Dual Control $version from $commit (Release, arm64). This takes a few minutes…"
# Unsigned here; this script signs below. Packages come only from the committed Package.resolved.
if ! /usr/bin/xcrun xcodebuild -project "$work/src/App/DualControl.xcodeproj" -scheme DualControlApp \
	-configuration Release -derivedDataPath "$work/derived" -destination 'generic/platform=macOS' \
	-disableAutomaticPackageResolution ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO \
	SPARKLE_PUBLIC_KEY="$key" build >"$work/xcodebuild.log" 2>&1; then
	/usr/bin/tail -40 "$work/xcodebuild.log" >&2
	fail "the build failed"
fi

/bin/mkdir -p "$out"
app="$out/DualControl.app"
/usr/bin/ditto "$work/derived/Build/Products/Release/DualControl.app" "$app"
[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist")" = "$bundle_id" ] ||
	fail "the app's bundle identifier is not $bundle_id"
[ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")" = "$version" ] ||
	fail "the app's version is not $version"
[ "$(/usr/bin/plutil -extract CFBundleVersion raw -o - "$app/Contents/Info.plist")" = "$version" ] ||
	fail "the app's build number is not $version (Sparkle compares it)"
[ "$(update_key_of "$app")" = "$key" ] || fail "the app's Sparkle key is not the one at $commit"

# Sparkle ships universal; the release is arm64 only. Thinning drops Sparkle's ad-hoc signatures, signed again below.
for path in $machos; do
	case $path in
	"$sparkle"/*)
		/usr/bin/lipo -thin arm64 "$app/$path" -output "$work/thin"
		/bin/mv "$work/thin" "$app/$path"
		;;
	esac
done

# Inside-out, in the order of $machos: a bundle's nested code first, the bundle around it, the app last. Each with
# the hardened runtime and a timestamp; no entitlements, no --deep.
sign() { /usr/bin/codesign --force --sign "$identity" --options runtime "$timestamp" "$@"; }
for path in $machos; do
	case $path in
	"$sparkle_b/XPCServices/Installer.xpc/Contents/MacOS/Installer") sign "$app/$sparkle_b/XPCServices/Installer.xpc" ;;
	"$sparkle_b/XPCServices/Downloader.xpc/Contents/MacOS/Downloader") sign "$app/$sparkle_b/XPCServices/Downloader.xpc" ;;
	"$sparkle_b/Autoupdate") sign --identifier org.sparkle-project.Sparkle.Autoupdate "$app/$path" ;;
	"$sparkle_b/Updater.app/Contents/MacOS/Updater") sign "$app/$sparkle_b/Updater.app" ;;
	"$sparkle_b/Sparkle") sign "$app/$sparkle" ;;
	Contents/Helpers/dualcontrol-shim) sign --identifier "$bundle_id.shim" "$app/$path" ;;
	Contents/Helpers/tmux) sign --identifier "$bundle_id.tmux" "$app/$path" ;;
	Contents/MacOS/DualControl) sign "$app" ;;
	*) fail "no signing rule for $path" ;;
	esac
done

team=$(verify_app "$app" "$identity")
{
	say "Dual Control $version"
	say "commit $commit"
	say "signed by team $team"
	say "update key ${key:-none (never updates)}"
	for path in $machos; do
		say "$(/usr/bin/shasum -a 256 "$app/$path" | /usr/bin/cut -d ' ' -f 1)  $path"
	done
} >"$out/build-info.txt"
/bin/cp "$work/xcodebuild.log" "$out/xcodebuild.log"

say ""
/bin/cat "$out/build-info.txt"
say ""
say "Built and signed: $app"
if [ "$identity" = - ]; then
	say "Ad-hoc test build: it cannot be notarised. Do not publish it."
else
	say "Next: tools/release/notarize.sh \"$app\""
fi
