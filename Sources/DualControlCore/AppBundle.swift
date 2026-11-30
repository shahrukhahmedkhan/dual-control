/// D15a: which build of the app a process belongs to. Release and Debug each keep their own support folder (socket,
/// audit log), so a Debug copy can never answer a shim from the released app. The shim takes its build from the app
/// it sits in, never from its environment or arguments.
public enum AppFlavor: String, Sendable, Equatable, CaseIterable {
    /// The released app, and a shim outside any app (`swift build`).
    case release
    /// A Debug build from Xcode.
    case debug

    /// The released app's bundle identifier.
    public static let releaseBundleIdentifier = "dev.dualcontrol.app"
    /// The Debug build's bundle identifier.
    public static let debugBundleIdentifier = "dev.dualcontrol.app.debug"

    /// The build a bundle identifier names: Debug for one ending in `.debug`, Release for any other (a build from
    /// source may use its own identifier).
    public init(bundleIdentifier: String) {
        self = bundleIdentifier.hasSuffix(".debug") ? .debug : .release
    }

    /// The build's folder in `~/Library/Application Support`.
    public var supportFolderName: String {
        switch self {
        case .release: "DualControl"
        case .debug: "DualControl-Debug"
        }
    }
}

/// The app bundle as paths and rules. The checks on disk are `AppBundleCheck` in DualControlSandbox.
public enum AppBundle {
    /// The shim, relative to the bundle.
    public static let shimPath = "Contents/Helpers/dualcontrol-shim"
    /// The shared terminal's tmux (D17), relative to the bundle.
    public static let tmuxPath = "Contents/Helpers/tmux"
    /// The bundle's Info.plist, relative to the bundle.
    public static let infoPlistPath = "Contents/Info.plist"
    /// The `admin` group, whose members may change apps in /Applications.
    public static let adminGroup: UInt32 = 80

    /// The `.app` folder an executable at `<name>.app/Contents/Helpers/<file>` or `<name>.app/Contents/MacOS/<file>`
    /// sits in, or `nil` for any other place (e.g. a `swift build` shim). `path` must be absolute and resolved.
    public static func enclosing(executable path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let count = parts.count
        guard path.hasPrefix("/"), count >= 5, !parts.dropFirst().contains(where: { $0.isEmpty || $0 == ".." }),
            parts[count - 2] == "Helpers" || parts[count - 2] == "MacOS", parts[count - 3] == "Contents",
            parts[count - 4].hasSuffix(".app"), parts[count - 4].count > ".app".count
        else { return nil }
        return parts[..<(count - 3)].joined(separator: "/")
    }

    /// The bundle whose own tmux `path` is (`<name>.app/Contents/Helpers/tmux`, absolute and resolved), or `nil`.
    public static func bundle(ofTmux path: String) -> String? {
        guard let bundle = enclosing(executable: path), path == bundle + "/" + tmuxPath else { return nil }
        return bundle
    }

    /// Why the app should be moved before it is connected.
    public enum LocationProblem: Sendable, Equatable {
        /// macOS runs it from App Translocation's random, read-only copy, which disappears.
        case translocated
        /// It runs from a read-only volume, e.g. the disk image it came on.
        case readOnlyVolume
        /// It is still quarantined (downloaded) and not in an Applications folder.
        case quarantined

        /// What the owner sees, with the fix.
        public var message: String {
            let fix = "Move Dual Control to Applications, then open it from there."
            switch self {
            // Copied in Terminal or by another app, a download is translocated even in Applications; a move in
            // Finder is what tells macOS the owner put it there.
            case .translocated:
                return "macOS runs this copy from a temporary place (App Translocation) because it was not moved in "
                    + "Finder. Quit Dual Control, then in Finder drag it into Applications, or, if it is already "
                    + "there, out to the Desktop and back in. Then open it from Applications."
            case .readOnlyVolume: return "This copy runs from a read-only volume, such as its disk image. \(fix)"
            case .quarantined: return "This copy is a download that is not in an Applications folder. \(fix)"
            }
        }
    }

    /// Why the bundle at `bundle` (absolute, resolved) is in the wrong place, or `nil`. `home` is the owner's home.
    public static func locationProblem(
        bundle: String,
        home: String,
        readOnlyVolume: Bool,
        quarantined: Bool
    ) -> LocationProblem? {
        if bundle.contains("/AppTranslocation/") { return .translocated }
        if readOnlyVolume { return .readOnlyVolume }
        if quarantined, !isInApplications(bundle, home: home) { return .quarantined }
        return nil
    }

    /// True if `bundle` sits directly in /Applications or in the owner's ~/Applications.
    public static func isInApplications(_ bundle: String, home: String) -> Bool {
        guard let slash = bundle.lastIndex(of: "/") else { return false }
        let parent = String(bundle[..<slash])
        return parent == "/Applications" || parent == home + "/Applications"
    }

    /// Why one entry of the bundle, or the folder holding it, could be changed by someone other than `user` or an
    /// admin, or `nil`. A link's own mode means nothing; its owner still counts.
    public static func writeProblem(
        owner: UInt32,
        group: UInt32,
        mode: UInt16,
        isLink: Bool,
        hasAllowingACL: Bool,
        user: UInt32
    ) -> String? {
        if owner != user, owner != 0 { return "is owned by another user (uid \(owner))" }
        if !isLink {
            if mode & 0o002 != 0 { return "is writable by everyone" }
            if mode & 0o020 != 0, group != adminGroup { return "is writable by group \(group)" }
            if mode & 0o6000 != 0 { return "is set-id" }
        }
        if hasAllowingACL { return "has an ACL entry that lets others in" }
        return nil
    }
}
