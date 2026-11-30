import Foundation
import Testing

@testable import DualControlCore

private func line(_ text: String) -> Data { Data(text.utf8) }

@Test func requestRoundTripsAsOneLine() throws {
    let request = IPCRequest(
        id: "42",
        tool: "run_command",
        arguments: [
            "argv": .array([.string("echo"), .string("a\nb")]), "n": .int(3), "x": .double(1.5), "z": .null,
            "ok": .bool(true), "o": .object(["k": .string("/v")]),
        ]
    )
    let framed = try IPCProtocol.frame(request)
    #expect(framed.last == 0x0A)
    #expect(framed.filter { $0 == 0x0A }.count == 1)
    #expect(try IPCProtocol.decodeRequest(framed.dropLast()).get() == request)
}

@Test func responseRoundTrips() throws {
    let ok = IPCResponse(id: "7", result: ToolResult(text: "H\nx", isError: false))
    #expect(try IPCProtocol.decodeResponse(IPCProtocol.frame(ok).dropLast(), requestID: "7").get() == ok)
    let failed = IPCResponse(id: "7", failure: IPCFailure(code: .malformed, message: "m"))
    #expect(try IPCProtocol.decodeResponse(IPCProtocol.frame(failed).dropLast(), requestID: "7").get() == failed)
}

@Test(
    arguments: [
        ("", IPCFailureCode.malformed),
        ("not json", .malformed),
        ("[]", .malformed),
        (#"{"version":1,"id":"1","tool":"status"}"#, .malformed),
        (#"{"version":1,"id":"","tool":"status","arguments":{}}"#, .malformed),
        (#"{"version":1,"id":1,"tool":"status","arguments":{}}"#, .malformed),
        (#"{"version":2,"id":"1","tool":"status","arguments":{}}"#, .unsupportedVersion),
        (#"{"version":1,"id":"\#(String(repeating: "i", count: 129))","tool":"s","arguments":{}}"#, .malformed),
    ]
)
func badRequestsAreRejected(_ text: String, _ code: IPCFailureCode) {
    guard case .failure(let failure) = IPCProtocol.decodeRequest(line(text)) else {
        Issue.record("accepted: \(text)")
        return
    }
    #expect(failure.code == code)
}

/// D21: the version that opens every request is the shim's hello. A shim of another protocol, even one whose
/// requests look nothing like today's, is told to have Claude Desktop restarted, and the app learns its version.
@Test(
    arguments: [
        (#"{"version":2,"id":"1","tool":"status","arguments":{}}"#, 2),
        (#"{"version":0,"hello":{"shim":"9.9.9"}}"#, 0),
        (#"{"version":7,"call":["status"]}"#, 7),
    ]
)
func anotherProtocolIsAskedToRestartClaudeDesktop(_ text: String, _ version: Int) {
    #expect(IPCProtocol.peerVersion(line(text)) == version)
    guard case .failure(let failure) = IPCProtocol.decodeRequest(line(text)) else {
        Issue.record("accepted: \(text)")
        return
    }
    #expect(failure.code == .unsupportedVersion)
    #expect(failure.message.contains("protocol \(version)"))
    #expect(failure.message.contains("protocol \(IPCProtocol.version)"))
    #expect(failure.message.contains("Restart Claude Desktop"))
}

@Test(arguments: ["", "[]", "not json", #"{"version":"1"}"#, #"{"id":"1"}"#, #"{"version":1.5}"#])
func noVersionIsNoPeerVersion(_ text: String) {
    #expect(IPCProtocol.peerVersion(line(text)) == nil)
}

/// The shim serves its tool list and instructions from its own copy of Core, so an app update that changes them needs
/// a Claude Desktop restart. That is exactly when the protocol version must change (D21): this pins what the shim
/// serves to the version. If it fails, bump `IPCProtocol.version` and put the new fingerprint here, for that version.
@Test func whatTheShimServesIsPinnedToTheProtocolVersion() {
    let pinned = [1: "af7a4b40005080c38934c86489a747c9a3a2199add76ab50a93aefe969d72a4b"]
    #expect(
        pinned[IPCProtocol.version] == IPCProtocol.shimSurfaceFingerprint,
        "the tools or instructions changed: bump IPCProtocol.version (Claude Desktop restarts once after the update)"
    )
}

@Test func theFingerprintCoversToolsAndInstructions() {
    let tools = ToolCatalogue.all
    var changed = tools
    changed[0].safetyNote += " "
    #expect(
        IPCProtocol.fingerprint(tools: changed, instructions: ServerInstructions.text)
            != IPCProtocol.shimSurfaceFingerprint
    )
    #expect(
        IPCProtocol.fingerprint(tools: tools, instructions: ServerInstructions.text + " ")
            != IPCProtocol.shimSurfaceFingerprint
    )
    #expect(
        IPCProtocol.fingerprint(tools: Array(tools.reversed()), instructions: ServerInstructions.text)
            != IPCProtocol.shimSurfaceFingerprint
    )
    #expect(
        IPCProtocol.fingerprint(tools: tools, instructions: ServerInstructions.text)
            == IPCProtocol.shimSurfaceFingerprint
    )
}

@Test func validMinimalRequestIsAccepted() throws {
    let request = try IPCProtocol.decodeRequest(line(#"{"version":1,"id":"a","tool":"status","arguments":{}}"#)).get()
    #expect(request == IPCRequest(id: "a", tool: "status"))
}

@Test func oversizeIsRejectedBothWays() {
    let big = Data(repeating: 0x20, count: IPCProtocol.maxMessageBytes + 1)
    #expect(throws: IPCFailure.self) { try IPCProtocol.decodeRequest(big).get() }
    let huge = IPCResponse(id: "1", result: ToolResult(text: String(repeating: "x", count: 1 << 20), isError: false))
    #expect(throws: IPCFailure(code: .tooLarge, message: "message is larger than 1048576 bytes")) {
        try IPCProtocol.frame(huge)
    }
}

@Test(
    arguments: [
        #"{"version":1,"id":"other","result":{"text":"t","isError":false}}"#,
        #"{"version":1,"id":"1"}"#,
        #"{"version":1,"id":"1","result":{"text":"t","isError":false},"failure":{"code":"timeout","message":"m"}}"#,
        #"{"version":9,"id":"1","result":{"text":"t","isError":false}}"#,
        "garbage",
    ]
)
func badResponsesAreRejected(_ text: String) {
    #expect(throws: IPCFailure.self) { try IPCProtocol.decodeResponse(line(text), requestID: "1").get() }
}
