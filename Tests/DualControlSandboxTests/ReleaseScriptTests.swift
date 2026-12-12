#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import Foundation
    import Testing

    @testable import DualControlSandbox

    /// D20: the release scripts in tools/release and the signing in the Xcode build phases. What needs a Developer
    /// ID or Apple's notary service is checked by reading the scripts; the rest runs here.
    private let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private let release = repo.appendingPathComponent("tools/release")
    private let scripts = [
        "build-release.sh", "make-dmg.sh", "notarize.sh", "make-appcast.sh", "make-cask.sh", "vm-test.sh",
    ]
    /// D35: tools/publish is lab-only, as in the pre-commit hook. The public export is tested without it and
    /// without a .git; a public clone has a .git again.
    private let inTheLab = FileManager.default.fileExists(atPath: repo.appendingPathComponent("tools/publish").path)
    private let hasGit = FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git").path)

    private func path(_ name: String) -> String { release.appendingPathComponent(name).path }
    private func text(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }

    /// The lines that are not comments.
    private func code(_ path: String) throws -> [String] {
        try text(path).split(separator: "\n").map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
    }

    /// Runs `script` with `arguments` and a clean environment plus `environment`.
    private func run(_ script: String, _ arguments: [String], _ environment: [String: String] = [:]) throws
        -> SandboxRun
    {
        let base = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
        return try #require(
            Subprocess.run(
                ["/usr/bin/env", "-i"] + base.merging(environment) { $1 }.map { "\($0)=\($1)" }
                    + ["/bin/sh", path(script)] + arguments
            )
        )
    }

    @Test func everyScriptIsValidShell() {
        for name in scripts + ["common.sh"] {
            #expect(Subprocess.run(["/bin/sh", "-n", path(name)])?.status == 0, "\(name)")
        }
    }

    @Test(arguments: [[], ["1.0"], ["v1.0.1"], ["1.0.1;x"], ["1.0.1", "HEAD", "x"], ["1.0.1\n"]])
    func buildReleaseRefusesBadArgumentsFirst(_ arguments: [String]) throws {
        let result = try run("build-release.sh", arguments)
        #expect(result.status != 0)
        #expect(result.output.contains("usage:") || result.output.contains("is not a version"))
    }

    /// The commit has to carry the version already: nothing is built or signed for another.
    @Test(.enabled(if: inTheLab || hasGit)) func buildReleaseNeedsTheCommitsOwnVersion() throws {
        try #require(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git").path))
        let result = try run("build-release.sh", ["999.0.0"], ["DC_SIGN_IDENTITY": "-"])
        #expect(result.status == 1)
        #expect(result.output.contains("DualControlCore.version at"))
        #expect(result.output.contains("is not 999.0.0"))
    }

    @Test func makeDMGNeedsTheBuild() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("dc-release-test-\(getpid())").path
        let result = try run("make-dmg.sh", ["1.0.1"], ["DC_RELEASE_DIR": out, "DC_SIGN_IDENTITY": "-"])
        #expect(result.status == 1)
        #expect(result.output.contains("run tools/release/build-release.sh 1.0.1 first"))
    }

    @Test func notarizeNeedsAProfileAndADeveloperIDSignature() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dc-notarize-\(getpid()).dmg")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var result = try run("notarize.sh", [file.path])
        #expect(result.status == 1 && result.output.contains("set DC_NOTARY_PROFILE"))
        result = try run("notarize.sh", [file.path], ["DC_NOTARY_PROFILE": "test"])
        #expect(result.status == 1 && result.output.contains("is not signed with a Developer ID Application"))
        result = try run("notarize.sh", ["/bin/ls"], ["DC_NOTARY_PROFILE": "test"])
        #expect(result.status == 1 && result.output.contains("neither the app nor the DMG"))
    }

    /// Apple's log is read as JSON; any entry in `issues`, a warning too, stops the release.
    @Test func notaryLogsAreReadAsJSON() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dc-notary-\(getpid())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let logs = [
            "clean": #"{"status": "Accepted", "issues": null, "id": "1"}"#,
            "empty": #"{"status": "Accepted", "issues": []}"#,
            "warning": #"{"status": "Accepted", "issues": [{"severity": "warning", "path": "a", "message": "m"}]}"#,
            "invalid": #"{"status": "Invalid", "issues": [{"severity": "error", "message": "unsigned"}]}"#,
            "broken": #"{"status": "#,
        ]
        for (name, json) in logs {
            try Data(json.utf8).write(to: folder.appendingPathComponent(name + ".json"))
        }
        func shell(_ command: String) throws -> String {
            let result = try #require(
                Subprocess.run([
                    "/bin/sh", "-c", ". \"$0\"; " + command, path("common.sh"),
                ])
            )
            return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let file = { (name: String) in folder.appendingPathComponent(name + ".json").path }
        #expect(try shell("json_field '\(file("clean"))' status") == "Accepted")
        #expect(try shell("json_field '\(file("clean"))' id") == "1")
        #expect(try shell("json_field '\(file("clean"))' issues") == "")
        #expect(try shell("json_field '\(file("invalid"))' status") == "Invalid")
        #expect(try shell("notary_issues '\(file("clean"))'") == "")
        #expect(try shell("notary_issues '\(file("empty"))'") == "")
        #expect(try shell("notary_issues '\(file("warning"))'") == "warning a: m")
        #expect(try shell("notary_issues '\(file("invalid"))'") == "error : unsigned")
        #expect(try shell("notary_issues '\(file("broken"))'").hasPrefix("error: "))
        #expect(try shell("notary_issues '\(folder.path)/missing.json'").hasPrefix("error: "))
        #expect(try shell("check_version 1.2.3 && echo ok") == "ok")
        #expect(try shell("check_version 1.2 && echo ok").contains("is not a version"))
        #expect(try shell("timestamp_for - && echo && timestamp_for ABC") == "--timestamp=none\n--timestamp")
    }

    /// D24: make-dmg.sh's app-vs-DMG check compares Sparkle.framework's links instead of following them (no
    /// "Directory loop detected"), and fails on a changed file inside the framework, a changed link or a missing one.
    @Test func theDMGComparisonCoversSparkle() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dc-dmg-diff-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let a = root.appendingPathComponent("a")
        let b = root.appendingPathComponent("b")
        // Sparkle's shape: the parts live in Versions/B, Current points at B, the top level links into Current.
        let framework = a.appendingPathComponent("Contents/Frameworks/Sparkle.framework")
        let version = framework.appendingPathComponent("Versions/B")
        let files = [
            "Sparkle", "Autoupdate", "Resources/Info.plist", "Updater.app/Contents/MacOS/Updater",
            "XPCServices/Installer.xpc/Contents/MacOS/Installer",
        ]
        for file in files {
            let url = version.appendingPathComponent(file)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(file.utf8).write(to: url)
        }
        try fm.createSymbolicLink(
            atPath: framework.appendingPathComponent("Versions/Current").path,
            withDestinationPath: "B"
        )
        for top in ["Sparkle", "Autoupdate", "Resources", "Updater.app", "XPCServices"] {
            try fm.createSymbolicLink(
                atPath: framework.appendingPathComponent(top).path,
                withDestinationPath: "Versions/Current/\(top)"
            )
        }
        try fm.copyItem(at: a, to: b)
        let other = b.appendingPathComponent("Contents/Frameworks/Sparkle.framework")
        func compare() throws -> SandboxRun {
            try #require(
                Subprocess.run([
                    "/bin/sh", "-c", ". \"$0\"; same_tree \"$1\" \"$2\"", path("common.sh"), a.path, b.path,
                ])
            )
        }
        let same = try compare()
        #expect(same.status == 0)
        #expect(same.output.isEmpty, "\(same.output)")

        for file in files {
            let url = other.appendingPathComponent("Versions/B/\(file)")
            try Data("changed".utf8).write(to: url)
            #expect(try compare().status == 1, "\(file)")
            try Data(file.utf8).write(to: url)
        }
        #expect(try compare().status == 0)

        // Both hold a copy of B as A, and b's Current points at it: the same contents, only the link differs.
        for framework in [framework, other] {
            try fm.copyItem(
                at: framework.appendingPathComponent("Versions/B"),
                to: framework.appendingPathComponent("Versions/A")
            )
        }
        #expect(try compare().status == 0)
        let current = other.appendingPathComponent("Versions/Current").path
        try fm.removeItem(atPath: current)
        try fm.createSymbolicLink(atPath: current, withDestinationPath: "A")
        #expect(try compare().status == 1)
        try fm.removeItem(atPath: current)
        try fm.createSymbolicLink(atPath: current, withDestinationPath: "B")
        #expect(try compare().status == 0)

        try fm.removeItem(at: other.appendingPathComponent("Updater.app"))
        #expect(try compare().status == 1)
    }

    /// D24: make-dmg.sh uses that comparison, and no script in tools/ compares folders by following links.
    @Test func noToolComparesFoldersThroughLinks() throws {
        #expect(
            try code(path("make-dmg.sh")).contains { $0.hasPrefix("same_tree \"$app\" \"$mounted/DualControl.app\"") }
        )
        let tools = repo.appendingPathComponent("tools")
        let scripts = try #require(FileManager.default.enumerator(atPath: tools.path)).compactMap { $0 as? String }
            .filter { $0.hasSuffix(".sh") }
        // The lab adds check-bundled-versions.sh and tools/publish's three.
        #expect(scripts.count >= (inTheLab ? 10 : 8))
        for script in scripts {
            for line in try code(tools.appendingPathComponent(script).path) where line.contains("diff -r") {
                #expect(line.contains("--no-dereference"), "\(script): \(line)")
            }
        }
    }

    /// One vm-test.sh run at a time, so each run's socket check sees only its own folder.
    private let vmTestRuns = NSLock()

    private func sockets() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: "/tmp").filter { $0.hasPrefix("dcvm.") })
    }

    /// D25: vm-test.sh with a stand-in tart that records its calls and puts the VM at a name that never resolves,
    /// so ssh stops at once with its own error. Returns the run, tart's calls and the report; the run must remove
    /// its socket folder.
    private func vmTest(_ macos: String, tmpdir: String? = nil) throws -> (SandboxRun, String, String) {
        vmTestRuns.lock()
        defer { vmTestRuns.unlock() }
        let before = try sockets()
        defer { #expect((try? sockets().subtracting(before).isEmpty) == true, "macOS \(macos)") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dc-vm-test-\(getpid())-\(macos)")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tart = folder.appendingPathComponent("tart")
        try Data(
            """
            #!/bin/sh
            printf '%s\\n' "$*" >>"$(dirname "$0")/calls"
            [ "$1" != ip ] || echo vm.invalid

            """.utf8
        ).write(to: tart)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tart.path)
        let dmg = folder.appendingPathComponent("DualControl-1.0.0.dmg")
        try Data("x".utf8).write(to: dmg)
        var environment = ["PATH": folder.path + ":/usr/bin:/bin"]
        if let tmpdir { environment["TMPDIR"] = tmpdir }
        let result = try run("vm-test.sh", [dmg.path, macos], environment)
        let calls = (try? text(folder.appendingPathComponent("calls").path)) ?? ""
        let reports = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix("vm-test-") }
        let report = try reports.first.map { try text(folder.appendingPathComponent($0).path) } ?? ""
        return (result, calls, report)
    }

    /// D25: ssh's control socket fits the 104 bytes of a Unix socket path whatever TMPDIR is, and when SSH fails,
    /// the run says what ssh said and what to check, at once, and removes the socket folder.
    @Test func vmTestsControlSocketFitsAnyTMPDIR() throws {
        let tmpdir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dc-vm-test-tmpdir-" + String(repeating: "x", count: 120))
        try FileManager.default.createDirectory(at: tmpdir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpdir) }
        let started = Date()
        let (result, _, report) = try vmTest("26", tmpdir: tmpdir.path)
        #expect(result.status == 1)
        #expect(!result.output.contains("ControlPath too long"), "\(result.output)")
        #expect(result.output.contains("Could not resolve hostname vm.invalid"), "\(result.output)")
        #expect(result.output.contains("vm-test: SSH to admin@vm.invalid did not come up. Check that"))
        #expect(result.output.contains("Remote Login is on in the VM"))
        #expect(report.contains("FAIL  SSH to the VM (try 1): ssh: Could not resolve hostname vm.invalid"))
        #expect(Date().timeIntervalSince(started) < 30)
        // The longest path ssh makes: the folder, a slash, %C, and its temporary suffix.
        let script = try text(path("vm-test.sh"))
        #expect(script.contains("sockets=$(/usr/bin/mktemp -d /tmp/dcvm.XXXXXX)\n"))
        #expect(script.contains("-o ControlPath=\"$sockets/%C\""))
        #expect("/tmp/dcvm.XXXXXX".utf8.count + 1 + 40 + 17 < 104)
        #expect(!script.contains("ssh -q"))
    }

    /// D26: the app is installed by a drag in Finder, as a person does it; a copy made in Terminal is translocated
    /// even in /Applications. It stays quarantined, and Gatekeeper still checks the DMG and the app.
    @Test func vmTestInstallsTheAppLikeAPerson() throws {
        let script = try text(path("vm-test.sh"))
        #expect(!script.contains("/usr/bin/ditto") && !script.contains("hdiutil attach"))
        #expect(script.contains(#"vm "/usr/bin/open \"\$HOME/Downloads/$dmg_name\"""#))
        #expect(script.contains("drag Dual Control onto Applications"))
        #expect(script.contains("xattr -p com.apple.quarantine /Applications/DualControl.app"))
        #expect(script.contains("spctl -a -t open --context context:primary-signature"))
        #expect(script.contains("spctl -a -vvv -t exec /Applications/DualControl.app"))
        let open = try #require(script.range(of: "/usr/bin/open /Applications/DualControl.app"))
        let drag = try #require(script.range(of: "drag Dual Control onto Applications"))
        #expect(drag.lowerBound < open.lowerBound)
    }

    /// D28: where macOS left claude-agent after Uninstall, it must still be hidden, and the owner deletes it with
    /// the command copied from the app's uninstall view (before quitting it), before the leftover checks, which
    /// still count the user.
    @Test func vmTestDeletesALeftAgentInTerminalBeforeTheChecks() throws {
        let script = try text(path("vm-test.sh"))
        let order = [
            "\"Uninstall\"\n", "if vm /usr/bin/id claude-agent >/dev/null 2>&1; then",
            "the left claude-agent is hidden",
            "click Copy in Dual Control, then Cmd+V in the VM's Terminal", "click Quit Dual Control.",
            "/usr/bin/id claude-agent >/dev/null 2>&1 && left \"the claude-agent user\"",
        ]
        var last = script.startIndex
        for step in order {
            let found = try #require(script.range(of: step, range: last..<script.endIndex), "\(step)")
            last = found.upperBound
        }
        #expect(!script.contains("System Settings > Users & Groups") && !script.contains("Delete User"))
        for strict in ["the claude-agent record", "Deleted Users", "a running DualControl", "~/Developer/vm-test"] {
            #expect(script.contains(strict), "\(strict)")
        }
    }

    /// D40: the owner types nothing in the VM (the host's clipboard does not reach it). No step asks for a command
    /// typed there; the copied command is pasted with the VM's own clipboard, and when it is skipped, nothing is run
    /// over SSH in its place and what only it removes is recorded as skipped, not as a failure. An empty answer
    /// about the DMG window is asked again, not recorded.
    @Test func vmTestAsksForNothingTypedInTheVM() throws {
        let script = try text(path("vm-test.sh"))
        #expect(!script.contains("rmdir ~/Developer/.dual-control; echo"))
        #expect(!script.contains("rmdir in the VM's Terminal"))
        #expect(!script.contains("What number did it print?"))
        #expect(!script.contains("Which command did the uninstall view offer to copy?"))
        #expect(!script.contains("paste it, press Return"))
        #expect(script.contains("click Copy in Dual Control, then Cmd+V in the VM's Terminal"))
        // Skipped: logged as skipped, the SSH rmdir only runs when the command was not.
        #expect(script.contains(#"type "skip" and Enter if you skipped it"#))
        #expect(script.contains(#"log "skip  $2 ($3)""#))
        let skipped = try #require(script.range(of: #"if [ "$skipped" = 1 ]; then"#))
        let sshRmdir = try #require(script.range(of: #"ssh_rmdir=$(vm '/bin/rmdir"#))
        #expect(skipped.upperBound < sshRmdir.lowerBound)
        #expect(script.contains("not removed over SSH in its place"))
        // Leftovers: only the user, its record and an empty work area become "skip"; anything else stays LEFT.
        #expect(script.contains(#"left "~/Developer/.dual-control (empty)""#))
        #expect(
            script.contains(
                #"s/^LEFT  (the claude-agent user|the claude-agent record|~\/Developer\/\.dual-control \(empty\))$/"#
                    + #"skip  \1 (the copied command was skipped)/"#
            )
        )
        // The DMG window: asked until answered.
        #expect(script.contains("ask_until \"Did the DMG window show"))
        #expect(script.contains(#"while [ -z "$answer" ]; do"#))
        #expect(!script.contains("\"DMG window as designed\""))
    }

    /// D28: Quit Dual Control is checked, Check for Updates and the Local Network prompt are asked about and
    /// logged, and the Full Disk Access list is recorded.
    @Test func vmTestChecksQuitUpdatesAndPrompts() throws {
        let script = try text(path("vm-test.sh"))
        let order = [
            "\"Local Network\"\n", "Did macOS show the Local Network prompt? [y/n]",
            "DualControl > Check for Updates…", "What did Check for Updates show?", "\"Uninstall\"\n",
            "\"Quit Dual Control\"\n", "vm '/usr/bin/pgrep -x DualControl'", "Quit Dual Control left the app running",
            "\"app to the Trash\"", "kTCCServiceSystemPolicyAllFiles", "uninstall left",
        ]
        var last = script.startIndex
        for step in order {
            let found = try #require(script.range(of: step, range: last..<script.endIndex), "\(step)")
            last = found.upperBound
        }
        #expect(!script.contains("/usr/bin/cat"))
    }

    /// D42: on macOS 27 the app's settings were there again at the end. The report names their keys and when the
    /// file last changed, 3 s after Quit (after the app's removal after the exit) and in the final check, so the
    /// next run shows what wrote them and when. D43: macOS 27 can keep the file with no keys, which is a note; the
    /// settings are left only if a key is.
    @Test func vmTestNamesTheSettingsKeysLeft() throws {
        let script = try text(path("vm-test.sh"))
        let keys = #"/usr/bin/sed -nE 's/^    ("([^"]*)"|([^ "]+)) = .*/\2\3/p'"#
        let order = [
            "Quit Dual Control left the app running", "/bin/sleep 3", keys, "${keys:-no keys}", "(file changed %Sm)",
            "the app's preferences 3 s after Quit", "\"app to the Trash\"", keys,
            #"if [ -n "$prefs_keys" ] || /usr/bin/defaults export dev.dualcontrol.app - 2>/dev/null | /usr/bin/grep -q '<key>'; then"#,
            "left \"the app's preferences: ", "(file changed %Sm)", #"elif [ -e "$prefs_plist" ]; then"#,
            "printf 'note  %s\\n' \"the app's preferences file is there with no keys ", "(file changed %Sm)",
        ]
        var last = script.startIndex
        for step in order {
            let found = try #require(script.range(of: step, range: last..<script.endIndex), "\(step)")
            last = found.upperBound
        }
        #expect(!script.contains(#"/usr/bin/defaults read dev.dualcontrol.app >/dev/null 2>&1 && left"#))
    }

    /// D25: macOS 27 is one of the versions, with its Cirrus Labs image; anything else is refused before tart runs.
    @Test func vmTestTakesMacOS27() throws {
        let (result, calls, report) = try vmTest("27")
        #expect(result.status == 1)
        #expect(calls.contains("clone ghcr.io/cirruslabs/macos-golden-gate-vanilla:latest dual-control-test-27\n"))
        #expect(report.contains("on macOS 27 (ghcr.io/cirruslabs/macos-golden-gate-vanilla:latest)"))
        let (refused, none, _) = try vmTest("28")
        #expect(refused.status == 1)
        #expect(
            refused.output.contains("vm-test: macOS 28 is not one of 26, 27 (Dual Control needs macOS 26 or newer)")
        )
        #expect(none.isEmpty)
        // D41: 14 and 15 are no longer offered.
        let (old, oldCalls, _) = try vmTest("15")
        #expect(old.status == 1 && old.output.contains("vm-test: macOS 15 is not one of 26, 27") && oldCalls.isEmpty)
        let usage = try run("vm-test.sh", [])
        #expect(usage.status == 2 && usage.output.contains("<26|27> [--keep]"))
        #expect(try text(path("vm-test.md")).contains("DualControl-<version>.dmg 27\n"))
    }

    /// D25: tart comes from the openai/tools tap; the frozen cirruslabs/cli tap is named nowhere.
    @Test func vmTestNamesTheCurrentTart() throws {
        let dmg = FileManager.default.temporaryDirectory.appendingPathComponent("DualControl-\(getpid()).dmg")
        try Data("x".utf8).write(to: dmg)
        defer { try? FileManager.default.removeItem(at: dmg) }
        let result = try run("vm-test.sh", [dmg.path, "26"])
        let hint = "brew trust openai/tools && brew install openai/tools/tart"
        #expect(result.status == 1)
        #expect(result.output.contains("vm-test: tart is not installed (\(hint))"))
        for file in ["vm-test.sh", "vm-test.md"] {
            let content = try text(path(file))
            #expect(content.contains(hint), "\(file)")
            #expect(!content.contains("cirruslabs/cli"), "\(file)")
        }
    }

    /// Inside-out with the hardened runtime and a timestamp; never --deep, never entitlements.
    @Test func signingFollowsTheNotarisationChecklist() throws {
        let build = try code(path("build-release.sh"))
        // One way to sign, used for every part.
        let signs = build.filter { $0.contains("codesign --force --sign") }
        #expect(signs.count == 1)
        for line in signs {
            #expect(line.contains("--options runtime \"$timestamp\" \"$@\""), "\(line)")
        }
        // Each of the 8 Mach-Os has its signing rule, and every rule signs with it.
        let rules = build.filter {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix("\"$sparkle_b/") || line.hasPrefix("Contents/")
        }
        #expect(rules.count == 8)
        for rule in rules {
            #expect(rule.contains(") sign "), "\(rule)")
        }
        let all =
            try (scripts + ["common.sh"]).flatMap { try code(path($0)) }
            + (try code(repo.appendingPathComponent("App/embed-shim.sh").path))
            + (try code(repo.appendingPathComponent("App/embed-tmux.sh").path))
        for line in all where line.contains("codesign") {
            #expect(!line.contains("--deep") || line.contains("--verify"), "\(line)")
            #expect(!line.contains("--entitlements") || line.contains("codesign -d "), "\(line)")
        }
        // Signed in the order of $machos, which is inside-out (everyHelperIsSigned).
        let whole = try text(path("build-release.sh"))
        #expect(whole.contains("for path in $machos; do\n\tcase $path in\n\t\"$sparkle_b/XPCServices"))
        #expect(whole.contains("\tContents/MacOS/DualControl) sign \"$app\" ;;\n"))
        // Sparkle is thinned to arm64 before it is signed, and the key is the commit's.
        let thin = try #require(whole.range(of: "lipo -thin arm64"))
        let loop = try #require(whole.range(of: "sign() {"))
        #expect(thin.lowerBound < loop.lowerBound)
        #expect(whole.contains("show \"$commit:tools/release/sparkle-public-key.txt\""))
        #expect(whole.contains("SPARKLE_PUBLIC_KEY=\"$key\" build"))
        // Built from the commit, without uncommitted files, packages pinned.
        #expect(whole.contains("git -C \"$repo\" archive"))
        #expect(whole.contains("-disableAutomaticPackageResolution"))
        #expect(whole.contains("CODE_SIGNING_ALLOWED=NO"))
        // The checks notarize.sh runs after stapling.
        let notarize = try text(path("notarize.sh"))
        for check in [
            "spctl -a -vvv -t exec", "spctl -a -vvv -t open --context context:primary-signature",
            "stapler validate", "notarytool log", "shasum -a 256", "--wait",
        ] {
            #expect(notarize.contains(check), "\(check)")
        }
    }

    /// Every Mach-O the bundle ships is in the list that is signed and checked, inside-out: Sparkle's nested code,
    /// then its framework, then the helpers, the app last.
    @Test func everyHelperIsSigned() throws {
        let result = try #require(
            Subprocess.run(["/bin/sh", "-c", ". \"$0\"; printf '%s\\n' $machos", path("common.sh")])
        )
        let sparkle = "Contents/Frameworks/Sparkle.framework/Versions/B/"
        #expect(
            result.output.split(separator: "\n").map(String.init) == [
                sparkle + "XPCServices/Installer.xpc/Contents/MacOS/Installer",
                sparkle + "XPCServices/Downloader.xpc/Contents/MacOS/Downloader",
                sparkle + "Autoupdate",
                sparkle + "Updater.app/Contents/MacOS/Updater",
                sparkle + "Sparkle",
                "Contents/Helpers/dualcontrol-shim",
                "Contents/Helpers/tmux",
                "Contents/MacOS/DualControl",
            ]
        )
        #expect(AppBundle.shimPath == "Contents/Helpers/dualcontrol-shim")
    }

    /// D21: only a real Ed25519 public key counts; the placeholder never does.
    @Test func onlyARealSparkleKeyIsUsable() throws {
        let key = Data(repeating: 9, count: 32).base64EncodedString()
        func usable(_ value: String) throws -> Bool {
            let result = try #require(
                Subprocess.run(["/bin/sh", "-c", ". \"$0\"; usable_key \"$1\"", path("common.sh"), value])
            )
            return result.status == 0
        }
        #expect(try usable(key))
        for bad in [
            "", "PLACEHOLDER", Data(repeating: 9, count: 31).base64EncodedString(),
            Data(repeating: 9, count: 33).base64EncodedString(), key + " ", "$(x)" + key.dropFirst(4),
        ] {
            #expect(try !usable(bad), "\(bad)")
        }
        let file = try text(path("sparkle-public-key.txt")).trimmingCharacters(in: .newlines)
        let fileIsAKey = try usable(file)
        #expect(file == "PLACEHOLDER" || fileIsAKey)
    }

    /// A Developer ID build with the placeholder key stops before it builds anything: it could never update.
    @Test(.enabled(if: inTheLab || hasGit)) func aDeveloperIDBuildNeedsTheUpdateKey() throws {
        try #require(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git").path))
        let atHead = try #require(
            Subprocess.run(["/usr/bin/git", "-C", repo.path, "show", "HEAD:" + "tools/release/sparkle-public-key.txt"])
        )
        let versionAtHead = try #require(
            Subprocess.run([
                "/usr/bin/git", "-C", repo.path, "show", "HEAD:Sources/DualControlCore/DualControlCore.swift",
            ])
        )
        // Only meaningful once this commit carries the version and the placeholder.
        guard atHead.status == 0, atHead.output == "PLACEHOLDER\n",
            versionAtHead.output.contains("\"\(DualControlCore.version)\"")
        else { return }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("dc-release-key-\(getpid())").path
        let result = try run(
            "build-release.sh",
            [DualControlCore.version],
            ["DC_SIGN_IDENTITY": "Developer ID test", "DC_RELEASE_DIR": out]
        )
        #expect(result.status == 1)
        #expect(result.output.contains("is not a Sparkle public key"))
        #expect(!FileManager.default.fileExists(atPath: out))
    }

    @Test func theAppcastNeedsANotarisedDeveloperIDRelease() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("dc-appcast-test-\(getpid())")
        defer { try? FileManager.default.removeItem(at: out) }
        var result = try run("make-appcast.sh", ["1.1.0"], ["DC_RELEASE_DIR": out.path])
        #expect(result.status == 1 && result.output.contains("DualControl-1.1.0.dmg is missing"))
        let folder = out.appendingPathComponent("1.1.0")
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("DualControl.app"),
            withIntermediateDirectories: true
        )
        try Data("x".utf8).write(to: folder.appendingPathComponent("DualControl-1.1.0.dmg"))
        result = try run("make-appcast.sh", ["1.1.0"], ["DC_RELEASE_DIR": out.path])
        #expect(result.status == 1 && result.output.contains("only a Developer ID release goes into the feed"))
        result = try run("make-appcast.sh", ["1.1"])
        #expect(result.status != 0 && result.output.contains("is not a version"))
    }

    /// The feed: the DMG and the whole appcast signed with the owner's key, checked against the key the app trusts.
    @Test func theAppcastIsSignedTwiceWithTheTrustedKey() throws {
        let script = try text(path("make-appcast.sh"))
        for check in [
            "generate_keys\" -p", "[ \"$mine\" = \"$key\" ]", "sign_update\" \"$dmg\"", "sign_update\" \"$appcast\"",
            "sign_update\" --verify \"$appcast\"", "sign_update\" --verify \"$dmg\" \"$edsig\"", "stapler validate",
            "-disableAutomaticPackageResolution", "releases/download/v$version/DualControl-$version.dmg",
        ] {
            #expect(script.contains(check), "\(check)")
        }
        #expect(!script.contains("--ed-key-file"))
        #expect(!script.contains("-s "))
    }

    /// D37: the cask is made only from the notarised DMG.
    @Test func theCaskNeedsANotarisedDMG() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("dc-cask-test-\(getpid())")
        defer { try? FileManager.default.removeItem(at: out) }
        var result = try run("make-cask.sh", ["1.1.0"], ["DC_RELEASE_DIR": out.path])
        #expect(result.status == 1 && result.output.contains("DualControl-1.1.0.dmg is missing"))
        let folder = out.appendingPathComponent("1.1.0")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("DualControl-1.1.0.dmg"))
        result = try run("make-cask.sh", ["1.1.0"], ["DC_RELEASE_DIR": out.path])
        #expect(result.status == 1 && result.output.contains("the DMG is not stapled"))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("dual-control.rb").path))
        result = try run("make-cask.sh", ["1.1"])
        #expect(result.status != 0 && result.output.contains("is not a version"))
    }

    /// D37: brew installs and quits the app, nothing more. The agent user, the sudoers rule and the work area are the
    /// app's own Uninstall's, which the caveats send the user to; zap keeps away from ~/Developer and Documents.
    @Test func theCaskLeavesTheAgentToTheAppsUninstall() throws {
        let script = try text(path("make-cask.sh"))
        for line in [
            "releases/download/v#{version}/DualControl-#{version}.dmg", "strategy :github_latest", "auto_updates true",
            "depends_on arch: :arm64", "depends_on macos: :tahoe", "app \"DualControl.app\"",
            "uninstall quit: \\\"$bundle_id\\\"", "Setup… ▸ Uninstall…",
        ] {
            #expect(script.contains(line), "\(line)")
        }
        for word in ["sudo", "dscl", "Developer", "Documents", "delete:", "script:", "launchctl", "pkgutil"] {
            #expect(!script.split(separator: "\n").contains { $0.contains("say") && $0.contains(word) }, "\(word)")
        }
    }

    /// D39: Homebrew refuses a cask from a tap the user has not tapped, so every install line taps it first.
    @Test func theBrewInstallTapsFirst() throws {
        let readme = try text(repo.appendingPathComponent("README.md").path)
        let release = try text(path("README.md"))
        let script = try text(path("make-cask.sh"))
        for (name, file, tap) in [
            ("README.md", readme, "brew tap shahrukhahmedkhan/tap"),
            ("make-cask.sh", script, "brew tap shahrukhahmedkhan/tap"),
            ("tools/release/README.md", release, "brew tap <owner>/tap"),
        ] {
            #expect(file.contains(tap) && file.contains("brew install --cask dual-control"), "\(name)")
        }
        #expect(!readme.contains("tap/dual-control") && !readme.contains("is to follow"))
        #expect(release.contains("gh api -X PUT") && release.contains("homebrew-tap/contents/Casks/dual-control.rb"))
    }

    /// D41: the app needs macOS 26, and every place that builds for it, checks it or promises it says 26.
    @Test func theMinimumIsMacOS26Everywhere() throws {
        func file(_ name: String) throws -> String { try text(repo.appendingPathComponent(name).path) }
        let project = try file("App/DualControl.xcodeproj/project.pbxproj")
        let targets = project.split(separator: "\n").filter { $0.contains("MACOSX_DEPLOYMENT_TARGET") }
        #expect(!targets.isEmpty && targets.allSatisfy { $0.contains("MACOSX_DEPLOYMENT_TARGET = 26.0;") })
        for (name, line) in [
            ("Package.swift", "platforms: [.macOS(.v26)]"),
            ("App/embed-tmux.sh", "deployment=26.0\n"),
            ("tools/release/common.sh", "floor=26\n"),
            ("tools/release/common.sh", #"[ "${sdk%%.*}" -ge 26 ]"#),
            ("tools/release/make-appcast.sh", "<sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>"),
            ("tools/release/make-cask.sh", "depends_on macos: :tahoe'"),
            ("tools/install.sh", #"[ "${macos%%.*}" -ge 26 ]"#),
            ("Sources/DualControlSandbox/DoctorChecks.swift", "version.majorVersion >= 26"),
            ("Sources/DualControlSandbox/DoctorChecks.swift", #"title: "Apple silicon, macOS 26 or newer""#),
            ("README.md", "Apple silicon Macs with macOS 26 or newer."),
            ("README.md", "platform-macOS%2026%2B"),
            ("tools/release/vm-test.sh", "<26|27>"),
        ] {
            #expect(try file(name).contains(line), "\(name): \(line)")
        }
        for name in [
            "Package.swift", "README.md", "docs/USING.md", "tools/install.sh", "tools/release/README.md",
            "tools/release/vm-test.sh", "tools/release/vm-test.md", "Sources/DualControlCore/LocalNetwork.swift",
            "Sources/DualControlNetwork/LocalNetworkPermission.swift", "App/DualControlApp/SetupSheet.swift",
        ] {
            let body = try file(name)
            for old in ["macOS 14", "macOS 15", "sonoma", "sequoia", ".v14", "15 and newer", "macOS(.v15)"] {
                #expect(!body.contains(old), "\(name) still says \(old)")
            }
        }
    }

    /// Xcode's own signing of the helpers: a timestamp for a real identity, none for ad-hoc.
    @Test func theBuildPhasesTimestampRealSignatures() throws {
        for name in ["App/embed-shim.sh", "App/embed-tmux.sh"] {
            let script = try text(repo.appendingPathComponent(name).path)
            #expect(script.contains("timestamp=--timestamp\n"), "\(name)")
            #expect(script.contains(#"[ "$EXPANDED_CODE_SIGN_IDENTITY" != - ] || timestamp=--timestamp=none"#))
            #expect(script.contains(#"--options runtime "$timestamp" \"#), "\(name)")
            #expect(!script.contains("--options runtime --timestamp=none"), "\(name)")
        }
    }

    /// D28: every program and framework the app carries has its licence file copied into
    /// Contents/Resources/Licenses, a NOTICE entry and a line in the About window's credits; Sparkle too.
    @Test func everyBundledLicenceIsCopiedAndNamed() throws {
        let embed = try text(repo.appendingPathComponent("App/embed-tmux.sh").path)
        let notice = try text(repo.appendingPathComponent("NOTICE").path)
        let credits = try text(repo.appendingPathComponent("App/DualControlApp/Credits.rtf").path)
        for (name, file) in [
            ("tmux", "tmux-COPYING"), ("libevent", "libevent-LICENSE"), ("jemalloc", "jemalloc-COPYING"),
            ("Sparkle", "Sparkle-LICENSE"),
        ] {
            #expect(embed.contains("\"$licenses/\(file)\""), "\(file)")
            #expect(notice.contains("\n\(name) — https://"), "\(name)")
            #expect(credits.contains(name), "\(name)")
        }
        let sparkle = try text(repo.appendingPathComponent("App/Licenses/Sparkle-LICENSE").path)
        #expect(sparkle.contains("Permission is hereby granted, free of charge"))
        #expect(notice.contains("Contents/Resources/Licenses/Sparkle-LICENSE"))
    }

    /// No identity, team or keychain profile of anyone's is written into the scripts: they come from the
    /// environment or the keychain when the maintainer runs them.
    @Test func noIdentityIsInTheScripts() throws {
        let team = try Regex(#"\([A-Z0-9]{10}\)|\b[0-9A-F]{40}\b"#)
        let name = try Regex(#"Developer ID Application: [A-Za-z]"#)
        for file in scripts + ["common.sh", "README.md", "vm-test.md"] {
            let content = try text(path(file))
            #expect(content.firstMatch(of: team) == nil, "\(file)")
            #expect(content.firstMatch(of: name) == nil, "\(file)")
            #expect(!content.contains("/Users/"), "\(file)")
        }
    }

    /// The public export carries the release tools.
    @Test(.enabled(if: inTheLab)) func theReleaseToolsArePublic() throws {
        let manifest = try text(repo.appendingPathComponent("tools/publish/public-manifest.txt").path)
        let lines = Set(manifest.split(separator: "\n").map(String.init))
        for file in scripts + ["common.sh", "README.md", "vm-test.md", "sparkle-public-key.txt"] {
            #expect(lines.contains("tools/release/" + file), "\(file)")
        }
        #expect(lines.contains("tools/install.sh"))
    }
#endif
