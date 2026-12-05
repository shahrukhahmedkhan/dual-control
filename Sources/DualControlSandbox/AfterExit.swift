#if canImport(Darwin)
    import Darwin

    /// D42: starts a short program that runs once this process has exited, whichever way it exits. Its input is
    /// the read end of a pipe whose write end only this process holds; the program waits for the end of input, which
    /// comes when this process exits and the kernel closes that end.
    public enum AfterExit {
        /// The started program, and the write end of its input. Keep `input` open until the process exits; closing
        /// it lets the program go on at once.
        public struct Started: Sendable, Equatable {
            /// The program's process id.
            public let pid: pid_t
            /// The write end of its input.
            public let input: Int32
        }

        /// Starts `argv` (an absolute program) in its own session, so the end of this app's process group does not
        /// end it, with an empty environment, `/` as its folder, output to /dev/null and every other descriptor
        /// closed. `nil` if it could not start.
        public static func start(_ argv: [String]) -> Started? {
            guard let program = argv.first, program.hasPrefix("/") else { return nil }
            var fds: [Int32] = [0, 0]
            guard pipe(&fds) == 0 else { return nil }
            // Not inherited by anything this process starts later, which would keep the program waiting.
            _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
            _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
            var actions: posix_spawn_file_actions_t?
            var attributes: posix_spawnattr_t?
            posix_spawn_file_actions_init(&actions)
            posix_spawnattr_init(&attributes)
            defer {
                posix_spawn_file_actions_destroy(&actions)
                posix_spawnattr_destroy(&attributes)
            }
            posix_spawn_file_actions_adddup2(&actions, fds[0], 0)
            posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
            // A new session; default signal handling; and close every descriptor not named above.
            var everySignal = sigset_t()
            sigfillset(&everySignal)
            var noSignals = sigset_t()
            sigemptyset(&noSignals)
            posix_spawnattr_setsigdefault(&attributes, &everySignal)
            posix_spawnattr_setsigmask(&attributes, &noSignals)
            posix_spawnattr_setflags(
                &attributes,
                Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT)
            )
            var arguments = argv.map { strdup($0) } + [nil]
            defer { arguments.forEach { free($0) } }
            var environment: [UnsafeMutablePointer<CChar>?] = [nil]
            var child: pid_t = 0
            let result = "/".withCString { root in
                posix_spawn_file_actions_addchdir(&actions, root)
                return posix_spawn(&child, program, &actions, &attributes, &arguments, &environment)
            }
            close(fds[0])
            guard result == 0 else {
                close(fds[1])
                return nil
            }
            return Started(pid: child, input: fds[1])
        }
    }
#endif
