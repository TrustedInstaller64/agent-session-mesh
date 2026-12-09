import Darwin
import Foundation

public struct AgyExecutionResult {
    public let exitCode: Int32
    public let conversationId: String?
    public let responseText: String
    public let rawTail: String
}

public enum AgyStreamParser {
    private static let maxLineBytes = 4 * 1024 * 1024
    private static let maxStepTextChars = 256 * 1024

    public static func runStreaming(
        executable: String,
        arguments: [String],
        in directory: String,
        environment: [String: String],
        stdinData: Data? = nil,
        timeout: TimeInterval = 900,
        idleTimeout: TimeInterval? = nil,
        onConversationId: ((String) -> Void)? = nil,
        onProgress: ((String) -> Void)? = nil,
        shouldCancel: (() -> Bool)? = nil,
        onProcessSpawned: ((Int32) -> Void)? = nil
    ) -> AgyExecutionResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        process.environment = environment

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let stdinPipe = stdinData != nil ? Pipe() : nil
        process.standardInput = stdinPipe ?? FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return AgyExecutionResult(exitCode: -1, conversationId: nil, responseText: "", rawTail: "启动 agy 失败: \(error.localizedDescription)")
        }
        onProcessSpawned?(process.processIdentifier)

        if let stdinPipe, let stdinData {
            let writer = Thread {
                try? stdinPipe.fileHandleForWriting.write(contentsOf: stdinData)
                try? stdinPipe.fileHandleForWriting.close()
            }
            writer.start()
        }

        let doneFlag = AtomicFlag()
        let reasonBox = AtomicString()
        let lastActiveBox = AtomicTime(Date())
        let watchdog = Thread {
            let deadline = Date().addingTimeInterval(max(5.0, timeout))
            while !doneFlag.value && process.isRunning {
                if let shouldCancel, shouldCancel() {
                    reasonBox.value = "任务已取消"
                    terminateProcess(process)
                    break
                }
                let now = Date()
                if now >= deadline {
                    reasonBox.value = "执行超时（>\(Int(timeout))s）"
                    terminateProcess(process)
                    break
                }
                if let idleTimeout, idleTimeout > 0,
                   now.timeIntervalSince(lastActiveBox.value) >= idleTimeout {
                    reasonBox.value = "执行空闲超时（>\(Int(idleTimeout))s 无流式输出）"
                    terminateProcess(process)
                    break
                }
                usleep(250_000)
            }
        }
        watchdog.start()

        let reader = pipe.fileHandleForReading
        var buffer = Data()
        var conversationId: String?
        var finalResponse = ""
        var stepBufs: [Int: String] = [:]
        var rawLines: [String] = []

        func recordCid(_ candidate: String?) {
            guard conversationId == nil, let cid = candidate, !cid.isEmpty else { return }
            conversationId = cid
            onConversationId?(cid)
        }

        func handleLine(_ line: String) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            guard let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                rawLines.append(Redaction.truncate(trimmed, to: 400))
                if rawLines.count > 24 { rawLines.removeFirst() }
                return
            }
            recordCid(extractConversationId(from: obj))
            let event = (obj["event"] as? String) ?? ""
            if event == "step_update", let su = obj["step_update"] as? [String: Any] {
                recordCid(extractConversationId(from: su))
                let stepType = (su["step_type"] as? String) ?? ""
                let state = (su["state"] as? String) ?? ""
                if stepType == "tool", state == "ACTIVE" {
                    let toolName = (su["tool_name"] as? String) ?? "tool"
                    let params = (su["tool_info"] as? [String: Any])?["parameters"] as? [String: Any]
                    if toolName == "run_command", let cmd = params?["CommandLine"] as? String {
                        onProgress?("$ \(Redaction.clean(cmd, maxLength: 60))")
                    } else {
                        onProgress?("调用 \(toolName)")
                    }
                } else if stepType == "agent_response", let delta = su["text_delta"] as? String {
                    let idx = (su["step_index"] as? Int) ?? 0
                    var cur = stepBufs[idx] ?? ""
                    if cur.count < maxStepTextChars {
                        cur += delta
                        stepBufs[idx] = cur
                    }
                }
            } else if event == "result", let res = obj["result"] as? [String: Any] {
                recordCid(extractConversationId(from: res))
                if let resp = res["response"] as? String, !resp.isEmpty {
                    finalResponse = resp
                }
            } else if let resp = obj["response"] as? String, !resp.isEmpty {
                finalResponse = resp
            }
        }

        while true {
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            lastActiveBox.value = Date()
            if buffer.count + chunk.count > maxLineBytes {
                buffer.removeAll(keepingCapacity: false)
            }
            buffer.append(chunk)
            while let nlRange = buffer.firstRange(of: Data([0x0A])) {
                let lineData = buffer.subdata(in: buffer.startIndex..<nlRange.lowerBound)
                buffer.removeSubrange(buffer.startIndex...nlRange.lowerBound)
                handleLine(String(decoding: lineData, as: UTF8.self))
            }
        }
        if !buffer.isEmpty {
            handleLine(String(decoding: buffer, as: UTF8.self))
        }
        process.waitUntilExit()
        doneFlag.value = true

        if finalResponse.isEmpty, let lastIdx = stepBufs.keys.max() {
            finalResponse = stepBufs[lastIdx] ?? ""
        }
        if finalResponse.isEmpty, !rawLines.isEmpty {
            finalResponse = rawLines.joined(separator: "\n")
        }
        let reason = reasonBox.value
        let exitCode: Int32 = reason.isEmpty ? process.terminationStatus : (reason.contains("超时") ? 124 : 130)
        let tail = reason.isEmpty ? rawLines.joined(separator: "\n") : reason
        return AgyExecutionResult(exitCode: exitCode, conversationId: conversationId, responseText: finalResponse, rawTail: tail)
    }

    public static func terminateProcessTree(rootPid: Int32) {
        guard rootPid > 1 else { return }
        let initialOrder = collectDescendantPidsPostOrder(rootPid: rootPid)
        for pid in initialOrder where pid > 1 {
            _ = Darwin.kill(pid, SIGTERM)
        }
        for _ in 0..<10 {
            let alive = initialOrder.contains(where: { isProcessAlive($0) })
            if !alive { return }
            usleep(100_000)
        }
        let refreshedOrder = collectDescendantPidsPostOrder(rootPid: rootPid)
        var combined: [Int32] = []
        var seen: Set<Int32> = []
        for pid in refreshedOrder + initialOrder where pid > 1 && !seen.contains(pid) {
            seen.insert(pid)
            combined.append(pid)
        }
        for pid in combined where isProcessAlive(pid) {
            _ = Darwin.kill(pid, SIGKILL)
        }
    }

    private static func terminateProcess(_ process: Process) {
        terminateProcessTree(rootPid: process.processIdentifier)
    }

    private static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private static func collectDescendantPidsPostOrder(rootPid: Int32) -> [Int32] {
        guard rootPid > 1 else { return [] }
        guard let res = Shell.run(executable: "/bin/ps", arguments: ["-Ao", "pid,ppid"], timeout: 3.0),
              res.status == 0 else {
            return [rootPid]
        }
        var childrenByParent: [Int32: [Int32]] = [:]
        for line in res.stdout.split(separator: "\n") {
            let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard cols.count >= 2,
                  let pid = Int32(cols[0]),
                  let ppid = Int32(cols[1]),
                  pid > 1 else {
                continue
            }
            childrenByParent[ppid, default: []].append(pid)
        }
        var result: [Int32] = []
        var visited: Set<Int32> = []
        func dfs(_ current: Int32) {
            guard !visited.contains(current) else { return }
            visited.insert(current)
            for child in childrenByParent[current] ?? [] {
                dfs(child)
            }
            result.append(current)
        }
        dfs(rootPid)
        return result
    }

    private static func extractConversationId(from dict: [String: Any]) -> String? {
        for key in ["conversation_id", "conversationId", "cascade_id", "cascadeId", "session_id", "sessionId"] {
            if let val = dict[key] as? String, !val.isEmpty { return val }
        }
        if let initObj = dict["init"] as? [String: Any] { return extractConversationId(from: initObj) }
        return nil
    }

    private final class AtomicFlag {
        private let lock = NSLock()
        private var raw = false
        var value: Bool {
            get { lock.lock(); defer { lock.unlock() }; return raw }
            set { lock.lock(); raw = newValue; lock.unlock() }
        }
    }

    private final class AtomicString {
        private let lock = NSLock()
        private var raw = ""
        var value: String {
            get { lock.lock(); defer { lock.unlock() }; return raw }
            set { lock.lock(); raw = newValue; lock.unlock() }
        }
    }

    private final class AtomicTime {
        private let lock = NSLock()
        private var raw: Date
        init(_ initial: Date) { self.raw = initial }
        var value: Date {
            get { lock.lock(); defer { lock.unlock() }; return raw }
            set { lock.lock(); raw = newValue; lock.unlock() }
        }
    }
}
