#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import Foundation
    import Testing

    @testable import DualControlSandbox

    /// D19: the root uninstall script as it ships in the app's Resources, and `tools/uninstall.sh`. Run as the
    /// (non-root) test user they cover everything up to the root check; what runs as root is checked by reading it.
    private let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private let script = repo.appendingPathComponent("App/DualControlApp/" + UninstallGuide.scriptName).path
    private let tool = repo.appendingPathComponent("tools/uninstall.sh").path

    private func code(_ path: String) throws -> [String] {
        try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
    }

    @Test func bothScriptsAreValidShell() {
        #expect(Subprocess.run(["/bin/sh", "-n", script])?.status == 0)
        #expect(Subprocess.run(["/bin/sh", "-n", tool])?.status == 0)
    }

    @Test(
        arguments: [
            [], ["alex"], ["alex", "/Users/alex", "x"], ["", "/Users/alex"], ["-x", "/Users/alex"],
            ["a;b", "/Users/alex"], ["root", "/var/root"], ["claude-agent", "/Users/alex"], ["all", "/Users/alex"],
            ["alex", "relative"], ["alex", "/"], ["alex", "/Users/alex/"], ["alex", "/Users/../alex"],
            ["alex", "/Users/al\nex"],
        ]
    )
    func uninstallRefusesBadArgumentsFirst(_ arguments: [String]) throws {
        let result = try #require(Subprocess.run(["/bin/sh", script] + arguments))
        #expect(result.status == 2)
        #expect(result.output.hasPrefix("Dual Control uninstall: "))
    }

    @Test func uninstallWithGoodArgumentsStillNeedsRoot() throws {
        let entry = try #require(getpwuid(getuid())).pointee
        try #require(getuid() != 0)
        let result = try #require(
            Subprocess.run(["/bin/sh", script, String(cString: entry.pw_name), String(cString: entry.pw_dir)])
        )
        #expect(result.status == 3)
        #expect(result.output.contains("must run as root"))
    }

    /// The same names and paths as Set up, and the user is deleted only after every check.
    @Test func theScriptRemovesOnlyWhatSetUpMade() throws {
        let text = try String(contentsOfFile: script, encoding: .utf8)
        #expect(text.contains("agent=\(AgentEnvironment.user)\n"))
        #expect(text.contains("sudoers=\(SetupGuide.sudoersPath)\n"))
        #expect(text.contains(#"agent_home="$home/Developer/.dual-control/agent-home""#))
        // The sudoers file goes first, then the whole configuration is checked.
        let removeRule = try #require(text.range(of: #"/bin/rm -f "$sudoers""#))
        let check = try #require(text.range(of: "/usr/sbin/visudo -cq"))
        #expect(removeRule.lowerBound < check.lowerBound)
        // Every check comes before the one delete.
        let delete = try #require(text.range(of: #"/usr/bin/dscl . -delete "/Users/$agent""#))
        for guardText in ["checkmember -m \"$agent\" \"$group\"", "[ \"$current\" = \"$agent_home\" ]", "-lt 501"] {
            let found = try #require(text.range(of: guardText), "\(guardText)")
            #expect(found.lowerBound < delete.lowerBound, "\(guardText)")
        }
        #expect(text.components(separatedBy: "/usr/bin/dscl . -delete").count == 2)
        #expect(text.components(separatedBy: "/usr/sbin/sysadminctl -deleteUser").count == 2)
        // Root removes nothing on disk but the sudoers file: the owner removes the folders.
        #expect(text.components(separatedBy: "/bin/rm ").count == 2)
        #expect(!text.contains("rm -r") && !text.contains("-rf"))
        // D28, D29: the agent's processes end until none is left, then its files in ~/Developer are handed over
        // (links never followed, one volume), then the user goes. Once it is deleted, only the work area.
        let end = try #require(text.range(of: #"while /usr/bin/pgrep -U "$uid""#))
        let handOver = try #require(text.range(of: #"hand_over "$developer" -user "$uid""#))
        #expect(end.lowerBound < handOver.lowerBound && handOver.lowerBound < delete.lowerBound)
        let chown = try #require(
            text.range(of: #"/usr/bin/find -x "$top" "$@" -exec /usr/sbin/chown -h "$owner" {} +"#)
        )
        // D29b: set-user-ID and set-group-ID bits go first, on files and folders only: root's chown keeps them.
        let clear = try #require(
            text.range(
                of: #"/usr/bin/find -x "$top" "$@" \( -type f -o -type d \) -perm +6000 -exec /bin/chmod -h ug-s {} +"#
            )
        )
        #expect(clear.lowerBound < chown.lowerBound)
        #expect(!text.contains("chmod -R"))
        #expect(text.contains(#"hand_over "$work" -nouser"#) && !text.contains(#"hand_over "$developer" -nouser"#))
        #expect(!text.contains("find -L") && !text.contains("find -H") && !text.contains("chown -R"))
        // The user stays hidden; the owner gets the one command, the same as the app's Copy button.
        #expect(!text.contains("IsHidden 0"))
        #expect(text.contains(#"say "Remaining command: sudo dscl . -delete /Users/$agent""#))
    }

    @Test func theRootScriptUsesAbsolutePathsOnly() throws {
        let tools = [
            "awk", "cat", "chmod", "chown", "dscl", "dseditgroup", "find", "grep", "id", "pgrep", "pkill", "plutil",
            "rm", "sleep", "stat", "sysadminctl", "visudo",
        ]
        let message = try Regex(#"(fail|say|stop=|fix=) ?"[^"]*""#)
        for line in try code(script) {
            let text = line.replacing(message, with: "")
            for tool in tools {
                let bare = try Regex(#"(^|[\s;|&({`]|\$\()"# + tool + #"(\s|$)"#)
                #expect(text.firstMatch(of: bare) == nil, "bare \(tool) in: \(text)")
            }
        }
        let text = try String(contentsOfFile: script, encoding: .utf8)
        #expect(text.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin\n"))
        #expect(!text.contains("TMPDIR") && !text.contains("/tmp"))
    }

    /// `tools/uninstall.sh` lists first, asks once, and runs the same root script with sudo, in the order of
    /// `UninstallGuide`.
    @Test func theTerminalScriptFollowsTheSameOrder() throws {
        let text = try String(contentsOfFile: tool, encoding: .utf8)
        let order = [
            "uninstall plan", "read -r answer", "uninstall agent-files",
            "/usr/bin/sudo /bin/sh \"$root_script\" \"$owner\" \"$home\"", "uninstall acls", "uninstall finish",
        ]
        var last = text.startIndex
        for step in order {
            let found = try #require(text.range(of: step, range: last..<text.endIndex), "\(step)")
            last = found.upperBound
        }
        #expect(text.contains(#"root_script="$repo/App/DualControlApp/\#(UninstallGuide.scriptName)""#))
        #expect(text.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin"))
        #expect(!text.contains("rm -rf"))
    }

    /// D20: an installed app's own shim and root script come first, only if its signature verifies; building from
    /// a checkout (which needs Xcode) is the fallback.
    @Test func theTerminalScriptPrefersTheInstalledApp() throws {
        let text = try String(contentsOfFile: tool, encoding: .utf8)
        let order = [
            #"for app in /Applications/DualControl.app "$home/Applications/DualControl.app"; do"#,
            #"/usr/bin/codesign --verify --strict --deep "$app""#,
            #"shim="$app/\#(AppBundle.shimPath)""#,
            #"root_script="$app/Contents/Resources/\#(UninstallGuide.scriptName)""#,
            #"if [ -z "$shim" ]; then"#,
            "swift build -c release --product dualcontrol-shim",
            "uninstall plan",
        ]
        var last = text.startIndex
        for step in order {
            let found = try #require(text.range(of: step, range: last..<text.endIndex), "\(step)")
            last = found.upperBound
        }
    }
#endif
