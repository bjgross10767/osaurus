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
    /// Offers `text` to `chatId` as a new turn that starts a model run,
    /// resuming the chat in the background when it is closed. `done` is
    /// called once, before this returns or later, and says `accepted` only
    /// when the turn is really in the chat.
    /// `trust` is what the turn is started with.
    func wake(
        chatId: UUID,
        text: String,
        trust: AgentTurnTrust,
        done: @escaping @MainActor (HostTurnOutcome) -> Void
    )
    /// Who `chatId` acts as now, nil when the chat is unknown.
    func sender(_ chatId: UUID) -> ChatRelaySender?
    /// The agent that would take a message to `chatId`.
    func receiver(_ chatId: UUID) -> ChatRelayReceiver
    /// Asks the owner to allow `message`. `done` gets nil when nobody
    /// answered; the message then waits and is asked about again.
    func askOwner(
        _ message: ChatRelayMessage,
        sender: ChatRelaySender,
        receiver: ChatRelayReceiver,
        done: @escaping @MainActor (Bool?) -> Void
    )
    /// Takes back the card about `messageId`; its `done` may still be called.
    func withdrawCard(about messageId: UUID)
    /// Whether every chat is listed yet. Until then a chat `sender` doesn't
    /// know may still turn up.
    var knowsAllChats: Bool { get }
    /// Which of `texts` (by message id) are in `chatId`'s stored transcript,
    /// where a crash can't lose them. Nil when it can't be read now.
    func findSaved(
        _ texts: [UUID: String],
        in chatId: UUID,
        done: @escaping @MainActor (Set<UUID>?) -> Void
    )
    /// Appends `text` to `chatId`'s transcript without starting a run.
    func record(chatId: UUID, text: String) -> ChatRelayRecordOutcome
    /// The chat's current title, nil when unknown.
    func title(of chatId: UUID) -> String?
    /// An agent's own level now.
    func agentLevel(_ agentId: UUID?) -> AgentTrustLevel
}

/// The agent of a receiving chat, for `AgentStartPolicy`.
struct ChatRelayReceiver: Equatable, Sendable {
    let agentId: UUID?
    let level: AgentTrustLevel
    /// It can run a turn without its own shell. A harness that can't gets no
    /// reply from a lower agent without the owner's Allow.
    let canLimitTurn: Bool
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
    /// In the receiving chat, which has started a turn on it.
    case delivered
    /// Kept in the receiver's queue, and delivered without anyone acting.
    /// `position` 1 is next; `reason` is why the queue is waiting.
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

/// The relay's decisions, with no UI: the per-receiver queue, pacing, which
/// messages are owed a reply, and what happens when a chat's turn ends.
/// Every change is handed to `persist`; deliveries go to the injected sink.
///
/// Every valid message is accepted and saved before it is offered to its
/// receiver. All messages waiting for a chat go in one turn, in the order
/// they were sent, whoever sent them, up to a size cap. A message leaves
/// `state.queued` only once it is in the receiver's stored transcript; one
/// the receiver can't take yet stays and is offered again.
///
/// Two chats that keep messaging each other with no person typing in either
/// are paced: past `freeExchanges` the next new message between them waits
/// out a growing delay. Nothing is ever refused for it. A message from
/// anyone else, or a reply, is not paced; it takes the paced messages
/// waiting ahead of it along in its turn, so nobody waits for a slow pair.
@MainActor
final class ChatRelayEngine {
    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "chat.relay")

    /// Turns two chats may start in each other with new messages, with no
    /// person typing in either, before pacing begins.
    nonisolated static let freeExchanges = 3
    /// The first pacing delay. It doubles with every further exchange.
    nonisolated static let firstPaceDelay: TimeInterval = 15
    /// The longest pacing delay.
    nonisolated static let maxPaceDelay: TimeInterval = 180
    /// Most text one turn carries when several messages wait, and most
    /// messages. The rest goes in the next turn. A single message always fits.
    nonisolated static let maxBatchCharacters = 24_000
    nonisolated static let maxBatchMessages = 20
    /// Deliveries a receiver may begin and lose before its message goes back
    /// to the sender: the first and three more, each after a longer rest.
    nonisolated static let maxFailedAttempts = 4
    /// Chats one chat may start with `chat_create` per `creationWindow`.
    static let maxChatsCreatedPerHour = 10
    static let creationWindow: TimeInterval = 3600
    /// Delivered messages still open for a reply, and routes, are forgotten
    /// after this long (a held message is settled by its hold deadline
    /// instead). Queued messages and unwritten notes never expire.
    static let maxAge: TimeInterval = 7 * 24 * 3600
    /// How long `chat_hold` defers the automatic acknowledgement.
    static let holdDuration: TimeInterval = 24 * 3600

    private(set) var state: ChatRelayState
    private let sink: ChatRelayDeliverySink
    private let persist: (ChatRelayState) -> Void
    private let now: () -> Date
    /// Receivers with an offer or a transcript check under way.
    private var working: Set<UUID> = []
    /// Those of `working` that are being offered a turn.
    private var starting: Set<UUID> = []
    /// Receivers whose saved queue was loaded from disk and has not been
    /// compared with the transcript yet: the last launch may have ended
    /// between a turn being saved and its messages leaving the queue.
    private var unchecked: Set<UUID>
    /// The pairs whose new messages started a chat's current turn. The pause
    /// between two of its turns is counted from the end of that turn.
    private var turnPairs: [UUID: Set<String>] = [:]
    /// Messages the owner is being asked about, by message id.
    /// Each with an id of its own, so a card taken back answers for nothing.
    private var asking: [UUID: UUID] = [:]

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
        self.unchecked = Set(state.queued.map(\.message.toChatId))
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

    /// Validates and accepts a message for `toChatId`: it is saved, then
    /// offered to the chat with everything waiting ahead of it (see the
    /// type's note). Throws only for an invalid body or a send to the
    /// sender's own chat. `inReplyTo` makes it a reply whenever `fromChatId`
    /// is the receiver of that message and it goes back to the message's
    /// sender, whether the message is still waiting, already answered,
    /// acknowledged automatically, held or past its hold: it settles the
    /// message if still open, needs no answer, and is never paced. Any other
    /// send is a new message, owed a reply and paced; one that names an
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
        var answered = inReplyTo.flatMap { route(of: $0) }.flatMap {
            $0.toChatId == fromChatId && $0.fromChatId == toChatId ? $0 : nil
        }
        let sender = sink.sender(fromChatId) ?? ChatRelaySender(agentId: nil, level: .restricted)
        let isLower = AgentStartPolicy.mayStart(caller: sender.level, target: sink.receiver(toChatId).level) != .allowed
        // A lower agent may answer what a higher one asked, once. Anything
        // more it sends there is a new message, and needs the owner.
        if isLower, answered?.expectsReply != true { answered = nil }
        if let answered, let index = state.routes.firstIndex(where: { $0.messageId == answered.messageId }) {
            state.routes[index].expectsReply = false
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
                    createdAt: message.createdAt,
                    expectsReply: message.replyNeeded
                )
            )
        }
        var item = ChatRelayQueuedMessage(message: message, text: text, queuedAt: message.createdAt)
        item.sender = sender
        item.isExpectedReply = answered != nil
        if isLower { item.markLower(sender.level) }
        state.queued.append(item)
        // Saved before it is offered: from here a crash can't lose it.
        persist(state)
        drainQueue(for: toChatId)
        return ChatRelaySendReceipt(message: message, delivery: delivery(of: message.id, to: toChatId))
    }

    // MARK: - Queue

    /// Where `messageId` stands: delivered once the receiver has it.
    private func delivery(of messageId: UUID, to receiver: UUID) -> ChatRelayDelivery {
        if state.queued.contains(where: { $0.message.id == messageId && $0.awaitsOwner }) {
            return .queued(position: 1, reason: .approval)
        }
        let line = queuedMessages(for: receiver)
        guard let index = line.firstIndex(where: { $0.message.id == messageId }) else { return .delivered }
        let reason = starting.contains(receiver) ? .starting : line.first?.reason ?? .busy
        return .queued(position: index + 1, reason: reason)
    }

    /// Messages waiting for `chatId`, oldest first, without those that wait
    /// for the owner.
    func queuedMessages(for chatId: UUID) -> [ChatRelayQueuedMessage] {
        state.queued.filter { $0.message.toChatId == chatId && !$0.handedOver && !$0.awaitsOwner }
    }

    /// Waiting messages per receiving chat.
    var waitingCounts: [UUID: Int] {
        state.queued.reduce(into: [:]) { counts, item in
            if !item.handedOver { counts[item.message.toChatId, default: 0] += 1 }
        }
    }

    /// Settles what is known to be saved, then offers `receiver` its waiting
    /// messages. One offer at a time; its answer comes to `answered`.
    private func drainQueue(for receiver: UUID) {
        guard !working.contains(receiver) else { return }
        if unchecked.contains(receiver) || state.queued.contains(where: { $0.isHandedOver(to: receiver) }) {
            checkSaved(receiver)
        } else {
            offer(to: receiver)
        }
    }

    /// Offers `receiver` its waiting messages as one turn, when at least one
    /// of them is due.
    private func offer(to receiver: UUID) {
        guard !working.contains(receiver) else { return }
        // Saved by a version that kept no levels: judged once its sender's
        // chat is listed.
        guard sink.knowsAllChats || !hasUnknownSender(for: receiver) else { return setReason(.busy, for: receiver) }
        checkTrust(for: receiver)
        let line = queuedMessages(for: receiver)
        guard !line.isEmpty else { return }
        let current = now()
        guard line.contains(where: { dueDate(of: $0.message) <= current }) else {
            setReason(.paced, for: receiver)
            return
        }
        // A reply nobody checked runs with less, so it never shares a turn.
        let agent = sink.receiver(receiver)
        let limited = isLimited(line[0], for: agent)
        let batch = Self.batch(from: Array(line.prefix { isLimited($0, for: agent) == limited }))
        let trust = AgentTurnTrust(level: batch.map(level(behind:)).min() ?? .restricted, isLimited: limited)
        working.insert(receiver)
        starting.insert(receiver)
        sink.wake(chatId: receiver, text: ChatRelayFormatter.turnText(batch.map(\.text)), trust: trust) {
            [weak self] outcome in
            self?.answered(outcome, batch: batch, receiver: receiver)
        }
    }

    // MARK: - Trust

    private func hasUnknownSender(for receiver: UUID) -> Bool {
        state.queued.contains {
            $0.message.toChatId == receiver && !$0.handedOver && $0.message.notice == nil && $0.sender == nil
                && sink.sender($0.message.fromChatId) == nil
        }
    }

    /// Whether the sender's agent may reach `receiver`, only not from its chat
    /// now: a less trusted agent wrote there.
    private func isLoweredChat(_ item: ChatRelayQueuedMessage, for receiver: ChatRelayReceiver) -> Bool {
        AgentStartPolicy.mayStart(caller: item.sender.map { sink.agentLevel($0.agentId) }, target: receiver.level)
            == .allowed
    }

    /// The level a message acts with: the sender's when it was sent, or its
    /// agent's now if that is lower. The host's own notices have none to lose.
    private func level(behind item: ChatRelayQueuedMessage) -> AgentTrustLevel {
        guard item.message.notice == nil else { return .full }
        guard let sender = item.sender ?? sink.sender(item.message.fromChatId) else { return .restricted }
        return min(sender.level, sink.agentLevel(sender.agentId))
    }

    private func isLower(_ item: ChatRelayQueuedMessage, than receiver: ChatRelayReceiver) -> Bool {
        AgentStartPolicy.mayStart(caller: level(behind: item), target: receiver.level) != .allowed
    }

    private func isConsented(_ item: ChatRelayQueuedMessage, for receiver: ChatRelayReceiver) -> Bool {
        item.consent.map { $0.agentId == receiver.agentId && receiver.level <= $0.level } ?? false
    }

    /// Whether the message may go only in a turn with less than the usual
    /// rights: the expected reply of a lower agent.
    private func isLimited(_ item: ChatRelayQueuedMessage, for receiver: ChatRelayReceiver) -> Bool {
        isLower(item, than: receiver) && !isConsented(item, for: receiver)
    }

    /// Decides again, at every offer, which of `receiver`'s messages wait for
    /// the owner: a message can wait on disk while levels change. Asks about
    /// each that does.
    private func checkTrust(for receiver: UUID) {
        let agent = sink.receiver(receiver)
        let before = state
        for index in state.queued.indices
        where state.queued[index].message.toChatId == receiver && !state.queued[index].handedOver {
            let item = state.queued[index]
            let lower = isLower(item, than: agent)
            if lower { state.queued[index].markLower(level(behind: item)) } else { state.queued[index].clearLower() }
            // A lowered chat's reply would limit the chat that asked, and that
            // one's replies the next. It waits instead, so a limit never
            // spreads past the chat that asked the lower agent.
            let goesLimited = item.isExpectedReply && agent.canLimitTurn && !isLoweredChat(item, for: agent)
            let waits = lower && !isConsented(item, for: agent) && !goesLimited
            state.queued[index].awaitsOwner = waits
            if waits { state.queued[index].reason = .approval }
            if waits, !item.awaitsOwner, item.isExpectedReply {
                recordNote(notice(about: item.message, .working(note: nil), .replyAwaitsOwner))
            }
        }
        if state != before { persist(state) }
        withdrawUnneededCards()
        for item in state.queued where item.message.toChatId == receiver && item.awaitsOwner {
            askOwner(about: item, receiver: agent)
        }
    }

    private func askOwner(about item: ChatRelayQueuedMessage, receiver: ChatRelayReceiver) {
        let id = item.message.id
        guard asking[id] == nil else { return }
        let card = UUID()
        asking[id] = card
        let agentId = (item.sender ?? sink.sender(item.message.fromChatId))?.agentId
        let sender = ChatRelaySender(agentId: agentId, level: level(behind: item))
        sink.askOwner(item.message, sender: sender, receiver: receiver) { [weak self] allowed in
            guard let self, self.asking[id] == card else { return }
            self.asking[id] = nil
            // Raising the sender or lowering the receiver may have let it go meanwhile.
            guard let allowed,
                let index = self.state.queued.firstIndex(where: { $0.message.id == id && $0.awaitsOwner })
            else { return }
            guard allowed else {
                Self.log.notice("the owner declined \(id, privacy: .public)")
                return self.returnToSenders([id], failed: false, declined: true)
            }
            self.state.queued[index].allow(ChatRelayConsent(agentId: receiver.agentId, level: receiver.level))
            // The wait was the owner's, not the pair's.
            self.persist(self.state)
            self.drainQueue(for: item.message.toChatId)
        }
    }

    /// Takes back each card whose message no longer waits for the owner.
    private func withdrawUnneededCards() {
        let waiting = Set(state.queued.filter(\.awaitsOwner).map(\.message.id))
        for id in asking.keys where !waiting.contains(id) {
            asking[id] = nil
            sink.withdrawCard(about: id)
        }
    }

    /// The host's own words, to the chat that asked, about the reply to it.
    private func notice(
        about reply: ChatRelayMessage,
        _ notice: ChatRelayNotice,
        _ detail: ChatRelayNoticeDetail
    ) -> ChatRelayMessage {
        var message = ChatRelayMessage(
            fromChatId: reply.fromChatId,
            fromTitle: "",
            toChatId: reply.toChatId,
            body: "",
            inReplyTo: reply.inReplyTo,
            createdAt: now(),
            notice: notice
        )
        message.detail = detail
        return message
    }

    /// The messages from the front of `line` that fit in one turn.
    static func batch(from line: [ChatRelayQueuedMessage]) -> [ChatRelayQueuedMessage] {
        var batch: [ChatRelayQueuedMessage] = []
        var characters = 0
        for item in line.prefix(maxBatchMessages) {
            characters += item.text.count
            if !batch.isEmpty, characters > maxBatchCharacters { break }
            batch.append(item)
        }
        return batch
    }

    private func answered(_ outcome: HostTurnOutcome, batch: [ChatRelayQueuedMessage], receiver: UUID) {
        working.remove(receiver)
        starting.remove(receiver)
        let ids = Set(batch.map(\.message.id))
        switch outcome {
        case .busy:
            setReason(.busy, for: receiver)
        case .gone:
            Self.log.notice("\(receiver, privacy: .public) is gone: telling \(batch.count) senders")
            returnToSenders(ids, failed: false)
            offer(to: receiver)
        case .failed:
            for index in state.queued.indices where ids.contains(state.queued[index].message.id) {
                state.queued[index].failedAttempts += 1
                state.queued[index].reason = nil
            }
            setReason(.busy, for: receiver)
            persist(state)
            let spent = state.queued.filter {
                ids.contains($0.message.id) && $0.failedAttempts >= Self.maxFailedAttempts
            }
            guard !spent.isEmpty else { return }
            Self.log.notice("\(receiver, privacy: .public) kept failing: returning \(spent.count) messages")
            returnToSenders(Set(spent.map(\.message.id)), failed: true)
        case .accepted:
            for index in state.queued.indices where ids.contains(state.queued[index].message.id) {
                state.queued[index].handedOver = true
                state.queued[index].reason = nil
            }
            // One turn is one exchange for each pair, however many messages it carried.
            let pairs = Set(
                batch.filter { $0.message.inReplyTo == nil }
                    .map { ChatRelayState.pairKey($0.message.fromChatId, receiver) }
            )
            for pair in pairs {
                state.exchangeCounts[pair, default: 0] += 1
                state.lastExchanges[pair] = now()
            }
            turnPairs[receiver] = pairs
            persist(state)
            checkSaved(receiver)
        }
    }

    /// Takes the messages found in `receiver`'s stored transcript out of the
    /// queue, then offers it the rest. After a relaunch, a message marked
    /// handed over that is not there was lost with its turn: it waits again.
    private func checkSaved(_ receiver: UUID) {
        let relaunched = unchecked.contains(receiver)
        let items = state.queued.filter { $0.message.toChatId == receiver && (relaunched || $0.handedOver) }
        let texts = Dictionary(items.map { ($0.message.id, $0.text) }, uniquingKeysWith: { first, _ in first })
        working.insert(receiver)
        sink.findSaved(texts, in: receiver) { [weak self] found in
            guard let self else { return }
            self.working.remove(receiver)
            // Unreadable: a queue from the last launch must not go unchecked.
            guard found != nil || !relaunched else { return }
            let before = self.state
            self.state.queued.removeAll { found?.contains($0.message.id) ?? false }
            if relaunched {
                self.unchecked.remove(receiver)
                for index in self.state.queued.indices where self.state.queued[index].message.toChatId == receiver {
                    self.state.queued[index].handedOver = false
                }
            }
            if self.state != before { self.persist(self.state) }
            self.offer(to: receiver)
        }
    }

    /// Takes messages that can't be delivered out of the queue and sends each
    /// back to its sender with its text, as a turn, in the same save. A
    /// returned message that can't be delivered either is written into its
    /// chat without a turn, so nothing is returned twice.
    private func returnToSenders(_ ids: Set<UUID>, failed: Bool, declined: Bool = false) {
        let items = state.queued.filter { ids.contains($0.message.id) }
        state.queued.removeAll { ids.contains($0.message.id) }
        state.pendingReplies.removeAll { ids.contains($0.id) }
        var senders: [UUID] = []
        for item in items {
            guard item.message.notice == nil else {
                recordNote(item.message)
                continue
            }
            var notices = [returnedMessage(item.message, attempts: failed ? item.failedAttempts : nil)]
            if declined {
                notices[0].detail = .declined
                // The chat that asked still waits for this reply.
                if item.isExpectedReply {
                    notices.append(notice(about: item.message, .undeliverable, .replyDeclined))
                }
            }
            for message in notices {
                state.queued.append(
                    ChatRelayQueuedMessage(
                        message: message,
                        text: ChatRelayFormatter.render(message),
                        queuedAt: now()
                    )
                )
                if !senders.contains(message.toChatId) { senders.append(message.toChatId) }
            }
        }
        persist(state)
        for sender in senders { drainQueue(for: sender) }
    }

    private func returnedMessage(_ message: ChatRelayMessage, attempts: Int?) -> ChatRelayMessage {
        ChatRelayMessage(
            fromChatId: message.toChatId,
            fromTitle: sink.title(of: message.toChatId) ?? "",
            toChatId: message.fromChatId,
            body: message.body,
            inReplyTo: message.id,
            createdAt: now(),
            notice: .undeliverable,
            failedAttempts: attempts
        )
    }

    /// Records why `receiver`'s first message waits.
    private func setReason(_ reason: ChatRelayQueueReason, for receiver: UUID) {
        guard
            let index = state.queued.firstIndex(where: {
                $0.message.toChatId == receiver && !$0.handedOver && !$0.awaitsOwner
            }),
            state.queued[index].reason != reason
        else { return }
        state.queued[index].reason = reason
        persist(state)
    }

    /// Offers every chat its waiting messages, the longest-waiting chat
    /// first, and writes the notes that waited for a free chat. Called when
    /// a chat may have become free, when a pacing delay ends, on a timer
    /// while anything waits, and at launch.
    func drainQueues() {
        var receivers: [UUID] = []
        for item in state.queued where !receivers.contains(item.message.toChatId) {
            receivers.append(item.message.toChatId)
        }
        for receiver in receivers { drainQueue(for: receiver) }
        flushNotes(for: nil)
    }

    /// The owner chose Deliver Waiting Messages for `chatId`: its pacing
    /// starts over and its queue is offered now.
    func deliverWaiting(to chatId: UUID) {
        guard state.queued.contains(where: { $0.message.toChatId == chatId }) else { return }
        if clearPacing(of: chatId) { persist(state) }
        drainQueue(for: chatId)
    }

    // MARK: - Pacing

    /// How long the next new message between two chats waits after the last
    /// one, once they have had `exchanges` in a row with no person typing.
    nonisolated static func paceDelay(afterExchanges exchanges: Int) -> TimeInterval {
        guard exchanges >= freeExchanges else { return 0 }
        // Past a few doublings it is the cap; the exponent stays small.
        return min(firstPaceDelay * pow(2, Double(min(exchanges - freeExchanges, 16))), maxPaceDelay)
    }

    /// When `message` may start a turn: at once for a reply, or for a pair
    /// with no count or no recorded time.
    private func dueDate(of message: ChatRelayMessage) -> Date {
        let pair = ChatRelayState.pairKey(message.fromChatId, message.toChatId)
        guard message.inReplyTo == nil, let last = state.lastExchanges[pair] else { return .distantPast }
        let delay = Self.paceDelay(afterExchanges: state.exchangeCounts[pair] ?? 0)
        // A clock set back must not stretch the wait.
        return delay == 0 ? .distantPast : min(last, now()).addingTimeInterval(delay)
    }

    /// When the first paced chat may be offered its messages; nil when none
    /// is waiting only for that.
    var nextPacedDelivery: Date? {
        let current = now()
        return Dictionary(grouping: state.queued.filter { !$0.handedOver && !$0.awaitsOwner }, by: \.message.toChatId)
            .compactMap { _, line in line.map { dueDate(of: $0.message) }.min() }
            .filter { $0 > current }
            .min()
    }

    private func clearPacing(of chatId: UUID) -> Bool {
        let id = chatId.uuidString.lowercased()
        let before = state
        let others: (String) -> Bool = { !$0.split(separator: "|").contains { $0 == id } }
        state.exchangeCounts = state.exchangeCounts.filter { others($0.key) }
        state.lastExchanges = state.lastExchanges.filter { others($0.key) }
        return state != before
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
        // A lower agent's hold is told once, not each time it is renewed.
        let isRepeat = state.pendingReplies[index].hold != nil
        state.pendingReplies[index].hold = ChatRelayHold(
            heldAt: heldAt,
            note: holdNote,
            deadline: heldAt.addingTimeInterval(Self.holdDuration)
        )
        let held = state.pendingReplies[index]
        if isRepeat, isLower(chatId, than: held.fromChatId) {
            persist(state)
            return held
        }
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
        if sink.record(chatId: note.toChatId, text: text(ofNote: note)) == .busy {
            state.unrecordedNotes.append(note)
        }
    }

    /// Whether what `chatId` writes may not reach `receiver` unmarked.
    private func isLower(_ chatId: UUID, than receiver: UUID) -> Bool {
        let level = sink.sender(chatId)?.level ?? .restricted
        return AgentStartPolicy.mayStart(caller: level, target: sink.receiver(receiver).level) != .allowed
    }

    /// A note reads as Osaurus's own words, so one about a lower agent's chat
    /// carries nothing that agent wrote: not its note, not its title. Decided
    /// when the note is written, as it may have waited on disk. A returned
    /// message holds the receiver's own text.
    private func text(ofNote note: ChatRelayMessage) -> String {
        let isReturned = note.notice == .undeliverable
        return ChatRelayFormatter.render(
            note,
            leavesOutSenderText: !isReturned && isLower(note.fromChatId, than: note.toChatId)
        )
    }

    // MARK: - Turns

    /// A person typed in `chatId`: pacing starts over for every pair it is
    /// in. The caller drains the queues once the person's turn has started.
    func noteHumanTurn(chatId: UUID) {
        if clearPacing(of: chatId) { persist(state) }
    }

    /// `chatId` finished a turn. Each message it was sent, that is in its
    /// transcript (`delivered`), that needs a reply, and that it did not
    /// answer and did not hold, gets an automatic acknowledgement back to its
    /// sender, recorded without waking it. A message that needs no reply
    /// stays open for one until it is answered or pruned. Notes waiting for
    /// this chat to be idle are written now and expired holds (any chat) are
    /// settled. The caller drains the queues once the chat is really free.
    func turnEnded(chatId: UUID, delivered: (ChatRelayMessage) -> Bool) {
        expireHolds()
        var changed = flushNotes(for: chatId)
        for pair in turnPairs.removeValue(forKey: chatId) ?? [] where state.lastExchanges[pair] != nil {
            state.lastExchanges[pair] = now()
            changed = true
        }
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
            if sink.record(chatId: note.toChatId, text: text(ofNote: note)) == .busy {
                kept.append(note)
            } else {
                changed = true
            }
        }
        state.unrecordedNotes = kept
        if changed, chatId == nil { persist(state) }
        return changed
    }

    /// Forgets delivered messages still open for a reply (unless held) and
    /// routes older than `maxAge`. Nothing undelivered is dropped: queued
    /// messages keep their bookkeeping, and notes wait for their chat.
    func prune() {
        let cutoff = now().addingTimeInterval(-Self.maxAge)
        let before = state
        let waiting = Set(state.queued.map(\.message.id))
        state.pendingReplies.removeAll { $0.hold == nil && $0.createdAt < cutoff && !waiting.contains($0.id) }
        state.routes.removeAll { $0.createdAt < cutoff && !waiting.contains($0.messageId) }
        if state != before { persist(state) }
    }
}
