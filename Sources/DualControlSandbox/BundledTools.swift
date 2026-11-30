#if canImport(Darwin)
    import DualControlCore
    import Foundation

    /// D17: the tools the app carries in its bundle. The shared terminal runs the bundled tmux, and nothing else: no
    /// Homebrew. The sandbox lets the agent read and run it only if the bundle passes `AppBundleCheck`, so nobody but
    /// the owner or an admin can change what the agent's terminal runs. Read-only; runs as the owner.
    public enum BundledTools {
        /// The running app's tmux, resolved, if its bundle passes `AppBundleCheck` and the file is trusted
        /// (`SetupCheck.isTrustedExecutable`); otherwise `nil`. Checked again at each terminal start.
        public static func runningAppTmux() -> String? {
            tmux(of: AppBundleCheck.runningApp())
        }

        /// The tmux of the bundle `check` looked at, under the same conditions.
        public static func tmux(of check: AppBundleCheck) -> String? {
            guard check.allowsConnect, let path = RealPath.resolve(check.bundle + "/" + AppBundle.tmuxPath),
                AppBundle.bundle(ofTmux: path) == check.bundle, SetupCheck.isTrustedExecutable(path)
            else { return nil }
            return path
        }
    }
#endif
