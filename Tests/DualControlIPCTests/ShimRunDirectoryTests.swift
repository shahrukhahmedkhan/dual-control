#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import Foundation
    import Testing

    @testable import DualControlIPC

    /// A fake app at `<temp>/<name>` with a shim file and, if `identifier` is given, an Info.plist naming it.
    private func makeApp(in temp: TempDir, name: String, identifier: String?) throws -> String {
        let bundle = temp.path + "/" + name
        let helpers = bundle + "/Contents/Helpers"
        try FileManager.default.createDirectory(atPath: helpers, withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: helpers + "/dualcontrol-shim", contents: Data()))
        if let identifier {
            let plist = try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleIdentifier": identifier],
                format: .xml,
                options: 0
            )
            try plist.write(to: URL(fileURLWithPath: bundle + "/Contents/Info.plist"))
        }
        return bundle + "/" + AppBundle.shimPath
    }

    @Test func theRunDirectoriesOfTheBuildsDiffer() {
        #expect(RunDirectory.defaultPath.hasSuffix("/Library/Application Support/DualControl/run"))
        #expect(RunDirectory.path(for: .release) == RunDirectory.defaultPath)
        #expect(RunDirectory.path(for: .debug).hasSuffix("/Library/Application Support/DualControl-Debug/run"))
    }

    @Test func aShimInTheReleasedAppUsesItsRunDirectory() throws {
        let temp = try TempDir()
        let shim = try makeApp(in: temp, name: "DualControl.app", identifier: AppFlavor.releaseBundleIdentifier)
        #expect(try RunDirectory.forShim(executable: shim) == RunDirectory.path(for: .release))
    }

    @Test func aShimInADebugBuildNeverUsesTheReleasedAppsRunDirectory() throws {
        let temp = try TempDir()
        let shim = try makeApp(in: temp, name: "Dual Control (Debug).app", identifier: AppFlavor.debugBundleIdentifier)
        #expect(try RunDirectory.forShim(executable: shim) == RunDirectory.path(for: .debug))
        // Reached through a link from elsewhere, it is still the Debug app's shim.
        let link = temp.path + "/dualcontrol-shim"
        #expect(symlink(shim, link) == 0)
        #expect(try RunDirectory.forShim(executable: link) == RunDirectory.path(for: .debug))
    }

    @Test func aShimOutsideAnAppKeepsTodaysRunDirectory() throws {
        let temp = try TempDir()
        let shim = temp.path + "/release/dualcontrol-shim"
        try FileManager.default.createDirectory(atPath: temp.path + "/release", withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: shim, contents: Data()))
        #expect(try RunDirectory.forShim(executable: shim) == RunDirectory.defaultPath)
    }

    @Test func aShimInAnAppWithoutABundleIdentifierRefusesToGuess() throws {
        let temp = try TempDir()
        let shim = try makeApp(in: temp, name: "DualControl.app", identifier: nil)
        #expect(throws: IPCError.self) { try RunDirectory.forShim(executable: shim) }
        let empty = try makeApp(in: temp, name: "Other.app", identifier: "")
        #expect(throws: IPCError.self) { try RunDirectory.forShim(executable: empty) }
        #expect(throws: IPCError.self) { try RunDirectory.forShim(executable: temp.path + "/missing") }
    }
#endif
