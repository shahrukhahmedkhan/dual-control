import Testing

@testable import DualControlCore

private func check(
    _ id: String,
    _ passed: Bool,
    after: [String] = [],
    optional: Bool = false,
    fix: String? = "fix it"
) -> DoctorReport.Check {
    DoctorReport.Check(
        id: id,
        title: id,
        passed: passed,
        detail: "\(id) detail",
        fix: fix,
        after: after,
        optional: optional
    )
}

@Test func oneRootCauseGivesOneMessage() {
    let checks = [
        check("user", false),
        check("home", false, after: ["user"]),
        check("groups", false, after: ["user"]),
        check("sudo", false, after: ["user"]),
        check("tmux", true),
    ]
    let report = DoctorReport(checks)
    #expect(report.rootCauses.map(\.id) == ["user"])
    #expect(!report.passed)
}

@Test func failuresBehindAPassingCheckAreTheirOwnRootCauses() {
    let report = DoctorReport([check("user", true), check("home", false, after: ["user"]), check("acl", false)])
    #expect(report.rootCauses.map(\.id) == ["home", "acl"])
}

@Test func aChainReportsOnlyItsFirstFailure() {
    let report = DoctorReport([
        check("bundle", true), check("config", false, after: ["bundle"]),
        check("sandbox", false, after: ["config"]),
    ])
    #expect(report.rootCauses.map(\.id) == ["config"])
}

@Test func optionalChecksAreNotesNotFailures() {
    let report = DoctorReport([check("tmux", true), check("python", false, optional: true)])
    #expect(report.rootCauses.isEmpty)
    #expect(report.notes.map(\.id) == ["python"])
    #expect(report.passed)
}

@Test func theTextNamesEachRootCauseWithItsFix() {
    let report = DoctorReport([
        DoctorReport.Check(
            id: "user",
            title: "Agent user exists",
            passed: false,
            detail: "claude-agent does not exist",
            fix: "Open Dual Control and click Set up.",
            after: [],
            optional: false
        ),
        DoctorReport.Check(
            id: "groups",
            title: "Agent is in no privileged group",
            passed: false,
            detail: "x",
            fix: "y",
            after: ["user"],
            optional: false
        ),
        DoctorReport.Check(
            id: "gh",
            title: "GitHub CLI",
            passed: false,
            detail: "gh is not installed",
            fix: "Only for pull requests: brew install gh",
            after: [],
            optional: true
        ),
        DoctorReport.Check(
            id: "tmux",
            title: "tmux is installed",
            passed: true,
            detail: "/opt/homebrew/bin/tmux",
            fix: nil,
            after: [],
            optional: false
        ),
    ])
    let text = report.text
    #expect(
        text.contains("✗ Agent user exists: claude-agent does not exist\n  Fix: Open Dual Control and click Set up.")
    )
    #expect(!text.contains("privileged group"))
    #expect(text.contains("– GitHub CLI: gh is not installed\n  Only for pull requests: brew install gh"))
    #expect(text.contains("✓ tmux is installed"))
    #expect(text.hasSuffix("1 problem found.\n"))
    #expect(DoctorReport([check("a", true)]).text.hasSuffix("No problems found.\n"))
}

@Test func untrustedDetailsAreEscaped() {
    let report = DoctorReport([
        DoctorReport.Check(
            id: "x",
            title: "T",
            passed: false,
            detail: "a\u{1B}[2Jb\nc",
            fix: "f",
            after: [],
            optional: false
        )
    ])
    #expect(!report.text.contains("\u{1B}"))
}

@Test func everySetupItemHasAFix() {
    for id in ["user", "home", "groups", "sudo", "acl", "acl-deny", "folders", "tmux", "sandbox"] {
        #expect(DoctorReport.fix(for: id) != nil, "no fix for \(id)")
    }
    #expect(DoctorReport.after(id: "groups") == ["user"])
    #expect(DoctorReport.after(id: "sandbox").contains("acl"))
    #expect(DoctorReport.after(id: "tmux").isEmpty)
}
