import AppKit
import DualControlCore
import SwiftUI
import UserNotifications

@main
struct DualControlApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel()
    @State private var updates = Updates()

    var body: some Scene {
        // One window; closing it quits the app, which is the off switch.
        Window("Dual Control", id: "main") {
            ContentView(model: model)
                .onAppear { delegate.model = model }
                // Sparkle writes its settings when it checks; after Uninstall it may not check again (D29), and
                // AppKit saves no window state (D42).
                .onChange(of: model.setup.uninstallStarted) { _, started in
                    if started {
                        updates.stop()
                        delegate.stopSavingState()
                    }
                }
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…", action: updates.check)
                    .disabled(!updates.canCheck)
                    .help(updates.isEnabled ? "Install the newest signed release" : UpdateChannel.offReason)
            }
        }
    }
}

/// Quits with the window, denies what is still waiting on quit, and brings the window forward from notifications.
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Once Uninstall has started: no window restoration, frame autosave or relaunch at login, which AppKit keeps in
    /// the settings or beside them (D42). The registered default lives in memory only; nothing is written for it.
    @MainActor func stopSavingState() {
        UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": false])
        for window in NSApp.windows {
            window.isRestorable = false
            window.setFrameAutosaveName("")
        }
        NSApp.disableRelaunchOnLogin()
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            model?.shutdown()
            // After Uninstall, the settings go as the very last thing, and the app ends here, before AppKit or
            // Sparkle can write them again on the way out (D29).
            if let setup = model?.setup, setup.uninstallFinished {
                setup.forgetSettings()
                exit(0)
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        await MainActor.run {
            NSApp.activate()
            NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        []
    }
}
