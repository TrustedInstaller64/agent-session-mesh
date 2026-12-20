import Foundation

public enum SessionMeshCLI {
    public static let usage = """
    Usage:
      agy-session-mesh install [--dry-run | --check] [--scope user|project]
      agy-session-mesh uninstall [--dry-run | --check] [--scope user|project]
      agy-session-mesh doctor
      agy-session-mesh mcp-serve
      agy-session-mesh fork-fix [--input-json <path|->] [--workspace <path>] [--goal <text>] [--model <spec>] [--thinking-level <level>] [--task-kind <k>] [--cluster-mode <m>] [--wait]
      agy-session-mesh run-job --job-id <id>
      agy-session-mesh send [--job-id <id> | --target-id <id>] [--message <text>] [--kind <k>] [--reply-to <msgId>] [--delivery direct|when_idle] [--wait-reply <sec>] [--no-review] [--monitor-only]
      agy-session-mesh merge --job-id <id> [--strategy auto|merge|pr|patch] [--pr-title <t>] [--keep-worktree] [--force] [--archive]
      agy-session-mesh archive [--job-id <id> | --all-completed] [--workspace <path>] [--cid <cid>] [--force]
      agy-session-mesh notify-parent --job-id <id> [--mark-reported] [--send-ls]
      agy-session-mesh cancel --job-id <id> [--archive]
      agy-session-mesh status [--job-id <id>] [--cid <cid>] [--workspace <path>] [--json]
      agy-session-mesh hook-start | hook-prompt | hook-stop | hook-guard
    """

    public static func run(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        runner: ForkFixRunner? = nil,
        currentDirectoryPath: String = FileManager.default.currentDirectoryPath
    ) -> Int32 {
        Shell.enableDatalessMaterialization()
        guard let cmd = arguments.first else {
            print(usage)
            return 0
        }
        let rest = Array(arguments.dropFirst())
        switch cmd {
        case "-h", "--help", "help":
            print(usage)
            return 0
        case "install":
            return runInstall(rest, isInstalling: true)
        case "uninstall":
            return runInstall(rest, isInstalling: false)
        case "doctor":
            let checks = Doctor.run()
            print(Doctor.formatReport(checks))
            return Doctor.hasFailure(checks) ? 1 : 0
        case "mcp-serve":
            let bin = Installer.defaultBinarySource.path
            MCPServer(binaryPath: bin).serveStdio()
            return 0
        case "hook-start", "hook-prompt", "hook-stop", "hook-guard":
            return runHook(command: cmd)
        case "fork-fix":
            return runForkFix(rest, environment: environment, cwd: currentDirectoryPath, runner: runner)
        case "run-job":
            return runJobWorker(rest, runner: runner)
        case "send":
            return runSend(rest, environment: environment, cwd: currentDirectoryPath, runner: runner)
        case "merge":
            return runMerge(rest, environment: environment, cwd: currentDirectoryPath, runner: runner)
        case "archive":
            return runArchive(rest, environment: environment, cwd: currentDirectoryPath, runner: runner)
        case "notify-parent":
            return runNotifyParent(rest, runner: runner)
        case "cancel":
            return runCancel(rest, environment: environment, cwd: currentDirectoryPath, runner: runner)
        case "status":
            return runStatus(rest, store: runner?.store)
        default:
            writeErr("Unknown command: \(cmd)\n\(usage)")
            return 1
        }
    }

    private static func runHook(command: String) -> Int32 {
        ConversationAPI.EndpointConfig.persistIfPresent()
        let fallbackOutput = (command == "hook-guard") ? "{\"decision\":\"allow\"}" : "{}"
        guard let raw = HookHandlers.readInput() else {
            print(fallbackOutput)
            return 0
        }
        let mappedEvent: HookEvent
        switch command {
        case "hook-start": mappedEvent = .sessionStart
        case "hook-prompt": mappedEvent = .preInvocation
        case "hook-stop": mappedEvent = .stop
        case "hook-guard": mappedEvent = .preToolUse
        default: mappedEvent = raw.event
        }
        let input = HookInput(
            event: mappedEvent,
            conversationId: raw.conversationId,
            workspacePaths: raw.workspacePaths,
            transcriptPath: raw.transcriptPath,
            cwd: raw.cwd,
            lastUserInput: raw.lastUserInput,
            invocationNum: raw.invocationNum,
            terminationReason: raw.terminationReason,
            toolCall: raw.toolCall,
            parentConversationId: raw.parentConversationId,
            rootConversationId: raw.rootConversationId,
            continuationActive: raw.continuationActive
        )
        let out = HookHandlers.handle(input)
        print(out.isEmpty ? fallbackOutput : out)
        return 0
    }

    private static func runInstall(_ args: [String], isInstalling: Bool) -> Int32 {
        var mode: InstallMode = .apply
        var scope: InstallScope = .user
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--dry-run": mode = .dryRun
            case "--check": mode = .check
            case "--scope":
                guard i + 1 < args.count, let parsed = InstallScope(rawValue: args[i + 1]) else {
                    writeErr("Invalid --scope (expected user or project)")
                    return 1
                }
                scope = parsed
                i += 1
            default:
                writeErr("Unknown option: \(args[i])")
                return 1
            }
            i += 1
        }
        let installer = Installer(scope: scope)
        do {
            let plan = isInstalling ? try installer.install(mode: mode) : try installer.uninstall(mode: mode)
            print("scope: \(plan.scope.rawValue)")
            print("plugin: \(plan.pluginDirectory.path)")
            print("runtime_binary: \(plan.runtimeBinaryURL.path)")
            for note in plan.notes { print(note) }
            if mode == .check && isInstalling && !plan.isInstalled { return 1 }
            return 0
        } catch {
            writeErr(error.localizedDescription)
            return 1
        }
    }

    private static let booleanFlags: Set<String> = [
        "dry-run", "check", "wait", "no-review", "keep-worktree", "force",
        "auto-merge", "auto-pr", "json", "monitor-only", "mark-reported", "send-ls",
        "archive", "all-completed"
    ]

    static func parseFlags(_ args: [String]) -> (values: [String: String], booleans: Set<String>) {
        var values: [String: String] = [:]
        var booleans: Set<String> = []
        var i = 0
        while i < args.count {
            let token = args[i]
            if token == "--" { break }
            if token.hasPrefix("--") {
                let key = String(token.dropFirst(2))
                if let eq = key.firstIndex(of: "=") {
                    values[String(key[..<eq])] = String(key[key.index(after: eq)...])
                } else if booleanFlags.contains(key) {
                    booleans.insert(key)
                } else if i + 1 < args.count {
                    values[key] = args[i + 1]
                    i += 1
                } else {
                    booleans.insert(key)
                }
            }
            i += 1
        }
        return (values, booleans)
    }

    static func printJSON<T: Encodable>(_ value: T) {
        if let data = try? MeshJSON.makeEncoder(pretty: true).encode(value),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    }

    static func writeErr(_ message: String) {
        if let data = (message + "\n").data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}
