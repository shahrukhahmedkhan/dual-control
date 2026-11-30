import Foundation

/// Updates (D21): Sparkle 2 with an EdDSA-signed appcast, on top of Developer ID. Pure: the app reads the values from
/// its Info.plist and asks here whether to start Sparkle at all.
public enum UpdateChannel {
    /// Where the appcast lives: an asset of the latest GitHub release, so the URL never changes.
    public static let feedURL = "https://github.com/shahrukhahmedkhan/dual-control/releases/latest/download/appcast.xml"

    /// True if `key` is an Ed25519 public key as Sparkle's generate_keys prints it: base64 of exactly 32 bytes. An
    /// empty key (a build from source or Xcode) or the placeholder in tools/release/sparkle-public-key.txt is not,
    /// and the app then never checks for updates, so nothing it installs could be unsigned.
    public static func isUsableKey(_ key: String?) -> Bool {
        guard let key, key.utf8.count == 44, key.hasSuffix("="), !key.dropLast().contains("=") else { return false }
        return Data(base64Encoded: key)?.count == 32
    }

    /// Whether the app checks for updates: a usable key, and the feed this build was made for.
    public static func isEnabled(publicKey: String?, feed: String?) -> Bool {
        isUsableKey(publicKey) && feed == feedURL
    }

    /// Why updates are off, for the menu item's help.
    public static let offReason =
        "This build has no update key, so it never updates itself: builds from source update by running "
        + "tools/install.sh again."
}
