#if canImport(Darwin)
    import CryptoKit
    import Darwin
    import Foundation
    import Testing

    @testable import DualControlCore
    @testable import DualControlSandbox

    /// D17: the owner's Python for `esp_idf_install`. A fake owner home as in `ClaudeCodeStoreTests`, and small
    /// archives laid out like python-build-standalone's (`python/bin/python3.12`, with relative links); the kernel
    /// enforces the profiles for any user, so the tests run as the test user.
    private final class Fixture {
        let base: String
        let scope: SessionScope
        let store: PythonToolchainStore
        let sandbox: Sandbox

        var install: String { PythonToolchain.install(scope: scope) }

        init() throws {
            var template = Array("/tmp/dc-test-XXXXXX".utf8CString)
            let made = try #require(mkdtemp(&template).map { String(cString: $0) })
            base = try #require(RealPath.resolve(made))
            for folder in [
                "/home/Developer/p", "/home/Developer/.dual-control/agent-home", "/home/Developer/.dual-control/tmp",
                "/downloads",
            ] {
                try FileManager.default.createDirectory(atPath: base + folder, withIntermediateDirectories: true)
            }
            scope = try ResolvedScope.make(choosing: base + "/home/Developer/p", ceiling: base + "/home/Developer")
            store = PythonToolchainStore(scope: scope, denyACLUser: nil)
            sandbox = Sandbox(scope: scope, toolchains: Toolchain.readPaths())
        }

        deinit {
            try? FileManager.default.removeItem(atPath: base)
        }

        /// An archive of a folder laid out by `make` (called with the folder that holds `python/`), and its SHA-256.
        func archive(_ make: (String) throws -> Void) throws -> (file: String, sha256: String) {
            let source = base + "/src-\(UInt32.random(in: .min ... .max))"
            try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
            try make(source)
            let file = base + "/downloads/python-\(UInt32.random(in: .min ... .max)).tar.gz"
            // Entries named `python/...`, as in the release (not `./python/...`).
            let names = try FileManager.default.contentsOfDirectory(atPath: source)
            let run = Subprocess.run(["/usr/bin/tar", "-c", "-z", "-f", file, "-C", source] + names)
            #expect(run?.status == 0)
            let digest = SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: file)))
            return (file, digest.map { String(format: "%02x", $0) }.joined())
        }

        /// A minimal Python: a script interpreter that prints its version, with the usual links.
        func python(in source: String) throws {
            let bin = source + "/python/bin"
            try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: source + "/python/lib", withIntermediateDirectories: true)
            try Data("#!/bin/sh\necho DC-PYTHON 3.12\n".utf8).write(to: URL(fileURLWithPath: bin + "/python3.12"))
            chmod(bin + "/python3.12", 0o6775)
            try Data("x\n".utf8).write(to: URL(fileURLWithPath: source + "/python/lib/os.py"))
            chmod(source + "/python/lib/os.py", 0o666)
            symlink("python3.12", bin + "/python3")
        }

        func sh(_ script: String) throws -> SandboxRun {
            try sandbox.run(["/bin/sh", "-c", script], kind: .changing, cwd: scope.root)
        }

        func leftovers() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: scope.toolchains)) ?? []).filter {
                $0.hasPrefix(".")
            }
        }
    }

    extension Result {
        fileprivate var failure: Failure? {
            guard case .failure(let failure) = self else { return nil }
            return failure
        }
    }

    @Suite struct PythonToolchainStoreTests {
        @Test func anArchiveIsUnpackedLockedHashedAndRunsAsTheAgentWhoCannotChangeIt() throws {
            let fixture = try Fixture()
            let archive = try fixture.archive(fixture.python)
            let digest = try fixture.store.install(from: archive.file, sha256: archive.sha256).get()
            #expect(!FileManager.default.fileExists(atPath: archive.file))
            #expect(fixture.leftovers().isEmpty)
            #expect(try fixture.store.verify().get() == digest)
            #expect(fixture.store.isInstalled)

            // Locked: the owner's, set-id and others' write bits gone, links kept.
            var info = stat()
            #expect(lstat(PythonToolchain.python(scope: fixture.scope), &info) == 0)
            #expect(info.st_mode & 0o7777 == 0o755 && info.st_uid == getuid())
            #expect(lstat(fixture.install + "/lib/os.py", &info) == 0 && info.st_mode & 0o7777 == 0o644)
            #expect(OwnerToolchainStore.linkTarget(fixture.install + "/bin/python3") == "python3.12")

            // The agent runs it and cannot change it.
            let python = PythonToolchain.python(scope: fixture.scope)
            #expect(try fixture.sh("'\(fixture.install)/bin/python3'").output.contains("DC-PYTHON 3.12"))
            let write = try fixture.sh("echo DC-TEST >> '\(python)'; touch '\(fixture.install)/bin/new'")
            #expect(write.status != 0 && write.output.contains("Operation not permitted"))
            #expect(!FileManager.default.fileExists(atPath: fixture.install + "/bin/new"))
        }

        @Test func anArchiveThatDoesNotMatchThePinIsRefused() throws {
            let fixture = try Fixture()
            let archive = try fixture.archive(fixture.python)
            let failure = fixture.store.install(from: archive.file, sha256: String(repeating: "0", count: 64)).failure
            #expect(failure?.description.contains("SHA-256") == true)
            #expect(!FileManager.default.fileExists(atPath: fixture.install))
            #expect(fixture.leftovers().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: archive.file))
            // The pinned hash is the default.
            let pinned = try fixture.archive(fixture.python)
            #expect(fixture.store.install(from: pinned.file).failure?.description.contains("SHA-256") == true)
        }

        @Test(arguments: ["/etc/passwd", "../../agent-home", "../../../../../../../etc"])
        func aLinkOutOfTheInstallIsRefused(_ target: String) throws {
            let fixture = try Fixture()
            let archive = try fixture.archive { source in
                try fixture.python(in: source)
                symlink(target, source + "/python/bin/escape")
            }
            #expect(fixture.store.install(from: archive.file, sha256: archive.sha256).failure != nil)
            #expect(!FileManager.default.fileExists(atPath: fixture.install))
            #expect(fixture.leftovers().isEmpty)
        }

        @Test func anArchiveWithoutThePythonFolderIsRefused() throws {
            let fixture = try Fixture()
            let archive = try fixture.archive { source in
                try Data("x".utf8).write(to: URL(fileURLWithPath: source + "/other"))
            }
            #expect(fixture.store.install(from: archive.file, sha256: archive.sha256).failure != nil)
            #expect(!FileManager.default.fileExists(atPath: fixture.install))
            #expect(fixture.leftovers().isEmpty)
        }

        @Test func aChangedInstallNoLongerVerifies() throws {
            let fixture = try Fixture()
            #expect(fixture.store.verify().failure != nil)
            let archive = try fixture.archive(fixture.python)
            _ = try fixture.store.install(from: archive.file, sha256: archive.sha256).get()
            OwnerToolchainStore.forget(fixture.install)
            try Data("changed\n".utf8).write(to: URL(fileURLWithPath: fixture.install + "/lib/os.py"))
            #expect(fixture.store.verify().failure?.description.contains("recorded hash") == true)
        }

        /// The real release, if DC_PYTHON_ARCHIVE names a downloaded copy of it (not downloaded by the tests).
        @Test(.enabled(if: ProcessInfo.processInfo.environment["DC_PYTHON_ARCHIVE"] != nil))
        func thePinnedReleaseInstallsAndRunsSandboxed() throws {
            let fixture = try Fixture()
            let source = try #require(ProcessInfo.processInfo.environment["DC_PYTHON_ARCHIVE"])
            let file = fixture.base + "/downloads/python.tar.gz"
            try FileManager.default.copyItem(atPath: source, toPath: file)
            _ = try fixture.store.install(from: file).get()
            let python = PythonToolchain.python(scope: fixture.scope)
            let run = try fixture.sh(
                "'\(python)' -c 'import ssl, sqlite3, venv; print(\"DC-PY\", ssl.OPENSSL_VERSION)'"
            )
            #expect(run.status == 0 && run.output.contains("DC-PY"), "\(run.output)")
        }

        @Test func aNewInstallReplacesTheEarlierOne() throws {
            let fixture = try Fixture()
            let first = try fixture.archive(fixture.python)
            let one = try fixture.store.install(from: first.file, sha256: first.sha256).get()
            let second = try fixture.archive { source in
                try fixture.python(in: source)
                try Data("y\n".utf8).write(to: URL(fileURLWithPath: source + "/python/lib/new.py"))
            }
            let two = try fixture.store.install(from: second.file, sha256: second.sha256).get()
            #expect(one != two)
            #expect(try fixture.store.verify().get() == two)
            #expect(fixture.leftovers().isEmpty)
        }
    }
#endif
