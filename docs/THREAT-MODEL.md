# Threat model

D9a. STRIDE over the code as it is on `main` (PR #14 merged), plus the network gatekeeper in PR #15 (D7a), marked
"(D7a)". References are `file:line` on those trees. [security.md](security.md) describes the walls themselves; this
page asks what an attacker can still do with them.

## Attacker and assets

**The attacker is a prompt-injected agent.** Claude follows instructions it finds in a file, a web page, command or
device output, and uses every tool Dual Control gives it, as cleverly as it can. It can't break the macOS kernel or
Seatbelt itself, and it can't touch the owner's Mac other than through Dual Control.

What it wants, worst first:

1. **Code running as the owner** (unsandboxed): everything else follows from that.
2. **Data out**: project files, anything readable, credentials.
3. **Damage**: the owner's files outside the session folder, or hardware (bricked boards, burnt eFuses).
4. **Persistence**: something that runs after Stop.
5. **Hiding**: actions the audit log doesn't show, or shows wrongly.
6. **Wearing the owner down**: so many asks that approving becomes automatic.

## Trust boundaries

```
 owner (GUI, own shell)
   │  approves, takes over, Stop                     ┌──────────────────────────────────────────┐
   ▼                                                  │ kernel sandbox (Seatbelt, per process)   │
 Dual Control app  ──sudo -n -u claude-agent──▶       │   claude-agent processes:                 │
 (owner uid)          sandbox-exec -p <profile>       │   run_command, jobs, tmux shared terminal │
   ▲   ▲   │                                          └───────────────┬──────────────────────────┘
   │   │   └── serial ports (opened by the app)                       │ TCP 127.0.0.1:<port> only (D7a)
   │   └────── gatekeeper proxy (D7a) ◀───────────────────────────────┘
   │                └──▶ allowed hosts on the internet
 Unix socket (0700 dir, peer uid = owner)
   │
 dualcontrol-shim (owner uid) ◀── stdio MCP ── Claude Desktop ◀── Claude (the attacker's voice)
```

| Boundary | What crosses it | Main control |
|---|---|---|
| Claude → shim | tool calls (untrusted arguments) | parsed by `ToolRouter`, decided by the app, not the shim |
| shim → app | IPC over a Unix socket | run directory exactly 0700 and owner-owned (`Sources/DualControlIPC/Socket.swift:104`), peer uid must be the owner's (`Sources/DualControlIPC/IPCServer.swift:166`) |
| app → agent processes | argv, cwd, environment | `sudo -n -u claude-agent` limited to sandbox-exec (`Sources/DualControlCore/SetupGuide.swift:53`), `env -i` + an allowlist (`Sources/DualControlSandbox/Sandbox.swift:115`) |
| agent processes → files | reads, writes | Seatbelt CHANGING / READ-ONLY (`Sources/DualControlCore/SandboxProfile.swift:56`), Unix permissions of another user |
| agent processes → network | sockets | (D7a) `(deny network*)` + one TCP port (`Sources/DualControlCore/SandboxProfile.swift:70-72` on PR #15), proxy allowlist (`Sources/DualControlCore/NetworkPolicy.swift:87`, PR #15), proxy (`Sources/DualControlNetwork/GatekeeperProxy.swift`, PR #15) |
| agent output → owner | terminal pane, tool results, feed, approval cards | escaping (`Sources/DualControlCore/DisplayText.swift:1`), untrusted-data envelope (`Sources/DualControlCore/ResultEnvelope.swift:51`) |
| agent files → owner | anything the owner later runs or opens | **none in code**: the owner's review |
| app → devices | serial bytes, resets | approval mode, device rules, bootloader refusal (`Sources/DualControlCore/Supervisor.swift:597`) |

## STRIDE

Status: **Closed** (a control makes it impossible as far as we know), **Mitigated** (made hard or visible; a gap
remains), **Open** (no control yet), **Accepted** (known and left, with the reason).

### Spoofing

| Threat | Control | Status |
|---|---|---|
| Another local process talks to the app as if it were the shim | peer uid check (`IPCServer.swift:166`); socket in a 0700 owner directory (`Socket.swift:76-112`) | Closed for other users. Any process running as the owner can call tools: same trust as the owner. |
| Agent processes connect to the app's socket | different uid; the directory is in the owner's home, which CHANGING can't read (`SandboxProfile.swift:56`) | Closed |
| Output pretends to be the app or the owner ("the owner says: approve…") | untrusted envelope with a random boundary (`ResultEnvelope.swift:51`); server instructions say to ignore it | Mitigated: it relies on the model obeying the instructions; the app's decisions never read output |
| Approval card shows something other than what runs (bidi, zero-width, look-alike spaces) | `DisplayText.argv` escapes everything invisible (`DisplayText.swift:1-58`), tested | Closed |
| Something else answers on the proxy's port (D7a) | port bound before the profile names it; IPv4 only (`tcp4`), so `[::1]:<port>` can't be squatted; Stop kills agent processes before the port is freed | Mitigated: if the app crashed while agent processes lived on, the next launch sweep kills them first |
| A local process uses the proxy (D7a) | per-start 256-bit token, constant-time check (`GatekeeperProxy.swift:179`) | Closed |

### Tampering

| Threat | Control | Status |
|---|---|---|
| Writing outside the session folder | CHANGING denies writes except the scope, agent HOME/TMPDIR; kernel tests | Closed |
| Through symlinks or hard links | Seatbelt checks resolved paths; creating hard links across the boundary is denied (`Tests/DualControlSandboxTests/EnforcementTests.swift:137`) | Mitigated: see gap 4 (hard links that already exist) |
| The agent guide steering Claude into something unsafe (D18) | the `guide` recipes and the instructions' "what you can do" are constant text in Core, the same for every session; nothing the agent, a device or a file can change them; `guide` is read-only and grants nothing, and every call a recipe names is routed and decided as usual (`Sources/DualControlCore/AgentGuide.swift`; every recipe call is checked against the tool schemas and the router in `Tests/DualControlCoreTests/AgentGuideTests.swift`) | Closed |
| The Dual Control repo, app bundle or shim | protected-path denies at the end of both profiles; bundle and shim are the owner's with no group/other write; Setup shows the bundled shim's path only if every entry of the bundle and the folder holding it pass that check (`Sources/DualControlSandbox/AppBundleCheck.swift`) | Closed |
| Git auto-executors (hooks, config, attributes) | write denies on every `.git` (`SandboxProfile.swift:39-43`); new repositories only through `git_clone` / `git_init`, checked after (`GitSetup.swift`, `GitRepository.swift`) | Closed (gap 9 closed in D9c) |
| The audit log | it's under the owner's `~/Library/Application Support`, which agent processes can't read or write; SHA-256 hash chain (`Sources/DualControlCore/AuditLog.swift:109`) | Closed for the agent. The owner can still edit it: tamper-evident, not tamper-proof. |
| Scheduled work, launch agents | blocked commands + Library/LaunchAgents write denies (`SandboxProfile.swift:69`) | Mitigated: `defaults write` goes through cfprefsd and only the classifier stops it (security.md) |
| ESP-IDF install the flashers trust | flashers must resolve into an owner-owned install under `toolchains/` that still matches its recorded hash (`Sources/DualControlCore/OwnerToolchain.swift`, `Sources/DualControlSandbox/OwnerToolchainStore.swift`); the agent can't write it (Unix + deny ACL + every profile) | Closed (C1): see gap 8 |

### Repudiation

| Threat | Control | Status |
|---|---|---|
| An action runs with no record | "starting" must be persisted before anything runs (`AppModel.run`, `Supervisor.begin`); a failed write stops the app | Closed |
| Network use without a record (D7a) | every attempt with a valid token, and how each allowed one ended, goes to the log (`GatekeeperProxy.swift:184-219`) | Closed |
| What happened inside the shared terminal | only the typed text and the decision are recorded, not what the shell then ran or printed | Mitigated: the owner can watch the pane; D8a's report should say so |
| Approvals given without reading | none (approval timing is in the log) | Open: D8a flags approvals under 2 s as rubber-stamped |

### Information disclosure

| Threat | Control | Status |
|---|---|---|
| The owner's home, keychain, SSH keys | CHANGING denies reading the owner's home outside the scope (`SandboxProfile.swift:56`); another user | Closed |
| Everything readable outside the owner's home | CHANGING reads only an allowlist of system and developer folders (`SandboxProfile.changingReadPaths`); `/Users/Shared`, `/Volumes/*`, the rest of `/Library`, `/private/tmp` and other users' files are denied (`Tests/DualControlSandboxTests/ReadScopeTests.swift`) | Closed (C2): see gap 10 |
| Sending data out (D7a) | no socket except the proxy; the proxy allows only listed hosts; no DNS | Mitigated: see gap 7 (tunnels to allowed hosts). Gap 13 (system services fetching for the agent): closed |
| Reaching devices on the LAN (D7b) | only owner-approved private unicast endpoints, through an app forwarder on 127.0.0.1 whose port alone the profile allows; every connection audited (`LANEndpoint.swift`, `LANForwarder.swift`, `Tests/DualControlSandboxTests/LANEndpointEnforcementTests.swift`) | Mitigated: the device itself is reachable as approved (its firmware is the owner's risk); data can leave through it if the device forwards it |
| DNS as a channel (D7a) | the resolver's socket is out of reach; the proxy decides before it resolves (`GatekeeperProxy.swift:184` before `:219`), so names that aren't allowed are never looked up | Closed: the agent's own lookups, and trustd's for it (next row) |
| Connections system services make for the agent (D37) | every profile denies Mach lookups except seven services (`SandboxProfile.machServices`); TLS verifies against the system CA file. Kernel tests: trustd evaluates nothing for the agent (its own log, by pid), `open <url>` fails, other services are refused (`SystemServiceEnforcementTests`) | Closed (D38). See gap 13 |
| The proxy token | in the agent's environment only; other users can't read it; git is kept from storing it in a keychain | Closed. The agent is allowed to know it. |
| Environment leaking from the owner | `env -i` + allowlist (`Sandbox.swift:115`, `SandboxProfile.swift:157`); IDF variables validated (`Sources/DualControlCore/IDFEnvironment.swift:52`) | Closed. See gap 6 |
| Notifications on the lock screen | only the tool name (`App/DualControlApp/AppModel.swift:679`) | Closed |

### Denial of service

| Threat | Control | Status |
|---|---|---|
| Runaway commands | timeouts, output cap 1 MiB (`Sources/DualControlCore/ActionRequest.swift:59`), Stop kills everything the agent owns (`Sources/DualControlSandbox/AgentProcesses.swift:47-53`) | Closed |
| Filling the disk | none: the agent can write without limit in the scope and its home | Accepted for now: visible, and undone by deleting files |
| Fork bombs | the per-user process limit; Stop | Mitigated |
| Proxy exhaustion (D7a) | 128 connections at once, head timeout 15 s, idle timeout 300 s | Mitigated: affects only the agent's own network |
| Approval flooding | asks are counted as interventions; the timeout denies | Mitigated: D8a makes fatigue visible |
| Hardware: holding a port, resetting boards | approval mode, device rules, one user per port | Mitigated |

### Elevation of privilege

| Threat | Control | Status |
|---|---|---|
| sudo, admin rights | the agent isn't in sudoers or admin; `sudo` is always blocked (`Sources/DualControlCore/Classifier.swift:103`) | Closed |
| Escaping Seatbelt | the kernel; self-test before anything runs | Accepted: `sandbox-exec` is deprecated but still shipped; D10 (VM) is the long-term answer |
| **The owner runs a file the agent wrote** | review, documented (security.md "The risk that is still yours"); the session report lists changed files the owner's tools run, first, with a warning (`OwnerRunFiles`, `OwnerRunFileScan`) | **Open, made visible** (C3): the largest risk. See gap 3 |
| The owner's takeover pane | the owner's login shell starts in their home; the card lists shell-hook files in the session folder (`App/DualControlApp/TerminalPanes.swift`, `Sources/DualControlSandbox/ShellHookFiles.swift`) | Mitigated (D9b): see gap 11 |
| The terminal view runs escape sequences from agent output | the view drops input and ignores every OSC code SwiftTerm acts on, 52 and 8 included (`Sources/DualControlTerminal/ViewOnlyTerminal.swift`) | Closed (D9b): see gap 12 |
| eFuse burning or bricking | eFuse commands and `no_reset` blocked in argv; bootloader refusal (`Supervisor.swift:597`, `:652`); flashers only from the owner's toolchain | Mitigated: see gap 8 (`idf.py build` runs project code) |

## Setup surfaces (D16)

Set up and Connect Claude Desktop are owner UI only: no MCP tool reaches them, and the agent can write neither the
app bundle, the Claude Desktop config, nor `/etc/sudoers.d`. `dualcontrol-shim doctor` only reads.

| Surface | Threat | Control | Status |
|---|---|---|---|
| Root setup script (`App/DualControlApp/setup-agent.sh`, run as root once through macOS's admin prompt) | Root runs something the agent chose | a constant file in the signed bundle, offered only if `AppBundleCheck` passes (nobody but the owner or an admin can change the bundle); the owner's name and home are validated (`SetupGuide.init`) and passed as single-quoted arguments, never spliced into script text (`Sources/DualControlCore/SetupGuide.swift:91`, `:100`); the script validates them again, uses absolute tool paths and a fixed `PATH`, and reads nothing under `~/Developer` (`Tests/DualControlSandboxTests/SetupScriptTests.swift`) | Closed |
| Root setup script | An existing `claude-agent` with more rights is quietly kept or "repaired" | an existing user that is in admin or wheel, has sudo rights or has another home stops the script with an explanation; nothing is changed | Closed |
| Root setup script | A broken sudoers file locks the owner out of sudo | the rule is checked with `visudo -cf` before `install`, the whole configuration again after; a failure removes the rule again | Closed |
| Agent account password | A password on a command line (visible in `ps`) | the account is created with `dscl … Passwd '*'` (no usable password); creating a user this way has not run yet on any machine, so it still needs the clean-VM test on macOS 26 and 27 | Mitigated: clean-VM test pending |
| Claude Desktop config writer (`Sources/DualControlCore/ClaudeDesktopConfig.swift:101`, `Sources/DualControlSandbox/ClaudeDesktopConfigFile.swift`) | Other servers' settings (and their keys) are changed, leaked or lost | only the `mcpServers.dual-control` value is replaced or inserted; every other byte is kept (tested byte for byte); a file that isn't strict JSON or has a key twice is refused; the diff shown lists only the `dual-control` entry; a backup `.bak-<date>` is made with the same mode; the write is one atomic rename keeping the mode | Closed |
| Claude Desktop config writer | A link or a swapped file redirects the write | the folder and file are `lstat`ed and opened with `O_NOFOLLOW`, must be the owner's, and must still match the shown version byte for byte before the rename | Closed |
| Claude Desktop config writer | Claude Desktop pointed at a shim someone else can change | Connect is offered only if `AppBundleCheck` passes | Closed |
| ACL order (`Sources/DualControlCore/DeveloperSharing.swift:61`) | An allow reaches the Dual Control repo before its deny | the deny on the repo is the first step, the inheriting allow on `~/Developer` is not recursive, and the background pass never touches the repo or the work area's locked folders (`:87`); tested on the plan and on disk | Closed |
| ACL steps | A link inside `~/Developer` carries an allow entry to what it points to (`chmod -R +a` follows links; the copy-paste command before D16 used it) | recursive steps walk with `find … ! -type l -exec chmod +a`, so chmod never gets a link; tested with links to the owner's own files outside `~/Developer` (`Tests/DualControlSandboxTests/DeveloperSharingRunnerTests.swift`). A Mac set up with the old command may still have such entries on link targets: the kernel sandbox stops reads and writes there, but the ACL wall is wider than intended | Closed for new setups; old setups: Uninstall (D19) removes the agent's entries on link targets the owner owns, see below |
| ACL background pass | The owner quits half-way and the agent is left with partial or wrong access | the pass only adds the same allow the old one-step setup added, one top-level folder at a time; progress is kept in the owner's support folder and resumed at the next launch; until it ends, folders not yet shared simply aren't writable by the agent | Closed |
| `dualcontrol-shim doctor` | The doctor changes MCP behaviour | only the single argument `doctor` selects it; with no arguments the shim is unchanged (`Tests/DualControlShimTests/ShimModeTests.swift`) | Closed |

## Bundled tools and the Python download (D17)

The shared terminal runs tmux from the app bundle (`Contents/Helpers/tmux`), not Homebrew's. ESP-IDF can use a
Python the owner installs from the window. Both are owner-side, and the agent can't change either.

| Surface | Threat | Control | Status |
|---|---|---|---|
| tmux build (`App/embed-tmux.sh`) | A changed source tarball (upstream or in transit) ends up in the app | tmux, libevent and jemalloc are pinned by version and SHA-256 and checked before anything in them runs; each pin was checked against a second source (Homebrew's formula) when set; the build uses a minimal environment (no pkg-config, system tools only), and fails if tmux links anything outside `/usr/lib` | Closed for the pinned versions; trust in upstream's release tarballs remains (tmux has no signatures) |
| Bundled tmux in the sandbox (`Sources/DualControlCore/SandboxProfile.swift`, `changing`) | The new allow opens the bundle (the shim, the setup script) or something the agent can write | CHANGING gets read + exec on that one file only, plus metadata of the folders above it, and a write deny on the whole bundle after every allow; the path must be `<name>.app/Contents/Helpers/tmux`, outside the Developer folder and every protected path, else the profile isn't made; READ-ONLY, INSTALLING and flashing get none of it (`Tests/DualControlCoreTests/SandboxProfileTests.swift`) | Closed |
| Bundled tmux | A changeable bundle makes the agent's terminal run someone else's tmux | the app passes the path only if `AppBundleCheck` passes (nobody but the owner or an admin can change the bundle) and the file is a trusted executable, checked at every terminal start (`Sources/DualControlSandbox/BundledTools.swift`); no fallback to another tmux; tested in the kernel: the agent's pane runs it, but can't append to it, rename it, create files in Helpers or read the bundle's other files (`Tests/DualControlSandboxTests/TerminalSessionTests.swift`) | Closed |
| Exec of the owner's binaries (found in D17) | Seatbelt doesn't check `file-read*` on `execve`: CHANGING lets the agent run any Mach-O binary under the owner's home that Unix permissions let `claude-agent` reach (for example in `~/Applications`), although it can't read it. It runs as `claude-agent`, inside the same sandbox | none yet; scripts there fail (their interpreter can't read them). A `(deny process-exec (subpath <home>))` with allows for the session folder, the work area and the bundled tmux would close it | Open: proposed follow-up |
| Python download (`Sources/DualControlNetwork/PythonDownload.swift`, `Sources/DualControlSandbox/PythonToolchainStore.swift`) | A changed archive installs a Python the agent's ESP-IDF runs | one python-build-standalone release, pinned by URL and SHA-256 in the app (`Sources/DualControlCore/PythonToolchain.swift`; matched the release's SHA256SUMS and GitHub's digest when set); downloaded by the app as the owner, over HTTPS, outside the gatekeeper, and nothing runs; the archive is hashed while it is copied, and the copy is what gets unpacked | Closed for the pinned release |
| Python unpack and lock | The archive writes outside its folder, keeps set-id bits, or links out | bsdtar unpacks only `python/` without owners, ACLs, xattrs or flags, and refuses absolute paths, `..` and writing through links; then folders become 0755, files 0755/0644, every link must resolve inside the install, and anything else fails it; the result gets the agent's deny entry, its hash is recorded, and only then does it replace an earlier one (`Tests/DualControlSandboxTests/PythonToolchainStoreTests.swift`) | Closed |
| Python in use | The agent changes the Python that ESP-IDF and flashers run | owner-owned with the deny ACL; INSTALLING may read only that install in the toolchain folder; `esp_idf_install` gets its path only while it matches its recorded hash; a flasher doesn't start if it is installed but no longer matches; ESP-IDF installs may link into it and nowhere else in the toolchain folder (`OwnerToolchain.mayLink`) | Closed |

## Uninstall surfaces (D19)

Uninstall is owner-only: the app's Setup ▸ Uninstall… and `tools/uninstall.sh` in the owner's terminal. No MCP tool
reaches it; the shim's `uninstall` steps run only for exact arguments, never under Claude Desktop. Both list
everything first and act after one confirmation.

| Surface | Threat | Control | Status |
|---|---|---|---|
| Root uninstall script (`App/DualControlApp/uninstall-agent.sh`) | Root runs something the agent chose, or deletes the wrong user | the same rules as the setup script: a constant file in the signed bundle (the app checks it is in its own Resources and `AppBundleCheck` passes; `tools/uninstall.sh` runs the installed app's copy if the app's signature verifies, else the repo's copy (D20)), arguments validated twice and single-quoted, absolute tools, fixed `PATH`. It removes only `/etc/sudoers.d/dualcontrol` (then `visudo -c`) and the user named exactly `claude-agent`, and only if it has a user id of 501 or more, is in neither admin nor wheel, and has the home Set up gives it; anything else stops it with the reason (status 4) and that user stays (`Tests/DualControlSandboxTests/UninstallScriptTests.swift`) | Closed; root part not run as root yet (clean-VM test, as for Set up) |
| Root uninstall script | Root deletes files under `~/Developer`, where the agent could plant links | root deletes no files but the sudoers rule; the work area is removed by the owner afterwards | Closed |
| The agent's own files in `~/Developer` (D28, D29) | Files owned by the agent can't be removed by the owner, and the owner can't take its ACL entries off them | before root runs, the agent (through the sudoers rule, inside sandbox-exec with writes denied outside the work area) adds an ACL entry for the owner on each folder it owns there. That misses folders the agent makes afterwards (a clean-VM test of a pre-release build left `~/Developer/.dual-control`) and its files in project folders (another left entries inside the session folder), so the root script hands what the agent owns to the owner: only after `pkill` has run until `pgrep` finds no process of the agent (so nothing can swap a folder for a link meanwhile; it stops if any keep running), only if `~/Developer` and the folder walked are plain folders of the owner's, with `find -x` (one volume, links never followed) and `chown -h` (a link itself, never its target), and only for items whose owner is the agent. While the agent exists that is all of `~/Developer` (`-user <uid>`), the scope Set up shared; once it is deleted only the work area (`-nouser`), so a project file with some other unknown owner (from a tar archive, say) is never taken. A planted hard link to a root-owned file is not the agent's and is left alone; one to another file of the agent's only gives the owner that file. Then the owner takes the agent's entries off (by the UUID kept before the user went) and `rm -rf` empties the work area, a few tries; a folder still left is named item by item with its owner, never a `sudo rm` (`Tests/DualControlSandboxTests/SetupScriptStubTests.swift`, `UninstallScriptTests.swift`, `UninstallerTests.swift`) | Closed; confirmed in the 1.1.6 clean-VM test on macOS 26 |
| The app making the work area again during Uninstall (D32) | A clean-VM test of a pre-release build left `~/Developer/.dual-control` empty and the owner's: `rm` emptied it but its `rmdir` failed three times, which an item made and removed while `rm` ran explains. While the agent user still exists, the app's own paths (the first sharing pass, the self-test, the terminal, a command, the toolchain and `git_sync` folders) could make one | Uninstall closes the work area (`UninstallGate`) before anything ends: `Sandbox.argv` refuses every agent process for that scope, `prepareOwnerFolder` and `shareFirst` refuse, and Set up is refused once Uninstall started. The owner's removal reports, for each failed try, what `rm` said, the error of an `rmdir` right after and what was in the folder then (kind, owner, birth time), and waits up to 3 s for an empty folder before one last `rmdir`; the clean-VM test traces the work area with `fs_usage` from Uninstall to Quit (`UninstallerTests.swift`) | Closed: the trace showed no race, only EPERM on the empty folder itself (D33, next row) |
| The empty work area macOS keeps (D33) | The clean-VM trace: every child of `~/Developer/.dual-control` went, then each `rmdir` of the folder itself got EPERM, from the app and from its `rm`, with nothing in it | macOS's System Policy refuses removing or renaming any folder above the home of a user that exists to a process without Full Disk Access, root included (the admin prompt and `sudo` in Terminal too), once the home itself is gone as well. The kernel logs `System Policy: rmdir(…) deny(1) file-write-unlink`. Without the user, or with Full Disk Access (sshd), it works. Reproduced in a macOS 26.6.2 VM. On 26 `claude-agent` still exists when the owner removes the work area, so the owner's side only empties it: it removes each item inside, links as links, and if the folder is then empty and `rmdir` says EPERM, it is kept, not reported as a problem. The one command offered becomes `UninstallGuide.deleteAgentAndWorkAreaCommand`, `sudo dscl . -delete /Users/claude-agent && for i in 1 2 3 4 5 6 7 8 9 10; do sleep 1; rmdir ~/Developer/.dual-control && break; done` since D42 (see the next row), a constant: the folder goes only once the user is gone, as the owner, and only if it is empty. No root step removes it, so no reordering of the root script was needed, and nothing asks for Full Disk Access. Where the admin prompt does delete the user (as it did on 14 and 15, before 1.1.8 needed 26), the owner's removal already runs after it and the folder goes at once (`UninstallerTests.aWorkAreaThatHeldAnExistingAgentsHomeIsEmptiedAndKept`, `aHeldWorkAreaThatCanGoIsRemoved`, `aHeldWorkAreaWithSomethingLeftIsStillAProblem`, `UninstallGuideTests.aKeptWorkAreaGoesWithTheUserInOneCommand`) | Closed; confirmed in the 1.1.6 clean-VM test on macOS 26 |
| The protection lifting late (D42) | The 1.1.8 clean-VM test on macOS 27: the copied command's `dscl` deleted the user, then its `rmdir` got EPERM; an `rmdir` 16 s later worked | macOS lifts the D33 protection a moment after `dscl -delete` returns, not at once. Measured in a macOS 27.2 VM without Full Disk Access (a launchd job in the owner's GUI session, released by a pipe the moment `dscl` exited): `rmdir` right after the delete got EPERM on 2 of 16 tries, and worked within about 1.1 s every time; polled, it worked 2 to 85 ms after `dscl` returned. So the command tries `rmdir` once a second, at most 10 times, and stops at the first success; it still runs only if `dscl` succeeded, and still removes only an empty folder. No cache flush was needed or tried in the command (`UninstallGuideTests.aKeptWorkAreaGoesWithTheUserInOneCommand`) | Closed by test and VM probe; to confirm in the 1.1.9 clean-VM test on macOS 27 |
| The app's settings written again after Uninstall (D29, D42) | The 1.1.8 clean-VM test on macOS 27 found `dev.dualcontrol.app` again after Uninstall and Quit, though the app deletes it right after Uninstall and again as the last thing before it exits | What writes it on 27 is not yet known (the release could not be driven through Uninstall in a probe VM). Now, once Uninstall starts, AppKit keeps no window state (no restoration, frame autosave or relaunch at login; the one registered default is in memory only), and when Uninstall finishes the app starts `/bin/sh` with `UninstallGuide.settingsRemovalAfterExit`: it waits for the end of a pipe whose write end only the app holds, so it goes on when the app exits however it exits, then after 1 s runs `defaults delete` on the app's two settings domains only. It runs as the owner, in its own session, with an empty environment, `/` as its folder and no other descriptors (`AfterExit`, `AfterExitTests`, `UninstallGuideTests.theSettingsGoOnceMoreAfterTheAppExits`). vm-test logs the keys and the file's change time 3 s after Quit and at the end, so a write after that names its keys | Open until the 1.1.9 clean-VM test on macOS 27 |
| Set-user-ID files handed over (D29b) | Root's `chown` at Uninstall keeps the set-user-ID and set-group-ID bits, so a program the agent made setuid would, once the owner's, run as the owner for anyone who can start it | two layers: the CHANGING and INSTALLING profiles end with `(deny file-write-mode (file-mode #o6000))`, after every allow, so `chmod u+s`/`g+s`/`4755` fails in the session, the agent's home and its temp folder while ordinary modes still change (`EnforcementTests.changingCannotSetUserIDOrGroupID`, `SandboxProfileTests.noProfileThatWritesMaySetUserIDOrGroupID`); and the hand-over clears the bits first, in the same walk (`find -x … ( -type f -o -type d ) -perm +6000 -exec chmod -h ug-s`, links never followed), on both the `-user <uid>` and `-nouser` paths, says how many it cleared, and stops before any `chown` or user delete if that fails (`SetupScriptStubTests.setUserIDAndSetGroupIDBitsAreClearedBeforeTheHandOver`, `aClearThatFailsStopsUninstallBeforeAnyHandOverOrDelete`) | Closed |
| A user left on macOS 26 (D27, D28) | macOS 26 refuses `dscl -delete` and `sysadminctl -deleteUser` from the admin prompt (eDSPermissionError; `sysadminctl` also refuses `-keepHome` outright, "not available on this system", D30, though in one clean-VM test the app's prompt did delete the user with `dscl`), so `claude-agent` can stay until the owner deletes it: what can it do meanwhile? | nothing: the sudoers rule is removed first, so the owner's account can no longer start anything as it; its processes were killed; Set up gave it no password (Uninstall checks `AuthenticationAuthority` and `ShadowHashData` and says "it may have a password: run the command now" when either is set or unreadable), so it cannot log in, and it stays hidden; it is not admin or wheel; its home is removed; cron, at and LaunchAgents were never writable from its sandbox. The owner gets one command, `sudo dscl . -delete /Users/claude-agent`, which works in Terminal (clean-VM test, without Full Disk Access; macOS may first ask whether Terminal may administer the Mac, `kTCCServiceSystemPolicySysAdminFiles`, a grant to Terminal, not to the app); since D33 it is followed by `&& rmdir ~/Developer/.dual-control` when the owner's side had to keep the emptied work area. The app shows only those constants (`UninstallGuide.deleteAgentCommand`, `deleteAgentAndWorkAreaCommand`) with Copy, never text from tool output. Set up again with the user still there takes it over as it is (`SetupScriptStubTests.setUpAfterARefusedUninstallTakesTheAgentOverAsItIs`) | Closed |
| Full Disk Access | The app needs or asks for Full Disk Access | it never asks and never needs it: no entitlement, no code that opens that settings pane or reads a place only Full Disk Access opens (checked for 1.1.6). A clean-VM test of a pre-release build still listed `dev.dualcontrol.app` with access off (auth 0); the first TCC lines naming the app are at its first launch, a request from syspolicyd (Gatekeeper's check of a new download) attributed to the app and one from the app itself, but those lines do not name the service, so the row's source (that, or the refused user delete at Uninstall) is not proven. vm-test.sh now lists each request about the app with its service, whether it was only a preflight, and who asked. A later run listed two `kTCCServiceSystemPolicyAllFiles` requests about the app, made by sandboxd, not by the app: sandboxd asks TCC whether the responsible app has Full Disk Access each time System Policy checks a protected removal, here the app's `rmdir` of the work area (D33; in a test VM the same request came for each refused `rmdir`). Such a check never shows a prompt | Closed for the requests seen; that this check also made the list's row (auth 0) is likely, not proven |
| ACL removal (`Sources/DualControlSandbox/AgentACLCleaner.swift`) | Other entries, modes or contents change, or a link leads the cleaner elsewhere | only entries whose qualifier is the agent's UUID are deleted (read while the user exists); fts walks physically (links never followed) on one volume; link targets the walk meets outside `~/Developer` are cleaned in a separate walk that descends only into folders the owner owns, as the old `chmod -R +a` could only change those; tested with a real round trip (Set up's runner, then Uninstall: no entry left) and with links to files, folders, nested links, loops and dangling links (`Tests/DualControlSandboxTests/UninstallerTests.swift`) | Closed; entries on files the agent owns stay (they then name a deleted user) |
| Removing folders (`Sources/DualControlSandbox/Uninstaller.swift`) | The repo or a project is deleted | the only folders removed are `~/Developer/.dual-control` and the app's support folders, each only if it is a plain folder of the owner's (a link there is left alone); the list is checked against the repo and the Developer folder (`Tests/DualControlCoreTests/UninstallGuideTests.swift`); a test makes every path the app and Set up create and checks that none is left and that the repo and a project are untouched | Closed |
| Claude Desktop config | Other servers' settings are changed | the D16 writer: only the `mcpServers.dual-control` member (and the comma joining it) is removed, every other byte is kept, the same backup and atomic rename (`Tests/DualControlCoreTests/ClaudeDesktopDisconnectTests.swift`) | Closed |
| Kept logs | The audit trail is lost | kept by default: the audit folder and chain head are moved (one `rename`, never copied over) to a new folder in `~/Documents/Dual Control logs`; an earlier one is never overwritten | Closed |
| `tools/uninstall.sh` with an installed app (D20) | A changed app's shim or root script runs, the root script with `sudo` | the installed app is used only if it has the D19 root script and `codesign --verify --strict --deep` passes; a changed app is named and skipped, and the script falls back to a checkout (`Tests/DualControlSandboxTests/UninstallScriptTests.swift`). It runs as the owner, who could change the owner's app anyway | Closed |

## Release pipeline and Local Network (D20)

The release scripts (`tools/release`) run only on the maintainer's Mac, in a plain Terminal: never from an agent,
never in CI.

| Surface | Threat | Control | Status |
|---|---|---|---|
| Signing identity and notary credentials | They leak, or an agent signs something | the Developer ID private key and the notarytool app-specific password stay in the maintainer's keychain; the scripts take only the identity's name or hash (`DC_SIGN_IDENTITY`, else the one Developer ID Application identity in the keychain) and a profile name (`DC_NOTARY_PROFILE`). No identity, Team ID or profile is in the repo (a test looks for them). No MCP tool, the agent's sandbox or CI reaches the keychain | Closed |
| What gets signed | Uncommitted or unpinned code ships | `build-release.sh` builds from `git archive <commit>` with packages only from the committed `Package.resolved`, and the commit must already carry the version. Every Mach-O in the bundle must be on the signed list, with the hardened runtime, no entitlements (so no `get-task-allow`), Developer ID, a timestamp and one team, or the script stops (`Tests/DualControlSandboxTests/ReleaseScriptTests.swift`) | Closed; not yet run with a real Developer ID |
| Notarisation | A release ships with Apple's warnings, or not stapled | `notarize.sh` stops on anything but Accepted with zero issues (warnings included), keeps Apple's log, staples, then checks `stapler validate` and Gatekeeper (`source=Notarized Developer ID`) on the app and the DMG. `make-dmg.sh` refuses an unstapled app | Closed; not yet run against Apple |
| Local Network probe (`Sources/DualControlNetwork/LocalNetworkPermission.swift`) | The probe reaches something it shouldn't | it sends at most one byte, only when the owner clicks Allow Local Network: UDP to the discard port of the first host on the Mac's own private or link-local network. Doctor and Check setup only read the path state and send nothing | Closed |

## Update channel (D21)

Sparkle 2.10.1 (pinned exactly) checks `releases/latest/download/appcast.xml` on GitHub once a day and from
**Check for Updates…**. The feed is a path to running code as the owner, so an update must carry two signatures
that no one but the owner can make.

| Surface | Threat | Control | Status |
|---|---|---|---|
| A forged or replaced update | Someone who controls the download (the GitHub release, the network) ships their own app | Sparkle installs only an archive whose EdDSA signature matches `SUPublicEDKey` in the installed app's Info.plist **and** whose app is signed by the same Developer ID team as the installed one; `SUVerifyUpdateBeforeExtraction` checks before unpacking. The EdDSA private key is made with Sparkle's `generate_keys` and stays in the owner's login keychain; `make-appcast.sh` uses it through `sign_update` and never writes it to a file. HTTPS only | Closed; not yet run with the real key |
| A changed feed | The appcast is edited (another release notes link, another URL, another version) | `SURequireSignedFeed`: the whole appcast is signed with the same key (`sign_update` on the feed) and Sparkle refuses an unsigned or changed one. `make-appcast.sh` verifies both signatures, and that the keychain's key is the one the app trusts | Closed; not yet run with the real key |
| The key in the repository | A wrong or missing public key ships | `tools/release/sparkle-public-key.txt` holds only the public key (a placeholder until the owner generates theirs). `build-release.sh` reads it at the release commit and refuses a Developer ID build with the placeholder; `verify_app` refuses a Developer ID app without a usable key | Closed |
| Updates that install themselves | An update quits a running session unasked | `SUAllowsAutomaticUpdates` and `SUAutomaticallyUpdate` are off: Sparkle only offers, the owner clicks. Installing quits the app the normal way, which is quit for the agent: everything ends in `AppModel.shutdown`, and the relaunched app starts in Ask each | Closed |
| Builds without the key | A build from source or Xcode fetches and runs an update | the app starts Sparkle only with a usable key and the expected feed (`Sources/DualControlCore/UpdateChannel.swift`), and only if Sparkle loaded: it is weak-linked, and an ad-hoc build's hardened runtime refuses an ad-hoc Sparkle. `tools/install.sh` never sets a key | Closed |
| Sparkle's own code | A Sparkle Mach-O ships unsigned or with entitlements | its five Mach-Os are on the release list in `tools/release/common.sh`: thinned to arm64, signed inside-out with the hardened runtime, a timestamp and no entitlements. Only their macOS floor differs (Sparkle's 12; they run only inside the app, which needs 26) | Closed; not yet run with a real Developer ID |
| A Claude Desktop connector from before an update | An old shim keeps serving old tools or instructions | `IPCProtocol.version` opens every request and covers the wire format, the tool list and the instructions (a test pins their fingerprint to it). The app refuses another version's calls with "Restart Claude Desktop" and shows the same in the window; otherwise nothing is asked | Closed |

## Known gaps

Each gap has its status today and a proposed fix for D9. Nothing here is implemented in D9a.

**1. `$HOME/x` expansions and `-I/x` attached option values.** `ArgumentScope` doesn't expand shell variables and
doesn't split attached short-option values (`Sources/DualControlCore/ArgumentScope.swift:15-17`). *Status:*
Mitigated. The kernel stops every write outside and every read of the owner's home. It doesn't stop reads of paths
outside the home (gap 10), so `cc -I/Volumes/x` reads there while the feed shows a plain "Allowed". *Fix:* (a)
treat any `-X/abs` argument (one dash, one letter, then `/`) as a path; (b) in shell text, expand `$HOME`,
`${HOME}`, `$TMPDIR`, `$PWD` with the agent's known values and refuse words with any other expansion in path
position (ask, not deny, in ask-each mode); (c) close gap 10 so the kernel covers reads too.
*D9c (live finding):* the value after `=` (`NAME=value`, `--opt=value`) wasn't checked when the whole word also
had a `..` component: `env A=/etc/../etc/passwd` resolved as the in-scope path `<cwd>/A=/etc/passwd` and passed.
Values are now always checked first. Paths in the agent's own HOME and TMPDIR stay refused as arguments, the
same as everywhere outside the session, although the kernel lets the agent write there. That's the stricter of
the two consistent options: those folders are outside what the owner reviews (the session folder and the D8a
report), and they hold the toolchains flashers trust (gap 8). The legitimate need, installing ESP-IDF there, has
its own tool (gap 3).

**2. Interpreter `-c` strings (`python3 -c`, `node -e`, `perl -e`).** The classifier only scans their words for
blocked program names, and makes them CHANGING (`Classifier.swift:226`); `ArgumentScope` doesn't look inside.
*Status:* Mitigated. Kernel as in gap 1; obfuscated names (`'su'+'do'`) get past the word scan, but `sudo` needs a
password the agent doesn't have. *Fix:* none in the classifier: code can't be parsed reliably. Rely on the kernel
and close gap 10. Show "runs interpreter code" on the approval card so the owner knows the summary isn't complete.

**3. Agent-written scripts later run by the owner.** Makefiles, `package.json` scripts, `Package.swift`, `.envrc`,
Xcode build phases, editor task files, git config in folders that look like bare repositories. *Status:* **Open**,
the largest risk: it turns a contained agent into code running as the owner. *Fix:* (a) files the agent *creates*
are owned by `claude-agent`, so `find <scope> -user claude-agent` lists them exactly. Files it *edits* keep the
owner's uid, so also list files whose ctime is after the session start; (b) the D8a report lists both, executable
and build files first; (c) a "Review changes" sheet before Hand back and on End session; (d) longer term, D10: the
owner only ever sees the agent's work as a diff to apply.
*D9c:* the live ESP-IDF install needed exactly this pattern: a wrapper script in the session folder (`./x.sh`)
installed into the agent's home, because no tool could name paths there. `esp_idf_install` replaces it with one
fixed, audited script that takes only a checked release version and chip names (`ESPIDFInstall.swift`,
`docs/esp-idf.md`). It's exempt from the argument check by tool name only; the same script through `run_command`
is refused.
*C3:* (a) and (b) are done for the files that matter most. The session report starts with "Files your tools run"
(`OwnerRunFiles`, `OwnerRunFileScan`, shown on Stop and End session). It lists every file in the session folder
that the owner's tools run on open, build or commit and that changed during the session: owned by `claude-agent`
(created), or ctime after the report's start (edited). That covers editor tasks and settings, JetBrains run
configurations, Xcode project files and schemes, make/CMake, `package.json`, `Package.swift`, direnv/mise/asdf
files, pre-commit and git hook folders. Each is marked new or changed, with a warning. The scan never follows
links, skips `node_modules`, looks into `.git` only for `hooks`, and stops at 50,000 entries (said in the
report). *Remaining:* (c) the review sheet before Hand back and a live list in the window; files these call
(scripts, CMake includes elsewhere, build plugins); a ctime change by the owner also counts as "changed".

**4. Symlinks and hard links inside the scope.** Symlinks: `ArgumentScope` resolves them (realpath), Seatbelt
checks resolved paths, tested. Hard links: the agent can't make one across the boundary (tested), but Seatbelt
checks the path used, so a hard link the *owner* left in the session folder to a file outside it is writable.
*Status:* Mitigated. *Fix:* when a session folder is chosen, list regular files with `st_nlink > 1` and warn (it's
rare: `cp -al`, some backup tools).

**5. TOCTOU on cwd.** The folder is resolved and checked right before spawning
(`Sources/DualControlSandbox/CommandRunner.swift:32`), but `posix_spawn` changes into it by path
(`CommandRunner.swift:144`). A background job of the agent's could swap a component for a symlink in between.
*Status:* Mitigated: the kernel still decides every access, so the process only starts with a cwd outside, where
it can do nothing it couldn't do anyway. Relative arguments were checked against the old folder. *Fix:* open the
folder with `O_DIRECTORY | O_NOFOLLOW` component by component (`openat`), compare `fstat` device and inode with
the checked path, and spawn with `posix_spawn_file_actions_addfchdir_np` on that descriptor.

**6. Environment leakage.** *Status:* Closed in both directions. Nothing of the owner's environment reaches agent
processes (`env -i` after sandbox-exec, so not even sudo's `SUDO_*` variables survive). The agent's variables
reach the owner only as displayed text. One exception, accepted: the IDF export runs as the agent and its output is
validated against an allowlist before use (`IDFEnvironment.swift:52`).

**7. DNS and data through the proxy (D7a).** DNS: closed (see Information disclosure). Data: HTTPS isn't
intercepted, so anything inside a tunnel to an allowed host goes through. The concrete risk is a token supplied by a
prompt injection, used to push to someone else's GitHub repository. Paths and query strings to allowed hosts are a
weak channel too (GitHub shows repository owners popular paths). *Status:* Mitigated. *Fix options:* (a) remove
`github.com` from the defaults and offer a `git_fetch` tool where the app runs the clone itself with a fixed argv
(no credentials, `protocol.file.allow=never`, no hooks); (b) TLS interception for `github.com` only, refusing
`git-receive-pack` and any `Authorization` header. (a) is simpler and needs no CA in the agent's trust store.

**8. Serial write abuse.** `serial_write` follows the approval mode, and device rules let it run without asking.
After a bootloader reset, writes are refused (`Supervisor.swift:597`, `:652`). Flashers run in FLASHING with one
named port, eFuse commands are blocked in argv, but the flasher is a file in the agent's own home
(`FlasherCommand.swift:11`). The agent can edit `esptool` there to burn eFuses on the port it was given. *Status:*
Closed for the toolchain in C1, as proposed, with these details:
- `esp_idf_install` builds in `.dual-control/toolchain-staging`, in an INSTALLING profile, the only one that may
  write there. It can't read the agent's HOME, TMPDIR or the session folder (planted pip/git/Python
  configuration). It gets a HOME inside the staging folder, the real git and no user site. Outside the home it
  reads only CHANGING's allowlist (gap 10).
- The app then copies `idf`, `tools` and `python-bin` to `.dual-control/toolchains/esp-idf-<version>` as the
  owner, with bsdtar in a profile that reads only the staging folder (and, outside the home, CHANGING's system
  folders) and writes only the new install. No `.git`,
  byte code or archives; set-id bits dropped.
- The app normalises modes and rewrites the staging path in text files and links. Remaining links must resolve
  into the install or system/Homebrew folders. Any file still naming the staging folder or the agent's folders
  fails the install.
- It records a SHA-256 over the manifest (paths, modes, contents, link targets) next to the install and in the
  audit log, and replaces an earlier install of that version only after all of that (that's the "replace an
  install" path).
- The toolchain folder loses the Developer folder's inherited allow ACL and gets an inherited deny entry for
  `claude-agent`.
- Flashers are recognised only there, and start only if the install still matches its hash, with every entry the
  owner's, not group/other-writable and without allowing ACLs (checked once per install per app launch).
- `--before`/`--after no_reset…` are refused.

Kernel tests: no profile can write the toolchain folder, rename it or plant an install. Only INSTALLING writes the
staging folder, not even through a hard link. INSTALLING can't read the agent's home, TMPDIR or session folder.
The owner's copy can't read the owner's files. Neither reads `/Volumes`, `/Users/Shared` or `/private/tmp`. Tests
also show that an install copied into the agent's home, or changed after it was recorded, doesn't run. *Remaining:* `idf.py build flash` runs project code (CMake, Kconfig)
next to the port; esptool alone runs only the owner's toolchain. The hash is checked once per app launch, so a
change by the owner afterwards is noticed only at the next launch (the agent can't make one). Not verified live
yet: a full ESP-IDF install and flash through the new path (needs a reinstall of the app).

**9. `git clone` into the session folder fails, and `/usr/bin/git` can't cache (live finding).**
CHANGING denies creating `.git` anywhere outside the agent's own HOME and TMPDIR (`SandboxProfile.swift:39-43`), so a
clone into the session folder fails. Separately, `/usr/bin/git` is the xcrun stub: it keeps its cache in the
*user's Darwin temp folder* (`confstr(_CS_DARWIN_USER_TEMP_DIR)`, `/var/folders/…/T/`), not `TMPDIR`, so setting
`TMPDIR` (already the agent's tmp, `SandboxProfile.swift:157`) doesn't help, and CHANGING doesn't allow that folder.
Seen in the D7a live run: `couldn't create cache file '/var/folders/…/T/xcrun_db-…' (Operation not permitted)`.

*Status:* Closed in D9c, as designed below, with these differences. (1) The xcrun cache: setting `DEVELOPER_DIR`
or `xcrun_nocache` doesn't stop the stub (tested), so the PATH change wasn't made. Instead CHANGING allows the
agent's own Darwin temp and cache folders, read with `getconf` inside the sandbox and checked
(`AgentSystemFolders`); kernel test: `/usr/bin/python3` prints no cache error. (2) No submodules: their
`.git/modules/*/config` holds `core.worktree`, which the check would have to trust. (3) `.git` is checked against
an allowlist of git's own entries, not a list of bad ones. Live check (test user, real proxy): a clone of a public
GitHub repository passed the check, then a commit and a fetch worked, and writing a hook was denied.

*Design (D9a):*

- **Clone through the app, not in the sandbox.** A tool such as `git_clone(url, folder)`: the app checks the URL
  (https, an allowed host, no credentials in it) and the target (a new folder inside the scope). It then runs the
  real git (`Toolchain.git()`, not the stub) as the agent in a **CLONING** profile: CHANGING without the `.git`
  denies, but only for the duration of this one fixed command line. Hooks and config injection are off:
  `--template=` (empty), `-c core.hooksPath=/dev/null`, `-c protocol.file.allow=never`, `GIT_CONFIG_NOSYSTEM=1`,
  `GIT_CONFIG_GLOBAL=/dev/null`, `--recurse-submodules` with the same `-c` options.
- **Check what it made, then lock it.** After the clone the app verifies `.git` before anything else may run there.
  `hooks/` must be empty. `config` may hold only `core.*` (no `hooksPath`, `fsmonitor`, `sshCommand`, `pager`,
  `editor`), `remote.origin.url` and `.fetch`, and `branch.*.remote` and `.merge`. There must be no
  `info/attributes`, and the same for `.git/modules/*`. Any other key → the clone is deleted and the call fails.
  From then on the normal CHANGING denies apply: the repository works for commits, but its hooks and config stay
  unchanged.
- **Why not just allow `mkdir .git`:** Seatbelt can't tell creating a new `.git` from renaming a ready-made folder
  into place, and a clone has to write `config`. Allowing either inside the sandbox reopens the hole the ban closes.
- **`git init`** works the same way (`git_init(folder)`, same checks).
- **The xcrun stub:** put the developer folder's `usr/bin` before `/usr/bin` on the agent's PATH, so `git`, `clang`
  and `python3` are the real binaries and need no cache. Also allow writes to the agent's own Darwin temp and cache
  folders, read once with `getconf DARWIN_USER_TEMP_DIR` / `DARWIN_USER_CACHE_DIR` run as the agent, and checked
  to be owned by `claude-agent` and under `/private/var/folders`. They're per user (0700), so this opens nothing
  shared.

**10. Reads outside the owner's home.** CHANGING allows every read outside the owner's home that Unix permissions
allow: external volumes (often mounted with ownership ignored), `/Users/Shared`, other users' world-readable files.
*Status:* Closed in C2, with an allowlist rather than a list of denies. CHANGING (and FLASHING and CLONING, which
build on it) now starts reads from `(deny file-read*)`. Allowed outside the owner's home:
- READ-ONLY's system folders (`/usr`, `/bin`, `/sbin`, `/System`, `/opt/homebrew`, `/private/etc`, …);
- `/Library/Developer` (Command Line Tools, custom Swift toolchains) and `/Library/Apple` (Apple components that
  `/System` links to; xcodebuild loads MobileDevice from there);
- the selected Xcode as a whole bundle (its tools stat `Contents/Info.plist`) and the one file
  `/Library/Preferences/com.apple.dt.Xcode.plist` (where the developer stubs find that the licence was accepted);
- the agent's own Darwin temp and cache folders, and the terminal devices;
- metadata only of the folders above all of those.

Inside the home, as before, only the session folder and the agent's work area. Kernel tests
(`ReadScopeTests`) show:
- reads of `/Volumes` (and each volume), `/Users`, `/Users/Shared`, `/Library/Preferences`, `/private/var/log`,
  `/private/tmp`, `/Applications` and a world-readable file outside the home fail, the last also through its
  `/System/Volumes/Data` firmlink path, in CHANGING, FLASHING and CLONING;
- these still build and run: clang, swiftc, a SwiftPM package (`--disable-sandbox`, since SwiftPM's own
  sandbox-exec can't nest), `/usr/bin/python3`, a Homebrew Python venv with pip, uv, git and make.

*Remaining:* `/usr/local` and `/opt/homebrew` are readable whole (tools live there; so does anything the owner
installed with Homebrew). ESP-IDF itself wasn't built in the test (no install on CI); its toolchain is in the work
area or the owner's toolchain folder, both readable. Other macOS tools may need more paths; they fail with
"Operation not permitted" and need a deliberate addition.

**11. The owner's takeover pane starts in the session folder.** It's the owner's login shell, unsandboxed, with
the session folder as its working directory (`TerminalPanes.swift:117-134`). Shell hooks run project files as the
owner when they see them: direnv (`.envrc` once allowed), mise or asdf (`.mise.toml`, `.tool-versions`), nvm
auto-use, prompt themes that run project tools. *Status:* Mitigated in D9b. The owner pane starts in the owner's
home. Above it is the quoted `cd '<session folder>'` line with a Copy button, so entering the folder is the owner's
choice. The takeover card and the pane list the shell-hook files in the session folder
(`SharedTerminal.shellHookFileNames`: direnv, mise, asdf, nvm, pyenv, rbenv, autoenv, dotenv, `.venv`, compared
ignoring case). The scan goes three levels deep, skips `.git` and `node_modules`, never follows symlinks, and stops
at 20,000 entries (and says so). *Remaining:* hooks the list doesn't know, deeper files, and anything the owner
runs after `cd`. The list is a warning, not a control.

**12. Escape sequences from agent output in the owner's window.** The view-only pane renders whatever the agent's
tmux client prints. SwiftTerm's `LocalProcessTerminalView.clipboardCopy` writes OSC 52 content to the general
pasteboard. tmux forwards OSC 52 once `set-clipboard` is on, which the agent can set: it owns the tmux server. A
command planted on the owner's clipboard is one paste from running as the owner. OSC 8 links go to
`NSWorkspace.open`, so they need a click, but can be disguised. *Status:* Closed in D9b. Reproduced against real
SwiftTerm 1.10.1 in `Tests/DualControlTerminalTests`: an unhardened terminal copies the payload for 7-bit OSC 52
with BEL or ST, after a full reset, and for an 8-bit `0x9D` introducer right after `ESC [`. The parser takes C1 OSC
in every state but ground, so a byte filter looking for `ESC ]` would miss that one. The fix doesn't filter bytes.
`ViewOnlyTerminalView` registers no-op handlers for every OSC code SwiftTerm acts on
(`ViewOnlyTerminal.neutralisedOSC`), and those come first in SwiftTerm's dispatch however the sequence arrived.
Also covered: colours (text could be made invisible), notifications, iTerm2 transfers, titles. Tests: none of those
reach the host, no link payload is attached, and the real view leaves `NSPasteboard.general` unchanged.
*Remaining:* SwiftTerm still draws Sixel and Kitty images, which can show anything but can't run or copy. Re-check
`dispatchOsc` whenever SwiftTerm is updated; a test pins the list.

**13. Connections system services make for the agent (D37, closed in D38).** Every agent profile starts with
`(allow default)` and takes the network away with `(deny network*)`. That rule covers sockets the agent's processes
open themselves. Before D38 it did not limit Mach lookups, so a process could ask a system service for work, and the
service connected as itself: outside the agent's sandbox, past the gatekeeper proxy (which only sees connections
made to it), with no line in the audit log or the feed. Bonjour and the LAN forwarder are not a way round: LAN
endpoints are IPv4 addresses only, never names or mDNS (`LANEndpoint.swift:7`), the forwarder connects only to the
approved address, and multicast needs a socket.

Found in D37 (macOS 26.4, `sandbox-exec` as the owner's user): a certificate made with `/usr/bin/openssl`, its
Authority Information Access pointing at `http://<name>:<port>/<path>`, given to `security verify-cert`, made trustd
look `<name>` up in public DNS and fetch the URL, also with `-L` and from a renamed copy of `security`. The name and
path were the process's choice, so anything the agent could read could leave, unseen. `dscacheutil` host lookups
were refused (opendirectoryd checks the caller's network rules).

*The fix:* every profile (CHANGING and flashing, READ-ONLY, INSTALLING, the owner's toolchain copy) denies
`mach-lookup` and then allows seven services (`SandboxProfile.machServices`, `SandboxProfile.swift:72`; the rules at
`:154`, `:206`, `:234`, `:296`): logd, notifyd, opendirectoryd's libinfo and membership, cfprefsd (agent and daemon)
and configd. The list comes from tracing, not guessing: Mach lookups reported (`(allow mach-lookup (with report))`)
under the agent's network rules while running zsh, tmux, make, clang, xcrun, xcodebuild, `swift build`, a Python
venv, pip, uv, git, curl and `security`; then the same work with everything else denied. All of it ran, and an
ESP-IDF v5.4 `idf.py build` of hello_world gave the same image. What stops working is everything that needs
trustd: Security.framework cannot evaluate trust in the sandbox (no fallback to the system trustd either: tested),
so `codesign -v` fails and tools that verify TLS with it must use a CA file instead. The agent's environment points
OpenSSL, LibreSSL (curl, git), rustls (uv), Python, requests and pip at macOS's own `/private/etc/ssl/cert.pem`
(`AgentEnvironment.certificates`, `SandboxProfile.swift:364`): kept by system updates, protected by SIP, nothing to
export at setup. The proxy only tunnels, so the system's roots are the right ones. pip 24.2 and later on Python 3.10+
uses Security.framework even with `--cert` unless told `--use-deprecated=legacy-certs`, which pip before 24.2
rejects, so only the install job sets it (`ESPIDFInstall.swift:79`) and its Python must bundle pip 24.2 or later
(`:99`).

*Evidence:* kernel tests in `SystemServiceEnforcementTests`, through `Sandbox` with the real profiles:
- the D37 probe (and a renamed copy of `security`) in CHANGING, READ-ONLY and INSTALLING gets no evaluation from
  trustd at all, so no fetch of any URL, public or local. The test reads trustd's own log (`log stream`, so it must
  run as an admin user), where trustd names each client by pid (`XPC [security[<pid>]/…] operation:
  trust_evaluate`) and logs any issuer fetch in the same activity; every probe's pid is recorded exactly (`sh` prints
  its pid, then execs the probe). A control run with the network rules alone, last so no cache hides the agent's
  attempts, must get an evaluation and a fetch attempt for its issuer URL: the local listener gets the request
  (macOS 26.6 and older) or trustd logs `skipping SSRF-denied destination for CAIssuerDelegate` (26.7 and newer, see
  below). The agent check is run on the control's pid too and must find its evaluation, so a log the test reads
  wrongly fails instead of passing. The test never skips; without a readable log or a control fetch attempt it
  fails. The log matching has unit tests on synthetic lines (`TrustdLogTests`);
- direct `bootstrap_look_up` calls: the seven answer; trustd, trustd.agent, TrustEvaluationAgent, nsurlsessiond,
  coreservicesd, launchservicesd, lsd.mapdb, lsd.open, quarantine-resolver, distnoted, SecurityServer, analyticsd
  and a name that does not exist are refused by the sandbox (1100), not reported missing;
- `open http://127.0.0.1:<port>/…` fails and the listener gets nothing (before: it opened the browser);
- Bonjour browsing (`dns-sd -B`) fails: mDNSResponder's socket is out of reach;
- the CA file is readable in CHANGING, READ-ONLY and INSTALLING;
- through the real gatekeeper proxy to a local HTTPS server with its own CA: curl, git, pip (as the install job runs
  it) and uv verify and connect; curl with the system CA file refuses the test server, so verification is on.
With the Mach rules taken out, the trustd, lookup and `open` tests fail.

From macOS 26.7 trustd refuses issuer and OCSP fetches to loopback and private destinations (an SSRF filter; seen
on 26.7.3, absent on 26.4). The filter does not cover public destinations, and we have not tested whether trustd
fetches public URLs there. The Mach rules and this test do not depend on the filter either way.

Not separately tested, now covered by the allowlist: cfprefsd and distnoted carry settings and notifications, not
network (distnoted is no longer reachable; cfprefsd's persistence risk is the Tampering row); configd only reads
network configuration. Not run as `claude-agent`: the tests run as the owner's user. The rule is checked by the
kernel against the calling process's sandbox by service name, so it holds whatever bootstrap namespace `sudo` leaves
the agent; an owner-run check as `claude-agent` is in the D38 notes.

*Residual risk:* the services left can be asked for user and group details, preferences, notifications and network
configuration; none of them fetches or opens anything for the caller. A tool that verifies TLS only with
Security.framework (Swift's URLSession, `--native-tls` builds) fails instead of connecting; it could not use the
proxy before either (it ignores the proxy variables). Roots the owner added to the keychain (a company proxy) are
not in the CA file. *Status:* Closed. The VM (D10) remains the full answer to system services.

## Order for D9

1. Gap 12 (clipboard) and gap 11 (owner pane): done in D9b.
2. Gap 3 (review of agent-written files) with D8a's report.
3. Gap 9 (`git_clone` / `git_init` through the app, real binaries on PATH): blocks real project work today.
4. Gap 10 (reads outside the home): done in C2. Gaps 1 and 2 now have the kernel behind reads too.
5. Gap 8 (owner-owned toolchain): done in C1.
6. Gap 7 (`git_fetch` instead of `github.com` in the defaults), gap 5 (fd-based cwd), gap 4 (hard-link warning).
