#if canImport(MCP) && canImport(Darwin)
    import Testing

    @testable import DualControlShim

    /// Claude Desktop starts the shim with no arguments; only `doctor` alone, or one exact `uninstall` step, switches
    /// away from MCP.
    @Test(
        arguments: [
            ([String](), ShimMode.mcp), (["shim"], .mcp), (["shim", "doctor"], .doctor), (["shim", "--doctor"], .mcp),
            (["shim", "doctor", "x"], .mcp), (["shim", "Doctor"], .mcp), (["shim", ""], .mcp),
            (["shim", "uninstall", "plan"], .uninstall(.plan(keepLogs: true))),
            (["shim", "uninstall", "plan", "--delete-logs"], .uninstall(.plan(keepLogs: false))),
            (["shim", "uninstall", "agent-files"], .uninstall(.agentFiles)),
            (["shim", "uninstall", "acls"], .uninstall(.acls)),
            (["shim", "uninstall", "finish", "--keep-logs"], .uninstall(.finish(keepLogs: true))),
            (["shim", "uninstall", "finish", "--delete-logs"], .uninstall(.finish(keepLogs: false))),
            // finish must say what happens to the logs; anything else is MCP, as before.
            (["shim", "uninstall", "finish"], .mcp), (["shim", "uninstall"], .mcp), (["shim", "uninstall", "x"], .mcp),
            (["shim", "uninstall", "acls", "--keep-logs"], .mcp), (["shim", "Uninstall", "plan"], .mcp),
        ]
    )
    func onlyExactCommandsLeaveMCP(_ arguments: [String], _ mode: ShimMode) {
        #expect(ShimMode(arguments: arguments) == mode)
    }
#endif
