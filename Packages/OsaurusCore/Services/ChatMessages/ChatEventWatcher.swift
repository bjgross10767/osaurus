//
//  ChatEventWatcher.swift
//  osaurus
//
//  Looks at the chats the phone follows and hands `ChatEventHub` what they
//  show. It reads the chat itself, a few times a second while it replies, so
//  every reply is covered however it began and no streaming path has to
//  report here; only a reply's start and end are announced by its owner.
//  What the phone's features show (`ChatEventSource`) is looked at as often,
//  in a chat that isn't replying too.
//  Does nothing for a chat nobody follows.
//

import Foundation

@MainActor
final class ChatEventWatcher {
    static let shared = ChatEventWatcher()

    private static let replyInterval = Duration.milliseconds(100)
    private static let idleInterval = Duration.milliseconds(500)

    /// How often secrets that couldn't be read are asked for again.
    private static let secretsInterval = Duration.seconds(5)

    private let hub = ChatEventHub.shared
    private struct Watched {
        /// As it was when first followed.
        let chat: ChatSessionData
        /// Where its secrets are: the loop has no store of its own.
        let store = CredentialStore.current
        var secrets: ToolSecrets
        /// When they were read last.
        var secretsReadAt = ContinuousClock.now
        /// One changed since: nothing more is shown until they are read.
        var secretsAreOld = false
        /// When last looked at, as `fields`.
        var isReplying = false
        /// What each of `sources` showed.
        var fields: [ChatEventSource.Fields] = []
    }

    private var sources: [ChatEventSource] { ParityFeatures.available.compactMap(\.events) }
    /// The chats followed.
    private var watched: [UUID: Watched] = [:]
    private var loop: Task<Void, Never>?

    /// How often a stored secret changed.
    private var secretChanges = 0

    private init() {
        NotificationCenter.default.addObserver(forName: .credentialsDidChange, object: nil, queue: .main) { note in
            let store = note.object as? CredentialStore ?? .shared
            MainActor.assumeIsolated { ChatEventWatcher.shared.secretsChanged(in: store) }
        }
    }

    /// A secret stored since a stream opened is masked too.
    private func secretsChanged(in store: CredentialStore) {
        secretChanges += 1
        for chat in watched.keys {
            watched[chat]?.secretsAreOld = true
            Task { @MainActor in
                await refreshSecrets(of: chat, store: store)
                sample(chat)
            }
        }
    }

    private func refreshSecrets(of chat: UUID, store: CredentialStore? = nil) async {
        let session = ChatSessionsManager.shared.session(for: chat) ?? watched[chat]?.chat
        guard let session else { return }
        watched[chat]?.secretsReadAt = .now
        let secrets = await secrets(for: session, store: store ?? watched[chat]?.store ?? .current)
        watched[chat]?.secrets = secrets
        watched[chat]?.secretsAreOld = false
        hub.setSecrets(secrets.values, hidesDetails: !secrets.isComplete, for: chat)
    }

    /// With what the features prepare for them. Read again when one changed
    /// meanwhile, so an older set never wins.
    private func secrets(for chat: ChatSessionData, store: CredentialStore = .current) async -> ToolSecrets {
        while true {
            let seen = secretChanges
            let secrets = await ToolSecrets.load(agentId: chat.agentId ?? Agent.defaultId, store: store)
            for source in sources { await source.prepare?(chat, secrets) }
            if seen == secretChanges { return secrets }
        }
    }

    /// Connects a stream `ChatEventHub.reserve` gave a place.
    func follow(_ chat: ChatSessionData, token: UUID, receiver: any ChatEventReceiver, lastEventId: String?) async {
        _ = await ChatMessageQueue.shared.messages(in: chat.id)
        // Last: nothing can change them between here and the first event.
        let secrets = await secrets(for: chat)
        let frame = frame(of: chat.id)
        if watched[chat.id] == nil {
            watched[chat.id] = Watched(chat: chat, secrets: secrets)
            let fields = fields(of: chat.id)
            watched[chat.id]?.fields = fields
        } else {
            watched[chat.id]?.secrets = secrets
            watched[chat.id]?.secretsAreOld = false
            // A change since the last look is an event for who followed already.
            sampleFields(chat.id)
        }
        watched[chat.id]?.isReplying = frame.reply != nil
        hub.join(
            chat.id,
            token: token,
            receiver: receiver,
            lastEventId: lastEventId,
            frame: frame,
            messages: ChatEventHub.json(ChatMessagesAPI.listed(in: chat.id)),
            fields: Self.members(watched[chat.id]?.fields ?? []),
            setAsideAt: ChatMessagesAPI.setAsideAt(chat.id),
            secrets: secrets.values,
            hidesDetails: !secrets.isComplete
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
            // The chat can have another agent by now.
            await refreshSecrets(of: chat)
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
        guard let wasReplying = watched[chat]?.isReplying else { return }
        if let entry = watched[chat], !entry.secrets.isComplete,
            ContinuousClock.now - entry.secretsReadAt > Self.secretsInterval
        {
            watched[chat]?.secretsReadAt = .now
            Task { await refreshSecrets(of: chat) }
        }
        sampleFields(chat)
        let frame = frame(of: chat)
        guard wasReplying || frame.reply != nil else { return }
        watched[chat]?.isReplying = frame.reply != nil
        hub.update(chat, to: frame)
    }

    private func fields(of chat: UUID) -> [ChatEventSource.Fields] {
        guard !sources.isEmpty, let entry = watched[chat] else { return [] }
        let current = ChatSessionsManager.shared.session(for: chat) ?? entry.chat
        return sources.map { $0.state(current, entry.secrets) }
    }

    private func sampleFields(_ chat: UUID) {
        guard let old = watched[chat]?.fields, watched[chat]?.secretsAreOld == false else { return }
        let new = fields(of: chat)
        let changed = zip(sources, zip(old, new)).filter { !($1.0 as NSDictionary).isEqual(to: $1.1) }
        guard !changed.isEmpty else { return }
        watched[chat]?.fields = new
        let events = changed.flatMap { source, fields in source.events(chat, fields.0, fields.1) }
        hub.fieldsChanged(
            events.map { ($0.name, ChatEventHub.json($0.data)) },
            fields: Self.members(new),
            in: chat
        )
    }

    private static func members(_ fields: [ChatEventSource.Fields]) -> String {
        ChatEventHub.members(fields.reduce(into: [:]) { all, one in all.merge(one) { first, _ in first } })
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
            let isReplying = watched.values.contains(where: \.isReplying)
            try? await Task.sleep(for: isReplying ? Self.replyInterval : Self.idleInterval)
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
            // The turn itself says no more than the Mac shows.
            let traced = ChatToolTraces.shared.current(.init(chat: chat, turn: turn.id))
            for call in turn.remoteToolActivity {
                var tool = tool(call, output: turn.remoteToolResults[call.id], turn: turn)
                if let traced, call.function.name != ToolDisplayName.ownerApprovalRowName {
                    // Not known there (yet): a subagent's own call.
                    guard let record = traced.call(call.id) else { continue }
                    tool.take(record)
                }
                frame.tools.append(tool)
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
            output: output,
            durationMs: output == nil ? nil : turn.toolCallDurations[call.id].map { Int(($0 * 1000).rounded()) }
        )
    }
}

extension ChatEventFrame.Tool {
    /// The arguments and results of a call another runtime made.
    fileprivate mutating func take(_ record: ChatToolCallRecord) {
        switch record.status {
        case .ok: status = .ok
        case .error: status = .error
        // `unknown` once the reply is over.
        case .pending: if status != .unknown { status = .running }
        }
        arguments = record.details.arguments ?? ""
        output = record.details.output
        durationMs = record.durationMs
        changes = record.details.changes
        isCut = record.details.truncated
    }
}
