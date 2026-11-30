#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import Foundation

    /// The owner's Python on disk (`PythonToolchain`, D17). Everything here runs as the owner, in the app; nothing in
    /// it runs Python.
    public struct PythonToolchainStore: Sendable {
        /// Why the install cannot be made or used.
        public struct Problem: Error, Equatable, CustomStringConvertible {
            /// Why, for the owner and the audit log.
            public let description: String

            /// A problem with this description.
            public init(description: String) {
                self.description = description
            }
        }

        let scope: SessionScope
        /// The user the toolchain folder's deny ACL names; `nil` (tests) adds none.
        let denyACLUser: String?

        /// The store for `scope`'s toolchain folder.
        public init(scope: SessionScope, denyACLUser: String?) {
            self.scope = scope
            self.denyACLUser = denyACLUser
        }

        private var toolchains: OwnerToolchainStore {
            OwnerToolchainStore(scope: scope, denyACLUser: denyACLUser)
        }

        /// Installs the downloaded archive `file`: it must be a regular file of at most
        /// `PythonToolchain.maxArchiveBytes` whose SHA-256 is the pinned one. It is copied as it is hashed, and the
        /// copy is unpacked; everything must be under `python/`, links must stay inside, and the result is locked and
        /// only then replaces an earlier install. Its hash is recorded next to it. The download is removed either
        /// way. The digest, or why not.
        public func install(from file: String) -> Result<String, Problem> {
            install(from: file, sha256: PythonToolchain.sha256)
        }

        func install(from file: String, sha256: String) -> Result<String, Problem> {
            defer { unlink(file) }
            let source = open(file, O_RDONLY | O_NOFOLLOW)
            guard source >= 0 else { return .failure(Problem(description: "the download cannot be opened")) }
            defer { close(source) }
            var info = stat()
            guard fstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                info.st_size <= PythonToolchain.maxArchiveBytes
            else { return .failure(Problem(description: "the download is not a file of a plausible size")) }
            if let problem = toolchains.prepareRoot() { return .failure(Problem(description: problem.description)) }

            let token = UInt32.random(in: .min ... .max)
            let archive = scope.toolchains + "/.download-python-\(token)"
            let fresh = scope.toolchains + "/.new-python-\(token)"
            defer { unlink(archive) }
            func failed(_ why: String) -> Result<String, Problem> {
                _ = Subprocess.run(["/bin/rm", "-rf", "--", fresh])
                return .failure(Problem(description: why))
            }
            guard let copied = ClaudeCodeStore.copy(source, to: archive, limit: PythonToolchain.maxArchiveBytes) else {
                return failed("the download cannot be copied")
            }
            guard copied == sha256 else { return failed("the download does not match the pinned SHA-256") }
            guard mkdir(fresh, 0o755) == 0, chmod(fresh, 0o755) == 0 else {
                return failed("the install folder cannot be made")
            }
            // Only what is under python/, without its owners, ACLs, extended attributes or flags. bsdtar refuses
            // absolute paths, `..` and writing through links by default.
            let unpack = [
                "/usr/bin/tar", "-x", "-f", archive, "-C", fresh, "--strip-components", "1", "--no-same-owner",
                "--no-acls", "--no-xattrs", "--no-fflags", PythonToolchain.archiveFolder,
            ]
            guard let run = Subprocess.run(unpack), run.status == 0 else {
                return failed("the archive cannot be unpacked")
            }
            if let problem = lock(fresh) { return failed(problem) }
            var python = stat()
            let binary = fresh + String(PythonToolchain.python(scope: scope).dropFirst(install.count))
            guard lstat(binary, &python) == 0, python.st_mode & S_IFMT == S_IFREG, python.st_mode & 0o111 != 0 else {
                return failed("the archive has no \(PythonToolchain.archiveFolder)/bin/python")
            }
            let digest: String
            switch toolchains.digest(fresh) {
            case .failure(let problem): return failed(problem.description)
            case .success(let value): digest = value
            }

            let hashFile = OwnerToolchain.hashFile(of: install)
            unlink(hashFile)
            OwnerToolchainStore.forget(install)
            let old = scope.toolchains + "/.replaced-python-\(token)"
            let hadOld = toolchains.exists(install)
            if hadOld, rename(install, old) != 0 { return failed("the earlier install cannot be moved aside") }
            guard rename(fresh, install) == 0 else {
                if hadOld { rename(old, install) }
                return failed("the install cannot be put in place")
            }
            guard toolchains.write(digest + "\n", to: hashFile) else {
                _ = Subprocess.run(["/bin/rm", "-rf", "--", install])
                if hadOld { rename(old, install) }
                return .failure(Problem(description: "its hash cannot be recorded"))
            }
            if hadOld { _ = Subprocess.run(["/bin/rm", "-rf", "--", old]) }
            return .success(digest)
        }

        /// `.success` with the digest if the install exists and still matches its recorded hash (checked once while
        /// the app runs, like an ESP-IDF install).
        public func verify() -> Result<String, Problem> {
            guard isInstalled else { return .failure(Problem(description: "Python is not installed")) }
            switch toolchains.verify(install) {
            case .failure(let problem): return .failure(Problem(description: problem.description))
            case .success(let digest): return .success(digest)
            }
        }

        /// True if the install and its recorded hash are there. Not verified.
        public var isInstalled: Bool {
            toolchains.exists(install) && toolchains.exists(OwnerToolchain.hashFile(of: install))
        }

        private var install: String { PythonToolchain.install(scope: scope) }

        /// Folders 0755, files 0755 or 0644 (no set-id, nobody else may write), every link resolving inside
        /// `folder`; anything else fails it. The problem, or `nil`.
        func lock(_ folder: String) -> String? {
            var problem: String?
            let complete = toolchains.walk(folder) { path, info in
                let shown = DisplayText.summary(String(path.dropFirst(folder.count + 1)), limit: 160)
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    if chmod(path, 0o755) != 0 { problem = "\(shown) cannot be locked" }
                case S_IFREG:
                    if chmod(path, info.st_mode & 0o111 == 0 ? 0o644 : 0o755) != 0 {
                        problem = "\(shown) cannot be locked"
                    }
                case S_IFLNK:
                    // Both resolved: inside means below `folder/`.
                    guard let real = RealPath.resolve(path), real == folder || real.hasPrefix(folder + "/") else {
                        problem = "\(shown) leads out of the install"
                        break
                    }
                default:
                    problem = "\(shown) is not a file, folder or link"
                }
                return problem == nil
            }
            return problem ?? (complete ? nil : "the install cannot be read")
        }
    }
#endif
