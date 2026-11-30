#if canImport(Darwin)
    import CoreServices
    import Darwin
    import DualControlCore
    import Foundation

    /// D16: the read-only checks behind `dualcontrol-shim doctor` and the setup window. Nothing here changes
    /// anything or runs as the agent beyond SetupCheck's `sudo -l` probe; the sandbox self-test (which writes probe
    /// files) runs only when the app passes a session folder.
    public enum DoctorChecks {
        /// Every check, for the app at `bundle` (resolved; `nil`: the shim is not inside an app) and the owner whose
        /// home is `home`. With a `scope`, the sandbox self-test runs too. `localNetwork` is the app's Local Network
        /// state (D20); only the app can probe its own, so the command line leaves it out.
        public static func run(
            bundle: String?,
            home: String,
            scope: SessionScope?,
            progressFile: String,
            localNetwork: LocalNetworkAccess? = nil,
            setup: SetupCheck? = nil
        ) -> DoctorReport {
            let setup = setup ?? SetupCheck(bundle: bundle)
            var checks = [platform()]
            let bundleFix = "Install Dual Control in Applications and run the shim from inside the app."
            if let bundle {
                let check = AppBundleCheck.run(bundle: bundle, home: home)
                checks.append(
                    DoctorReport.Check(
                        id: "bundle",
                        title: "App bundle is safe to connect",
                        passed: check.allowsConnect,
                        detail: check.allowsConnect ? bundle : check.problems.joined(separator: " "),
                        fix: check.allowsConnect ? nil : "See above.",
                        after: [],
                        optional: false
                    )
                )
                checks.append(signature(bundle: bundle))
                checks.append(
                    copies(
                        bundle: bundle,
                        identifier: identifier(of: bundle) ?? "",
                        registered: registeredCopies(of: identifier(of: bundle))
                    )
                )
                checks.append(config(home: home, shim: bundle + "/" + AppBundle.shimPath))
            } else {
                checks.append(
                    DoctorReport.Check(
                        id: "bundle",
                        title: "App bundle is safe to connect",
                        passed: false,
                        detail: "this shim is not inside Dual Control.app",
                        fix: bundleFix,
                        after: [],
                        optional: false
                    )
                )
                for (id, title) in [
                    ("signature", "App signature is intact"), ("copies", "One copy of the app is registered"),
                    ("config", "Claude Desktop runs this shim"),
                ] {
                    checks.append(
                        DoctorReport.Check(
                            id: id,
                            title: title,
                            passed: false,
                            detail: "not checked",
                            fix: bundleFix,
                            after: ["bundle"],
                            optional: false
                        )
                    )
                }
            }

            let ceiling = SessionScope.developerCeiling(ownerHome: home).flatMap(RealPath.resolve)
            for item in setup.run(ceiling: scope?.ceiling ?? ceiling, scope: scope)
            where scope != nil || item.id != "sandbox" {
                checks.append(
                    DoctorReport.Check(
                        id: item.id,
                        title: item.title,
                        passed: item.passed,
                        detail: item.detail,
                        fix: DoctorReport.fix(for: item.id),
                        after: DoctorReport.after(id: item.id),
                        optional: false
                    )
                )
            }
            if let name = getpwuid(getuid()).map({ String(cString: $0.pointee.pw_name) }),
                let guide = SetupGuide(ownerUser: name, ownerHome: home)
            {
                checks.append(sharing(guide: guide, progressFile: progressFile))
            }
            checks.append(python(ceiling: scope?.ceiling ?? ceiling))
            checks.append(gh())
            if let localNetwork { checks.append(localNetwork.check) }
            return DoctorReport(checks)
        }

        /// Apple silicon and macOS 14 or newer.
        static func platform() -> DoctorReport.Check {
            var arm: Int32 = 0
            var size = MemoryLayout<Int32>.size
            let isArm = sysctlbyname("hw.optional.arm64", &arm, &size, nil, 0) == 0 && arm == 1
            let version = ProcessInfo.processInfo.operatingSystemVersion
            let passed = isArm && version.majorVersion >= 14
            return DoctorReport.Check(
                id: "platform",
                title: "Apple silicon, macOS 14 or newer",
                passed: passed,
                detail: "\(isArm ? "arm64" : "not Apple silicon"), macOS "
                    + "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
                fix: "Dual Control needs a Mac with Apple silicon and macOS 14 or newer.",
                after: [],
                optional: false
            )
        }

        /// `codesign --verify --deep --strict` on the bundle.
        static func signature(bundle: String) -> DoctorReport.Check {
            let result = Subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", bundle])
            let passed = result?.status == 0
            return DoctorReport.Check(
                id: "signature",
                title: "App signature is intact",
                passed: passed,
                detail: passed
                    ? "codesign verifies the app" : String((result?.output ?? "codesign failed").prefix(300)),
                fix: "Reinstall Dual Control: the app was changed after it was signed.",
                after: ["bundle"],
                optional: false
            )
        }

        /// Exactly `bundle` is registered with LaunchServices for its identifier, so macOS and the shim agree on
        /// which app is Dual Control.
        static func copies(bundle: String, identifier: String, registered: [String]) -> DoctorReport.Check {
            let others = registered.filter { $0 != bundle }.sorted()
            let passed = registered.contains(bundle) && others.isEmpty
            var detail = "only this copy is registered"
            if !registered.contains(bundle) { detail = "this copy is not registered with macOS" }
            if !others.isEmpty {
                let shown = others.prefix(3).joined(separator: ", ")
                detail =
                    "\(others.count) other cop\(others.count == 1 ? "y" : "ies") of \(identifier): \(shown)"
                    + (others.count > 3 ? ", …" : "")
            }
            let lsregister =
                "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
            return DoctorReport.Check(
                id: "copies",
                title: "One copy of the app is registered",
                passed: passed,
                detail: detail,
                fix: others.isEmpty
                    ? "Open Dual Control once from where it is installed."
                    : "Delete the other copies, or unregister each one: \(lsregister) -u <path>",
                after: ["bundle"],
                optional: false
            )
        }

        /// Claude Desktop's config runs exactly the shim at `shim`.
        static func config(home: String, shim: String) -> DoctorReport.Check {
            let file = ClaudeDesktopConfigFile(home: home)
            let fix = "In Dual Control, click Connect Claude Desktop, then restart Claude Desktop."
            let (passed, detail, why): (Bool, String, String?) =
                switch file.state(shim: shim) {
                case .success(.connected): (true, "the dual-control server runs \(shim)", nil)
                case .success(.missing): (false, "Claude Desktop has no dual-control server", nil)
                case .success(.pointsElsewhere(let other)):
                    (false, "the dual-control server runs \(other ?? "something else"), not this shim", nil)
                case .success(.differs): (false, "the dual-control server runs this shim with other settings", nil)
                case .failure(let problem): (false, problem.message, problem.message)
                }
            return DoctorReport.Check(
                id: "config",
                title: "Claude Desktop runs this shim",
                passed: passed,
                detail: detail,
                fix: why == nil ? fix : "See above.",
                after: ["bundle"],
                optional: false
            )
        }

        /// How far sharing the Developer folder got. In progress is a note: the agent can already work in the
        /// session folder.
        static func sharing(guide: SetupGuide, progressFile: String) -> DoctorReport.Check {
            let runner = DeveloperSharingRunner(guide: guide, progressFile: progressFile)
            let children = runner.children()
            let progress = runner.progress()
            let finished = progress.isFinished(children: children)
            let percent = Int((progress.fraction(children: children) * 100).rounded(.down))
            return DoctorReport.Check(
                id: "sharing",
                title: "The whole Developer folder is shared",
                passed: finished,
                detail: finished ? "done" : "\(percent)% shared so far",
                fix: "Keep Dual Control open: it shares the rest in the background and goes on after a quit.",
                after: ["acl"],
                optional: true
            )
        }

        /// Python for `esp_idf_install` only: the owner's (D17) in the toolchain folder under `ceiling`, else 3.10 or
        /// newer from Homebrew.
        static func python(ceiling: String?) -> DoctorReport.Check {
            let owned = ceiling.map {
                $0 + "/" + SessionScope.workAreaFolderName + "/toolchains/" + PythonToolchain.installName
                    + "/bin/python"
                    + PythonToolchain.version.split(separator: ".").prefix(2).joined(separator: ".")
            }
            let found = ((owned.map { [$0] } ?? []) + (10...14).reversed().map { "/opt/homebrew/bin/python3.\($0)" })
                .first(where: SetupCheck.isTrustedExecutable)
            return DoctorReport.Check(
                id: "python",
                title: "Python (ESP-IDF only)",
                passed: found != nil,
                detail: found ?? "Python is not installed",
                fix: "Only for esp_idf_install: open a session folder in Dual Control and click Install Python",
                after: [],
                optional: true
            )
        }

        /// The GitHub CLI, for pull requests only.
        static func gh() -> DoctorReport.Check {
            let found = GitHubCLI.find()
            return DoctorReport.Check(
                id: "gh",
                title: "GitHub CLI (pull requests only)",
                passed: found != nil,
                detail: found ?? "gh is not installed",
                fix: "Only for pull requests: brew install gh, then gh auth login",
                after: [],
                optional: true
            )
        }

        /// The bundle's identifier from its Info.plist.
        static func identifier(of bundle: String) -> String? {
            guard let data = FileManager.default.contents(atPath: bundle + "/" + AppBundle.infoPlistPath),
                let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { return nil }
            return info["CFBundleIdentifier"] as? String
        }

        /// Every app LaunchServices has registered for `identifier`, resolved.
        static func registeredCopies(of identifier: String?) -> [String] {
            guard let identifier, !identifier.isEmpty,
                let urls = LSCopyApplicationURLsForBundleIdentifier(identifier as CFString, nil)?
                    .takeRetainedValue() as? [URL]
            else { return [] }
            return urls.map { RealPath.resolve($0.path) ?? $0.path }
        }
    }
#endif
