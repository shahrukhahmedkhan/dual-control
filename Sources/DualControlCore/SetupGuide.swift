/// The one-time agent setup (ISO-001) for one owner, as text: what it changes, shown before macOS asks for the
/// password, and the one command that runs the bundled root script (D16). The owner's name and home are validated
/// here and reach root only as quoted arguments, never as script text. The app never sees the password.
public struct SetupGuide: Sendable, Equatable {
    /// One change, as the setup window lists it.
    public struct Change: Sendable, Equatable, Identifiable {
        /// Stable identifier.
        public let id: String
        /// Short title.
        public let title: String
        /// Exactly what changes.
        public let detail: String
    }

    /// The prefix that runs a command as the agent; sudoers allows only sandbox-exec after it.
    public static let runAsAgent = ["/usr/bin/sudo", "-n", "-u", AgentEnvironment.user, "--"]
    /// Where the sudoers rule is installed.
    public static let sudoersPath = "/etc/sudoers.d/dualcontrol"
    /// The root script's name in the app's Resources.
    public static let scriptName = "setup-agent.sh"
    /// What the agent may do in the Developer folder. It can never change permissions or owners.
    public static let aclRights =
        "list,add_file,search,add_subdirectory,delete_child,read,write,append,execute,delete,"
        + "readattr,writeattr,readextattr,writeextattr,readsecurity,file_inherit,directory_inherit"

    /// The owner's short user name.
    public let ownerUser: String
    /// The owner's home folder.
    public let ownerHome: String

    /// A guide for the owner, or `nil` if the name is not a plain short user name (it goes into sudoers) or the home
    /// is not an absolute, canonical path without control characters.
    public init?(ownerUser: String, ownerHome: String) {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789_.-")
        guard !ownerUser.isEmpty, ownerUser.count <= 32, ownerUser.allSatisfy(allowed.contains),
            !ownerUser.hasPrefix("-"), !["root", AgentEnvironment.user, "all"].contains(ownerUser),
            !ownerHome.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
            SessionScope.developerCeiling(ownerHome: ownerHome) != nil
        else { return nil }
        self.ownerUser = ownerUser
        self.ownerHome = ownerHome.count > 1 && ownerHome.hasSuffix("/") ? String(ownerHome.dropLast()) : ownerHome
    }

    /// The owner's Developer folder (the ceiling, not resolved).
    public var developer: String { ownerHome + "/" + SessionScope.ceilingFolderName }
    var workArea: String { developer + "/" + SessionScope.workAreaFolderName }
    /// The agent's home.
    public var agentHome: String { workArea + "/agent-home" }
    /// The Dual Control repo folder, which the agent is denied by ACL as well as by the sandbox.
    var protectedRepo: String { developer + "/" + SessionScope.protectedFolderName }

    /// The one sudoers rule: the owner may run sandbox-exec as the agent, nothing else, and the agent gets no rights.
    public var sudoersLine: String {
        "\(ownerUser) ALL=(\(AgentEnvironment.user)) NOPASSWD: /usr/bin/sandbox-exec"
    }

    /// Everything Set up changes, in the order it happens. The first two need the admin prompt; the rest run as
    /// the owner.
    public var changes: [Change] {
        let agent = AgentEnvironment.user
        return [
            Change(
                id: "user",
                title: "A hidden standard user, \(agent)",
                detail: "Not an admin, no usable password, hidden from the login window. Its home is "
                    + "\(agentHome). If \(agent) already exists, it is checked and left as it is."
            ),
            Change(
                id: "sudoers",
                title: "One sudoers rule, in \(Self.sudoersPath)",
                detail: "\(sudoersLine)\nYou may start sandboxed processes as \(agent), and nothing else. The agent "
                    + "gets no sudo rights. The rule is checked with visudo before it is installed."
            ),
            Change(
                id: "folders",
                title: "The agent's work area",
                detail: "\(agentHome) and \(workArea)/tmp, owned by you."
            ),
            Change(
                id: "acl",
                title: "Your Developer folder, shared with \(agent)",
                detail: "An ACL lets \(agent) read and write in \(developer), never change permissions or owners. "
                    + "The kernel sandbox narrows that to the session folder. \(protectedRepo) gets a deny entry "
                    + "first. The rest of the folder is shared in the background."
            ),
        ]
    }

    /// The shell command for the admin prompt: the bundled `script` (absolute, canonical, named `setup-agent.sh`)
    /// with the owner's name and home as single-quoted arguments; `nil` for any other script path.
    public func adminCommand(script: String) -> String? {
        adminCommand(script: script, named: Self.scriptName)
    }

    /// `/bin/sh '<script>' '<owner>' '<home>'` for a bundled root script called `name`; `nil` for any other path.
    func adminCommand(script: String, named name: String) -> String? {
        guard SessionScope.isCanonical(script), script.hasSuffix("/" + name),
            !script.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else { return nil }
        return ["/bin/sh", Self.quoted(script), Self.quoted(ownerUser), Self.quoted(ownerHome)].joined(separator: " ")
    }

    /// The AppleScript that asks macOS for the admin password and runs `command` as root. Only macOS's own dialog
    /// sees the password.
    public static func appleScript(
        command: String,
        prompt: String = "Dual Control needs your password once to set up the agent user."
    ) -> String {
        "do shell script " + appleScriptString(command)
            + " with prompt " + appleScriptString(prompt)
            + " with administrator privileges"
    }

    /// `text` as an AppleScript string literal. Control characters are dropped (valid commands have none).
    static func appleScriptString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars where scalar.value >= 0x20 && scalar.value != 0x7F {
            if scalar == "\"" || scalar == "\\" { out += "\\" }
            out.unicodeScalars.append(scalar)
        }
        return out + "\""
    }

    /// `text` in single quotes for sh.
    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}
