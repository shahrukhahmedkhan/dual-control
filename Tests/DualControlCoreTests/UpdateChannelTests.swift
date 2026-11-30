import Foundation
import Testing

@testable import DualControlCore

private let repo = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

@Test func onlyA32ByteBase64KeyIsUsable() {
    let key = Data(repeating: 7, count: 32).base64EncodedString()
    #expect(UpdateChannel.isUsableKey(key))
    for bad in [
        nil, "", "$(SPARKLE_PUBLIC_KEY)", "PLACEHOLDER", Data(repeating: 7, count: 31).base64EncodedString(),
        Data(repeating: 7, count: 33).base64EncodedString(), " " + key, key + "\n", String(key.dropLast()) + "A",
    ] {
        #expect(!UpdateChannel.isUsableKey(bad), "\(bad ?? "nil")")
    }
}

@Test func updatesNeedTheKeyAndThisFeed() {
    let key = Data(repeating: 1, count: 32).base64EncodedString()
    #expect(UpdateChannel.isEnabled(publicKey: key, feed: UpdateChannel.feedURL))
    #expect(!UpdateChannel.isEnabled(publicKey: key, feed: "https://example.com/appcast.xml"))
    #expect(!UpdateChannel.isEnabled(publicKey: key, feed: nil))
    #expect(!UpdateChannel.isEnabled(publicKey: "", feed: UpdateChannel.feedURL))
}

/// The app's Info.plist names the same feed, takes the key from the build setting, and never installs by itself.
@Test func theInfoPlistMatches() throws {
    let data = try Data(contentsOf: repo.appendingPathComponent("App/Info.plist"))
    let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    #expect(plist["SUFeedURL"] as? String == UpdateChannel.feedURL)
    #expect(plist["SUPublicEDKey"] as? String == "$(SPARKLE_PUBLIC_KEY)")
    #expect(plist["SUEnableAutomaticChecks"] as? Bool == true)
    #expect(plist["SUScheduledCheckInterval"] as? Int == 86400)
    #expect(plist["SUAllowsAutomaticUpdates"] as? Bool == false)
    #expect(plist["SUAutomaticallyUpdate"] as? Bool == false)
    #expect(plist["SUEnableSystemProfiling"] as? Bool == false)
    #expect(plist["SUVerifyUpdateBeforeExtraction"] as? Bool == true)
    #expect(plist["SURequireSignedFeed"] as? Bool == true)
}

/// The key in the repository is public; until the owner generates theirs it is a placeholder, which no build uses.
@Test func theKeyFileIsAPlaceholderOrAKey() throws {
    let text = try String(
        contentsOf: repo.appendingPathComponent("tools/release/sparkle-public-key.txt"),
        encoding: .utf8
    )
    let key = text.trimmingCharacters(in: .newlines)
    #expect(key == "PLACEHOLDER" || UpdateChannel.isUsableKey(key))
    #expect(text == key + "\n")
}
