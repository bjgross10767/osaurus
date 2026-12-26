//
//  ChatEventWatcher.swift
//  osaurus
//
//  Looks at the chats the phone follows and hands `ChatEventHub` what they
//  show. It reads the chat itself, a few times a second while it replies, so
//  every reply is covered however it began and no streaming path has to
//  report here; only a reply's start and end are announced by its owner.
//  Does nothing for a chat nobody follows.
//

import Foundation

@MainActor
final class ChatEventWatcher {
    static let shared = ChatEventWatcher()

    private static let replyInterval = Duration.milliseconds(100)
    private static let idleInterval = Duration.milliseconds(500)

    private let hub = ChatEventHub.shared
    /// The chats followed, and whether each was replying when last looked at.
    private var watched: [UUID: Bool] = [:]
    private var loop: Task<Void, Never>?

    private init() {}

    /// Connects a stream `ChatEventHub.reserve` gave a place.
    func follow(_ chat: ChatSessionData, token: UUID, receiver: any ChatEventReceiver, lastEventId: String?) async {
        let secrets = await ChatsAPI.secretValues(agentId: chat.agentId ?? Agent.defaultId)
        _ = await ChatMessageQueue.shared.messages(in: chat.id)
        let frame = frame(of: chat.id)
        watched[chat.id] = frame.reply != nil
        hub.join(
            chat.id,
            token: token,
            receiver: receiver,
            lastEventId: lastEventId,
            frame: frame,
            messages: ChatEventHub.json(ChatMessagesAPI.listed(in: chat.id)),
            setAsideAt: ChatMessagesAPI.setAsideAt(chat.id),
            secrets: secrets
        )
        startLoop()
    }

    // MARK: - What chats report

    /// A reply is starting in `chat`; it can be looked at once the caller is
    /// done.
    func replyBegan(in chat: UUID) {
        guard watched[chat] != nil else { return }
        Task { @MainActor in
            sample(chat)
            // A secret stored since the stream opened is masked too.
            guard let session = ChatSessionsManager.shared.session(for: chat) else { return }
            hub.setSecrets(await ChatsAPI.secretValues(agentId: session.agentId ?? Agent.defaultId), for: chat)
        }
    }

    func replyEnded(_ id: UUID, answering turnId: UUID?, in chat: UUID, _ end: ChatReplyEnd) {
        guard watched[chat] != nil else { return }
        hub.replyEnded(.init(id: id, turnId: turnId), in: chat, end)
        Task { @MainActor in sample(chat) }
    }

    /// Messages of the phone's changed their status, together.
    func publish(_ records: [ChatMessageRecord], in chat: UUID) {
        guard watched[chat] != nil, !records.isEmpty else { return }
        hub.messagesChanged(
            records.map { ChatEventHub.json(ChatMessagesAPI.object(for: $0, in: chat)) },
            all: ChatEventHub.json(ChatMessagesAPI.listed(in: chat)),
            in: chat
        )
    }

    /// The person set the chat's unreadable messages aside.
    func queueSetAside(_ chat: UUID) {
        guard watched[chat] != nil, let time = ChatMessagesAPI.setAsideAt(chat) else { return }
        hub.queueSetAside(at: time, all: ChatEventHub.json(ChatMessagesAPI.listed(in: chat)), in: chat)
    }

    func chatDeleted(_ chat: UUID) {
        guard watched.removeValue(forKey: chat) != nil else { return }
        hub.chatDeleted(chat)
    }

    // MARK: - Looking

    /// Hands over what the chat shows now.
    func sample(_ chat: UUID) {
        guard let wasReplying = watched[chat] else { return }
        let frame = frame(of: chat)
        guard wasReplying || frame.reply != nil else { return }
        watched[chat] = frame.reply != nil
        hub.update(chat, to: frame)
    }

    private func startLoop() {
        guard loop == nil else { return }
        // Detached: it outlives the request that started it.
        loop = Task.detached { await ChatEventWatcher.shared.watch() }
    }

    private func watch() async {
        while !watched.isEmpty {
            for chat in Array(watched.keys) {
                if hub.isWanted(chat, now: Date()) { sample(chat) } else { watched[chat] = nil }
            }
            try? await Task.sleep(for: watched.values.contains(true) ? Self.replyInterval : Self.idleInterval)
        }
        loop = nil
    }

    private func frame(of chat: UUID) -> ChatEventFrame {
        guard let reply = ChatReplies.current(in: chat) else { return ChatEventFrame() }
        var frame = ChatEventFrame(reply: .init(id: reply.id, turnId: reply.turnId))
        guard let turns = reply.session?.replyTurns else { return frame }
        var results: [String: String] = [:]
        for turn in turns where turn.role == .tool {
            if let call = turn.toolCallId { results[call] = turn.content }
        }
        for turn in turns where turn.role == .assistant {
            frame.texts.append(.init(turnId: turn.id, content: turn.content))
            for call in turn.toolCalls ?? [] {
                let output = turn.toolResults[call.id] ?? results[call.id]
                frame.tools.append(tool(call, output: output, turn: turn))
            }
            for call in turn.remoteToolActivity {
                frame.tools.append(tool(call, output: turn.remoteToolResults[call.id], turn: turn))
            }
        }
        return frame
    }

    private func tool(_ call: ToolCall, output: String?, turn: ChatTurn) -> ChatEventFrame.Tool {
        let status: ChatEventFrame.Tool.Status =
            if let output {
                ToolEnvelope.isError(output) ? .error : .ok
            } else {
                turn.remoteToolUnobservedResults[call.id] == nil ? .running : .unknown
            }
        return .init(
            turnId: turn.id,
            id: call.id,
            name: call.function.name,
            status: status,
            arguments: call.function.arguments,
            output: output
        )
    }
}
