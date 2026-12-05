#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import Foundation

    /// D19: the owner's side of Uninstall (`UninstallGuide`), shared by the app and `dualcontrol-shim uninstall`.
    /// Steps 1, 3 and 4; step 2 is the root script. Each step skips what is already gone, so a second run finishes
    /// an interrupted one. Blocking: call it off the main thread.
    public struct Uninstaller: Sendable {
        /// What one step did: lines for the owner, and problems with their fix.
        public struct Outcome: Sendable, Equatable {
            /// What was done or found already done.
            public var done: [String] = []
            /// What could not be done, with the fix.
            public var problems: [String] = []
            /// True if the work area was emptied but kept until the agent is deleted (D33): offer
            /// `UninstallGuide.deleteAgentAndWorkAreaCommand` then.
            public var workAreaKept = false
        }

        /// The plan.
        public let guide: UninstallGuide
        let agent: String
        /// False in tests: the keychain item and the settings belong to the account, not to the home in `guide`.
        let accountWide: Bool
        /// The agent's home while the user exists, else `nil`. Tests stand in for a user whose home is in the work
        /// area.
        let agentHome: @Sendable (String) -> String?

        /// The uninstaller for the owner `guide` describes. Only tests pass another `agent`, `accountWide` or
        /// `agentHome`.
        public init(
            guide: UninstallGuide,
            agent: String = AgentEnvironment.user,
            accountWide: Bool = true,
            agentHome: @escaping @Sendable (String) -> String? = Uninstaller.home(ofUser:)
        ) {
            self.guide = guide
            self.agent = agent
            self.accountWide = accountWide
            self.agentHome = agentHome
        }

        /// The home of the user `name`, or `nil` if there is no such user.
        @Sendable public static func home(ofUser name: String) -> String? {
            guard let entry = getpwnam(name) else { return nil }
            return String(cString: entry.pointee.pw_dir)
        }

        /// The owner running this process, as a guide; `nil` if the account cannot be passed to the root script.
        public static func forCurrentUser() -> Uninstaller? {
            guard let entry = getpwuid(getuid()), let name = String(validatingCString: entry.pointee.pw_name),
                let home = String(validatingCString: entry.pointee.pw_dir),
                let guide = UninstallGuide(ownerUser: name, ownerHome: home)
            else { return nil }
            return Uninstaller(guide: guide)
        }

        // MARK: - What is there

        /// What is on this Mac now, one line each, to show under the list.
        public func survey() -> [String] {
            var lines: [String] = []
            if let entry = getpwnam(agent) {
                let home = String(cString: entry.pointee.pw_dir)
                lines.append(
                    "\(agent) exists (user id \(entry.pointee.pw_uid))"
                        + (home == guide.setup.agentHome
                            ? "." : ", but its home is \(home): it will not be deleted.")
                )
            } else {
                lines.append("There is no user \(agent).")
            }
            var info = stat()
            lines.append(
                lstat(SetupGuide.sudoersPath, &info) == 0
                    ? "The sudoers rule is installed." : "There is no sudoers rule."
            )
            switch ClaudeDesktopConfigFile(home: guide.ownerHome).planDisconnect() {
            case .success(let plan):
                lines.append(
                    plan.edit.changes
                        ? "Claude Desktop's config has a dual-control entry." : "Claude Desktop's config has no entry."
                )
            case .failure(.noClaudeDesktop): lines.append("Claude Desktop is not set up on this Mac.")
            case .failure(let problem): lines.append(problem.message)
            }
            for path in guide.removedFolders where lstat(path, &info) == 0 {
                lines.append("\(path) is there.")
            }
            return lines
        }

        // MARK: - Step 1

        /// As the agent, through the sudoers rule: an ACL entry for the owner on each folder the agent owns in the
        /// work area, so step 4 can delete them once the agent is gone. The agent may write nowhere else. First, as
        /// the owner, the agent's UUID is kept for the ACL step, which runs after the user is deleted (D29). Before
        /// anything, this process may make nothing in the work area again (D32).
        public func agentFiles() -> Outcome {
            UninstallGate.close(guide.workArea)
            var outcome = Outcome()
            rememberAgent(&outcome)
            guard getpwnam(agent) != nil else {
                outcome.done.append("There is no user \(agent), so it has no files to hand over.")
                return outcome
            }
            guard SetupCheck.isOwnedDirectory(guide.workArea), let work = RealPath.resolve(guide.workArea),
                let cleanup = guide.agentCleanup(workArea: work)
            else {
                outcome.done.append("There is no work area to clean.")
                return outcome
            }
            for command in cleanup.commands {
                let argv = SetupGuide.runAsAgent + ["/usr/bin/sandbox-exec", "-p", cleanup.profile] + command
                guard let result = Subprocess.run(argv, cwd: "/") else {
                    outcome.problems.append("sudo could not be started.")
                    return outcome
                }
                if result.status != 0 {
                    // Not fatal: step 4 says what is left and how to remove it.
                    outcome.problems.append(
                        "\(agent) could not hand over all of its files in \(guide.workArea): "
                            + String(result.output.prefix(200))
                    )
                    return outcome
                }
            }
            outcome.done.append("\(agent) handed its folders in \(guide.workArea) over to you")
            return outcome
        }

        /// Writes the agent's UUID to `UninstallGuide.agentIDFile`, while the user exists. Not fatal: with the user
        /// still there, step 3 finds it by name.
        func rememberAgent(_ outcome: inout Outcome) {
            guard let principal = AgentACLCleaner.principal(ofUser: agent) else { return }
            let file = guide.agentIDFile
            let folder = (file as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(
                atPath: folder,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            var id = principal
            let text = withUnsafePointer(to: &id) { pointer in
                pointer.withMemoryRebound(to: UInt8.self, capacity: 16) { bytes in
                    var out = [CChar](repeating: 0, count: 37)
                    uuid_unparse_upper(bytes, &out)
                    return String(cString: out)
                }
            }
            var info = stat()
            guard SetupCheck.isOwnedDirectory(folder), lstat(file, &info) != 0 || info.st_mode & S_IFMT == S_IFREG,
                (try? Data((text + "\n").utf8).write(to: URL(fileURLWithPath: file), options: .atomic)) != nil
            else {
                outcome.problems.append(
                    "\(file) could not be written. Run Uninstall to the end in one go, so the ACL step still "
                        + "knows \(agent)."
                )
                return
            }
        }

        /// The agent's UUID: the user's while it exists, else the one `rememberAgent` kept.
        func agentPrincipal() -> uuid_t? {
            if let live = AgentACLCleaner.principal(ofUser: agent) { return live }
            guard let data = FileManager.default.contents(atPath: guide.agentIDFile),
                let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            else { return nil }
            var id = uuid_t(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            let parsed = withUnsafeMutablePointer(to: &id) { pointer in
                pointer.withMemoryRebound(to: UInt8.self, capacity: 16) { uuid_parse(text, $0) == 0 }
            }
            return parsed ? id : nil
        }

        // MARK: - Step 3

        /// Takes the agent's ACL entries off the Developer folder, everything in it but what is in the work area
        /// (deleted whole in step 4), and the link targets an older setup reached. After the root step, so the
        /// agent's own items are the owner's by then and nothing new inherits an entry. The work area's own entry
        /// goes too: if anything keeps the folder there, no entry for a deleted agent stays on it (D30).
        public func acls(isCancelled: () -> Bool = { false }, onProgress: (Int) -> Void = { _ in }) -> Outcome {
            var outcome = Outcome()
            guard let principal = agentPrincipal() else {
                outcome.done.append("There is no user \(agent) and no record of it, so no ACL entries can be matched.")
                return outcome
            }
            guard let developer = RealPath.resolve(guide.developer) else {
                outcome.done.append("There is no \(guide.developer).")
                return outcome
            }
            let skipping = RealPath.resolve(guide.workArea).map { [$0] } ?? []
            var summary = AgentACLCleaner(principal: principal).clean(
                root: developer,
                skipping: skipping,
                isCancelled: isCancelled,
                onProgress: onProgress
            )
            if summary.cancelled {
                outcome.problems.append("Stopped before the end. Run Uninstall again to finish.")
                return outcome
            }
            for work in skipping {
                switch AgentACLCleaner.strip(work, principal: principal) {
                case .none: break
                case .removed(let count):
                    summary.entriesRemoved += count
                    summary.itemsChanged += 1
                case .failed:
                    summary.notChangedCount += 1
                    summary.notChanged.append(work)
                }
            }
            outcome.done.append(
                "removed \(summary.entriesRemoved) ACL entries for \(agent) from \(summary.itemsChanged) items"
                    + (summary.linkTargets > 0 ? ", \(summary.linkTargets) of them reached through links" : "")
            )
            if summary.notChangedCount > 0 {
                outcome.done.append(
                    "\(summary.notChangedCount) items are not yours and keep their entry for \(agent), for example "
                        + summary.notChanged.map { "\($0) (\(Self.ownerName(of: $0)))" }.joined(separator: ", ")
                )
            }
            if summary.unreadable > 0 {
                outcome.done.append("\(summary.unreadable) folders could not be read and were skipped")
            }
            return outcome
        }

        // MARK: - Step 4

        /// Claude Desktop's entry, the work area, the app's folders (logs moved first if `keepLogs`), the old shim,
        /// the keychain item and the settings. `removeKey` deletes the keychain item and says whether there was one;
        /// by default `security` does it.
        public func finish(keepLogs: Bool, now: Date, removeKey: (() -> Bool)? = nil) -> Outcome {
            var outcome = Outcome()
            disconnectClaudeDesktop(&outcome, now: now)
            removeFolder(guide.workArea, &outcome)
            for folder in guide.supportFolders {
                var info = stat()
                guard lstat(folder, &info) == 0 else { continue }
                if keepLogs, !moveLogs(from: folder, now: now, &outcome) { continue }
                removeFolder(folder, &outcome)
            }
            for file in guide.removedFiles { removeFile(file, &outcome) }
            guard accountWide else { return outcome }
            let hadKey =
                removeKey?()
                ?? (Subprocess.run([
                    "/usr/bin/security", "delete-generic-password", "-s", UninstallGuide.keychainService, "-a",
                    UninstallGuide.keychainAccount,
                ])?.status == 0)
            if hadKey { outcome.done.append("removed the keychain item \"\(UninstallGuide.keychainService)\"") }
            for domain in removeSettings() { outcome.done.append("removed the app's settings (\(domain))") }
            return outcome
        }

        /// What the Uninstall window showed, saved as a new file in the logs folder in Documents, so what was left
        /// and why can still be read once the window and the app are gone (D30). Returns the file, or `nil` if it
        /// could not be written.
        public func saveReport(_ lines: [String], now: Date) -> String? {
            mkdir((guide.logsDestination as NSString).deletingLastPathComponent, 0o700)
            mkdir(guide.logsDestination, 0o700)
            guard SetupCheck.isOwnedDirectory(guide.logsDestination) else { return nil }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
            let file = guide.logsDestination + "/Uninstall " + formatter.string(from: now) + ".txt"
            let text = Data((lines.joined(separator: "\n") + "\n").utf8)
            do {
                try text.write(to: URL(fileURLWithPath: file), options: .withoutOverwriting)
            } catch {
                return nil
            }
            return file
        }

        /// Deletes the app's settings domains with `defaults`; returns the ones that were there. The app calls it
        /// again just before it exits after Uninstall (D29).
        public func removeSettings() -> [String] {
            guide.preferenceDomains.filter { domain in
                Subprocess.run(["/usr/bin/defaults", "delete", domain])?.status == 0
            }
        }

        /// Deletes the settings domains once more after this process has exited, however it exits (D42). The program
        /// waits on a pipe whose write end stays open, on purpose, until the exit. False if it could not start.
        public func removeSettingsAfterExit() -> Bool {
            AfterExit.start(guide.settingsRemovalAfterExit) != nil
        }

        private func disconnectClaudeDesktop(_ outcome: inout Outcome, now: Date) {
            let file = ClaudeDesktopConfigFile(home: guide.ownerHome)
            switch file.planDisconnect().flatMap({ plan in file.apply(plan, now: now).map { (plan, $0) } }) {
            case .success(let (plan, applied)) where plan.edit.changes:
                outcome.done.append(
                    "removed the dual-control entry from Claude Desktop's config"
                        + (applied.backup.map { " (the old file is kept as \($0))" } ?? "")
                        + ". Quit Claude Desktop with ⌘Q and open it again."
                )
            case .success: outcome.done.append("Claude Desktop's config has no dual-control entry")
            case .failure(.noClaudeDesktop): outcome.done.append("Claude Desktop is not set up: no entry to remove")
            case .failure(let problem): outcome.problems.append(problem.message)
            }
        }

        /// Moves the audit log, reports and chain head of `folder` to the logs folder in Documents. False if they
        /// are there and could not be moved, so the folder is kept.
        private func moveLogs(from folder: String, now: Date, _ outcome: inout Outcome) -> Bool {
            var info = stat()
            let present = UninstallGuide.keptLogNames.filter { name in
                lstat(folder + "/" + name, &info) == 0 && info.st_mode & S_IFMT != S_IFLNK
            }
            guard !present.isEmpty else { return true }
            let base = guide.logsDestination + "/" + (folder as NSString).lastPathComponent
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
            let candidates = [base, base + " " + formatter.string(from: now)] + (2...99).map { "\(base) \($0)" }
            mkdir((guide.logsDestination as NSString).deletingLastPathComponent, 0o700)
            mkdir(guide.logsDestination, 0o700)
            guard SetupCheck.isOwnedDirectory(guide.logsDestination),
                let target = candidates.first(where: { mkdir($0, 0o700) == 0 })
            else {
                outcome.problems.append("\(guide.logsDestination) could not be made, so \(folder) was kept.")
                return false
            }
            for name in present where rename(folder + "/" + name, target + "/" + name) != 0 {
                outcome.problems.append("\(folder)/\(name) could not be moved, so \(folder) was kept.")
                return false
            }
            outcome.done.append("moved the audit logs and session reports to \(target)")
            return true
        }

        /// Removes a plain folder of the owner's with everything in it, never through a link. A try that leaves the
        /// folder is recorded: what rm said, the error of an rmdir right after, and what was in it then, with each
        /// item's kind, owner and birth time, so the report names what came and went while rm ran (D32).
        ///
        /// A folder that holds the home of the agent while the user exists is only emptied (D33): macOS refuses to
        /// remove a folder above an existing user's home to every process without Full Disk Access, root too
        /// (EPERM). It is then kept, empty, and `outcome.workAreaKept` says the Terminal command removes it.
        func removeFolder(_ path: String, _ outcome: inout Outcome, finalWait: TimeInterval = Self.finalWait) {
            var info = stat()
            guard lstat(path, &info) == 0 else { return }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
                outcome.problems.append("\(path) is not a plain folder of yours, so it was left alone.")
                return
            }
            var tries: [String] = []
            func removed(_ how: String = "") {
                outcome.done.append(
                    "removed \(path)" + how + (tries.isEmpty ? "" : ", after: " + tries.joined(separator: "; "))
                )
            }
            let holdsAgentHome = agentHome(agent).map { $0.hasPrefix(path + "/") } ?? false
            func kept() {
                outcome.done.append(
                    "emptied \(path). macOS keeps the folder itself while \(agent) exists, because its home was in "
                        + "it: the command below deletes \(agent), then removes the empty folder"
                )
                outcome.workAreaKept = path == guide.workArea
            }
            // A few tries: something that was still ending may have written into it while rm ran (D29).
            for attempt in 1...Self.removeAttempts {
                // The owner's own read-only folders first, so rm can empty them.
                _ = Subprocess.run([
                    "/usr/bin/find", path, "-user", String(getuid()), "-type", "d", "!", "-perm", "-u+rwx", "-exec",
                    "/bin/chmod", "u+rwx", "{}", ";",
                ])
                // What is in it, item by item, when the folder itself cannot go; else the folder with all in it.
                let inside = holdsAgentHome ? Self.children(of: path) : [path]
                let rm = inside.isEmpty ? nil : Subprocess.run(["/bin/rm", "-rf", "--"] + inside)
                guard lstat(path, &info) == 0 else { return removed() }
                let seen = Self.entries(in: path)
                if rmdir(path) == 0 { return removed() }
                let error = errno
                if holdsAgentHome, error == EPERM, seen.isEmpty { return kept() }
                let said =
                    inside.isEmpty
                    ? "nothing (it was empty)"
                    : rm.map { DisplayText.lines($0.output).first ?? "nothing" } ?? "could not be started"
                tries.append(
                    "try \(attempt): rm said \(said); rmdir: \(Self.describe(errno: error)); in it then: "
                        + (seen.isEmpty ? "nothing" : seen.joined(separator: ", "))
                )
                if attempt < Self.removeAttempts { usleep(Self.removePause) }
            }
            // Something made an item and took it away again: once it is gone and the folder is still the owner's,
            // one more rmdir.
            let deadline = Date().addingTimeInterval(finalWait)
            while Date() < deadline, !Self.entries(in: path, limit: 1).isEmpty { usleep(100_000) }
            if Self.entries(in: path, limit: 1).isEmpty, lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                info.st_uid == getuid()
            {
                if rmdir(path) == 0 { return removed(" once it was empty") }
                let error = errno
                if holdsAgentHome, error == EPERM { return kept() }
                tries.append("after \(Int(finalWait)) s: rmdir: \(Self.describe(errno: error))")
            }
            // The root step hands the agent's files over first (D28), so this is rare: name what is left and whose
            // it is. Never a root rm from the owner's hand.
            let left = Self.leftovers(in: path)
            outcome.problems.append(
                "\(path) could not be removed. Left in it"
                    + (left.count > left.shown.count ? " (\(left.count) items, the first \(left.shown.count))" : "")
                    + ": " + left.shown.joined(separator: ", ") + ". What each try found: "
                    + tries.joined(separator: "; ") + ". Run Uninstall again: it hands the agent's files over to you "
                    + "first. Anything still left then is not Dual Control's: check it and remove it yourself."
            )
        }

        static let removeAttempts = 3
        static let removePause: useconds_t = 500_000
        /// How long the last rmdir waits for the folder to be empty.
        static let finalWait: TimeInterval = 3

        /// The full paths of what is directly in `path`, links included as links.
        static func children(of path: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).map { path + "/" + $0 }
        }

        /// The items in `path`, links never followed, each as "name (kind, owner, made time)", the first `limit`.
        static func entries(in path: String, limit: Int = 5) -> [String] {
            guard let walk = FileManager.default.enumerator(atPath: path) else { return [] }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "HH:mm:ss.SSS"
            var found: [String] = []
            var info = stat()
            while found.count < limit, let name = walk.nextObject() as? String {
                guard lstat(path + "/" + name, &info) == 0 else {
                    found.append("\(name) (gone)")
                    continue
                }
                let kind: String
                switch info.st_mode & S_IFMT {
                case S_IFDIR: kind = "folder"
                case S_IFREG: kind = "file"
                case S_IFLNK: kind = "link"
                case S_IFSOCK: kind = "socket"
                default: kind = "other"
                }
                let birth = info.st_birthtimespec
                let made = Date(
                    timeIntervalSince1970: TimeInterval(birth.tv_sec) + TimeInterval(birth.tv_nsec) / 1_000_000_000
                )
                found.append("\(name) (\(kind), \(ownerName(uid: info.st_uid)), made \(formatter.string(from: made)))")
            }
            return found
        }

        /// An errno as its text and number, e.g. "Directory not empty (errno 66)".
        static func describe(errno error: Int32) -> String {
            String(cString: strerror(error)) + " (errno \(error))"
        }

        /// What is left in `path`, links never followed: how many items, and the first few, each with its owner,
        /// the ones not the owner's first.
        static func leftovers(in path: String, limit: Int = 5) -> (count: Int, shown: [String]) {
            var items: [(path: String, uid: uid_t)] = []
            var info = stat()
            if lstat(path, &info) == 0 { items.append((path, info.st_uid)) }
            if let walk = FileManager.default.enumerator(atPath: path) {
                while let name = walk.nextObject() as? String {
                    let item = path + "/" + name
                    if lstat(item, &info) == 0 { items.append((item, info.st_uid)) }
                }
            }
            // Deepest first: a folder is left because of what is in it.
            let ordered = items.enumerated().sorted { a, b in
                let (aOther, bOther) = (a.element.uid != getuid(), b.element.uid != getuid())
                if aOther != bOther { return aOther }
                return a.offset > b.offset
            }
            let shown = ordered.prefix(limit).map { "\($0.element.path) (\(ownerName(uid: $0.element.uid)))" }
            return (items.count, Array(shown))
        }

        /// Who owns `path`, by name, for the owner.
        static func ownerName(of path: String) -> String {
            var info = stat()
            guard lstat(path, &info) == 0 else { return "gone" }
            return ownerName(uid: info.st_uid)
        }

        private static func ownerName(uid: uid_t) -> String {
            if uid == getuid() { return "yours" }
            guard let entry = getpwuid(uid) else { return "user id \(uid), a deleted user" }
            return "owned by " + String(cString: entry.pointee.pw_name)
        }

        private func removeFile(_ path: String, _ outcome: inout Outcome) {
            var info = stat()
            guard lstat(path, &info) == 0 else { return }
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFREG || kind == S_IFLNK, info.st_uid == getuid() else {
                outcome.problems.append("\(path) is not a plain file of yours, so it was left alone.")
                return
            }
            if unlink(path) == 0 {
                outcome.done.append("removed \(path)")
            } else {
                outcome.problems.append("\(path) could not be removed.")
            }
        }
    }
#endif
