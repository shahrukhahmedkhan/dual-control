import Foundation
import Testing

@testable import DualControlCore

private func ip(_ text: String) throws -> UInt32 {
    let octets = try #require(LANEndpoint.octets(text))
    return octets.reduce(0) { $0 << 8 | UInt32($1) }
}

@Test func theProbeTargetsTheFirstHostOfAPrivateNetwork() throws {
    let mask24 = try ip("255.255.255.0")
    #expect(LocalNetworkProbe.target(address: try ip("10.0.0.7"), mask: mask24) == (try ip("10.0.0.1")))
    #expect(LocalNetworkProbe.target(address: try ip("10.0.0.1"), mask: mask24) == (try ip("10.0.0.2")))
    #expect(
        LocalNetworkProbe.target(address: try ip("192.168.77.50"), mask: try ip("255.255.0.0"))
            == (try ip("192.168.0.1"))
    )
    #expect(
        LocalNetworkProbe.target(address: try ip("10.255.255.255"), mask: try ip("255.0.0.0")) == (try ip("10.0.0.1"))
    )
    #expect(
        LocalNetworkProbe.target(address: try ip("172.31.255.254"), mask: try ip("255.240.0.0"))
            == (try ip("172.16.0.1"))
    )
    #expect(
        LocalNetworkProbe.target(address: try ip("169.254.169.254"), mask: try ip("255.255.0.0"))
            == (try ip("169.254.0.1"))
    )
    #expect(LocalNetworkProbe.text(try ip("192.168.0.1")) == "192.168.0.1")
}

@Test(arguments: [
    ("8.8.8.8", "255.255.255.0"), ("172.32.0.5", "255.255.0.0"), ("127.0.0.1", "255.0.0.0"),
    ("100.64.0.1", "255.192.0.0"), ("192.168.1.5", "255.255.255.254"), ("192.168.1.5", "255.255.255.255"),
    ("192.168.1.5", "0.0.0.0"), ("192.168.1.5", "255.0.255.0"),
])
func theProbeNeedsALocalNetworkWithRoom(_ address: String, _ mask: String) throws {
    #expect(LocalNetworkProbe.target(address: try ip(address), mask: try ip(mask)) == nil)
}

@Test func doctorReportsADenialWithWhereToTurnItOn() {
    let denied = LocalNetworkAccess.denied.check
    #expect(denied.id == "local-network" && !denied.passed && denied.optional)
    #expect(denied.fix?.contains("System Settings > Privacy & Security > Local Network") == true)
    #expect(DoctorReport([denied]).passed)
    #expect(DoctorReport([denied]).notes == [denied])
    #expect(LocalNetworkAccess.notBlocked.check.passed && LocalNetworkAccess.notNeeded.check.passed)
    let unknown = LocalNetworkAccess.unknown("no local network").check
    #expect(!unknown.passed && unknown.fix == nil && unknown.detail == "not checked: no local network")
}

/// The prompt's text is plain and matches the app's build setting (Info.plist is generated from it).
@Test func theUsageDescriptionIsTheAppsBuildSetting() throws {
    let text = LocalNetworkAccess.usageDescription
    #expect(text.count < 200 && !text.contains("\"") && !text.contains("\\"))
    let project = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("App/DualControl.xcodeproj/project.pbxproj")
    guard let pbxproj = try? String(contentsOf: project, encoding: .utf8) else { return }
    let line = "INFOPLIST_KEY_NSLocalNetworkUsageDescription = \"\(text)\";"
    #expect(pbxproj.components(separatedBy: line).count == 3, "Debug and Release")
}
