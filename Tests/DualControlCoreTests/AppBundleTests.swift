import Testing

@testable import DualControlCore

@Test func eachBuildHasItsOwnSupportFolder() {
    #expect(AppFlavor(bundleIdentifier: AppFlavor.releaseBundleIdentifier) == .release)
    #expect(AppFlavor(bundleIdentifier: AppFlavor.debugBundleIdentifier) == .debug)
    // A build from source may use its own identifier; only the suffix makes it Debug.
    #expect(AppFlavor(bundleIdentifier: "org.example.dualcontrol") == .release)
    #expect(AppFlavor(bundleIdentifier: "org.example.dualcontrol.debug") == .debug)
    #expect(AppFlavor(bundleIdentifier: "") == .release)
    #expect(AppFlavor.release.supportFolderName == "DualControl")
    #expect(AppFlavor.debug.supportFolderName == "DualControl-Debug")
    #expect(Set(AppFlavor.allCases.map(\.supportFolderName)).count == AppFlavor.allCases.count)
}

@Test func theEnclosingBundleIsFoundFromTheShimOrTheAppExecutable() {
    #expect(
        AppBundle.enclosing(executable: "/Applications/DualControl.app/Contents/Helpers/dualcontrol-shim")
            == "/Applications/DualControl.app"
    )
    #expect(
        AppBundle.enclosing(executable: "/Users/alex/Applications/Dual Control (Debug).app/Contents/MacOS/x")
            == "/Users/alex/Applications/Dual Control (Debug).app"
    )
    #expect(AppBundle.enclosing(executable: "/X.app/Contents/Helpers/dualcontrol-shim") == "/X.app")
}

@Test func aShimOutsideABundleHasNone() {
    for path in [
        "/Users/alex/dev/.build/release/dualcontrol-shim",
        "/Users/alex/.local/bin/dualcontrol-shim",
        "dualcontrol-shim",
        "relative/X.app/Contents/Helpers/dualcontrol-shim",
        "/X.app/Contents/Resources/dualcontrol-shim",
        "/X.app/Helpers/dualcontrol-shim",
        "/.app/Contents/Helpers/dualcontrol-shim",
        "/Xapp/Contents/Helpers/dualcontrol-shim",
        "/X.app/Contents/Helpers/",
        "/a//X.app/Contents/Helpers/dualcontrol-shim",
        "/a/../X.app/Contents/Helpers/dualcontrol-shim",
        "",
    ] {
        #expect(AppBundle.enclosing(executable: path) == nil, "\(path)")
    }
}

@Test func translocationAndDiskImagesAreDetected() {
    let home = "/Users/alex"
    let translocated = "/private/var/folders/xy/T/AppTranslocation/1234-ABCD/d/DualControl.app"
    #expect(
        AppBundle.locationProblem(bundle: translocated, home: home, readOnlyVolume: true, quarantined: true)
            == .translocated
    )
    #expect(
        AppBundle.locationProblem(
            bundle: "/Volumes/Dual Control/DualControl.app",
            home: home,
            readOnlyVolume: true,
            quarantined: false
        ) == .readOnlyVolume
    )
    // Translocated in Applications too: the fix is a move in Finder, not "move it to Applications".
    let translocation = AppBundle.LocationProblem.translocated.message
    #expect(translocation.contains("Quit Dual Control, then in Finder drag it into Applications"))
    #expect(translocation.contains("if it is already there, out to the Desktop and back in"))
    #expect(!translocation.contains("Move Dual Control to Applications"))
    #expect(AppBundle.LocationProblem.readOnlyVolume.message.contains("Move Dual Control to Applications"))
}

@Test func aQuarantinedCopyIsFineOnlyInAnApplicationsFolder() {
    let home = "/Users/alex"
    func problem(_ bundle: String, quarantined: Bool) -> AppBundle.LocationProblem? {
        AppBundle.locationProblem(bundle: bundle, home: home, readOnlyVolume: false, quarantined: quarantined)
    }
    #expect(problem("/Applications/DualControl.app", quarantined: true) == nil)
    #expect(problem("/Users/alex/Applications/DualControl.app", quarantined: true) == nil)
    #expect(problem("/Users/alex/Downloads/DualControl.app", quarantined: true) == .quarantined)
    #expect(problem("/Applications/Tools/DualControl.app", quarantined: true) == .quarantined)
    #expect(problem("/Users/x/Applications/DualControl.app", quarantined: true) == .quarantined)
    // A local build is not quarantined and may run from anywhere, e.g. Xcode's build folder.
    #expect(problem("/Users/alex/Library/Developer/Xcode/DerivedData/b/Debug/X.app", quarantined: false) == nil)
}

@Test func onlyTheOwnerOrAnAdminMayChangeTheBundle() {
    func problem(owner: UInt32 = 501, group: UInt32 = 20, mode: UInt16 = 0o755, link: Bool = false, acl: Bool = false)
        -> String?
    {
        AppBundle.writeProblem(owner: owner, group: group, mode: mode, isLink: link, hasAllowingACL: acl, user: 501)
    }
    #expect(problem() == nil)
    #expect(problem(owner: 0, group: 80, mode: 0o775) == nil)  // /Applications
    #expect(problem(mode: 0o644) == nil)
    #expect(problem(owner: 502) == "is owned by another user (uid 502)")
    #expect(problem(mode: 0o757) == "is writable by everyone")
    #expect(problem(mode: 0o775) == "is writable by group 20")
    #expect(problem(mode: 0o4755) == "is set-id")
    #expect(problem(acl: true) == "has an ACL entry that lets others in")
    // A link's mode is always 0755 on macOS and means nothing; its owner and ACL still count.
    #expect(problem(mode: 0o777, link: true) == nil)
    #expect(problem(owner: 502, mode: 0o777, link: true) != nil)
}
