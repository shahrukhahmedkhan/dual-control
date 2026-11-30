import AppKit
import DualControlCore
import Observation
@_weakLinked import Sparkle

/// Updates (D21): Sparkle checks the appcast once a day and from the menu, and installs only when the owner clicks.
/// Sparkle accepts an update only if its EdDSA signature matches the key in Info.plist and its Developer ID signature
/// matches this app's. Installing quits the app the normal way, so it counts as quit for the agent: everything ends
/// in `AppModel.shutdown`, and the relaunched app starts in Ask each like any launch.
///
/// A build without a usable key (from source, from Xcode, Debug) never starts Sparkle at all.
///
/// Sparkle is weak-linked: under the hardened runtime, dyld loads it only if it is signed by the app's team. An
/// ad-hoc build gets a Sparkle it refuses to load, and then runs without it; nothing here touches a Sparkle type
/// unless its class is there.
@MainActor @Observable
final class Updates {
    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    /// Sparkle holds its delegate weakly.
    @ObservationIgnored private let gate = UpdateGate()
    @ObservationIgnored private var observation: NSKeyValueObservation?
    /// True while Sparkle can start a check (not while one runs).
    private(set) var canCheck = false

    init() {
        let info = Bundle.main.infoDictionary
        guard
            UpdateChannel.isEnabled(
                publicKey: info?["SUPublicEDKey"] as? String,
                feed: info?["SUFeedURL"] as? String
            ), NSClassFromString("SPUStandardUpdaterController") != nil
        else {
            controller = nil
            return
        }
        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: gate,
            userDriverDelegate: nil
        )
        self.controller = controller
        // Sparkle changes it on the main thread.
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) {
            [weak self] updater, _ in
            MainActor.assumeIsolated {
                let can = updater.canCheckForUpdates
                guard let self, !self.gate.isStopped else { return }
                self.canCheck = can
            }
        }
    }

    /// False in a build that never updates itself.
    var isEnabled: Bool { controller != nil }

    /// The menu item: Sparkle's own window shows what it finds, with one button to install.
    func check() {
        guard !gate.isStopped else { return }
        controller?.checkForUpdates(nil)
    }

    /// After Uninstall: no more checks, scheduled or from the menu, so Sparkle writes no settings again (D29).
    func stop() {
        gate.isStopped = true
        canCheck = false
    }
}

/// Lets Sparkle check until `isStopped`. Only Sparkle's main-thread calls read it.
private final class UpdateGate: NSObject, SPUUpdaterDelegate {
    nonisolated(unsafe) var isStopped = false

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard isStopped else { return }
        throw NSError(
            domain: "dev.dualcontrol.updates",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Dual Control was uninstalled."]
        )
    }
}
