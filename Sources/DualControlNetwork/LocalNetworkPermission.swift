#if canImport(Network)
    import Darwin
    import DualControlCore
    import Foundation
    import Network

    /// D20: whether macOS lets this process reach the local network (Local Network privacy, macOS 15+). There is no
    /// call that reads the setting, so this opens a UDP connection to a host on this Mac's own network
    /// (`LocalNetworkProbe.target`) and reads whether macOS marks the path as denied. With `ask`, it also sends one
    /// byte to the discard port, which is what makes macOS show its prompt the first time; without it, nothing
    /// leaves the Mac. Run it in the app: a command-line process is judged as the terminal it runs in.
    public enum LocalNetworkPermission {
        /// The current state, waiting at most `timeout` seconds for macOS.
        public static func check(ask: Bool, timeout: TimeInterval = 3) async -> LocalNetworkAccess {
            guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 15 else { return .notNeeded }
            guard let target = target() else { return .unknown("this Mac is on no local network") }
            let connection = NWConnection(
                host: NWEndpoint.Host(LocalNetworkProbe.text(target)),
                port: NWEndpoint.Port(rawValue: LocalNetworkProbe.port) ?? 9,
                using: .udp
            )
            let once = Once()
            return await withCheckedContinuation { continuation in
                let finish: @Sendable (LocalNetworkAccess) -> Void = { access in
                    guard once.claim() else { return }
                    connection.cancel()
                    continuation.resume(returning: access)
                }
                let queue = DispatchQueue(label: "dev.dualcontrol.local-network")
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        guard ask else { return finish(.notBlocked) }
                        connection.send(
                            content: Data([0]),
                            completion: .contentProcessed { _ in
                                // A denial shows up on the path once macOS has decided; give it a moment.
                                queue.asyncAfter(deadline: .now() + 1) {
                                    finish(isDenied(connection.currentPath) ? .denied : .notBlocked)
                                }
                            }
                        )
                    case .waiting(let error):
                        finish(isDenied(connection.currentPath) ? .denied : .unknown("\(error)"))
                    case .failed(let error):
                        finish(isDenied(connection.currentPath) ? .denied : .unknown("\(error)"))
                    default: break
                    }
                }
                connection.pathUpdateHandler = { path in
                    if isDenied(path) { finish(.denied) }
                }
                connection.start(queue: queue)
                // With `ask`, macOS's prompt may still be open: the owner's answer is read at the next check.
                queue.asyncAfter(deadline: .now() + timeout) {
                    finish(ask ? .notBlocked : .unknown("macOS gave no answer in time"))
                }
            }
        }

        private static func isDenied(_ path: NWPath?) -> Bool {
            guard let path, path.status != .satisfied else { return false }
            return path.unsatisfiedReason == .localNetworkDenied
        }

        /// The probe address for the first interface that is up, not a tunnel, and on a private IPv4 network:
        /// Ethernet and Wi-Fi (en0, en1, …) before bridges such as a VM's.
        static func target() -> UInt32? {
            var list: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&list) == 0, let first = list else { return nil }
            defer { freeifaddrs(list) }
            var found: [(name: String, target: UInt32)] = []
            for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
                let flags = Int32(entry.pointee.ifa_flags)
                guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                    flags & IFF_POINTOPOINT == 0,
                    let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                    let mask = entry.pointee.ifa_netmask
                else { continue }
                let host = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                }
                let bits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                }
                if let target = LocalNetworkProbe.target(address: host, mask: bits) {
                    found.append((String(cString: entry.pointee.ifa_name), target))
                }
            }
            let order: ((name: String, target: UInt32)) -> (Int, String) = {
                ($0.name.hasPrefix("en") ? 0 : 1, $0.name)
            }
            return found.min { order($0) < order($1) }?.target
        }
    }

    /// True for the first caller only.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        func claim() -> Bool {
            lock.withLock {
                defer { done = true }
                return !done
            }
        }
    }
#endif
