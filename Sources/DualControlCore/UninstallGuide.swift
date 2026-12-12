/// D19: Uninstall for one owner, as text and paths: everything it removes, shown before anything is done, and the
/// one command that runs the bundled root script. The app (Setup ▸ Uninstall…) and `tools/uninstall.sh` both use
/// it. It undoes exactly what Set up, Connect and the app made; it never touches the Dual Control repo or the
/// contents of any project folder.
///
/// The order matters:
/// 1. as the agent, through the sudoers rule while it still exists: let the owner delete the agent's own folders
///    in the work area (an ACL entry for the owner on each, nothing else);
///    The agent's UUID is written to `agentIDFile` first, so step 3 can still match its entries once it is deleted;
/// 2. as root, one admin prompt: the sudoers rule, then every process of the agent's, then what it owns in
///    `~/Developer` becomes the owner's, then the user;
/// 3. as the owner: take the agent's ACL entries off everything in `~/Developer` and off the link targets the old
///    `chmod -R` setup reached (matched by that UUID). After step 2, so nothing can make a new item that inherits an
///    entry, and every item is the owner's to change (D29);
/// 4. as the owner: Claude Desktop's entry, the work area, the app's folders, keychain item and settings. The audit
///    logs and session reports are moved to `~/Documents/Dual Control logs` unless the owner chose to delete them.
///    If the agent still exists then (macOS 26 refused step 2), the work area held its home, and macOS keeps such a
///    folder: it is emptied, and the Terminal command removes it right after the user (D33).
public struct UninstallGuide: Sendable, Equatable {
    /// One thing Uninstall removes, as the window and the script list it.
    public struct Item: Sendable, Equatable, Identifiable {
        /// Stable identifier.
        public let id: String
        /// Short title.
        public let title: String
        /// Exactly what goes.
        public let detail: String
    }

    /// The root script's name in the app's Resources.
    public static let scriptName = "uninstall-agent.sh"
    /// The keychain item holding the model relay key (`ModelKeyStore`).
    public static let keychainService = "Dual Control model relay"
    /// Its account.
    public static let keychainAccount = "anthropic-api-key"
    /// The folder in the owner's Documents that keeps the logs.
    public static let logsFolderName = "Dual Control logs"
    /// What is kept from each support folder when the owner keeps the logs: the audit log with its session reports,
    /// and the chain's head, which the log is checked against.
    public static let keptLogNames = ["audit", "audit-head.json"]

    /// The same owner, validated the same way, as Set up.
    public let setup: SetupGuide

    /// A guide for the owner, or `nil` if the name or home could not be passed to Set up either.
    public init?(ownerUser: String, ownerHome: String) {
        guard let setup = SetupGuide(ownerUser: ownerUser, ownerHome: ownerHome) else { return nil }
        self.setup = setup
    }

    /// The owner's home.
    public var ownerHome: String { setup.ownerHome }
    /// The Developer folder, walked for the agent's ACL entries.
    public var developer: String { setup.developer }
    /// The agent's work area, removed whole: its home, temp folder, toolchains, git sync.
    public var workArea: String { setup.workArea }
    /// The Dual Control repo folder: never removed, only its deny entries for the agent go.
    public var protectedRepo: String { setup.protectedRepo }
    /// The app's support folders, one per build: socket, audit log, reports, review space, sharing progress, lock.
    public var supportFolders: [String] {
        AppFlavor.allCases.map { ownerHome + "/Library/Application Support/" + $0.supportFolderName }
    }
    /// Where the logs go when kept.
    public var logsDestination: String { ownerHome + "/Documents/" + Self.logsFolderName }
    /// Single files removed if they are plain files: the shim an older install put in `~/.local/bin`, and the log
    /// Claude Desktop keeps for this server.
    public var removedFiles: [String] {
        [ownerHome + "/.local/bin/dualcontrol-shim", ownerHome + "/Library/Logs/Claude/mcp-server-dual-control.log"]
    }
    /// Where step 1 keeps the agent's UUID for step 3, in the released app's support folder (removed in step 4).
    public var agentIDFile: String { supportFolders[0] + "/uninstall-agent-uuid" }
    /// The app's settings domains, one per build.
    public var preferenceDomains: [String] { [AppFlavor.releaseBundleIdentifier, AppFlavor.debugBundleIdentifier] }
    /// Folders removed whole by the owner.
    public var removedFolders: [String] { [workArea] + supportFolders }

    /// Everything Uninstall removes, in the order it happens. `keepLogs`: the audit logs and session reports are
    /// moved, not deleted.
    public func items(keepLogs: Bool) -> [Item] {
        let agent = AgentEnvironment.user
        let logs =
            keepLogs
            ? "The audit logs and session reports are moved to \(logsDestination) first."
            : "The audit logs and session reports are deleted with them."
        return [
            Item(
                id: "sudoers",
                title: "The sudoers rule, \(SetupGuide.sudoersPath)",
                detail: "Then the sudo configuration is checked with visudo. Needs your password."
            ),
            Item(
                id: "user",
                title: "The hidden user \(agent)",
                detail: "Only if it is a standard user (not admin or wheel) whose home is \(setup.agentHome). "
                    + "Otherwise it is left alone and Uninstall says why. Its processes are ended first and what it "
                    + "owns in \(developer) becomes yours. If macOS does not let Uninstall delete it (macOS 26), it "
                    + "stays hidden, and Uninstall gives you one command to run in Terminal, which deletes it and then "
                    + "the emptied work area, which macOS keeps until then: \(Self.deleteAgentAndWorkAreaCommand)"
            ),
            Item(
                id: "acl",
                title: "\(agent)'s ACL entries",
                detail: "Every entry naming \(agent) on \(developer) and everything in it, the deny entries on "
                    + "\(protectedRepo) included, and on what links in it point to (an older setup put entries "
                    + "there). Only those entries: no file contents or modes change. After the user, so nothing "
                    + "new can inherit one."
            ),
            Item(
                id: "config",
                title: "Claude Desktop's dual-control entry",
                detail: "Only that entry in \(ClaudeDesktopConfig.path(home: ownerHome)); everything else stays, "
                    + "and a backup of the old file is kept next to it."
            ),
            Item(
                id: "work-area",
                title: "The agent's work area, \(workArea)",
                detail: "The agent's home, temp folder, toolchains (ESP-IDF, Python, Claude Code) and git sync space."
            ),
            Item(
                id: "support",
                title: "The app's folders",
                detail: supportFolders.joined(separator: "\n") + "\n" + logs
            ),
            Item(
                id: "other",
                title: "The rest",
                detail: (["The keychain item \"\(Self.keychainService)\""]
                    + preferenceDomains.map { "The app's settings (\($0))" } + removedFiles)
                    .joined(separator: "\n")
            ),
        ]
    }

    /// What stays: the app itself, the repo, project folders.
    public var notRemoved: String {
        "Not removed: DualControl.app (move it to the Trash yourself), \(protectedRepo) and every project folder's "
            + "contents. Files the agent made in your projects stay, and become yours."
    }

    /// The shell command for the admin prompt: the bundled `script` (absolute, canonical, named
    /// `uninstall-agent.sh`) with the owner's name and home as single-quoted arguments; `nil` for any other path.
    public func adminCommand(script: String) -> String? {
        setup.adminCommand(script: script, named: Self.scriptName)
    }

    /// The admin prompt's text.
    public static let adminPrompt = "Dual Control needs your password once to remove the agent user."

    /// How the root script starts a line for something only the owner can finish: on macOS 26 the admin prompt may
    /// not delete a user, but the owner's Terminal may, so the script asks the owner to run one command there (D28).
    public static let remainingStepPrefix = "Remaining step: "
    /// How the root script starts the line with that command.
    public static let remainingCommandPrefix = "Remaining command: "
    /// The one command the owner runs in Terminal when Uninstall could not delete the agent. It deletes only the
    /// user record; its home is already gone, and sudo asks for the owner's password.
    public static let deleteAgentCommand = "sudo dscl . -delete /Users/\(AgentEnvironment.user)"
    /// The same command when the owner's side had to keep the emptied work area (D33): macOS lets nothing without
    /// Full Disk Access, root included, remove a folder above the home of a user that exists, so the folder goes
    /// right after the user, as the owner. `rmdir` removes only an empty folder, and only if the user went. macOS
    /// lifts that protection a moment after `dscl` returns, not at once (D42: a clean-VM probe without Full Disk
    /// Access saw EPERM on 2 of 16 tries made right after the delete, and success within about a second each
    /// time), so `rmdir` is tried once a second, at most 10 times, until it works.
    public static let deleteAgentAndWorkAreaCommand =
        deleteAgentCommand + " && for i in 1 2 3 4 5 6 7 8 9 10; do sleep 1; rmdir ~/"
        + "\(SessionScope.ceilingFolderName)/\(SessionScope.workAreaFolderName) && break; done"

    /// After Uninstall, the settings go once more after the app has exited (D42: on macOS 27 they were there again
    /// after Quit, though the app removed them as the last thing before it exited). Started with its input on a
    /// pipe the app holds open: it waits for the end of input, that is the app's exit, a second more, and deletes
    /// only the app's settings domains. D43: macOS 27 then keeps a domain's file in the owner's Preferences with no
    /// keys, so that file is removed too, with `rm -f` of its absolute path, and only when `defaults` shows the domain
    /// as an empty dictionary.
    public var settingsRemovalAfterExit: [String] {
        let removals = preferenceDomains.map { domain in
            "/usr/bin/defaults delete \(domain) 2>/dev/null; /usr/bin/defaults export \(domain) - 2>/dev/null "
                + "| /usr/bin/grep -qx '<dict/>' && /bin/rm -f "
                + SetupGuide.quoted(ownerHome + "/Library/Preferences/\(domain).plist") + "; "
        }
        return ["/bin/sh", "-c", "read -r _; /bin/sleep 1; " + removals.joined() + "exit 0"]
    }

    /// The commands to offer once the owner's side is done: `deleteAgentCommand` becomes
    /// `deleteAgentAndWorkAreaCommand` if the work area was kept for it; nothing else changes.
    public static func commands(_ commands: [String], workAreaKept: Bool) -> [String] {
        guard workAreaKept else { return commands }
        return commands.map { $0 == deleteAgentCommand ? deleteAgentAndWorkAreaCommand : $0 }
    }

    /// The root script's output, split into what it did, the steps left to the owner (without the prefix), and the
    /// commands for them. Only `deleteAgentCommand` is taken as a command, so nothing else is offered to copy.
    public static func split(
        scriptOutput lines: [String]
    ) -> (done: [String], remaining: [String], commands: [String]) {
        var done: [String] = []
        var remaining: [String] = []
        var commands: [String] = []
        for line in lines {
            if line.hasPrefix(remainingStepPrefix) {
                remaining.append(String(line.dropFirst(remainingStepPrefix.count)))
            } else if line == remainingCommandPrefix + deleteAgentCommand {
                commands.append(deleteAgentCommand)
            } else {
                done.append(line)
            }
        }
        return (done, remaining, commands)
    }

    /// Step 1, run as the agent through `SetupGuide.runAsAgent` + sandbox-exec: the profile, which lets it write
    /// only in the work area (`workArea` resolved), and the commands, which give the owner an ACL entry to list and
    /// delete in each folder the agent owns there (after making each one usable to the agent itself, so the walk
    /// can descend). Links are never followed. `nil` if the path cannot go into a profile.
    public func agentCleanup(workArea resolved: String) -> (profile: String, commands: [[String]])? {
        guard SessionScope.isCanonical(resolved), resolved != "/",
            !resolved.contains("\""), !resolved.contains("\\"),
            !resolved.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else { return nil }
        let agent = AgentEnvironment.user
        let profile = "(version 1)(allow default)(deny file-write* (require-not (subpath \"\(resolved)\")))"
        let own = ["/usr/bin/find", resolved, "-user", agent, "-type", "d"]
        return (
            profile,
            [
                own + ["!", "-perm", "-u+rwx", "-exec", "/bin/chmod", "u+rwx", "{}", ";"],
                own + [
                    "-exec", "/bin/chmod", "+a", "\(setup.ownerUser) allow list,search,add_file,delete_child", "{}",
                    "+",
                ],
            ]
        )
    }
}
