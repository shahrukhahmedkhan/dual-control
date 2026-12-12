import Foundation
import Testing

/// The trustd log reader on synthetic `log stream --style ndjson` lines.
struct TrustdLogTests {
    private func line(_ message: String, trustd: Int = 300, activity: Int = 0x1000, type: String = "logEvent")
        -> String
    {
        let event: [String: Any] = [
            "eventType": type, "processID": trustd, "activityIdentifier": activity, "eventMessage": message,
            "subsystem": "com.apple.securityd", "messageType": "Debug",
        ]
        let data = try? JSONSerialization.data(withJSONObject: event)
        return String(decoding: data ?? Data(), as: UTF8.self)
    }

    private func evaluate(_ client: String, activity: Int = 0x1000, trustd: Int = 300) -> String {
        line("XPC [\(client)/1#4 LF=0] operation: trust_evaluate (8)", trustd: trustd, activity: activity)
    }

    private let request = "request for uri: http://127.0.0.1:5000/control-abc.cer"
    private let ssrf = "skipping SSRF-denied destination for CAIssuerDelegate (buckets 0x51)"

    @Test func anEvaluationThatFetchedTheIssuer() {
        let log = [
            "Filtering the log data using \"process == \\\"trustd\\\"\"",
            evaluate("security[1821]"),
            line("Enabling System Keychain Always due to platform"),
            line(request),
        ]
        #expect(
            TrustdLog.read(log, client: 1821, issuerPath: "/control-abc") == .init(evaluations: 1, fetch: .requested)
        )
    }

    @Test func anEvaluationWhoseFetchTheSSRFFilterRefused() {
        let log = [evaluate("security[1821]"), line(ssrf)]
        #expect(
            TrustdLog.read(log, client: 1821, issuerPath: "/control-abc")
                == .init(evaluations: 1, fetch: .refusedAsSSRF)
        )
    }

    @Test func aRequestedFetchWinsOverAnSSRFLine() {
        let log = [evaluate("security[1821]"), line(ssrf), line(request)]
        #expect(TrustdLog.read(log, client: 1821, issuerPath: "/control-abc").fetch == .requested)
    }

    @Test func aNameWithBracketsAndATruncatedNameStillGiveThePid() {
        #expect(TrustdLog.read([evaluate("managedappdistri[2172]")], client: 2172, issuerPath: "/x").evaluations == 1)
        #expect(TrustdLog.read([evaluate("odd[1] name[77]")], client: 77, issuerPath: "/x").evaluations == 1)
        #expect(TrustdLog.read([evaluate("odd[1] name[77]")], client: 1, issuerPath: "/x").evaluations == 0)
    }

    @Test func anotherClientsEvaluationIsNotCounted() {
        let log = [evaluate("security[18210]"), evaluate("security[182]"), evaluate("airportd[187]"), line(request)]
        #expect(TrustdLog.read(log, client: 1821, issuerPath: "/control-abc") == .init())
    }

    @Test func aFetchInAnotherActivityIsNotTheClients() {
        let log = [
            evaluate("security[1821]", activity: 0x1000),
            line(request, activity: 0x2000),
            line(ssrf, activity: 0x2000),
            // The same identifier in the other trustd instance is another activity.
            line(request, trustd: 301, activity: 0x1000),
        ]
        #expect(TrustdLog.read(log, client: 1821, issuerPath: "/control-abc") == .init(evaluations: 1, fetch: nil))
    }

    @Test func anEvaluationWithoutAFetchLine() {
        let log = [
            evaluate("security[1821]"),
            line("network access disabled by policy"),
            line("request for uri: http://127.0.0.1:5000/other-abc.cer"),
            line("skipping SSRF-denied destination for OCSPFetchDelegate (buckets 0x51)"),
        ]
        #expect(TrustdLog.read(log, client: 1821, issuerPath: "/control-abc") == .init(evaluations: 1, fetch: nil))
    }

    @Test func linesInAnotherFormatCountForNothing() {
        let log = [
            // Not JSON (the compact or default style).
            "2026-12-12 21:23:00.605947+0000 0x2091 Debug 0x19320 368 0 trustd: XPC [security[1821]/1#4 LF=0] "
                + "operation: trust_evaluate (8)",
            // Another event type, no activity, a reworded message, a pid that is not a number.
            line("XPC [security[1821]/1#4 LF=0] operation: trust_evaluate (8)", type: "activityCreateEvent"),
            line("XPC [security[1821]/1#4 LF=0] operation: trust_evaluate (8)", activity: 0),
            line("XPC [security(1821)/1#4 LF=0] operation: trust_evaluate (8)"),
            line("XPC client security[1821] operation: trust_evaluate (8)"),
            line("XPC [security[18x1]/1#4 LF=0] operation: trust_evaluate (8)"),
            line(request),
        ]
        #expect(TrustdLog.read(log, client: 1821, issuerPath: "/control-abc") == .init())
    }
}
