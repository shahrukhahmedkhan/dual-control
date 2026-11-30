#if canImport(Darwin)
    import Foundation

    /// D32: once Uninstall has started, nothing in this process makes anything in the work area again. The 1.1.4
    /// GUI run left `~/Developer/.dual-control` empty but there: rm emptied it, yet its rmdir failed three times,
    /// which a child made and removed while rm ran explains. Uninstall closes the work area here first; the app's
    /// creators (the first sharing pass, every sandboxed agent process, the owner's toolchain and `git_sync` folders)
    /// check it before they make anything. Per work area, so tests with their own homes stay apart.
    public enum UninstallGate {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var closed: Set<String> = []

        /// Why a creator refused, for its caller.
        public static let refusal = "Uninstall has started, so nothing new is made in the work area."

        /// From now on nothing in this process makes anything in `workArea`, as Uninstall names it and resolved.
        public static func close(_ workArea: String) {
            let resolved = RealPath.resolve(workArea)
            lock.lock()
            defer { lock.unlock() }
            closed.insert(workArea)
            if let resolved { closed.insert(resolved) }
        }

        /// True if `path` is a closed work area or inside one.
        public static func isClosed(_ path: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return closed.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
    }
#endif
