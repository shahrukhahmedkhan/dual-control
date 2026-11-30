#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import Foundation
    import Testing

    @testable import DualControlSandbox

    /// A fake app in a fresh folder under /tmp: `<root>/holder/DualControl.app` with an executable shim.
    private func makeApp() throws -> (root: String, bundle: String) {
        var template = Array("/tmp/dc-app-XXXXXX".utf8CString)
        let made = try #require(mkdtemp(&template).map { String(cString: $0) })
        let root = try #require(RealPath.resolve(made))
        let bundle = root + "/holder/DualControl.app"
        try FileManager.default.createDirectory(
            atPath: bundle + "/Contents/Helpers",
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        try FileManager.default.createDirectory(atPath: bundle + "/Contents/MacOS", withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: bundle + "/Contents/MacOS/DualControl", contents: Data()))
        let shim = bundle + "/" + AppBundle.shimPath
        #expect(FileManager.default.createFile(atPath: shim, contents: Data(), attributes: [.posixPermissions: 0o755]))
        return (root, bundle)
    }

    private func check(_ bundle: String) -> AppBundleCheck {
        AppBundleCheck.run(bundle: bundle, home: "/Users/x")
    }

    private func run(_ tool: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    @Test func aPrivateBundleMayBeConnected() throws {
        let (root, bundle) = try makeApp()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let result = check(bundle)
        #expect(result.problems == [])
        #expect(result.allowsConnect)
        #expect(result.shim == bundle + "/Contents/Helpers/dualcontrol-shim")
    }

    @Test func aShimOthersCanChangeBlocksConnect() throws {
        for mode: mode_t in [0o775, 0o757] {
            let (root, bundle) = try makeApp()
            defer { try? FileManager.default.removeItem(atPath: root) }
            #expect(chmod(bundle + "/" + AppBundle.shimPath, mode) == 0)
            let result = check(bundle)
            #expect(!result.allowsConnect)
            #expect(result.problems.joined().contains("Contents/Helpers/dualcontrol-shim is writable"))
            #expect(result.problems.joined().contains("Reinstall it in Applications"))
        }
    }

    @Test func aWritableFolderInsideOrAroundTheBundleBlocksConnect() throws {
        for (relative, expected) in [
            ("/Contents/Helpers", "Contents/Helpers is writable by everyone"),
            ("", "The app is writable by everyone"),
            ("/..", "The folder holding the app is writable by everyone"),
        ] {
            let (root, bundle) = try makeApp()
            defer { try? FileManager.default.removeItem(atPath: root) }
            #expect(chmod(bundle + relative, 0o777) == 0)
            let result = check(bundle)
            #expect(result.problems.joined().contains(expected), "\(result.problems)")
        }
    }

    @Test func anACLThatLetsOthersWriteBlocksConnect() throws {
        let (root, bundle) = try makeApp()
        defer { try? FileManager.default.removeItem(atPath: root) }
        // The Developer folder's inherited entry for the agent looks like this.
        #expect(try run("/bin/chmod", ["+a", "_www allow write,append", bundle + "/" + AppBundle.shimPath]) == 0)
        let result = check(bundle)
        #expect(result.problems.joined().contains("has an ACL entry that lets others in"))
    }

    @Test func aMissingShimBlocksConnect() throws {
        let (root, bundle) = try makeApp()
        defer { try? FileManager.default.removeItem(atPath: root) }
        #expect(unlink(bundle + "/" + AppBundle.shimPath) == 0)
        #expect(check(bundle).problems.joined().contains("no shim"))
    }

    @Test func aQuarantinedDownloadOutsideApplicationsBlocksConnect() throws {
        let (root, bundle) = try makeApp()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let value = "0083;00000000;Safari;"
        #expect(setxattr(bundle, "com.apple.quarantine", value, value.utf8.count, 0, XATTR_NOFOLLOW) == 0)
        let result = check(bundle)
        #expect(result.problems == [AppBundle.LocationProblem.quarantined.message])
        #expect(result.problems.joined().contains("Move Dual Control to Applications"))
    }
#endif
