import AppKit
import DualControlCore
import DualControlSandbox
import SwiftUI

/// D16: the setup screen. Three steps in order, each green when done and naming its fix when not: Set up (one macOS
/// admin prompt), Connect Claude Desktop, Choose folder; then the macOS permissions, each with its reason before
/// macOS asks (D20). "Check setup" re-runs the checks; it is not a step.
struct SetupSheet: View {
    let model: AppModel
    let chooseFolder: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var setup: SetupModel { model.setup }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Set up Dual Control").font(.title2.bold())
            ScrollView {
                if showsUninstall {
                    uninstallBody.frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    steps
                }
            }
            .frame(maxHeight: 560)
            Divider()
            HStack {
                Button(setup.isChecking ? "Checking…" : "Check setup", action: model.checkSetup)
                    .disabled(setup.isChecking || showsUninstall)
                Spacer()
                if !showsUninstall, setup.uninstaller != nil {
                    Button("Uninstall…", action: setup.showUninstall)
                        .buttonStyle(.link)
                        .controlSize(.small)
                        .foregroundStyle(.secondary)
                        .disabled(setup.isSettingUp)
                }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                    .disabled(setup.isUninstalling)
            }
        }
        .padding(20)
        .frame(width: 760)
        .onAppear { if setup.report == nil { setup.check() } }
    }

    private var showsUninstall: Bool {
        setup.isConfirmingUninstall || setup.isUninstalling || setup.uninstallFinished
            || !setup.uninstallProblems.isEmpty
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 18) {
            StepView(number: 1, title: "Set up", state: setup.setUpState) { setUpBody }
            StepView(number: 2, title: "Connect Claude Desktop", state: setup.connectState) { connectBody }
            StepView(
                number: 3,
                title: "Choose folder",
                state: setup.folderState(
                    scope: model.supervisor.scope,
                    sandboxProblem: model.supervisor.sandboxProblem
                )
            ) { folderBody }
            StepView(number: 4, title: "Permissions", state: setup.permissionsState) { permissionsBody }
            otherChecks
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Uninstall (D19)

    @ViewBuilder private var uninstallBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Uninstall Dual Control").font(.headline)
            if setup.isConfirmingUninstall, let guide = setup.uninstaller?.guide {
                Text("This removes everything Set up and the app made. macOS asks for your password once.")
                    .foregroundStyle(.secondary)
                Toggle(
                    "Keep the audit logs and session reports (moved to \(UninstallGuide.logsFolderName) in Documents)",
                    isOn: Binding(get: { setup.keepLogs }, set: { setup.keepLogs = $0 })
                )
                ForEach(guide.items(keepLogs: setup.keepLogs)) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).bold()
                        Text(item.detail)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                Text(guide.notRemoved).foregroundStyle(.secondary).font(.callout)
                if !setup.uninstallSurvey.isEmpty {
                    Text("On this Mac now").bold()
                    ForEach(setup.uninstallSurvey, id: \.self) { line in
                        Text(DisplayText.escaped(line)).font(.callout).foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Button("Uninstall", role: .destructive, action: setup.confirmUninstall)
                    Button("Cancel", action: setup.cancelUninstall).keyboardShortcut(.cancelAction)
                }
            }
            if setup.isUninstalling {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(setup.uninstallProgress ?? "Uninstalling…")
                }
            }
            ForEach(setup.uninstallOutput, id: \.self) { line in
                Label(line, systemImage: "checkmark").foregroundStyle(.secondary).font(.callout)
            }
            ForEach(setup.uninstallProblems, id: \.self) { Problem($0) }
            ForEach(setup.uninstallRemaining, id: \.self) { line in
                Label(line, systemImage: "person.crop.circle.badge.minus").foregroundStyle(.orange)
            }
            ForEach(setup.uninstallCommands, id: \.self) { command in
                HStack {
                    Text(command)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                }
            }
            if setup.uninstallFinished {
                Label(
                    (setup.uninstallRemaining.isEmpty ? "Done." : "Done, except the step above.")
                        + " Quit Claude Desktop with ⌘Q and open it again, then move DualControl.app to the Trash.",
                    systemImage: "arrow.clockwise"
                )
                .foregroundStyle(.orange)
                Button("Quit Dual Control") {
                    // NSApp.terminate did nothing from inside this sheet (D28): the sheet closes first, and if the
                    // app still runs a moment later it ends outright. Uninstall already ended everything.
                    // The settings go once more just before the end, whichever way it comes (D29).
                    dismiss()
                    DispatchQueue.main.async { NSApp.terminate(nil) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        setup.forgetSettings()
                        exit(0)
                    }
                }
            } else if !setup.isUninstalling, !setup.isConfirmingUninstall {
                HStack {
                    Button("Uninstall again…", action: setup.showUninstall)
                    Button("Back to setup", action: setup.closeUninstall)
                }
            }
        }
    }

    // MARK: - Step 1

    @ViewBuilder private var setUpBody: some View {
        if setup.setUpState != .done {
            if let guide = setup.guide {
                Text("macOS asks for your password once. These are all the changes:").foregroundStyle(.secondary)
                ForEach(guide.changes) { change in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(change.title).bold()
                        Text(change.detail)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                HStack {
                    Button(setup.isSettingUp ? "Setting up…" : "Set up…", action: setup.setUp)
                        .disabled(setup.isSettingUp || setup.isChecking || setup.report == nil)
                    if setup.isSettingUp { ProgressView().controlSize(.small) }
                }
            } else {
                Problem("Your account name or home folder cannot be passed to the setup script safely.")
            }
        }
        if let error = setup.setUpError { Problem(error) }
        ForEach(setup.setUpOutput, id: \.self) { line in
            Label(line, systemImage: "checkmark").foregroundStyle(.secondary).font(.callout)
        }
        if let fraction = setup.sharingFraction {
            ProgressView(value: fraction) {
                Text("Sharing the rest of your Developer folder in the background: \(Int(fraction * 100))%")
                    .font(.callout)
            }
        }
        if let error = setup.sharingError { Problem(error) }
    }

    // MARK: - Step 2

    @ViewBuilder private var connectBody: some View {
        if let plan = setup.connectPlan {
            Text(
                "Only the dual-control entry changes. Everything else in the file stays as it is, and a backup is kept."
            )
            .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(plan.edit.diff.enumerated()), id: \.offset) { _, line in
                    Text(DisplayText.escaped(line))
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(line.hasPrefix("+") ? .green : .red)
                        .textSelection(.enabled)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Button("Write the change", action: setup.confirmConnect)
                Button("Cancel", action: setup.cancelConnect)
            }
        } else if setup.connectState != .done, setup.bundleCheck.allowsConnect {
            Button("Connect Claude Desktop…", action: setup.prepareConnect)
                .disabled(setup.isChecking)
        }
        if let error = setup.connectError { Problem(error) }
        if let note = setup.connectNote { Text(note).foregroundStyle(.secondary).textSelection(.enabled) }
        if setup.restartNeeded {
            Label(
                "Restart Claude Desktop (quit it with ⌘Q, then open it again) so it starts this app's shim.",
                systemImage: "arrow.clockwise"
            )
            .foregroundStyle(.orange)
        }
    }

    // MARK: - Step 3

    @ViewBuilder private var folderBody: some View {
        if let root = model.supervisor.scope?.root {
            Text(DisplayText.escaped(root))
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
        }
        if let error = model.scopeError { Problem(error) }
        Button(model.supervisor.scope == nil ? "Choose folder…" : "Choose another folder…", action: chooseFolder)
            .disabled(model.ceiling == nil || setup.setUpState != .done)
    }

    // MARK: - Step 4

    @ViewBuilder private var permissionsBody: some View {
        switch setup.localNetwork {
        case .notNeeded?: Text("macOS 14 asks for no permissions.").foregroundStyle(.secondary)
        case nil: EmptyView()
        default:
            Text("Local Network").bold()
            Text(LocalNetworkAccess.reason).foregroundStyle(.secondary)
            if setup.localNetwork == .denied {
                Button("Open Local Network settings…") {
                    if let url = URL(
                        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"
                    ) {
                        NSWorkspace.shared.open(url)
                    }
                }
            } else if !setup.localNetworkAsked {
                HStack {
                    Button("Allow Local Network…", action: setup.askLocalNetwork)
                        .disabled(setup.isAskingLocalNetwork)
                    if setup.isAskingLocalNetwork { ProgressView().controlSize(.small) }
                }
            }
        }
    }

    // MARK: - Other checks

    /// Doctor findings outside the three steps: platform, signature, registered copies, tmux, and the optional
    /// tools.
    @ViewBuilder private var otherChecks: some View {
        let shown = Set(SetupModel.setUpItems + ["bundle", "config", "sandbox", "sharing", "local-network"])
        if let report = setup.report {
            let causes = report.rootCauses.filter { !shown.contains($0.id) }
            let notes = report.notes.filter { !shown.contains($0.id) }
            if !causes.isEmpty || !notes.isEmpty {
                Divider()
                Text("Other checks").font(.headline)
                ForEach(causes) { check in
                    Problem("\(check.title): \(DisplayText.escaped(check.detail)). \(check.fix ?? "")")
                }
                ForEach(notes) { check in
                    Label(
                        "\(check.title): \(DisplayText.escaped(check.detail)). \(check.fix ?? "")",
                        systemImage: "info.circle"
                    )
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                }
            }
        }
    }

    // MARK: - Parts

    private struct StepView<Content: View>: View {
        let number: Int
        let title: String
        let state: SetupModel.StepState
        @ViewBuilder let content: () -> Content

        var body: some View {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundStyle(state == .done ? .green : state == .waiting ? .secondary : .accentColor)
                VStack(alignment: .leading, spacing: 8) {
                    Text(title).font(.headline)
                    if case .todo(let problems) = state {
                        ForEach(problems.filter { !$0.isEmpty }, id: \.self) { Problem($0) }
                    }
                    if state == .waiting { Text("Do the step above first.").foregroundStyle(.secondary) }
                    content()
                }
            }
        }

        private var icon: String { state == .done ? "checkmark.circle.fill" : "\(number).circle" }
    }

    private struct Problem: View {
        let text: String
        init(_ text: String) { self.text = text }

        var body: some View {
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .textSelection(.enabled)
        }
    }
}
