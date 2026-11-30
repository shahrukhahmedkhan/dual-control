#!/bin/sh
# Dual Control: notarise and staple (D20). Run it yourself, in a plain Terminal, twice per release: on the app from
# build-release.sh, then on the DMG from make-dmg.sh.
#
#     DC_NOTARY_PROFILE=<profile> tools/release/notarize.sh dist/<version>/DualControl.app
#     DC_NOTARY_PROFILE=<profile> tools/release/notarize.sh dist/<version>/DualControl-<version>.dmg
#
# <profile> is the name you gave `xcrun notarytool store-credentials`; the credentials stay in your keychain.
# It submits and waits, keeps Apple's log next to the file (<file>.notary-log.json), and stops on anything but
# Accepted with no issues, warnings included. Then it staples, and checks with stapler and Gatekeeper (spctl).
# For the DMG it prints the SHA-256 for the release notes and the cask.
set -eu
repo=$(cd "$(/usr/bin/dirname "$0")/../.." && /bin/pwd -P)
. "$repo/tools/release/common.sh"

[ $# -eq 1 ] || {
	say "usage: DC_NOTARY_PROFILE=<profile> tools/release/notarize.sh <DualControl.app | DualControl-<version>.dmg>" >&2
	exit 2
}
target=${1%/}
case $target in
*.app) kind=app ;;
*.dmg) kind=dmg ;;
*) fail "$target is neither the app nor the DMG" ;;
esac
[ -e "$target" ] || fail "$target is missing"
profile=${DC_NOTARY_PROFILE:-}
[ -n "$profile" ] || fail "set DC_NOTARY_PROFILE to your notarytool keychain profile (xcrun notarytool store-credentials)"

# Only a Developer ID signature can be notarised; for the app, check every part as build-release.sh did.
signature_of "$target" | /usr/bin/grep -q '^Authority=Developer ID Application: ' ||
	fail "$target is not signed with a Developer ID Application certificate (an ad-hoc test build cannot be notarised)"
if [ "$kind" = app ]; then
	team=$(verify_app "$target" developer-id)
else
	/usr/bin/codesign --verify --strict "$target" || fail "$target's signature does not verify"
	team=$(team_of "$target")
fi

work=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/dc-notarize.XXXXXX")
trap '/bin/rm -rf "$work"' EXIT
upload=$target
if [ "$kind" = app ]; then
	upload="$work/DualControl.zip"
	/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$target" "$upload"
fi

say "Submitting $target to Apple's notary service (team $team) and waiting. This usually takes a few minutes…"
if ! /usr/bin/xcrun notarytool submit "$upload" --keychain-profile "$profile" --wait --timeout 2h \
	--output-format json >"$work/submit.json"; then
	/bin/cat "$work/submit.json" >&2
	fail "notarytool submit failed"
fi
id=$(json_field "$work/submit.json" id)
status=$(json_field "$work/submit.json" status)
[ -n "$id" ] || fail "notarytool gave no submission id"

log="$target.notary-log.json"
/usr/bin/xcrun notarytool log "$id" --keychain-profile "$profile" "$log" >/dev/null ||
	fail "the notarisation log for $id could not be fetched"
say "Apple's log: $log"
[ "$status" = Accepted ] || fail "notarisation status is '$status', not Accepted; see $log"
[ "$(json_field "$log" status)" = Accepted ] || fail "the log does not say Accepted; see $log"
issues=$(notary_issues "$log")
if [ -n "$issues" ]; then
	printf '%s\n' "$issues" >&2
	fail "notarisation reported issues (warnings count too); fix them and build again"
fi

/usr/bin/xcrun stapler staple -q "$target" || fail "stapling failed"
/usr/bin/xcrun stapler validate -q "$target" || fail "the stapled ticket does not validate"
if [ "$kind" = app ]; then
	gatekeeper=$(/usr/sbin/spctl -a -vvv -t exec "$target" 2>&1) || {
		printf '%s\n' "$gatekeeper" >&2
		fail "Gatekeeper rejects the app"
	}
else
	gatekeeper=$(/usr/sbin/spctl -a -vvv -t open --context context:primary-signature "$target" 2>&1) || {
		printf '%s\n' "$gatekeeper" >&2
		fail "Gatekeeper rejects the DMG"
	}
fi
printf '%s\n' "$gatekeeper"
printf '%s\n' "$gatekeeper" | /usr/bin/grep -q '^source=Notarized Developer ID$' ||
	fail "Gatekeeper does not see a notarised Developer ID signature"

say ""
say "Notarised and stapled: $target (team $team)"
if [ "$kind" = app ]; then
	say "Next: tools/release/make-dmg.sh <version>"
else
	say "SHA-256 $(/usr/bin/shasum -a 256 "$target" | /usr/bin/cut -d ' ' -f 1)  $(/usr/bin/basename "$target")"
fi
