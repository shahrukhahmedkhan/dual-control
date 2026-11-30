import Testing

@testable import DualControlCore

private let guide = SetupGuide(ownerUser: "alex", ownerHome: "/Users/alex")
private let script = "/Applications/DualControl.app/Contents/Resources/setup-agent.sh"

@Test func theWindowListsEveryChangeBeforeThePrompt() throws {
    let changes = try #require(guide).changes
    #expect(changes.map(\.id) == ["user", "sudoers", "folders", "acl"])
    #expect(changes.allSatisfy { !$0.title.isEmpty && !$0.detail.isEmpty })
    let text = changes.map { $0.title + " " + $0.detail }.joined(separator: "\n")
    // The user, hidden, its home; the exact sudoers line; the folders; the ACLs.
    #expect(text.contains("claude-agent"))
    #expect(text.contains("hidden"))
    #expect(text.contains("/Users/alex/Developer/.dual-control/agent-home"))
    #expect(text.contains("alex ALL=(claude-agent) NOPASSWD: /usr/bin/sandbox-exec"))
    #expect(text.contains("/etc/sudoers.d/dualcontrol"))
    #expect(text.contains("/Users/alex/Developer/.dual-control/tmp"))
    #expect(text.contains("/Users/alex/Developer/dual-control"))
    #expect(text.contains("deny"))
    #expect(!text.contains("admin user"))
}

@Test func theAdminCommandRunsTheBundledScriptWithQuotedArguments() throws {
    let command = try #require(guide?.adminCommand(script: script))
    #expect(command == "/bin/sh '\(script)' 'alex' '/Users/alex'")
}

@Test func oddHomesStayOneArgument() throws {
    let odd = try #require(SetupGuide(ownerUser: "alex", ownerHome: #"/Users/al'ex "x"\y $(z)"#))
    let command = try #require(odd.adminCommand(script: script))
    #expect(command.hasSuffix(#" 'alex' '/Users/al'\''ex "x"\y $(z)'"#))
}

@Test(arguments: ["relative/setup-agent.sh", "/a/../setup-agent.sh", "/a/b\0c", "/a/other.sh", "/a/setup-agent.sh/"])
func onlyTheBundledScriptIsRun(_ path: String) throws {
    #expect(try #require(guide).adminCommand(script: path) == nil)
}

@Test func theAppleScriptQuotesTheCommandForAppleScript() {
    let source = SetupGuide.appleScript(command: #"/bin/sh '/a b/s.sh' 'alex' '/Users/x "y"\z'"#)
    #expect(
        source
            == #"do shell script "/bin/sh '/a b/s.sh' 'alex' '/Users/x \"y\"\\z'" "#
            + #"with prompt "Dual Control needs your password once to set up the agent user." "#
            + "with administrator privileges"
    )
    // Line breaks cannot end the string early.
    #expect(!SetupGuide.appleScript(command: "a\nb").contains("\n"))
}

@Test func sudoersLetsTheOwnerRunOnlyTheSandboxAsTheAgent() throws {
    #expect(guide?.sudoersLine == "alex ALL=(claude-agent) NOPASSWD: /usr/bin/sandbox-exec")
}

@Test(arguments: ["", "root", "claude-agent", "a b", "a'b", "a;b", "$(x)", "-x", "ALL", "a\nb", "Ä"])
func oddOwnerNamesGetNoCommands(_ user: String) {
    #expect(SetupGuide(ownerUser: user, ownerHome: "/Users/x") == nil)
}

@Test(arguments: ["", "relative", "/", "/Users/x/../y", "/Users/x\0", "/Users/x\ny"])
func oddHomesGetNoCommands(_ home: String) {
    #expect(SetupGuide(ownerUser: "alex", ownerHome: home) == nil)
}

@Test func theAgentRunsCommandsThroughSudoWithoutAPrompt() {
    #expect(SetupGuide.runAsAgent == ["/usr/bin/sudo", "-n", "-u", "claude-agent", "--"])
}
