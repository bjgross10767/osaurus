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
    var titles: [UUID: String] = [:]

    func wake(chatId: UUID, text: String) -> Bool {
        guard !refusesWake else { return false }
        woken.append((chatId, text))
        return true
    }

    func record(chatId: UUID, text: String) -> ChatRelayRecordOutcome {
        if busy.contains(chatId) { return .busy }
        recorded.append((chatId, text))
        return .recorded
    }

    func title(of chatId: UUID) -> String? { titles[chatId] }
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
        saved: ((ChatRelayState) -> Void)? = nil
    ) -> ChatRelayEngine {
        ChatRelayEngine(state: state, sink: sink, persist: { saved?($0) })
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
        #expect(saves == 1)
    }

    @Test("a refused wake delivers nothing and counts nothing")
    func refusedWake() {
        let sink = FakeSink()
        sink.refusesWake = true
        let engine = makeEngine(sink)
        #expect(throws: ChatRelaySendError.notDelivered) {
            try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "hi", inReplyTo: nil)
        }
        #expect(engine.state == ChatRelayState())
    }

    @Test("the loop guard trips on the 4th automatic exchange and resets after a human turn")
    func loopGuard() throws {
        let sink = FakeSink()
        let engine = makeEngine(sink)
        let first = try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "1", inReplyTo: nil)
        let second = try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "2", inReplyTo: first.id)
        try engine.send(fromChatId: a, fromTitle: "A", toChatId: b, body: "3", inReplyTo: second.id)
        #expect(throws: ChatRelaySendError.loopGuard(limit: 3)) {
            try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "4", inReplyTo: nil)
        }
        #expect(sink.woken.count == 3)
        // Another pair is unaffected.
        try engine.send(fromChatId: c, fromTitle: "C", toChatId: a, body: "x", inReplyTo: nil)
        // A person types in B: the A-B pair starts over.
        engine.noteHumanTurn(chatId: b)
        try engine.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "4", inReplyTo: nil)
        #expect(sink.woken.count == 5)
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 1)
        #expect(engine.state.exchangeCounts[ChatRelayState.pairKey(c, a)] == 1)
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

        // After a "relaunch" the guard still holds and the pending message is still owed.
        let sink2 = FakeSink()
        let relaunched = makeEngine(sink2, state: loaded)
        #expect(throws: ChatRelaySendError.loopGuard(limit: 3)) {
            try relaunched.send(fromChatId: b, fromTitle: "B", toChatId: a, body: "4", inReplyTo: nil)
        }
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
