import Testing

@testable import DualControlCore

private let script = "/Applications/DualControl.app/Contents/Resources/uninstall-agent.sh"

private func guide() throws -> UninstallGuide {
    try #require(UninstallGuide(ownerUser: "alex", ownerHome: "/Users/alex"))
}

@Test func theOwnerIsValidatedLikeSetUp() {
    #expect(UninstallGuide(ownerUser: "root", ownerHome: "/var/root") == nil)
    #expect(UninstallGuide(ownerUser: "a b", ownerHome: "/Users/alex") == nil)
    #expect(UninstallGuide(ownerUser: "alex", ownerHome: "relative") == nil)
    #expect(UninstallGuide(ownerUser: "alex", ownerHome: "/Users/alex") != nil)
}

@Test func theAdminCommandRunsOnlyTheUninstallScript() throws {
    let guide = try guide()
    #expect(guide.adminCommand(script: script) == "/bin/sh '\(script)' 'alex' '/Users/alex'")
    #expect(guide.adminCommand(script: "/Applications/DualControl.app/Contents/Resources/setup-agent.sh") == nil)
    #expect(guide.adminCommand(script: "relative/uninstall-agent.sh") == nil)
    #expect(guide.adminCommand(script: "/a/../uninstall-agent.sh") == nil)
    let apple = SetupGuide.appleScript(command: "x", prompt: UninstallGuide.adminPrompt)
    #expect(apple.contains("remove the agent user") && apple.hasSuffix("with administrator privileges"))
}

@Test func theRepoAndProjectsAreNeverRemoved() throws {
    let guide = try guide()
    #expect(guide.removedFolders.contains("/Users/alex/Developer/.dual-control"))
    for removed in guide.removedFolders + guide.removedFiles {
        #expect(!SessionScope.isSameOrInsideIgnoringCase(guide.protectedRepo, removed), "\(removed)")
        #expect(!SessionScope.isSameOrInsideIgnoringCase(removed, guide.protectedRepo), "\(removed)")
        #expect(removed != guide.developer && removed != guide.ownerHome)
        // Nothing under the Developer folder but the work area.
        if SessionScope.isStrictlyInside(removed, guide.developer) { #expect(removed == guide.workArea) }
    }
}

@Test func theListNamesEverythingBeforeAnythingIsDone() throws {
    let guide = try guide()
    let text = guide.items(keepLogs: true).map { $0.title + "\n" + $0.detail }.joined(separator: "\n")
    for expected in [
        SetupGuide.sudoersPath, "claude-agent", "/Users/alex/Developer/.dual-control/agent-home",
        "/Users/alex/Library/Application Support/DualControl",
        "/Users/alex/Library/Application Support/DualControl-Debug",
        "/Users/alex/Documents/Dual Control logs", "claude_desktop_config.json", UninstallGuide.keychainService,
        AppFlavor.releaseBundleIdentifier, AppFlavor.debugBundleIdentifier, "/Users/alex/.local/bin/dualcontrol-shim",
    ] {
        #expect(text.contains(expected), "\(expected)")
    }
    let deleting = guide.items(keepLogs: false).map(\.detail).joined()
    #expect(deleting.contains("deleted") && !deleting.contains("Documents/Dual Control logs"))
    #expect(Set(guide.items(keepLogs: true).map(\.id)).count == guide.items(keepLogs: true).count)
}

@Test func theAgentMayWriteOnlyInTheWorkArea() throws {
    let guide = try guide()
    let work = "/Users/alex/Developer/.dual-control"
    let cleanup = try #require(guide.agentCleanup(workArea: work))
    #expect(cleanup.profile == #"(version 1)(allow default)(deny file-write* (require-not (subpath "\#(work)")))"#)
    #expect(cleanup.commands.count == 2)
    for command in cleanup.commands {
        #expect(command.prefix(6) == ["/usr/bin/find", work, "-user", "claude-agent", "-type", "d"])
        // find never follows links unless told to.
        #expect(!command.contains("-L") && !command.contains("-H") && !command.contains("-follow"))
        #expect(!command.contains("-delete"))
    }
    #expect(cleanup.commands[1].contains("alex allow list,search,add_file,delete_child"))
    for bad in ["relative", "/", "/a/../b", "/a\"b", "/a\\b", "/a\nb"] {
        #expect(guide.agentCleanup(workArea: bad) == nil, "\(bad)")
    }
}

@Test func stepsLeftToTheOwnerAreSplitFromWhatWasDone() {
    let lines = [
        "removed the sudoers rule /etc/sudoers.d/dualcontrol",
        "Remaining step: delete the user claude-agent in Terminal with the command below.",
        "Remaining command: sudo dscl . -delete /Users/claude-agent",
    ]
    let split = UninstallGuide.split(scriptOutput: lines)
    #expect(split.done == [lines[0]])
    #expect(split.remaining == ["delete the user claude-agent in Terminal with the command below."])
    #expect(split.commands == [UninstallGuide.deleteAgentCommand])
    #expect(UninstallGuide.deleteAgentCommand == "sudo dscl . -delete /Users/claude-agent")
    let plain = UninstallGuide.split(scriptOutput: [lines[0]])
    #expect(plain.remaining.isEmpty && plain.commands.isEmpty)
}

/// D33: when the owner's side kept the emptied work area for the agent's home, the one command deletes the user,
/// then removes only that empty folder: rmdir, never rm, and only if the user went. D42: macOS lifts its protection
/// of the folder a moment after the delete, so rmdir is tried for up to 10 seconds, once a second, until it works.
@Test func aKeptWorkAreaGoesWithTheUserInOneCommand() {
    let command = UninstallGuide.deleteAgentAndWorkAreaCommand
    #expect(
        command
            == "sudo dscl . -delete /Users/claude-agent && for i in 1 2 3 4 5 6 7 8 9 10; do sleep 1; "
            + "rmdir ~/Developer/.dual-control && break; done"
    )
    #expect(command.hasPrefix(UninstallGuide.deleteAgentCommand + " && "))
    #expect(!command.contains("rm -") && !command.contains("\n"))
    // rmdir is the only thing that touches a file, and sudo only deletes the user.
    #expect(command.components(separatedBy: "sudo").count == 2)
    #expect(command.components(separatedBy: "rmdir").count == 2)
    let offered = [UninstallGuide.deleteAgentCommand]
    #expect(UninstallGuide.commands(offered, workAreaKept: false) == offered)
    #expect(UninstallGuide.commands(offered, workAreaKept: true) == [UninstallGuide.deleteAgentAndWorkAreaCommand])
    // Nothing is added when there was no command to begin with.
    #expect(UninstallGuide.commands([], workAreaKept: true).isEmpty)
    // The guide's own work area is the folder the command names.
    let guide = UninstallGuide(ownerUser: "alex", ownerHome: "/Users/alex")
    #expect(guide?.workArea == "/Users/alex/Developer/.dual-control")
}

/// Only the one known command is offered to copy; any other "command" line stays plain text.
@Test func noOtherCommandIsOfferedToCopy() {
    for line in [
        "Remaining command: sudo rm -rf /", "Remaining command: sudo dscl . -delete /Users/alex",
        "Remaining command: sudo dscl . -delete /Users/claude-agent; rm -rf ~",
    ] {
        let split = UninstallGuide.split(scriptOutput: [line])
        #expect(split.commands.isEmpty, "\(line)")
        #expect(split.done == [line])
    }
}

/// D42: on macOS 27 the settings were there again after Uninstall and Quit, so they go once more after the app has
/// exited: the program waits for end of input (the app holds the other end of the pipe until it exits), a second
/// more, then deletes only the app's settings domains with `defaults`.
@Test func theSettingsGoOnceMoreAfterTheAppExits() throws {
    let argv = try guide().settingsRemovalAfterExit
    #expect(argv.count == 3 && argv[0] == "/bin/sh" && argv[1] == "-c")
    #expect(
        argv[2]
            == "read -r _; /bin/sleep 1; /usr/bin/defaults delete dev.dualcontrol.app 2>/dev/null; "
            + "/usr/bin/defaults delete dev.dualcontrol.app.debug 2>/dev/null; exit 0"
    )
    // It waits first, and touches nothing but the settings domains.
    #expect(argv[2].hasPrefix("read -r _; "))
    #expect(!argv[2].contains("rm ") && !argv[2].contains("sudo") && !argv[2].contains("$"))
    for domain in try guide().preferenceDomains {
        #expect(domain.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." })
        #expect(argv[2].contains("/usr/bin/defaults delete \(domain) 2>/dev/null"))
    }
}
