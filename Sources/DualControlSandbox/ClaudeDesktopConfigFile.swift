#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import Foundation

    /// D16: Claude Desktop's config file on disk, for "Connect Claude Desktop" in the owner's window (never an MCP
    /// tool). The text change is `ClaudeDesktopConfig`; this reads the file without following links, keeps a backup,
    /// and replaces it atomically with the same mode. It refuses a link, a file that is not the owner's, and a file
    /// that changed between showing the change and writing it.
    public struct ClaudeDesktopConfigFile: Sendable {
        /// Why the config cannot be read or written.
        public enum Problem: Error, Equatable {
            /// Claude Desktop's support folder does not exist.
            case noClaudeDesktop
            /// The file or its folder is a link or not a plain file/folder.
            case notAPlainFile
            /// The file or its folder belongs to someone else.
            case notYours
            /// The file is larger than any real config.
            case tooLarge
            /// The file could not be read.
            case unreadable
            /// The text cannot be connected.
            case invalid(ClaudeDesktopConfig.Error)
            /// The file changed after the change was shown.
            case changedMeanwhile
            /// Writing failed; the file is as it was.
            case writeFailed(String)

            /// What the owner sees, with the fix.
            public var message: String {
                switch self {
                case .noClaudeDesktop:
                    "Claude Desktop's settings folder does not exist. Install Claude Desktop and open it once, then "
                        + "click Connect again."
                case .notAPlainFile:
                    "Claude Desktop's config or its folder is a link, so Dual Control leaves it alone. Replace it "
                        + "with a plain file, then click Connect again."
                case .notYours:
                    "Claude Desktop's config or its folder belongs to another user. Fix its owner, then click "
                        + "Connect again."
                case .tooLarge: "Claude Desktop's config is larger than 1 MiB, so Dual Control leaves it alone."
                case .unreadable: "Claude Desktop's config cannot be read. Check its permissions."
                case .invalid(let error): error.message
                case .changedMeanwhile: "Claude Desktop's config changed in the meantime. Click Connect again."
                case .writeFailed(let why):
                    "Claude Desktop's config could not be written (\(why)). It is unchanged."
                }
            }
        }

        /// A change ready to write, as shown to the owner.
        public struct Plan: Sendable, Equatable {
            /// The text change.
            public let edit: ClaudeDesktopConfig.Edit
            /// The file's bytes when planned (`nil`: no file).
            let original: [UInt8]?
            /// The file's mode when planned.
            let mode: mode_t
        }

        /// What a write did.
        public struct Applied: Sendable, Equatable {
            /// True if Claude Desktop must restart to start this shim.
            public let needsRestart: Bool
            /// The backup of the old file, if there was one and it changed.
            public let backup: String?
        }

        /// Largest config read.
        static let maxBytes = 1 << 20

        /// The config file.
        public let path: String
        /// Claude's support folder.
        public let folder: String

        /// The config of the owner whose home is `home`.
        public init(home: String) {
            path = ClaudeDesktopConfig.path(home: home)
            folder = (path as NSString).deletingLastPathComponent
        }

        /// What the config says about Dual Control now.
        public func state(shim: String) -> Result<ClaudeDesktopConfig.State, Problem> {
            plan(shim: shim).map(\.edit.before)
        }

        /// The change that connects `shim`, to show before writing.
        public func plan(shim: String) -> Result<Plan, Problem> {
            plan { text throws(ClaudeDesktopConfig.Error) in try ClaudeDesktopConfig.connect(text, shim: shim) }
        }

        /// D19: the change that takes Dual Control's entry out, to show before writing. `apply` writes it the same
        /// way as a connect.
        public func planDisconnect() -> Result<Plan, Problem> {
            plan { text throws(ClaudeDesktopConfig.Error) in try ClaudeDesktopConfig.disconnect(text) }
        }

        private func plan(
            _ change: (String?) throws(ClaudeDesktopConfig.Error) -> ClaudeDesktopConfig.Edit
        ) -> Result<Plan, Problem> {
            Result { () throws(Problem) -> Plan in
                let (bytes, mode) = try readFile()
                do throws(ClaudeDesktopConfig.Error) {
                    let edit = try change(bytes.map { String(decoding: $0, as: UTF8.self) })
                    return Plan(edit: edit, original: bytes, mode: mode)
                } catch {
                    throw .invalid(error)
                }
            }
        }

        /// Writes `plan`, if the file is still as it was when planned: a backup of the old file first, then the
        /// new text through a temporary file in the same folder and one rename.
        public func apply(_ plan: Plan, now: Date) -> Result<Applied, Problem> {
            Result { () throws(Problem) -> Applied in
                guard plan.edit.changes else { return Applied(needsRestart: false, backup: nil) }
                let (current, _) = try readFile()
                guard current == plan.original else { throw .changedMeanwhile }
                var backup: String?
                if let original = plan.original {
                    backup = try writeBackup(original, mode: plan.mode, now: now)
                }
                try replace(with: Array(plan.edit.updated.utf8), mode: plan.mode)
                return Applied(needsRestart: plan.edit.needsRestart, backup: backup)
            }
        }

        // MARK: - Disk

        /// The file's bytes and mode, `nil` and 0600 if there is none.
        private func readFile() throws(Problem) -> ([UInt8]?, mode_t) {
            var info = stat()
            guard lstat(folder, &info) == 0 else { throw .noClaudeDesktop }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw .notAPlainFile }
            guard info.st_uid == getuid() else { throw .notYours }

            let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            if descriptor < 0 {
                if errno == ENOENT { return (nil, 0o600) }
                throw errno == ELOOP ? .notAPlainFile : .unreadable
            }
            defer { close(descriptor) }
            guard fstat(descriptor, &info) == 0 else { throw .unreadable }
            guard info.st_mode & S_IFMT == S_IFREG else { throw .notAPlainFile }
            guard info.st_uid == getuid() else { throw .notYours }
            guard info.st_size <= Self.maxBytes else { throw .tooLarge }
            var bytes: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = read(descriptor, &buffer, buffer.count)
                guard count >= 0 else { throw .unreadable }
                if count == 0 { break }
                bytes += buffer[..<count]
                guard bytes.count <= Self.maxBytes else { throw .tooLarge }
            }
            return (bytes, info.st_mode & 0o777)
        }

        /// A new file next to the config holding `bytes`, never replacing an older backup.
        private func writeBackup(_ bytes: [UInt8], mode: mode_t, now: Date) throws(Problem) -> String {
            let base = folder + "/" + ClaudeDesktopConfig.backupName(date: now)
            for attempt in 1...99 {
                let candidate = attempt == 1 ? base : base + "-\(attempt)"
                let descriptor = open(candidate, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                if descriptor < 0 {
                    if errno == EEXIST { continue }
                    throw .writeFailed("the backup could not be made")
                }
                let written = Self.write(bytes, to: descriptor, mode: mode)
                close(descriptor)
                guard written else {
                    unlink(candidate)
                    throw .writeFailed("the backup could not be made")
                }
                return candidate
            }
            throw .writeFailed("too many backups today")
        }

        /// Replaces the config with `bytes` in one rename, with `mode`.
        private func replace(with bytes: [UInt8], mode: mode_t) throws(Problem) {
            let temporary = folder + "/.\(ClaudeDesktopConfig.fileName).dualcontrol-\(UInt64.random(in: .min ... .max))"
            let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw .writeFailed("a temporary file could not be made") }
            let written = Self.write(bytes, to: descriptor, mode: mode)
            close(descriptor)
            guard written, rename(temporary, path) == 0 else {
                unlink(temporary)
                throw .writeFailed("the new file could not be put in place")
            }
            let directory = open(folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if directory >= 0 {
                fsync(directory)
                close(directory)
            }
        }

        /// Writes all of `bytes`, sets `mode` and syncs.
        private static func write(_ bytes: [UInt8], to descriptor: Int32, mode: mode_t) -> Bool {
            var offset = 0
            while offset < bytes.count {
                let count = bytes[offset...].withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return fchmod(descriptor, mode) == 0 && fsync(descriptor) == 0
        }
    }
#endif
