import Foundation
import Testing

@testable import DualControlCore

/// D19: Uninstall takes only `mcpServers.dual-control` out of Claude Desktop's config, and keeps every other byte.

private func servers(_ text: String) throws -> [String: Any] {
    let object = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    return try #require(object["mcpServers"] as? [String: Any])
}

@Test func aMiddleEntryGoesWithItsComma() throws {
    let text = """
        {
          "mcpServers": {
            "a": {"command": "/a"},
            "dual-control": {
              "command": "/Applications/DualControl.app/Contents/Helpers/dualcontrol-shim",
              "args": []
            },
            "b": {"command": "/b"}
          },
          "theme": "dark"
        }

        """
    let edit = try ClaudeDesktopConfig.disconnect(text)
    #expect(edit.changes && edit.needsRestart)
    #expect(
        edit.updated == """
            {
              "mcpServers": {
                "a": {"command": "/a"},
                "b": {"command": "/b"}
              },
              "theme": "dark"
            }

            """
    )
    #expect(edit.before == .pointsElsewhere("/Applications/DualControl.app/Contents/Helpers/dualcontrol-shim"))
    #expect(edit.diff.allSatisfy { $0.hasPrefix("- ") })
    #expect(edit.diff.contains { $0.contains("dualcontrol-shim") })
    #expect(!edit.diff.contains { $0.contains("/a") || $0.contains("/b") })
}

@Test func theFirstEntryGoes() throws {
    let text = #"{"mcpServers": {"dual-control": {"command": "/x"}, "b": {"command": "/b"}}}"#
    let edit = try ClaudeDesktopConfig.disconnect(text)
    #expect(edit.updated == #"{"mcpServers": {"b": {"command": "/b"}}}"#)
    #expect(try servers(edit.updated).keys.sorted() == ["b"])
}

@Test func theLastEntryTakesThePrecedingComma() throws {
    let text = "{\n  \"mcpServers\": {\n    \"b\": {},\n    \"dual-control\": {\"command\": \"/x\"}\n  }\n}\n"
    let edit = try ClaudeDesktopConfig.disconnect(text)
    #expect(edit.updated == "{\n  \"mcpServers\": {\n    \"b\": {}\n  }\n}\n")
}

@Test func theOnlyEntryLeavesAnEmptyServersObject() throws {
    let text = "{\n  \"mcpServers\": {\n    \"dual-control\": {\"command\": \"/x\", \"args\": []}\n  }\n}\n"
    let edit = try ClaudeDesktopConfig.disconnect(text)
    #expect(edit.updated == "{\n  \"mcpServers\": {}\n}\n")
    #expect(try servers(edit.updated).isEmpty)
}

@Test(arguments: [nil, "", "{}", #"{"mcpServers": {}}"#, #"{"mcpServers": {"b": {}}}"#, #"{"dual-control": {}}"#])
func nothingToTakeOutIsNoChange(_ text: String?) throws {
    let edit = try ClaudeDesktopConfig.disconnect(text)
    #expect(!edit.changes && !edit.needsRestart)
    #expect(edit.updated == (text ?? ""))
    #expect(edit.before == .missing)
    #expect(edit.diff.isEmpty)
}

@Test func anyCommandIsTakenOut() throws {
    // An old ~/.local/bin shim or a non-object entry is still Dual Control's entry.
    for value in [#"{"command": "/Users/x/.local/bin/dualcontrol-shim"}"#, "42", "null"] {
        let edit = try ClaudeDesktopConfig.disconnect(#"{"mcpServers": {"dual-control": \#(value)}}"#)
        #expect(edit.changes)
        #expect(edit.updated == #"{"mcpServers": {}}"#)
    }
}

@Test func anAmbiguousOrBrokenFileIsRefused() {
    #expect(throws: ClaudeDesktopConfig.Error.duplicateKey("dual-control")) {
        try ClaudeDesktopConfig.disconnect(#"{"mcpServers": {"dual-control": {}, "dual-control": {}}}"#)
    }
    #expect(throws: ClaudeDesktopConfig.Error.duplicateKey("mcpServers")) {
        try ClaudeDesktopConfig.disconnect(#"{"mcpServers": {}, "mcpServers": {"dual-control": {}}}"#)
    }
    #expect(throws: ClaudeDesktopConfig.Error.notJSON) {
        try ClaudeDesktopConfig.disconnect(#"{"mcpServers": {"dual-control": {},}}"#)
    }
    #expect(throws: ClaudeDesktopConfig.Error.notAnObject) { try ClaudeDesktopConfig.disconnect("[]") }
    #expect(throws: ClaudeDesktopConfig.Error.serversNotAnObject) {
        try ClaudeDesktopConfig.disconnect(#"{"mcpServers": []}"#)
    }
}

@Test func connectThenDisconnectGivesTheFileBack() throws {
    let shim = "/Applications/DualControl.app/Contents/Helpers/dualcontrol-shim"
    for text in [
        "{\n  \"mcpServers\": {\n    \"b\": {\"command\": \"/b\"}\n  },\n  \"x\": 1\n}\n",
        "{\n  \"x\": 1\n}\n",
        #"{"mcpServers": {"b": {}, "c": {}}}"#,
    ] {
        let connected = try ClaudeDesktopConfig.connect(text, shim: shim).updated
        let back = try ClaudeDesktopConfig.disconnect(connected).updated
        let original = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary)
        let after = try #require(JSONSerialization.jsonObject(with: Data(back.utf8)) as? NSDictionary)
        if original["mcpServers"] != nil {
            #expect(back == text)
        } else {
            // Connect added "mcpServers"; disconnect leaves it, empty, and nothing else changes.
            #expect(after["mcpServers"] as? NSDictionary == [:])
            #expect(after["x"] as? Int == 1)
        }
    }
}
