/// D17: a Python for `esp_idf_install` without Homebrew. The owner installs it from the app, like Claude Code (D11):
/// the app downloads one pinned python-build-standalone release for Apple silicon as the owner (nothing runs while it
/// does), checks the archive against the SHA-256 pinned here, unpacks it into `<toolchains>/python-<version>`, owned
/// by the owner with the agent's deny ACL, and records its hash next to it (`OwnerToolchain`). The agent can read and
/// run it, never change it. `esp_idf_install` uses it first, when it still matches its hash; Homebrew's Python is the
/// fallback.
///
/// Pure: the pin, the layout. The macOS layer downloads, unpacks, locks and checks.
public enum PythonToolchain {
    /// The CPython version.
    public static let version = "3.12.16"
    /// The python-build-standalone release it comes from.
    public static let release = "20261110"
    /// SHA-256 of the archive, as the release's SHA256SUMS gives it.
    public static let sha256 = "e956e60bc9465d577ef8062059aa05cd3a2665b4b8678a2ed24e432368330b8f"
    /// The archive: the `install_only` build for aarch64-apple-darwin.
    public static let archiveURL =
        "https://github.com/astral-sh/python-build-standalone/releases/download/\(release)/"
        + "cpython-\(version)%2B\(release)-aarch64-apple-darwin-install_only.tar.gz"
    /// The folder everything in the archive sits in.
    public static let archiveFolder = "python"
    /// The largest archive the app accepts.
    public static let maxArchiveBytes = 256 << 20
    /// The install's folder name.
    public static let installName = "python-" + version

    /// The install folder in `scope`'s toolchain folder.
    public static func install(scope: SessionScope) -> String {
        scope.toolchains + "/" + installName
    }

    /// The interpreter in the install.
    public static func python(scope: SessionScope) -> String {
        install(scope: scope) + "/bin/python" + version.split(separator: ".").prefix(2).joined(separator: ".")
    }
}
