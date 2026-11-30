# Clean-machine test

Before a release goes out, its DMG is installed on a fresh macOS VM for each supported version: 14, 15, 26 and 27.
The run goes from download to the first `status`, timed, and then uninstalls. It checks the first-launch path a
new user takes: Gatekeeper, the admin prompt, the Local Network prompt (15 and newer) and Connect. It also checks
that uninstalling leaves nothing behind. The maintainer runs it on their own Mac.

## Needs

- Apple silicon and [tart](https://tart.run): `brew trust openai/tools && brew install openai/tools/tart`.
- About 30 GB free per macOS version. Cirrus Labs' vanilla images are downloaded once and cloned for each run.
- The notarised DMG from `tools/release/README.md`.

## Run

```sh
tools/release/vm-test.sh dist/<version>/DualControl-<version>.dmg 14
tools/release/vm-test.sh dist/<version>/DualControl-<version>.dmg 15
tools/release/vm-test.sh dist/<version>/DualControl-<version>.dmg 26
tools/release/vm-test.sh dist/<version>/DualControl-<version>.dmg 27
```

Each run:

1. Clones a fresh VM (`ghcr.io/cirruslabs/macos-<name>-vanilla`, user `admin`, password `admin`) and starts it with
   the DMG's folder shared read-only. Log in over SSH once with the password `admin`. Until the VM's SSH server
   is up, the script tries again for up to 2.5 minutes. Any other SSH error stops the run with ssh's own message.
2. Asks whether to make Claude Desktop's config folder as a stand-in, because the image has no Claude Desktop. Say
   no if you install Claude Desktop in the VM yourself, before the clock starts.
3. **Starts the clock.** It copies the DMG into Downloads with a quarantine flag, as a browser would, and checks it
   with Gatekeeper. It opens the DMG. You drag Dual Control onto Applications in Finder and eject the DMG, then
   say whether the DMG window looked as designed (the background with the arrow, the app left, Applications right,
   no toolbar); the answer is logged. A copy
   made in Terminal would run translocated even in /Applications; a Finder drag does not. The script then checks
   that the app is still quarantined and that Gatekeeper accepts it (`source=Notarized Developer ID`), and opens it.
   Beforehand it sets the image's own `/etc/sudoers.d/admin-nopasswd` to mode 0440. The vanilla images ship it as
   0640, which `visudo -c` refuses, and Set up stops when `visudo -c` fails.
4. You do each step in the VM window and press Enter in the terminal after it. Type `fail` instead if it did not
   work. The steps are: first launch, Set up (password `admin`), Connect Claude Desktop, Choose folder
   (`~/Developer/vm-test`) and, on 15, 26 and 27, Allow Local Network. After Local Network it asks whether macOS
   showed its prompt (y/n) and logs the answer, the app's Local Network rule in macOS's networkextension
   preferences (after the first launch and after Allow: none, or its DenyAll and DenyMulticast), the app's
   `localNetworkAsked` setting, and what the network extension daemons logged about the app since its launch.
5. Sends `status` through the app's own shim, as Claude Desktop starts it. **The clock stops** when it answers.
   Then it runs `doctor`.
6. You click **DualControl ▸ Check for Updates…** and type what it showed; it is logged. No appcast is published
   yet, so a clear message that the update feed can't be reached is expected, not a crash or a hang.
7. You uninstall from the setup window (keep the logs) and wait for Done. If `claude-agent` is still there
   (macOS 26 does not let the password prompt delete a user), the script checks that it is still hidden, and you
   click **Copy** next to the command in the uninstall view (the `sudo dscl . -delete` of that one user, then
   `rmdir ~/Developer/.dual-control`), paste it into Terminal in the VM and enter the password. Just before
   that, the script logs whether `claude-agent` exists, the kernel's and TCC's lines on `rm`, `rmdir`, `dscl` and the
   app during Uninstall, and asks you to run `rmdir ~/Developer/.dual-control; echo $?` in the VM's Terminal and type
   the number. A folder still there after the command is a FAIL, and the script then tries `rmdir` over SSH (sshd
   has Full Disk Access) and logs what it said. Then you click **Quit Dual Control**; the
   script checks that the app quit. Then you move it to the Trash. From just before Uninstall until after Quit,
   `fs_usage` runs as root in the VM, filtered to `.dual-control`; the report lists the processes that touched the
   work area and the trace's last 80 lines, so a folder that is left names who was in it.
8. Records macOS's Full Disk Access list and TCC's log lines for the app (the app must never need Full Disk
   Access), with each request's service, whether it was only a preflight, and who asked, then checks that nothing
   is left. That covers the agent user and its record, a Deleted Users folder,
   the sudoers rule, `~/Developer/.dual-control` (if it is there, its contents as root, with owners, flags and ACL
   entries), the app's support folders and preferences,
   `~/.local/bin/dualcontrol-shim`, the MCP log, the `dual-control` entry in Claude Desktop's config, any ACL entry
   under `~/Developer` (the items that carry one are listed, the first 20), a running or installed app, and that `~/Developer/vm-test` is still there. The kept logs
   should be in `~/Documents/Dual Control logs`; when Uninstall stopped or left something, the app saves its window
   there as `Uninstall <time>.txt`, and the report copies it.

The report goes next to the DMG (`vm-test-<macos>-<time>.txt`), with one `ok` or `FAIL` line per step and the
times. The script exits 1 if any line is `FAIL`. The VM is deleted at the end; pass `--keep` to keep it for a look.

## Pass

- No `FAIL` line on 14, 15, 26 or 27.
- Download to first `status` in about 90 seconds of clicking, not counting the VM's start.
- `doctor` shows no problem. Its notes (Python, GitHub CLI) are fine.

Put the four reports in the release's log entry.
