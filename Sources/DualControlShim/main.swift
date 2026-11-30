// dualcontrol-shim: launched by the MCP client (Claude Desktop) over stdio. Lists tools from Core and forwards every
// call to the running app over the local socket. No other behaviour, except `dualcontrol-shim doctor` (D16), which
// the owner runs in a terminal for read-only setup checks, and `dualcontrol-shim uninstall <step>` (D19), which
// tools/uninstall.sh runs.
#if canImport(MCP) && canImport(Darwin)
    import DualControlIPC
    import Foundation

    switch ShimMode(arguments: CommandLine.arguments) {
    case .doctor: exit(DoctorCommand.run())
    case .uninstall(let step): exit(UninstallCommand.run(step))
    case .mcp: break
    }
    do {
        // The app this shim sits in decides which build's socket it talks to.
        let directory = try RunDirectory.forShim(executable: try ownExecutable())
        try await MCPFrontEnd.run(forwarder: Forwarder(client: IPCClient(directory: directory)))
    } catch {
        log("stopped: \(error)")
        exit(1)
    }
#else
    import Foundation

    FileHandle.standardError.write(Data("dualcontrol-shim runs on macOS only\n".utf8))
    exit(1)
#endif
