// Copyright © 2026 osaurus.

import Foundation

/// How writing a note into a chat without waking it went.
public enum ChatRelayRecordOutcome: Sendable, Equatable {
    case recorded
    /// The chat is running a turn: try again when it ends.
    case busy
    /// The chat no longer exists: nothing will ever take it.
    case gone
}

/// Where the relay's messages go. The app's sink (`ChatRelayLiveSink`)
/// reaches real chats; tests pass a recording fake.
@MainActor
protocol ChatRelayDeliverySink: AnyObject {
    /// Delivers `text` as a new turn that starts a model run in `chatId`:
    /// now when idle, when free when busy, resumed in the background when
    /// closed. False when the chat won't take it.
    func wake(chatId: UUID, text: String) -> Bool
    /// Appends `text` to `chatId`'s transcript without starting a run.
    func record(chatId: UUID, text: String) -> ChatRelayRecordOutcome
    /// The chat's current title, nil when unknown.
    func title(of chatId: UUID) -> String?
}

/// Why `send` delivered nothing.
public enum ChatRelaySendError: Error, Equatable, Sendable, LocalizedError {
    case invalidBody(ChatRelayError)
    /// The sender addressed its own chat.
    case isSender
    /// The two chats have had `limit` automatic exchanges with no
    /// human-typed turn in either.
    case loopGuard(limit: Int)
    /// The receiving chat would not take the message (it has been woken too
    /// many times in a row by background results).
    case notDelivered

    public var errorDescription: String? {
        switch self {
        case .invalidBody(.emptyBody):
            return "The message is empty."
        case .invalidBody(.bodyTooLong(let count, let limit)):
            return "The message is \(count) characters; the limit is \(limit)."
        case .isSender:
            return "A chat can't send a message to itself."
        case .loopGuard(let limit):
            return "These two chats have exchanged \(limit) messages with no one typing in either. "
                + "Nothing was sent; a person has to write in one of them before they can message each other again."
        case .notDelivered:
            return "The receiving chat has been woken too many times in a row without a person typing in it. "
                + "Nothing was sent."
        }
    }
}

/// The relay's decisions, with no UI: the loop guard, which messages are
/// owed a reply, and what happens when a chat's turn ends. Every change is
/// handed to `persist`; deliveries go to the injected sink.
@MainActor
final class ChatRelayEngine {
    /// Automatic exchanges (waking messages, either direction) allowed
    /// between two chats with no human-typed turn in either.
    static let maxAutomaticExchanges = 3
    /// Pending replies and unrecorded notes older than this are dropped.
    static let maxAge: TimeInterval = 7 * 24 * 3600

    private(set) var state: ChatRelayState
    private let sink: ChatRelayDeliverySink
    private let persist: (ChatRelayState) -> Void
    private let now: () -> Date

    init(
        state: ChatRelayState,
        sink: ChatRelayDeliverySink,
        persist: @escaping (ChatRelayState) -> Void,
        now: @escaping () -> Date = Date.init
    ) {
        self.state = state
        self.sink = sink
        self.persist = persist
        self.now = now
    }

    // MARK: - Sending

    /// Validates and delivers a message that wakes `toChatId`. A new message
    /// (`inReplyTo` nil) is owed a reply; a reply settles the message it
    /// answers. Returns the message delivered.
    @discardableResult
    func send(
        fromChatId: UUID,
        fromTitle: String,
        toChatId: UUID,
        body: String,
        inReplyTo: UUID?
    ) throws -> ChatRelayMessage {
        let validated: String
        do {
            validated = try ChatRelayFormatter.validatedBody(body)
        } catch let error as ChatRelayError {
            throw ChatRelaySendError.invalidBody(error)
        }
        guard fromChatId != toChatId else { throw ChatRelaySendError.isSender }
        let key = ChatRelayState.pairKey(fromChatId, toChatId)
        let count = state.exchangeCounts[key] ?? 0
        guard count < Self.maxAutomaticExchanges else {
            throw ChatRelaySendError.loopGuard(limit: Self.maxAutomaticExchanges)
        }
        let message = ChatRelayMessage(
            fromChatId: fromChatId,
            fromTitle: fromTitle,
            toChatId: toChatId,
            body: validated,
            inReplyTo: inReplyTo,
            createdAt: now()
        )
        guard sink.wake(chatId: toChatId, text: ChatRelayFormatter.render(message)) else {
            throw ChatRelaySendError.notDelivered
        }
        state.exchangeCounts[key] = count + 1
        if let answered = inReplyTo {
            state.pendingReplies.removeAll {
                $0.id == answered && $0.toChatId == fromChatId && $0.fromChatId == toChatId
            }
        }
        if message.requiresReply {
            state.pendingReplies.append(message)
        }
        persist(state)
        return message
    }

    // MARK: - Turns

    /// A person typed in `chatId`: every pair it is part of starts over.
    func noteHumanTurn(chatId: UUID) {
        let id = chatId.uuidString.lowercased()
        let before = state.exchangeCounts.count
        state.exchangeCounts = state.exchangeCounts.filter { key, _ in
            !key.split(separator: "|").contains { $0 == id }
        }
        if state.exchangeCounts.count != before { persist(state) }
    }

    /// `chatId` finished a turn. Each message it was sent, that is in its
    /// transcript (`delivered`) and that it did not answer, gets an automatic
    /// acknowledgement back to its sender, recorded without waking it. Notes
    /// waiting for this chat to be idle are written now.
    func turnEnded(chatId: UUID, delivered: (ChatRelayMessage) -> Bool) {
        var changed = flushNotes(for: chatId)
        let unanswered = state.pendingReplies.filter { $0.toChatId == chatId && delivered($0) }
        if !unanswered.isEmpty {
            changed = true
            let ids = Set(unanswered.map(\.id))
            state.pendingReplies.removeAll { ids.contains($0.id) }
            let title = sink.title(of: chatId) ?? ""
            for message in unanswered {
                let ack = ChatRelayMessage(
                    fromChatId: chatId,
                    fromTitle: title,
                    toChatId: message.fromChatId,
                    body: "",
                    inReplyTo: message.id,
                    isAutoAck: true,
                    createdAt: now()
                )
                if sink.record(chatId: ack.toChatId, text: ChatRelayFormatter.render(ack)) == .busy {
                    state.unrecordedNotes.append(ack)
                }
            }
        }
        if changed { persist(state) }
    }

    /// Writes the notes waiting for `chatId` (every chat when nil). Returns
    /// whether the state changed.
    @discardableResult
    func flushNotes(for chatId: UUID?) -> Bool {
        var kept: [ChatRelayMessage] = []
        var changed = false
        for note in state.unrecordedNotes {
            guard chatId == nil || note.toChatId == chatId else {
                kept.append(note)
                continue
            }
            if sink.record(chatId: note.toChatId, text: ChatRelayFormatter.render(note)) == .busy {
                kept.append(note)
            } else {
                changed = true
            }
        }
        state.unrecordedNotes = kept
        if changed, chatId == nil { persist(state) }
        return changed
    }

    /// Drops pending replies and notes older than `maxAge`.
    func prune() {
        let cutoff = now().addingTimeInterval(-Self.maxAge)
        let before = state
        state.pendingReplies.removeAll { $0.createdAt < cutoff }
        state.unrecordedNotes.removeAll { $0.createdAt < cutoff }
        if state != before { persist(state) }
    }
}
