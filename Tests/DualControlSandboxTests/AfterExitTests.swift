#if canImport(Darwin)
    import Darwin
    import Foundation
    import Testing

    @testable import DualControlSandbox

    /// D42: a program that runs once this process has exited. The test stands in for the exit by closing its end
    /// of the pipe; everything happens in a temporary folder.
    @Suite(.serialized) struct AfterExitTests {
        private func folder() throws -> String {
            var template = Array("/tmp/dc-after-exit-XXXXXX".utf8CString)
            return try #require(mkdtemp(&template).map { String(cString: $0) })
        }

        private func appears(_ path: String, within seconds: Double) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if access(path, F_OK) == 0 { return true }
                usleep(50_000)
            }
            return access(path, F_OK) == 0
        }

        private func reap(_ pid: pid_t) {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        }

        @Test func itWaitsUntilTheInputClosesThenRuns() throws {
            let dir = try folder()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let started = try #require(
                AfterExit.start(["/bin/sh", "-c", "read -r _; /usr/bin/env >\(dir)/env; /usr/bin/touch \(dir)/done"])
            )
            // Nothing happens while this process holds the input open.
            #expect(!appears(dir + "/done", within: 0.5))
            // Its own session, so the end of the app's process group does not end it.
            #expect(getsid(started.pid) == started.pid)
            #expect(getsid(started.pid) != getsid(0))
            // No one else holds the input's write end: closing this one is enough.
            close(started.input)
            #expect(appears(dir + "/done", within: 5))
            reap(started.pid)
            // An empty environment: only what sh itself sets (PWD, SHLVL, _), none of this process's.
            let names = try String(contentsOfFile: dir + "/env", encoding: .utf8).split(separator: "\n")
                .map { $0.prefix { $0 != "=" } }
            #expect(Set(names).isSubset(of: ["PWD", "SHLVL", "_", "OLDPWD"]))
            #expect(names.contains("PWD"))
        }

        @Test func onlyAnAbsoluteProgramStarts() {
            #expect(AfterExit.start([]) == nil)
            #expect(AfterExit.start(["sh", "-c", "exit 0"]) == nil)
            #expect(AfterExit.start(["/nonexistent/dc-program"]) == nil)
        }
    }
#endif
