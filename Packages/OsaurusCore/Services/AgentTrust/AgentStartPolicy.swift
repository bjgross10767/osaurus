// Copyright © 2026 osaurus.

import Foundation

/// The one rule for an agent starting work on another agent, whichever way it
/// goes about it: the relay, a workflow, a schedule, a dispatch.
enum AgentStartPolicy {
    enum Decision: Equatable, Sendable {
        case allowed
        /// The owner decides, for this one message.
        case askOwner
        /// The caller can't be told: nothing to ask about.
        case refused
    }

    static func mayStart(caller: AgentTrustLevel?, target: AgentTrustLevel) -> Decision {
        guard let caller else { return .refused }
        return target <= caller ? .allowed : .askOwner
    }

    /// Who is starting something now.
    enum Caller: Equatable, Sendable {
        /// The owner, in the app: no agent is behind the call.
        case owner
        case agent(id: UUID?, trust: AgentTurnTrust)
        /// A call from outside that names nobody.
        case unknown

        var trust: AgentTurnTrust? {
            switch self {
            case .owner: return .full
            case .agent(_, let trust): return trust
            case .unknown: return nil
            }
        }

        var agentId: UUID? {
            if case .agent(let id, _) = self { return id }
            return nil
        }

        /// The level an automation keeps from this caller; nil for the owner.
        var automationLevel: AgentTrustLevel? {
            switch self {
            case .owner: return nil
            case .agent(_, let trust): return trust.level
            case .unknown: return .restricted
            }
        }
    }

    /// The level `chatId` acts with: its agent's, or lower while a lower
    /// agent is behind its turn. Nil when the chat is unknown.
    @MainActor
    static func trust(ofChat chatId: UUID) -> AgentTurnTrust? {
        guard let agentId = agentId(ofChat: chatId) else { return nil }
        return lowered(AgentTrustStore.shared.level(asCaller: agentId), inChat: chatId)
    }

    /// The agent of a chat this Mac knows; a chat without one is the Default
    /// agent's.
    @MainActor
    static func agentId(ofChat chatId: UUID) -> UUID? {
        ChatRelayLiveSink.agentId(of: chatId)
            ?? (ChatRelayLiveSink.isKnown(chatId) ? Agent.defaultId : nil)
    }

    /// What a new chat of `agentId` acts with while it holds text a chat at
    /// `trust` handed over. Nil: nothing lowers it.
    static func limit(from trust: AgentTurnTrust, on agentId: UUID?) -> AgentTurnTrust? {
        let level = AgentTrustStore.shared.level(asTarget: agentId ?? Agent.defaultId)
        guard trust.isLimited || mayStart(caller: trust.level, target: level) != .allowed else { return nil }
        return AgentTurnTrust(level: trust.level, isLimited: true)
    }

    /// Whether `agentId` can run a turn that asks first or goes without the
    /// shell. A Pi harness does neither. Nil: an agent this Mac doesn't know.
    @MainActor
    static func canLimitTurn(ofAgent agentId: UUID?) -> Bool {
        switch agentId.flatMap({ AgentManager.shared.effectiveHarness(for: $0) }) {
        case nil: true
        case .resolved(let runtime): runtime.kind == .claudeCode
        case .missing: false
        }
    }

    private static func lowered(_ level: AgentTrustLevel, inChat chatId: UUID?) -> AgentTurnTrust {
        let turn = chatId.flatMap { AgentTrustStore.shared.turnTrust(ofChat: $0) }
        return AgentTurnTrust(level: min(level, turn?.level ?? .full), isLimited: turn?.isLimited ?? false)
    }

    /// The caller of the running task, only from what the app itself bound.
    /// Nothing an agent passes as an argument can name it.
    @MainActor
    static func currentCaller() -> Caller {
        let declared = ChatExecutionContext.startTrust
        let chatId =
            ChatExecutionContext.harnessChatId ?? ChatExecutionContext.currentSessionId.flatMap(UUID.init(uuidString:))
        let agentId = ChatExecutionContext.harnessTokenAgentId ?? ChatExecutionContext.currentAgentId
        guard chatId != nil || agentId != nil else {
            if let declared { return .agent(id: nil, trust: declared) }
            return ChatExecutionContext.isExternalSurface ? .unknown : .owner
        }
        let caller = agentId ?? chatId.flatMap { Self.agentId(ofChat: $0) }
        var trust = lowered(AgentTrustStore.shared.level(asCaller: caller), inChat: chatId)
        if let declared {
            trust.level = min(trust.level, declared.level)
            trust.isLimited = trust.isLimited || declared.isLimited
        }
        return .agent(id: caller, trust: trust)
    }

    /// Who a dispatch acts for. Nil: there is nothing to check here.
    @MainActor
    static func caller(of request: DispatchRequest) -> Caller? {
        // The relay checked its message, the owner's device is the owner, and
        // the rest of a host turn only goes on in its own chat.
        guard request.hostTurn == nil, request.syncReviewerScope == nil, !request.isAppAuthored else { return nil }
        // The scheduler may start it from anybody's task, so an automation
        // answers only for the agents that made or changed it.
        if let automation = request.subscriptionId {
            guard let level = AgentTrustStore.shared.level(ofAutomation: automation) else { return .owner }
            return .agent(id: nil, trust: AgentTurnTrust(level: level))
        }
        switch request.source {
        case .http:
            // The key decided the agent: the owner's reaches any, an agent's
            // own key only that agent (`agentScopeRejection`).
            return .owner
        case .plugin:
            // A plugin and sandbox code start only the agent they run for,
            // and name no chat.
            return request.agentId.map { .agent(id: $0, trust: trust(ofAgent: $0)) } ?? .unknown
        case .channel:
            // The owner chose which agent answers the channel.
            return .owner
        default:
            return currentCaller()
        }
    }

    /// Whether a workflow step may use `agentId`'s own permission. Nothing
    /// starts that agent, so there is no message to put on a card.
    @MainActor
    static func mayBorrowPermission(of agentId: UUID) -> Bool {
        mayStart(caller: currentCaller().trust?.level, target: AgentTrustStore.shared.level(asTarget: agentId))
            == .allowed
    }

    /// What a workflow run's steps act with at most: an automation's level, or
    /// that of the agent starting it now, never above what it carries already.
    @MainActor
    static func startTrust(of caller: WorkflowCaller) -> AgentTurnTrust? {
        let now: AgentTurnTrust?
        if let event = caller.eventID {
            // Said for the owner's too: a webhook or feed run has no agent and
            // no app task to tell its steps who started them.
            now = AgentTrustStore.shared.level(ofAutomation: event).map { AgentTurnTrust(level: $0) } ?? .full
        } else if case .agent(_, let trust) = currentCaller() {
            now = trust
        } else if let agent = caller.agentID, caller.kind == .agent || caller.kind == .orchestrator {
            // Started from a task that no longer carries the agent.
            now = lowered(
                AgentTrustStore.shared.level(asCaller: agent),
                inChat: caller.sessionID.flatMap(UUID.init(uuidString:))
            )
        } else {
            now = nil
        }
        guard let before = caller.startTrust, let now else { return caller.startTrust ?? now }
        return AgentTurnTrust(
            level: min(before.level, now.level),
            isLimited: before.isLimited || now.isLimited
        )
    }

    /// What the holder of an API key acts with: the owner's keys anything, an
    /// agent's own key what that agent may.
    static func trust(ofKeyFor audience: String?) -> AgentTurnTrust {
        guard let audience else { return .full }
        let agent = AgentIdentityRegistry.shared.agentId(forAddress: audience)
        return AgentTurnTrust(level: AgentTrustStore.shared.level(asCaller: agent))
    }

    /// What `agentId` may act with when its call names no chat: the lowest of
    /// all its chats.
    @MainActor
    static func trust(ofAgent agentId: UUID) -> AgentTurnTrust {
        // Which of its chats were lowered is not known any more.
        guard !AgentTrustStore.shared.isRecovered else { return AgentTurnTrust(level: .restricted) }
        let level = AgentTrustStore.shared.level(asCaller: agentId)
        let turns = AgentTrustStore.shared.loweredChats().filter { Self.agentId(ofChat: $0.key) == agentId }.values
        return AgentTurnTrust(
            level: min(level, turns.map(\.level).min() ?? .full),
            isLimited: turns.contains(where: \.isLimited)
        )
    }

    /// Whether the running turn answers a reply nobody approved, so that
    /// `tool` has to ask. The relay's own tools check levels themselves.
    @MainActor
    static func mustAsk(tool: String) -> Bool {
        guard !ChatRelayPolicy.toolNames.contains(tool), case .agent(_, let trust) = currentCaller() else {
            return false
        }
        return trust.isLimited
    }

    /// The owner's choice on the agent's page or while making the agent.
    /// Messages between chats are judged again at once: one may go now, and
    /// its card with it. False when the level could not be saved.
    @MainActor
    static func setLevel(_ level: AgentTrustLevel, for agentId: UUID) -> Bool {
        guard AgentTrustStore.shared.setLevel(level, for: agentId) else { return false }
        ChatRelayService.shared.retry()
        return true
    }

    // MARK: - Asking

    /// How long a start that a caller is waiting on waits for the owner. A
    /// relay message waits without limit instead (`ChatRelayEngine`).
    static let cardTimeout: Duration = .seconds(300)

    /// Asks when the rule says so. True: the start may go ahead.
    @MainActor
    static func permits(caller: Caller, target agentId: UUID?, text: String) async -> Bool {
        switch mayStart(caller: caller.trust?.level, target: AgentTrustStore.shared.level(asTarget: agentId)) {
        case .allowed: return true
        case .refused: return false
        case .askOwner:
            return await ask(
                callerAgent: caller.agentId,
                callerLevel: caller.trust?.level ?? .restricted,
                targetAgent: agentId,
                chatTitle: nil,
                text: text,
                timeout: cardTimeout
            ) == .allowed
        }
    }

    /// The card: who wants to start whom, and the whole text.
    @MainActor
    static func ask(
        callerAgent: UUID?,
        callerLevel: AgentTrustLevel,
        targetAgent: UUID?,
        chatTitle: String?,
        text: String,
        timeout: Duration?
    ) async -> ToolPermissionPromptService.OwnerCardAnswer {
        let caller = name(callerAgent) ?? L("An unknown agent")
        let target = name(targetAgent) ?? L("An unknown agent")
        let targetLevel = AgentTrustStore.shared.level(asTarget: targetAgent)
        let ownLevel = AgentTrustStore.shared.level(asCaller: callerAgent)
        var summary = L("Trust level of \(caller) for this message: \(callerLevel.displayName).")
        if callerLevel < ownLevel {
            summary +=
                " "
                + L(
                    "Its own level is \(ownLevel.displayName), but a less trusted agent wrote in its chat. Send a message in that chat to lift this."
                )
        }
        summary += "\n" + L("Trust level of \(target): \(targetLevel.displayName).")
        if let chatTitle { summary += "\n" + L("Chat: \(ChatRelayFormatter.displayTitle(chatTitle))") }
        summary += "\n\n" + L("Allow covers this one message. It then runs with all of \(target)'s rights.")
        return await ToolPermissionPromptService.requestOwnerCard(
            .init(
                title: L("Let \(caller) start \(target)?"),
                subtitle: L("A less trusted agent wants to start a more trusted one."),
                summary: summary,
                detail: text
            ),
            toolName: "agent_start",
            timeout: timeout
        )
    }

    /// Names are the agents' own, so they are kept to one line on the card.
    @MainActor
    private static func name(_ agentId: UUID?) -> String? {
        agentId.flatMap { AgentManager.shared.agent(for: $0)?.name }.map(ChatRelayFormatter.displayTitle)
    }
}
