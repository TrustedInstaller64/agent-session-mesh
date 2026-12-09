import Darwin
import Foundation

public final class MCPServer {
    public enum Framing {
        case ndjson
        case contentLength
    }

    private static let maxContentLength = 16 * 1024 * 1024
    private static let maxHeaderLineBytes = 64 * 1024

    public let binaryPath: String
    public let runner: ForkFixRunner
    public let rosterURL: URL
    public let environment: [String: String]
    public let brainRoots: [URL]

    public init(
        binaryPath: String = AppPaths.installedBinaryURL.path,
        runner: ForkFixRunner = ForkFixRunner(),
        rosterURL: URL = AppPaths.rosterFileURL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        brainRoots: [URL] = AppPaths.brainRoots
    ) {
        self.binaryPath = binaryPath
        self.runner = runner
        self.rosterURL = rosterURL
        self.environment = environment
        self.brainRoots = brainRoots
    }

    public func serveStdio() {
        ConversationAPI.EndpointConfig.persistIfPresent(from: environment)
        _ = signal(SIGPIPE, SIG_IGN)
        var framing: Framing = .ndjson
        while let (message, detected) = readNextMessage(defaultFraming: framing) {
            framing = detected
            guard let response = handleMessage(message) else { continue }
            writeMessage(response, framing: framing)
        }
    }

    public func handleMessage(_ message: [String: Any]) -> [String: Any]? {
        let method = (message["method"] as? String) ?? ""
        guard let reqId = message["id"] else {
            return nil
        }
        let params = (message["params"] as? [String: Any]) ?? [:]
        let isNoop = environment["AGY_CODE_REVIEW_NO_MCP"] == "1"

        switch method {
        case "initialize":
            let proto = (params["protocolVersion"] as? String) ?? "2025-03-26"
            return okResponse(id: reqId, result: [
                "protocolVersion": proto,
                "capabilities": isNoop ? [:] : ["tools": ["listChanged": false]],
                "serverInfo": [
                    "name": isNoop ? "agy-session-mesh-noop" : "agy-session-mesh",
                    "version": "2.0.0"
                ]
            ])
        case "ping":
            return okResponse(id: reqId, result: [:])
        case "resources/list":
            return okResponse(id: reqId, result: ["resources": []])
        case "prompts/list":
            return okResponse(id: reqId, result: ["prompts": []])
        case "tools/list":
            return okResponse(id: reqId, result: ["tools": isNoop ? [] : MCPTools.definitions])
        case "tools/call":
            if isNoop {
                return toolResult(id: reqId, text: "MCP disabled in code-review sandbox", isError: true)
            }
            let toolName = (params["name"] as? String) ?? ""
            let args = (params["arguments"] as? [String: Any]) ?? [:]
            let outcome = MCPTools.execute(
                name: toolName,
                arguments: args,
                server: self
            )
            return toolResult(id: reqId, text: outcome.text, isError: outcome.isError)
        default:
            return errorResponse(id: reqId, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func readNextMessage(defaultFraming: Framing) -> ([String: Any], Framing)? {
        while let firstLine = readLineBytes() {
            let trimmed = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed.lowercased().hasPrefix("content-length:") {
                let lenStr = trimmed.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                guard let contentLength = Int(lenStr),
                      contentLength > 0,
                      contentLength <= Self.maxContentLength else { continue }
                while let hdr = readLineBytes() {
                    if hdr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { break }
                }
                guard let body = readExactBytes(count: contentLength),
                      let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                    continue
                }
                return (obj, .contentLength)
            }
            guard let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            return (obj, defaultFraming == .contentLength ? .ndjson : defaultFraming)
        }
        return nil
    }

    private func readLineBytes() -> String? {
        var bytes: [UInt8] = []
        var ch: UInt8 = 0
        while true {
            let n = Darwin.read(STDIN_FILENO, &ch, 1)
            if n < 0 {
                if errno == EINTR { continue }
                return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
            }
            if n == 0 {
                return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
            }
            if ch == 0x0A { break }
            if bytes.count < Self.maxHeaderLineBytes {
                bytes.append(ch)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func readExactBytes(count: Int) -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let n = data.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.read(STDIN_FILENO, base.advanced(by: offset), count - offset)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            offset += n
        }
        return data
    }

    private func writeMessage(_ obj: [String: Any], framing: Framing) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        switch framing {
        case .ndjson:
            var out = data
            out.append(0x0A)
            writeAllStdout(out)
        case .contentLength:
            let header = "Content-Length: \(data.count)\r\n\r\n"
            writeAllStdout(Data(header.utf8))
            writeAllStdout(data)
        }
    }

    private func writeAllStdout(_ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(STDOUT_FILENO, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return
                }
                written += n
            }
        }
    }

    private func okResponse(id: Any, result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private func errorResponse(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private func toolResult(id: Any, text: String, isError: Bool) -> [String: Any] {
        okResponse(id: id, result: [
            "content": [["type": "text", "text": text]],
            "isError": isError
        ])
    }
}
