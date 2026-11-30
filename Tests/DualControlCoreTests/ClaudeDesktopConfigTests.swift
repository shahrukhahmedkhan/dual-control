import Foundation
import Testing

@testable import DualControlCore

private let shim = "/Applications/DualControl.app/Contents/Helpers/dualcontrol-shim"

private func parsed(_ text: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
}

/// The entry the writer puts in, as Foundation reads it back.
private func entry(_ text: String) throws -> [String: Any] {
    let servers = try #require(try parsed(text)["mcpServers"] as? [String: Any])
    return try #require(servers["dual-control"] as? [String: Any])
}

private func expectOurEntry(_ text: String) throws {
    let entry = try entry(text)
    #expect(entry["command"] as? String == shim)
    #expect((entry["args"] as? [Any])?.isEmpty == true)
    #expect(entry.count == 2)
}

/// Everything outside the replaced range is the original, byte for byte.
private func expectOnlyTheEditChanged(_ edit: ClaudeDesktopConfig.Edit) {
    let original = Array(edit.original.utf8)
    let updated = Array(edit.updated.utf8)
    #expect(updated.prefix(edit.range.lowerBound).elementsEqual(original.prefix(edit.range.lowerBound)))
    #expect(updated.suffix(original.count - edit.range.upperBound).elementsEqual(original[edit.range.upperBound...]))
    #expect(updated.count == original.count - edit.range.count + edit.replacement.utf8.count)
}

private let claudeStyle = """
    {
      "mcpServers": {
        "other": {
          "command": "/usr/local/bin/other",
          "args": ["--flag"],
          "env": {
            "API_KEY": "sk-secret-value"
          }
        }
      },
      "globalShortcut": "Cmd+Space"
    }

    """

@Test func aMissingFileGetsJustOurEntry() throws {
    let edit = try ClaudeDesktopConfig.connect(nil, shim: shim)
    #expect(edit.before == .missing)
    #expect(edit.changes)
    #expect(edit.needsRestart)
    try expectOurEntry(edit.updated)
    #expect(try parsed(edit.updated).count == 1)
    #expect(edit.updated.hasSuffix("}\n"))
}

@Test(arguments: ["", "  \n", "\n\n"])
func anEmptyFileIsTreatedAsMissing(_ text: String) throws {
    let edit = try ClaudeDesktopConfig.connect(text, shim: shim)
    #expect(edit.before == .missing)
    try expectOurEntry(edit.updated)
}

@Test func anotherServerAndEveryOtherByteAreKept() throws {
    let edit = try ClaudeDesktopConfig.connect(claudeStyle, shim: shim)
    #expect(edit.before == .missing)
    #expect(edit.changes)
    try expectOurEntry(edit.updated)
    expectOnlyTheEditChanged(edit)
    // Inserted ahead of the first server, so no existing line changes.
    let removed = edit.diff.filter { $0.hasPrefix("-") }
    #expect(removed.isEmpty)
    #expect(
        edit.updated.contains(
            "\n    \"dual-control\": {\n      \"command\": \"\(shim)\",\n      \"args\": []\n    },\n    \"other\": {"
        )
    )
    let other = try #require((try parsed(edit.updated)["mcpServers"] as? [String: Any])?["other"] as? [String: Any])
    #expect((other["env"] as? [String: String])?["API_KEY"] == "sk-secret-value")
    #expect(try parsed(edit.updated)["globalShortcut"] as? String == "Cmd+Space")
}

@Test func theDiffNeverShowsOtherServers() throws {
    let edit = try ClaudeDesktopConfig.connect(claudeStyle, shim: shim)
    #expect(!edit.diff.isEmpty)
    #expect(edit.diff.allSatisfy { $0.hasPrefix("+") || $0.hasPrefix("-") })
    #expect(!edit.diff.joined().contains("sk-secret"))
    #expect(!edit.diff.joined().contains("other"))
    let replaced = try ClaudeDesktopConfig.connect(
        #"{"mcpServers": {"a": {"env": {"K": "sk-secret"}}, "dual-control": {"command": "/old"}}}"#,
        shim: shim
    )
    #expect(!replaced.diff.joined().contains("sk-secret"))
    #expect(replaced.diff.contains { $0.hasPrefix("-") && $0.contains("/old") })
    #expect(replaced.diff.contains { $0.hasPrefix("+") && $0.contains(shim) })
}

@Test func anOldPathIsReplacedInPlace() throws {
    let old = """
        {
          "mcpServers": {
            "dual-control": {
              "command": "/Users/x/.local/bin/dualcontrol-shim",
              "args": []
            },
            "other": { "command": "o" }
          }
        }
        """
    let edit = try ClaudeDesktopConfig.connect(old, shim: shim)
    #expect(edit.before == .pointsElsewhere("/Users/x/.local/bin/dualcontrol-shim"))
    #expect(edit.changes)
    #expect(edit.needsRestart)
    try expectOurEntry(edit.updated)
    expectOnlyTheEditChanged(edit)
    #expect(edit.updated.contains(#""other": { "command": "o" }"#))
    #expect(!edit.updated.contains(".local/bin"))
}

@Test func anEntryWithExtrasIsReplacedWhole() throws {
    let old = #"{"mcpServers": {"dual-control": {"command": "\#(shim)", "args": ["x"], "env": {"A": "b"}}}}"#
    let edit = try ClaudeDesktopConfig.connect(old, shim: shim)
    #expect(edit.before == .differs)
    #expect(edit.changes)
    #expect(edit.needsRestart)
    try expectOurEntry(edit.updated)
}

@Test func alreadyConnectedChangesNothing() throws {
    let first = try ClaudeDesktopConfig.connect(claudeStyle, shim: shim)
    let again = try ClaudeDesktopConfig.connect(first.updated, shim: shim)
    #expect(again.before == .connected)
    #expect(!again.changes)
    #expect(!again.needsRestart)
    #expect(again.updated == first.updated)
    #expect(again.diff.isEmpty)
    // Spacing and key order do not matter.
    let compact = #"{"mcpServers":{"dual-control":{"args":[],"command":"\#(shim)"}}}"#
    #expect(try ClaudeDesktopConfig.connect(compact, shim: shim).before == .connected)
}

@Test func aSingleLineFileStaysValid() throws {
    let text = #"{"mcpServers":{"a":{"command":"x"}},"b":[1,2.5e3,true,false,null,"\u00e9\n"]}"#
    let edit = try ClaudeDesktopConfig.connect(text, shim: shim)
    try expectOurEntry(edit.updated)
    expectOnlyTheEditChanged(edit)
    #expect(try parsed(edit.updated)["b"] as? [Any] != nil)
}

@Test(arguments: ["{}", "{ }", "{\n}\n", #"{"mcpServers": {}}"#, "{\"mcpServers\": {\n  }\n}"])
func emptyObjectsGetTheEntry(_ text: String) throws {
    let edit = try ClaudeDesktopConfig.connect(text, shim: shim)
    try expectOurEntry(edit.updated)
    expectOnlyTheEditChanged(edit)
}

@Test func noServersYetAddsTheServersObjectFirst() throws {
    let text = "{\n  \"globalShortcut\": \"x\"\n}\n"
    let edit = try ClaudeDesktopConfig.connect(text, shim: shim)
    try expectOurEntry(edit.updated)
    expectOnlyTheEditChanged(edit)
    #expect(edit.updated.hasPrefix("{\n  \"mcpServers\": {\n    \"dual-control\": {\n"))
    #expect(try parsed(edit.updated)["globalShortcut"] as? String == "x")
}

@Test func escapedKeysAreRecognised() throws {
    // "dual\u002dcontrol" is the same key; it must be replaced, never duplicated.
    let text = #"{"mcp\u0053ervers": {"dual\u002dcontrol": {"command": "/old"}}}"#
    let edit = try ClaudeDesktopConfig.connect(text, shim: shim)
    #expect(edit.before == .pointsElsewhere("/old"))
    try expectOurEntry(edit.updated)
    #expect(!edit.updated.contains("/old"))
}

@Test func oddPathsAreEscapedAsJSON() throws {
    let odd = #"/Users/al "b"\c/DualControl.app/Contents/Helpers/dualcontrol-shim"#
    let edit = try ClaudeDesktopConfig.connect(nil, shim: odd)
    let entry = try entry(edit.updated)
    #expect(entry["command"] as? String == odd)
}

@Test(
    arguments: [
        "{", "[]", "\"x\"", "null", "{\"a\": }", "{\"a\": 1,}", "{\"a\" 1}", "{\"a\": 01}", "{\"a\": tru}",
        "{\"a\": \"\u{01}\"}", "{\"a\": \"\\x\"}", "{} {}", "{\"a\": 1} x", "\u{FEFF}{}", "{\"a\": \"\\ud800\"}",
        "{'a': 1}", "{\"a\": [1, 2}", "{\"a\": NaN}", "// c\n{}",
    ]
)
func whatDoesNotParseIsRefused(_ text: String) {
    #expect(throws: ClaudeDesktopConfig.Error.self) { try ClaudeDesktopConfig.connect(text, shim: shim) }
}

@Test func deepNestingIsRefused() {
    let deep = "{\"a\": " + String(repeating: "[", count: 600) + String(repeating: "]", count: 600) + "}"
    #expect(throws: ClaudeDesktopConfig.Error.notJSON) { try ClaudeDesktopConfig.connect(deep, shim: shim) }
}

@Test(
    arguments: [
        (#"{"mcpServers": [], "x": 1}"#, ClaudeDesktopConfig.Error.serversNotAnObject),
        (#"{"mcpServers": "x"}"#, .serversNotAnObject),
        (#"{"mcpServers": {}, "mcpServers": {}}"#, .duplicateKey("mcpServers")),
        (#"{"mcpServers": {"dual-control": {}, "dual-control": {}}}"#, .duplicateKey("dual-control")),
    ]
)
func ambiguousFilesAreRefused(_ text: String, _ error: ClaudeDesktopConfig.Error) {
    #expect(throws: error) { try ClaudeDesktopConfig.connect(text, shim: shim) }
}

@Test func theShimPathMustBeAbsolute() {
    #expect(throws: ClaudeDesktopConfig.Error.badShimPath) { try ClaudeDesktopConfig.connect(nil, shim: "shim") }
    #expect(throws: ClaudeDesktopConfig.Error.badShimPath) { try ClaudeDesktopConfig.connect(nil, shim: "/a\0b") }
}

@Test func stateIsReadWithoutWriting() throws {
    #expect(try ClaudeDesktopConfig.state(of: nil, shim: shim) == .missing)
    #expect(try ClaudeDesktopConfig.state(of: claudeStyle, shim: shim) == .missing)
    let connected = try ClaudeDesktopConfig.connect(claudeStyle, shim: shim).updated
    #expect(try ClaudeDesktopConfig.state(of: connected, shim: shim) == .connected)
    #expect(try ClaudeDesktopConfig.state(of: connected, shim: "/elsewhere/shim") == .pointsElsewhere(shim))
}

@Test func theConfigFileIsInClaudesSupportFolder() {
    #expect(
        ClaudeDesktopConfig.path(home: "/Users/alex")
            == "/Users/alex/Library/Application Support/Claude/claude_desktop_config.json"
    )
    let utc = try? #require(TimeZone(identifier: "UTC"))
    #expect(
        ClaudeDesktopConfig.backupName(date: Date(timeIntervalSince1970: 0), timeZone: utc ?? .current)
            == "claude_desktop_config.json.bak-1970-01-01"
    )
}
