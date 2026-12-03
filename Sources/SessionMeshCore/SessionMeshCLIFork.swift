import Foundation

extension SessionMeshCLI {
    static func runForkFix(_ args: [String], runner customRunner: ForkFixRunner? = nil) -> Int32 {
        let flags = parseFlags(args)
        let wait = flags.booleans.contains("wait")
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
        } else {
            let ws = flags.values["workspace"] ?? FileManager.default.currentDirectoryPath
            req = ForkFixRequest(
                workspacePath: ws,
                parentConversationId: flags.values["cid"],
                title: flags.values["title"],
                goal: flags.values["goal"],
                note: flags.values["note"],
                taskKind: flags.values["task-kind"].flatMap(ForkTaskKind.init(rawValue:)),
                clusterMode: flags.values["cluster-mode"].flatMap(ForkClusterMode.init(rawValue:)),
                model: flags.values["model"],
                language: flags.values["language"] ?? "zh",
                maxRounds: flags.values["max-rounds"].flatMap(Int.init) ?? 2,
                autoMerge: flags.booleans.contains("auto-merge"),
                autoCreatePR: flags.booleans.contains("auto-pr") ? true : nil,
                projectId: flags.values["project-id"],
                modelLabel: flags.values["model-label"]
            )
        }

        let runner = customRunner ?? ForkFixRunner()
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
        let hasDirectFlags = flags.values["kind"] != nil
            || flags.values["reply-to"] != nil
            || flags.values["delivery"] != nil
            || flags.values["wait-reply"] != nil
            || flags.values["target-id"] != nil
            || flags.values["role"] != nil
        do {
            if hasDirectFlags && !monitorOnly {
                let kind = flags.values["kind"].flatMap(DirectPipeMessageKind.init(rawValue:))
                let delivery = flags.values["delivery"].flatMap(DirectPipeDelivery.init(rawValue:)) ?? .direct
                let waitSec = flags.values["wait-reply"].flatMap(Int.init) ?? 0
                let envJobId = env["AGY_SESSION_MESH_JOB_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let flagJobId = flags.values["job-id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let envJobId, !envJobId.isEmpty,
                   let flagJobId, !flagJobId.isEmpty,
                   flagJobId.lowercased() != "parent",
                   flagJobId != envJobId {
                    writeErr("传入的 --job-id (\(flagJobId)) 与当前绑定任务 (\(envJobId)) 冲突")
                    return 1
                }
                let effectiveCallerJobId = (envJobId?.isEmpty == false) ? envJobId : flagJobId
                let outcome = try (customRunner ?? ForkFixRunner()).sendPeerMessage(
                    targetId: targetId,
                    message: msg,
                    callerCid: env["ANTIGRAVITY_CONVERSATION_ID"],
                    callerRole: flags.values["role"] ?? env["AGY_SESSION_MESH_ROLE"],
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
            let updated = try (customRunner ?? ForkFixRunner()).sendFollowUp(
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

    static func runMerge(_ args: [String], runner customRunner: ForkFixRunner? = nil) -> Int32 {
        let flags = parseFlags(args)
        guard let jobId = flags.values["job-id"], !jobId.isEmpty else {
            writeErr("缺少 --job-id")
            return 1
        }
        do {
            let result = try (customRunner ?? ForkFixRunner()).mergeJob(
                jobId: jobId,
                strategy: flags.values["strategy"] ?? "auto",
                prTitle: flags.values["pr-title"],
                prBody: flags.values["pr-body"],
                baseBranch: flags.values["base-branch"],
                keepWorktree: flags.booleans.contains("keep-worktree"),
                force: flags.booleans.contains("force"),
                archiveConversation: flags.booleans.contains("archive")
            )
            printJSON(result)
            return 0
        } catch {
            writeErr(error.localizedDescription)
            return 1
        }
    }

    static func runArchive(
        _ args: [String],
        environment env: [String: String] = ProcessInfo.processInfo.environment,
        runner customRunner: ForkFixRunner? = nil
    ) -> Int32 {
        if env["AGY_SESSION_MESH_ROLE"] == "fork" {
            writeErr("Fork 隔离会话禁止调用 archive")
            return 1
        }
        let flags = parseFlags(args)
        let activeRunner = customRunner ?? ForkFixRunner()
        do {
            if flags.booleans.contains("all-completed") {
                let batch = try activeRunner.archiveCompletedForkConversations(
                    workspacePath: flags.values["workspace"],
                    parentConversationId: flags.values["cid"]
                )
                printJSON(batch)
                return 0
            }
            guard let jobId = flags.values["job-id"], !jobId.isEmpty else {
                writeErr("缺少 --job-id（或使用 --all-completed）")
                return 1
            }
            let archived = try activeRunner.archiveForkConversation(
                jobId: jobId,
                force: flags.booleans.contains("force")
            )
            printJSON(archived)
            return 0
        } catch {
            writeErr(error.localizedDescription)
            return 1
        }
    }

    static func runCancel(_ args: [String], runner customRunner: ForkFixRunner? = nil) -> Int32 {
        let flags = parseFlags(args)
        guard let jobId = flags.values["job-id"], !jobId.isEmpty else {
            writeErr("缺少 --job-id")
            return 1
        }
        do {
            let result = try (customRunner ?? ForkFixRunner()).cancelJob(
                jobId: jobId,
                archiveConversation: flags.booleans.contains("archive")
            )
            printJSON(result)
            return 0
        } catch {
            writeErr(error.localizedDescription)
            return 1
        }
    }

    static func runStatus(_ args: [String], store customStore: ForkJobStore? = nil) -> Int32 {
        let flags = parseFlags(args)
        let store = customStore ?? ForkJobStore()
        if let jobId = flags.values["job-id"], !jobId.isEmpty {
            guard let job = store.get(jobId: jobId) else {
                writeErr("未找到任务：\(jobId)")
                return 1
            }
            printJSON(job)
            return 0
        }
        if flags.values["cid"] != nil || flags.values["workspace"] != nil {
            let job = store.latest(parentConversationId: flags.values["cid"], workspacePath: flags.values["workspace"])
            if let job {
                printJSON(job)
            } else {
                print("null")
            }
            return 0
        }
        printJSON(store.loadAll())
        return 0
    }

    static func runNotifyParent(_ args: [String], runner customRunner: ForkFixRunner? = nil) -> Int32 {
        let flags = parseFlags(args)
        guard let jobId = flags.values["job-id"], !jobId.isEmpty else {
            writeErr("缺少 --job-id")
            return 1
        }
        do {
            let outcome = try (customRunner ?? ForkFixRunner()).buildAndMarkParentReport(
                jobId: jobId,
                markReported: flags.booleans.contains("mark-reported"),
                sendViaLS: flags.booleans.contains("send-ls")
            )
            struct ReportDTO: Encodable {
                let jobId: String
                let parentConversationId: String?
                let sentViaLS: Bool
                let markdown: String
                let job: ForkJobRecord
            }
            printJSON(ReportDTO(
                jobId: outcome.job.jobId,
                parentConversationId: outcome.job.parentConversationId,
                sentViaLS: outcome.sentViaLS,
                markdown: outcome.markdown,
                job: outcome.job
            ))
            return 0
        } catch {
            writeErr(error.localizedDescription)
            return 1
        }
    }
}
