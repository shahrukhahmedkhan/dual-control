#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import Foundation
    import Testing

    @testable import DualControlSandbox

    private let shim = "/Applications/DualControl.app/Contents/Helpers/dualcontrol-shim"
    private let day = Date(timeIntervalSince1970: 1_800_000_000)

    /// A fake home with Claude's support folder; returns (home, config path).
    private func home() throws -> (String, String) {
        var template = Array("/tmp/dc-test-XXXXXX".utf8CString)
        let made = try #require(mkdtemp(&template).map { String(cString: $0) })
        let base = try #require(RealPath.resolve(made))
        try FileManager.default.createDirectory(
            atPath: base + "/Library/Application Support/Claude",
            withIntermediateDirectories: true
        )
        return (base, ClaudeDesktopConfig.path(home: base))
    }

    private func write(_ text: String, to path: String, mode: mode_t = 0o600) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        Darwin.chmod(path, mode)
    }

    private func read(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    private func mode(_ path: String) -> mode_t {
        var info = stat()
        lstat(path, &info)
        return info.st_mode & 0o7777
    }

    private let existing = """
        {
          "mcpServers": {
            "other": { "command": "/x", "env": { "KEY": "sk-secret" } }
          }
        }

        """

    @Test func connectingWritesOnlyOurEntryAndKeepsABackup() throws {
        let (base, path) = try home()
        defer { try? FileManager.default.removeItem(atPath: base) }
        try write(existing, to: path, mode: 0o640)
        let file = ClaudeDesktopConfigFile(home: base)
        let plan = try file.plan(shim: shim).get()
        #expect(plan.edit.before == .missing)
        let result = try file.apply(plan, now: day).get()
        #expect(result.needsRestart)
        let updated = try read(path)
        #expect(updated == plan.edit.updated)
        #expect(updated.contains(#""other": { "command": "/x", "env": { "KEY": "sk-secret" } }"#))
        // The mode is kept; the backup is the old file, byte for byte, with the same mode.
        #expect(mode(path) == 0o640)
        let backup = try #require(result.backup)
        #expect(backup.hasPrefix(base + "/Library/Application Support/Claude/claude_desktop_config.json.bak-"))
        #expect(try read(backup) == existing)
        #expect(mode(backup) == 0o640)
        // Nothing else is left in the folder.
        let names = try FileManager.default.contentsOfDirectory(atPath: (path as NSString).deletingLastPathComponent)
        #expect(names.count == 2)
    }

    @Test func connectingTwiceChangesNothingTheSecondTime() throws {
        let (base, path) = try home()
        defer { try? FileManager.default.removeItem(atPath: base) }
        try write(existing, to: path)
        let file = ClaudeDesktopConfigFile(home: base)
        _ = try file.apply(try file.plan(shim: shim).get(), now: day).get()
        let again = try file.plan(shim: shim).get()
        #expect(again.edit.before == .connected)
        let result = try file.apply(again, now: day).get()
        #expect(!result.needsRestart)
        #expect(result.backup == nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: (path as NSString).deletingLastPathComponent)
        #expect(names.count == 2)
    }

    @Test func aSecondBackupOnTheSameDayDoesNotOverwriteTheFirst() throws {
        let (base, path) = try home()
        defer { try? FileManager.default.removeItem(atPath: base) }
        try write(existing, to: path)
        let file = ClaudeDesktopConfigFile(home: base)
        let first = try file.apply(try file.plan(shim: shim).get(), now: day).get()
        let second = try file.apply(try file.plan(shim: "/elsewhere/dualcontrol-shim").get(), now: day).get()
        #expect(first.backup != second.backup)
        #expect(try read(try #require(first.backup)) == existing)
    }

    @Test func noFileYetIsCreatedPrivate() throws {
        let (base, path) = try home()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let file = ClaudeDesktopConfigFile(home: base)
        let result = try file.apply(try file.plan(shim: shim).get(), now: day).get()
        #expect(result.backup == nil)
        #expect(mode(path) == 0o600)
        #expect(try ClaudeDesktopConfig.state(of: try read(path), shim: shim) == .connected)
    }

    @Test func withoutClaudeDesktopNothingIsCreated() throws {
        let (base, _) = try home()
        defer { try? FileManager.default.removeItem(atPath: base) }
        try FileManager.default.removeItem(atPath: base + "/Library/Application Support/Claude")
        let file = ClaudeDesktopConfigFile(home: base)
        #expect(throws: ClaudeDesktopConfigFile.Problem.noClaudeDesktop) { try file.plan(shim: shim).get() }
        #expect(!FileManager.default.fileExists(atPath: base + "/Library/Application Support/Claude"))
    }

    @Test func aSymlinkIsRefusedAndLeftAlone() throws {
        let (base, path) = try home()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let target = base + "/elsewhere.json"
        try write(existing, to: target)
        #expect(symlink(target, path) == 0)
        let file = ClaudeDesktopConfigFile(home: base)
        #expect(throws: ClaudeDesktopConfigFile.Problem.notAPlainFile) { try file.plan(shim: shim).get() }
        #expect(try read(target) == existing)
    }

    @Test func aSymlinkedFolderIsRefused() throws {
        let (base, _) = try home()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let folder = base + "/Library/Application Support/Claude"
        try FileManager.default.removeItem(atPath: folder)
        try FileManager.default.createDirectory(atPath: base + "/real", withIntermediateDirectories: true)
        #expect(symlink(base + "/real", folder) == 0)
        let file = ClaudeDesktopConfigFile(home: base)
        #expect(throws: ClaudeDesktopConfigFile.Problem.notAPlainFile) { try file.plan(shim: shim).get() }
    }

    @Test func invalidJSONIsRefusedAndLeftAlone() throws {
        let (base, path) = try home()
        defer { try? FileManager.default.removeItem(atPath: base) }
        try write("{ \"mcpServers\": { ,", to: path)
        let file = ClaudeDesktopConfigFile(home: base)
        #expect(throws: ClaudeDesktopConfigFile.Problem.invalid(.notJSON)) { try file.plan(shim: shim).get() }
        #expect(try read(path) == "{ \"mcpServers\": { ,")
    }

    @Test func aFileChangedSinceThePlanIsNotOverwritten() throws {
        let (base, path) = try home()
        defer { try? FileManager.default.removeItem(atPath: base) }
        try write(existing, to: path)
        let file = ClaudeDesktopConfigFile(home: base)
        let plan = try file.plan(shim: shim).get()
        try write(existing + " ", to: path)
        #expect(throws: ClaudeDesktopConfigFile.Problem.changedMeanwhile) { try file.apply(plan, now: day).get() }
        #expect(try read(path) == existing + " ")
    }

    @Test func aHugeFileIsRefused() throws {
        let (base, path) = try home()
        defer { try? FileManager.default.removeItem(atPath: base) }
        try write("{\"a\": \"" + String(repeating: "x", count: 2 << 20) + "\"}", to: path)
        let file = ClaudeDesktopConfigFile(home: base)
        #expect(throws: ClaudeDesktopConfigFile.Problem.tooLarge) { try file.plan(shim: shim).get() }
    }

    @Test func theStateIsReadWithoutWriting() throws {
        let (base, path) = try home()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let file = ClaudeDesktopConfigFile(home: base)
        #expect(file.state(shim: shim) == .success(.missing))
        try write(#"{"mcpServers": {"dual-control": {"command": "/old/shim"}}}"#, to: path)
        #expect(file.state(shim: shim) == .success(.pointsElsewhere("/old/shim")))
    }
#endif
