#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import Foundation

    /// D15a: whether the app bundle is safe to point an MCP client at. Claude Desktop runs the bundled shim as the
    /// owner, so nobody else may be able to change it, and the app must stay where it is. Read-only; runs as the
    /// owner.
    public struct AppBundleCheck: Sendable, Equatable {
        /// The bundle, resolved.
        public let bundle: String
        /// The bundled shim.
        public let shim: String
        /// What is wrong, each with its fix. Empty if the shim may be connected.
        public let problems: [String]

        /// True if nothing is wrong.
        public var allowsConnect: Bool { problems.isEmpty }

        /// Most entries looked at before the check gives up (the bundle has a few dozen).
        static let maxEntries = 20_000

        /// Checks the app this process runs from.
        public static func runningApp() -> AppBundleCheck {
            run(bundle: Bundle.main.bundlePath, home: DeveloperCeiling.ownerHome() ?? "")
        }

        /// Checks the bundle at `bundle` for the owner `user` whose home is `home`: where it runs from, and every
        /// entry of it, plus the folder holding it (which could swap the whole bundle).
        public static func run(bundle path: String, home: String, user: uid_t = getuid()) -> AppBundleCheck {
            let bundle = RealPath.resolve(path) ?? path
            let shim = bundle + "/" + AppBundle.shimPath
            var problems: [String] = []

            var volume = statfs()
            let readOnly = statfs(bundle, &volume) == 0 && volume.f_flags & UInt32(MNT_RDONLY) != 0
            let quarantined = getxattr(bundle, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
            if let location = AppBundle.locationProblem(
                bundle: bundle,
                home: home,
                readOnlyVolume: readOnly,
                quarantined: quarantined
            ) {
                problems.append(location.message)
            }

            var info = stat()
            if lstat(shim, &info) != 0 || info.st_mode & S_IFMT != S_IFREG || info.st_mode & 0o100 == 0 {
                problems.append("The app has no shim at \(AppBundle.shimPath). Reinstall Dual Control.")
            }

            let fix = "Only you or an admin may be able to change the app. Reinstall it in Applications."
            var unsafe: [String] = []
            let parent = (bundle as NSString).deletingLastPathComponent
            if let why = writeProblem(parent, user: user) { unsafe.append("The folder holding the app \(why).") }
            if let why = writeProblem(bundle, user: user) { unsafe.append("The app \(why).") }
            var seen = 0
            let complete = walk(bundle) { entry in
                seen += 1
                if let why = writeProblem(entry, user: user) {
                    unsafe.append("\(entry.dropFirst(bundle.count + 1)) \(why).")
                }
                return seen < maxEntries && unsafe.count < 5
            }
            if !complete, unsafe.isEmpty { unsafe.append("The app could not be checked completely.") }
            if !unsafe.isEmpty { problems.append((unsafe.prefix(5) + [fix]).joined(separator: " ")) }
            return AppBundleCheck(bundle: bundle, shim: shim, problems: problems)
        }

        /// Why `path` could be changed by someone other than `user` or an admin, or `nil`.
        static func writeProblem(_ path: String, user: uid_t) -> String? {
            var info = stat()
            guard lstat(path, &info) == 0 else { return "cannot be read" }
            let isLink = info.st_mode & S_IFMT == S_IFLNK
            return AppBundle.writeProblem(
                owner: info.st_uid,
                group: info.st_gid,
                mode: UInt16(info.st_mode & 0o7777),
                isLink: isLink,
                hasAllowingACL: !isLink && OwnerToolchainStore.hasAllowingACL(path),
                user: user
            )
        }

        /// Calls `visit` with every entry under `folder`, never following links; false if it stopped early or a
        /// folder could not be listed.
        static func walk(_ folder: String, _ visit: (String) -> Bool) -> Bool {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return false }
            for name in names {
                let path = folder + "/" + name
                guard visit(path) else { return false }
                var info = stat()
                if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, !walk(path, visit) { return false }
            }
            return true
        }
    }
#endif
