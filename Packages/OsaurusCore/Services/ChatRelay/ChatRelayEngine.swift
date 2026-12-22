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

/// Why `hold` changed nothing.
public enum ChatRelayHoldError: Error, Equatable, Sendable, LocalizedError {
    /// No message with this id is waiting for a reply from the calling chat.
    case notPending(UUID)
    /// The message's sender said no reply is needed: there is nothing to
    /// defer.
    case noReplyNeeded(UUID)
    case noteTooLong(count: Int, limit: Int)

    public var errorDescription: String? {
        switch self {
        case .notPending(let id):
            return "Message \(id.uuidString.lowercased()) is not waiting for a reply from this chat. "
                + "chat_hold only works for a message another chat sent here that has not been answered yet. "
                + "Nothing was changed."
        case .noReplyNeeded(let id):
            return "Message \(id.uuidString.lowercased()) said no reply is needed, so there is nothing to hold "
                + "and no automatic acknowledgement to defer. You can still reply with chat_send and "
                + "in_reply_to whenever you like. Nothing was changed."
        case .noteTooLong(let count, let limit):
            return "The note is \(count) characters; the limit is \(limit). Nothing was changed."
        }
    }
}

/// Why `chat_create` started no chat.
public enum ChatRelayCreateError: Error, Equatable, Sendable, LocalizedError {
    /// The calling chat already started `limit` chats in the last hour.
    case rateLimited(limit: Int)

    public var errorDescription: String? {
        switch self {
        case .rateLimited(let limit):
            return "This chat has started \(limit) chats in the last hour, the most allowed. "
                + "No chat was created; try again later."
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
    /// Chats one chat may start with `chat_create` per `creationWindow`.
    static let maxChatsCreatedPerHour = 10
    static let creationWindow: TimeInterval = 3600
    /// Pending replies and unrecorded notes older than this are dropped
    /// (a held message is settled by its hold deadline instead).
    static let maxAge: TimeInterval = 7 * 24 * 3600
    /// How long `chat_hold` defers the automatic acknowledgement.
    static let holdDuration: TimeInterval = 24 * 3600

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

    /// Validates and delivers a message that wakes `toChatId`. `inReplyTo`
    /// makes it a reply whenever `fromChatId` is the receiver of that
    /// message and it goes back to the message's sender, whether the message
    /// is still waiting, already answered, acknowledged automatically, held
    /// or past its hold: it settles the message if still open, needs no
    /// answer, and is exempt from the loop guard. Any other send is a new
    /// message, owed a reply and counted by the guard; one that names an
    /// `inReplyTo` it may not answer (another chat's message, a chat a person
    /// pasted the message into, an unknown id) is delivered as a new message
    /// about that one, and the named message is left as it was. `replyNeeded` false (a new message
    /// only): the receiver is told no reply is needed, and gets no automatic
    /// acknowledgement, but a reply it sends anyway is still a reply.
    /// Returns the message delivered.
    @discardableResult
    func send(
        fromChatId: UUID,
        fromTitle: String,
        toChatId: UUID,
        body: String,
        inReplyTo: UUID?,
        replyNeeded: Bool = true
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
        // A reply never asks for another, so answering what is owed can't
        // start a loop.
        let answered = inReplyTo.flatMap { route(of: $0) }.flatMap {
            $0.toChatId == fromChatId && $0.fromChatId == toChatId ? $0 : nil
        }
        guard answered != nil || count < Self.maxAutomaticExchanges else {
            throw ChatRelaySendError.loopGuard(limit: Self.maxAutomaticExchanges)
        }
        let regarding = answered == nil ? inReplyTo : nil
        let message = ChatRelayMessage(
            fromChatId: fromChatId,
            fromTitle: fromTitle,
            toChatId: toChatId,
            body: validated,
            inReplyTo: answered?.messageId,
            regarding: regarding,
            replyNeeded: answered == nil ? replyNeeded : false,
            createdAt: now()
        )
        // "your message" only when the relay knows the receiver sent it.
        let regardsReceiversMessage =
            regarding.flatMap { route(of: $0) }.map { $0.fromChatId == toChatId } ?? false
        let text = ChatRelayFormatter.render(message, regardsReceiversMessage: regardsReceiversMessage)
        guard sink.wake(chatId: toChatId, text: text) else {
            throw ChatRelaySendError.notDelivered
        }
        if let answered {
            state.pendingReplies.removeAll { $0.id == answered.messageId }
        } else {
            state.exchangeCounts[key] = count + 1
        }
        if message.acceptsReply {
            state.pendingReplies.append(message)
            state.routes.append(
                ChatRelayRoute(
                    messageId: message.id,
                    fromChatId: fromChatId,
                    toChatId: toChatId,
                    createdAt: message.createdAt
                )
            )
        }
        persist(state)
        return message
    }

    /// Who sent the new message `id` to whom, while the relay remembers it.
    /// Pending messages count too, for state saved before routes were kept.
    private func route(of id: UUID) -> ChatRelayRoute? {
        if let route = state.routes.first(where: { $0.messageId == id }) { return route }
        return state.pendingReplies.first { $0.id == id }.map {
            ChatRelayRoute(messageId: $0.id, fromChatId: $0.fromChatId, toChatId: $0.toChatId, createdAt: $0.createdAt)
        }
    }

    // MARK: - Creating chats

    /// Throws `ChatRelayCreateError.rateLimited` when `chatId` may not start
    /// another chat yet.
    func checkCanCreate(by chatId: UUID) throws {
        let since = now().addingTimeInterval(-Self.creationWindow)
        let recent = state.createdChats.filter { $0.createdBy == chatId && $0.createdAt > since }.count
        guard recent < Self.maxChatsCreatedPerHour else {
            throw ChatRelayCreateError.rateLimited(limit: Self.maxChatsCreatedPerHour)
        }
    }

    /// Records that `createdBy` started `chatId`.
    func noteCreated(chatId: UUID, by createdBy: UUID) {
        state.createdChats.append(ChatRelayCreatedChat(chatId: chatId, createdBy: createdBy, createdAt: now()))
        persist(state)
    }

    /// The chat that started `chatId` with `chat_create`, if one did.
    func creator(of chatId: UUID) -> UUID? {
        state.createdChats.last { $0.chatId == chatId }?.createdBy
    }

    // MARK: - Holding

    /// `chatId` promises to answer `messageId` later. The message must be
    /// waiting for a reply from `chatId`. Its turn-end acknowledgement is
    /// deferred until `holdDuration` from now (holding again refreshes the
    /// deadline and note), and the sender gets a non-waking note saying a
    /// reply is coming. Returns the held message.
    @discardableResult
    func hold(messageId: UUID, chatId: UUID, note: String?) throws -> ChatRelayMessage {
        let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard trimmed.count <= ChatRelayFormatter.maxHoldNoteLength else {
            throw ChatRelayHoldError.noteTooLong(count: trimmed.count, limit: ChatRelayFormatter.maxHoldNoteLength)
        }
        guard let index = state.pendingReplies.firstIndex(where: { $0.id == messageId && $0.toChatId == chatId })
        else { throw ChatRelayHoldError.notPending(messageId) }
        guard state.pendingReplies[index].replyNeeded else { throw ChatRelayHoldError.noReplyNeeded(messageId) }
        let heldAt = now()
        let holdNote = trimmed.isEmpty ? nil : trimmed
        state.pendingReplies[index].hold = ChatRelayHold(
            heldAt: heldAt,
            note: holdNote,
            deadline: heldAt.addingTimeInterval(Self.holdDuration)
        )
        let held = state.pendingReplies[index]
        recordNote(
            ChatRelayMessage(
                fromChatId: chatId,
                fromTitle: sink.title(of: chatId) ?? "",
                toChatId: held.fromChatId,
                body: "",
                inReplyTo: held.id,
                createdAt: heldAt,
                notice: .working(note: holdNote)
            )
        )
        persist(state)
        return held
    }

    /// Held messages past their deadline get the automatic acknowledgement
    /// they were spared at turn end, worded for the missed hold.
    func expireHolds() {
        let current = now()
        let expired = state.pendingReplies.filter { ($0.hold?.deadline).map { $0 <= current } ?? false }
        guard !expired.isEmpty else { return }
        let ids = Set(expired.map(\.id))
        state.pendingReplies.removeAll { ids.contains($0.id) }
        for message in expired {
            recordNote(
                ChatRelayMessage(
                    fromChatId: message.toChatId,
                    fromTitle: sink.title(of: message.toChatId) ?? "",
                    toChatId: message.fromChatId,
                    body: "",
                    inReplyTo: message.id,
                    isAutoAck: true,
                    createdAt: current,
                    notice: .holdExpired
                )
            )
        }
        persist(state)
    }

    /// Writes `note` into its chat without waking it, or keeps it for the
    /// chat's next turn end when the chat is busy.
    private func recordNote(_ note: ChatRelayMessage) {
        if sink.record(chatId: note.toChatId, text: ChatRelayFormatter.render(note)) == .busy {
            state.unrecordedNotes.append(note)
        }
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
    /// transcript (`delivered`), that needs a reply, and that it did not
    /// answer and did not hold, gets an automatic acknowledgement back to its
    /// sender, recorded without waking it. A message that needs no reply
    /// stays open for one until it is answered or pruned. Notes waiting for this chat to be idle are written now, and
    /// expired holds (any chat) are settled.
    func turnEnded(chatId: UUID, delivered: (ChatRelayMessage) -> Bool) {
        expireHolds()
        var changed = flushNotes(for: chatId)
        let unanswered = state.pendingReplies.filter {
            $0.toChatId == chatId && $0.replyNeeded && $0.hold == nil && delivered($0)
        }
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
                recordNote(ack)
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

    /// Drops unheld pending replies, notes and routes older than `maxAge`.
    func prune() {
        let cutoff = now().addingTimeInterval(-Self.maxAge)
        let before = state
        state.pendingReplies.removeAll { $0.hold == nil && $0.createdAt < cutoff }
        state.unrecordedNotes.removeAll { $0.createdAt < cutoff }
        state.routes.removeAll { $0.createdAt < cutoff }
        if state != before { persist(state) }
    }
}
