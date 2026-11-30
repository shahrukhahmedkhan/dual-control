#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import Foundation

    /// D16: applies `DeveloperSharing` as the owner (no root). The first pass makes the work folders and runs the
    /// quick steps; the background pass shares the rest of the Developer folder one folder at a time and records
    /// each one, so a quit only loses the folder in progress. Blocking: call it off the main thread.
    public struct DeveloperSharingRunner: Sendable {
        /// Where the background pass records its progress: the app's support folder.
        public static func progressFile(supportFolder: String) -> String { supportFolder + "/sharing.json" }

        let plan: DeveloperSharing
        let progressFile: String
        let agent: String

        /// A runner for the owner `guide` describes. Only tests pass another `agent`.
        public init(guide: SetupGuide, progressFile: String, agent: String = AgentEnvironment.user) {
            plan = DeveloperSharing(guide: guide)
            self.progressFile = progressFile
            self.agent = agent
        }

        /// Makes the agent's work folders (the owner's) and runs the first steps; `sessionFolder` (resolved) is
        /// shared too. Returns a problem with its fix, or `nil`.
        public func shareFirst(sessionFolder: String?) -> String? {
            guard getpwnam(agent) != nil else { return "The agent user does not exist yet. Click Set up first." }
            let work = plan.developer + "/" + SessionScope.workAreaFolderName
            guard !UninstallGate.isClosed(work) else { return UninstallGate.refusal }
            for folder in [plan.developer, work, work + "/agent-home", work + "/tmp"] {
                var info = stat()
                if lstat(folder, &info) != 0, mkdir(folder, 0o755) != 0, errno != EEXIST {
                    return "\(folder) could not be made."
                }
                guard SetupCheck.isOwnedDirectory(folder) else {
                    return "\(folder) is not a folder of yours. Move it away, then click Set up again."
                }
            }
            var repo = stat()
            let repoExists =
                lstat(plan.developer + "/" + SessionScope.protectedFolderName, &repo) == 0
                && repo.st_mode & S_IFMT == S_IFDIR
            for step in plan.firstSteps(repoExists: repoExists, sessionFolder: sessionFolder) {
                if let problem = run(step) { return problem }
            }
            return nil
        }

        /// Shares one session folder (resolved) recursively, unless the background pass already covered it.
        public func shareSession(_ folder: String) -> String? {
            let rest = folder.dropFirst(plan.developer.count + 1)
            let top = rest.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
            if progress().done.contains(top) { return nil }
            guard let step = plan.firstSteps(repoExists: false, sessionFolder: folder).last,
                step == .allow(folder, recursive: true)
            else { return nil }
            return run(step)
        }

        /// The names of the folders and files directly in the Developer folder, links left out.
        public func children() -> [String] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: plan.developer)) ?? []
            return names.filter { name in
                var info = stat()
                return lstat(plan.developer + "/" + name, &info) == 0 && info.st_mode & S_IFMT != S_IFLNK
            }
        }

        /// The recorded progress, empty if there is none for this Developer folder.
        public func progress() -> DeveloperSharing.Progress {
            guard let data = FileManager.default.contents(atPath: progressFile),
                let saved = try? JSONDecoder().decode(DeveloperSharing.Progress.self, from: data),
                saved.developer == plan.developer
            else { return DeveloperSharing.Progress(developer: plan.developer) }
            return saved
        }

        /// The background pass: every folder still to share, one at a time, recording each. Stops quietly when
        /// `isCancelled` says so. `onProgress` gets the share done, 0…1. Returns a problem, or `nil`.
        public func shareRest(isCancelled: () -> Bool, onProgress: (Double) -> Void) -> String? {
            let children = children()
            var progress = progress()
            onProgress(progress.fraction(children: children))
            for folder in plan.backgroundFolders(children: children, done: progress.done) {
                if isCancelled() { return nil }
                var info = stat()
                if lstat(folder, &info) == 0, info.st_mode & S_IFMT != S_IFLNK {
                    if let problem = run(.allow(folder, recursive: true)) { return problem }
                }
                progress.done.insert(String(folder.dropFirst(plan.developer.count + 1)))
                save(progress)
                onProgress(progress.fraction(children: children))
            }
            return nil
        }

        /// Runs one step. A recursive allow that meets files it cannot change (the agent's own, say) still counts as
        /// done: it only leaves the agent with less access. A deny or a single-folder allow must succeed.
        private func run(_ step: DeveloperSharing.Step) -> String? {
            let argv = plan.argv(step, agent: agent)
            guard let result = Subprocess.run(argv) else { return "\(argv[0]) could not be started." }
            guard result.status == 0 || step.isBestEffort else {
                let path: String
                switch step {
                case .deny(let target), .allow(let target, _): path = target
                }
                return "Setting the ACL for \(agent) on \(path) failed: \(result.output.prefix(200))"
            }
            return nil
        }

        private func save(_ progress: DeveloperSharing.Progress) {
            let folder = (progressFile as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(
                atPath: folder,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            guard let data = try? JSONEncoder().encode(progress) else { return }
            try? data.write(to: URL(fileURLWithPath: progressFile), options: .atomic)
        }
    }
#endif
