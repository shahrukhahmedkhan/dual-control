#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import Foundation
    import Testing

    @testable import DualControlSandbox

    private func temporaryHome() throws -> String {
        var template = Array("/tmp/dc-test-XXXXXX".utf8CString)
        let made = try #require(mkdtemp(&template).map { String(cString: $0) })
        return try #require(RealPath.resolve(made))
    }

    @Test func aShimOutsideTheAppIsOneRootCause() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let report = DoctorChecks.run(
            bundle: nil,
            home: home,
            scope: nil,
            progressFile: home + "/sharing.json",
            setup: SetupCheck(agent: "dc-test-no-such-user", tmux: home + "/no-tmux")
        )
        let ids = report.checks.map(\.id)
        #expect(ids.prefix(5) == ["platform", "bundle", "signature", "copies", "config"])
        #expect(ids.contains("user") && ids.contains("tmux") && ids.contains("python") && ids.contains("gh"))
        // No session folder: the self-test is left to the app.
        #expect(!ids.contains("sandbox"))
        let causes = report.rootCauses.map(\.id)
        #expect(causes.contains("bundle"))
        #expect(!causes.contains("signature") && !causes.contains("copies") && !causes.contains("config"))
        // No agent: one message, not one per setup item.
        #expect(causes.contains("user"))
        #expect(!causes.contains("groups") && !causes.contains("sudo") && !causes.contains("acl"))
        #expect(report.rootCauses.allSatisfy { $0.fix?.isEmpty == false })
        #expect(!report.passed)
        #expect(report.checks.filter(\.optional).map(\.id).allSatisfy { ["sharing", "python", "gh"].contains($0) })
    }

    @Test func thisMacPassesThePlatformCheck() {
        let check = DoctorChecks.platform()
        #expect(check.passed)
        #expect(check.detail.contains("arm64"))
    }

    @Test(
        arguments: [
            (["/Applications/DualControl.app"], true),
            (["/Applications/DualControl.app", "/tmp/x/DualControl.app"], false),
            ([String](), false),
            (["/tmp/x/DualControl.app"], false),
        ]
    )
    func exactlyThisCopyMustBeRegistered(_ registered: [String], _ passes: Bool) {
        let check = DoctorChecks.copies(
            bundle: "/Applications/DualControl.app",
            identifier: "id",
            registered: registered
        )
        #expect(check.passed == passes)
        if !passes { #expect(check.fix?.isEmpty == false) }
    }

    @Test func manyStaleCopiesAreSummarised() {
        let stale = (1...30).map { "/tmp/\($0)/DualControl.app" }
        let check = DoctorChecks.copies(
            bundle: "/Applications/DualControl.app",
            identifier: "id",
            registered: ["/Applications/DualControl.app"] + stale
        )
        #expect(check.detail.contains("30 other copies"))
        #expect(check.detail.count < 600)
    }

    @Test func theConfigMustPointAtThisShim() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let shim = "/Applications/DualControl.app/Contents/Helpers/dualcontrol-shim"
        #expect(!DoctorChecks.config(home: home, shim: shim).passed)
        let folder = home + "/Library/Application Support/Claude"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data(#"{"mcpServers": {"dual-control": {"command": "/old/shim"}}}"#.utf8)
            .write(to: URL(fileURLWithPath: folder + "/claude_desktop_config.json"))
        let old = DoctorChecks.config(home: home, shim: shim)
        #expect(!old.passed)
        #expect(old.detail.contains("/old/shim"))
        let connected = try ClaudeDesktopConfig.connect(nil, shim: shim).updated
        try Data(connected.utf8).write(to: URL(fileURLWithPath: folder + "/claude_desktop_config.json"))
        #expect(DoctorChecks.config(home: home, shim: shim).passed)
    }

    @Test func sharingInProgressIsANoteWithItsShare() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let guide = try #require(SetupGuide(ownerUser: "alex", ownerHome: home))
        try FileManager.default.createDirectory(atPath: guide.developer + "/a", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: guide.developer + "/b", withIntermediateDirectories: true)
        let file = home + "/sharing.json"
        var progress = DeveloperSharing.Progress(developer: guide.developer)
        progress.done = ["a"]
        try JSONEncoder().encode(progress).write(to: URL(fileURLWithPath: file))
        let check = DoctorChecks.sharing(guide: guide, progressFile: file)
        #expect(!check.passed && check.optional)
        #expect(check.detail.contains("50%"))
        progress.done = ["a", "b"]
        try JSONEncoder().encode(progress).write(to: URL(fileURLWithPath: file))
        #expect(DoctorChecks.sharing(guide: guide, progressFile: file).passed)
    }
#endif
