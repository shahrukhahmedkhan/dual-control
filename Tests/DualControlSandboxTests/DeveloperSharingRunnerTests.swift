#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import Foundation
    import Testing

    @testable import DualControlSandbox

    /// A fake home with a Developer folder holding the repo (with a file in it), two projects and the work area's
    /// locked toolchains folder. `_www` stands in for the agent.
    private struct Fixture {
        let base: String
        let guide: SetupGuide
        let runner: DeveloperSharingRunner
        var developer: String { guide.developer }
        var repo: String { developer + "/dual-control" }

        init() throws {
            var template = Array("/tmp/dc-test-XXXXXX".utf8CString)
            let made = try #require(mkdtemp(&template).map { String(cString: $0) })
            base = try #require(RealPath.resolve(made))
            let name = String(cString: try #require(getpwuid(getuid())).pointee.pw_name)
            guide = try #require(SetupGuide(ownerUser: name, ownerHome: base))
            let manager = FileManager.default
            for folder in ["dual-control/Sources", "a/deep/er", "b", ".dual-control/toolchains"] {
                try manager.createDirectory(atPath: base + "/Developer/" + folder, withIntermediateDirectories: true)
            }
            try Data("x".utf8).write(to: URL(fileURLWithPath: base + "/Developer/dual-control/Sources/f.swift"))
            try Data("x".utf8).write(to: URL(fileURLWithPath: base + "/Developer/a/deep/er/f"))
            // Links out of the Developer folder, to things of the owner's: never followed.
            try manager.createDirectory(atPath: base + "/outside", withIntermediateDirectories: true)
            try Data("x".utf8).write(to: URL(fileURLWithPath: base + "/outside/secret"))
            #expect(symlink(base + "/outside", base + "/Developer/link") == 0)
            #expect(symlink(base + "/outside/secret", base + "/Developer/a/deep/secret-link") == 0)
            #expect(symlink(base + "/outside", base + "/Developer/b/folder-link") == 0)
            #expect(symlink(base + "/outside/secret", base + "/Developer/dual-control/Sources/link") == 0)
            runner = DeveloperSharingRunner(
                guide: guide,
                progressFile: base + "/support/sharing.json",
                agent: "_www"
            )
        }

        func remove() { try? FileManager.default.removeItem(atPath: base) }
    }

    /// The agent's entries on `path`, in order, e.g. ["deny", "allow"].
    private func entries(_ path: String) -> [String] {
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return [] }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard var wanted = SetupCheck.uuid(ofUser: "_www") else { return [] }
        var found: [String] = []
        var entry: acl_entry_t?
        var which = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(acl, Int32(which), &entry) == 0, let current = entry {
            which = ACL_NEXT_ENTRY.rawValue
            guard let qualifier = acl_get_qualifier(current) else { continue }
            let mine = withUnsafeBytes(of: &wanted) { memcmp(qualifier, $0.baseAddress, 16) == 0 }
            acl_free(qualifier)
            var tag = ACL_UNDEFINED_TAG
            guard mine, acl_get_tag_type(current, &tag) == 0 else { continue }
            found.append(tag == ACL_EXTENDED_DENY ? "deny" : "allow")
        }
        return found
    }

    @Test func theFirstPassDeniesTheRepoAndSharesOnlyWhatTheSessionNeeds() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        #expect(fixture.runner.shareFirst(sessionFolder: fixture.developer + "/b") == nil)
        let work = fixture.developer + "/.dual-control"
        // The work folders exist and are the owner's.
        #expect(SetupCheck.isOwnedDirectory(work + "/agent-home"))
        #expect(SetupCheck.isOwnedDirectory(work + "/tmp"))
        // The repo: deny only, down to its files.
        #expect(entries(fixture.repo) == ["deny"])
        #expect(entries(fixture.repo + "/Sources/f.swift") == ["deny"])
        #expect(SetupCheck.aclDenies(user: "_www", on: fixture.repo))
        // The Developer folder: an inheriting allow, which reaches only what is made later.
        #expect(SetupCheck.aclGrants(user: "_www", on: fixture.developer))
        #expect(entries(fixture.developer + "/a").isEmpty)
        // The session folder and the agent's own folders: shared.
        #expect(SetupCheck.aclGrants(user: "_www", on: fixture.developer + "/b"))
        #expect(SetupCheck.aclGrants(user: "_www", on: work + "/agent-home"))
        #expect(SetupCheck.aclGrants(user: "_www", on: work + "/tmp"))
        // The locked toolchains folder is untouched.
        #expect(entries(work + "/toolchains").isEmpty)
        // A folder made later inherits the allow.
        try FileManager.default.createDirectory(atPath: fixture.developer + "/new", withIntermediateDirectories: false)
        #expect(entries(fixture.developer + "/new") == ["allow"])
    }

    @Test func theBackgroundPassSharesTheRestAndNeverTheRepo() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        #expect(fixture.runner.shareFirst(sessionFolder: nil) == nil)
        #expect(!fixture.runner.progress().isFinished(children: fixture.runner.children()))
        var seen: [Double] = []
        #expect(fixture.runner.shareRest(isCancelled: { false }, onProgress: { seen.append($0) }) == nil)
        #expect(seen.last == 1)
        #expect(entries(fixture.developer + "/a/deep/er/f") == ["allow"])
        #expect(entries(fixture.developer + "/b") == ["allow"])
        #expect(entries(fixture.repo) == ["deny"])
        #expect(entries(fixture.repo + "/Sources/f.swift") == ["deny"])
        #expect(entries(fixture.developer + "/.dual-control/toolchains").isEmpty)
        #expect(fixture.runner.progress().isFinished(children: fixture.runner.children()))
        // No link is followed: what they point to outside the Developer folder gets nothing.
        #expect(entries(fixture.base + "/outside").isEmpty)
        #expect(entries(fixture.base + "/outside/secret").isEmpty)
    }

    @Test func theFirstPassFollowsNoLinkEither() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        #expect(fixture.runner.shareFirst(sessionFolder: fixture.developer + "/b") == nil)
        #expect(entries(fixture.base + "/outside").isEmpty)
        #expect(entries(fixture.base + "/outside/secret").isEmpty)
    }

    /// A file whose ACL cannot change (here: locked; in real use: one the agent owns) does not stop the sharing.
    @Test func whatCannotBeSharedIsSkipped() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let locked = fixture.developer + "/b/locked"
        try Data("x".utf8).write(to: URL(fileURLWithPath: locked))
        #expect(chflags(locked, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(locked, 0) }
        try Data("x".utf8).write(to: URL(fileURLWithPath: fixture.developer + "/b/ok"))
        #expect(fixture.runner.shareFirst(sessionFolder: fixture.developer + "/b") == nil)
        #expect(entries(fixture.developer + "/b/ok") == ["allow"])
        #expect(fixture.runner.shareRest(isCancelled: { false }, onProgress: { _ in }) == nil)
        #expect(fixture.runner.progress().isFinished(children: fixture.runner.children()))
    }

    /// The deny is not best-effort: if it cannot land everywhere in the repo, nothing is shared.
    @Test func aDenyThatFailsStopsEverything() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let locked = fixture.repo + "/Sources/f.swift"
        #expect(chflags(locked, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(locked, 0) }
        let problem = try #require(fixture.runner.shareFirst(sessionFolder: fixture.developer + "/b"))
        #expect(problem.contains("dual-control"))
        #expect(entries(fixture.developer).isEmpty)
        #expect(entries(fixture.developer + "/b").isEmpty)
    }

    @Test func theBackgroundPassResumesAfterAQuit() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        #expect(fixture.runner.shareFirst(sessionFolder: nil) == nil)
        var calls = 0
        // Stops after the first folder, as if the app quit.
        _ = fixture.runner.shareRest(
            isCancelled: {
                calls += 1
                return calls > 1
            },
            onProgress: { _ in }
        )
        let done = fixture.runner.progress().done
        #expect(done == ["a"])
        #expect(entries(fixture.developer + "/b").isEmpty)
        // A new runner (a relaunch) goes on with the rest.
        let again = DeveloperSharingRunner(
            guide: fixture.guide,
            progressFile: fixture.base + "/support/sharing.json",
            agent: "_www"
        )
        #expect(again.shareRest(isCancelled: { false }, onProgress: { _ in }) == nil)
        #expect(entries(fixture.developer + "/b") == ["allow"])
        #expect(again.progress().isFinished(children: again.children()))
    }

    @Test func progressForAnotherDeveloperFolderIsIgnored() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(atPath: fixture.base + "/support", withIntermediateDirectories: true)
        var other = DeveloperSharing.Progress(developer: "/Users/x/Developer")
        other.done = ["a", "b"]
        try JSONEncoder().encode(other).write(to: URL(fileURLWithPath: fixture.base + "/support/sharing.json"))
        #expect(fixture.runner.progress().done.isEmpty)
    }

    @Test func aMissingAgentFailsWithAReason() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let runner = DeveloperSharingRunner(
            guide: fixture.guide,
            progressFile: fixture.base + "/support/sharing.json",
            agent: "dc-test-no-such-user"
        )
        let problem = try #require(runner.shareFirst(sessionFolder: nil))
        #expect(problem.contains("Set up"))
        #expect(entries(fixture.developer).isEmpty)
    }

    /// D28: what an Uninstall leaves on macOS 26 before the owner runs the remaining command: the agent user is
    /// still there, its work area (and so its home) is gone and nothing is shared. Set up's first pass makes the
    /// work area again, so the agent's home exists, and shares as on a fresh Mac.
    @Test func setUpAfterAnUnfinishedUninstallMakesTheWorkAreaAgain() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let work = fixture.developer + "/" + SessionScope.workAreaFolderName
        try FileManager.default.removeItem(atPath: work)
        #expect(fixture.runner.shareFirst(sessionFolder: fixture.developer + "/b") == nil)
        for folder in [work, work + "/agent-home", work + "/tmp"] {
            #expect(SetupCheck.isOwnedDirectory(folder), "\(folder)")
        }
        #expect(SetupCheck.aclGrants(user: "_www", on: fixture.developer))
        #expect(SetupCheck.aclGrants(user: "_www", on: work + "/agent-home"))
        #expect(SetupCheck.aclGrants(user: "_www", on: work + "/tmp"))
        #expect(SetupCheck.aclDenies(user: "_www", on: fixture.repo))
    }
#endif
