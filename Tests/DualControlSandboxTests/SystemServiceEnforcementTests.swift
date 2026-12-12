#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import DualControlNetwork
    import Foundation
    import Testing

    @testable import DualControlSandbox

    // Gap 13, on the real kernel: agent processes cannot have a system service fetch or open something for them,
    // and TLS still verifies, against the system's CA file, through the proxy.

    /// Runs a tool outside the sandbox with an empty environment and returns its status.
    @discardableResult
    private func tool(_ argv: [String], cwd: String) throws -> Int32 {
        try #require(Subprocess.run(argv, cwd: cwd)).status
    }

    /// A CA and, signed by it, a certificate in `folder` (`<name>.pem`, `<name>.key`) with the extensions in
    /// `extensions` (an OpenSSL config section's body).
    private func certificate(_ name: String, in folder: String, extensions: String) throws {
        let openssl = "/usr/bin/openssl"
        if !FileManager.default.fileExists(atPath: folder + "/ca.pem") {
            try #require(
                try tool(
                    [
                        openssl, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "ca.key", "-out", "ca.pem",
                        "-days", "2", "-subj", "/CN=dc-test-ca",
                    ],
                    cwd: folder
                ) == 0
            )
        }
        try "[ext]\n\(extensions)\n".write(toFile: folder + "/\(name).ext", atomically: true, encoding: .utf8)
        try #require(
            try tool(
                [
                    openssl, "req", "-new", "-newkey", "rsa:2048", "-nodes", "-keyout", "\(name).key", "-out",
                    "\(name).csr", "-subj", "/CN=\(name).invalid",
                ],
                cwd: folder
            ) == 0
        )
        try #require(
            try tool(
                [
                    openssl, "x509", "-req", "-in", "\(name).csr", "-CA", "ca.pem", "-CAkey", "ca.key",
                    "-CAcreateserial",
                    "-out", "\(name).pem", "-days", "2", "-extfile", "\(name).ext", "-extensions", "ext",
                ],
                cwd: folder
            ) == 0
        )
    }

    /// Waits up to `seconds` for `listener` to get a request whose head contains `path`.
    private func reached(_ listener: Listener, _ path: String, within seconds: Double) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if listener.received().contains(where: { $0.contains(path) }) { return true }
            usleep(100_000)
        } while Date() < end
        return false
    }

    /// trustd's log (`log stream --level debug --style ndjson`) from start to `stop()`, line by line.
    private final class TrustdLogStream: @unchecked Sendable {
        private let process = Process()
        private let lock = NSLock()
        private var lines: [String] = []
        private var partial = ""

        init() throws {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
            process.arguments = [
                "stream", "--level", "debug", "--style", "ndjson", "--predicate", #"process == "trustd""#,
            ]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice
            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard let self, !data.isEmpty else { return }
                lock.withLock {
                    partial += String(decoding: data, as: UTF8.self)
                    var parts = partial.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                    partial = parts.removeLast()
                    lines += parts
                }
            }
            try process.run()
        }

        var running: Bool { process.isRunning }
        var captured: [String] { lock.withLock { lines + (partial.isEmpty ? [] : [partial]) } }

        func stop() {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }

        deinit { stop() }
    }

    /// Runs `argv` through `/bin/sh` printing its pid first, then exec'ing `argv` in the same process, so the pid is
    /// the one trustd names as its client (`pid(of:)` reads it back).
    private func withPid(_ argv: [String]) -> [String] {
        ["/bin/sh", "-c", #"echo "dc-pid $$"; exec "$0" "$@""#] + argv
    }

    private func pid(of run: SandboxRun) throws -> Int32 {
        let first = run.output.split(separator: "\n").first { $0.hasPrefix("dc-pid ") }
        return try #require(first.flatMap { Int32($0.dropFirst("dc-pid ".count)) }, "no pid: \(run.output)")
    }

    /// Waits up to `seconds` for `done` to hold.
    private func waitFor(_ seconds: Double, _ done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if done() { return true }
            usleep(100_000)
        } while Date() < end
        return done()
    }

    /// trustd fetches a certificate's issuer (AIA) URL for any client that asks it to evaluate the certificate, so
    /// under `(allow default)` a process without network could still send data out in a host name and URL path.
    /// Proven from trustd's own log, which names each client by pid: no agent process gets an evaluation at all (so
    /// no fetch of any URL, public or local), and the control outside the agent profiles gets one with a fetch attempt
    /// for its issuer URL — fetched where trustd fetches local URLs (macOS 26.6 and older), refused by trustd's SSRF
    /// filter where it doesn't (26.7 and newer). Runs on every macOS; it never skips.
    @Test func trustdFetchesNothingForAnAgentProcess() throws {
        let build = ProcessInfo.processInfo.operatingSystemVersionString
        let f = try NetFixture()
        let aia = try Listener()
        let token = String(UInt64.random(in: .min ... .max), radix: 16)
        let staging = f.scope.toolchainStaging
        try FileManager.default.createDirectory(atPath: staging, withIntermediateDirectories: true)
        func aiaCertificate(_ path: String, in folder: String) throws {
            try certificate(
                "leaf",
                in: folder,
                extensions: "authorityInfoAccess = caIssuers;URI:http://127.0.0.1:\(aia.port)/\(path)-\(token).cer"
            )
        }
        let verify = ["verify-cert", "-c"]

        // trustd's log, demonstrably live before the first probe: a marker evaluation outside any sandbox shows up
        // in it with the marker's pid.
        let log = try TrustdLogStream()
        defer { log.stop() }
        let marker = f.base + "/marker"
        try FileManager.default.createDirectory(atPath: marker, withIntermediateDirectories: true)
        try certificate("leaf", in: marker, extensions: "basicConstraints = CA:FALSE")
        var live = false
        for _ in 0..<10 where !live {
            let run = try #require(
                Subprocess.run(withPid(["/usr/bin/security"] + verify + [marker + "/leaf.pem", "-p", "ssl"]))
            )
            let markerPid = try pid(of: run)
            live = waitFor(2) { TrustdLog.read(log.captured, client: markerPid, issuerPath: "/").evaluations > 0 }
            if !log.running { break }
        }
        try #require(
            live,
            """
            trustd's log could not be read (log stream must run as an admin user, and trustd must log its clients) \
            on \(build): \(log.captured.prefix(5).joined(separator: "\n"))
            """
        )

        try aiaCertificate("agent", in: f.scope.root)
        try aiaCertificate("installing", in: staging)
        try FileManager.default.copyItem(atPath: "/usr/bin/security", toPath: f.scope.root + "/certcheck")
        let sandbox = f.sandbox(nil)
        let agentRuns: [(String, [String], SandboxKind)] = [
            ("changing", ["/usr/bin/security"] + verify + [f.scope.root + "/leaf.pem", "-p", "ssl"], .changing),
            // A copy under another name: no rule may depend on the program's name.
            ("renamed", [f.scope.root + "/certcheck"] + verify + [f.scope.root + "/leaf.pem", "-p", "ssl"], .changing),
            ("read-only", ["/usr/bin/security"] + verify + [f.scope.root + "/leaf.pem", "-p", "ssl"], .readOnly),
            ("installing", ["/usr/bin/security"] + verify + [staging + "/leaf.pem", "-p", "ssl"], .installing),
        ]
        var agents: [(String, Int32)] = []
        for (name, argv, kind) in agentRuns {
            let run = try sandbox.run(withPid(argv), kind: kind, cwd: f.scope.root)
            agents.append((name, try pid(of: run)))
        }

        // The control, last so no cache can hide the agent's attempts: with the network rules alone, trustd
        // evaluates for it and goes for its issuer URL.
        let control = f.base + "/control"
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        try aiaCertificate("control", in: control)
        let probe = try #require(
            Subprocess.run(
                [Sandbox.systemSandboxExec, "-p", "(version 1)(allow default)(deny network*)"]
                    + withPid(["/usr/bin/security"] + verify + [control + "/leaf.pem", "-p", "ssl"]),
                cwd: control
            )
        )
        let controlPid = try pid(of: probe)
        func controlLog() -> TrustdLog {
            TrustdLog.read(log.captured, client: controlPid, issuerPath: "/control-\(token)")
        }
        let fetched = waitFor(10) {
            controlLog().evaluations > 0
                && (controlLog().fetch == .refusedAsSSRF || reached(aia, "/control-\(token)", within: 0))
        }
        // Anything the agent processes made trustd do is in the log by now: it was logged before the control's.
        // One more second for a late fetch by trustd to reach the listener.
        usleep(1_000_000)
        log.stop()
        let seen = controlLog()
        let listenerHit = reached(aia, "/control-\(token)", within: 0)
        #expect(
            fetched,
            """
            the control proves nothing on \(build): trustd evaluations for it \(seen.evaluations) (want 1 or more), \
            fetch in its log \(String(describing: seen.fetch)), listener got its URL \(listenerHit) (want one of the \
            two); probe status \(probe.status): \(probe.output)
            """
        )

        // The agent check, which must not pass because the log was read wrongly: the same function finds the
        // control's evaluation.
        func evaluations(_ pid: Int32) -> Int {
            TrustdLog.read(log.captured, client: pid, issuerPath: "/\(token)").evaluations
        }
        #expect(evaluations(controlPid) > 0, "the agent check cannot see an evaluation in trustd's log on \(build)")
        for (name, agentPid) in agents {
            #expect(evaluations(agentPid) == 0, "trustd evaluated for the \(name) agent process (pid \(agentPid))")
        }
        #expect(!reached(aia, "/agent-\(token)", within: 0), "\(aia.received())")
        #expect(!reached(aia, "/installing-\(token)", within: 0), "\(aia.received())")
    }

    /// Mach services, asked for directly: the listed ones answer, every other one is refused by the sandbox
    /// (BOOTSTRAP_NOT_PRIVILEGED, 1100), whether it exists or not.
    @Test func onlyTheListedSystemServicesAnswer() throws {
        let f = try NetFixture()
        let script = """
            import ctypes, sys
            libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
            bootstrap = ctypes.c_uint.in_dll(libc, "bootstrap_port").value
            for name in sys.argv[1:]:
                port = ctypes.c_uint(0)
                print(name, libc.bootstrap_look_up(bootstrap, name.encode(), ctypes.byref(port)))
            """
        let refused = [
            // Fetch on request: certificate issuers, OCSP, CRLs; background URL sessions.
            "com.apple.trustd", "com.apple.trustd.agent", "com.apple.TrustEvaluationAgent", "com.apple.nsurlsessiond",
            // Open URLs and documents in the owner's apps (LaunchServices).
            "com.apple.CoreServices.coreservicesd", "com.apple.coreservices.launchservicesd", "com.apple.lsd.mapdb",
            "com.apple.lsd.open", "com.apple.coreservices.quarantine-resolver",
            // Distributed notifications, the keychain, analytics, Bonjour's old Mach name.
            "com.apple.distributed_notifications@1v3", "com.apple.SecurityServer", "com.apple.analyticsd",
            "com.apple.mDNSResponder", "dev.dualcontrol.test.no-such-service",
        ]
        let names = SandboxProfile.machServices + refused
        let run = try f.sandbox(nil).run(
            ["/usr/bin/python3", "-c", script] + names,
            kind: .changing,
            cwd: f.scope.root
        )
        var results: [String: String] = [:]
        for line in run.output.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count == 2 { results[String(parts[0])] = String(parts[1]) }
        }
        for name in SandboxProfile.machServices { #expect(results[name] == "0", "\(name): \(run.output)") }
        for name in refused { #expect(results[name] == "1100", "\(name): \(run.output)") }
    }

    /// `open <url>` would hand the URL to the owner's browser through LaunchServices.
    @Test func openCannotHandAURLToAnApp() throws {
        let f = try NetFixture()
        let listener = try Listener()
        let url = "http://127.0.0.1:\(listener.port)/open-\(UInt64.random(in: .min ... .max))"
        let run = try f.sandbox(nil).run(["/usr/bin/open", "-g", url], kind: .changing, cwd: f.scope.root)
        #expect(run.status != 0, "\(run.output)")
        #expect(!reached(listener, "/open-", within: 3))
    }

    /// Bonjour browsing goes through mDNSResponder's socket, which no profile reaches.
    @Test func noBonjourBrowsing() throws {
        let f = try NetFixture()
        let run = try f.sandbox(nil).run(
            ["/bin/sh", "-c", "/usr/bin/dns-sd -B _services._dns-sd._udp & sleep 2; kill $! 2>/dev/null"],
            kind: .changing,
            cwd: f.scope.root
        )
        #expect(run.output.contains("DNSServiceBrowse failed"), "\(run.output)")
    }

    /// The CA file the agent's tools verify against is readable in every profile the agent runs in.
    @Test func everyProfileReadsTheSystemCAFile() throws {
        let f = try NetFixture()
        let count =
            #"test "$SSL_CERT_FILE" = /private/etc/ssl/cert.pem && grep -c "BEGIN CERTIFICATE" "$SSL_CERT_FILE""#
        for kind in [SandboxKind.changing, .readOnly, .installing] {
            let run = try f.sandbox(nil).run(["/bin/sh", "-c", count], kind: kind, cwd: f.scope.root)
            #expect(
                run.status == 0 && (Int(run.output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) > 50,
                "\(kind): \(run.output)"
            )
        }
    }

    /// A Homebrew Python 3.10+ (pip 24.2+ uses Security.framework there by default), if there is one.
    private let homebrewPython = ["3.13", "3.12", "3.11", "3.10"].map { "/opt/homebrew/bin/python" + $0 }
        .first { FileManager.default.isExecutableFile(atPath: $0) }
    private let uv = FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/uv") ? "/opt/homebrew/bin/uv" : nil

    /// An HTTPS server on 127.0.0.1 with a certificate for pypi.org and github.com from the test CA, behind the real
    /// gatekeeper proxy, which dials it for every host it lets through.
    private final class TLSServer {
        let process = Process()
        let port: UInt16

        init(folder: String) throws {
            try certificate("server", in: folder, extensions: "subjectAltName = DNS:pypi.org, DNS:github.com")
            let www = folder + "/www"
            try FileManager.default.createDirectory(atPath: www + "/simple/x", withIntermediateDirectories: true)
            try "<html><body></body></html>\n".write(
                toFile: www + "/simple/x/index.html",
                atomically: true,
                encoding: .utf8
            )
            try "ok\n".write(toFile: www + "/hello", atomically: true, encoding: .utf8)
            let script = """
                import http.server, ssl, os, sys
                os.chdir(sys.argv[1])
                s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), http.server.SimpleHTTPRequestHandler)
                c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                c.load_cert_chain(sys.argv[2], sys.argv[3])
                s.socket = c.wrap_socket(s.socket, server_side=True)
                print(s.server_address[1], flush=True)
                s.serve_forever()
                """
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-c", script, www, folder + "/server.pem", folder + "/server.key"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            var line = ""
            while !line.contains("\n") {
                let data = pipe.fileHandleForReading.availableData
                if data.isEmpty { break }
                line += String(decoding: data, as: UTF8.self)
            }
            port = try #require(UInt16(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        deinit { process.terminate() }
    }

    @Test func toolsVerifyTLSThroughTheProxyWithoutTrustd() throws {
        let f = try NetFixture()
        let server = try TLSServer(folder: f.scope.root)
        let serverPort = server.port
        defer { withExtendedLifetime(server) {} }
        let dialed = Dialed()
        let proxy = GatekeeperProxy(
            policy: NetworkPolicy(),
            connect: { host, _ in
                dialed.add(host)
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_addr.s_addr = inet_addr("127.0.0.1")
                address.sin_port = serverPort.bigEndian
                let ok = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                    }
                }
                return ok ? .success(fd) : .failure(ConnectFailure(reason: "refused", timedOut: false))
            },
            onAttempt: { _ in },
            onClosed: { _ in }
        )
        let endpoint = try proxy.start()
        defer { proxy.stop() }
        let sandbox = f.sandbox(endpoint)
        let ca = f.scope.root + "/ca.pem"
        // The agent's variables, with the test CA in place of the system's.
        let testCA = AgentEnvironment.certificates.keys.sorted().map { "\($0)=\(ca)" }
        func run(_ argv: [String], ca: Bool = true) throws -> SandboxRun {
            try sandbox.run(["/usr/bin/env"] + (ca ? testCA : []) + argv, kind: .changing, cwd: f.scope.root)
        }

        // Verification is on: with the system's CA file the test server is not trusted.
        let untrusted = try run(["/usr/bin/curl", "-sS", "-m", "10", "https://pypi.org/hello"], ca: false)
        #expect(untrusted.status == 60, "\(untrusted.output)")
        let curl = try run(["/usr/bin/curl", "-sS", "-m", "10", "https://pypi.org/hello"])
        #expect(curl.status == 0 && curl.output == "ok\n", "\(curl.output)")

        let git = try #require(Toolchain.git())
        let lsRemote = try run([git, "ls-remote", "https://github.com/espressif/esp-idf.git"])
        #expect(lsRemote.output.contains("not found") && !lsRemote.output.contains("SSL"), "\(lsRemote.output)")

        if let homebrewPython {
            // As the install job runs it: legacy certificates, so pip uses OpenSSL and the CA file.
            let pip = try run(
                [
                    "PIP_USE_DEPRECATED=legacy-certs", "PIP_NO_CACHE_DIR=1", homebrewPython, "-m", "pip", "download",
                    "--no-deps", "--retries", "0", "--timeout", "10", "-d", f.scope.agentTmp + "/dl", "--index-url",
                    "https://pypi.org/simple", "x",
                ]
            )
            #expect(pip.output.contains("No matching distribution found for x"), "\(pip.output)")
            #expect(!pip.output.contains("SSLError"), "\(pip.output)")
        }
        if let uv {
            try "x\n".write(toFile: f.scope.root + "/req.in", atomically: true, encoding: .utf8)
            let compile = try run(
                [
                    "UV_NO_CACHE=1", uv, "pip", "compile", "--no-config", "--index-url", "https://pypi.org/simple",
                    f.scope.root + "/req.in",
                ]
            )
            #expect(compile.output.contains("No solution found"), "\(compile.output)")
        }
        #expect(dialed.hosts.contains("pypi.org") && dialed.hosts.contains("github.com"))
    }
#endif
