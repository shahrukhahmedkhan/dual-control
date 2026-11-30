#if canImport(Darwin)
    import Darwin
    import DualControlIPC
    import Foundation

    /// D15a: one Dual Control at a time, whichever build. Release and Debug have their own sockets, but they share
    /// the agent user, its processes and the work area, and each ends the agent's leftover processes at launch. So
    /// both take this lock first, in the released app's support folder, and hold it until they quit. The kernel
    /// releases it when the process ends, crash included.
    public final class InstanceLock {
        /// The lock file every build uses.
        public static var defaultPath: String { RunDirectory.supportFolder(.release) + "/instance.lock" }

        private let fd: Int32

        private init(fd: Int32) { self.fd = fd }

        deinit { close(fd) }

        /// Takes the lock at `path`, creating its folder (0700) and file (0600) if needed. `nil` if another process
        /// holds it; throws if the folder or file is unsafe or cannot be opened.
        public static func acquire(_ path: String = defaultPath) throws -> InstanceLock? {
            _ = try RunDirectory.prepare((path as NSString).deletingLastPathComponent)
            let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw IPCError.system("open lock", errno) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
                close(fd)
                throw IPCError.unsafeDirectory("the instance lock is not the owner's file")
            }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let error = errno
                close(fd)
                if error == EWOULDBLOCK { return nil }
                throw IPCError.system("flock", error)
            }
            return InstanceLock(fd: fd)
        }
    }
#endif
