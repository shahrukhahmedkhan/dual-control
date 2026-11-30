#!/bin/sh
# Dual Control: Uninstall from Terminal (D19), for when the app is broken or gone. Run it as yourself:
#
#     tools/uninstall.sh
#
# It uses the installed app's own dualcontrol-shim and root script (/Applications or ~/Applications), if the app is
# there and its signature verifies; otherwise, in a checkout of the repo, it builds dualcontrol-shim from the
# checkout (needs Xcode or its command line tools). Either way it is the same code as the app's Uninstall… button.
# It lists everything it will remove, asks once, then removes it. sudo asks for your password once, for the root
# part (uninstall-agent.sh). It never touches the repo's files or any project folder's contents.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

say() { printf '%s\n' "$1"; }
fail() {
	printf 'Dual Control uninstall: %s\n' "$1" >&2
	exit 1
}

[ "$(/usr/bin/id -u)" -ne 0 ] || fail "run this as yourself, not with sudo; it asks for your password when it needs it"
here=$(cd "$(/usr/bin/dirname "$0")" && /bin/pwd -P)
repo=$(/usr/bin/dirname "$here")
owner=$(/usr/bin/id -un)
home=$(/usr/bin/dscl . -read "/Users/$owner" NFSHomeDirectory | /usr/bin/awk '{print $2}')
[ -d "$home" ] || fail "your home folder could not be found"

# A running app would make its folders again.
if /usr/bin/pgrep -U "$owner" -x DualControl >/dev/null 2>&1; then
	fail "Dual Control is running. Quit it first (⌘Q), then run this again."
fi

# The installed app's shim and root script, from an app new enough to have Uninstall (D19) and intact.
shim=""
for app in /Applications/DualControl.app "$home/Applications/DualControl.app"; do
	[ -x "$app/Contents/Helpers/dualcontrol-shim" ] && [ -f "$app/Contents/Resources/uninstall-agent.sh" ] || continue
	if /usr/bin/codesign --verify --strict --deep "$app" 2>/dev/null; then
		shim="$app/Contents/Helpers/dualcontrol-shim"
		root_script="$app/Contents/Resources/uninstall-agent.sh"
		say "Using the uninstall helper in $app."
		break
	fi
	say "$app was changed after it was signed; not using it."
done

if [ -z "$shim" ]; then
	root_script="$repo/App/DualControlApp/uninstall-agent.sh"
	[ -f "$root_script" ] ||
		fail "no installed Dual Control app to uninstall with; run this from a checkout of the Dual Control repo"
	say "Building the uninstall helper from $repo (this can take a minute)…"
	(cd "$repo" && /usr/bin/swift build -c release --product dualcontrol-shim >/dev/null) ||
		fail "dualcontrol-shim could not be built; install Xcode or its command line tools first"
	shim="$(cd "$repo" && /usr/bin/swift build -c release --show-bin-path)/dualcontrol-shim"
fi

printf 'Keep the audit logs and session reports (moved to ~/Documents/Dual Control logs)? [Y/n] '
read -r keep
case $keep in
[nN]*) logs=--delete-logs ;;
*) logs=--keep-logs ;;
esac
say ""
"$shim" uninstall plan "$logs"
say ""
printf 'Remove all of this? Type yes to go on: '
read -r answer
if [ "$answer" != yes ]; then
	say "Nothing was changed."
	exit 0
fi

status=0
"$shim" uninstall agent-files || status=1
say "sudo asks for your password once, to remove the sudoers rule and the agent user:"
if root_out=$(/usr/bin/sudo /bin/sh "$root_script" "$owner" "$home"); then
	say "$root_out"
else
	code=$?
	say "$root_out"
	# 4: a claude-agent that Set up did not make. It is left alone; the rest goes on.
	[ "$code" -eq 4 ] || fail "the root part did not finish (status $code). Nothing after it was done; run this again."
	status=1
fi
# The ACL entries after the root part (D29): by then the agent owns nothing in ~/Developer and nothing runs as it.
"$shim" uninstall acls || status=1
"$shim" uninstall finish "$logs" || status=1

say ""
# macOS 26 may refuse to delete the user even here; the root script then names the one command left (D28).
done_line="Done."
case $root_out in
*"Remaining command: "*) done_line="Done, except the step above: run the last \"Remaining command\" above in Terminal." ;;
esac
say "$done_line Quit Claude Desktop with ⌘Q and open it again, then move DualControl.app to the Trash."
exit "$status"
