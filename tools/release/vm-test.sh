#!/bin/sh
# Dual Control: the clean-machine test (D20), the gate for every release. Run it yourself on a Mac with tart
# (brew trust openai/tools && brew install openai/tools/tart); tools/release/vm-test.md has the whole procedure.
#
#     tools/release/vm-test.sh <DualControl-<version>.dmg> <26|27> [--keep]
#
# It clones a fresh macOS VM (Cirrus Labs' vanilla image for that macOS; user admin, password admin), shares the
# DMG's folder with it read-only, installs the DMG the way a download would (quarantined), and times each step
# from opening the app to the first `status` answered through the app's own shim. You do the clicks in the VM
# window and press Enter here after each. Then you uninstall from the app, and it checks that nothing is left.
# The report goes next to the DMG (vm-test-<macos>-<time>.txt). The VM is deleted at the end unless --keep.
set -eu
tart=$(command -v tart || true)
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

say() { printf '%s\n' "$*"; }
fail() {
	printf 'vm-test: %s\n' "$*" >&2
	exit 1
}

[ $# -eq 2 ] || { [ $# -eq 3 ] && [ "$3" = --keep ]; } || {
	say "usage: tools/release/vm-test.sh <DualControl-<version>.dmg> <26|27> [--keep]" >&2
	exit 2
}
[ -n "$tart" ] || fail "tart is not installed (brew trust openai/tools && brew install openai/tools/tart)"
[ -f "$1" ] || fail "$1 is missing"
dmg_dir=$(cd "$(/usr/bin/dirname "$1")" && /bin/pwd -P)
dmg_name=$(/usr/bin/basename "$1")
case $dmg_name in
DualControl-*.dmg) ;;
*) fail "$dmg_name is not a DualControl-<version>.dmg" ;;
esac
case $2 in
26) image=ghcr.io/cirruslabs/macos-tahoe-vanilla:latest ;;
27) image=ghcr.io/cirruslabs/macos-golden-gate-vanilla:latest ;;
*) fail "macOS $2 is not one of 26, 27 (Dual Control needs macOS 26 or newer)" ;;
esac
keep=${3:-}
vm="dual-control-test-$2"
"$tart" list --quiet | /usr/bin/grep -qx "$vm" && fail "a VM named $vm exists; delete it first: tart delete $vm"

work=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/dc-vm-test.XXXXXX")
# SSH's control socket. A Unix socket path has to fit in 104 bytes, and macOS's TMPDIR alone takes about 50. Here
# it is at most 74: this folder's 16, a slash, the 40 of %C, and the 17 ssh adds while it makes the socket.
# mktemp -d makes the folder 0700.
sockets=$(/usr/bin/mktemp -d /tmp/dcvm.XXXXXX)
report="$dmg_dir/vm-test-$2-$(/bin/date +%Y%m%d-%H%M).txt"
cleanup() {
	"$tart" stop "$vm" >/dev/null 2>&1 || true
	[ "$keep" = --keep ] || "$tart" delete "$vm" >/dev/null 2>&1 || true
	/bin/rm -rf "$work" "$sockets"
}
trap cleanup EXIT

log() { say "$*" | /usr/bin/tee -a "$report"; }
now() { /bin/date +%s; }
# Runs a command in the VM as admin, over one SSH connection (the first asks for the password: admin). vm leaves
# this terminal's input alone (the Enter prompts read it); vm_input passes its own input on. ssh's errors are
# shown, its warnings are not (-q would hide both).
vm_input() {
	/usr/bin/ssh -o LogLevel=ERROR -o ControlMaster=auto -o ControlPath="$sockets/%C" -o ControlPersist=60m \
		-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$work/known_hosts" "admin@$ip" "$@"
}
vm() { vm_input "$@" </dev/null; }
# Waits for Enter after a step done by hand, and logs how long it took. With a third argument, the step may be
# skipped: "skip" logs it as skipped with that argument, not as a failure, and sets skipped=1.
by_hand() {
	started=$(now)
	skipped=0
	say ""
	say "In the VM: $1"
	if [ $# -ge 3 ]; then
		printf 'Press Enter here when it is done (or type "skip" and Enter if you skipped it, "fail" if it did not work): '
	else
		printf 'Press Enter here when it is done (or type "fail" and Enter if it did not work): '
	fi
	read -r answer
	took=$(($(now) - started))
	if [ "$answer" = fail ]; then
		log "FAIL  $2 (${took}s, by hand)"
	elif [ "$answer" = skip ] && [ $# -ge 3 ]; then
		skipped=1
		log "skip  $2 ($3)"
	else
		log "ok    $2 (${took}s, by hand)"
	fi
}
# Asks what was seen in the VM and logs the answer as a note.
ask() {
	printf '%s ' "$1"
	read -r answer
	log "note  $2: ${answer:-(no answer)}"
}
# The same, asked again until there is an answer: for a question whose note would otherwise read as a yes.
ask_until() {
	answer=
	while [ -z "$answer" ]; do
		printf '%s ' "$1"
		read -r answer || break
	done
	log "note  $2: ${answer:-(no answer)}"
}

log "Dual Control clean-machine test: $dmg_name on macOS $2 ($image)"
log "started $(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)"
say "Cloning a fresh VM (the first time, this downloads the image)…"
"$tart" clone "$image" "$vm"
"$tart" run "$vm" --dir="release:$dmg_dir:ro" >"$work/tart.log" 2>&1 &
ip=$("$tart" ip "$vm" --wait 300) || fail "the VM got no IP address"
say "The VM is at $ip. Log in over SSH once (password: admin)."
# While the VM starts, its SSH server is not up yet, and ssh tries again for up to 2.5 minutes. Any other error
# stops here, with what ssh said.
tries=0
until vm true 2>"$work/ssh.txt"; do
	tries=$((tries + 1))
	if [ "$tries" -ge 30 ] || ! /usr/bin/grep -Eq \
		'Connection refused|timed out|No route to host|Host is down|Connection reset|Connection closed|kex_exchange_identification' \
		"$work/ssh.txt"; then
		log "FAIL  SSH to the VM (try $tries): $(/usr/bin/tr '\n' ' ' <"$work/ssh.txt")"
		fail "SSH to admin@$ip did not come up. Check that the VM window shows macOS, Remote Login is on in the VM \
(System Settings > General > Sharing), the password is admin, and ssh admin@$ip works from this terminal."
	fi
	/bin/sleep 5
done
log "macOS in the VM: $(vm /usr/bin/sw_vers -productVersion)"

# Claude Desktop is not in the vanilla image. Connect needs its config folder; the first status below goes
# through the app's own shim, as Claude Desktop would run it.
if ! vm '[ -d "$HOME/Library/Application Support/Claude" ]'; then
	printf 'Claude Desktop is not installed in the VM. Make its config folder as a stand-in? [Y/n] '
	read -r answer
	case $answer in
	[nN]*) say "Then install Claude Desktop in the VM and open it once before going on." ;;
	*)
		vm '/bin/mkdir -p "$HOME/Library/Application Support/Claude"'
		log "note  Claude Desktop stand-in: config folder only"
		;;
	esac
fi
vm '/bin/mkdir -p "$HOME/Developer/vm-test"'
# The vanilla images ship /etc/sudoers.d/admin-nopasswd as 0640, which visudo -c refuses; Set up checks visudo -c
# before it changes anything, as on a real Mac, where that file does not exist.
if vm '[ -f /etc/sudoers.d/admin-nopasswd ] && [ "$(/usr/bin/stat -f %Lp /etc/sudoers.d/admin-nopasswd)" != 440 ]'; then
	vm '/usr/bin/sudo -n /bin/chmod 0440 /etc/sudoers.d/admin-nopasswd'
	log "note  the image's /etc/sudoers.d/admin-nopasswd made 0440 (visudo -c refused it)"
fi

# The clock starts at the download.
start=$(now)
vm "/bin/cp '/Volumes/My Shared Files/release/$dmg_name' \"\$HOME/Downloads/\" &&
	/usr/bin/xattr -w com.apple.quarantine \"0081;\$(printf %x \$(/bin/date +%s));Safari;\" \"\$HOME/Downloads/$dmg_name\""
if vm "/usr/sbin/spctl -a -t open --context context:primary-signature -v \"\$HOME/Downloads/$dmg_name\"" \
	>"$work/spctl-dmg.txt" 2>&1; then
	log "ok    Gatekeeper accepts the DMG: $(/usr/bin/grep source= "$work/spctl-dmg.txt" || true)"
else
	log "FAIL  Gatekeeper rejects the DMG: $(/usr/bin/tr '\n' ' ' <"$work/spctl-dmg.txt")"
fi
# Installed the way a person does it: a copy made in Terminal (ditto, cp) stays translocated even in Applications,
# a drag in Finder does not. The copy keeps its quarantine, so the first launch still shows Gatekeeper's prompt.
vm "/usr/bin/open \"\$HOME/Downloads/$dmg_name\""
by_hand "in the DMG's Finder window, drag Dual Control onto Applications. Then eject the DMG (the eject button \
next to it in the Finder sidebar)." "install by drag"
# D29: the window's layout is written without Finder, so only a look at it shows that Finder reads it.
ask_until "Did the DMG window show the light background with the arrow and \"Drag Dual Control onto Applications\", \
the app on the left and Applications on the right, no toolbar? [y/n, or what it showed]" \
	"DMG window as designed? (y/n, or what it showed)"
vm '[ -d /Applications/DualControl.app ]' || fail "/Applications/DualControl.app is not there"
if vm '/usr/bin/xattr -p com.apple.quarantine /Applications/DualControl.app' >"$work/quarantine.txt" 2>&1; then
	log "ok    the installed app is quarantined, as a download is: $(/bin/cat "$work/quarantine.txt")"
else
	log "FAIL  the installed app has no quarantine flag, so Gatekeeper's first-launch prompt is not tested"
fi
if vm "/usr/sbin/spctl -a -vvv -t exec /Applications/DualControl.app" >"$work/spctl-app.txt" 2>&1 &&
	/usr/bin/grep -qx 'source=Notarized Developer ID' "$work/spctl-app.txt"; then
	log "ok    Gatekeeper accepts the app as notarised"
else
	log "FAIL  Gatekeeper: $(/usr/bin/tr '\n' ' ' <"$work/spctl-app.txt")"
fi
launched=$(vm "/bin/date '+%Y-%m-%d %H:%M:%S'")
vm "/usr/bin/open /Applications/DualControl.app"

# Local Network (D33): macOS keeps its answer for each app as a rule in the networkextension preferences. The rule's
# state now and after the Allow step, and what macOS logged about the app, show whether it asked, had already
# decided, or the request never reached it.
local_network() {
	vm_input '/bin/sh -s' 2>&1 <<'RULE' || true
/usr/bin/sudo -n /usr/bin/plutil -p /Library/Preferences/com.apple.networkextension.plist 2>/dev/null | /usr/bin/awk '
	# The archive lists objects by index: the app id is one string; its rule is the dict whose SigningIdentifier
	# points at that index.
	/^    [0-9]+ => "dev\.dualcontrol\.app"$/ { id = $1 }
	/^    [0-9]+ => \{$/ { n = $1; rule[n] = "" }
	/^      "(DenyAll|DenyMulticast)" => / { rule[n] = rule[n] " " $1 "=" $3 }
	/^      "SigningIdentifier" => / { sub(/.*value = /, ""); sub(/\}.*/, ""); owner[$0] = n }
	END {
		if (id == "") { print "no rule for the app"; exit }
		r = owner[id]
		gsub(/"/, "", rule[r])
		print "rule:" (r == "" ? " (none found)" : rule[r])
	}'
RULE
}

by_hand "if macOS asks whether to open Dual Control, click Open. The setup window opens." "first launch"
log "note  Local Network after the first launch, before any click: $(local_network | /usr/bin/tr '\n' ' ')"
by_hand "click Set up… and enter the password (admin) when macOS asks. Wait for step 1 to turn green." "Set up"
by_hand "click Connect Claude Desktop…, then Write the change. Wait for step 2 to turn green." "Connect"
by_hand "click Choose folder… and choose Developer/vm-test in the home folder. Wait for step 3 to turn green." \
	"Choose folder"
by_hand "click Allow Local Network… and allow it when macOS asks." "Local Network"
# It can pass in seconds without macOS asking (the 1.1.1 run took 2 s): say whether it did.
ask "Did macOS show the Local Network prompt? [y/n]" "macOS showed the Local Network prompt (y/n)"
log "note  Local Network after Allow: $(local_network | /usr/bin/tr '\n' ' ')asked=$(vm \
	'/usr/bin/defaults read dev.dualcontrol.app localNetworkAsked' 2>/dev/null || printf 'not set')"
# What the network extension daemons said about the app since it was opened, without the UUID cache's
# retries, and any prompt they showed.
vm "/usr/bin/log show --start '$launched' --style compact --predicate 'subsystem == \"com.apple.networkextension\" \
OR process == \"nehelper\" OR process == \"UserNotificationCenter\"'" >"$work/local-network.txt" 2>&1 || true
/usr/bin/grep -iE 'dualcontrol|prompt|alert|local network' "$work/local-network.txt" |
	/usr/bin/grep -vE 'UUID cache|retry|[Pp]opulat|Cache was|already in the cache|in LaunchServices|using neagent' \
		>"$work/local-network-app.txt" || true
log "note  Local Network log lines about the app: $(/usr/bin/wc -l <"$work/local-network-app.txt" |
	/usr/bin/tr -d ' '), the first 15:"
/usr/bin/head -n 15 "$work/local-network-app.txt" | /usr/bin/cut -c1-300 | /usr/bin/sed 's/^/      /' |
	/usr/bin/tee -a "$report"

# The first status, through the app's shim, the way Claude Desktop starts it.
vm '(
	printf "%s\n" "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"vm-test\",\"version\":\"1\"}}}"
	printf "%s\n" "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"
	printf "%s\n" "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"status\",\"arguments\":{}}}"
	/bin/sleep 5
) | /Applications/DualControl.app/Contents/Helpers/dualcontrol-shim' >"$work/status.txt" 2>&1 || true
total=$(($(now) - start))
if /usr/bin/grep -q 'is running' "$work/status.txt"; then
	log "ok    first status answered: ${total}s from download to status"
else
	log "FAIL  first status: $(/usr/bin/head -c 400 "$work/status.txt")"
fi
vm /Applications/DualControl.app/Contents/Helpers/dualcontrol-shim doctor >"$work/doctor.txt" 2>&1 || true
log "doctor:"
/usr/bin/sed 's/^/      /' "$work/doctor.txt" | /usr/bin/tee -a "$report"

# No appcast is published yet: a clear message that the update feed cannot be reached is expected, not a crash or
# a hang.
by_hand "in the menu bar, click DualControl > Check for Updates… and wait for its answer." "Check for Updates"
ask "What did Check for Updates show?" "Check for Updates showed"

# Every file system call on the work area, by any process, from just before Uninstall until after Quit (D32): if
# the folder is left, the report names who made, held or removed something in it, and the error of each rmdir.
# fs_usage runs as root in the VM, filtered there; nohup and the closed descriptors let this SSH call return.
vm_input '/bin/sh -s' >"$work/trace-start.txt" 2>&1 <<'TRACE' || true
/usr/bin/sudo -n /bin/rm -f /private/tmp/dc-fs_usage.txt
/usr/bin/sudo -n /usr/bin/nohup /bin/sh -c '/usr/bin/fs_usage -w -f pathname 2>&1 |
	/usr/bin/grep --line-buffered -F .dual-control >/private/tmp/dc-fs_usage.txt' </dev/null >/dev/null 2>&1 &
/bin/sleep 2
/usr/bin/pgrep -x fs_usage >/dev/null
TRACE
if vm '/usr/bin/pgrep -x fs_usage' >/dev/null 2>&1; then
	log "note  fs_usage is tracing ~/Developer/.dual-control from here until after Quit"
else
	log "note  fs_usage could not be started: $(/usr/bin/tr '\n' ' ' <"$work/trace-start.txt")"
fi

uninstall_start=$(vm "/bin/date '+%Y-%m-%d %H:%M:%S'")
by_hand "in the setup window click Uninstall…, keep the logs, click Uninstall, enter the password (admin), and \
wait for Done. Do not quit Dual Control yet." "Uninstall"

# D33: macOS refuses to remove a folder above the home of an existing user to a process without Full Disk Access,
# root too. Right after Uninstall: does claude-agent exist, and what did the kernel's sandbox and TCC say about
# rm, rmdir and the app meanwhile?
# id -P prints the user's passwd entry, its home included.
agent_now=$(vm '/usr/bin/id claude-agent 2>&1; /usr/bin/id -P claude-agent 2>&1' | /usr/bin/tr '\n' ' ')
log "note  claude-agent right after Uninstall: $agent_now"
vm "/usr/bin/log show --start '$uninstall_start' --style compact --predicate '(sender == \"Sandbox\" AND \
eventMessage CONTAINS \"deny\") OR (process == \"kernel\" AND eventMessage CONTAINS \"System Policy\") OR \
(process == \"tccd\" AND eventMessage CONTAINS \"AUTHREQ\") OR process == \"sandboxd\"'" >"$work/deny.txt" 2>&1 || true
/usr/bin/grep -E '\.dual-control|[( ]rm[(\[]|rmdir|DualControl|com\.apple\.(rm|rmdir)|identifier=com\.apple\.dscl' \
	"$work/deny.txt" >"$work/deny-app.txt" || true
log "note  sandbox and TCC lines on rm, rmdir, dscl and the app during Uninstall: $(/usr/bin/wc -l <"$work/deny-app.txt" |
	/usr/bin/tr -d ' '), the first 20:"
# The kernel's own denials first ("System Policy: rmdir(…) deny(1) file-write-unlink …"), then TCC's, which name
# the process macOS held responsible.
{
	/usr/bin/grep 'System Policy' "$work/deny-app.txt" || true
	/usr/bin/grep -v 'System Policy' "$work/deny-app.txt" || true
} | /usr/bin/head -n 20 | /usr/bin/cut -c1-400 | /usr/bin/sed 's/^/      /' | /usr/bin/tee -a "$report"
if vm '[ -d "$HOME/Developer/.dual-control" ]'; then
	log "note  ~/Developer/.dual-control is there after Uninstall, holding: $(vm '/bin/ls -A "$HOME/Developer/.dual-control"' |
		/usr/bin/tr '\n' ' ')"
fi

# macOS 26 does not let the admin prompt delete a user, but the owner's Terminal may: Uninstall then keeps
# claude-agent hidden and shows one command with a Copy button (D28); since D33 it removes the emptied work area
# right after the user. The owner runs it by hand, as a person would, pasting it with the VM's own clipboard (the
# host's does not reach the VM, and nothing is typed there, D40). He may skip it: then nothing runs in its place.
skipped=0
if vm /usr/bin/id claude-agent >/dev/null 2>&1; then
	log "note  claude-agent is still there after Uninstall: macOS did not let it delete the user"
	hidden=$(vm "/usr/bin/dscl . -list /Users IsHidden | /usr/bin/awk '\$1 == \"claude-agent\" { print \$2 }'" \
		2>/dev/null) || hidden=
	if [ "$hidden" = 1 ]; then
		log "ok    the left claude-agent is hidden"
	else
		log "FAIL  the left claude-agent is not hidden (IsHidden: ${hidden:-none})"
	fi
	by_hand "open Terminal (Applications > Utilities). For the command under the remaining step in the \
uninstall view, click Copy in Dual Control, then Cmd+V in the VM's Terminal, press Return and enter the password \
(admin). If macOS asks whether Terminal may administer this Mac, allow it (that is for deleting the user)." \
		"delete claude-agent with the copied command" "not run, so claude-agent and the work area may be left"
fi
# Over SSH (sshd has Full Disk Access), only for what is still left: earlier, it would remove the folder and hide
# whether the copied command does. A skipped command is not done over SSH in its place.
if [ "$skipped" = 1 ]; then
	if vm '[ -d "$HOME/Developer/.dual-control" ]'; then
		log "note  ~/Developer/.dual-control is still there: the copied command was skipped, not removed over SSH in its place"
	fi
elif vm '[ -d "$HOME/Developer/.dual-control" ]'; then
	ssh_rmdir=$(vm '/bin/rmdir "$HOME/Developer/.dual-control" 2>&1; echo "status $?"' | /usr/bin/tr '\n' ' ')
	log "FAIL  ~/Developer/.dual-control was still there after Uninstall and the command; rmdir over SSH: $ssh_rmdir"
fi

by_hand "click Quit Dual Control." "Quit Dual Control"
if vm '/usr/bin/pgrep -x DualControl' >/dev/null 2>&1; then
	log "FAIL  Quit Dual Control left the app running"
	by_hand "quit Dual Control with ⌘Q." "quit by hand"
else
	log "ok    Quit Dual Control quit the app"
fi
# The app's settings, 3 s after Quit: by then its last removal, after the exit, has run (D42). Which keys are there
# and when the file last changed, so a run where they come back names what wrote them, and when: here, or later.
/bin/sleep 3
vm_input '/bin/sh -s' >"$work/prefs.txt" 2>&1 <<'PREFS' || true
if /usr/bin/defaults read dev.dualcontrol.app >/dev/null 2>&1; then
	keys=$(/usr/bin/defaults read dev.dualcontrol.app | /usr/bin/sed -nE 's/^    ("([^"]*)"|([^ "]+)) = .*/\2\3/p')
	printf '%s\n' "${keys:-no keys}"
	/usr/bin/stat -f '(file changed %Sm)' "$HOME/Library/Preferences/dev.dualcontrol.app.plist" 2>/dev/null
else
	printf 'none\n'
fi
PREFS
log "note  the app's preferences 3 s after Quit: $(/usr/bin/tr '\n' ' ' <"$work/prefs.txt")"
# The trace ends here. Which processes touched the work area (most calls first), and its last 80 lines: the end of
# Uninstall's rm and rmdir, and anything after them.
vm_input '/bin/sh -s' >"$work/trace.txt" 2>&1 <<'TRACE' || true
/usr/bin/sudo -n /usr/bin/pkill -x fs_usage
/bin/sleep 1
trace=/private/tmp/dc-fs_usage.txt
if [ -f "$trace" ]; then
	printf 'lines %s\n' "$(/usr/bin/wc -l <"$trace" | /usr/bin/tr -d ' ')"
	printf 'processes (calls, name):\n'
	/usr/bin/awk '{ print $NF }' "$trace" | /usr/bin/sed 's/\.[0-9]*$//' | /usr/bin/sort | /usr/bin/uniq -c |
		/usr/bin/sort -rn | /usr/bin/head -n 20 | /usr/bin/sed 's/^ */  /'
	printf 'the last 80 lines:\n'
	/usr/bin/tail -n 80 "$trace" | /usr/bin/sed 's/^/  /'
else
	printf 'no trace file\n'
fi
TRACE
log "note  fs_usage on ~/Developer/.dual-control from Uninstall to Quit:"
/usr/bin/sed 's/^/      /' "$work/trace.txt" | /usr/bin/tee -a "$report"
by_hand "move DualControl.app from Applications to the Trash." "app to the Trash"
# The app must never need or ask for Full Disk Access. Which apps macOS lists for it, and what TCC said about the
# app, for the record (sshd has Full Disk Access, so this can read it).
vm_input '/bin/sh -s' >"$work/fda.txt" 2>&1 <<'FDA' || true
/usr/bin/sudo -n /usr/bin/sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" \
	"select client || '|' || auth_value from access where service = 'kTCCServiceSystemPolicyAllFiles'"
FDA
log "note  Full Disk Access list (client|auth): $(/usr/bin/tr '\n' ' ' <"$work/fda.txt")"
# All of TCC's lines: the one naming the service of a request does not name the app, only its msgID does (D29).
vm_input '/bin/sh -s' >"$work/tcc.txt" 2>&1 <<'TCC' || true
/usr/bin/log show --last 60m --style compact --predicate 'subsystem == "com.apple.TCC"'
TCC
log "note  TCC log lines naming the app: $(/usr/bin/grep -ci dualcontrol "$work/tcc.txt" || true), the first 5:"
/usr/bin/grep -i dualcontrol "$work/tcc.txt" | /usr/bin/head -n 5 | /usr/bin/sed 's/^/      /' | /usr/bin/tee -a "$report"
# Each request about the app: its service, whether it was only a preflight (a check that never shows a prompt), and
# who asked (the app itself, or syspolicyd for Gatekeeper).
log "note  TCC requests about the app (msgID, service, preflight, requested by):"
for id in $(/usr/bin/grep -i dualcontrol "$work/tcc.txt" | /usr/bin/sed -n 's/.*msgID=\([0-9.]*\).*/\1/p' |
	/usr/bin/sort -u | /usr/bin/head -n 20); do
	lines=$(/usr/bin/grep -F "msgID=$id," "$work/tcc.txt" || true)
	service=$(printf '%s\n' "$lines" | /usr/bin/sed -n 's/.*service=\(kTCCService[A-Za-z]*\).*/\1/p' | /usr/bin/head -n 1)
	preflight=$(printf '%s\n' "$lines" | /usr/bin/sed -n 's/.*preflight=\([a-z]*\).*/\1/p' | /usr/bin/head -n 1)
	by=$(printf '%s\n' "$lines" | /usr/bin/sed -n 's/.*requesting={TCCDProcess: identifier=\([^,]*\),.*/\1/p' |
		/usr/bin/head -n 1)
	log "      $id ${service:-(no service line)} preflight=${preflight:-?} ${by:-(unknown)}"
done

# Nothing Set up or the app made is left (UninstallGuide lists them); the kept logs are in Documents.
vm_input '/bin/sh -s' >"$work/left.txt" 2>&1 <<'CHECK' || true
left() { printf 'LEFT  %s\n' "$1"; }
/usr/bin/id claude-agent >/dev/null 2>&1 && left "the claude-agent user"
/usr/bin/dscl . -list /Users | /usr/bin/grep -qx claude-agent && left "the claude-agent record"
[ -e "$(/usr/bin/dirname "$HOME")/Deleted Users" ] && left "the Deleted Users folder"
/usr/bin/pgrep -x DualControl >/dev/null 2>&1 && left "a running DualControl"
[ -e /etc/sudoers.d/dualcontrol ] && left "/etc/sudoers.d/dualcontrol"
if [ -e "$HOME/Developer/.dual-control" ] && [ -z "$(/usr/bin/sudo -n /bin/ls -A "$HOME/Developer/.dual-control" 2>&1)" ]; then
	left "~/Developer/.dual-control (empty)"
elif [ -e "$HOME/Developer/.dual-control" ]; then
	# What is in it, with owners, flags and ACL entries; as root too, for what the owner cannot read (D30).
	left "~/Developer/.dual-control, with (sudo ls -laeOR, the first 60 lines):"
	/usr/bin/sudo -n /bin/ls -laeOR "$HOME/Developer/.dual-control" 2>&1 | /usr/bin/head -n 60 | /usr/bin/sed 's/^/        /'
fi
for folder in "$HOME/Library/Application Support/"DualControl*; do
	[ -e "$folder" ] && left "$folder"
done
[ -e "$HOME/.local/bin/dualcontrol-shim" ] && left "~/.local/bin/dualcontrol-shim"
[ -e "$HOME/Library/Logs/Claude/mcp-server-dual-control.log" ] && left "the MCP server log"
config="$HOME/Library/Application Support/Claude/claude_desktop_config.json"
[ -f "$config" ] && /usr/bin/grep -q '"dual-control"' "$config" && left "dual-control in Claude Desktop's config"
# The VM had no ACLs in Developer, and a deleted user's entries show a UUID instead of the name: any entry is left.
# Which items carry one, with their first entry, the first 20 (D29).
acl=$(/usr/bin/find "$HOME/Developer" -exec /bin/ls -lde {} + 2>/dev/null | /usr/bin/awk '
	/^ [0-9]+: / { if (item != "") print item "  " $0; item = ""; next }
	{ item = $0; for (i = 1; i <= 8; i++) sub(/^[^ ]+ +/, "", item) }')
if [ -n "$acl" ]; then
	left "ACL entries in ~/Developer, on $(printf '%s\n' "$acl" | /usr/bin/wc -l | /usr/bin/tr -d ' ') item(s), the first 20:"
	printf '%s\n' "$acl" | /usr/bin/head -n 20 | /usr/bin/sed 's/^/        /'
fi
# The app's preferences are left only if a key is (D43): macOS 27 can keep the file with no keys after `defaults
# delete`, which `defaults read` still reads (as `{}`), and that is noted, not failed. Which keys, and when the file
# last changed (D42).
prefs_plist="$HOME/Library/Preferences/dev.dualcontrol.app.plist"
prefs_keys=$(/usr/bin/defaults read dev.dualcontrol.app 2>/dev/null |
	/usr/bin/sed -nE 's/^    ("([^"]*)"|([^ "]+)) = .*/\2\3/p' | /usr/bin/tr '\n' ' ')
if [ -n "$prefs_keys" ] || /usr/bin/defaults export dev.dualcontrol.app - 2>/dev/null | /usr/bin/grep -q '<key>'; then
	left "the app's preferences: ${prefs_keys:-(keys not listed) }$(/usr/bin/stat -f '(file changed %Sm)' "$prefs_plist" 2>/dev/null)"
elif [ -e "$prefs_plist" ]; then
	printf 'note  %s\n' "the app's preferences file is there with no keys $(/usr/bin/stat -f \
		'(file changed %Sm)' "$prefs_plist" 2>/dev/null)"
fi
[ -d /Applications/DualControl.app ] && left "/Applications/DualControl.app (not yet in the Trash)"
# Projects stay: the session folder must still be there.
[ -d "$HOME/Developer/vm-test" ] || left "~/Developer/vm-test is gone (a project folder must stay)"
printf 'kept  %s\n' "$(/bin/ls "$HOME/Documents/Dual Control logs" 2>/dev/null | /usr/bin/wc -l | /usr/bin/tr -d ' ') item(s) in Documents/Dual Control logs"
# What the Uninstall window showed, which the app saves there when something was left (D30).
for saved in "$HOME/Documents/Dual Control logs/Uninstall "*.txt; do
	[ -f "$saved" ] || continue
	printf 'kept  %s:\n' "${saved##*/}"
	/usr/bin/sed 's/^/        /' "$saved"
done
CHECK
# A skipped copied command leaves what only it removes: the user, its record and the emptied work area. They are
# recorded as skipped, not as left; a work area that still holds something stays LEFT.
if [ "$skipped" = 1 ]; then
	/usr/bin/sed -E \
		's/^LEFT  (the claude-agent user|the claude-agent record|~\/Developer\/\.dual-control \(empty\))$/skip  \1 (the copied command was skipped)/' \
		"$work/left.txt" >"$work/left-skip.txt"
	/bin/mv "$work/left-skip.txt" "$work/left.txt"
fi
if /usr/bin/grep -q '^LEFT' "$work/left.txt"; then
	log "FAIL  uninstall left something:"
else
	log "ok    uninstall left nothing"
fi
/usr/bin/sed 's/^/      /' "$work/left.txt" | /usr/bin/tee -a "$report"

say ""
say "Report: $report"
/usr/bin/grep -q '^FAIL' "$report" && exit 1
exit 0
