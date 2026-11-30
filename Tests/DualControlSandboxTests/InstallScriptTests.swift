#if canImport(Darwin)
    import Foundation
    import Testing

    @testable import DualControlSandbox

    /// D21: tools/install.sh, the build-from-source install. What needs Xcode to build or a running app is checked
    /// by reading the script; the refusals before the build run here.
    private let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private let script = repo.appendingPathComponent("tools/install.sh").path

    private func code() throws -> [String] {
        try String(contentsOfFile: script, encoding: .utf8).split(separator: "\n").map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
    }

    @Test func theInstallScriptIsValidShell() {
        #expect(Subprocess.run(["/bin/sh", "-n", script])?.status == 0)
    }

    /// No admin rights: it never runs sudo (it only tells you about xcode-select).
    @Test func installNeverUsesSudo() throws {
        for line in try code() where line.contains("sudo") {
            #expect(line.contains("fail \"") || line.contains("say \""), "\(line)")
        }
    }

    /// A running app is quit only after the owner says yes, and the swap waits until no Dual Control runs.
    @Test func installAsksBeforeQuittingAndSwapsOnlyWhenNothingRuns() throws {
        let text = try String(contentsOfFile: script, encoding: .utf8)
        let ask = try #require(text.range(of: "read -r answer"))
        let quit = try #require(text.range(of: "to quit\""))
        let wait = try #require(text.range(of: "while /usr/bin/pgrep -U \"$owner\" -x DualControl"))
        let swap = try #require(text.range(of: "/usr/bin/ditto \"$built\" \"$dest\""))
        #expect(ask.lowerBound < quit.lowerBound)
        #expect(quit.lowerBound < wait.lowerBound)
        #expect(wait.lowerBound < swap.lowerBound)
        // Checked after the copy, then registered and opened on Setup.
        for check in [
            "codesign --verify --strict --deep \"$dest\"", "diff -r -q --no-dereference \"$built\" \"$dest\"",
            "\"$lsregister\" -f \"$dest\"",
            "open \"$dest\" --args --show-setup", "chmod -R go-w \"$dest\"", "-disableAutomaticPackageResolution",
        ] {
            #expect(text.contains(check), "\(check)")
        }
        // A build from source never carries an update key.
        #expect(!text.contains("SPARKLE_PUBLIC_KEY"))
    }

    /// D22: --yes quits without asking; with no terminal and no --yes it stops instead of blocking on read.
    @Test func installNeverWaitsOnInputWithoutATerminal() throws {
        let text = try String(contentsOfFile: script, encoding: .utf8)
        let yes = try #require(text.range(of: "if [ \"$yes\" = yes ]; then"))
        let tty = try #require(text.range(of: "elif [ -t 0 ]; then"))
        let ask = try #require(text.range(of: "read -r answer"))
        let refuse = try #require(text.range(of: "there is no terminal to ask on"))
        #expect(yes.lowerBound < tty.lowerBound)
        #expect(tty.lowerBound < ask.lowerBound)
        #expect(ask.lowerBound < refuse.lowerBound)
        #expect(text.components(separatedBy: "read -r").count == 2)
    }

    @Test func anUnknownOptionIsRefusedBeforeAnything() throws {
        let result = try #require(
            Subprocess.run(["/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "/bin/sh", script, "--yse"])
        )
        #expect(result.status == 1)
        #expect(result.output.contains("unknown option --yse"), "\(result.output)")
    }

    /// D22: the final comparison doesn't follow a framework's links (no "Directory loop detected"), and still
    /// fails on a changed file, a changed link or a missing link.
    @Test func theInstallComparisonHandlesLinksAndCatchesDifferences() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dc-install-diff-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let a = root.appendingPathComponent("a")
        let b = root.appendingPathComponent("b")
        let version = a.appendingPathComponent("F.framework/Versions/B")
        try fm.createDirectory(at: version, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: version.appendingPathComponent("F"))
        try fm.createSymbolicLink(
            atPath: version.deletingLastPathComponent().appendingPathComponent("Current").path,
            withDestinationPath: "B"
        )
        try fm.createSymbolicLink(
            atPath: a.appendingPathComponent("F.framework/F").path,
            withDestinationPath: "Versions/Current/F"
        )
        try fm.createSymbolicLink(atPath: version.appendingPathComponent("loop").path, withDestinationPath: ".")
        try fm.copyItem(at: a, to: b)
        func compare() throws -> SandboxRun {
            try #require(Subprocess.run(["/usr/bin/diff", "-r", "-q", "--no-dereference", a.path, b.path]))
        }
        let same = try compare()
        #expect(same.status == 0)
        #expect(!same.output.contains("loop"), "\(same.output)")

        let file = b.appendingPathComponent("F.framework/Versions/B/F")
        try Data("y".utf8).write(to: file)
        #expect(try compare().status == 1)
        try Data("x".utf8).write(to: file)

        let current = b.appendingPathComponent("F.framework/Versions/Current").path
        try fm.removeItem(atPath: current)
        try fm.createSymbolicLink(atPath: current, withDestinationPath: "A")
        #expect(try compare().status == 1)
        try fm.removeItem(atPath: current)
        try fm.createSymbolicLink(atPath: current, withDestinationPath: "B")
        #expect(try compare().status == 0)

        try fm.removeItem(atPath: b.appendingPathComponent("F.framework/F").path)
        #expect(try compare().status == 1)
    }

    @Test func aTeamIDMustLookLikeOne() throws {
        for team in ["bad;team", "ABCDEFGHI", "abcdefghij"] {
            let result = try #require(
                Subprocess.run([
                    "/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "HOME=\(NSHomeDirectory())",
                    "DC_DEVELOPMENT_TEAM=\(team)",
                    "/bin/sh", script,
                ])
            )
            #expect(result.status == 1)
            // Refused before anything is built: for the team, or earlier for this Mac.
            #expect(
                result.output.contains("must be a Team ID") || result.output.contains("/Applications/DualControl.app")
                    || result.output.contains("Xcode"),
                "\(result.output)"
            )
        }
    }
#endif
