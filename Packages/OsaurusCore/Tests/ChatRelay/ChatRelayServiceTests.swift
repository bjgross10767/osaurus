// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
private final class FakeSink: ChatRelayDeliverySink {
    var woken: [(chatId: UUID, text: String)] = []
    var recorded: [(chatId: UUID, text: String)] = []
    var busy: Set<UUID> = []
    var refusesWake = false
    /// Chats that can't take a turn now.
    var refusesWakeFor: Set<UUID> = []
    var titles: [UUID: String] = [:]

    // Everyone is at Full unless a test says otherwise.
    var levels: [UUID: AgentTrustLevel] = [:]
    var canLimitTurn = true
    var started: [(chatId: UUID, trust: AgentTurnTrust)] = []
    var asked: [(message: ChatRelayMessage, done: @MainActor (Bool?) -> Void)] = []

    func sender(_ chatId: UUID) -> ChatRelaySender? {
        ChatRelaySender(agentId: chatId, level: levels[chatId] ?? .full)
    }
    func receiver(_ chatId: UUID) -> ChatRelayReceiver {
        ChatRelayReceiver(agentId: chatId, level: levels[chatId] ?? .full, canLimitTurn: canLimitTurn)
    }
    var withdrawn: [UUID] = []
    func withdrawCard(about messageId: UUID) { withdrawn.append(messageId) }
    var knowsAllChats = true

    func agentLevel(_ agentId: UUID?) -> AgentTrustLevel { agentId.flatMap { levels[$0] } ?? .full }
    func askOwner(
        _ message: ChatRelayMessage,
        sender: ChatRelaySender,
        receiver: ChatRelayReceiver,
        done: @escaping @MainActor (Bool?) -> Void
    ) { asked.append((message, done)) }

    func wake(
        chatId: UUID,
        text: String,
        trust: AgentTurnTrust,
        done: @escaping @MainActor (HostTurnOutcome) -> Void
    ) {
        started.append((chatId, trust))
        guard !refusesWake, !refusesWakeFor.contains(chatId) else { return done(.busy) }
        woken.append((chatId, text))
        done(.accepted)
    }

    func findSaved(
        _ texts: [UUID: String],
        in chatId: UUID,
        done: @escaping @MainActor (Set<UUID>?) -> Void
    ) {
        let turns = woken.filter { $0.chatId == chatId }.map(\.text)
        done(Set(texts.filter { _, text in turns.contains { $0.contains(text) } }.keys))
    }

    func record(chatId: UUID, text: String) -> ChatRelayRecordOutcome {
        if busy.contains(chatId) { return .busy }
        recorded.append((chatId, text))
        return .recorded
    }

    func title(of chatId: UUID) -> String? { titles[chatId] }
}

/// A clock the test moves by hand.
@MainActor
private final class RelayTestClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

@MainActor
@Suite("Chat relay service")
struct ChatRelayServiceTests {
    let a = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    let b = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!
    let c = UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000003")!

    private func makeEngine(
        _ sink: FakeSink,
        state: ChatRelayState = ChatRelayState(),
        saved: ((ChatRelayState) -> Void)? = nil,
        clock: RelayTestClock? = nil
    ) -> ChatRelayEngine {
        guard let clock else { return ChatRelayEngine(state: state, sink: sink, persist: { saved?($0) }) }
        return ChatRelayEngine(state: state, sink: sink, persist: { saved?($0) }, now: { clock.now })
    }

    @Test("sending to your own chat is refused and delivers nothing")
    func selfSendRefused() {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        #expect(throws: ChatRelaySendError.isSender) {
            try engine.send(fromChatId: a, fromTitle: "A", toChatId: a, body: "hi", inReplyTo: nil)
        }
        #expect(sink.woken.isEmpty)
        #expect(engine.state == ChatRelayState())
    }

    @Test("empty and too-long bodies are refused")
    func invalidBodies() {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        #expect(throws: ChatRelaySendError.invalidBody(.emptyBody)) {
            try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "  \n ", inReplyTo: nil)
        }
        #expect(throws: ChatRelaySendError.invalidBody(.bodyTooLong(count: 8001, limit: 8000))) {
            try engine.send(
                fromChatId: a,
                fromTitle: "A",
                toChatId: b,
                body: String(repeating: "x", count: 8001),
                inReplyTo: nil
            )
        }
        #expect(sink.woken.isEmpty)
    }

    @Test("a message wakes the receiver with the rendered text and is owed a reply")
    func sendWakesReceiver() throws {
        let sink = FakeSink()
        var saves = 0
        let engine = makeEngine(sink, saved: { _ in saves += 1 })
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: " hello ", inReplyTo: nil)
        #expect(message.body == "hello")
        #expect(sink.woken.count == 1)
        #expect(sink.woken[0].chatId == b)
        #expect(sink.woken[0].text == ChatRelayFormatter.render(message))
        #expect(engine.state.pendingReplies == [message])
        // Saved before it was offered, when it was taken, and when it was found in the transcript.
        #expect(saves == 3)
        #expect(engine.state.queued.isEmpty)
    }

    @Test("a refused wake queues the message and counts nothing until it goes")
    func refusedWake() throws {
        let sink = FakeSink()
        sink.refusesWake = true
        let engine = makeEngine(sink)
        let receipt = try engine.submit(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)
        #expect(receipt.delivery == .queued(position: 1, reason: .busy))
        #expect(sink.woken.isEmpty)
        #expect(engine.state.queued.map(\.message.id) == [receipt.message.id])
        #expect(engine.state.exchangeCounts.isEmpty)
        sink.refusesWake = false
        engine.drainQueues()
        #expect(sink.woken.map(\.text) == [ChatRelayFormatter.render(receipt.message)])
        #expect(engine.state.queued.isEmpty)
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 1)
    }

    @Test("the 4th new message between two chats is paced; someone else's message takes it along")
    func pacingDoesNotHoldUpOthers() throws {
        let sink = FakeSink()
        let clock = RelayTestClock()
        let engine = makeEngine(sink, clock: clock)
        try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "1", inReplyTo: nil)
        try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "2", inReplyTo: nil)
        try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "3", inReplyTo: nil)
        let paced = try engine.submit(fromChatId: b, fromTitle: "B", toChatId: a, body: "4", inReplyTo: nil)
        #expect(paced.delivery == .queued(position: 1, reason: .paced))
        #expect(sink.woken.count == 3)
        // A different receiver is not held up.
        let toB = try engine.submit(fromChatId: c, fromTitle: "C", toChatId: b, body: "y", inReplyTo: nil)
        #expect(toB.delivery == .delivered)
        // C is not in the slow pair: its message goes now, after B's, in one turn.
        let fromC = try engine.submit(fromChatId: c, fromTitle: "C", toChatId: a, body: "x", inReplyTo: nil)
        #expect(fromC.delivery == .delivered)
        #expect(sink.woken.count == 5)
        #expect(
            sink.woken[4].text
                == ChatRelayFormatter.turnText([paced.message, fromC.message].map { ChatRelayFormatter.render($0) })
        )
        #expect(engine.state.queued.isEmpty)
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 4)
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(c, a)] == 1)
    }

    @Test("a reply to a pending message goes through after 3 new messages (live round 2, T3)")
    func replyAfterThreeNewMessagesIsAllowed() throws {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        let first = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "1", inReplyTo: nil)
        try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "2", inReplyTo: nil)
        try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "3", inReplyTo: nil)
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 3)

        let reply = try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "done", inReplyTo: first.id)
        #expect(sink.woken.count == 4)
        #expect(sink.woken[3].text == ChatRelayFormatter.render(reply))
        #expect(!engine.state.pendingReplies.contains { $0.id == first.id })
        // The reply did not count.
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 3)
    }

    @Test("a reply to a pending message does not count toward the guard")
    func replyDoesNotCount() throws {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "1", inReplyTo: nil)
        try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "ok", inReplyTo: message.id)
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 1)
    }

    @Test("in_reply_to naming no pending message counts and can be paced")
    func inReplyToIsNoGuardBypass() throws {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        let first = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "1", inReplyTo: nil)
        // Unknown id: counts, and is delivered as a new message about it, owed a reply.
        let unknownId = UUID()
        let unknown = try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "x", inReplyTo: unknownId)
        #expect(unknown.requiresReply)
        #expect(unknown.inReplyTo == nil && unknown.regarding == unknownId)
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 2)
        // Wrong direction: A citing its own message to B is not answering anything owed.
        let cited = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "y", inReplyTo: first.id)
        #expect(cited.regarding == first.id)
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 3)
        #expect(engine.state.pendingReplies.map { $0.id } == [first.id, unknown.id, cited.id])
        // Pacing has begun: the real reply still goes through, and so does a second one from the receiver.
        try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "done", inReplyTo: first.id)
        let second = try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "again", inReplyTo: first.id)
        #expect(second.inReplyTo == first.id)
        #expect(sink.woken.count == 5)
        // A non-pending in_reply_to is paced like any new message.
        let z = try engine.submit(fromChatId: b, fromTitle: "B", toChatId: a, body: "z", inReplyTo: UUID())
        #expect(z.delivery == .queued(position: 1, reason: .paced))
        #expect(sink.woken.count == 5)
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 3)
    }

    @Test("a late reply after the automatic acknowledgement is still a reply")
    func lateReplyAfterAutoAckIsAReply() throws {
        let sink = FakeSink()
        sink.titles[b] = "Bee"
        let engine = makeEngine(sink)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "run it", inReplyTo: nil)
        // B's turn ends without a reply: A gets the automatic acknowledgement.
        engine.turnEnded(chatId: b) { _ in true }
        #expect(sink.recorded.count == 1)
        #expect(engine.state.pendingReplies.isEmpty)
        // Fill the pair's guard, then B answers for real, later.
        try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "2", inReplyTo: nil)
        try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "3", inReplyTo: nil)
        let late = try engine.send(fromChatId: b, fromTitle: "Bee", toChatId: a, body: "result", inReplyTo: message.id)
        #expect(late.inReplyTo == message.id && late.regarding == nil && !late.requiresReply)
        #expect(sink.woken.last?.chatId == a)
        #expect(sink.woken.last?.text.hasPrefix("📨 Reply from \"Bee\"") == true)
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 3)
        // Nothing new is owed by A, so its turn end acknowledges nothing.
        engine.turnEnded(chatId: a) { _ in true }
        #expect(sink.recorded.count == 1)
    }

    @Test("a second reply from the receiver is a reply, not a new message")
    func secondReplyFromTheReceiverIsAReply() throws {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "q", inReplyTo: nil)
        try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "first", inReplyTo: message.id)
        let second = try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "more", inReplyTo: message.id)
        #expect(second.inReplyTo == message.id && second.regarding == nil && !second.requiresReply)
        #expect(sink.woken.last?.text.hasPrefix("📨 Reply from") == true)
        #expect(engine.state.pendingReplies.isEmpty)
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 1)
        // The reverse direction is still not a reply: A citing its own message.
        let cited = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "x", inReplyTo: message.id)
        #expect(cited.regarding == message.id && cited.requiresReply)
    }

    @Test("a reply after an expired hold is still a reply")
    func replyAfterExpiredHoldIsAReply() throws {
        let sink = FakeSink()
        let clock = RelayTestClock()
        let engine = makeEngine(sink, clock: clock)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "q", inReplyTo: nil)
        try engine.hold(messageId: message.id, chatId: b, note: nil)
        clock.advance(25 * 3600)
        engine.expireHolds()
        #expect(engine.state.pendingReplies.isEmpty)
        let late = try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "done", inReplyTo: message.id)
        #expect(late.inReplyTo == message.id && !late.requiresReply)
    }

    @Test("routes are pruned after the age limit and saved state without them still loads")
    func routesArePrunedAndOptional() throws {
        let sink = FakeSink()
        let clock = RelayTestClock()
        let engine = makeEngine(sink, clock: clock)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "q", inReplyTo: nil)
        #expect(engine.state.routes.map(\.messageId) == [message.id])
        clock.advance(8 * 24 * 3600)
        engine.prune()
        #expect(engine.state.routes.isEmpty)
        let old = try JSONDecoder().decode(ChatRelayState.self, from: Data(#"{"pendingReplies":[]}"#.utf8))
        #expect(old.routes.isEmpty)
    }

    @Test("a reply from another chat does not settle or bypass for a different pair")
    func replyFromWrongPair() throws {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        let toB = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "1", inReplyTo: nil)
        try engine.send(fromChatId: c, fromTitle: "C", toChatId: a, body: "re", inReplyTo: toB.id)
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(c, a)] == 1)
        #expect(engine.state.pendingReplies.map { $0.id }.contains(toB.id))
    }

    @Test("a message pasted into other chats gets no replies from them (live finding F2)")
    func pastedMessageRepliesAreNewMessages() throws {
        let sink = FakeSink()
        sink.titles[b] = "Bee"
        let engine = makeEngine(sink)
        // A messages B; a person pastes the delivered text, footer included,
        // into six other chats, and each answers it with in_reply_to.
        let original = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "status?", inReplyTo: nil)
        let others = (1 ... 6).map { _ in UUID() }
        var fanned: [ChatRelayMessage] = []
        for other in others {
            fanned.append(
                try engine.send(fromChatId: other, fromTitle: "Other", toChatId: a, body: "re", inReplyTo: original.id)
            )
        }
        let originalId = original.id.uuidString.lowercased()
        for (index, message) in fanned.enumerated() {
            // Not a reply: a new message with its own id, about the original.
            #expect(message.inReplyTo == nil)
            #expect(message.regarding == original.id)
            #expect(message.id != original.id)
            #expect(message.requiresReply)
            let text = sink.woken[index + 1].text
            #expect(text.contains("message id \(message.id.uuidString.lowercased())) about your message \(originalId)"))
            #expect(!text.hasPrefix("📨 Reply from"))
            #expect(text.contains("A reply is required"))
            // Counted for pacing like any new message.
            #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(others[index], a)] == 1)
        }
        // The original is still waiting for B, and B's reply still settles it.
        #expect(engine.state.pendingReplies.contains { $0.id == original.id && $0.toChatId == b })
        let reply = try engine.send(fromChatId: b, fromTitle: "Bee", toChatId: a, body: "green", inReplyTo: original.id)
        #expect(reply.inReplyTo == original.id && reply.regarding == nil)
        #expect(sink.woken.last?.text.hasPrefix("📨 Reply from \"Bee\"") == true)
        #expect(!engine.state.pendingReplies.contains { $0.id == original.id })
        // Each pasted-into chat's message is owed its own reply: A's turn end acknowledges all six.
        engine.turnEnded(chatId: a) { _ in true }
        #expect(Set(sink.recorded.map(\.chatId)) == Set(others))
        #expect(sink.recorded.count == others.count)
        // Pacing applies: a fourth "reply" from the same outsider waits.
        try engine.send(fromChatId: others[0], fromTitle: "Other", toChatId: a, body: "2", inReplyTo: original.id)
        try engine.send(fromChatId: others[0], fromTitle: "Other", toChatId: a, body: "3", inReplyTo: original.id)
        // The three so far were delivered at the same instant, so the fourth is spaced out.
        let fourth = try engine.submit(
            fromChatId: others[0],
            fromTitle: "Other",
            toChatId: a,
            body: "4",
            inReplyTo: original.id
        )
        #expect(fourth.delivery == .queued(position: 1, reason: .paced))
    }

    @Test("a message about one the receiver did not send says so without \"your\"")
    func regardingSomeoneElsesMessage() throws {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        let toB = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "1", inReplyTo: nil)
        let sent = try engine.send(fromChatId: c, fromTitle: "C", toChatId: b, body: "fyi", inReplyTo: toB.id)
        let text = try #require(sink.woken.last?.text)
        #expect(text.contains("about message \(toB.id.uuidString.lowercased())"))
        #expect(!text.contains("your message \(toB.id.uuidString.lowercased())"))
        #expect(text == ChatRelayFormatter.render(sent))
    }

    @Test("a message saved before regarding existed still loads")
    func messageWithoutRegardingDecodes() throws {
        let json = """
            {"id":"\(UUID().uuidString)","fromChatId":"\(a.uuidString)","fromTitle":"A",\
            "toChatId":"\(b.uuidString)","body":"hi","isAutoAck":false,"createdAt":0}
            """
        let message = try JSONDecoder().decode(ChatRelayMessage.self, from: Data(json.utf8))
        #expect(message.regarding == nil && message.inReplyTo == nil && message.hold == nil)
        #expect(message.replyNeeded && message.requiresReply)
    }

    // MARK: - No reply needed

    @Test("a message with no reply needed says so, gets no acknowledgement and does not wake the sender")
    func noReplyNeededHasNoAutoAck() throws {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        let message = try engine.send(
            fromChatId: a,
            fromTitle: "A",
            toChatId: b,
            body: "build done",
            inReplyTo: nil,
            replyNeeded: false
        )
        #expect(!message.requiresReply && message.acceptsReply)
        #expect(sink.woken.count == 1)
        #expect(sink.woken[0].chatId == b)
        #expect(sink.woken[0].text.contains("No reply needed."))
        #expect(!sink.woken[0].text.contains("A reply is required"))
        // It still counts as an automatic exchange.
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 1)

        engine.turnEnded(chatId: b) { _ in true }
        engine.turnEnded(chatId: b) { _ in true }
        #expect(sink.recorded.isEmpty)
        #expect(sink.woken.count == 1)
        #expect(engine.state.unrecordedNotes.isEmpty)
    }

    @Test("a reply to a message with no reply needed is still delivered as a reply")
    func optionalReplyIsDelivered() throws {
        let sink = FakeSink()
        sink.titles[b] = "Bee"
        let engine = makeEngine(sink)
        let message = try engine.send(
            fromChatId: a,
            fromTitle: "A",
            toChatId: b,
            body: "fyi",
            inReplyTo: nil,
            replyNeeded: false
        )
        // B's turn ends without replying; it answers on a later turn.
        engine.turnEnded(chatId: b) { _ in true }
        let reply = try engine.send(fromChatId: b, fromTitle: "Bee", toChatId: a, body: "thanks", inReplyTo: message.id)
        #expect(reply.inReplyTo == message.id && reply.regarding == nil)
        #expect(sink.woken.count == 2)
        #expect(sink.woken[1].chatId == a)
        #expect(sink.woken[1].text.hasPrefix("📨 Reply from \"Bee\""))
        // A reply: no count, nothing left open, no acknowledgement either way.
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 1)
        #expect(engine.state.pendingReplies.isEmpty)
        engine.turnEnded(chatId: a) { _ in true }
        #expect(sink.recorded.isEmpty)
    }

    @Test("holding a message with no reply needed is refused and changes nothing")
    func holdOfANoReplyMessageIsRefused() throws {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        let message = try engine.send(
            fromChatId: a,
            fromTitle: "A",
            toChatId: b,
            body: "fyi",
            inReplyTo: nil,
            replyNeeded: false
        )
        let before = engine.state
        #expect(throws: ChatRelayHoldError.noReplyNeeded(message.id)) {
            try engine.hold(messageId: message.id, chatId: b, note: "later")
        }
        #expect(engine.state == before)
        #expect(sink.recorded.isEmpty)
        #expect(
            ChatRelayHoldError.noReplyNeeded(message.id).localizedDescription.contains("no reply is needed")
        )
    }

    // MARK: - chat_hold

    @Test("a hold suppresses the turn-end acknowledgement and records one non-waking working note")
    func holdSuppressesAutoAck() throws {
        let sink = FakeSink()
        sink.titles[b] = "Bee"
        let clock = RelayTestClock()
        let engine = makeEngine(sink, clock: clock)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)

        let held = try engine.hold(messageId: message.id, chatId: b, note: "  building  ")
        #expect(held.hold?.note == "building")
        #expect(held.hold?.deadline == clock.now.addingTimeInterval(24 * 3600))
        #expect(sink.recorded.count == 1)
        #expect(sink.recorded[0].chatId == a)
        #expect(
            sink.recorded[0].text
                == "📨 \"Bee\" is working on your message \(message.id.uuidString.lowercased()) "
                + "and will reply later. Note: building No reply needed."
        )

        engine.turnEnded(chatId: b) { _ in true }
        engine.turnEnded(chatId: b) { _ in true }
        #expect(sink.recorded.count == 1)
        #expect(sink.woken.count == 1)
        #expect(engine.state.pendingReplies.first?.id == message.id)
    }

    @Test("a hold is refused for a message not pending from the caller")
    func holdRefusedWhenNotPending() throws {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)
        // The sender can't hold its own message, nor can a third chat.
        #expect(throws: ChatRelayHoldError.notPending(message.id)) {
            try engine.hold(messageId: message.id, chatId: a, note: nil)
        }
        #expect(throws: ChatRelayHoldError.notPending(message.id)) {
            try engine.hold(messageId: message.id, chatId: c, note: nil)
        }
        let unknown = UUID()
        #expect(throws: ChatRelayHoldError.notPending(unknown)) {
            try engine.hold(messageId: unknown, chatId: b, note: nil)
        }
        // Already answered.
        try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "ok", inReplyTo: message.id)
        #expect(throws: ChatRelayHoldError.notPending(message.id)) {
            try engine.hold(messageId: message.id, chatId: b, note: nil)
        }
        #expect(sink.recorded.isEmpty)
    }

    @Test("a hold note over 500 characters is refused")
    func holdNoteTooLong() throws {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)
        #expect(throws: ChatRelayHoldError.noteTooLong(count: 501, limit: 500)) {
            try engine.hold(messageId: message.id, chatId: b, note: String(repeating: "n", count: 501))
        }
        #expect(engine.state.pendingReplies.first?.hold == nil)
        #expect(sink.recorded.isEmpty)
    }

    @Test("a held message with no reply is acknowledged once after 24 hours")
    func holdExpires() throws {
        let sink = FakeSink()
        sink.titles[b] = "Bee"
        let clock = RelayTestClock()
        let engine = makeEngine(sink, clock: clock)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)
        try engine.hold(messageId: message.id, chatId: b, note: nil)
        #expect(sink.recorded.count == 1)

        clock.advance(24 * 3600 - 1)
        engine.expireHolds()
        engine.turnEnded(chatId: c) { _ in true }
        #expect(sink.recorded.count == 1)

        clock.advance(1)
        engine.expireHolds()
        #expect(sink.recorded.count == 2)
        #expect(sink.recorded[1].chatId == a)
        #expect(
            sink.recorded[1].text
                == "📨 \"Bee\" did not reply to your message \(message.id.uuidString.lowercased()) "
                + "within 24 hours (automatic acknowledgement). No reply needed."
        )
        #expect(engine.state.pendingReplies.isEmpty)

        engine.expireHolds()
        engine.turnEnded(chatId: b) { _ in true }
        #expect(sink.recorded.count == 2)
        #expect(sink.woken.count == 1)
    }

    @Test("an expired hold is settled at any chat's turn end")
    func holdExpiresAtTurnEnd() throws {
        let sink = FakeSink()
        let clock = RelayTestClock()
        let engine = makeEngine(sink, clock: clock)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)
        try engine.hold(messageId: message.id, chatId: b, note: nil)
        clock.advance(25 * 3600)
        engine.turnEnded(chatId: c) { _ in false }
        #expect(sink.recorded.count == 2)
        #expect(engine.state.pendingReplies.isEmpty)
    }

    @Test("the real reply after a hold clears it, with no later acknowledgement")
    func replyAfterHold() throws {
        let sink = FakeSink()
        let clock = RelayTestClock()
        let engine = makeEngine(sink, clock: clock)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)
        try engine.hold(messageId: message.id, chatId: b, note: nil)
        engine.turnEnded(chatId: b) { _ in true }

        let reply = try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "done", inReplyTo: message.id)
        #expect(sink.woken.count == 2)
        #expect(sink.woken[1].text == ChatRelayFormatter.render(reply))
        #expect(engine.state.pendingReplies.isEmpty)
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 1)

        clock.advance(48 * 3600)
        engine.expireHolds()
        engine.turnEnded(chatId: b) { _ in true }
        #expect(sink.recorded.count == 1)
    }

    @Test("holding twice refreshes the deadline and the note")
    func doubleHoldRefreshes() throws {
        let sink = FakeSink()
        let clock = RelayTestClock()
        let engine = makeEngine(sink, clock: clock)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)
        try engine.hold(messageId: message.id, chatId: b, note: "first")
        clock.advance(20 * 3600)
        let again = try engine.hold(messageId: message.id, chatId: b, note: "second")
        #expect(again.hold?.note == "second")
        #expect(again.hold?.deadline == clock.now.addingTimeInterval(24 * 3600))
        #expect(engine.state.pendingReplies.first?.hold == again.hold)

        // Past the first deadline, before the second: still held.
        clock.advance(10 * 3600)
        engine.expireHolds()
        #expect(engine.state.pendingReplies.count == 1)
        clock.advance(14 * 3600)
        engine.expireHolds()
        #expect(engine.state.pendingReplies.isEmpty)
    }

    @Test("a working note for a busy sender waits for its turn end")
    func workingNoteWaitsForBusySender() throws {
        let sink = FakeSink()
        sink.busy = [a]
        let engine = makeEngine(sink)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)
        try engine.hold(messageId: message.id, chatId: b, note: nil)
        #expect(engine.state.unrecordedNotes.count == 1)
        sink.busy = []
        engine.turnEnded(chatId: a) { _ in false }
        #expect(sink.recorded.count == 1)
        #expect(sink.recorded[0].text.contains("is working on your message"))
    }

    @Test("a held message outlives the 7-day prune until its deadline")
    func heldMessageIsNotPruned() throws {
        let sink = FakeSink()
        let clock = RelayTestClock()
        let old = clock.now.addingTimeInterval(-ChatRelayEngine.maxAge - 60)
        let held = ChatRelayMessage(
            fromChatId: a,
            fromTitle: "A",
            toChatId: b,
            body: "x",
            createdAt: old,
            hold: ChatRelayHold(heldAt: clock.now, note: nil, deadline: clock.now.addingTimeInterval(3600))
        )
        let engine = makeEngine(sink, state: ChatRelayState(pendingReplies: [held]), clock: clock)
        engine.prune()
        #expect(engine.state.pendingReplies == [held])
    }

    @Test("state saved before holds existed still loads")
    func oldStateWithoutHoldFieldsDecodes() throws {
        let json = """
            {"pendingReplies":[{"id":"33333333-3333-3333-3333-333333333333",\
            "fromChatId":"AAAAAAAA-0000-0000-0000-000000000001","fromTitle":"A",\
            "toChatId":"BBBBBBBB-0000-0000-0000-000000000002","body":"hi","isAutoAck":false,\
            "createdAt":700000000}],\
            "exchangeCounts":{"x|y":2},"unrecordedNotes":[]}
            """
        let state = try JSONDecoder().decode(ChatRelayState.self, from: Data(json.utf8))
        #expect(state.pendingReplies.count == 1)
        #expect(state.pendingReplies[0].hold == nil)
        #expect(state.pendingReplies[0].notice == nil)
        #expect(state.exchangeCounts["x|y"] == 2)

        // And a file on disk in that shape loads through the store.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-relay-old-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(json.utf8).write(to: url)
        #expect(ChatRelayStore.load(from: url) == state)
    }

    @Test("hold state survives a save and reload")
    func holdPersists() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-relay-hold-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("chat-relay.json")
        let sink = FakeSink()
        let clock = RelayTestClock()
        let engine = makeEngine(sink, saved: { ChatRelayStore.save($0, to: url) }, clock: clock)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)
        try engine.hold(messageId: message.id, chatId: b, note: "later")
        ChatRelayStore.flushSync(timeout: 5)

        let loaded = ChatRelayStore.load(from: url)
        #expect(loaded == engine.state)
        #expect(loaded.pendingReplies.first?.hold?.note == "later")
        let sink2 = FakeSink()
        let relaunched = makeEngine(sink2, state: loaded, clock: clock)
        relaunched.turnEnded(chatId: b) { _ in true }
        #expect(sink2.recorded.isEmpty)
    }

    @Test("a turn end without a reply sends one automatic acknowledgement, recorded without waking")
    func autoAckOnTurnEnd() throws {
        let sink = FakeSink()
        sink.titles[b] = "Bee"
        let engine = makeEngine(sink)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)
        #expect(sink.woken.count == 1)

        engine.turnEnded(chatId: b) { $0.id == message.id }
        #expect(sink.woken.count == 1)  // nothing woke A
        #expect(sink.recorded.count == 1)
        #expect(sink.recorded[0].chatId == a)
        let expected = ChatRelayFormatter.render(
            ChatRelayMessage(
                fromChatId: b,
                fromTitle: "Bee",
                toChatId: a,
                body: "",
                inReplyTo: message.id,
                isAutoAck: true
            )
        )
        #expect(sink.recorded[0].text == expected)
        #expect(engine.state.pendingReplies.isEmpty)

        // Exactly one: a later turn end adds nothing.
        engine.turnEnded(chatId: b) { _ in true }
        #expect(sink.recorded.count == 1)
    }

    @Test("a turn end before the message reached the transcript acknowledges nothing")
    func turnEndBeforeDelivery() throws {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)
        engine.turnEnded(chatId: b) { _ in false }
        #expect(sink.recorded.isEmpty)
        #expect(engine.state.pendingReplies.count == 1)
    }

    @Test("a turn end after a reply sends no acknowledgement; the reply wakes the sender")
    func replySettlesPending() throws {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)
        let reply = try engine.send(
            fromChatId: b,
            fromTitle: "B",
            toChatId: a,
            body: "hello back",
            inReplyTo: message.id
        )
        #expect(!reply.requiresReply)
        #expect(sink.woken.count == 2)
        #expect(sink.woken[1].chatId == a)
        #expect(sink.woken[1].text == ChatRelayFormatter.render(reply))
        #expect(engine.state.pendingReplies.isEmpty)

        engine.turnEnded(chatId: b) { _ in true }
        #expect(sink.recorded.isEmpty)
        // The reply is owed nothing: A's turn end sends nothing back.
        engine.turnEnded(chatId: a) { _ in true }
        #expect(sink.recorded.isEmpty)
        #expect(sink.woken.count == 2)
    }

    @Test("an acknowledgement for a busy sender waits for its turn end")
    func ackWaitsForBusySender() throws {
        let sink = FakeSink()
        sink.busy = [a]
        let engine = makeEngine(sink)
        try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)
        engine.turnEnded(chatId: b) { _ in true }
        #expect(sink.recorded.isEmpty)
        #expect(engine.state.unrecordedNotes.count == 1)

        sink.busy = []
        engine.turnEnded(chatId: a) { _ in false }
        #expect(sink.recorded.count == 1)
        #expect(sink.recorded[0].chatId == a)
        #expect(engine.state.unrecordedNotes.isEmpty)
        #expect(sink.woken.count == 1)
    }

    @Test("pending replies and notes older than the limit are pruned")
    func prune() {
        let sink = FakeSink()
        let old = Date().addingTimeInterval(-ChatRelayEngine.maxAge - 60)
        let stale = ChatRelayMessage(fromChatId: a, fromTitle: "A", toChatId: b, body: "x", createdAt: old)
        let fresh = ChatRelayMessage(fromChatId: a, fromTitle: "A", toChatId: b, body: "y")
        let engine = makeEngine(sink, state: ChatRelayState(pendingReplies: [stale, fresh]))
        engine.prune()
        #expect(engine.state.pendingReplies == [fresh])
    }

    @Test("state survives a save and reload, and drives the engine the same way")
    func persistenceRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-relay-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("chat-relay.json")

        let sink = FakeSink()
        let engine = makeEngine(sink, saved: { ChatRelayStore.save($0, to: url) })
        let message = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "1", inReplyTo: nil)
        try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "2", inReplyTo: nil)
        try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "3", inReplyTo: nil)
        ChatRelayStore.flushSync(timeout: 5)

        let loaded = ChatRelayStore.load(from: url)
        #expect(loaded == engine.state)
        #expect(loaded.pendingReplies.contains(message))

        // After a "relaunch" pacing still holds and the pending message is still owed.
        let sink2 = FakeSink()
        let relaunched = makeEngine(sink2, state: loaded)
        let paused = try relaunched.submit(fromChatId: b, fromTitle: "B", toChatId: a, body: "4", inReplyTo: nil)
        #expect(paused.delivery == .queued(position: 1, reason: .paced))
        #expect(sink2.woken.isEmpty)
        relaunched.turnEnded(chatId: b) { $0.id == message.id }
        #expect(sink2.recorded.count == 1)
        #expect(sink2.recorded[0].chatId == a)
    }

    @Test("a missing file loads as empty state")
    func missingFile() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-relay-missing-\(UUID().uuidString).json")
        #expect(ChatRelayStore.load(from: url) == ChatRelayState())
    }

    @Test("pair keys don't depend on direction")
    func pairKey() {
        #expect(ChatRelayState.pairKey(a, b) == ChatRelayState.pairKey(b, a))
        #expect(ChatRelayState.pairKey(a, b) != ChatRelayState.pairKey(a, c))
    }
}

@MainActor
@Suite("Chat relay chat creation")
struct ChatRelayCreateTests {
    let a = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    let b = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!

    @Test("one chat may start 10 chats an hour; others are not affected")
    func rateLimit() throws {
        let sink = FakeSink()
        let clock = RelayTestClock()
        let engine = ChatRelayEngine(state: ChatRelayState(), sink: sink, persist: { _ in }, now: { clock.now })
        for _ in 0 ..< ChatRelayEngine.maxChatsCreatedPerHour {
            try engine.checkCanCreate(by: a)
            engine.noteCreated(chatId: UUID(), by: a)
            clock.advance(60)
        }
        #expect(throws: ChatRelayCreateError.rateLimited(limit: 10)) { try engine.checkCanCreate(by: a) }
        try engine.checkCanCreate(by: b)
        // The first creation leaves the hour window.
        clock.advance(3600 - 10 * 60 + 1)
        try engine.checkCanCreate(by: a)
    }

    @Test("the creator of a chat is recorded and survives a reload")
    func creatorRecorded() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-relay-create-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("chat-relay.json")
        let created = UUID()
        let engine = ChatRelayEngine(
            state: ChatRelayState(),
            sink: FakeSink(),
            persist: { ChatRelayStore.save($0, to: url) }
        )
        engine.noteCreated(chatId: created, by: a)
        #expect(engine.creator(of: created) == a)
        #expect(engine.creator(of: b) == nil)
        ChatRelayStore.flushSync(timeout: 5)
        let reloaded = ChatRelayEngine(state: ChatRelayStore.load(from: url), sink: FakeSink(), persist: { _ in })
        #expect(reloaded.creator(of: created) == a)
    }

    @Test("state saved before chat creation existed loads with no created chats")
    func oldStateDecodes() throws {
        let json = #"{"pendingReplies":[],"exchangeCounts":{"x|y":1},"unrecordedNotes":[]}"#
        let state = try JSONDecoder().decode(ChatRelayState.self, from: Data(json.utf8))
        #expect(state.createdChats.isEmpty)
        #expect(state.exchangeCounts["x|y"] == 1)
    }

    @Test("a created chat is an empty, unarchived, sidebar-listed chat with the agent and title")
    func createNewKeepsTitleAndStaysEmpty() async throws {
        try await ChatHistoryTestStorage.run {
            let manager = ChatSessionsManager.shared
            manager.refresh()
            let agent = UUID()
            let titled = manager.createNew(agentId: agent, title: "Release notes")
            let untitled = manager.createNew(agentId: agent)
            let data = try #require(manager.session(for: titled))
            #expect(data.title == "Release notes")
            #expect(data.agentId == agent)
            #expect(data.turns.isEmpty)
            #expect(data.source == .chat)
            #expect(!data.archived)
            #expect(LiveChatRelayToolBackend.addressableSessions(manager.sessions).map(\.id).contains(titled))
            #expect(manager.session(for: untitled)?.title == "New Chat")
        }
    }

    @Test("a chat made with a project is stamped before its first turn, and setProject moves it")
    func createNewStampsTheProject() async throws {
        try await ChatHistoryTestStorage.run {
            let manager = ChatSessionsManager.shared
            manager.refresh()
            let project = UUID()
            let other = UUID()
            let made = manager.createNew(agentId: UUID(), projectId: project)
            let plain = manager.createNew(agentId: UUID())
            #expect(manager.session(for: made)?.projectId == project)
            #expect(manager.session(for: made)?.turns.isEmpty == true)
            #expect(manager.session(for: plain)?.projectId == nil)
            let infoProject = LiveChatRelayToolBackend().chats().first { $0.id == made }?.projectId
            #expect(infoProject == project)
            manager.setProject(id: made, projectId: other)
            #expect(manager.session(for: made)?.projectId == other)
            manager.setProject(id: made, projectId: nil)
            #expect(manager.session(for: made)?.projectId == nil)
        }
    }

    @Test("a custom title is kept after the first turn; the default title is still auto-titled")
    func customTitleSurvivesAutoTitle() {
        let turns = [
            ChatTurnData(role: .user, content: "📨 Message from \"Planner\": draft the notes"),
            ChatTurnData(role: .assistant, content: "Done."),
        ]
        let custom = ChatSession.autoTitleDecision(
            alreadyStarted: false,
            settingEnabled: true,
            runCompletedCleanly: true,
            isChatSource: true,
            currentTitle: "Release notes",
            turns: turns
        )
        #expect(custom == .latchAndSkip)
        let untitled = ChatSession.autoTitleDecision(
            alreadyStarted: false,
            settingEnabled: true,
            runCompletedCleanly: true,
            isChatSource: true,
            currentTitle: "New Chat",
            turns: turns
        )
        guard case .generate = untitled else {
            Issue.record("expected the default title to be generated, got \(untitled)")
            return
        }
    }
}
