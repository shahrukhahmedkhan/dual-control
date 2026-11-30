import Testing

@testable import DualControlCore

private let guide = SetupGuide(ownerUser: "alex", ownerHome: "/Users/alex")
private let developer = "/Users/alex/Developer"
private let repo = "/Users/alex/Developer/dual-control"

private func sharing() throws -> DeveloperSharing {
    DeveloperSharing(guide: try #require(guide))
}

/// True if applying `step` puts an allow entry on `path` (now, or by inheritance onto what exists below it).
private func allows(_ step: DeveloperSharing.Step, onto path: String) -> Bool {
    guard case .allow(let target, let recursive) = step else { return false }
    return target == path || (recursive && path.hasPrefix(target + "/"))
}

@Test func theFirstStepsDenyTheRepoBeforeAnyAllow() throws {
    let steps = try sharing().firstSteps(repoExists: true, sessionFolder: developer + "/p")
    #expect(
        steps == [
            .deny(repo),
            .allow(developer, recursive: false),
            .allow(developer + "/.dual-control", recursive: false),
            .allow(developer + "/.dual-control/agent-home", recursive: true),
            .allow(developer + "/.dual-control/tmp", recursive: true),
            .allow(developer + "/p", recursive: true),
        ]
    )
}

@Test(arguments: [nil, "/Users/alex/Developer/p", "/Users/alex/Developer/a/b"])
func noAllowEverLandsOnTheRepoBeforeItsDeny(_ session: String?) throws {
    let plan = try sharing()
    let first = plan.firstSteps(repoExists: true, sessionFolder: session)
    let deny = try #require(first.firstIndex(of: .deny(repo)))
    #expect(deny == 0)
    for (index, step) in first.enumerated() where index < deny {
        #expect(!allows(step, onto: repo))
    }
    // The background pass never touches the repo or anything in it, in any case.
    let later = plan.backgroundFolders(children: ["a", "dual-control", "Dual-Control", "z", ".dual-control"], done: [])
    #expect(later == [developer + "/a", developer + "/z"])
    for path in later {
        #expect(!allows(.allow(path, recursive: true), onto: repo))
        #expect(!allows(.allow(path, recursive: true), onto: repo + "/Sources"))
    }
    // The inheriting allow on the Developer folder is not recursive: it reaches only what is created later.
    #expect(first.contains(.allow(developer, recursive: false)))
    #expect(!first.contains(.allow(developer, recursive: true)))
}

@Test func withoutTheRepoThereIsNothingToDeny() throws {
    let steps = try sharing().firstSteps(repoExists: false, sessionFolder: nil)
    #expect(!steps.contains { if case .deny = $0 { true } else { false } })
    #expect(steps.first == .allow(developer, recursive: false))
}

@Test(
    arguments: [
        "/Users/alex/Developer", "/Users/alex/Developer/dual-control", "/Users/alex/Developer/dual-control/x",
        "/Users/alex/Developer/DUAL-CONTROL/x", "/Users/alex/Developer/.dual-control", "/Users/alex/Other",
        "/Users/alex/Developer/../x", "relative",
    ]
)
func aSessionFolderThatIsNotAPlainProjectGetsNoAllow(_ session: String) throws {
    let steps = try sharing().firstSteps(repoExists: true, sessionFolder: session)
    #expect(!steps.contains(.allow(session, recursive: true)))
    #expect(steps.count == 5)
}

@Test func theWorkAreaKeepsItsLockedFolders() throws {
    // toolchains and the git_sync folder are the owner's, with only a deny for the agent: no recursive allow may
    // reach them, so the work area itself gets only an inheriting entry and the agent's two folders get the rest.
    let steps = try sharing().firstSteps(repoExists: true, sessionFolder: nil)
    #expect(!steps.contains(.allow(developer + "/.dual-control", recursive: true)))
    #expect(try sharing().backgroundFolders(children: [".dual-control"], done: []).isEmpty)
}

@Test func theBackgroundPassResumesWhereItStopped() throws {
    let plan = try sharing()
    let children = ["c", "a", "b", "dual-control"]
    #expect(
        plan.backgroundFolders(children: children, done: []) == [developer + "/a", developer + "/b", developer + "/c"]
    )
    #expect(plan.backgroundFolders(children: children, done: ["a", "c"]) == [developer + "/b"])
    #expect(plan.backgroundFolders(children: children, done: ["a", "b", "c"]).isEmpty)
}

@Test(arguments: ["", ".", "..", "a/b", "a\0b"])
func oddFolderNamesAreSkipped(_ name: String) throws {
    #expect(try sharing().backgroundFolders(children: [name], done: []).isEmpty)
}

/// `chmod -R` follows links inside the tree and puts the entry on what they point to, so recursive steps walk with
/// `find`, which never hands chmod a link. Allows go only on the owner's own files.
@Test func eachStepUsesAbsolutePathsAndNeverALink() throws {
    let plan = try sharing()
    let rights = SetupGuide.aclRights
    #expect(
        plan.argv(.deny(repo))
            == [
                "/usr/bin/find", repo, "!", "-type", "l", "-exec", "/bin/chmod", "+a", "claude-agent deny \(rights)",
                "{}", "+",
            ]
    )
    #expect(
        plan.argv(.allow(developer, recursive: false))
            == ["/bin/chmod", "+a", "claude-agent allow \(rights)", developer]
    )
    #expect(
        plan.argv(.allow(developer + "/p", recursive: true))
            == [
                "/usr/bin/find", developer + "/p", "-user", "alex", "!", "-type", "l", "-exec", "/bin/chmod", "+a",
                "claude-agent allow \(rights)", "{}", "+",
            ]
    )
    #expect(!rights.contains("writesecurity") && !rights.contains("chown"))
}

@Test func onlyRecursiveAllowsAreBestEffort() {
    #expect(!DeveloperSharing.Step.deny(repo).isBestEffort)
    #expect(!DeveloperSharing.Step.allow(developer, recursive: false).isBestEffort)
    #expect(DeveloperSharing.Step.allow(developer + "/p", recursive: true).isBestEffort)
}

@Test func progressIsKeptPerDeveloperFolder() throws {
    var progress = DeveloperSharing.Progress(developer: developer)
    #expect(!progress.isFinished(children: ["a"]))
    progress.done.insert("a")
    #expect(progress.isFinished(children: ["a", "dual-control", ".dual-control"]))
    #expect(!progress.isFinished(children: ["a", "b"]))
    #expect(progress.fraction(children: ["a", "b", "dual-control"]) == 0.5)
    #expect(DeveloperSharing.Progress(developer: developer).fraction(children: []) == 1)
}
