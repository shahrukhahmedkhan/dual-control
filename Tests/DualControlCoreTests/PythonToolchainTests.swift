import Foundation
import Testing

@testable import DualControlCore

private let scope = try? SessionScope(ceiling: "/Users/o/Developer", root: "/Users/o/Developer/team/p")
private let toolchains = "/Users/o/Developer/.dual-control/toolchains"

@Test func thePinIsOneReleaseForAppleSilicon() {
    #expect(PythonToolchain.version == "3.12.16")
    #expect(
        PythonToolchain.archiveURL
            == "https://github.com/astral-sh/python-build-standalone/releases/download/20261110/"
            + "cpython-3.12.16%2B20261110-aarch64-apple-darwin-install_only.tar.gz"
    )
    #expect(PythonToolchain.sha256.utf8.count == 64)
    #expect(PythonToolchain.sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) })
}

@Test func itIsInstalledInTheToolchainFolder() throws {
    let scope = try #require(scope)
    #expect(PythonToolchain.install(scope: scope) == toolchains + "/python-3.12.16")
    #expect(PythonToolchain.python(scope: scope) == toolchains + "/python-3.12.16/bin/python3.12")
}

@Test func anESPIDFInstallMayLinkIntoItButNoFurther() {
    let install = toolchains + "/esp-idf-v5.4"
    #expect(OwnerToolchain.mayLink(to: toolchains + "/python-3.12.16/bin/python3.12", install: install))
    #expect(OwnerToolchain.mayLink(to: toolchains + "/python-3.12.16", install: install))
    for target in [
        toolchains + "/python-3.12.17/bin/python3.12", toolchains + "/python-3.12.16x/bin/python3",
        toolchains + "/esp-idf-v5.3/tools", toolchains, toolchains + "/claude-code-2.1.311/claude",
        "/Users/o/Developer/.dual-control/agent-home/python3",
    ] {
        #expect(!OwnerToolchain.mayLink(to: target, install: install), "\(target)")
    }
}

@Test func espIDFInstallUsesTheOwnersPythonFirst() throws {
    let scope = try #require(scope)
    let python = toolchains + "/python-3.12.16/bin/python3.12"
    let environment = ESPIDFInstall.environment(scope: scope, git: "/usr/bin/git", python: python)
    #expect(environment["DC_PYTHON"] == python)
    #expect(ESPIDFInstall.environment(scope: scope, git: "/usr/bin/git")["DC_PYTHON"] == nil)
    // The script tries it before Homebrew's.
    let script = ESPIDFInstall.script
    let owner = try #require(script.range(of: "${DC_PYTHON:-}")?.lowerBound)
    let homebrew = try #require(script.range(of: "/opt/homebrew/bin/python3.13")?.lowerBound)
    #expect(owner < homebrew)
}

@Test func installingReadsTheOwnersPythonButCannotWriteIt() throws {
    let scope = try #require(scope)
    let lines = try SandboxProfile.installing(scope: scope).split(separator: "\n").map(String.init)
    let read = try #require(lines.firstIndex(of: #"(allow file-read* (subpath "\#(toolchains)/python-3.12.16"))"#))
    let hide = try #require(lines.firstIndex(of: #"(deny file-read* (subpath "/Users/o"))"#))
    #expect(read > hide)
    #expect(!lines.contains { $0.hasPrefix("(allow file-write*") && $0.contains("python-3.12.16") })
}

@Test func pythonInstallsAreAudited() throws {
    var supervisor = Supervisor(scope: try #require(scope), sandboxProblem: nil, resolvePath: { $0 })
    _ = supervisor.drainAuditLines()
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    supervisor.recordPythonInstall(install: "/i", digest: "ab12", problem: nil, now: start)
    supervisor.recordPythonInstall(install: "/j", digest: nil, problem: "bad\u{1B}", now: start)
    let lines = supervisor.drainAuditLines()
    #expect(lines.count == 2)
    #expect(lines[0].contains("python 3.12.16 installed in /i: sha256 ab12"))
    #expect(lines[1].contains("failed: bad\\\\u{1B}"))
    #expect(supervisor.feed.first?.tool == "python_install")
}
