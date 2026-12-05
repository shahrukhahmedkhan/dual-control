import AppKit
import DualControlCore
import DualControlIPC
import DualControlNetwork
import DualControlSandbox
import DualControlStore
import Foundation
import Observation

/// D16: the setup screen's state. Three steps in order, Set up → Connect Claude Desktop → Choose folder, each green
/// when done and with its fix when not, then the macOS permissions (D20); "Check setup" re-runs the doctor checks
/// behind them. Owner UI only: nothing here is reachable from an MCP tool.
@MainActor
@Observable
final class SetupModel {
    /// Where one step stands.
    enum StepState: Equatable {
        /// Done.
        case done
        /// Not done; what is wrong and how to fix it, if known.
        case todo([String])
        /// Waits for an earlier step.
        case waiting
    }

    /// The setup items the Set up step makes right.
    static let setUpItems = ["user", "home", "groups", "sudo", "acl", "acl-deny", "folders"]
    /// The items the admin prompt makes right; if they pass, Set up needs no password.
    static let rootItems = ["user", "home", "groups", "sudo"]
    /// Where the background sharing records its progress. One file for every build: it describes the Mac.
    nonisolated static let progressFile = DeveloperSharingRunner.progressFile(
        supportFolder: RunDirectory.supportFolder(.release)
    )

    /// The owner's setup, or `nil` if the account name or home cannot be passed to the setup script safely.
    let guide = DeveloperCeiling.setupGuide()
    /// The app bundle and whether its shim may be connected (D15a).
    private(set) var bundleCheck = AppBundleCheck.runningApp()
    /// The last doctor report.
    private(set) var report: DoctorReport?
    private(set) var isChecking = false
    private(set) var isSettingUp = false
    /// What the setup script and the sharing said, line by line.
    private(set) var setUpOutput: [String] = []
    /// Why Set up failed, with the fix.
    private(set) var setUpError: String?
    /// The change Connect would write, shown before writing.
    private(set) var connectPlan: ClaudeDesktopConfigFile.Plan?
    private(set) var connectError: String?
    private(set) var connectNote: String?
    /// True after a connect that changed what Claude Desktop starts.
    private(set) var restartNeeded = false
    /// The share of the Developer folder done while the background pass runs; `nil` when it is not running.
    private(set) var sharingFraction: Double?
    private(set) var sharingError: String?
    /// Whether macOS lets the app reach the local network (D20), from the last check.
    private(set) var localNetwork: LocalNetworkAccess?
    /// True once the owner was asked for Local Network; remembered, so it is asked once.
    private(set) var localNetworkAsked = UserDefaults.standard.bool(forKey: SetupModel.localNetworkAskedKey)
    private(set) var isAskingLocalNetwork = false
    nonisolated static let localNetworkAskedKey = "localNetworkAsked"

    @ObservationIgnored private var sharingTask: Task<Void, Never>?
    @ObservationIgnored private let cancelSharing = CancelFlag()
    /// The session folder, from the app.
    @ObservationIgnored var currentScope: () -> SessionScope? = { nil }
    /// Called after Set up changed something, so the app can run the self-test again.
    @ObservationIgnored var setUpChanged: () -> Void = {}
    /// Called once Uninstall is confirmed, so the app ends the session, the terminal and the agent's processes.
    @ObservationIgnored var prepareUninstall: () -> Void = {}

    // MARK: Uninstall (D19)

    /// The owner's Uninstall, or `nil` if the account cannot be passed to the root script safely.
    let uninstaller = Uninstaller.forCurrentUser()
    /// True while the list of everything Uninstall removes is shown, waiting for the one confirmation.
    private(set) var isConfirmingUninstall = false
    /// Whether the audit logs and session reports are kept (moved to Documents). On by default.
    var keepLogs = true
    /// What is on this Mac now, under the list.
    private(set) var uninstallSurvey: [String] = []
    private(set) var isUninstalling = false
    /// What Uninstall did, line by line, and what it could not do.
    private(set) var uninstallOutput: [String] = []
    private(set) var uninstallProblems: [String] = []
    /// What only the owner can finish, such as deleting the agent in Terminal where macOS refused (D28).
    private(set) var uninstallRemaining: [String] = []
    /// The commands for those steps, shown with a Copy button: only `UninstallGuide.deleteAgentCommand`, or
    /// `deleteAgentAndWorkAreaCommand` once the work area was kept for the agent (D33).
    private(set) var uninstallCommands: [String] = []
    /// True once Uninstall ran to the end; the app should quit then.
    private(set) var uninstallFinished = false
    /// What the ACL step is doing, while it runs.
    private(set) var uninstallProgress: String?
    /// True from the confirmation on, even if it stopped: nothing may share, make the agent's folders or write
    /// settings again in this run of the app (D29).
    private(set) var uninstallStarted = false
    /// True once the settings are set to go again after the app exits (D42), so that is started only once.
    @ObservationIgnored private var settingsGoAfterExit = false

    // MARK: - Steps

    /// Set up: the agent user, sudoers, folders and ACLs.
    var setUpState: StepState {
        guard let report else { return .todo([]) }
        let causes = report.rootCauses.filter { Self.setUpItems.contains($0.id) }
        let all = report.checks.filter { Self.setUpItems.contains($0.id) }
        if !all.isEmpty, all.allSatisfy(\.passed) { return .done }
        return .todo(causes.map(Self.describe))
    }

    /// Connect Claude Desktop: its config runs this app's shim.
    var connectState: StepState {
        guard bundleCheck.allowsConnect else { return .todo(bundleCheck.problems) }
        guard let config = report?.checks.first(where: { $0.id == "config" }) else { return .todo([]) }
        return config.passed ? .done : .todo([Self.describe(config)])
    }

    /// Choose folder: a session folder whose self-test passed.
    func folderState(scope: SessionScope?, sandboxProblem: String?) -> StepState {
        guard setUpState == .done else { return .waiting }
        guard scope != nil else { return .todo(["No session folder chosen yet."]) }
        if let sandboxProblem {
            return .todo(["Sandbox self-test: \(sandboxProblem)", DoctorReport.fix(for: "sandbox") ?? ""])
        }
        return .done
    }

    /// Permissions: Local Network asked for once, and not denied.
    var permissionsState: StepState {
        switch localNetwork {
        case nil: return .todo([])
        case .denied:
            return .todo([
                "macOS blocks Dual Control from the local network. Only LAN devices need it: in "
                    + "\(LocalNetworkAccess.settingsPath), turn on Dual Control."
            ])
        case .notBlocked: return localNetworkAsked ? .done : .todo([])
        case .unknown(let why): return localNetworkAsked ? .todo(["Local Network not checked: \(why)."]) : .todo([])
        }
    }

    private static func describe(_ check: DoctorReport.Check) -> String {
        DisplayText.escaped(check.detail) + (check.fix.map { ". " + $0 } ?? "")
    }

    // MARK: - Check setup

    /// Runs the doctor checks off the main thread, then resumes sharing if it is unfinished.
    func check() {
        guard !isChecking else { return }
        isChecking = true
        Task {
            let bundle = await Task.detached { AppBundleCheck.runningApp() }.value
            let home = DeveloperCeiling.ownerHome() ?? ""
            let network = await LocalNetworkPermission.check(ask: false)
            let result = await Task.detached {
                DoctorChecks.run(
                    bundle: bundle.bundle,
                    home: home,
                    scope: nil,
                    progressFile: Self.progressFile,
                    localNetwork: network
                )
            }.value
            bundleCheck = bundle
            localNetwork = network
            report = result
            isChecking = false
            if result.checks.contains(where: { $0.id == "acl" && $0.passed }) { startSharing() }
        }
    }

    // MARK: - Permissions (D20)

    /// Makes macOS show its Local Network prompt (one byte to the discard port of a host on this network), then
    /// checks again. The owner's answer may come after the check; Check setup reads it then.
    func askLocalNetwork() {
        guard !isAskingLocalNetwork else { return }
        isAskingLocalNetwork = true
        Task {
            localNetwork = await LocalNetworkPermission.check(ask: true)
            localNetworkAsked = true
            if !uninstallStarted { UserDefaults.standard.set(true, forKey: Self.localNetworkAskedKey) }
            isAskingLocalNetwork = false
            check()
        }
    }

    // MARK: - Set up

    /// Runs the bundled root script through macOS's admin prompt, unless the user and sudoers are already right;
    /// then, as the owner, the work folders and the first ACL steps, and the rest in the background.
    func setUp() {
        guard !isSettingUp, !uninstallStarted, let guide else { return }
        guard bundleCheck.allowsConnect else {
            setUpError = bundleCheck.problems.joined(separator: " ")
            return
        }
        isSettingUp = true
        setUpError = nil
        setUpOutput = []
        let needsRoot = !Self.rootItems.allSatisfy { id in
            report?.checks.first { $0.id == id }?.passed == true
        }
        if needsRoot {
            switch runSetupScript(guide) {
            case .success(let lines): setUpOutput = lines
            case .failure(let failure):
                setUpError = failure.text
                isSettingUp = false
                check()
                return
            }
        }
        let runner = DeveloperSharingRunner(guide: guide, progressFile: Self.progressFile)
        let root = currentScope()?.root
        Task {
            let problem = await Task.detached { runner.shareFirst(sessionFolder: root) }.value
            if let problem {
                setUpError = problem
            } else {
                setUpOutput.append("shared the Dual Control folder (deny), the Developer folder and the work area")
            }
            isSettingUp = false
            setUpChanged()
            check()
        }
    }

    /// The admin prompt. Blocks while macOS shows its password dialog; the app never sees the password.
    private func runSetupScript(_ guide: SetupGuide) -> Result<[String], ScriptFailureText> {
        let resources = bundleCheck.bundle + "/Contents/Resources/"
        guard let found = Bundle.main.path(forResource: "setup-agent", ofType: "sh"),
            let script = RealPath.resolve(found), script.hasPrefix(resources),
            let command = guide.adminCommand(script: script),
            let apple = NSAppleScript(source: SetupGuide.appleScript(command: command))
        else { return .failure(ScriptFailureText("The setup script is missing from the app. Reinstall Dual Control.")) }
        var error: NSDictionary?
        let result = apple.executeAndReturnError(&error)
        if let error {
            if error[NSAppleScript.errorNumber] as? Int == -128 {
                return .failure(ScriptFailureText("Set up was cancelled. Nothing was changed."))
            }
            let message = error[NSAppleScript.errorMessage] as? String ?? "unknown error"
            return .failure(ScriptFailureText(DisplayText.lines(message).joined(separator: "\n")))
        }
        return .success(DisplayText.lines(result.stringValue ?? ""))
    }

    // MARK: - Connect Claude Desktop

    /// Works out the change to Claude Desktop's config and shows it; nothing is written yet.
    func prepareConnect() {
        connectError = nil
        connectNote = nil
        connectPlan = nil
        guard bundleCheck.allowsConnect, let home = DeveloperCeiling.ownerHome() else {
            connectError = bundleCheck.problems.joined(separator: " ")
            return
        }
        switch ClaudeDesktopConfigFile(home: home).plan(shim: bundleCheck.shim) {
        case .success(let plan) where !plan.edit.changes:
            connectNote = "Claude Desktop already runs this shim."
            check()
        case .success(let plan): connectPlan = plan
        case .failure(let problem): connectError = problem.message
        }
    }

    /// Writes the change shown (backup first, then one atomic replace).
    func confirmConnect() {
        guard let plan = connectPlan, let home = DeveloperCeiling.ownerHome() else { return }
        connectPlan = nil
        switch ClaudeDesktopConfigFile(home: home).apply(plan, now: Date()) {
        case .success(let applied):
            restartNeeded = restartNeeded || applied.needsRestart
            connectNote =
                applied.backup.map { "Connected. The old config is kept as \(DisplayText.escaped($0))." }
                ?? "Connected."
        case .failure(let problem):
            connectError = problem.message
        }
        check()
    }

    /// Drops the change shown without writing it.
    func cancelConnect() {
        connectPlan = nil
    }

    // MARK: - Sharing in the background

    /// Shares the rest of the Developer folder off the main thread, unless it is running or there is no agent.
    func startSharing() {
        guard sharingTask == nil, !uninstallStarted, let guide, getpwnam(AgentEnvironment.user) != nil else { return }
        let runner = DeveloperSharingRunner(guide: guide, progressFile: Self.progressFile)
        let cancel = cancelSharing
        sharingError = nil
        sharingTask = Task {
            let problem = await Task.detached {
                runner.shareRest(isCancelled: { cancel.isSet }) { fraction in
                    Task { @MainActor [weak self] in
                        guard let self, sharingTask != nil else { return }
                        sharingFraction = fraction < 1 ? fraction : nil
                    }
                }
            }.value
            sharingError = problem
            sharingFraction = nil
            sharingTask = nil
        }
    }

    /// Stops the background pass after the folder in progress; it goes on at the next launch.
    func stopSharing() {
        cancelSharing.set()
    }

    // MARK: - Uninstall (D19)

    /// Shows everything Uninstall removes and what is there now; nothing changes yet.
    func showUninstall() {
        guard let uninstaller, !isUninstalling else { return }
        uninstallOutput = []
        uninstallProblems = []
        uninstallRemaining = []
        uninstallCommands = []
        isConfirmingUninstall = true
        Task { uninstallSurvey = await Task.detached { uninstaller.survey() }.value }
    }

    /// Drops the list without changing anything.
    func cancelUninstall() {
        isConfirmingUninstall = false
    }

    /// Back to the setup steps after an Uninstall that stopped.
    func closeUninstall() {
        guard !isUninstalling else { return }
        uninstallOutput = []
        uninstallProblems = []
        uninstallRemaining = []
        uninstallCommands = []
        check()
    }

    /// The one confirmation: ends everything, then the steps in `UninstallGuide`'s order, with one admin prompt
    /// for the sudoers rule and the user. A cancelled prompt stops there; Uninstall can be run again to finish.
    func confirmUninstall() {
        guard let uninstaller, isConfirmingUninstall, !isUninstalling, !isSettingUp else { return }
        isConfirmingUninstall = false
        isUninstalling = true
        uninstallStarted = true
        // Before anything ends: no sharing pass, agent process or toolchain step may make anything in the work area
        // from here on, even one already on its way (D32).
        UninstallGate.close(uninstaller.guide.workArea)
        let keepLogs = keepLogs
        stopSharing()
        prepareUninstall()
        Task {
            await sharingTask?.value
            var outcome = await Task.detached { uninstaller.agentFiles() }.value
            report(outcome)
            switch runUninstallScript(uninstaller.guide) {
            case .success(let lines):
                let (done, remaining, commands) = UninstallGuide.split(scriptOutput: lines)
                uninstallOutput += done
                uninstallRemaining += remaining
                uninstallCommands += commands
            case .failure(let failure) where failure.status == 4:
                // A claude-agent Set up did not make: left alone, and the rest goes on.
                uninstallProblems.append(failure.text)
            case .failure(let failure):
                uninstallProblems.append(failure.text)
                saveUninstallReport(uninstaller)
                isUninstalling = false
                return
            }
            // After the root step (D29): what the agent owned is yours by now, and nothing can make a new item.
            uninstallProgress = "Removing claude-agent's ACL entries in \(uninstaller.guide.developer)…"
            outcome = await Task.detached {
                uninstaller.acls(onProgress: { count in
                    Task { @MainActor [weak self] in
                        guard let self, isUninstalling else { return }
                        uninstallProgress = "Removing claude-agent's ACL entries: \(count) items checked…"
                    }
                })
            }.value
            uninstallProgress = nil
            report(outcome)
            outcome = await Task.detached {
                uninstaller.finish(keepLogs: keepLogs, now: Date()) {
                    let had = ModelKeyStore.load() != nil
                    ModelKeyStore.delete()
                    return had
                }
            }.value
            report(outcome)
            // macOS kept the emptied work area for the agent's home (D33): the one command removes it after the user.
            uninstallCommands = UninstallGuide.commands(uninstallCommands, workAreaKept: outcome.workAreaKept)
            saveUninstallReport(uninstaller)
            forgetSettings()
            // On macOS 27 they were there again after Quit (D42): once more after the exit, however it comes.
            if !settingsGoAfterExit { settingsGoAfterExit = uninstaller.removeSettingsAfterExit() }
            isUninstalling = false
            uninstallFinished = true
        }
    }

    /// When Uninstall stopped or left something, what the window shows goes to the logs folder in Documents too,
    /// so it can be read after the app is gone (D30).
    private func saveUninstallReport(_ uninstaller: Uninstaller) {
        guard !uninstallProblems.isEmpty || !uninstallRemaining.isEmpty else { return }
        let lines =
            uninstallOutput.map { "done: " + $0 } + uninstallProblems.map { "problem: " + $0 }
            + uninstallRemaining.map { "remaining: " + $0 } + uninstallCommands.map { "command: " + $0 }
        if let file = uninstaller.saveReport(lines, now: Date()) {
            uninstallOutput.append("saved these lines to \(DisplayText.escaped(file))")
        }
    }

    /// Removes the app's settings from this process's defaults and from disk. After Uninstall, and again as the
    /// very last thing before the app exits: AppKit and Sparkle may write them in between (D29).
    func forgetSettings() {
        guard let uninstaller else { return }
        for domain in uninstaller.guide.preferenceDomains {
            UserDefaults.standard.removePersistentDomain(forName: domain)
            CFPreferencesAppSynchronize(domain as CFString)
        }
        _ = uninstaller.removeSettings()
    }

    private func report(_ outcome: Uninstaller.Outcome) {
        uninstallOutput += outcome.done.map(DisplayText.escaped)
        uninstallProblems += outcome.problems.map(DisplayText.escaped)
    }

    /// The admin prompt for the bundled uninstall script. Blocks while macOS shows its password dialog.
    private func runUninstallScript(_ guide: UninstallGuide) -> Result<[String], ScriptFailureText> {
        let resources = bundleCheck.bundle + "/Contents/Resources/"
        guard let found = Bundle.main.path(forResource: "uninstall-agent", ofType: "sh"),
            let script = RealPath.resolve(found), script.hasPrefix(resources),
            let command = guide.adminCommand(script: script),
            let apple = NSAppleScript(
                source: SetupGuide.appleScript(command: command, prompt: UninstallGuide.adminPrompt)
            )
        else {
            return .failure(
                ScriptFailureText("The uninstall script is missing from the app. Run tools/uninstall.sh instead.")
            )
        }
        var error: NSDictionary?
        let result = apple.executeAndReturnError(&error)
        if let error {
            let number = error[NSAppleScript.errorNumber] as? Int
            if number == -128 {
                return .failure(
                    ScriptFailureText(
                        "The password prompt was cancelled. The agent user and the sudoers rule are still there; "
                            + "click Uninstall again to finish."
                    )
                )
            }
            let message = error[NSAppleScript.errorMessage] as? String ?? "unknown error"
            return .failure(ScriptFailureText(DisplayText.lines(message).joined(separator: "\n"), status: number))
        }
        return .success(DisplayText.lines(result.stringValue ?? ""))
    }

    /// Shares the session folder before its self-test, unless the background pass already did. Blocking.
    nonisolated static func shareSession(_ root: String) -> String? {
        guard let guide = DeveloperCeiling.setupGuide(), getpwnam(AgentEnvironment.user) != nil else { return nil }
        return DeveloperSharingRunner(guide: guide, progressFile: progressFile).shareSession(root)
    }
}

/// A failure message from the setup script.
struct ScriptFailureText: Error {
    let text: String
    /// The script's exit status, if it ran and failed.
    let status: Int?
    init(_ text: String, status: Int? = nil) {
        self.text = text
        self.status = status
    }
}

/// A flag set on the main thread and read by a background task.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
