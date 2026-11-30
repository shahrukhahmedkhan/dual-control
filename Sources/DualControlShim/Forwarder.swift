#if canImport(Darwin)
    import DualControlCore
    import DualControlIPC
    import Foundation

    /// Sends every tool call to the app and turns any failure into a tool error. Knows nothing about MCP.
    struct Forwarder: Sendable {
        var client: IPCClient

        func call(tool: String, arguments: [String: JSONValue]) async -> ToolResult {
            let request = IPCRequest(id: UUID().uuidString, tool: tool, arguments: arguments)
            do {
                let response = try await client.send(request)
                if let result = response.result { return result }
                let message = response.failure?.message ?? "no result"
                return ToolResult(text: "Dual Control rejected the call: \(message)", isError: true)
            } catch IPCError.appNotRunning {
                return .appNotRunning
            } catch is CancellationError {
                return ToolResult(text: "The call was cancelled.", isError: true)
            } catch {
                log("call to \(tool) failed: \(error)")
                return ToolResult(text: "Could not reach the Dual Control app: \(error)", isError: true)
            }
        }
    }

    /// The path the kernel started this process from, as dyld reports it (not `argv[0]`, which the caller picks).
    func ownExecutable() throws -> String {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buffer, &size) == 0 else {
            throw IPCError.system("executable path", ENAMETOOLONG)
        }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Logs go to stderr; stdout carries MCP only.
    func log(_ message: String) {
        FileHandle.standardError.write(Data("dualcontrol-shim: \(message)\n".utf8))
    }
#endif
