#!/bin/sh
# Dual Control: the Homebrew cask for a release (D37). Run it yourself, in a plain Terminal, after the GitHub release
# v<version> is published:
#
#     tools/release/make-cask.sh <version>
#
# It writes dist/<version>/dual-control.rb from the notarised, stapled DualControl-<version>.dmg: its SHA-256 and the
# release's download URL. Publish it as Casks/dual-control.rb in the owner's tap (github.com/<owner>/homebrew-tap;
# tools/release/README.md has the commands). Users tap it first (`brew tap <owner>/tap`), then
# `brew install --cask dual-control`: Homebrew refuses a cask from a tap the user has not tapped. The cask installs and quits the app only: the agent user, the sudoers rule and the shared folders
# are removed by the app's own Setup ▸ Uninstall…, which its caveats tell the user to run first.
set -eu
repo=$(cd "$(/usr/bin/dirname "$0")/../.." && /bin/pwd -P)
. "$repo/tools/release/common.sh"

[ $# -eq 1 ] || {
	say "usage: tools/release/make-cask.sh <version>" >&2
	exit 2
}
version=$1
check_version "$version"
out=$(release_dir "$version")
dmg="$out/DualControl-$version.dmg"
cask="$out/dual-control.rb"
[ -f "$dmg" ] || fail "$dmg is missing; run make-dmg.sh and notarize.sh first (tools/release/README.md)"
[ ! -e "$cask" ] || fail "$cask exists; move it away to make it again"

# Only the notarised DMG that is on the release goes into the cask.
/usr/bin/xcrun stapler validate -q "$dmg" || fail "the DMG is not stapled; run tools/release/notarize.sh \"$dmg\" first"
/usr/bin/codesign --verify --strict "$dmg" || fail "the DMG's signature does not verify"
sha=$(/usr/bin/shasum -a 256 "$dmg" | /usr/bin/awk '{print $1}')
printf '%s\n' "$sha" | /usr/bin/grep -Eqx '[0-9a-f]{64}' || fail "shasum printed something unexpected: $sha"

# The release URL comes from the cask's own version, so `brew bump-cask-pr` can update it. The app needs macOS 14 and
# Apple silicon (build-release.sh checks both); `macos: :sonoma` means 14 or newer, and brew style rejects the old
# ">= :sonoma" form. Sparkle updates it (auto_updates), so brew leaves updates to the app.
# `uninstall` only quits the app, and `zap` removes only what the app and macOS keep for it in ~/Library: never the
# work area in ~/Developer or the logs kept in Documents.
{
	say 'cask "dual-control" do'
	say "  version \"$version\""
	say "  sha256 \"$sha\""
	say ''
	say '  url "https://github.com/shahrukhahmedkhan/dual-control/releases/download/v#{version}/DualControl-#{version}.dmg"'
	say '  name "Dual Control"'
	say '  desc "Runs an AI assistant'"'"'s commands as a separate, sandboxed user"'
	say '  homepage "https://github.com/shahrukhahmedkhan/dual-control"'
	say ''
	say '  livecheck do'
	say '    url :url'
	say '    strategy :github_latest'
	say '  end'
	say ''
	say '  auto_updates true'
	say '  depends_on arch: :arm64'
	say '  depends_on macos: :sonoma'
	say ''
	say '  app "DualControl.app"'
	say ''
	say "  uninstall quit: \"$bundle_id\""
	say ''
	say '  zap trash: ['
	say '    "~/Library/Application Support/DualControl",'
	say "    \"~/Library/Caches/$bundle_id\","
	say "    \"~/Library/HTTPStorages/$bundle_id\","
	say "    \"~/Library/Preferences/$bundle_id.plist\","
	say "    \"~/Library/Saved Application State/$bundle_id.savedState\","
	say '  ]'
	say ''
	say '  caveats <<~EOS'
	say '    Before `brew uninstall`, open Dual Control and choose Setup… ▸ Uninstall…'
	say '    It removes the claude-agent user, its permissions and the work area, which brew does not touch.'
	say '  EOS'
	say 'end'
} >"$cask"

say "SHA-256: $sha"
say "Wrote $cask; publish it as Casks/dual-control.rb in the tap (tools/release/README.md)."
say "Users install it in two steps: brew tap shahrukhahmedkhan/tap, then brew install --cask dual-control."
