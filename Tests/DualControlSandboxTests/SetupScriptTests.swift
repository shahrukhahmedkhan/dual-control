#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import Foundation
    import Testing

    @testable import DualControlSandbox

    /// The root script as it ships in the app's Resources. These tests run it as the (non-root) test user, so they
    /// cover everything up to the root check; what runs as root is checked by reading it.
    private let script = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("App/DualControlApp/" + SetupGuide.scriptName).path

    private func run(_ arguments: [String]) -> SandboxRun? {
        Subprocess.run(["/bin/sh", script] + arguments)
    }

    private func me() throws -> (String, String) {
        let entry = try #require(getpwuid(getuid())).pointee
        return (String(cString: entry.pw_name), String(cString: entry.pw_dir))
    }

    @Test func theScriptIsValidShell() throws {
        #expect(Subprocess.run(["/bin/sh", "-n", script])?.status == 0)
        #expect(FileManager.default.fileExists(atPath: script))
    }

    @Test(
        arguments: [
            [], ["alex"], ["alex", "/Users/alex", "x"], ["", "/Users/alex"], ["-x", "/Users/alex"],
            ["a b", "/Users/alex"], ["a;b", "/Users/alex"], ["Alex", "/Users/alex"], ["root", "/var/root"],
            ["claude-agent", "/Users/alex"], ["all", "/Users/alex"], ["alex", "relative"], ["alex", "/"],
            [String(repeating: "a", count: 33), "/Users/alex"], ["alex", "/Users/alex/"], ["alex", "/Users/../alex"],
            ["alex", "/Users/./alex"], ["alex", "//Users/alex"], ["alex", "/Users/al\nex"], ["alex", "/Users/al\tex"],
        ]
    )
    func badArgumentsAreRefusedBeforeAnythingElse(_ arguments: [String]) throws {
        let result = try #require(run(arguments))
        #expect(result.status == 2)
        #expect(result.output.hasPrefix("Dual Control setup: "))
    }

    @Test func goodArgumentsStillNeedRoot() throws {
        let (user, home) = try me()
        try #require(getuid() != 0)
        let result = try #require(run([user, home]))
        #expect(result.status == 3)
        #expect(result.output.contains("must run as root"))
    }

    @Test func theScriptAgreesWithTheGuide() throws {
        let text = try String(contentsOfFile: script, encoding: .utf8)
        let guide = try #require(SetupGuide(ownerUser: "alex", ownerHome: "/Users/alex"))
        #expect(text.contains(#"line="$owner ALL=($agent) NOPASSWD: /usr/bin/sandbox-exec""#))
        #expect(guide.sudoersLine == "alex ALL=(claude-agent) NOPASSWD: /usr/bin/sandbox-exec")
        #expect(text.contains("sudoers=\(SetupGuide.sudoersPath)\n"))
        #expect(text.contains("agent=\(AgentEnvironment.user)\n"))
        #expect(text.contains(#"agent_home="$home/Developer/.dual-control/agent-home""#))
        #expect(guide.agentHome == "/Users/alex/Developer/.dual-control/agent-home")
        // Validated with visudo before it is installed, and the whole configuration again after.
        let check = try #require(text.range(of: "visudo -cqf"))
        let install = try #require(text.range(of: "/usr/bin/install -m 0440 -o root -g wheel"))
        #expect(check.lowerBound < install.lowerBound)
        #expect(text.contains("/usr/sbin/visudo -cq;"))
        // No usable password, never one on a command line, never an admin.
        #expect(text.contains("set_attr Password '*'"))
        #expect(!text.contains("-password") && !text.contains("openssl"))
        #expect(!text.contains("-admin") && !text.contains("-a admin"))
    }

    /// Every external program is called by its absolute path, and nothing is read from or written under the
    /// Developer folder, the owner's home or a temp folder the agent could write.
    @Test func theScriptUsesAbsolutePathsOnly() throws {
        let text = try String(contentsOfFile: script, encoding: .utf8)
        let tools = [
            "awk", "cat", "chmod", "chown", "dscl", "dseditgroup", "grep", "id", "install", "mktemp", "plutil", "rm",
            "sed", "stat", "sudo", "sysadminctl", "tr", "uuidgen", "visudo",
        ]
        // Messages are prose ("has sudo rights"), not commands.
        let message = try Regex(#"(fail|say|stop=|fix=) ?"[^"]*""#)
        for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
            let code = String(line).replacing(message, with: "")
            for tool in tools {
                let bare = try Regex(#"(^|[\s;|&({`]|\$\()"# + tool + #"(\s|$)"#)
                #expect(code.firstMatch(of: bare) == nil, "bare \(tool) in: \(code)")
            }
        }
        #expect(!text.contains("TMPDIR"))
        #expect(!text.contains(" /tmp/") && !text.contains("/private/tmp"))
        #expect(text.contains("mktemp /private/var/tmp/dualcontrol-sudoers.XXXXXX"))
        #expect(text.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin\n"))
    }
#endif
