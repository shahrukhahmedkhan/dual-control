#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import DualControlIPC
    import DualControlSandbox
    import Foundation

    /// What the shim does when it starts.
    enum ShimMode: Equatable {
        /// MCP over stdio, for Claude Desktop. Any arguments but the one below keep this.
        case mcp
        /// `dualcontrol-shim doctor`: read-only checks, printed for the owner.
        case doctor
        /// `dualcontrol-shim uninstall <step>` (D19), run by `tools/uninstall.sh` in the owner's terminal.
        case uninstall(UninstallStep)

        /// One step of Uninstall, as `UninstallGuide` orders them; the root step is the script's.
        enum UninstallStep: Equatable {
            /// Print everything Uninstall removes and what is there now. Changes nothing.
            case plan(keepLogs: Bool)
            /// Step 1.
            case agentFiles
            /// Step 2.
            case acls
            /// Step 4.
            case finish(keepLogs: Bool)
        }

        /// The mode for the process arguments (`argv[0]` first).
        init(arguments: [String]) {
            let rest = Array(arguments.dropFirst())
            switch rest {
            case ["doctor"]: self = .doctor
            case ["uninstall", "plan"], ["uninstall", "plan", "--keep-logs"]: self = .uninstall(.plan(keepLogs: true))
            case ["uninstall", "plan", "--delete-logs"]: self = .uninstall(.plan(keepLogs: false))
            case ["uninstall", "agent-files"]: self = .uninstall(.agentFiles)
            case ["uninstall", "acls"]: self = .uninstall(.acls)
            case ["uninstall", "finish", "--keep-logs"]: self = .uninstall(.finish(keepLogs: true))
            case ["uninstall", "finish", "--delete-logs"]: self = .uninstall(.finish(keepLogs: false))
            default: self = .mcp
            }
        }
    }

    /// D19: `dualcontrol-shim uninstall <step>`, the owner's side of Uninstall for `tools/uninstall.sh`, the same
    /// code as the app's Uninstall… button. Exit status 1 if a step left a problem.
    enum UninstallCommand {
        static func run(_ step: ShimMode.UninstallStep) -> Int32 {
            guard getuid() != 0 else {
                log("uninstall: run this as yourself, not as root")
                return 2
            }
            guard let uninstaller = Uninstaller.forCurrentUser() else {
                log("uninstall: your account name or home folder cannot be passed to the uninstall script safely")
                return 1
            }
            let outcome: Uninstaller.Outcome
            switch step {
            case .plan(let keepLogs):
                var lines = ["Dual Control Uninstall removes:", ""]
                for item in uninstaller.guide.items(keepLogs: keepLogs) {
                    lines.append("- " + item.title)
                    lines += item.detail.split(separator: "\n").map { "    " + $0 }
                }
                lines += ["", uninstaller.guide.notRemoved, "", "On this Mac now:"]
                lines += uninstaller.survey().map { "- " + $0 }
                print(lines.map(DisplayText.escaped).joined(separator: "\n"))
                return 0
            case .agentFiles: outcome = uninstaller.agentFiles()
            case .acls:
                outcome = uninstaller.acls(onProgress: { count in log("uninstall: \(count) items checked") })
            case .finish(let keepLogs): outcome = uninstaller.finish(keepLogs: keepLogs, now: Date())
            }
            for line in outcome.done { print("✓ " + DisplayText.escaped(line)) }
            for line in outcome.problems { print("✗ " + DisplayText.escaped(line)) }
            // In place of the root part's command (D33): the user, then the folder macOS kept for its home.
            if outcome.workAreaKept {
                print(UninstallGuide.remainingCommandPrefix + UninstallGuide.deleteAgentAndWorkAreaCommand)
            }
            return outcome.problems.isEmpty ? 0 : 1
        }
    }

    /// D16: `dualcontrol-shim doctor`. The same read-only checks as the setup window, for the app this shim sits
    /// in. Prints one message per root cause with its fix; the exit status is 1 if there is any.
    enum DoctorCommand {
        static func run() -> Int32 {
            guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else {
                log("doctor: the current user has no home folder")
                return 1
            }
            let executable = (try? ownExecutable()).flatMap(RealPath.resolve)
            let report = DoctorChecks.run(
                bundle: executable.flatMap(AppBundle.enclosing(executable:)),
                home: String(cString: directory),
                scope: nil,
                progressFile: DeveloperSharingRunner.progressFile(supportFolder: RunDirectory.supportFolder(.release))
            )
            FileHandle.standardOutput.write(Data(report.text.utf8))
            return report.passed ? 0 : 1
        }
    }
#endif
