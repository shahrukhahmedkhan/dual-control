#!/bin/sh
# Dual Control: the one-time agent setup that needs root (D16). The app runs this file from its signed bundle
# through macOS's own admin prompt:
#
#     /bin/sh <bundle>/Contents/Resources/setup-agent.sh <owner> <owner home>
#
# It creates the hidden standard user claude-agent and installs one sudoers rule letting <owner> run sandbox-exec
# as claude-agent. Nothing else. The folders and ACLs are done by the app as the owner, without root.
#
# Rules: absolute tool paths only, no PATH lookups; reads nothing the agent can write; idempotent (what is already
# right is left alone); an existing claude-agent that is an admin, has sudo rights or has another home is never
# "repaired": the script stops and says why. Only one an earlier Set up left unfinished (no home, no password,
# nothing a person would set) is finished; a Set up that stops removes what it made where macOS lets it (D26).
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
	printf 'Dual Control setup: %s\n' "$1" >&2
	exit "$2"
}

# Arguments first, so a bad call fails the same way with or without root.
[ "$#" -eq 2 ] || fail "usage: setup-agent.sh <owner> <owner home>" 2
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
line="$owner ALL=($agent) NOPASSWD: /usr/bin/sandbox-exec"

# --- Rollback ---------------------------------------------------------------------------------------------------
# A Set up that stops must not leave a user behind. Once this run has made (or taken over) the agent record, any
# exit before the end deletes it again, and says so either way. macOS 26 lets only processes with Full Disk Access
# delete a user; the admin prompt has none, so there the record may stay, and the next Set up finishes it.

made=
tmp=
rollback() {
	status=$?
	[ -z "$tmp" ] || /bin/rm -f "$tmp"
	[ -n "$made" ] || exit "$status"
	if out=$(/usr/bin/dscl . -delete "/Users/$agent" 2>&1); then
		printf 'Dual Control setup: removed the unfinished %s again, nothing is left behind.\n' "$agent" >&2
	else
		printf 'Dual Control setup: macOS did not let Set up remove the unfinished %s (%s). Click Set up again: it finishes it.\n' \
			"$agent" "$(printf '%s' "$out" | oneline)" >&2
	fi
	exit "$status"
}
trap rollback EXIT

# Tool output as one line: macOS's admin prompt turns line ends into \r.
oneline() { /usr/bin/tr '\r\n\t' '   ' | /usr/bin/sed -e 's/  */ /g' -e 's/^ //' -e 's/ $//'; }

# sudo's configuration must be valid before anything changes: the check after the rule is installed cannot tell
# whose fault a failure is.
rule_in_place() {
	[ -f "$sudoers" ] && [ ! -L "$sudoers" ] && [ "$(/bin/cat "$sudoers")" = "$line" ] &&
		[ "$(/usr/bin/stat -f %Su:%Sg:%Lp "$sudoers")" = "root:wheel:440" ]
}
if ! rule_in_place && ! check=$(/usr/sbin/visudo -c 2>&1); then
	check=$(printf '%s\n' "$check" | /usr/bin/grep -v 'parsed OK$' | oneline)
	fail "sudo's configuration does not pass visudo -c without Dual Control's rule ($check). Nothing was changed. Fix it with sudo visudo -c, then click Set up again." 5
fi

# --- The agent user ---------------------------------------------------------------------------------------------

# The first value of the agent's attribute $1 (dsAttrTypeStandard:$1 unless $1 names its type), or nothing if it
# has none. What cannot be read stops the script (the caller assigns it first, so set -e applies): an unreadable
# password or home must not look like none.
attr_of() {
	case $1 in
	*:*) key=$1 ;;
	*) key=dsAttrTypeStandard:$1 ;;
	esac
	plist=$(/usr/bin/dscl -plist . -read "/Users/$agent" "$key" 2>/dev/null) || fail "could not read $agent" 1
	printf '%s' "$plist" | /usr/bin/plutil -lint -s - >/dev/null 2>&1 || fail "could not read $1 of $agent" 1
	printf '%s' "$plist" | /usr/bin/plutil -extract "$key.0" raw -o - - 2>/dev/null || :
}

set_attr() {
	out=$(/usr/bin/dscl . -create "/Users/$agent" "$1" "$2" 2>&1) ||
		fail "macOS did not let Set up set $1 of $agent ($(printf '%s' "$out" | oneline))" 1
}

# Everything but the ids, the home last: a record whose home is set is complete.
finish() {
	set_attr RealName "Claude Agent"
	set_attr UserShell /bin/zsh
	# No usable password: nobody can log in as the agent. Dual Control reaches it only through sudoers.
	set_attr Password '*'
	set_attr IsHidden 1
	set_attr NFSHomeDirectory "$agent_home"
	now=$(attr_of NFSHomeDirectory)
	[ "$(/usr/bin/id -u "$agent" 2>/dev/null)" = "$uid" ] && [ "$now" = "$agent_home" ] ||
		fail "$agent could not be created" 1
}

if /usr/bin/id -u "$agent" >/dev/null 2>&1; then
	stop="$agent already exists and"
	fix="Dual Control does not change an existing user. Fix or delete $agent in System Settings > Users & Groups, then click Set up again."
	for group in admin wheel; do
		if /usr/sbin/dseditgroup -o checkmember -m "$agent" "$group" >/dev/null 2>&1; then
			fail "$stop is in the $group group. $fix" 4
		fi
	done
	if /usr/bin/sudo -n -l -U "$agent" 2>/dev/null | /usr/bin/grep -q 'may run the following'; then
		fail "$stop has sudo rights. $fix" 4
	fi
	current=$(attr_of NFSHomeDirectory)
	if [ "$current" = "$agent_home" ]; then
		hidden=$(attr_of dsAttrTypeNative:IsHidden)
		if [ "$hidden" != 1 ]; then
			set_attr IsHidden 1
			say "hid $agent from the login window"
		fi
		say "$agent exists and is a hidden standard user: left as it is"
	else
		[ -z "$current" ] || fail "$stop its home is $current, not $agent_home. $fix" 4
		# No home: an earlier Set up that stopped half-way, if nothing else about it says a person made it.
		uid=$(/usr/bin/id -u "$agent")
		[ "$uid" -ge 501 ] || fail "$stop has the system user id $uid. $fix" 4
		group=$(attr_of PrimaryGroupID)
		[ -z "$group" ] || [ "$group" = 20 ] || fail "$stop its primary group is $group, not staff. $fix" 4
		name=$(attr_of RealName)
		[ -z "$name" ] || [ "$name" = "Claude Agent" ] || fail "$stop has the full name $name. $fix" 4
		shell=$(attr_of UserShell)
		[ -z "$shell" ] || [ "$shell" = /bin/zsh ] || fail "$stop has the shell $shell. $fix" 4
		password=$(attr_of AuthenticationAuthority)
		hash=$(attr_of dsAttrTypeNative:ShadowHashData)
		[ -z "$password$hash" ] || fail "$stop has a password. $fix" 4
		say "found $agent left unfinished by an earlier Set up that stopped (user id $uid, no home): finishing it"
		made=yes
		[ -n "$group" ] || set_attr PrimaryGroupID 20
		finish
		say "finished $agent (user id $uid), hidden, home $agent_home"
	fi
else
	# The lowest free user id from 501, like a user made in System Settings.
	uid=501
	used=$(/usr/bin/dscl . -list /Users UniqueID | /usr/bin/awk '{print $2}')
	while printf '%s\n' "$used" | /usr/bin/grep -qx "$uid"; do uid=$((uid + 1)); done

	made=yes
	out=$(/usr/bin/dscl . -create "/Users/$agent" 2>&1) ||
		fail "macOS did not let Set up create $agent ($(printf '%s' "$out" | oneline))" 1
	# macOS makes the GeneratedUID with the record; macOS 26 refuses to change it once the ids are set.
	guid=$(attr_of GeneratedUID)
	[ -n "$guid" ] || set_attr GeneratedUID "$(/usr/bin/uuidgen)"
	set_attr UniqueID "$uid"
	set_attr PrimaryGroupID 20
	finish
	say "created $agent (user id $uid), hidden, home $agent_home"
fi

# --- The sudoers rule -------------------------------------------------------------------------------------------

if rule_in_place; then
	say "the sudoers rule is in place: left as it is"
else
	tmp=$(/usr/bin/mktemp /private/var/tmp/dualcontrol-sudoers.XXXXXX)
	printf '%s\n' "$line" >"$tmp"
	/usr/sbin/visudo -cqf "$tmp" || fail "the sudoers rule did not pass visudo; nothing was installed" 5
	/usr/bin/install -m 0440 -o root -g wheel "$tmp" "$sudoers"
	if ! /usr/sbin/visudo -cq; then
		/bin/rm -f "$sudoers"
		fail "the sudo configuration was not valid with the rule, so it was removed again" 5
	fi
	say "installed the sudoers rule in $sudoers"
fi

made=
