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

        let cleanCallerCid = callerCid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isForkCaller = (callerRole == "fork")
            || trimmedTarget.lowercased() == "parent"
            || (!cleanCallerCid.isEmpty && store.loadAll().contains {
                $0.forkConversationId == cleanCallerCid || ($0.descendantConversationIds?.contains(cleanCallerCid) == true)
            })

        if isForkCaller {
            let boundJob: ForkJobRecord? = {
                if let jid = callerJobId?.trimmingCharacters(in: .whitespacesAndNewlines), !jid.isEmpty,
                   let found = store.get(jobId: jid) {
                    return found
                }
                if !cleanCallerCid.isEmpty {
                    let all = store.loadAll()
                    if let hit = all.first(where: {
                        $0.forkConversationId == cleanCallerCid || ($0.descendantConversationIds?.contains(cleanCallerCid) == true)
                    }) {
                        return hit
                    }
                }
                if trimmedTarget.lowercased() != "parent", let byId = store.get(jobId: trimmedTarget) {
                    return byId
                }
                return nil
            }()
            let resolvedJob: ForkJobRecord
            if let direct = boundJob {
                resolvedJob = direct
            } else if trimmedTarget.lowercased() == "parent" {
                let activeParentBound = store.loadAll().filter {
                    $0.state.isActive && ($0.parentConversationId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                }
                if activeParentBound.count == 1 {
                    resolvedJob = activeParentBound[0]
                } else if activeParentBound.count > 1 {
                    throw WorktreeError.gitFailed("检测到多个活跃 Fork 任务，调用 mesh_send_peer(targetId: \"parent\") 时请一并传入 jobId: \"mf-xxxx\"")
                } else {
                    throw WorktreeError.gitFailed("未定位到当前 Fork 会话绑定的任务记录")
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
            let fromCid = (job.forkConversationId?.isEmpty == false) ? job.forkConversationId! : (cleanCallerCid.isEmpty ? job.jobId : cleanCallerCid)
            var pipeMsg = DirectPipeMessage(
                jobId: job.jobId,
                fromCid: fromCid,
                toCid: parentCid,
                fromRole: "fork",
                kind: effectiveKind,
                delivery: delivery,
                replyTo: replyTo,
                content: trimmedMsg
            )
            pipeMsg = try pipeStore.enqueue(pipeMsg)
            let sentLS = ConversationAPI.deliverDirectPipeMessage(
                pipeMsg,
                displayTitle: "💬 Fork 实时消息 (\(job.jobId) · \(effectiveKind.rawValue))",
                config: endpointProvider()
            )
            if sentLS {
                pipeStore.markDeliveredViaLS(toCid: parentCid, msgId: pipeMsg.msgId)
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
        pipeMsg = try pipeStore.enqueue(pipeMsg)
        let sentLS = ConversationAPI.deliverDirectPipeMessage(
            pipeMsg,
            displayTitle: "⚡ 主分支实时消息 (\(job.jobId) · \(effectiveKind.rawValue))",
            config: endpointProvider()
        )
        if sentLS {
            pipeStore.markDeliveredViaLS(toCid: targetCid, msgId: pipeMsg.msgId)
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
