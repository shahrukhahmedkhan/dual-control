# Shared by the release scripts (D20). Sourced, not run. The caller sets `repo` (the checkout's top folder) first.
#
# Nothing here names a signing identity or a team: the identity comes from DC_SIGN_IDENTITY or the keychain when a
# script runs, and the Team ID is read back from the signature.
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

# The app's bundle identifier; the helpers' identifiers follow it.
bundle_id=dev.dualcontrol.app
# Sparkle (D21), as Xcode embeds the pinned package's prebuilt framework.
sparkle=Contents/Frameworks/Sparkle.framework
sparkle_b=$sparkle/Versions/B
# Every Mach-O file in the bundle, inside-out: the order they are signed in. A new one is added here, or
# build-release.sh stops. Sparkle's nested code before the framework around it, everything before the app.
machos="$sparkle_b/XPCServices/Installer.xpc/Contents/MacOS/Installer \
$sparkle_b/XPCServices/Downloader.xpc/Contents/MacOS/Downloader \
$sparkle_b/Autoupdate \
$sparkle_b/Updater.app/Contents/MacOS/Updater \
$sparkle_b/Sparkle \
Contents/Helpers/dualcontrol-shim Contents/Helpers/tmux Contents/MacOS/DualControl"
# The oldest macOS a Mach-O may be built for. The app and its helpers target 14. Sparkle's prebuilt binaries target
# what Sparkle 2.10.1 declares (12); they still run only inside this app, which needs 14.
sparkle_minos=12

say() { printf '%s\n' "$*"; }
fail() {
	printf 'release: %s\n' "$*" >&2
	exit 1
}

# Stops unless $1 is a version like 1.2.3.
check_version() {
	case $1 in
	*[!0-9.]* | .* | *. | *..*) fail "'$1' is not a version like 1.2.3" ;;
	*.*.*.*) fail "'$1' is not a version like 1.2.3" ;;
	*.*.*) ;;
	*) fail "'$1' is not a version like 1.2.3" ;;
	esac
}

# Where a version's build goes: dist/<version> in the checkout (git ignores dist), or DC_RELEASE_DIR/<version>.
release_dir() {
	printf '%s/%s' "${DC_RELEASE_DIR:-$repo/dist}" "$1"
}

# The identity to sign with: DC_SIGN_IDENTITY (a SHA-1 hash or a certificate name), else the one valid
# "Developer ID Application" identity in the keychain. "-" signs ad-hoc: a test build that cannot be notarised.
signing_identity() {
	if [ -n "${DC_SIGN_IDENTITY:-}" ]; then
		printf '%s' "$DC_SIGN_IDENTITY"
		return
	fi
	found=$(/usr/bin/security find-identity -v -p codesigning | /usr/bin/grep '"Developer ID Application: ' || true)
	count=$(printf '%s' "$found" | /usr/bin/grep -c . || true)
	[ "$count" -eq 1 ] || fail "found $count Developer ID Application identities in the keychain; set DC_SIGN_IDENTITY to the SHA-1 of the one to use (security find-identity -v -p codesigning)"
	printf '%s' "$found" | /usr/bin/awk '{print $2}'
}

# The timestamp option for $1: a secure timestamp for a real identity (notarisation needs it), none for ad-hoc.
timestamp_for() {
	if [ "$1" = - ]; then printf '%s' --timestamp=none; else printf '%s' --timestamp; fi
}

# What codesign says about $1 (identifier, flags, authority, team, timestamp).
signature_of() {
	/usr/bin/codesign -dvv "$1" 2>&1
}

# True when the folders $1 and $2 hold the same files and links (D24). Links are compared, not followed: following
# Sparkle.framework's links loops ("Directory loop detected"), and diff skips what it cannot descend into.
same_tree() {
	/usr/bin/diff -r -q --no-dereference "$1" "$2" >/dev/null
}

# The Team ID in $1's signature, or "not set" (ad-hoc).
team_of() {
	signature_of "$1" | /usr/bin/sed -n 's/^TeamIdentifier=//p'
}

# Stops unless the app at $1 is signed the release way: the whole bundle verifies; every Mach-O in it is one of
# $machos, arm64 only, for macOS 14 or newer, with the hardened runtime and no entitlements. With a real identity
# ($2 not "-"): each is signed by Developer ID Application with a secure timestamp, all by one team. Prints the
# Team ID (or "ad-hoc").
verify_app() {
	app=$1
	[ -d "$app" ] || fail "$app is missing"
	/usr/bin/codesign --verify --strict --deep "$app" || fail "$app does not verify"
	# Nothing unsigned can hide in the bundle: every Mach-O must be one this script signs.
	/usr/bin/find "$app" -type f -print | while IFS= read -r file; do
		/usr/bin/file -b "$file" | /usr/bin/grep -q '^Mach-O' || continue
		case " $machos " in
		*" ${file#"$app"/} "*) ;;
		*) fail "${file#"$app"/} is a Mach-O file the release scripts do not sign; add it to machos in common.sh" ;;
		esac
	done || exit 1
	teams=""
	for path in $machos; do
		file="$app/$path"
		[ -f "$file" ] || fail "$path is missing from the app"
		[ "$(/usr/bin/lipo -archs "$file")" = arm64 ] || fail "$path is not arm64 only"
		build=$(/usr/bin/xcrun vtool -show-build "$file")
		minos=$(printf '%s\n' "$build" | /usr/bin/awk '$1 == "minos" {print $2; exit}')
		sdk=$(printf '%s\n' "$build" | /usr/bin/awk '$1 == "sdk" {print $2; exit}')
		floor=14
		case $path in "$sparkle"/*) floor=$sparkle_minos ;; esac
		[ "${minos%%.*}" -ge "$floor" ] 2>/dev/null || fail "$path is built for macOS $minos, not $floor or newer"
		[ "${sdk%%.*}" -ge 14 ] 2>/dev/null || fail "$path is linked against the macOS $sdk SDK, not 14 or newer"
		info=$(signature_of "$file")
		printf '%s\n' "$info" | /usr/bin/grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' ||
			fail "$path does not have the hardened runtime"
		entitlements=$(/usr/bin/codesign -d --entitlements - --xml "$file" 2>/dev/null || true)
		[ -z "$entitlements" ] || fail "$path has entitlements; a release has none"
		if [ "$2" = - ]; then
			printf '%s\n' "$info" | /usr/bin/grep -qx 'Signature=adhoc' || fail "$path is not ad-hoc signed"
		else
			printf '%s\n' "$info" | /usr/bin/grep -q '^Authority=Developer ID Application: ' ||
				fail "$path is not signed with a Developer ID Application certificate"
			printf '%s\n' "$info" | /usr/bin/grep -q '^Timestamp=' || fail "$path has no secure timestamp"
			teams="$teams$(team_of "$file")
"
		fi
	done
	if [ "$2" = - ]; then
		printf '%s' ad-hoc
		return
	fi
	# A Developer ID release must be able to update itself, with the owner's key.
	usable_key "$(update_key_of "$app")" || fail "$app has no Sparkle public key (SUPublicEDKey)"
	unique=$(printf '%s' "$teams" | /usr/bin/sort -u)
	[ "$(printf '%s\n' "$unique" | /usr/bin/grep -c .)" -eq 1 ] || fail "the app's parts are signed by different teams"
	printf '%s' "$unique"
}

# True if $1 is an Ed25519 public key as Sparkle's generate_keys prints it: base64 of exactly 32 bytes. The
# placeholder in tools/release/sparkle-public-key.txt is not.
usable_key() {
	case $1 in
	"" | *[!A-Za-z0-9+/=]*) return 1 ;;
	esac
	[ "${#1}" -eq 44 ] || return 1
	[ "$(printf '%s' "$1" | /usr/bin/base64 -D 2>/dev/null | /usr/bin/wc -c | /usr/bin/tr -d ' ')" = 32 ]
}

# The Sparkle public key in the app at $1's Info.plist ("" if there is none).
update_key_of() {
	/usr/bin/plutil -extract SUPublicEDKey raw -o - "$1/Contents/Info.plist" 2>/dev/null || true
}

# The string field $2 of the JSON object in file $1 ("" if it is missing or not a string).
json_field() {
	/usr/bin/osascript -l JavaScript - "$1" "$2" <<'JS'
ObjC.import('Foundation');
function run(argv) {
  var text = $.NSString.stringWithContentsOfFileEncodingError(argv[0], $.NSUTF8StringEncoding, null);
  if (!text) { return ""; }
  var value = JSON.parse(text.js)[argv[1]];
  return typeof value === "string" ? value : "";
}
JS
}

# Every issue in the notarisation log $1, one per line ("severity path: message"), errors and warnings alike.
# Prints nothing if there is none. A log that cannot be read counts as one issue.
notary_issues() {
	/usr/bin/osascript -l JavaScript - "$1" <<'JS'
ObjC.import('Foundation');
function run(argv) {
  var text = $.NSString.stringWithContentsOfFileEncodingError(argv[0], $.NSUTF8StringEncoding, null);
  if (!text) { return "error: the notarisation log cannot be read"; }
  var log;
  try { log = JSON.parse(text.js); } catch (e) { return "error: the notarisation log is not JSON"; }
  var issues = log.issues || [];
  if (!Array.isArray(issues)) { return "error: the notarisation log's issues are not a list"; }
  return issues.map(function (i) {
    return String(i.severity || "issue") + " " + String(i.path || "") + ": " + String(i.message || "");
  }).join("\n");
}
JS
}
