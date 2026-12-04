import Foundation

extension ConversationAPI {
    /// 向任意目标会话通过 LanguageServerService/SendAgentMessage 发送内部 Agent 消息（空闲触发 Reactive Wakeup，运行中进入下一步）。
    @discardableResult
    public static func sendAgentMessage(
        recipientId: String,
        senderId: String,
        displayTitle: String,
        content: String,
        config: EndpointConfig? = EndpointConfig.resolve(),
        timeout: TimeInterval = 3.0
    ) -> Bool {
        guard let config,
              Redaction.isSafeIdentifier(recipientId),
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let cleanSender = Redaction.isSafeIdentifier(senderId) ? senderId : recipientId
        let payload: [String: Any] = [
            "recipient": recipientId,
            "senderId": cleanSender,
            "displayTitle": Redaction.clean(displayTitle, maxLength: 80),
            "content": content
        ]
        return postRaw(
            servicePath: "/exa.language_server_pb.LanguageServerService/SendAgentMessage",
            body: payload,
            config: config,
            timeout: timeout
        ) != nil
    }

    /// 兼容旧版签名：通过 SendAgentMessage 将 Fork 结果报告投递至父会话。
    @discardableResult
    public static func sendAgentMessageToParent(
        parentConversationId: String,
        senderId: String,
        displayTitle: String,
        content: String,
        config: EndpointConfig? = EndpointConfig.resolve(),
        timeout: TimeInterval = 3.0
    ) -> Bool {
        sendAgentMessage(
            recipientId: parentConversationId,
            senderId: senderId,
            displayTitle: displayTitle,
            content: content,
            config: config,
            timeout: timeout
        )
    }

    /// 通过 SendUserCascadeMessage 携带 NEXT_INVOCATION / WHEN_IDLE 策略即时注入桌面显式会话。
    @discardableResult
    public static func sendUserCascadeImmediate(
        conversationId: String,
        content: String,
        delivery: DirectPipeDelivery = .direct,
        config: EndpointConfig? = EndpointConfig.resolve(),
        timeout: TimeInterval = 3.0
    ) -> Bool {
        guard let config,
              Redaction.isSafeIdentifier(conversationId),
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let strategy = (delivery == .whenIdle)
            ? "MESSAGE_DELIVERY_STRATEGY_WHEN_IDLE"
            : "MESSAGE_DELIVERY_STRATEGY_NEXT_INVOCATION"
        let payload: [String: Any] = [
            "cascadeId": conversationId,
            "messageText": content,
            "items": [["text": content]],
            "deliveryStrategy": strategy,
            "continueExecution": true
        ]
        return postRaw(
            servicePath: "/exa.language_server_pb.LanguageServerService/SendUserCascadeMessage",
            body: payload,
            config: config,
            timeout: timeout
        ) != nil
    }

    /// 统一发送实时直达管道消息：附带唯一 msgId 标识以配合 Hook 轨迹去重，优先 SendAgentMessage，失败时回退 SendUserCascadeMessage。
    @discardableResult
    public static func deliverDirectPipeMessage(
        _ msg: DirectPipeMessage,
        displayTitle: String? = nil,
        config: EndpointConfig? = EndpointConfig.resolve(),
        timeout: TimeInterval = 1.5,
        liveWorkerJobIds: Set<String> = []
    ) -> Bool {
        guard let config else { return false }
        let formatted = DirectPipeStore.formatHookInjection([msg], liveWorkerJobIds: liveWorkerJobIds)
        let title = displayTitle ?? "⚡ 实时管道 (\(msg.fromRole) · \(msg.kind.rawValue))"
        if sendAgentMessage(
            recipientId: msg.toCid,
            senderId: msg.fromCid.isEmpty ? msg.jobId : msg.fromCid,
            displayTitle: title,
            content: formatted,
            config: config,
            timeout: timeout
        ) {
            return true
        }
        return sendUserCascadeImmediate(
            conversationId: msg.toCid,
            content: formatted,
            delivery: msg.delivery,
            config: config,
            timeout: timeout
        )
    }

    /// 向上追溯会话父链（最多 maxDepth 层），用于集群子工兵归属判定与级联写保护。
    public static func resolveAncestorChain(
        conversationId: String,
        maxDepth: Int = 3,
        config: EndpointConfig? = EndpointConfig.resolve(),
        timeout: TimeInterval = 1.0
    ) -> [String] {
        guard let config, Redaction.isSafeIdentifier(conversationId), maxDepth > 0 else {
            return []
        }
        var ancestors: [String] = []
        var visited: Set<String> = [conversationId]
        var cursor = conversationId
        for _ in 0..<maxDepth {
            guard let snap = getConversation(conversationId: cursor, config: config, timeout: timeout) else {
                break
            }
            if let rootId = snap.rootConversationId, !rootId.isEmpty, !visited.contains(rootId) {
                ancestors.append(rootId)
            }
            guard let parentId = snap.parentConversationId, !parentId.isEmpty, !visited.contains(parentId) else {
                break
            }
            visited.insert(parentId)
            if !ancestors.contains(parentId) {
                ancestors.append(parentId)
            }
            cursor = parentId
        }
        return ancestors
    }
}
