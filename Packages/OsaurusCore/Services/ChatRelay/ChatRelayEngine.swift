// Copyright © 2026 osaurus.

import Foundation
import os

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

/// Why `send` accepted nothing. Only caller mistakes: a valid message to
/// another chat is always accepted, delivered now or queued.
public enum ChatRelaySendError: Error, Equatable, Sendable, LocalizedError {
    case invalidBody(ChatRelayError)
    /// The sender addressed its own chat.
    case isSender

    public var errorDescription: String? {
        switch self {
        case .invalidBody(.emptyBody):
            return "The message is empty."
        case .invalidBody(.bodyTooLong(let count, let limit)):
            return "The message is \(count) characters; the limit is \(limit)."
        case .isSender:
            return "A chat can't send a message to itself."
        }
    }
}

/// What became of an accepted message.
public enum ChatRelayDelivery: Equatable, Sendable {
    /// Handed to the receiving chat: it starts a turn there now, or when the
    /// chat's current turn ends.
    case delivered
    /// Kept in the receiver's queue. `position` 1 is next; `reason` is why
    /// the queue is waiting.
    case queued(position: Int, reason: ChatRelayQueueReason)
}

/// An accepted message and what became of it.
public struct ChatRelaySendReceipt: Equatable, Sendable {
    public let message: ChatRelayMessage
    public let delivery: ChatRelayDelivery

    public init(message: ChatRelayMessage, delivery: ChatRelayDelivery) {
        self.message = message
        self.delivery = delivery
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

/// The relay's decisions, with no UI: the loop guard, the per-receiver
/// queue, which messages are owed a reply, and what happens when a chat's
/// turn ends. Every change is handed to `persist`; deliveries go to the
/// injected sink.
///
/// Every valid message is accepted. It is handed to its receiver only when
/// no earlier message for that receiver is still queued, so each chat gets
/// its messages in the order they were sent, whoever sent them. A message
/// that can't go yet (the loop guard paused its pair, or the receiver won't
/// be woken again until a person types there) waits in `state.queued`, and
/// the queue drains in order when that changes.
@MainActor
final class ChatRelayEngine {
    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "chat.relay")

    /// Automatic exchanges (waking messages, either direction) allowed
    /// between two chats with no human-typed turn in either. Past it, new
    /// messages between them wait in the queue.
    nonisolated static let maxAutomaticExchanges = 3
    /// Chats one chat may start with `chat_create` per `creationWindow`.
    static let maxChatsCreatedPerHour = 10
    static let creationWindow: TimeInterval = 3600
    /// Pending replies and unrecorded notes older than this are dropped
    /// (a held message is settled by its hold deadline instead).
    static let maxAge: TimeInterval = 7 * 24 * 3600
    /// How long `chat_hold` defers the automatic acknowledgement.
    static let holdDuration: TimeInterval = 24 * 3600
    /// A queued message still waiting after this long is dropped, and logged:
    /// its receiver has had a week in which no person typed there or
    /// delivered it.
    static let maxQueuedAge: TimeInterval = 7 * 24 * 3600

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

    /// `submit`, for callers that only need the message.
    @discardableResult
    func send(
        fromChatId: UUID,
        fromTitle: String,
        toChatId: UUID,
        body: String,
        inReplyTo: UUID?,
        replyNeeded: Bool = true
    ) throws -> ChatRelayMessage {
        try submit(
            fromChatId: fromChatId,
            fromTitle: fromTitle,
            toChatId: toChatId,
            body: body,
            inReplyTo: inReplyTo,
            replyNeeded: replyNeeded
        ).message
    }

    /// Validates and accepts a message that wakes `toChatId`: it is handed
    /// over now when nothing is waiting ahead of it, else queued (see the
    /// type's note). Throws only for an invalid body or a send to the
    /// sender's own chat. `inReplyTo`
    /// makes it a reply whenever `fromChatId` is the receiver of that
    /// message and it goes back to the message's sender, whether the message
    /// is still waiting, already answered, acknowledged automatically, held
    /// or past its hold: it settles the message if still open, needs no
    /// answer, and is never paused by the loop guard. Any other send is a new
    /// message, owed a reply and counted by the guard; one that names an
    /// `inReplyTo` it may not answer (another chat's message, a chat a person
    /// pasted the message into, an unknown id) is a new message about that
    /// one, and the named message is left as it was. `replyNeeded` false (a
    /// new message only): the receiver is told no reply is needed, and gets
    /// no automatic acknowledgement, but a reply it sends anyway is still a
    /// reply.
    func submit(
        fromChatId: UUID,
        fromTitle: String,
        toChatId: UUID,
        body: String,
        inReplyTo: UUID?,
        replyNeeded: Bool = true
    ) throws -> ChatRelaySendReceipt {
        let validated: String
        do {
            validated = try ChatRelayFormatter.validatedBody(body)
        } catch let error as ChatRelayError {
            throw ChatRelaySendError.invalidBody(error)
        }
        guard fromChatId != toChatId else { throw ChatRelaySendError.isSender }
        // A reply never asks for another, so answering what is owed can't
        // start a loop.
        let answered = inReplyTo.flatMap { route(of: $0) }.flatMap {
            $0.toChatId == fromChatId && $0.fromChatId == toChatId ? $0 : nil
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
        // Accepted: the bookkeeping is done now, whether it goes now or
        // later. A pending reply is only acknowledged once it is in the
        // receiver's transcript (`turnEnded`), so a queued one is safe.
        if let answered {
            state.pendingReplies.removeAll { $0.id == answered.messageId }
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
        state.queued.append(ChatRelayQueuedMessage(message: message, text: text, queuedAt: message.createdAt))
        drainQueue(for: toChatId)
        persist(state)
        return ChatRelaySendReceipt(message: message, delivery: delivery(of: message.id, to: toChatId))
    }

    // MARK: - Queue

    /// Where `messageId` stands: delivered once it left the queue.
    private func delivery(of messageId: UUID, to receiver: UUID) -> ChatRelayDelivery {
        let line = state.queued.filter { $0.message.toChatId == receiver }
        guard let index = line.firstIndex(where: { $0.message.id == messageId }) else { return .delivered }
        return .queued(position: index + 1, reason: line.first?.reason ?? .wakeLimit)
    }

    /// Messages waiting for `chatId`, oldest first.
    func queuedMessages(for chatId: UUID) -> [ChatRelayQueuedMessage] {
        state.queued.filter { $0.message.toChatId == chatId }
    }

    /// Waiting messages per receiving chat.
    var waitingCounts: [UUID: Int] {
        state.queued.reduce(into: [:]) { $0[$1.message.toChatId, default: 0] += 1 }
    }

    /// Hands `receiver`'s queued messages over in order until one can't go:
    /// a new message whose pair is at the loop guard's limit (unless a
    /// person released it), or one the receiver won't be woken for. The
    /// first that can't go records why, and everything behind it waits.
    /// Returns whether anything changed; the caller persists.
    @discardableResult
    private func drainQueue(for receiver: UUID) -> Bool {
        var changed = false
        while let index = state.queued.firstIndex(where: { $0.message.toChatId == receiver }) {
            let item = state.queued[index]
            let message = item.message
            let key = ChatRelayState.pairKey(message.fromChatId, receiver)
            let count = state.exchangeCounts[key] ?? 0
            let counted = message.inReplyTo == nil && !item.released
            if counted, count >= Self.maxAutomaticExchanges {
                changed = setReason(.loopPause, at: index) || changed
                break
            }
            guard sink.wake(chatId: receiver, text: item.text) else {
                changed = setReason(.wakeLimit, at: index) || changed
                break
            }
            state.queued.remove(at: index)
            if counted { state.exchangeCounts[key] = count + 1 }
            changed = true
        }
        return changed
    }

    private func setReason(_ reason: ChatRelayQueueReason, at index: Int) -> Bool {
        guard state.queued[index].reason != reason else { return false }
        state.queued[index].reason = reason
        return true
    }

    /// Tries every receiver's queue again, oldest receiver first. Called at
    /// turn ends, after a human turn, on a timer while anything waits, and
    /// at launch.
    func drainQueues() {
        var receivers: [UUID] = []
        for item in state.queued where !receivers.contains(item.message.toChatId) {
            receivers.append(item.message.toChatId)
        }
        var changed = false
        for receiver in receivers {
            changed = drainQueue(for: receiver) || changed
        }
        if changed { persist(state) }
    }

    /// The owner chose Deliver Waiting Messages for `chatId`: every message
    /// waiting for it is released from the loop guard's pause and the queue
    /// drains in order. (The service resets the receiver's wake limit first.)
    func deliverWaiting(to chatId: UUID) {
        guard state.queued.contains(where: { $0.message.toChatId == chatId }) else { return }
        for index in state.queued.indices where state.queued[index].message.toChatId == chatId {
            state.queued[index].released = true
        }
        drainQueue(for: chatId)
        persist(state)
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

    /// A person typed in `chatId`: every pair it is part of starts over, the
    /// messages waiting between it and any other chat are released from the
    /// loop guard's pause, and every queue is tried again (the service has
    /// already reset this chat's wake limit).
    func noteHumanTurn(chatId: UUID) {
        let id = chatId.uuidString.lowercased()
        let before = state
        state.exchangeCounts = state.exchangeCounts.filter { key, _ in
            !key.split(separator: "|").contains { $0 == id }
        }
        for index in state.queued.indices {
            let message = state.queued[index].message
            if message.fromChatId == chatId || message.toChatId == chatId {
                state.queued[index].released = true
            }
        }
        drainQueues()
        if state != before { persist(state) }
    }

    /// `chatId` finished a turn. Each message it was sent, that is in its
    /// transcript (`delivered`), that needs a reply, and that it did not
    /// answer and did not hold, gets an automatic acknowledgement back to its
    /// sender, recorded without waking it. A message that needs no reply
    /// stays open for one until it is answered or pruned. Notes waiting for
    /// this chat to be idle are written now, expired holds (any chat) are
    /// settled, and queued messages (any chat) are tried again.
    func turnEnded(chatId: UUID, delivered: (ChatRelayMessage) -> Bool) {
        defer { drainQueues() }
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

    /// Drops unheld pending replies, notes and routes older than `maxAge`,
    /// and logs and drops queued messages older than `maxQueuedAge`.
    func prune() {
        let cutoff = now().addingTimeInterval(-Self.maxAge)
        let before = state
        state.pendingReplies.removeAll { $0.hold == nil && $0.createdAt < cutoff }
        state.unrecordedNotes.removeAll { $0.createdAt < cutoff }
        state.routes.removeAll { $0.createdAt < cutoff }
        let queueCutoff = now().addingTimeInterval(-Self.maxQueuedAge)
        for item in state.queued where item.queuedAt < queueCutoff {
            Self.log.notice(
                """
                dropped queued message \(item.message.id, privacy: .public) from \
                \(item.message.fromChatId, privacy: .public) to \(item.message.toChatId, privacy: .public): \
                still waiting after 7 days
                """
            )
        }
        state.queued.removeAll { $0.queuedAt < queueCutoff }
        if state != before { persist(state) }
    }
}
