/// D16: what `dualcontrol-shim doctor` and the setup window report. Read-only checks come in (from
/// `DoctorChecks` in DualControlSandbox); one message per root cause goes out, each with its fix. A failure that only
/// follows from another (no agent user, so no ACL for it either) is not reported on its own.
public struct DoctorReport: Sendable, Equatable {
    /// One check.
    public struct Check: Sendable, Equatable, Identifiable {
        /// Stable identifier.
        public let id: String
        /// What is checked.
        public let title: String
        /// Whether it is right.
        public let passed: Bool
        /// What was found.
        public let detail: String
        /// What to do if it failed.
        public let fix: String?
        /// The checks this one needs to pass first; if one of those failed, this one is not a root cause.
        public let after: [String]
        /// Only some features need it: a failure is a note, not a problem.
        public let optional: Bool

        /// A check.
        public init(
            id: String,
            title: String,
            passed: Bool,
            detail: String,
            fix: String?,
            after: [String],
            optional: Bool
        ) {
            self.id = id
            self.title = title
            self.passed = passed
            self.detail = detail
            self.fix = fix
            self.after = after
            self.optional = optional
        }
    }

    /// Every check, in order.
    public let checks: [Check]

    /// A report on `checks`.
    public init(_ checks: [Check]) { self.checks = checks }

    /// The failures to report: not optional, and every check they need passed.
    public var rootCauses: [Check] {
        let passed = Set(checks.filter(\.passed).map(\.id))
        let known = Set(checks.map(\.id))
        return checks.filter { check in
            !check.passed && !check.optional && check.after.allSatisfy { passed.contains($0) || !known.contains($0) }
        }
    }

    /// Optional checks that failed.
    public var notes: [Check] { checks.filter { !$0.passed && $0.optional } }

    /// True if there is no root cause.
    public var passed: Bool { rootCauses.isEmpty }

    /// The report as text for a terminal: passed checks, root causes with their fixes, then notes.
    public var text: String {
        let causes = Set(rootCauses.map(\.id))
        var lines: [String] = []
        for check in checks {
            let detail = DisplayText.escaped(check.detail)
            if check.passed {
                lines.append("✓ \(check.title)")
            } else if causes.contains(check.id) {
                lines.append("✗ \(check.title): \(detail)")
                if let fix = check.fix { lines.append("  Fix: \(fix)") }
            } else if check.optional {
                lines.append("– \(check.title): \(detail)")
                if let fix = check.fix { lines.append("  \(fix)") }
            }
        }
        let count = causes.count
        lines.append("")
        lines.append(count == 0 ? "No problems found." : "\(count) problem\(count == 1 ? "" : "s") found.")
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - The setup items

    /// What to do when the setup item `id` (from `SetupCheck`) fails.
    public static func fix(for id: String) -> String? {
        let setUp = "Open Dual Control and click Set up."
        let settings = "System Settings > Users & Groups"
        return switch id {
        case "user", "folders", "acl", "acl-deny": setUp
        case "home":
            "claude-agent has another home. Delete it in \(settings), then click Set up in Dual Control."
        case "groups":
            "Take claude-agent out of those groups (\(settings)), or delete it and click Set up in Dual Control."
        case "sudo":
            "Click Set up in Dual Control. If that does not help, remove any other sudoers rule that names "
                + "claude-agent."
        case "tmux": "Reinstall Dual Control: its own tmux (Contents/Helpers/tmux) is missing or could be changed."
        case "sandbox": "Choose the session folder again. If it still fails, click Set up."
        default: nil
        }
    }

    /// The setup items the item `id` needs to pass first.
    public static func after(id: String) -> [String] {
        switch id {
        case "home", "groups", "sudo", "acl", "acl-deny": ["user"]
        case "sandbox": ["user", "home", "groups", "sudo", "acl", "acl-deny", "folders"]
        default: []
        }
    }
}
