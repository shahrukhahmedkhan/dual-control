/// D20: macOS Local Network privacy (macOS 15 and newer). The app's LAN forwarders (`net_allow_request`) connect to
/// private addresses as the app, so macOS asks the owner once whether Dual Control may reach the local network. The
/// setup window asks for it up front with a one-line reason; doctor reports a denial with where to turn it back on.
/// macOS has no call that reads the setting, so the app probes it (`LocalNetworkProbe` in DualControlNetwork).
public enum LocalNetworkAccess: Sendable, Equatable {
    /// macOS 14: there is no Local Network permission.
    case notNeeded
    /// macOS does not block it: allowed, or (before the owner was asked) not decided yet.
    case notBlocked
    /// The owner turned it off.
    case denied
    /// Could not be checked, and why: no local network to test against, or macOS gave no answer in time.
    case unknown(String)

    /// The text for `NSLocalNetworkUsageDescription` in the app's Info.plist, shown in macOS's prompt. Kept in
    /// step with the build setting by a test.
    public static let usageDescription =
        "Dual Control connects to a device on your local network, such as a board, printer or Raspberry Pi, "
        + "only after you approve that device for your agent."

    /// The one-line reason the setup window shows before macOS asks.
    public static let reason =
        "Only for devices on your network: when you approve one for the agent (a board's HTTP port, a printer, "
        + "a Raspberry Pi), Dual Control connects to it for the agent. macOS asks once."

    /// Where the owner turns it back on.
    public static let settingsPath = "System Settings > Privacy & Security > Local Network"

    /// The doctor check. Optional: only LAN devices need it.
    public var check: DoctorReport.Check {
        let (passed, detail): (Bool, String) =
            switch self {
            case .notNeeded: (true, "macOS 14 does not ask for this")
            case .notBlocked: (true, "macOS does not block it")
            case .denied: (false, "macOS blocks Dual Control from the local network")
            case .unknown(let why): (false, "not checked: \(why)")
            }
        return DoctorReport.Check(
            id: "local-network",
            title: "Local Network (LAN devices only)",
            passed: passed,
            detail: detail,
            fix: self == .denied
                ? "Only for LAN devices: in \(Self.settingsPath), turn on Dual Control." : nil,
            after: [],
            optional: true
        )
    }
}

/// D20: where the Local Network probe sends its one datagram.
public enum LocalNetworkProbe {
    /// The port: discard (RFC 863). A device that listens drops the byte; most do not listen at all.
    public static let port: UInt16 = 9

    /// A unicast address on the same network as an interface with `address` and `mask` (IPv4, host order): the
    /// network's first host (usually the router), or the second if that is this Mac. `nil` if the address is not
    /// private (10/8, 172.16/12, 192.168/16) or link-local (169.254/16), or the network has no room for another
    /// host (/31, /32).
    public static func target(address: UInt32, mask: UInt32) -> UInt32? {
        let first = address >> 24
        let second = (address >> 16) & 0xff
        let local =
            first == 10 || (first == 172 && (16...31).contains(second)) || (first == 192 && second == 168)
            || (first == 169 && second == 254)
        guard local, mask.leadingZeroBitCount == 0, mask.nonzeroBitCount <= 30,
            mask.nonzeroBitCount + mask.trailingZeroBitCount == 32
        else { return nil }
        let network = address & mask
        return network + 1 == address ? network + 2 : network + 1
    }

    /// Dotted-decimal text for an IPv4 address in host order.
    public static func text(_ address: UInt32) -> String {
        [24, 16, 8, 0].map { String((address >> $0) & 0xff) }.joined(separator: ".")
    }
}
