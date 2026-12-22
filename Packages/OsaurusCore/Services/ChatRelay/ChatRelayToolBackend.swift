// Copyright © 2026 osaurus.

import Foundation

/// One stored chat as `chat_list` and `chat_send` see it.
struct ChatRelayChatInfo: Sendable, Equatable {
    let id: UUID
    let title: String
    let lastActive: Date
    /// The chat is open in a window or held by a live session.
    let isOpen: Bool
    /// The chat's agent runs on a harness such as Claude Code.
    let isHarnessAgent: Bool
}

/// What the two chat tools need from the app. The live implementation reads
/// the stored chats and sends through `ChatRelayService`; tests pass a fake.
@MainActor
protocol ChatRelayToolBackend {
    /// Every chat a message can be addressed to (the caller's own included;
    /// the tools filter it).
    func chats() -> [ChatRelayChatInfo]
    /// The chat's current title, nil when unknown.
    func title(of chatId: UUID) -> String?
    func send(
        fromChatId: UUID,
        fromTitle: String,
        toChatId: UUID,
        body: String,
        inReplyTo: UUID?
    ) throws -> ChatRelayMessage
    /// Defers the automatic acknowledgement of `messageId`, which must be
    /// waiting for a reply from `chatId`. Returns the held message.
    func hold(messageId: UUID, chatId: UUID, note: String?) throws -> ChatRelayMessage
}

@MainActor
struct LiveChatRelayToolBackend: ChatRelayToolBackend {
    /// The stored chats a message can be addressed to: every chat the
    /// sidebar lists for this user, whatever started it (in-app, imported,
    /// Orchestrator, automation, ...). Archived chats and chats with a
    /// workspace teammate's shared agent are left out.
    nonisolated static func addressableSessions(_ sessions: [ChatSessionData]) -> [ChatSessionData] {
        sessions.filter { !$0.archived && !$0.isWorkspaceAgentChat }
    }

    func chats() -> [ChatRelayChatInfo] {
        Self.addressableSessions(ChatSessionsManager.shared.sessions)
            .map { session in
                let isOpen =
                    LiveChatSessionRegistry.shared.liveSession(for: session.id) != nil
                    || ChatWindowManager.shared.session(forSessionId: session.id) != nil
                let agentId = session.agentId ?? Agent.defaultId
                return ChatRelayChatInfo(
                    id: session.id,
                    title: session.title,
                    lastActive: session.updatedAt,
                    isOpen: isOpen,
                    isHarnessAgent: AgentManager.shared.effectiveHarness(for: agentId) != nil
                )
            }
    }

    func title(of chatId: UUID) -> String? {
        ChatRelayLiveSink().title(of: chatId)
    }

    func send(
        fromChatId: UUID,
        fromTitle: String,
        toChatId: UUID,
        body: String,
        inReplyTo: UUID?
    ) throws -> ChatRelayMessage {
        try ChatRelayService.shared.send(
            fromChatId: fromChatId,
            fromTitle: fromTitle,
            toChatId: toChatId,
            body: body,
            inReplyTo: inReplyTo
        )
    }

    func hold(messageId: UUID, chatId: UUID, note: String?) throws -> ChatRelayMessage {
        try ChatRelayService.shared.hold(messageId: messageId, chatId: chatId, note: note)
    }
}

/// The calling chat, taken only from the execution context. Nothing a model
/// passes as an argument can name the sender.
enum ChatRelayCaller {
    /// A harness call carries the chat its verified token serves
    /// (`HTTPHandler.executeBridgeCall` binds it); a native chat's turn
    /// binds its own session id. A call from any other external surface has
    /// neither and gets nil.
    static func chatId() -> UUID? {
        if let harnessChatId = ChatExecutionContext.harnessChatId { return harnessChatId }
        if ChatExecutionContext.isExternalSurface { return nil }
        return ChatExecutionContext.currentSessionId.flatMap { UUID(uuidString: $0) }
    }

    static let noChatContextMessage =
        "The chat tools (chat_list, chat_send and the rest) only work from inside a chat. "
        + "This call has no chat context, so nothing was done."
}

enum ChatRelayDateFormat {
    static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
