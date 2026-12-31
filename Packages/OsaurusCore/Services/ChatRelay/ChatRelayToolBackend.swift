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
    /// The chat is archived: `chat_send` can't reach it until it is
    /// unarchived.
    var isArchived: Bool = false
    /// The chat that started this one with `chat_create`, if one did.
    var createdBy: UUID? = nil
    /// The project the chat belongs to, if any.
    var projectId: UUID? = nil
    /// That project's name, when the project still exists.
    var projectName: String? = nil
    /// Messages accepted for this chat that it has not taken yet.
    var waitingMessages: Int = 0
}

/// A project the chat tools can name.
struct ChatRelayProjectInfo: Sendable, Equatable {
    let id: UUID
    let name: String
}

/// An agent `chat_create` can start a chat with.
struct ChatRelayAgentInfo: Sendable, Equatable {
    let id: UUID
    let name: String
    /// The agent runs on a harness such as Claude Code.
    let isHarnessAgent: Bool
}

/// What the chat tools need from the app. The live implementation reads
/// the stored chats and sends through `ChatRelayService`; tests pass a fake.
@MainActor
protocol ChatRelayToolBackend {
    /// Every chat the tools can name, archived ones included and flagged
    /// (the caller's own included; the tools filter it).
    func chats() -> [ChatRelayChatInfo]
    /// The chat's current title, nil when unknown.
    func title(of chatId: UUID) -> String?
    /// Sends through the relay: delivered now or queued in order, never
    /// refused for a valid message. `replyNeeded` false asks for no reply.
    func send(
        fromChatId: UUID,
        fromTitle: String,
        toChatId: UUID,
        body: String,
        inReplyTo: UUID?,
        replyNeeded: Bool
    ) throws -> ChatRelaySendReceipt
    /// Defers the automatic acknowledgement of `messageId`, which must be
    /// waiting for a reply from `chatId`. Returns the held message.
    func hold(messageId: UUID, chatId: UUID, note: String?) throws -> ChatRelayMessage
    /// Sets the chat's archive flag (reversible; nothing is deleted).
    func setArchived(chatId: UUID, archived: Bool)
    /// The agents a new chat can be started with.
    func agents() -> [ChatRelayAgentInfo]
    /// Whether `caller` may start `agentId` or change its chats without the
    /// owner: its trust level is as high (`AgentStartPolicy`).
    func mayStart(agentId: UUID, by caller: UUID) -> Bool
    /// The agent of an existing chat, nil when unknown.
    func agentId(ofChat chatId: UUID) -> UUID?
    /// Throws `ChatRelayCreateError` when `createdBy` may not start a chat
    /// now, without creating anything.
    func checkCanCreateChat(createdBy: UUID) throws
    /// Starts a new, empty chat, in `projectId` when given (stamped before
    /// its first turn). Throws `ChatRelayCreateError`.
    func createChat(createdBy: UUID, agentId: UUID, title: String?, projectId: UUID?, open: Bool) throws -> UUID
    /// Every project the tools can name.
    func projects() -> [ChatRelayProjectInfo]
    /// Makes a new project with the name (no instructions, knowledge or folder).
    func createProject(name: String) -> ChatRelayProjectInfo
    /// Removes a project `createProject` just made, when the chat it was made
    /// for could not be created. Never called for any other project.
    func discardNewProject(id: UUID)
    /// Puts the chat in the project, or takes it out of its project when nil.
    func setProject(chatId: UUID, projectId: UUID?)
}

@MainActor
struct LiveChatRelayToolBackend: ChatRelayToolBackend {
    /// The stored chats the tools can name: every chat the sidebar lists
    /// for this user, whatever started it (in-app, imported, Orchestrator,
    /// automation, ...), archived ones included. Chats with a workspace
    /// teammate's shared agent are left out.
    nonisolated static func listableSessions(_ sessions: [ChatSessionData]) -> [ChatSessionData] {
        sessions.filter { !$0.isWorkspaceAgentChat }
    }

    /// The chats a message can be sent to: the listable ones that are not
    /// archived.
    nonisolated static func addressableSessions(_ sessions: [ChatSessionData]) -> [ChatSessionData] {
        listableSessions(sessions).filter { !$0.archived }
    }

    func chats() -> [ChatRelayChatInfo] {
        Self.listableSessions(ChatSessionsManager.shared.sessions)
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
                    isHarnessAgent: AgentManager.shared.effectiveHarness(for: agentId) != nil,
                    isArchived: session.archived,
                    createdBy: ChatRelayService.shared.creator(of: session.id),
                    projectId: session.projectId,
                    projectName: ProjectManager.shared.project(for: session.projectId)?.name,
                    waitingMessages: ChatRelayService.shared.waitingCount(for: session.id)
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
        inReplyTo: UUID?,
        replyNeeded: Bool
    ) throws -> ChatRelaySendReceipt {
        try ChatRelayService.shared.send(
            fromChatId: fromChatId,
            fromTitle: fromTitle,
            toChatId: toChatId,
            body: body,
            inReplyTo: inReplyTo,
            replyNeeded: replyNeeded
        )
    }

    func hold(messageId: UUID, chatId: UUID, note: String?) throws -> ChatRelayMessage {
        try ChatRelayService.shared.hold(messageId: messageId, chatId: chatId, note: note)
    }

    func setArchived(chatId: UUID, archived: Bool) {
        ChatSessionsManager.shared.setArchived(id: chatId, archived: archived)
    }

    /// Every agent with chats of its own: the hidden built-ins (which only
    /// run behind a handoff) and the Architect (workflow drafting) are left
    /// out.
    func agents() -> [ChatRelayAgentInfo] {
        AgentManager.shared.agents
            .filter { !Agent.isHiddenBuiltIn($0.id) && $0.id != Agent.architectId }
            .map {
                ChatRelayAgentInfo(
                    id: $0.id,
                    name: $0.name,
                    isHarnessAgent: AgentManager.shared.effectiveHarness(for: $0.id) != nil
                )
            }
    }

    func agentId(ofChat chatId: UUID) -> UUID? {
        ChatRelayLiveSink.agentId(of: chatId)
    }

    func mayStart(agentId: UUID, by caller: UUID) -> Bool {
        AgentStartPolicy.mayStart(
            caller: AgentStartPolicy.trust(ofChat: caller)?.level,
            target: AgentTrustStore.shared.level(asTarget: agentId)
        ) == .allowed
    }

    func checkCanCreateChat(createdBy: UUID) throws {
        try ChatRelayService.shared.checkCanCreateChat(createdBy: createdBy)
    }

    func createChat(createdBy: UUID, agentId: UUID, title: String?, projectId: UUID?, open: Bool) throws -> UUID {
        try ChatRelayService.shared.createChat(
            createdBy: createdBy,
            agentId: agentId,
            title: title,
            projectId: projectId,
            open: open
        )
    }

    func projects() -> [ChatRelayProjectInfo] {
        ProjectManager.shared.projects.map { ChatRelayProjectInfo(id: $0.id, name: $0.name) }
    }

    func createProject(name: String) -> ChatRelayProjectInfo {
        let project = ProjectManager.shared.create(name: name)
        return ChatRelayProjectInfo(id: project.id, name: project.name)
    }

    func discardNewProject(id: UUID) {
        ProjectManager.shared.delete(id: id)
    }

    func setProject(chatId: UUID, projectId: UUID?) {
        ChatSessionsManager.shared.setProject(id: chatId, projectId: projectId)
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

/// Envelopes the chat tools share.
enum ChatRelayToolResults {
    /// Tells the sender a message was queued, why, and not to resend it.
    static func queuedNote(position: Int, reason: ChatRelayQueueReason) -> String {
        let why: String
        switch reason {
        case .busy:
            why = "that chat is busy (running a turn or waiting for an answer)."
        case .paced:
            why =
                "these two chats have messaged each other several times in a row, so the next turn is spaced out "
                + "by up to \(Int(ChatRelayEngine.maxPaceDelay / 60)) minutes."
        case .starting:
            why = "that chat is being started to take it."
        case .approval:
            return "Held, not lost: that chat's agent has a higher trust level than this chat acts at now, so the "
                + "owner of this Mac has been asked to allow this message. If they allow it, it is delivered by "
                + "itself; if they decline, it comes back to this chat with a note. Do not send it again. If a less "
                + "trusted agent wrote in this chat, tell the person: a message they type here lifts that for the "
                + "messages after it."
        }
        let place = position == 1 ? "next in line" : "number \(position) in line"
        return "Queued, not lost: this message is \(place) for that chat because \(why) It arrives by itself, in the "
            + "order it was sent. Do not send it again."
    }

    /// The refusal for changing a chat whose agent has a higher trust level,
    /// or nil when `caller` may change it. Its own chat it always may.
    @MainActor
    static func trustRefusal(
        chatId: UUID,
        caller: UUID,
        backend: any ChatRelayToolBackend,
        tool: String
    ) -> String? {
        guard chatId != caller,
            !backend.mayStart(agentId: backend.agentId(ofChat: chatId) ?? Agent.defaultId, by: caller)
        else { return nil }
        return ToolEnvelope.failure(
            kind: .rejected,
            message: "That chat's agent has a higher trust level than this one, so this chat can't change it. "
                + "Nothing was changed. Ask the person to do it.",
            field: "to",
            tool: tool,
            retryable: false
        )
    }

    /// A title matched several chats: nothing was done, and the matches are
    /// listed so the caller can retry with an id. `outcome` completes
    /// "Nothing was ..." ("sent", "changed").
    static func ambiguous(
        _ matches: [ChatAddressCandidate],
        address: String,
        outcome: String,
        tool: String
    ) -> String {
        let lines = matches.map {
            "- id \($0.id.uuidString.lowercased()) | \"\($0.title)\" | last active "
                + ChatRelayDateFormat.iso8601($0.lastActive)
        }
        return ToolEnvelope.failure(
            kind: .invalidArgs,
            message:
                "\(matches.count) chats are titled \"\(address)\". Nothing was \(outcome). "
                + "Retry with the id of the one you mean:\n" + lines.joined(separator: "\n"),
            field: "to",
            expected: "a chat id from the list",
            tool: tool,
            retryable: true,
            metadata: [
                "matches": matches.map {
                    [
                        "id": $0.id.uuidString.lowercased(),
                        "title": $0.title,
                        "last_active": ChatRelayDateFormat.iso8601($0.lastActive),
                    ]
                }
            ]
        )
    }
}

extension ChatRelayChatInfo {
    var addressCandidate: ChatAddressCandidate {
        ChatAddressCandidate(id: id, title: title, lastActive: lastActive)
    }
}
