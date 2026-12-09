import Foundation

public struct SendPeerOutcome: Codable, Equatable {
    public var ok: Bool
    public var msgId: String
    public var jobId: String
    public var fromRole: String
    public var toCid: String
    public var kind: DirectPipeMessageKind
    public var delivery: DirectPipeDelivery
    public var deliveredViaLS: Bool
    public var replyMessage: DirectPipeMessage?
    public var note: String?
    public var job: ForkJobRecord?
}

extension ForkFixRunner {
    /// 双向实时直达管道发送：支持主↔Fork 运行中随时穿透发送，以及 waitReplySeconds 同步等待对端 answer。
    public func sendPeerMessage(
        targetId: String,
        message: String,
        callerCid: String? = nil,
        callerRole: String? = nil,
        callerJobId: String? = nil,
        kind: DirectPipeMessageKind? = nil,
        replyTo: String? = nil,
        delivery: DirectPipeDelivery = .direct,
        waitReplySeconds: Int = 0,
        runReview: Bool = true
    ) throws -> SendPeerOutcome {
        let trimmedTarget = targetId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedMsg = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty, !trimmedMsg.isEmpty else {
            throw WorktreeError.gitFailed("缺少必需参数 targetId 或 message")
        }

        let cleanCallerRole = callerRole?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let cleanCallerCid = callerCid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanCallerJobId = callerJobId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isParentTarget = (trimmedTarget.lowercased() == "parent")
        let allJobs = store.loadAll()
        let prioritizedJobs = allJobs.sorted { lhs, rhs in
            let lhsUnarchived = (lhs.conversationArchived != true)
            let rhsUnarchived = (rhs.conversationArchived != true)
            if lhsUnarchived != rhsUnarchived {
                return lhsUnarchived && !rhsUnarchived
            }
            if lhs.state.isTerminal != rhs.state.isTerminal {
                return !lhs.state.isTerminal && rhs.state.isTerminal
            }
            return lhs.updatedAt > rhs.updatedAt
        }
        let cidMatchedJob: ForkJobRecord? = cleanCallerCid.isEmpty ? nil : prioritizedJobs.first(where: {
            $0.forkConversationId == cleanCallerCid || ($0.descendantConversationIds?.contains(cleanCallerCid) == true)
        })
        let isForkCaller = (cleanCallerRole == "fork") || isParentTarget || (cidMatchedJob != nil)

        if isForkCaller {
            if !cleanCallerRole.isEmpty && cleanCallerRole != "fork" {
                throw WorktreeError.gitFailed("非 Fork 会话（role=\(cleanCallerRole)）禁止向 targetId=\"parent\" 发送消息")
            }
            if !cleanCallerCid.isEmpty && cidMatchedJob == nil {
                throw WorktreeError.gitFailed("当前会话（\(cleanCallerCid)）未匹配到任何已登记的 Fork 任务，拒绝发送")
            }
            let resolvedJob: ForkJobRecord
            if let cidJob = cidMatchedJob {
                if !cleanCallerJobId.isEmpty && cleanCallerJobId.lowercased() != "parent" && cleanCallerJobId != cidJob.jobId {
                    throw WorktreeError.gitFailed("传入的 jobId (\(cleanCallerJobId)) 与当前 Fork 会话绑定任务 (\(cidJob.jobId)) 不一致")
                }
                resolvedJob = cidJob
            } else if !cleanCallerJobId.isEmpty && cleanCallerJobId.lowercased() != "parent" {
                guard let byJobId = store.get(jobId: cleanCallerJobId) else {
                    throw WorktreeError.gitFailed("未找到指定的 Fork 任务：\(cleanCallerJobId)")
                }
                resolvedJob = byJobId
            } else if !isParentTarget, let byId = store.get(jobId: trimmedTarget) {
                resolvedJob = byId
            } else if isParentTarget {
                let nonTerminalParentBound = allJobs.filter {
                    !$0.state.isTerminal
                        && $0.conversationArchived != true
                        && ($0.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                }
                if nonTerminalParentBound.count == 1 {
                    resolvedJob = nonTerminalParentBound[0]
                } else if nonTerminalParentBound.count > 1 {
                    throw WorktreeError.gitFailed("检测到多个活跃 Fork 任务（含未结案分支），调用 mesh_send_peer(targetId: \"parent\") 时请一并传入 jobId: \"mf-xxxx\"")
                } else {
                    let unarchivedLiveWt = prioritizedJobs.filter { job in
                        job.conversationArchived != true
                            && (job.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                            && !job.worktreePath.isEmpty
                            && FileManager.default.fileExists(atPath: job.worktreePath)
                    }
                    if unarchivedLiveWt.count == 1 {
                        resolvedJob = unarchivedLiveWt[0]
                    } else if unarchivedLiveWt.count > 1 {
                        throw WorktreeError.gitFailed("检测到多个未归档 Fork 任务，调用 mesh_send_peer(targetId: \"parent\") 时请一并传入 jobId: \"mf-xxxx\"")
                    } else {
                        throw WorktreeError.gitFailed("未定位到当前 Fork 会话绑定的非终态或未归档任务记录")
                    }
                }
            } else {
                throw WorktreeError.gitFailed("未定位到当前 Fork 会话绑定的任务记录")
            }
            let job = resolvedJob
            guard let parentCid = job.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !parentCid.isEmpty else {
                throw WorktreeError.gitFailed("当前 Fork 任务未绑定主分支 parentConversationId，无法发送消息")
            }
            let allowedTargets = Set(["parent", parentCid, job.jobId])
            guard allowedTargets.contains(trimmedTarget) || trimmedTarget.lowercased() == "parent" else {
                throw WorktreeError.gitFailed("Fork 会话仅允许向绑定的主分支（targetId: \"parent\"）发送消息，禁止向无关第三方会话投递")
            }

            let effectiveKind = kind ?? .question
            let liveWorker = HookHandlers.hasLiveExternalWorker(job: job)
            let outboundContent: String
            if effectiveKind == .sync,
               liveWorker,
               !DirectPipeStore.hasTerminalReportHeader(trimmedMsg),
               !trimmedMsg.hasPrefix("[阶段完成回执：") {
                outboundContent = "[阶段完成回执：Fork 已回传本轮执行摘要，正由外部编排器继续执行自动复审]\n\(trimmedMsg)"
            } else {
                outboundContent = trimmedMsg
            }
            let fromCid = (job.forkConversationId?.isEmpty == false) ? job.forkConversationId! : (cleanCallerCid.isEmpty ? job.jobId : cleanCallerCid)
            var pipeMsg = DirectPipeMessage(
                jobId: job.jobId,
                fromCid: fromCid,
                toCid: parentCid,
                fromRole: "fork",
                kind: effectiveKind,
                delivery: delivery,
                replyTo: replyTo,
                content: outboundContent
            )
            let sentLS = ConversationAPI.deliverDirectPipeMessage(
                pipeMsg,
                displayTitle: "💬 Fork 实时消息 (\(job.jobId) · \(effectiveKind.rawValue))",
                config: endpointProvider(),
                liveWorkerJobIds: liveWorker ? [job.jobId] : []
            )
            if sentLS {
                pipeMsg.deliveredViaLS = true
            }
            pipeMsg = try pipeStore.enqueue(pipeMsg)
            _ = try? store.update(jobId: job.jobId) {
                $0.lastAutoReplySignature = "manual:\(pipeMsg.msgId)"
            }
            store.appendProgress(jobId: job.jobId, message: "⚡ [管道 fork→主 (\(effectiveKind.rawValue))] \(Redaction.clean(trimmedMsg, maxLength: 80))")

            var reply: DirectPipeMessage?
            var note: String?
            if waitReplySeconds > 0 {
                reply = pipeStore.waitForReply(
                    toCid: fromCid,
                    replyToMsgId: pipeMsg.msgId,
                    timeoutSeconds: waitReplySeconds,
                    shouldAbort: { self.isCanceled(job.jobId) }
                )
                if reply == nil {
                    note = "等待主分支同步回复超时（\(waitReplySeconds)s）；消息已送达主分支，后续回复将通过 [⚡ MESH-DIRECT-PIPE] 自动注入下一步。"
                }
            }
            return SendPeerOutcome(
                ok: true,
                msgId: pipeMsg.msgId,
                jobId: job.jobId,
                fromRole: "fork",
                toCid: parentCid,
                kind: effectiveKind,
                delivery: delivery,
                deliveredViaLS: sentLS,
                replyMessage: reply,
                note: note,
                job: store.get(jobId: job.jobId)
            )
        }

        // 主分支 / UI -> Fork 发送路径
        guard let job = store.get(jobId: trimmedTarget) ?? store.findByForkConversationId(trimmedTarget) else {
            throw WorktreeError.gitFailed("未找到目标 Fork 任务：\(trimmedTarget)")
        }
        let effectiveKind = kind ?? .directive
        let fromRole = (callerRole == "ui") ? "ui" : "main"
        let fromCid = !cleanCallerCid.isEmpty ? cleanCallerCid : (job.parentConversationId ?? "main")
        let targetCid = (job.forkConversationId?.isEmpty == false) ? job.forkConversationId! : job.jobId

        // 若目标为已空闲的 CLI 任务且为 directive 追加修复指令，走原有 --resume 续跑闭环
        if !job.state.isActive && job.executionMode != "gui" && effectiveKind == .directive && replyTo == nil {
            let updated = try sendFollowUp(jobId: job.jobId, message: trimmedMsg, runReview: runReview)
            return SendPeerOutcome(
                ok: true,
                msgId: "mp-cli-\(job.jobId)",
                jobId: job.jobId,
                fromRole: fromRole,
                toCid: updated.forkConversationId ?? targetCid,
                kind: effectiveKind,
                delivery: delivery,
                deliveredViaLS: false,
                replyMessage: nil,
                note: "已完成 CLI 模式隔离分支追加修复",
                job: updated
            )
        }

        var pipeMsg = DirectPipeMessage(
            jobId: job.jobId,
            fromCid: fromCid,
            toCid: targetCid,
            fromRole: fromRole,
            kind: effectiveKind,
            delivery: delivery,
            replyTo: replyTo,
            content: trimmedMsg
        )
        let sentLS = ConversationAPI.deliverDirectPipeMessage(
            pipeMsg,
            displayTitle: "⚡ 主分支实时消息 (\(job.jobId) · \(effectiveKind.rawValue))",
            config: endpointProvider()
        )
        if sentLS {
            pipeMsg.deliveredViaLS = true
        }
        pipeMsg = try pipeStore.enqueue(pipeMsg)
        _ = try? store.update(jobId: job.jobId) {
            $0.lastAutoReplySignature = nil
        }
        store.appendProgress(jobId: job.jobId, message: "⚡ [管道 主→fork (\(effectiveKind.rawValue))] \(Redaction.clean(trimmedMsg, maxLength: 80))")

        return SendPeerOutcome(
            ok: true,
            msgId: pipeMsg.msgId,
            jobId: job.jobId,
            fromRole: fromRole,
            toCid: targetCid,
            kind: effectiveKind,
            delivery: delivery,
            deliveredViaLS: sentLS,
            replyMessage: nil,
            note: sentLS ? "已通过实时管道与语言服务器立即送达目标 Fork 会话" : "已写入实时管道账本，将在目标会话下一步 PreInvocation 立即注入",
            job: store.get(jobId: job.jobId)
        )
    }
}
