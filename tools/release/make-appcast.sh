#!/bin/sh
# Dual Control: the update feed for a release (D21). Run it yourself, in a plain Terminal, after notarize.sh on the
# DMG:
#
#     tools/release/make-appcast.sh <version>
#
# It writes dist/<version>/appcast.xml: one entry for the notarised, stapled DualControl-<version>.dmg. The DMG and
# then the whole feed are signed with Sparkle's sign_update and your EdDSA private key, which sign_update reads from
# your login keychain (made once with generate_keys; never a file in the repository). It first checks that the key in your keychain is the one the app
# trusts. sign_update and generate_keys come from the Sparkle package pinned in the app's Package.resolved.
# Upload the DMG and appcast.xml to the GitHub release v<version>; the app reads the feed from the latest release
# (releases/latest/download/appcast.xml), so publishing the release is what offers the update.
set -eu
repo=$(cd "$(/usr/bin/dirname "$0")/../.." && /bin/pwd -P)
. "$repo/tools/release/common.sh"

[ $# -eq 1 ] || {
	say "usage: tools/release/make-appcast.sh <version>" >&2
	exit 2
}
version=$1
check_version "$version"
out=$(release_dir "$version")
app="$out/DualControl.app"
dmg="$out/DualControl-$version.dmg"
appcast="$out/appcast.xml"
[ -f "$dmg" ] || fail "$dmg is missing; run make-dmg.sh and notarize.sh first (tools/release/README.md)"
[ -d "$app" ] || fail "$app is missing; run tools/release/build-release.sh $version first"
[ ! -e "$appcast" ] || fail "$appcast exists; move it away to make it again"

# Only a notarised Developer ID release goes into the feed.
[ "$(team_of "$app")" != "not set" ] && [ -n "$(team_of "$app")" ] ||
	fail "$app is ad-hoc signed; only a Developer ID release goes into the feed"
/usr/bin/xcrun stapler validate -q "$dmg" || fail "the DMG is not stapled; run tools/release/notarize.sh \"$dmg\" first"
/usr/bin/codesign --verify --strict "$dmg" || fail "the DMG's signature does not verify"
info="$app/Contents/Info.plist"
[ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$info")" = "$version" ] ||
	fail "the app's version is not $version"
build=$(/usr/bin/plutil -extract CFBundleVersion raw -o - "$info")
key=$(update_key_of "$app")
usable_key "$key" || fail "the app has no Sparkle public key"
feed=$(/usr/bin/plutil -extract SUFeedURL raw -o - "$info")
releases=${feed%/latest/download/appcast.xml}
[ "$releases" != "$feed" ] || fail "the app's feed $feed is not a GitHub latest-release asset"

work=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/dc-appcast.XXXXXX")
trap '/bin/rm -rf "$work"' EXIT
say "Fetching Sparkle's tools at the version Package.resolved pins…"
if ! /usr/bin/xcrun xcodebuild -resolvePackageDependencies -project "$repo/App/DualControl.xcodeproj" \
	-scheme DualControlApp -clonedSourcePackagesDirPath "$work/packages" -disableAutomaticPackageResolution \
	>"$work/resolve.log" 2>&1; then
	/usr/bin/tail -20 "$work/resolve.log" >&2
	fail "the Sparkle package could not be fetched"
fi
bin="$work/packages/artifacts/sparkle/Sparkle/bin"
[ -x "$bin/sign_update" ] && [ -x "$bin/generate_keys" ] || fail "Sparkle's sign_update is missing from the package"

# The private key in the keychain must belong to the public key the app trusts, or every user would refuse it.
mine=$("$bin/generate_keys" -p 2>/dev/null) ||
	fail "no Sparkle key in your keychain; run Sparkle's generate_keys once (tools/release/README.md)"
[ "$mine" = "$key" ] || fail "the Sparkle key in your keychain is not the one this app trusts ($key)"

signature=$("$bin/sign_update" "$dmg") || fail "sign_update failed"
# sign_update prints: sparkle:edSignature="<base64>" length="<bytes>"
printf '%s\n' "$signature" | /usr/bin/grep -Eqx 'sparkle:edSignature="[A-Za-z0-9+/=]+" length="[0-9]+"' ||
	fail "sign_update printed something unexpected: $signature"
length=$(/usr/bin/stat -f %z "$dmg")
printf '%s\n' "$signature" | /usr/bin/grep -Fq "length=\"$length\"" || fail "sign_update signed a different length"
date=$(LC_ALL=C /bin/date -u '+%a, %d %b %Y %H:%M:%S +0000')

{
	say '<?xml version="1.0" encoding="utf-8"?>'
	say '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
	say '  <channel>'
	say '    <title>Dual Control</title>'
	say "    <link>$feed</link>"
	say '    <item>'
	say "      <title>Dual Control $version</title>"
	say "      <pubDate>$date</pubDate>"
	say "      <sparkle:version>$build</sparkle:version>"
	say "      <sparkle:shortVersionString>$version</sparkle:shortVersionString>"
	say '      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>'
	say "      <sparkle:releaseNotesLink>$releases/tag/v$version</sparkle:releaseNotesLink>"
	say "      <enclosure url=\"$releases/download/v$version/DualControl-$version.dmg\" $signature type=\"application/octet-stream\"/>"
	say '    </item>'
	say '  </channel>'
	say '</rss>'
} >"$appcast"
/usr/bin/xmllint --noout "$appcast" || fail "the appcast is not well-formed XML"
# The app requires a signed feed (SURequireSignedFeed): the whole appcast is signed too, not only the DMG.
"$bin/sign_update" "$appcast" >/dev/null || fail "sign_update could not sign the appcast"
"$bin/sign_update" --verify "$appcast" >/dev/null 2>&1 || fail "the appcast's signature does not verify"
edsig=${signature#sparkle:edSignature=\"}
edsig=${edsig%%\"*}
"$bin/sign_update" --verify "$dmg" "$edsig" >/dev/null 2>&1 || fail "the DMG's signature does not verify"

say "Made $appcast for DualControl-$version.dmg ($length bytes)."
say "Next: upload DualControl-$version.dmg and appcast.xml to the GitHub release v$version and publish it."
