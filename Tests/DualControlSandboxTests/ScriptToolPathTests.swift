#if os(macOS)
    import Foundation
    import Testing

    /// D28: every absolute tool path in the shell scripts that ship or run releases is one macOS has. The 1.1.1 VM
    /// run met `/usr/bin/cat`, which is `/bin/cat` on macOS; a wrong path fails only where that line runs.
    private let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The app's scripts and every script under tools (the release scripts among them).
    private func scripts() throws -> [String] {
        var found: [String] = []
        for folder in ["App", "tools"] {
            let root = repo.appendingPathComponent(folder)
            let walker = try #require(FileManager.default.enumerator(atPath: root.path))
            for case let name as String in walker where name.hasSuffix(".sh") {
                found.append(root.appendingPathComponent(name).path)
            }
        }
        return found.sorted()
    }

    /// `/bin/x`, `/sbin/x`, `/usr/bin/x`, `/usr/sbin/x` and `/usr/libexec/x`, not as part of a longer path such as
    /// `/usr/local/bin/x` or `$HOME/.local/bin/x`.
    private var toolPath: Regex<(Substring, Substring)> {
        #/(?:^|[^A-Za-z0-9_./$-])(/(?:(?:usr/)?s?bin|usr/libexec)/[A-Za-z0-9_.+\[-]+)/#.anchorsMatchLineEndings()
    }

    @Test func everyAbsoluteToolPathInTheScriptsExistsOnMacOS() throws {
        let files = try scripts()
        #expect(files.contains { $0.hasSuffix("tools/release/vm-test.sh") })
        #expect(files.contains { $0.hasSuffix("App/DualControlApp/uninstall-agent.sh") })
        var paths: [String: Set<String>] = [:]
        for file in files {
            let text = try String(contentsOfFile: file, encoding: .utf8)
            for match in text.matches(of: toolPath) {
                paths[String(match.output.1), default: []].insert((file as NSString).lastPathComponent)
            }
        }
        #expect(paths.count > 40)
        for (path, users) in paths.sorted(by: { $0.key < $1.key }) {
            #expect(
                FileManager.default.isExecutableFile(atPath: path),
                "\(path) (in \(users.sorted().joined(separator: ", "))) does not exist on macOS"
            )
        }
        print("checked tool paths: " + paths.keys.sorted().joined(separator: " "))
    }

    @Test func theToolPatternFindsOnlyWholeToolPaths() {
        let text = #"/usr/bin/cat x; "$HOME/.local/bin/shim"; /usr/local/bin/brew; PATH=/usr/bin:/bin; /bin/[ -e x ]"#
        #expect(text.matches(of: toolPath).map { String($0.output.1) } == ["/usr/bin/cat", "/bin/["])
    }
#endif
