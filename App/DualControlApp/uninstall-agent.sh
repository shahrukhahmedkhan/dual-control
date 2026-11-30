#!/bin/sh
# Dual Control: the part of Uninstall that needs root (D19). The app runs this file from its signed bundle through
# macOS's own admin prompt, and tools/uninstall.sh runs it from the repo with sudo:
#
#     /bin/sh uninstall-agent.sh <owner> <owner home>
#
# It removes the sudoers rule Set up installed, hands what the agent owns in ~/Developer over to the owner, then
# deletes the hidden user claude-agent, and nothing else. The folders, ACL entries and Claude Desktop's entry are
# removed by the owner, without root. macOS 26 does not let the admin prompt delete a user, but the same dscl command
# in the owner's Terminal works: there the user stays hidden, and the last two lines, "Remaining step: ..." and
# "Remaining command: ...", give the owner that command (D28).
#
# Rules: absolute tool paths only, no PATH lookups; reads nothing the agent can write (~/Developer is walked for
# owners only, once nothing runs as the agent); idempotent (what is already gone is skipped); a claude-agent that is
# an admin, a system user or has another home is never deleted: the script stops and says why.
set -eu
umask 022
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
IFS='
'

agent=claude-agent
sudoers=/etc/sudoers.d/dualcontrol

say() { printf '%s\n' "$1"; }
fail() {
	printf 'Dual Control uninstall: %s\n' "$1" >&2
	exit "$2"
}

# Arguments first, so a bad call fails the same way with or without root.
[ "$#" -eq 2 ] || fail "usage: uninstall-agent.sh <owner> <owner home>" 2
owner=$1
home=$2
case $owner in
'' | -* | *[!a-z0-9_.-]*) fail "the owner name is not a plain short user name" 2 ;;
root | "$agent" | all) fail "the owner cannot be $owner" 2 ;;
esac
[ "${#owner}" -le 32 ] || fail "the owner name is too long" 2
case $home in
/*) ;;
*) fail "the owner's home must be an absolute path" 2 ;;
esac
case $home in
/ | */ | *//* | */./* | */. | */../* | */..) fail "the owner's home must be a plain absolute path" 2 ;;
esac
case $home in
*[[:cntrl:]]*) fail "the owner's home contains control characters" 2 ;;
esac

[ "$(/usr/bin/id -u)" -eq 0 ] || fail "this must run as root; Dual Control starts it through the macOS admin prompt" 3

/usr/bin/id -u "$owner" >/dev/null 2>&1 || fail "there is no user $owner" 2
[ -d "$home" ] && [ ! -L "$home" ] || fail "$home is not a folder" 2
[ "$(/usr/bin/stat -f %Su "$home")" = "$owner" ] || fail "$home does not belong to $owner" 2

agent_home="$home/Developer/.dual-control/agent-home"

# --- The sudoers rule -------------------------------------------------------------------------------------------
# First, so nobody can start anything as the agent while it is removed. The name is Dual Control's own; whatever
# is in it goes.

if [ -e "$sudoers" ] || [ -L "$sudoers" ]; then
	/bin/rm -f "$sudoers"
	say "removed the sudoers rule $sudoers"
else
	say "there is no sudoers rule $sudoers: nothing to remove"
fi
/usr/sbin/visudo -cq || fail "sudo's configuration does not pass visudo -c without Dual Control's rule. Check it with sudo visudo -c." 5

# --- The agent user ---------------------------------------------------------------------------------------------

# Tool output as one line: macOS's admin prompt turns line ends into \r.
oneline() { /usr/bin/tr '\r\n\t' '   ' | /usr/bin/sed -e 's/  */ /g' -e 's/^ //' -e 's/ $//'; }

# The agent's first value of the attribute $1 (its full dscl name), or nothing if it has none; fails if it cannot be
# read.
value_of() {
	plist=$(/usr/bin/dscl -plist . -read "/Users/$agent" "$1" 2>/dev/null) || return 1
	printf '%s' "$plist" | /usr/bin/plutil -lint -s - >/dev/null 2>&1 || return 1
	printf '%s' "$plist" | /usr/bin/plutil -extract "$1.0" raw -o - - 2>/dev/null || :
}

home_of() {
	/usr/bin/dscl -plist . -read "/Users/$1" NFSHomeDirectory 2>/dev/null |
		/usr/bin/plutil -extract "dsAttrTypeStandard:NFSHomeDirectory.0" raw -o - - 2>/dev/null
}

# What the agent owns becomes the owner's (D28, D29): the agent can make folders until its processes end, and the
# owner can neither empty those nor take the agent's ACL entries off what it owns. Only once nothing runs as the
# agent, so nothing can swap a folder for a link meanwhile. Links are never followed (find's default, chmod -h,
# chown -h), the walk stays on one volume, and only what the agent owns changes: a link to a file of root's is not
# the agent's, so it is left alone. While the agent exists, all of ~/Developer, the scope Set up shared ("-user <uid>");
# once it is deleted, only the work area ("-nouser"): anything else there with an unknown owner is not ours.
developer="$home/Developer"
work="$developer/.dual-control"
hand_over() {
	top=$1
	shift
	for folder in "$developer" "$top"; do
		if [ ! -d "$folder" ] || [ -L "$folder" ] || [ "$(/usr/bin/stat -f %Su "$folder")" != "$owner" ]; then
			say "$top is not a plain folder of $owner's, so nothing in it was handed over"
			return 0
		fi
	done
	# Set-user-ID and set-group-ID bits first (D29b): root's chown keeps them, so a setuid program the agent made
	# would run as the owner for anyone. Files and folders only, the same walk; one x per item, to count them.
	cleared=$(/usr/bin/find -x "$top" "$@" \( -type f -o -type d \) -perm +6000 -exec /bin/chmod -h ug-s {} + \
		-exec /usr/bin/printf x \;) ||
		fail "the set-user-ID and set-group-ID bits of what $agent owns in $top could not be cleared, so nothing was handed over. Click Uninstall again." 1
	[ -z "$cleared" ] || say "cleared the set-user-ID and set-group-ID bits on ${#cleared} item(s) $agent owned in $top"
	/usr/bin/find -x "$top" "$@" -exec /usr/sbin/chown -h "$owner" {} + ||
		fail "what $agent owns in $top could not be handed over to $owner. Click Uninstall again." 1
	say "handed what $agent owned in $top over to $owner"
}

if ! /usr/bin/id -u "$agent" >/dev/null 2>&1; then
	say "there is no user $agent: nothing to remove"
	# An earlier Uninstall deleted it but stopped before the work area was removed.
	[ ! -d "$work" ] || hand_over "$work" -nouser
	exit 0
fi

stop="$agent was not deleted: it"
fix="Dual Control deletes only the user its Set up made. Check $agent in System Settings > Users & Groups and delete it there if it is not needed."
uid=$(/usr/bin/id -u "$agent")
[ "$uid" -lt 501 ] && fail "$stop has the system user id $uid. $fix" 4
for group in admin wheel; do
	if /usr/sbin/dseditgroup -o checkmember -m "$agent" "$group" >/dev/null 2>&1; then
		fail "$stop is in the $group group. $fix" 4
	fi
done
current=$(home_of "$agent") || current=
[ "$current" = "$agent_home" ] || fail "$stop has the home ${current:-(not set)}, not $agent_home. $fix" 4

# Nothing may run as the agent once it is gone, or while its files are handed over. Again until none is left: a
# process may fork while a pass runs.
tries=0
while /usr/bin/pgrep -U "$uid" >/dev/null 2>&1; do
	tries=$((tries + 1))
	[ "$tries" -le 10 ] || fail "processes of $agent kept running, so it was not deleted. Click Uninstall again." 1
	/usr/bin/pkill -KILL -U "$uid" >/dev/null 2>&1 || :
	/bin/sleep 1
done
hand_over "$developer" -user "$uid"

# The local node itself, not id: the directory cache may still answer for a moment.
gone() { ! /usr/bin/dscl . -read "/Users/$agent" >/dev/null 2>&1; }
if out=$(/usr/bin/dscl . -delete "/Users/$agent" 2>&1); then
	gone || fail "$agent could not be deleted" 1
	say "deleted the user $agent (user id $uid); its home is removed by Dual Control as you"
	exit 0
fi
refused=$(printf '%s' "$out" | oneline)
# macOS 26 refuses dscl here: the admin prompt may not delete users. sysadminctl is macOS's other way; it can report
# success when it did nothing, so only the record counts. The home is the owner's to remove, as above. macOS 26
# refuses -keepHome ("not available on this system", D30), so there this deletes nothing and the Terminal step is
# what is left; a deletion there was dscl's.
/usr/sbin/sysadminctl -deleteUser "$agent" -keepHome >/dev/null 2>&1 || :
if gone; then
	say "deleted the user $agent (user id $uid) with sysadminctl; its home is removed by Dual Control as you"
	exit 0
fi
# Refused: the sudoers rule is already gone, so nothing can act as the agent through Dual Control, Set up gave it no
# password, and it stays hidden. The same dscl command in the owner's Terminal is allowed (D28); a later Set up
# takes the user over as it is.
say "macOS did not let Uninstall delete $agent ($refused). It stays hidden from the login window."
# A password a person may have added since: what cannot be read counts as one.
if authority=$(value_of dsAttrTypeStandard:AuthenticationAuthority) && hash=$(value_of dsAttrTypeNative:ShadowHashData) &&
	[ -z "$authority$hash" ]; then
	left="Until then it cannot log in or act: it has no password and no sudo rule."
else
	left="It has no sudo rule, but it may have a password: run the command now."
fi
say "Remaining step: delete the user $agent in Terminal (in Applications > Utilities) with the command below. It removes only that user, which Set up made, and asks for your password; if Uninstall had to keep the emptied work area for that user, it then removes that folder with rmdir. $left"
say "Remaining command: sudo dscl . -delete /Users/$agent"
