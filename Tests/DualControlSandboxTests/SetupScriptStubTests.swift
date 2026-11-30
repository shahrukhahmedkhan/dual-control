#if canImport(Darwin)
    import Darwin
    import DualControlCore
    import Foundation
    import Testing

    @testable import DualControlSandbox

    /// The root scripts' user and rollback logic, run as the test user against stand-ins for the tools that change
    /// the system. Copies of Set up's and Uninstall's scripts call the stand-ins instead of /usr/bin/dscl and
    /// friends; the shipped files have no switch for this. The stand-in dscl keeps records as folders and behaves
    /// like macOS 26's: it makes the GeneratedUID with the record and refuses to change it once both ids are set
    /// (D26), and it can refuse deletes as the admin prompt sees them there (D27).
    private final class Lab {
        let root: URL
        var bin: String { root.appendingPathComponent("bin").path }
        var users: String { root.appendingPathComponent("users").path }
        var conf: String { root.appendingPathComponent("conf").path }
        var home: String { root.appendingPathComponent("home").path }
        var sudoers: String { root.appendingPathComponent("sudoers").path }
        var calls: String { root.appendingPathComponent("calls").path }
        let owner: String
        var agentHome: String { home + "/Developer/.dual-control/agent-home" }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("dc-setup-\(UUID().uuidString)")
            owner = String(cString: try #require(getpwuid(getuid())).pointee.pw_name)
            for folder in [bin, users, conf, home] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            }
            try write("dscl", Self.dscl)
            try write("id", Self.id)
            try write("dseditgroup", "#!/bin/sh\n[ -e '\(conf)/member-'\"$5\" ]\n")
            try write(
                "sudo",
                "#!/bin/sh\n[ ! -e '\(conf)/sudo-rights' ] || echo 'User claude-agent may run the following commands'\n"
            )
            try write("visudo", Self.visudo)
            try write("install", "#!/bin/sh\nshift 6\n/bin/cp \"$1\" \"$2\"\n")
            // Never the real pkill, pgrep, find or chown: the stand-in agent's user id may be a real user's here.
            try write("pkill", "#!/bin/sh\necho \"$*\" >>'\(root.path)/pkill'\n")
            try write("pgrep", Self.pgrep)
            try write("find", Self.findStub(bin: bin))
            try write("chmod", Self.chmodStub(conf: conf))
            try write("chown", Self.chownStub)
            try write("sysadminctl", Self.sysadminctl)
            try write("sleep", "#!/bin/sh\n")
            let common = [
                ("/usr/bin/dscl", "dscl"), ("/usr/bin/id", "id"), ("/usr/sbin/dseditgroup", "dseditgroup"),
                ("/usr/sbin/visudo", "visudo"),
            ]
            try copy(
                SetupGuide.scriptName,
                to: "setup.sh",
                common + [("/usr/bin/sudo", "sudo"), ("/usr/bin/install", "install")]
            )
            try copy(
                UninstallGuide.scriptName,
                to: "uninstall.sh",
                common + [
                    ("/usr/bin/pkill", "pkill"), ("/usr/bin/pgrep", "pgrep"), ("/usr/bin/find", "find"),
                    ("/bin/chmod", "chmod"), ("/usr/sbin/chown", "chown"), ("/usr/sbin/sysadminctl", "sysadminctl"),
                    ("/bin/sleep", "sleep"),
                ]
            )
        }

        private func copy(_ name: String, to copy: String, _ tools: [(String, String)]) throws {
            var text = try String(contentsOfFile: scripts + name, encoding: .utf8)
            for (tool, stub) in tools {
                #expect(text.contains(tool))
                text = text.replacingOccurrences(of: tool, with: bin + "/" + stub)
            }
            #expect(text.contains("sudoers=/etc/sudoers.d/dualcontrol"))
            text = text.replacingOccurrences(of: "sudoers=/etc/sudoers.d/dualcontrol", with: "sudoers=" + sudoers)
            try text.write(toFile: root.appendingPathComponent(copy).path, atomically: true, encoding: .utf8)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        private func write(_ name: String, _ body: String) throws {
            let path = bin + "/" + name
            try body.replacingOccurrences(of: "@ROOT@", with: root.path)
                .write(toFile: path, atomically: true, encoding: .utf8)
            chmod(path, 0o755)
        }

        /// Makes a stand-in refuse or report something: `delete`, `create-<Attribute>`, `no-guid` (no GeneratedUID
        /// with a new record), `garble` (reads that do not parse), `member-admin`, `sudo-rights`, `visudo-fails`,
        /// `stuck` (the agent's processes never end), `sysadminctl-deletes`, `chmod-fails`.
        func refuse(_ what: String, _ on: Bool = true) {
            let path = conf + "/" + what
            if on { FileManager.default.createFile(atPath: path, contents: nil) } else { unlink(path) }
        }

        /// Puts a record in place as an earlier run or a person left it. Keys are full dscl attribute names.
        func record(_ attributes: [String: String]) throws {
            let folder = users + "/claude-agent"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            for (key, value) in attributes {
                try value.write(toFile: folder + "/" + key, atomically: true, encoding: .utf8)
            }
        }

        /// The agent's attributes, or `nil` if there is no record.
        func agent() -> [String: String]? {
            let folder = users + "/claude-agent"
            guard let keys = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return nil }
            return Dictionary(
                uniqueKeysWithValues: keys.map {
                    ($0, (try? String(contentsOfFile: folder + "/" + $0, encoding: .utf8)) ?? "")
                }
            )
        }

        /// The dscl calls that changed something, in order.
        func changes() -> [String] {
            let text = (try? String(contentsOfFile: calls, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").map(String.init).filter {
                $0.hasPrefix("-create") || $0.hasPrefix("-delete")
            }
        }

        /// Set up.
        func run() -> SandboxRun? {
            Subprocess.run(["/bin/sh", root.appendingPathComponent("setup.sh").path, owner, home])
        }

        func uninstall() -> SandboxRun? {
            Subprocess.run(["/bin/sh", root.appendingPathComponent("uninstall.sh").path, owner, home])
        }

        /// The user ids the uninstall script ended the processes of.
        func ended() -> String { log("pkill") }
        /// What the uninstall script walked to hand over, and what it handed over.
        func found() -> String { log("find") }
        func chowned() -> String { log("chown") }
        /// What lost its set-user-ID and set-group-ID bits.
        func cleared() -> String { log("chmod") }
        func log(_ name: String) -> String {
            (try? String(contentsOfFile: root.path + "/" + name, encoding: .utf8)) ?? ""
        }

        /// How many times the stand-in pgrep still finds the agent's processes; `stuck` makes it always find them.
        func running(_ count: Int) throws {
            try String(count).write(toFile: conf + "/running", atomically: true, encoding: .utf8)
        }

        /// The work area as Set up and a session leave it: the owner's folders.
        func makeWorkArea() throws {
            try FileManager.default.createDirectory(atPath: agentHome, withIntermediateDirectories: true)
        }

        /// What the stand-in find finds as the agent's (names without spaces), and which of those carry a
        /// set-user-ID or set-group-ID bit until the stand-in chmod clears it.
        func agentItems(_ items: [String], setugid: [String]) throws {
            try items.map { $0 + "\n" }.joined().write(toFile: root.path + "/items", atomically: true, encoding: .utf8)
            try setugid.map { $0 + "\n" }.joined()
                .write(toFile: root.path + "/setugid", atomically: true, encoding: .utf8)
        }

        /// The clearing walk (`-perm +6000`) runs the stand-in chmod on each item with a bit and prints one x per
        /// item, as the script's `-exec printf x` does; any other walk runs the stand-in chown on every item.
        static func findStub(bin: String) -> String {
            #"""
            #!/bin/sh
            echo "$*" >>'@ROOT@/find'
            case " $* " in
            *" -perm +6000 "*) list='@ROOT@/setugid' tool=chmod ;;
            *) list='@ROOT@/items' tool=chown ;;
            esac
            [ -s "$list" ] || exit 0
            status=0
            for item in $(/bin/cat "$list"); do
            	if [ "$tool" = chmod ]; then
            		'\#(bin)/chmod' -h ug-s "$item" || status=1
            		printf x
            	else
            		'\#(bin)/chown' -h owner "$item" || status=1
            	fi
            done
            exit $status
            """#
        }

        /// `chmod-fails` makes it fail.
        static func chmodStub(conf: String) -> String {
            #"""
            #!/bin/sh
            echo "$*" >>'@ROOT@/chmod'
            [ ! -e '\#(conf)/chmod-fails' ] || exit 1
            eval item=\${$#}
            /usr/bin/grep -vxF "$item" '@ROOT@/setugid' >'@ROOT@/setugid.new' || :
            /bin/mv '@ROOT@/setugid.new' '@ROOT@/setugid'
            """#
        }

        /// Logs each item, and whether it still had a set-user-ID or set-group-ID bit when it changed owner.
        static let chownStub = #"""
            #!/bin/sh
            eval item=\${$#}
            if [ -e '@ROOT@/setugid' ] && /usr/bin/grep -qxF "$item" '@ROOT@/setugid'; then
            	echo "$* with setugid" >>'@ROOT@/chown'
            else
            	echo "$*" >>'@ROOT@/chown'
            fi
            """#

        static let pgrep = #"""
            #!/bin/sh
            [ ! -e @ROOT@/conf/stuck ] || exit 0
            n=$(cat @ROOT@/conf/running 2>/dev/null || echo 0)
            [ "$n" -gt 0 ] || exit 1
            echo $((n - 1)) >@ROOT@/conf/running
            """#

        /// Deletes the record only if `sysadminctl-deletes` is set; like the real one, it exits 0 either way.
        static let sysadminctl = #"""
            #!/bin/sh
            echo "$*" >>@ROOT@/sysadminctl
            [ ! -e @ROOT@/conf/sysadminctl-deletes ] || rm -r @ROOT@/users/claude-agent
            exit 0
            """#

        static let dscl = #"""
            #!/bin/sh
            # A stand-in for dscl on the local node: a record is a folder, an attribute a file.
            users=@ROOT@/users
            conf=@ROOT@/conf
            plist=
            [ "$1" != -plist ] || { plist=yes; shift; }
            shift
            op=$1
            path=$2
            node=/Users/
            name=${path#"$node"}
            shift 2
            printf '%s %s %s\n' "$op" "$name" "$*" >>@ROOT@/calls
            key() {
            	case $1 in
            	*:*) printf '%s' "$1" ;;
            	RealName | UserShell | Password | NFSHomeDirectory | UniqueID | PrimaryGroupID | GeneratedUID | AuthenticationAuthority)
            		printf 'dsAttrTypeStandard:%s' "$1" ;;
            	*) printf 'dsAttrTypeNative:%s' "$1" ;;
            	esac
            }
            refused() {
            	printf '<main> %s status: eDSPermissionError\n<dscl_cmd> DS Error: -14120 (eDSPermissionError)\n' "$1" >&2
            	exit 40
            }
            record=$users/$name
            case $op in
            -list)
            	echo "root 0"
            	echo "someone 501"
            	for r in "$users"/*; do
            		[ -e "$r/dsAttrTypeStandard:UniqueID" ] && echo "${r##*/} $(cat "$r/dsAttrTypeStandard:UniqueID")"
            	done
            	exit 0
            	;;
            -read)
            	[ -d "$record" ] || { echo '<dscl_cmd> DS Error: -14136 (eDSRecordNotFound)' >&2; exit 56; }
            	k=$(key "$1")
            	[ ! -e "$conf/garble" ] || { echo '<plist><dict><key>'; exit 0; }
            	echo '<plist version="1.0"><dict>'
            	[ ! -e "$record/$k" ] || printf '<key>%s</key><array><string>%s</string></array>\n' "$k" \
            		"$(sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' "$record/$k")"
            	echo '</dict></plist>'
            	;;
            -create)
            	if [ "$#" -eq 0 ]; then
            		[ ! -e "$conf/create-record" ] || refused attribute
            		[ -d "$record" ] && exit 0
            		mkdir "$record"
            		[ -e "$conf/no-guid" ] || printf 11111111-2222-3333-4444-555555555555 >"$record/dsAttrTypeStandard:GeneratedUID"
            		exit 0
            	fi
            	[ -d "$record" ] || { echo '<dscl_cmd> DS Error: -14136 (eDSRecordNotFound)' >&2; exit 56; }
            	k=$(key "$1")
            	[ ! -e "$conf/create-$1" ] || refused attribute
            	if [ "$1" = GeneratedUID ] && [ -e "$record/dsAttrTypeStandard:UniqueID" ] &&
            		[ -e "$record/dsAttrTypeStandard:PrimaryGroupID" ]; then
            		refused attribute
            	fi
            	printf '%s' "$2" >"$record/$k"
            	;;
            -delete)
            	[ -d "$record" ] || { echo '<dscl_cmd> DS Error: -14136 (eDSRecordNotFound)' >&2; exit 56; }
            	[ ! -e "$conf/delete" ] || refused delete
            	rm -r "$record"
            	;;
            esac
            """#

        /// Fails every check (`visudo-fails`, like a sudoers.d file with the wrong mode) or only the whole check
        /// once the rule is in (`visudo-fails-with-rule`).
        static let visudo = #"""
            #!/bin/sh
            if [ -e @ROOT@/conf/visudo-fails ]; then
            	echo '/private/etc/sudoers.d/other: bad permissions, should be mode 0440'
            	echo '/private/etc/sudoers: parsed OK'
            	exit 1
            fi
            [ "$1" = -cqf ] || [ ! -e @ROOT@/conf/visudo-fails-with-rule ] || [ ! -e @ROOT@/sudoers ]
            """#

        static let id = #"""
            #!/bin/sh
            [ "$*" = -u ] && { echo 0; exit 0; }
            if [ "$*" = "-u claude-agent" ]; then
            	f=@ROOT@/users/claude-agent/dsAttrTypeStandard:UniqueID
            	[ -e "$f" ] && { cat "$f"; echo; exit 0; }
            	exit 1
            fi
            exec /usr/bin/id "$@"
            """#
    }

    private let scripts =
        URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("App/DualControlApp/").path + "/"

    private let standard = "dsAttrTypeStandard:"

    /// What a complete agent record holds.
    private func expectComplete(_ lab: Lab, uid: String = "502") throws {
        let agent = try #require(lab.agent())
        #expect(agent[standard + "UniqueID"] == uid)
        #expect(agent[standard + "PrimaryGroupID"] == "20")
        #expect(agent[standard + "RealName"] == "Claude Agent")
        #expect(agent[standard + "UserShell"] == "/bin/zsh")
        #expect(agent[standard + "Password"] == "*")
        #expect(agent["dsAttrTypeNative:IsHidden"] == "1")
        #expect(agent[standard + "NFSHomeDirectory"] == lab.agentHome)
        #expect(agent[standard + "GeneratedUID"]?.isEmpty == false)
        #expect(agent[standard + "AuthenticationAuthority"] == nil)
    }

    @Test func aFreshMacGetsTheAgentWithoutTouchingItsGeneratedUID() throws {
        let lab = try Lab()
        let result = try #require(lab.run())
        #expect(result.status == 0, "\(result.output)")
        try expectComplete(lab)
        #expect(lab.agent()?[standard + "GeneratedUID"] == "11111111-2222-3333-4444-555555555555")
        let changes = lab.changes()
        #expect(!changes.contains { $0.contains("GeneratedUID") })
        // The home is the last thing set: a record with a home is complete.
        #expect(changes.last?.hasPrefix("-create claude-agent NFSHomeDirectory") == true)
        #expect(result.output.contains("created claude-agent (user id 502), hidden"))
        #expect(
            try String(contentsOfFile: lab.sudoers, encoding: .utf8)
                == "\(lab.owner) ALL=(claude-agent) NOPASSWD: /usr/bin/sandbox-exec\n"
        )
    }

    @Test func aGeneratedUIDIsAddedBeforeTheIdsIfMacOSMadeNone() throws {
        let lab = try Lab()
        lab.refuse("no-guid")
        let result = try #require(lab.run())
        #expect(result.status == 0, "\(result.output)")
        try expectComplete(lab)
        let changes = lab.changes()
        let guid = try #require(changes.firstIndex { $0.contains("GeneratedUID") })
        let uid = try #require(changes.firstIndex { $0.contains("UniqueID") })
        #expect(guid < uid)
    }

    @Test(arguments: [
        "create-UniqueID", "create-PrimaryGroupID", "create-RealName", "create-Password", "create-NFSHomeDirectory",
    ])
    func aFailedStepRemovesTheRecordAgain(_ step: String) throws {
        let lab = try Lab()
        lab.refuse(step)
        let result = try #require(lab.run())
        #expect(result.status == 1)
        #expect(lab.agent() == nil)
        #expect(result.output.contains("removed the unfinished claude-agent again, nothing is left behind"))
        // dscl's two lines become one, inside a sentence.
        #expect(
            result.output.contains(
                "(<main> attribute status: eDSPermissionError <dscl_cmd> DS Error: -14120 (eDSPermissionError))"
            )
        )
        #expect(!FileManager.default.fileExists(atPath: lab.sudoers))
    }

    @Test func aRefusedRollbackIsReportedAndTheNextSetUpFinishesTheRecord() throws {
        let lab = try Lab()
        lab.refuse("create-RealName")
        lab.refuse("delete")
        let first = try #require(lab.run())
        #expect(first.status == 1)
        #expect(lab.agent() != nil)
        #expect(
            first.output.contains(
                "macOS did not let Set up remove the unfinished claude-agent (<main> delete status: eDSPermissionError"
            )
        )
        #expect(first.output.contains("Click Set up again: it finishes it."))

        lab.refuse("create-RealName", false)
        let second = try #require(lab.run())
        #expect(second.status == 0, "\(second.output)")
        #expect(
            second.output.contains(
                "found claude-agent left unfinished by an earlier Set up that stopped (user id 502, no home): finishing it"
            )
        )
        try expectComplete(lab)
    }

    /// What a 1.1.0 Set up left on macOS 26: the ids and the GeneratedUID macOS made, nothing else.
    @Test func theRecordAnOldSetUpLeftIsFinished() throws {
        let lab = try Lab()
        try lab.record([
            standard + "UniqueID": "502", standard + "PrimaryGroupID": "20", standard + "GeneratedUID": "AE067310",
        ])
        let result = try #require(lab.run())
        #expect(result.status == 0, "\(result.output)")
        try expectComplete(lab)
        #expect(lab.agent()?[standard + "GeneratedUID"] == "AE067310")
        #expect(result.output.contains("finishing it"))
    }

    @Test func aFailureWhileFinishingRemovesTheRecord() throws {
        let lab = try Lab()
        try lab.record([
            standard + "UniqueID": "502", standard + "PrimaryGroupID": "20", standard + "GeneratedUID": "AE067310",
        ])
        lab.refuse("create-UserShell")
        let result = try #require(lab.run())
        #expect(result.status == 1)
        #expect(lab.agent() == nil)
    }

    @Test(
        arguments: [
            ([standard + "NFSHomeDirectory": "/Users/claude-agent"], "its home is /Users/claude-agent"),
            ([standard + "AuthenticationAuthority": ";ShadowHash;HASHLIST:<SALTED-SHA512-PBKDF2>"], "has a password"),
            (["dsAttrTypeNative:ShadowHashData": "x"], "has a password"),
            ([standard + "RealName": "Claude"], "has the full name Claude"),
            ([standard + "UniqueID": "400"], "has the system user id 400"),
            ([standard + "PrimaryGroupID": "80"], "its primary group is 80"),
            ([standard + "UserShell": "/bin/bash"], "has the shell /bin/bash"),
        ]
    )
    func aUserAPersonMadeIsNotTouched(_ change: [String: String], _ reason: String) throws {
        let lab = try Lab()
        var attributes = [
            standard + "UniqueID": "502", standard + "PrimaryGroupID": "20", standard + "GeneratedUID": "AE067310",
        ]
        attributes.merge(change) { $1 }
        try lab.record(attributes)
        let result = try #require(lab.run())
        #expect(result.status == 4)
        #expect(result.output.contains("claude-agent already exists and \(reason)"), "\(result.output)")
        #expect(lab.changes().isEmpty)
        #expect(lab.agent() == attributes)
    }

    /// An attribute that cannot be read is not taken for one that is not there.
    @Test func anUnreadableAgentIsNotTouched() throws {
        let lab = try Lab()
        let attributes = [standard + "UniqueID": "502", standard + "PrimaryGroupID": "20"]
        try lab.record(attributes)
        lab.refuse("garble")
        let result = try #require(lab.run())
        #expect(result.status == 1)
        #expect(result.output.contains("could not read NFSHomeDirectory of claude-agent"))
        #expect(lab.changes().isEmpty)
        #expect(lab.agent() == attributes)
    }

    @Test(arguments: ["member-admin", "sudo-rights"])
    func anAgentWithRightsIsNotTouched(_ right: String) throws {
        let lab = try Lab()
        try lab.record([standard + "UniqueID": "502", standard + "PrimaryGroupID": "20"])
        lab.refuse(right)
        let result = try #require(lab.run())
        #expect(result.status == 4)
        #expect(lab.changes().isEmpty)
    }

    @Test func aCompleteAgentIsLeftAsItIs() throws {
        let lab = try Lab()
        try #require(lab.run()?.status == 0)
        let before = lab.agent()
        unlink(lab.calls)
        let result = try #require(lab.run())
        #expect(result.status == 0)
        #expect(result.output.contains("claude-agent exists and is a hidden standard user: left as it is"))
        #expect(lab.changes().isEmpty)
        #expect(lab.agent() == before)
    }

    @Test func aSudoConfigurationThatIsAlreadyBrokenStopsSetUpBeforeAnyChange() throws {
        let lab = try Lab()
        lab.refuse("visudo-fails")
        let result = try #require(lab.run())
        #expect(result.status == 5)
        #expect(lab.agent() == nil)
        #expect(lab.changes().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: lab.sudoers))
        #expect(
            result.output.contains(
                "does not pass visudo -c without Dual Control's rule (/private/etc/sudoers.d/other: bad permissions, "
                    + "should be mode 0440). Nothing was changed."
            )
        )
    }

    @Test func aSudoersFailureAfterCreatingTheAgentRemovesItToo() throws {
        let lab = try Lab()
        lab.refuse("visudo-fails-with-rule")
        let result = try #require(lab.run())
        #expect(result.status == 5)
        #expect(lab.agent() == nil)
        #expect(!FileManager.default.fileExists(atPath: lab.sudoers))
        #expect(result.output.contains("removed the unfinished claude-agent again"))
    }

    @Test func aSudoersFailureLeavesAnAgentThatWasAlreadyThere() throws {
        let lab = try Lab()
        try #require(lab.run()?.status == 0)
        unlink(lab.sudoers)
        lab.refuse("visudo-fails-with-rule")
        let result = try #require(lab.run())
        #expect(result.status == 5)
        try expectComplete(lab)
    }

    // MARK: - Uninstall (D27, D28)

    /// A complete agent from Set up and its sudoers rule.
    private func setUp(_ lab: Lab) throws {
        let result = try #require(lab.run())
        try #require(result.status == 0, "\(result.output)")
        unlink(lab.calls)
    }

    private func split(_ output: String) -> (done: [String], remaining: [String], commands: [String]) {
        UninstallGuide.split(scriptOutput: DisplayText.lines(output))
    }

    @Test func uninstallDeletesTheAgentWhereMacOSLetsIt() throws {
        let lab = try Lab()
        try setUp(lab)
        let result = try #require(lab.uninstall())
        #expect(result.status == 0, "\(result.output)")
        #expect(lab.agent() == nil)
        #expect(!FileManager.default.fileExists(atPath: lab.sudoers))
        #expect(result.output.contains("deleted the user claude-agent (user id 502)"))
        #expect(split(result.output).remaining.isEmpty && split(result.output).commands.isEmpty)
    }

    /// The agent's processes end until none is left, and only then are its files handed over and the user deleted.
    @Test func everyProcessEndsBeforeAnythingIsHandedOverOrDeleted() throws {
        let lab = try Lab()
        try setUp(lab)
        try lab.makeWorkArea()
        try lab.running(2)
        let result = try #require(lab.uninstall())
        #expect(result.status == 0, "\(result.output)")
        #expect(lab.ended() == "-KILL -U 502\n-KILL -U 502\n")
        #expect(lab.agent() == nil)
    }

    @Test func processesThatKeepRunningStopUninstallBeforeAnyHandOverOrDelete() throws {
        let lab = try Lab()
        try setUp(lab)
        try lab.makeWorkArea()
        lab.refuse("stuck")
        let result = try #require(lab.uninstall())
        #expect(result.status == 1)
        #expect(result.output.contains("processes of claude-agent kept running, so it was not deleted"))
        #expect(lab.agent() != nil)
        #expect(lab.found().isEmpty && lab.chowned().isEmpty)
        #expect(lab.changes().isEmpty)
    }

    /// D28, D29: what the agent owns in ~/Developer becomes the owner's, so the owner's steps can take its ACL
    /// entries off and remove the work area: on one volume, links never followed, only the agent's items.
    @Test func theAgentsFilesInDeveloperAreHandedOverBeforeTheUserGoes() throws {
        let lab = try Lab()
        try setUp(lab)
        try lab.makeWorkArea()
        let result = try #require(lab.uninstall())
        #expect(result.status == 0, "\(result.output)")
        let developer = lab.home + "/Developer"
        #expect(
            lab.found()
                == "-x \(developer) -user 502 ( -type f -o -type d ) -perm +6000 -exec \(lab.bin)/chmod -h ug-s {} + "
                + "-exec /usr/bin/printf x ;\n"
                + "-x \(developer) -user 502 -exec \(lab.bin)/chown -h \(lab.owner) {} +\n"
        )
        #expect(result.output.contains("handed what claude-agent owned in \(developer) over to \(lab.owner)"))
        #expect(!result.output.contains("set-user-ID"))
        let handOver = try #require(result.output.range(of: "handed what"))
        let deleted = try #require(result.output.range(of: "deleted the user"))
        #expect(handOver.lowerBound < deleted.lowerBound)
    }

    /// D29b: a chown by root keeps the set-user-ID and set-group-ID bits, so an agent's setuid program would run as
    /// the owner for anyone. They are cleared first, on files and folders, and counted.
    @Test func setUserIDAndSetGroupIDBitsAreClearedBeforeTheHandOver() throws {
        let lab = try Lab()
        try setUp(lab)
        try lab.makeWorkArea()
        let work = lab.home + "/Developer/.dual-control"
        try lab.agentItems(
            [work + "/tool", work + "/shared", work + "/notes"],
            setugid: [work + "/tool", work + "/shared"]
        )
        let result = try #require(lab.uninstall())
        #expect(result.status == 0, "\(result.output)")
        #expect(lab.cleared() == "-h ug-s \(work)/tool\n-h ug-s \(work)/shared\n")
        #expect(lab.chowned() == ["tool", "shared", "notes"].map { "-h owner \(work)/\($0)\n" }.joined())
        let developer = lab.home + "/Developer"
        let cleared = "cleared the set-user-ID and set-group-ID bits on 2 item(s) claude-agent owned in \(developer)"
        let clearedLine = try #require(result.output.range(of: cleared))
        let handOver = try #require(result.output.range(of: "handed what"))
        #expect(clearedLine.lowerBound < handOver.lowerBound)
        #expect(lab.agent() == nil)
    }

    @Test func aClearThatFailsStopsUninstallBeforeAnyHandOverOrDelete() throws {
        let lab = try Lab()
        try setUp(lab)
        try lab.makeWorkArea()
        let work = lab.home + "/Developer/.dual-control"
        try lab.agentItems([work + "/tool"], setugid: [work + "/tool"])
        lab.refuse("chmod-fails")
        let result = try #require(lab.uninstall())
        #expect(result.status == 1)
        #expect(result.output.contains("set-user-ID and set-group-ID bits"))
        #expect(result.output.contains("so nothing was handed over"))
        #expect(lab.chowned().isEmpty)
        #expect(lab.agent() != nil)
        #expect(!lab.changes().contains { $0.hasPrefix("-delete") })
    }

    @Test func aDeveloperFolderThatIsALinkIsNotWalked() throws {
        let lab = try Lab()
        try setUp(lab)
        try FileManager.default.createDirectory(atPath: lab.root.path + "/elsewhere", withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: lab.home + "/Developer")
        #expect(symlink(lab.root.path + "/elsewhere", lab.home + "/Developer") == 0)
        let result = try #require(lab.uninstall())
        #expect(result.status == 0, "\(result.output)")
        #expect(lab.found().isEmpty)
        #expect(result.output.contains("is not a plain folder of \(lab.owner)'s, so nothing in it was handed over"))
    }

    /// With the agent already deleted, only the work area is walked, and not through a link.
    @Test func aWorkAreaThatIsALinkIsNotWalked() throws {
        let lab = try Lab()
        try FileManager.default.createDirectory(atPath: lab.home + "/Developer", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: lab.root.path + "/elsewhere", withIntermediateDirectories: true)
        #expect(symlink(lab.root.path + "/elsewhere", lab.home + "/Developer/.dual-control") == 0)
        let result = try #require(lab.uninstall())
        #expect(result.status == 0, "\(result.output)")
        #expect(lab.found().isEmpty)
        #expect(result.output.contains("is not a plain folder of \(lab.owner)'s, so nothing in it was handed over"))
    }

    /// An earlier Uninstall deleted the agent but stopped before the owner's step: what the deleted user owned is
    /// handed over now.
    @Test func filesOfAnAlreadyDeletedAgentAreHandedOver() throws {
        let lab = try Lab()
        try lab.makeWorkArea()
        let work = lab.home + "/Developer/.dual-control"
        try lab.agentItems([work + "/tool"], setugid: [work + "/tool"])
        let result = try #require(lab.uninstall())
        #expect(result.status == 0, "\(result.output)")
        #expect(lab.found().contains(" -nouser -exec "))
        #expect(lab.found().contains(" -nouser ( -type f -o -type d ) -perm +6000 -exec "))
        #expect(lab.cleared() == "-h ug-s \(work)/tool\n")
        #expect(lab.chowned() == "-h owner \(work)/tool\n")
        #expect(result.output.contains("bits on 1 item(s) claude-agent owned in \(work)"))
    }

    /// macOS 26: the admin prompt may not delete a user (dscl, and sysadminctl is tried too). The user stays
    /// hidden, the rest of Uninstall goes on, and the owner gets the one Terminal command left.
    @Test func aRefusedDeleteKeepsTheAgentHiddenAndGivesTheTerminalCommand() throws {
        let lab = try Lab()
        try setUp(lab)
        lab.refuse("delete")
        let result = try #require(lab.uninstall())
        #expect(result.status == 0, "\(result.output)")
        #expect(!FileManager.default.fileExists(atPath: lab.sudoers))
        let agent = try #require(lab.agent())
        #expect(agent["dsAttrTypeNative:IsHidden"] == "1")
        #expect(agent[standard + "NFSHomeDirectory"] == lab.agentHome)
        #expect(lab.changes() == ["-delete claude-agent "])
        #expect(lab.log("sysadminctl") == "-deleteUser claude-agent -keepHome\n")
        #expect(
            result.output.contains(
                "macOS did not let Uninstall delete claude-agent (<main> delete status: eDSPermissionError "
                    + "<dscl_cmd> DS Error: -14120 (eDSPermissionError)). It stays hidden from the login window."
            )
        )
        let parts = split(result.output)
        #expect(
            parts.remaining == [
                "delete the user claude-agent in Terminal (in Applications > Utilities) with the command below. It "
                    + "removes only that user, which Set up made, and asks for your password; if Uninstall had to "
                    + "keep the emptied work area for that user, it then removes that folder with rmdir. Until then "
                    + "it cannot log in or act: it has no password and no sudo rule."
            ]
        )
        #expect(parts.commands == [UninstallGuide.deleteAgentCommand])
        #expect(!result.output.contains("System Settings"))
    }

    /// Where sysadminctl may delete the user and dscl may not, it does.
    @Test func sysadminctlDeletesTheAgentWhereDsclMayNot() throws {
        let lab = try Lab()
        try setUp(lab)
        lab.refuse("delete")
        lab.refuse("sysadminctl-deletes")
        let result = try #require(lab.uninstall())
        #expect(result.status == 0, "\(result.output)")
        #expect(lab.agent() == nil)
        #expect(result.output.contains("deleted the user claude-agent (user id 502) with sysadminctl"))
        #expect(split(result.output).commands.isEmpty)
    }

    @Test(arguments: [
        (standard + "AuthenticationAuthority", ";ShadowHash;HASHLIST:<SALTED-SHA512-PBKDF2>"),
        ("dsAttrTypeNative:ShadowHashData", "x"),
    ])
    func aLeftAgentWithAPasswordIsNotCalledHarmless(_ key: String, _ value: String) throws {
        let lab = try Lab()
        try setUp(lab)
        try lab.record([key: value])
        lab.refuse("delete")
        let result = try #require(lab.uninstall())
        #expect(result.status == 0, "\(result.output)")
        let step = try #require(split(result.output).remaining.first)
        #expect(step.hasSuffix("It has no sudo rule, but it may have a password: run the command now."))
        #expect(!step.contains("cannot log in"))
    }

    /// D28, item 7: what a refused Uninstall leaves before the owner runs the command (a hidden agent with our home,
    /// no password, no sudoers rule, its home folder gone) is set up again as it is: no dead end.
    @Test func setUpAfterARefusedUninstallTakesTheAgentOverAsItIs() throws {
        let lab = try Lab()
        try setUp(lab)
        try lab.makeWorkArea()
        lab.refuse("delete")
        try #require(lab.uninstall()?.status == 0)
        // The owner's step removed the work area, the agent's home with it.
        try FileManager.default.removeItem(atPath: lab.home + "/Developer/.dual-control")
        unlink(lab.calls)
        lab.refuse("delete", false)
        let result = try #require(lab.run())
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("claude-agent exists and is a hidden standard user: left as it is"))
        #expect(result.output.contains("installed the sudoers rule"))
        #expect(lab.changes().isEmpty)
        try expectComplete(lab)
        #expect(FileManager.default.fileExists(atPath: lab.sudoers))
    }

    /// A 1.1.1 Uninstall showed the agent in System Settings; Set up hides it again.
    @Test func setUpHidesAnAgentAnOlderUninstallShowed() throws {
        let lab = try Lab()
        try setUp(lab)
        try lab.record(["dsAttrTypeNative:IsHidden": "0"])
        unlink(lab.sudoers)
        let result = try #require(lab.run())
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("hid claude-agent from the login window"))
        #expect(lab.changes() == ["-create claude-agent IsHidden 1"])
        try expectComplete(lab)
    }

    @Test func uninstallWithNoAgentChangesNothing() throws {
        let lab = try Lab()
        let result = try #require(lab.uninstall())
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("there is no user claude-agent: nothing to remove"))
        #expect(lab.changes().isEmpty)
        #expect(lab.ended().isEmpty)
        #expect(lab.found().isEmpty)
    }
#endif
