import Foundation

extension SessionMeshCLI {
    static func runForkFix(
        _ args: [String],
        environment env: [String: String] = ProcessInfo.processInfo.environment,
        cwd: String = FileManager.default.currentDirectoryPath,
        runner customRunner: ForkFixRunner? = nil
    ) -> Int32 {
        let runner = customRunner ?? ForkFixRunner()
        if isForkCaller(environment: env, cwd: cwd, runner: runner, checkDefaultWorktreesRoot: customRunner == nil) {
            writeErr("Fork 隔离会话禁止调用 fork-fix")
            return 1
        }
        let flags = parseFlags(args)
        let wait = flags.booleans.contains("wait")
        let cliThinkingLevel = flags.values["thinking-level"] ?? flags.values["effort"]
        var req: ForkFixRequest
        if let inputPath = flags.values["input-json"] {
            let data: Data
            if inputPath == "-" {
                data = FileHandle.standardInput.readDataToEndOfFile()
            } else {
                guard let fileData = try? Data(contentsOf: URL(fileURLWithPath: inputPath)) else {
                    writeErr("无法读取输入 JSON：\(inputPath)")
                    return 1
                }
                data = fileData
            }
            guard let decoded = try? MeshJSON.makeDecoder().decode(ForkFixRequest.self, from: data) else {
                writeErr("输入 JSON 格式无效")
                return 1
            }
            req = decoded
            if let m = flags.values["model"] { req.model = m }
            if let t = cliThinkingLevel { req.thinkingLevel = t }
            if let ml = flags.values["model-label"] { req.modelLabel = ml }
        } else {
            let ws = flags.values["workspace"] ?? cwd
            let envParent = env["ANTIGRAVITY_CONVERSATION_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            req = ForkFixRequest(
                workspacePath: ws,
                parentConversationId: flags.values["cid"] ?? ((envParent?.isEmpty == false) ? envParent : nil),
                title: flags.values["title"],
                goal: flags.values["goal"],
                note: flags.values["note"],
                taskKind: flags.values["task-kind"].flatMap(ForkTaskKind.init(rawValue:)),
                clusterMode: flags.values["cluster-mode"].flatMap(ForkClusterMode.init(rawValue:)),
                model: flags.values["model"],
                thinkingLevel: cliThinkingLevel,
                language: flags.values["language"] ?? "zh",
                maxRounds: flags.values["max-rounds"].flatMap(Int.init) ?? 2,
                autoMerge: flags.booleans.contains("auto-merge"),
                autoCreatePR: flags.booleans.contains("auto-pr") ? true : nil,
                projectId: flags.values["project-id"],
                modelLabel: flags.values["model-label"]
            )
        }

        do {
            let job: ForkJobRecord
            if wait {
                let created = try runner.createJob(from: req)
                job = runner.executeJob(jobId: created.jobId) ?? created
            } else {
                let bin = Installer.defaultBinarySource.path
                job = try runner.spawnBackgroundJob(from: req, binaryPath: bin)
            }
            printJSON(job)
            return 0
        } catch {
            writeErr(error.localizedDescription)
            return 1
        }
    }

    static func runJobWorker(_ args: [String], runner customRunner: ForkFixRunner? = nil) -> Int32 {
        let flags = parseFlags(args)
        guard let jobId = flags.values["job-id"], !jobId.isEmpty else {
            writeErr("缺少 --job-id")
            return 1
        }
        guard let result = (customRunner ?? ForkFixRunner()).executeJob(jobId: jobId) else {
            writeErr("未找到任务：\(jobId)")
            return 1
        }
        printJSON(result)
        return result.state == .failed ? 1 : 0
    }

    static func runSend(
        _ args: [String],
        environment env: [String: String] = ProcessInfo.processInfo.environment,
        cwd: String = FileManager.default.currentDirectoryPath,
        runner customRunner: ForkFixRunner? = nil
    ) -> Int32 {
        let flags = parseFlags(args)
        let monitorOnly = flags.booleans.contains("monitor-only")
        let targetId = flags.values["target-id"] ?? flags.values["job-id"] ?? ""
        guard !targetId.isEmpty else {
            writeErr("缺少 --job-id 或 --target-id")
            return 1
        }
        let msg = flags.values["message"] ?? ""
        if !monitorOnly && msg.isEmpty {
            writeErr("缺少 --message")
            return 1
        }
        let activeRunner = customRunner ?? ForkFixRunner()
        let callerIsFork = isForkCaller(
            environment: env,
            cwd: cwd,
            runner: activeRunner,
            checkDefaultWorktreesRoot: customRunner == nil
        )
        let hasDirectFlags = flags.values["kind"] != nil
            || flags.values["reply-to"] != nil
            || flags.values["delivery"] != nil
            || flags.values["wait-reply"] != nil
            || flags.values["target-id"] != nil
            || flags.values["role"] != nil
        do {
            if hasDirectFlags && !monitorOnly {
                if let rawKind = flags.values["kind"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !rawKind.isEmpty,
                   DirectPipeMessageKind(rawValue: rawKind.lowercased()) == nil {
                    writeErr("非法的 --kind 参数：\(rawKind)")
                    return 1
                }
                let kind = flags.values["kind"].flatMap { DirectPipeMessageKind(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
                let delivery = flags.values["delivery"].flatMap(DirectPipeDelivery.init(rawValue:)) ?? .direct
                let waitSec = flags.values["wait-reply"].flatMap(Int.init) ?? 0
                let envJobId = env["AGY_SESSION_MESH_JOB_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let flagJobId = flags.values["job-id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedTarget = targetId.trimmingCharacters(in: .whitespacesAndNewlines)

                var effectiveCallerRole = flags.values["role"] ?? env["AGY_SESSION_MESH_ROLE"]
                var effectiveCallerJobId = (envJobId?.isEmpty == false) ? envJobId : flagJobId

                if callerIsFork {
                    if let rawRole = flags.values["role"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !rawRole.isEmpty,
                       rawRole.lowercased() != "fork" {
                        writeErr("Fork 隔离会话禁止伪造 --role=\(rawRole)")
                        return 1
                    }
                    if let k = kind, (k == .directive || k == .answer) {
                        writeErr("Fork 隔离会话禁止发送 kind=\(k.rawValue) 冒充主分支")
                        return 1
                    }
                    guard let boundJob = resolveOwningForkJob(environment: env, cwd: cwd, runner: activeRunner) else {
                        writeErr("无法唯一确定当前 Fork 会话归属的活跃或未归档任务记录（请在对应隔离 Worktree 内执行或检查任务状态），拒绝执行 send")
                        return 1
                    }
                    if let flagJobId, !flagJobId.isEmpty, flagJobId.lowercased() != "parent", flagJobId != boundJob.jobId {
                        writeErr("传入的 --job-id (\(flagJobId)) 与当前绑定任务 (\(boundJob.jobId)) 冲突")
                        return 1
                    }
                    let parentCid = boundJob.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let isAllowedTarget = trimmedTarget.lowercased() == "parent"
                        || trimmedTarget == boundJob.jobId
                        || (!parentCid.isEmpty && trimmedTarget == parentCid)
                    if !isAllowedTarget {
                        writeErr("Fork 隔离会话禁止向跨任务或第三方目标 (\(trimmedTarget)) 发送消息")
                        return 1
                    }
                    effectiveCallerRole = "fork"
                    effectiveCallerJobId = boundJob.jobId
                } else if let envJobId, !envJobId.isEmpty,
                          let flagJobId, !flagJobId.isEmpty,
                          flagJobId.lowercased() != "parent",
                          flagJobId != envJobId {
                    writeErr("传入的 --job-id (\(flagJobId)) 与当前绑定任务 (\(envJobId)) 冲突")
                    return 1
                }

                let outcome = try activeRunner.sendPeerMessage(
                    targetId: trimmedTarget,
                    message: msg,
                    callerCid: env["ANTIGRAVITY_CONVERSATION_ID"],
                    callerRole: effectiveCallerRole,
                    callerJobId: effectiveCallerJobId,
                    kind: kind,
                    replyTo: flags.values["reply-to"],
                    delivery: delivery,
                    waitReplySeconds: waitSec,
                    runReview: !flags.booleans.contains("no-review")
                )
                printJSON(outcome)
                return 0
            }
            if callerIsFork {
                writeErr("Fork 隔离会话调用 send 必须指定 --target-id parent")
                return 1
            }
            let updated = try activeRunner.sendFollowUp(
                jobId: targetId,
                message: msg,
                runReview: !flags.booleans.contains("no-review"),
                monitorOnly: monitorOnly
            )
            printJSON(updated)
            return 0
        } catch {
            writeErr(error.localizedDescription)
            return 1
        }
    }
}
