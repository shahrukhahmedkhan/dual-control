#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import DualControlIPC
    import Foundation
    import Testing

    @testable import DualControlSandbox

    /// D19. `_www` stands in for the agent (the owner may name any user in an ACL entry) and `daemon` for an entry
    /// that is not the agent's. The home is a temporary folder; nothing outside it is touched.
    private struct Home {
        let base: String
        let owner: String
        let guide: UninstallGuide
        var developer: String { base + "/Developer" }

        init() throws {
            var template = Array("/tmp/dc-uninstall-XXXXXX".utf8CString)
            let made = try #require(mkdtemp(&template).map { String(cString: $0) })
            base = try #require(RealPath.resolve(made))
            owner = String(cString: try #require(getpwuid(getuid())).pointee.pw_name)
            guide = try #require(UninstallGuide(ownerUser: owner, ownerHome: base))
        }

        func folder(_ path: String) throws {
            try FileManager.default.createDirectory(atPath: base + "/" + path, withIntermediateDirectories: true)
        }

        func file(_ path: String, _ text: String = "x") throws {
            try folder((path as NSString).deletingLastPathComponent)
            try Data(text.utf8).write(to: URL(fileURLWithPath: base + "/" + path))
        }

        func exists(_ path: String) -> Bool {
            var info = stat()
            return lstat(path.hasPrefix("/") ? path : base + "/" + path, &info) == 0
        }

        func remove() {
            _ = Subprocess.run(["/bin/chmod", "-R", "u+rwx", base])
            try? FileManager.default.removeItem(atPath: base)
        }
    }

    private func entries(_ path: String) -> String {
        Subprocess.run(["/bin/ls", "-led", path])?.output ?? ""
    }

    private func add(_ entry: String, _ path: String) {
        #expect(Subprocess.run(["/bin/chmod", "+a", entry, path])?.status == 0, "\(entry) on \(path)")
    }

    private func www() throws -> uuid_t { try #require(AgentACLCleaner.principal(ofUser: "_www")) }

    // MARK: - ACL entries

    @Test func onlyTheAgentsEntriesGoAndLinksAreNeverFollowedInTheTree() throws {
        let home = try Home()
        defer { home.remove() }
        try home.file("Developer/a/f")
        try home.folder("Developer/a/sub")
        try home.file("Developer/.dual-control/agent-home/x")
        for path in [
            "Developer", "Developer/a", "Developer/a/f", "Developer/a/sub", "Developer/.dual-control/agent-home",
        ] {
            add("_www allow read", home.base + "/" + path)
            add("daemon allow read", home.base + "/" + path)
        }
        add("_www deny write", home.base + "/Developer/a/f")
        let summary = AgentACLCleaner(principal: try www()).clean(
            root: home.developer,
            skipping: [home.developer + "/.dual-control"]
        )
        #expect(summary.entriesRemoved == 5)
        #expect(summary.itemsChanged == 4)
        #expect(summary.notChangedCount == 0 && !summary.cancelled)
        for path in ["Developer", "Developer/a", "Developer/a/f", "Developer/a/sub"] {
            let text = entries(home.base + "/" + path)
            #expect(!text.contains("_www"), "\(path): \(text)")
            #expect(text.contains("daemon allow"), "\(path): \(text)")
        }
        // The skipped work area keeps its entry; step 4 deletes it whole.
        #expect(entries(home.base + "/Developer/.dual-control/agent-home").contains("_www"))
    }

    /// The copy-paste setup before D16 (`chmod -R +a`) put entries on what links point to, even outside the
    /// Developer folder: those go too, and the links themselves are not changed.
    @Test func linkTargetsOutsideTheTreeAreCleaned() throws {
        let home = try Home()
        defer { home.remove() }
        try home.file("outside/dir/inner")
        try home.file("outside/lone")
        try home.file("outside/dir/deeper/x")
        try home.file("elsewhere/y")
        try home.folder("Developer/p")
        #expect(symlink(home.base + "/outside/dir", home.developer + "/p/to-dir") == 0)
        #expect(symlink(home.base + "/outside/lone", home.developer + "/to-file") == 0)
        #expect(symlink(home.developer, home.developer + "/p/loop") == 0)
        #expect(symlink(home.base + "/nowhere", home.developer + "/dangling") == 0)
        // A link inside a link target: the old chmod -R followed it too.
        #expect(symlink(home.base + "/elsewhere", home.base + "/outside/dir/deeper/to-elsewhere") == 0)
        let targets = ["outside/dir", "outside/dir/inner", "outside/dir/deeper/x", "outside/lone", "elsewhere/y"]
        for path in targets { add("_www allow read", home.base + "/" + path) }
        add("_www allow read", home.base + "/outside")
        let summary = AgentACLCleaner(principal: try www()).clean(root: home.developer, skipping: [])
        for path in targets { #expect(!entries(home.base + "/" + path).contains("_www"), "\(path)") }
        #expect(summary.linkTargets == 3)
        // Only what a link reached: the folder above the target keeps its entry.
        #expect(entries(home.base + "/outside").contains("_www"))
    }

    @Test func setUpThenUninstallLeavesNoEntryForTheAgent() throws {
        let home = try Home()
        defer { home.remove() }
        try home.file("Developer/dual-control/Sources/f.swift")
        try home.file("Developer/project/src/main.c")
        try home.folder("Developer/.dual-control/agent-home")
        try home.folder("Developer/.dual-control/tmp")
        let sharing = DeveloperSharingRunner(
            guide: home.guide.setup,
            progressFile: home.base + "/sharing.json",
            agent: "_www"
        )
        #expect(sharing.shareFirst(sessionFolder: home.developer + "/project") == nil)
        #expect(sharing.shareRest(isCancelled: { false }, onProgress: { _ in }) == nil)
        try home.file("Developer/project/made-later")  // inherits the entry
        #expect(entries(home.developer + "/project/made-later").contains("_www"))

        let outcome = Uninstaller(guide: home.guide, agent: "_www", accountWide: false).acls()
        #expect(outcome.problems.isEmpty)
        let left = Subprocess.run([
            "/bin/sh", "-c",
            "/bin/ls -leR '\(home.developer)' | /usr/bin/grep -v '\\.dual-control' "
                + "| /usr/bin/grep -c _www",
        ])
        #expect(left?.output.trimmingCharacters(in: .whitespacesAndNewlines) == "0", "\(left?.output ?? "")")
        // File contents and modes are untouched.
        #expect(try String(contentsOfFile: home.developer + "/dual-control/Sources/f.swift", encoding: .utf8) == "x")
    }

    /// D29: step 1 keeps the agent's UUID, so the ACL step, which runs after the user is deleted, still finds its
    /// entries (a deleted user's entry shows only the UUID).
    @Test func theACLStepMatchesTheAgentAfterItIsDeleted() throws {
        let home = try Home()
        defer { home.remove() }
        try home.file("Developer/project/made-by-agent")
        add("_www allow read", home.developer + "/project")
        add("_www allow read", home.developer + "/project/made-by-agent")
        var outcome = Uninstaller.Outcome()
        Uninstaller(guide: home.guide, agent: "_www", accountWide: false).rememberAgent(&outcome)
        #expect(outcome.problems.isEmpty, "\(outcome.problems)")
        #expect(home.exists(home.guide.agentIDFile))

        let gone = Uninstaller(guide: home.guide, agent: "dc-no-such-user", accountWide: false)
        let principal = try #require(gone.agentPrincipal())
        #expect(withUnsafeBytes(of: principal) { Array($0) } == withUnsafeBytes(of: try www()) { Array($0) })
        let cleaned = gone.acls()
        #expect(cleaned.problems.isEmpty)
        #expect(cleaned.done.first?.hasPrefix("removed 2 ACL entries") == true, "\(cleaned.done)")
        #expect(!entries(home.developer + "/project/made-by-agent").contains("_www"))
        // Step 4 removes the record with the support folder.
        #expect(
            Uninstaller(guide: home.guide, accountWide: false).finish(keepLogs: false, now: Date()).problems
                .isEmpty
        )
        #expect(!home.exists(home.guide.agentIDFile))
    }

    /// D30: with the agent deleted, the work area's own entry goes in the ACL step (matched by the kept UUID), so no
    /// entry for it stays if anything keeps the folder; what is in it goes with the folder in step 4.
    @Test func theWorkAreasOwnEntryGoesAfterTheAgentIsDeleted() throws {
        let home = try Home()
        defer { home.remove() }
        try home.file("Developer/.dual-control/agent-home/made-by-agent")
        add("_www allow read", home.developer)
        add("_www allow list,search,file_inherit,directory_inherit", home.guide.workArea)
        add("daemon allow read", home.guide.workArea)
        add("_www allow read", home.guide.workArea + "/agent-home")
        var outcome = Uninstaller.Outcome()
        Uninstaller(guide: home.guide, agent: "_www", accountWide: false).rememberAgent(&outcome)
        #expect(outcome.problems.isEmpty, "\(outcome.problems)")

        let gone = Uninstaller(guide: home.guide, agent: "dc-no-such-user", accountWide: false)
        let cleaned = gone.acls()
        #expect(cleaned.problems.isEmpty)
        #expect(cleaned.done.first?.hasPrefix("removed 2 ACL entries for dc-no-such-user from 2 items") == true)
        let work = entries(home.guide.workArea)
        #expect(!work.contains("_www"), "\(work)")
        #expect(work.contains("daemon allow"), "\(work)")
        #expect(entries(home.guide.workArea + "/agent-home").contains("_www"))

        let finished = gone.finish(keepLogs: false, now: Date())
        #expect(finished.problems.isEmpty, "\(finished.problems)")
        #expect(!home.exists(home.guide.workArea))
    }

    /// D30: what the window showed is kept in the logs folder, a new file each time.
    @Test func theReportIsSavedToTheLogsFolder() throws {
        let home = try Home()
        defer { home.remove() }
        let uninstaller = Uninstaller(guide: home.guide, accountWide: false)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let file = try #require(uninstaller.saveReport(["done: a", "problem: b"], now: now))
        #expect(file.hasPrefix(home.guide.logsDestination + "/Uninstall "))
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "done: a\nproblem: b\n")
        // Never over an earlier one.
        #expect(uninstaller.saveReport(["again"], now: now) == nil)
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "done: a\nproblem: b\n")
    }

    @Test func withNoUserAndNoRecordNothingIsMatched() throws {
        let home = try Home()
        defer { home.remove() }
        try home.folder("Developer")
        let gone = Uninstaller(guide: home.guide, agent: "dc-no-such-user", accountWide: false)
        #expect(gone.agentPrincipal() == nil)
        #expect(
            gone.acls().done == [
                "There is no user dc-no-such-user and no record of it, so no ACL entries can be matched."
            ]
        )
    }

    /// D29: a folder that cannot be removed is named with what is left in it and whose it is, not "another user".
    @Test func whatIsLeftIsNamedWithItsOwner() throws {
        let home = try Home()
        defer {
            _ = Subprocess.run(["/usr/bin/chflags", "-R", "nouchg", home.base])
            home.remove()
        }
        try home.file("Developer/.dual-control/agent-home/stuck")
        #expect(chflags(home.developer + "/.dual-control/agent-home/stuck", UInt32(UF_IMMUTABLE)) == 0)
        var outcome = Uninstaller.Outcome()
        Uninstaller(guide: home.guide, accountWide: false).removeFolder(home.guide.workArea, &outcome, finalWait: 0.2)
        let problem = try #require(outcome.problems.first)
        #expect(problem.contains("\(home.guide.workArea) could not be removed"), "\(problem)")
        #expect(problem.contains("\(home.guide.workArea)/agent-home/stuck (yours)"), "\(problem)")
        #expect(!problem.contains("another user"))
        #expect(Uninstaller.ownerName(of: "/usr") == "owned by root")
        // D32: each try with what rm said, the real error and what was in the folder then, with birth times.
        for attempt in 1...Uninstaller.removeAttempts {
            #expect(problem.contains("try \(attempt): rm said rm: "), "\(problem)")
        }
        #expect(problem.contains("rmdir: Directory not empty (errno 66)"), "\(problem)")
        #expect(problem.contains("in it then: agent-home (folder, yours, made "), "\(problem)")
        #expect(problem.contains("agent-home/stuck (file, yours, made "), "\(problem)")
        #expect(!problem.contains("after 0 s"), "never empty, so no last rmdir: \(problem)")
    }

    /// D32: an item that is made and taken away again while rm runs does not keep the folder: once it is gone, one
    /// more rmdir, and the tries before it are still reported.
    @Test func anItemThatComesAndGoesDoesNotKeepTheFolder() throws {
        let home = try Home()
        defer {
            _ = Subprocess.run(["/usr/bin/chflags", "-R", "nouchg", home.base])
            home.remove()
        }
        let stuck = home.guide.workArea + "/passing"
        try home.file("Developer/.dual-control/passing")
        #expect(chflags(stuck, UInt32(UF_IMMUTABLE)) == 0)
        // Gone after the three tries (about a second), well before the wait ends. On a thread of its own: with the
        // whole suite running, the global queue's threads can all be busy and the block would never run.
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 2)
            chflags(stuck, 0)
            unlink(stuck)
        }
        var outcome = Uninstaller.Outcome()
        Uninstaller(guide: home.guide, accountWide: false).removeFolder(home.guide.workArea, &outcome, finalWait: 5)
        #expect(outcome.problems.isEmpty, "\(outcome.problems)")
        let done = try #require(outcome.done.first)
        #expect(done.hasPrefix("removed \(home.guide.workArea) once it was empty, after: try 1: "), "\(done)")
        #expect(done.contains("passing (file, yours, made "), "\(done)")
        #expect(!home.exists(home.guide.workArea))
    }

    /// D32: once Uninstall has started, nothing in this process makes the work area or anything in it: not the
    /// first sharing pass, not an agent process (the self-test, the terminal, a command), not the owner's toolchain
    /// or git_sync folder.
    @Test func nothingMakesTheWorkAreaOnceUninstallStarted() throws {
        let home = try Home()
        defer { home.remove() }
        try home.folder("Developer/project")
        let work = home.guide.workArea
        let scope = try SessionScope(ceiling: home.developer, root: home.developer + "/project")
        #expect(scope.workArea == work)
        #expect(!UninstallGate.isClosed(work))
        // The first step closes it, even with no agent to hand files over.
        _ = Uninstaller(guide: home.guide, agent: "dc-no-such-user", accountWide: false).agentFiles()
        #expect(UninstallGate.isClosed(work))
        #expect(UninstallGate.isClosed(scope.agentTmp + "/x"))
        #expect(!UninstallGate.isClosed(home.developer + "/project"))
        #expect(!UninstallGate.isClosed(work + "-other"))

        let sharing = DeveloperSharingRunner(
            guide: home.guide.setup,
            progressFile: home.base + "/support/sharing.json",
            agent: "_www"
        )
        #expect(sharing.shareFirst(sessionFolder: home.developer + "/project") == UninstallGate.refusal)
        #expect(
            OwnerToolchainStore.prepareOwnerFolder(scope.toolchains, name: "t", denyACLUser: nil)?.description
                == UninstallGate.refusal
        )
        #expect(OwnerPush.prepareSyncFolder(scope.gitSync, denyACLUser: nil)?.description == UninstallGate.refusal)
        let sandbox = Sandbox(scope: scope, toolchains: Toolchain.readPaths())
        #expect(throws: SandboxError.uninstalling) {
            try sandbox.argv(["/bin/mkdir", "-p", scope.agentTmp], kind: .changing)
        }
        #expect(sandbox.selfTest() != .passed)
        #expect(!home.exists(work), "the work area was made after Uninstall started")
    }

    /// D29: after Uninstall nothing of the app's own writes the settings or the work area again. The 1.1.2 VM run
    /// found the settings back after "removed the app's settings": Sparkle and AppKit write them on the way out.
    @Test func theAppWritesNothingAfterUninstall() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("App/DualControlApp")
        func source(_ name: String) throws -> String {
            try String(contentsOfFile: app.appendingPathComponent(name).path, encoding: .utf8)
        }
        func inOrder(_ text: String, _ steps: [String], after start: String) throws {
            var last = try #require(text.range(of: start), "\(start)").upperBound
            for step in steps {
                let found = try #require(text.range(of: step, range: last..<text.endIndex), "\(step) after \(start)")
                last = found.upperBound
            }
        }
        // The settings go last, right before the process ends, on both ways out of the Quit button.
        let delegate = try source("DualControlApp.swift")
        try inOrder(
            delegate,
            ["model?.shutdown()", "uninstallFinished", "setup.forgetSettings()", "exit(0)"],
            after: "func applicationWillTerminate"
        )
        try inOrder(delegate, ["uninstallStarted", "updates.stop()"], after: ".onChange(of:")
        try inOrder(try source("SetupSheet.swift"), ["setup.forgetSettings()", "exit(0)"], after: "Quit Dual Control")
        // Sparkle checks only while the gate allows it.
        let updates = try source("Updates.swift")
        #expect(updates.contains("updaterDelegate: gate"))
        try inOrder(updates, ["guard isStopped else { return }", "throw"], after: "mayPerform updateCheck")
        // The app's own settings writes stop once Uninstall started.
        for name in ["SetupModel.swift", "AppModel.swift"] {
            for line in try source(name).split(separator: "\n") where line.contains("UserDefaults.standard.set(") {
                #expect(line.contains("!uninstallStarted"), "\(name): \(line)")
            }
        }
        // No more ticks, and no self-test or terminal start that was still on its way.
        let model = try source("AppModel.swift")
        try inOrder(
            model,
            ["terminal = nil", "timer?.invalidate()", "ownerPaneOpen = false"],
            after: "func shutdown()"
        )
        try inOrder(model, ["guard !isShutDown else { return }"], after: "func runSelfTest")
        try inOrder(model, ["guard !isShutDown else { return }"], after: "private func startTerminal")
        // D32: the work area is closed before anything ends, and Set up cannot make it again.
        let setup = try source("SetupModel.swift")
        try inOrder(
            setup,
            ["uninstallStarted = true", "UninstallGate.close(uninstaller.guide.workArea)", "prepareUninstall()"],
            after: "func confirmUninstall"
        )
        try inOrder(setup, ["guard !isSettingUp, !uninstallStarted"], after: "func setUp()")
        // D33: the command offered is chosen once the owner's side has run, from what it kept.
        try inOrder(
            setup,
            [
                "uninstaller.finish(", "report(outcome)",
                "UninstallGuide.commands(uninstallCommands, workAreaKept: outcome.workAreaKept)",
                "saveUninstallReport(uninstaller)",
            ],
            after: "func confirmUninstall"
        )
    }

    // MARK: - A work area that held the home of an existing agent (D33)

    /// Makes `rmdir` of the work area fail with EPERM, as macOS does for a folder above an existing user's home
    /// to a process without Full Disk Access, while what is in it can still go: the folder above it is made
    /// immutable. `unprotect` lifts it.
    private func protectWorkArea(_ home: Home) {
        #expect(chflags(home.developer, UInt32(UF_IMMUTABLE)) == 0)
    }

    private func unprotect(_ home: Home) {
        _ = Subprocess.run(["/usr/bin/chflags", "-R", "nouchg", home.base])
    }

    /// The 1.1.5 run on macOS 26: claude-agent still existed (the admin prompt may not delete it), its home was
    /// in the work area, and every rmdir of the emptied folder got EPERM. It is emptied, kept without a problem,
    /// and the one Terminal command removes it after the user.
    @Test func aWorkAreaThatHeldAnExistingAgentsHomeIsEmptiedAndKept() throws {
        let home = try Home()
        defer {
            unprotect(home)
            home.remove()
        }
        try home.file("Developer/.dual-control/agent-home/Library/x")
        try home.file("Developer/.dual-control/tmp/y")
        #expect(symlink("/etc", home.guide.workArea + "/link") == 0)
        protectWorkArea(home)
        let work = home.guide.workArea
        let held = Uninstaller(guide: home.guide, accountWide: false, agentHome: { _ in work + "/agent-home" })
        var outcome = Uninstaller.Outcome()
        held.removeFolder(work, &outcome, finalWait: 0.2)
        #expect(outcome.problems.isEmpty, "\(outcome.problems)")
        #expect(outcome.workAreaKept)
        let done = try #require(outcome.done.first)
        #expect(done.hasPrefix("emptied \(work). macOS keeps the folder itself while claude-agent exists"), "\(done)")
        #expect(home.exists(work))
        #expect(Uninstaller.children(of: work).isEmpty)
        // The link went as a link: what it pointed to is untouched.
        #expect(home.exists("/etc/hosts"))

        // Once the user is gone, the folder goes like any other.
        unprotect(home)
        var after = Uninstaller.Outcome()
        Uninstaller(guide: home.guide, accountWide: false, agentHome: { _ in nil }).removeFolder(work, &after)
        #expect(after.done == ["removed \(work)"] && !after.workAreaKept)
        #expect(!home.exists(work))
    }

    /// With Full Disk Access (or once macOS lets it go) the held folder is removed at once, and the plain command
    /// stays the one offered.
    @Test func aHeldWorkAreaThatCanGoIsRemoved() throws {
        let home = try Home()
        defer { home.remove() }
        try home.file("Developer/.dual-control/agent-home/x")
        let work = home.guide.workArea
        let outcome = Uninstaller(guide: home.guide, accountWide: false, agentHome: { _ in work + "/agent-home" })
            .finish(keepLogs: false, now: Date())
        #expect(outcome.problems.isEmpty, "\(outcome.problems)")
        #expect(outcome.done.contains("removed \(work)"), "\(outcome.done)")
        #expect(!outcome.workAreaKept)
        #expect(!home.exists(work))
    }

    /// Kept only when it is empty: anything that stays in it is still a problem, named as before.
    @Test func aHeldWorkAreaWithSomethingLeftIsStillAProblem() throws {
        let home = try Home()
        defer {
            unprotect(home)
            home.remove()
        }
        try home.file("Developer/.dual-control/tmp/stuck")
        let work = home.guide.workArea
        #expect(chflags(work + "/tmp/stuck", UInt32(UF_IMMUTABLE)) == 0)
        protectWorkArea(home)
        var outcome = Uninstaller.Outcome()
        Uninstaller(guide: home.guide, accountWide: false, agentHome: { _ in work + "/agent-home" })
            .removeFolder(work, &outcome, finalWait: 0.2)
        #expect(!outcome.workAreaKept)
        let problem = try #require(outcome.problems.first)
        #expect(problem.contains("\(work)/tmp/stuck (yours)"), "\(problem)")
    }

    /// Only the work area of the agent's own home counts: a home elsewhere changes nothing.
    @Test func anAgentHomeElsewhereDoesNotKeepTheWorkArea() throws {
        let home = try Home()
        defer {
            unprotect(home)
            home.remove()
        }
        try home.folder("Developer/.dual-control")
        protectWorkArea(home)
        var outcome = Uninstaller.Outcome()
        Uninstaller(guide: home.guide, accountWide: false, agentHome: { _ in "/var/empty" })
            .removeFolder(home.guide.workArea, &outcome, finalWait: 0.2)
        #expect(!outcome.workAreaKept)
        #expect(outcome.problems.first?.contains("rmdir: Operation not permitted (errno 1)") == true)
    }

    // MARK: - Leaves nothing

    /// Every path the app and Set up make, by the code that makes them, for a home at `base`.
    private func installedPaths(_ home: Home) throws -> [String] {
        let realHome = String(cString: try #require(getpwuid(getuid())).pointee.pw_dir)
        let moved = { (path: String) in home.base + path.dropFirst(realHome.count) }
        let setup = home.guide.setup
        try home.folder("Developer/project")
        let scope = try SessionScope(ceiling: home.developer, root: home.developer + "/project")
        var paths = [
            setup.agentHome, scope.agentHome, scope.agentTmp, scope.toolchains, scope.toolchainStaging, scope.gitSync,
            PythonToolchain.install(scope: scope),
        ]
        for flavor in AppFlavor.allCases {
            let support = moved(RunDirectory.supportFolder(flavor))
            paths += [
                moved(RunDirectory.path(for: flavor)), support + "/audit", support + "/audit-head.json",
                support + "/review", DeveloperSharingRunner.progressFile(supportFolder: support),
                support + "/instance.lock",
            ]
        }
        return paths + home.guide.removedFiles
    }

    @Test func everythingTheInstallerMakesIsCovered() throws {
        let home = try Home()
        defer { home.remove() }
        let covered = home.guide.removedFolders + home.guide.removedFiles
        for path in try installedPaths(home) {
            #expect(
                covered.contains { path == $0 || path.hasPrefix($0 + "/") },
                "\(path) is made by the app but Uninstall does not remove it"
            )
        }
        // What root makes, the root script removes.
        let script = try String(
            contentsOfFile: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("App/DualControlApp/uninstall-agent.sh").path,
            encoding: .utf8
        )
        #expect(script.contains("sudoers=\(SetupGuide.sudoersPath)\n") && script.contains("dscl . -delete"))
        #expect(UninstallGuide.keychainService == "Dual Control model relay")
    }

    @Test(arguments: [true, false]) func finishLeavesNothing(keepLogs: Bool) throws {
        let home = try Home()
        defer { home.remove() }
        for path in try installedPaths(home) {
            if (path as NSString).pathExtension.isEmpty, !path.hasSuffix("dualcontrol-shim") {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            } else {
                try home.file(String(path.dropFirst(home.base.count + 1)))
            }
        }
        try home.file("Library/Application Support/DualControl/audit/2026-11-24.jsonl", "log")
        try home.file("Library/Application Support/DualControl/audit/2026-11-24.report-3.md", "report")
        // A read-only toolchain folder of the owner's.
        try home.file("Developer/.dual-control/toolchains/esp-idf-5.4/tools/x")
        #expect(chmod(home.developer + "/.dual-control/toolchains/esp-idf-5.4/tools", 0o555) == 0)
        // A link in the work area to the repo: removed as a link, the repo stays.
        try home.file("Developer/dual-control/Package.swift", "keep")
        try home.file("Developer/project/keep.c", "keep")
        #expect(symlink(home.developer + "/dual-control", home.developer + "/.dual-control/tmp/repo") == 0)
        try home.file(
            "Library/Application Support/Claude/claude_desktop_config.json",
            #"{"mcpServers": {"other": {"command": "/o"}, "dual-control": {"command": "/x"}}}"#
        )

        let outcome = Uninstaller(guide: home.guide, accountWide: false).finish(keepLogs: keepLogs, now: Date())
        #expect(outcome.problems.isEmpty, "\(outcome.problems)")
        for path in try installedPaths(home) { #expect(!home.exists(path), "\(path) is still there") }
        for folder in home.guide.removedFolders { #expect(!home.exists(folder), "\(folder)") }
        #expect(try String(contentsOfFile: home.developer + "/dual-control/Package.swift", encoding: .utf8) == "keep")
        #expect(try String(contentsOfFile: home.developer + "/project/keep.c", encoding: .utf8) == "keep")
        let config = try String(
            contentsOfFile: home.base + "/Library/Application Support/Claude/claude_desktop_config.json",
            encoding: .utf8
        )
        #expect(config == #"{"mcpServers": {"other": {"command": "/o"}}}"#)

        let kept = home.guide.logsDestination + "/DualControl"
        #expect(home.exists(kept + "/audit/2026-11-24.jsonl") == keepLogs)
        #expect(home.exists(kept + "/audit/2026-11-24.report-3.md") == keepLogs)
        #expect(home.exists(kept + "/audit-head.json") == keepLogs)
        #expect(home.exists(home.guide.logsDestination) == keepLogs)

        // A second run finds nothing left to do.
        let again = Uninstaller(guide: home.guide, accountWide: false).finish(keepLogs: keepLogs, now: Date())
        #expect(again.problems.isEmpty)
        #expect(!again.done.contains { $0.hasPrefix("removed /") })
    }

    @Test func keptLogsNeverOverwriteEarlierOnes() throws {
        let home = try Home()
        defer { home.remove() }
        try home.file("Documents/Dual Control logs/DualControl/audit/old.jsonl", "old")
        try home.file("Library/Application Support/DualControl/audit/new.jsonl", "new")
        let outcome = Uninstaller(guide: home.guide, accountWide: false).finish(keepLogs: true, now: Date())
        #expect(outcome.problems.isEmpty)
        #expect(
            try String(contentsOfFile: home.guide.logsDestination + "/DualControl/audit/old.jsonl", encoding: .utf8)
                == "old"
        )
        let folders = try FileManager.default.contentsOfDirectory(atPath: home.guide.logsDestination)
        #expect(folders.count == 2)
    }

    @Test func aLinkedWorkAreaIsLeftAlone() throws {
        let home = try Home()
        defer { home.remove() }
        try home.file("Developer/dual-control/Package.swift", "keep")
        #expect(symlink(home.developer + "/dual-control", home.developer + "/.dual-control") == 0)
        var outcome = Uninstaller.Outcome()
        Uninstaller(guide: home.guide, accountWide: false).removeFolder(home.guide.workArea, &outcome)
        #expect(outcome.problems.count == 1)
        #expect(home.exists("Developer/dual-control/Package.swift"))
    }
#endif
