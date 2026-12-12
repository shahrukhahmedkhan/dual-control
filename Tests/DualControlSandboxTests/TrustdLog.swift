import Foundation

/// What trustd's own log says it did for one client process, read from `log stream --style ndjson` lines.
///
/// trustd names its client in every evaluation request, in the activity that request runs in:
/// `XPC [security[1821]/1#4 LF=0] operation: trust_evaluate (8)`. Within that same activity it logs any fetch of an
/// issuer (AIA) URL: `request for uri: http://…` where it fetches, or, from macOS 26.7 on, `skipping SSRF-denied
/// destination for CAIssuerDelegate (…)` where its filter refuses a loopback or private destination before
/// connecting. Activity identifiers are per process, and two trustd instances run (system and per user), so an
/// activity is keyed by trustd's pid and its identifier.
struct TrustdLog: Equatable {
    /// How trustd went for the issuer URL in one of the client's evaluations.
    enum Fetch: Equatable {
        /// It requested the URL.
        case requested
        /// It refused the destination before connecting (macOS 26.7+).
        case refusedAsSSRF
    }

    /// trustd's evaluations for the client.
    var evaluations = 0
    /// A fetch attempt for the issuer URL, in one of those evaluations' activities.
    var fetch: Fetch?

    /// Reads `lines` for the evaluations trustd made for the client with pid `pid`, and for a fetch attempt in those
    /// evaluations of an issuer URL containing `issuerPath`. Lines that are not trustd log events in this format count
    /// for nothing.
    static func read(_ lines: [String], client pid: Int32, issuerPath: String) -> TrustdLog {
        struct Activity: Hashable {
            let trustd: Int
            let id: Int
        }
        var events: [(activity: Activity, message: String)] = []
        for line in lines {
            guard let data = line.data(using: .utf8),
                let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                event["eventType"] as? String == "logEvent",
                let trustd = event["processID"] as? Int,
                let id = event["activityIdentifier"] as? Int, id != 0,
                let message = event["eventMessage"] as? String
            else { continue }
            events.append((Activity(trustd: trustd, id: id), message))
        }
        var result = TrustdLog()
        var activities: Set<Activity> = []
        for event in events where clientOfEvaluation(event.message) == pid {
            result.evaluations += 1
            activities.insert(event.activity)
        }
        for event in events where activities.contains(event.activity) {
            if event.message.hasPrefix("request for uri: ") && event.message.contains(issuerPath) {
                result.fetch = .requested
            } else if event.message.hasPrefix("skipping SSRF-denied destination for CAIssuerDelegate"),
                result.fetch == nil
            {
                result.fetch = .refusedAsSSRF
            }
        }
        return result
    }

    /// The client pid in `XPC [<name>[<pid>]/<n>#<m> LF=<x>] operation: trust_evaluate (<op>)`, or nil.
    private static func clientOfEvaluation(_ message: String) -> Int32? {
        guard message.hasPrefix("XPC ["), message.hasSuffix(")"),
            let operation = message.range(of: "] operation: trust_evaluate (")
        else { return nil }
        let client = message[message.index(message.startIndex, offsetBy: 5)..<operation.lowerBound]
        guard let slash = client.lastIndex(of: "/") else { return nil }
        let named = client[..<slash]
        guard named.hasSuffix("]"), let open = named.lastIndex(of: "[") else { return nil }
        let digits = named[named.index(after: open)..<named.index(before: named.endIndex)]
        guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { return nil }
        return Int32(digits)
    }
}
