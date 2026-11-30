/// D16: sharing the Developer folder with the agent, ordered for speed. The end state is the one the old copy-paste
/// step made (an inheriting allow on all of `~/Developer`, a deny on the Dual Control repo); only the order changes,
/// so the owner is not kept waiting:
/// 1. the deny on the repo, recursively, before any allow can reach it;
/// 2. the inheriting allow on `~/Developer` itself, not recursive (instant; everything made later inherits it);
/// 3. the work area: an inheriting entry on the folder itself, the agent's HOME and TMPDIR recursively;
/// 4. the chosen session folder, recursively, so the self-test can pass in seconds;
/// 5. every other folder in `~/Developer`, one at a time in the background, resumable after a quit.
///
/// The repo never gets an allow at all, and the work area's own locked folders (toolchains, git_sync) never get one
/// either. Runs as the owner: no admin rights are needed.
public struct DeveloperSharing: Sendable, Equatable {
    /// One `chmod +a`.
    public enum Step: Sendable, Equatable {
        /// The agent's deny entry, recursively.
        case deny(String)
        /// The agent's inheriting allow entry, on the folder alone or on everything in it.
        case allow(String, recursive: Bool)
    }

    /// How far the background pass got, kept by the app in its support folder.
    public struct Progress: Sendable, Equatable, Codable {
        /// The Developer folder it is for.
        public let developer: String
        /// Names of the folders in it that are done.
        public var done: Set<String>

        /// No folder done yet.
        public init(developer: String) {
            self.developer = developer
            self.done = []
        }

        /// True if every folder the background pass covers among `children` is done.
        public func isFinished(children: [String]) -> Bool {
            DeveloperSharing.covered(children).allSatisfy(done.contains)
        }

        /// The share of covered folders done, 1 when there are none.
        public func fraction(children: [String]) -> Double {
            let covered = DeveloperSharing.covered(children)
            guard !covered.isEmpty else { return 1 }
            return Double(covered.filter(done.contains).count) / Double(covered.count)
        }
    }

    /// The Developer folder.
    public let developer: String
    let workArea: String
    let repo: String
    let owner: String

    /// The plan for the owner `guide` describes.
    public init(guide: SetupGuide) {
        owner = guide.ownerUser
        developer = guide.developer
        workArea = guide.workArea
        repo = guide.protectedRepo
    }

    /// Steps 1–4. `repoExists`: whether the Dual Control repo is there to deny. `sessionFolder` (resolved) is shared
    /// only if it is a plain project folder: inside the Developer folder, outside the repo and the work area.
    public func firstSteps(repoExists: Bool, sessionFolder: String?) -> [Step] {
        var steps: [Step] = repoExists ? [.deny(repo)] : []
        steps += [
            .allow(developer, recursive: false),
            .allow(workArea, recursive: false),
            .allow(workArea + "/agent-home", recursive: true),
            .allow(workArea + "/tmp", recursive: true),
        ]
        if let folder = sessionFolder, SessionScope.isCanonical(folder),
            SessionScope.isStrictlyInside(folder, developer),
            !SessionScope.isSameOrInsideIgnoringCase(folder, repo),
            !SessionScope.isSameOrInsideIgnoringCase(folder, workArea)
        {
            steps.append(.allow(folder, recursive: true))
        }
        return steps
    }

    /// Step 5: the folders in the Developer folder still to share recursively, sorted, given the names of its
    /// `children` and those already `done`.
    public func backgroundFolders(children: [String], done: Set<String>) -> [String] {
        Self.covered(children).filter { !done.contains($0) }.map { developer + "/" + $0 }
    }

    /// The names among `children` the background pass covers: plain names, never the repo or the work area (any
    /// case, as APFS ignores it).
    static func covered(_ children: [String]) -> [String] {
        let skipped = [SessionScope.protectedFolderName, SessionScope.workAreaFolderName]
        return Set(children).filter { name in
            !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
                && !skipped.contains(name.lowercased())
        }.sorted()
    }

    /// The command for `step`. Absolute paths only; the rights never include changing permissions or owners. Only
    /// tests pass another `agent`.
    ///
    /// Recursive steps walk with `find` and never hand chmod a link: `chmod -R` puts the entry on whatever a link
    /// inside the tree points to, even outside the Developer folder. Recursive allows touch only the owner's own
    /// files; what the agent owns, it can use already.
    public func argv(_ step: Step, agent: String = AgentEnvironment.user) -> [String] {
        let noLinks = ["!", "-type", "l", "-exec", "/bin/chmod", "+a"]
        switch step {
        case .deny(let path):
            return ["/usr/bin/find", path] + noLinks + ["\(agent) deny \(SetupGuide.aclRights)", "{}", "+"]
        case .allow(let path, false):
            return ["/bin/chmod", "+a", "\(agent) allow \(SetupGuide.aclRights)", path]
        case .allow(let path, true):
            return ["/usr/bin/find", path, "-user", owner] + noLinks
                + ["\(agent) allow \(SetupGuide.aclRights)", "{}", "+"]
        }
    }
}

extension DeveloperSharing.Step {
    /// True if a failure only leaves the agent with less access, so the rest goes on: a recursive allow, which can
    /// meet files whose ACL the owner cannot change. A deny, or an allow on one folder, must succeed.
    public var isBestEffort: Bool {
        if case .allow(_, true) = self { return true }
        return false
    }
}
