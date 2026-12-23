// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

/// A sink that can refuse wakes per chat, like `HostContinuationInbox` at
/// its wake limit.
@MainActor
private final class QueueSink: ChatRelayDeliverySink {
    var woken: [(chatId: UUID, text: String)] = []
    var refusing: Set<UUID> = []

    func wake(chatId: UUID, text: String) -> Bool {
        guard !refusing.contains(chatId) else { return false }
        woken.append((chatId, text))
        return true
    }

    func record(chatId: UUID, text: String) -> ChatRelayRecordOutcome { .recorded }
    func title(of chatId: UUID) -> String? { nil }

    func bodies(to chatId: UUID) -> [String] {
        woken.filter { $0.chatId == chatId }.map(\.text)
    }
}

@MainActor
private final class QueueClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}

@MainActor
@Suite("Chat relay queue")
struct ChatRelayQueueTests {
    let a = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    let b = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!
    let c = UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000003")!

    private func engine(
        _ sink: QueueSink,
        state: ChatRelayState = ChatRelayState(),
        clock: QueueClock = QueueClock(),
        saved: @escaping (ChatRelayState) -> Void = { _ in }
    ) -> ChatRelayEngine {
        ChatRelayEngine(state: state, sink: sink, persist: saved, now: { clock.now })
    }

    @discardableResult
    private func submit(
        _ engine: ChatRelayEngine,
        _ from: UUID,
        _ to: UUID,
        _ body: String,
        inReplyTo: UUID? = nil
    ) throws -> ChatRelaySendReceipt {
        try engine.submit(fromChatId: from, fromTitle: "T", toChatId: to, body: body, inReplyTo: inReplyTo)
    }

    private func rendered(_ receipts: [ChatRelaySendReceipt]) -> [String] {
        receipts.map { ChatRelayFormatter.render($0.message) }
    }

    @Test("at the loop limit a new message is queued, not thrown, and nothing is lost")
    func queuedAtLoopLimit() throws {
        let sink = QueueSink()
        let relay = engine(sink)
        for body in ["1", "2", "3"] { try submit(relay, a, b, body) }
        let fourth = try submit(relay, a, b, "4")
        let fifth = try submit(relay, a, b, "5")
        #expect(fourth.delivery == .queued(position: 1, reason: .loopPause))
        #expect(fifth.delivery == .queued(position: 2, reason: .loopPause))
        #expect(sink.woken.count == 3)
        #expect(relay.queuedMessages(for: b).map(\.message.id) == [fourth.message.id, fifth.message.id])
        #expect(relay.waitingCounts == [b: 2])
        // Accepted: the receiver will owe replies once they arrive.
        #expect(relay.state.pendingReplies.contains { $0.id == fifth.message.id })
    }

    @Test("5 messages from 2 senders to a receiver that can't take them arrive in send order")
    func orderAcrossSenders() throws {
        let sink = QueueSink()
        sink.refusing = [c]
        let relay = engine(sink)
        let senders = [a, b, a, b, a]
        var receipts: [ChatRelaySendReceipt] = []
        for (index, sender) in senders.enumerated() {
            receipts.append(try submit(relay, sender, c, "m\(index)"))
        }
        #expect(receipts.map(\.delivery) == (1 ... 5).map { .queued(position: $0, reason: .wakeLimit) })
        #expect(sink.woken.isEmpty)
        // Still refused: the retry changes nothing and keeps the order.
        relay.drainQueues()
        #expect(relay.queuedMessages(for: c).map(\.message.id) == receipts.map(\.message.id))
        sink.refusing = []
        relay.drainQueues()
        #expect(sink.bodies(to: c) == rendered(receipts))
        #expect(relay.state.queued.isEmpty)
    }

    @Test("a message sent while earlier ones wait goes after them, even once the receiver is free")
    func laterMessageWaitsItsTurn() throws {
        let sink = QueueSink()
        sink.refusing = [c]
        let relay = engine(sink)
        let first = try submit(relay, a, c, "first")
        sink.refusing = []
        // The receiver could take it now, but "first" is still queued: it goes first.
        let second = try submit(relay, b, c, "second")
        #expect(second.delivery == .delivered)
        #expect(sink.bodies(to: c) == rendered([first, second]))
    }

    @Test("a wake-limit refusal queues, and the next turn end drains the queue in order")
    func wakeLimitDrainsAtTurnEnd() throws {
        let sink = QueueSink()
        let relay = engine(sink)
        let delivered = try submit(relay, a, c, "ok")
        sink.refusing = [c]
        let held1 = try submit(relay, a, c, "held 1")
        let held2 = try submit(relay, b, c, "held 2")
        #expect(held1.delivery == .queued(position: 1, reason: .wakeLimit))
        #expect(held2.delivery == .queued(position: 2, reason: .wakeLimit))
        // A turn end elsewhere while still refused: nothing moves.
        relay.turnEnded(chatId: a) { _ in false }
        #expect(sink.bodies(to: c) == rendered([delivered]))
        sink.refusing = []
        relay.turnEnded(chatId: c) { _ in false }
        #expect(sink.bodies(to: c) == rendered([delivered, held1, held2]))
        #expect(relay.waitingCounts.isEmpty)
    }

    @Test("a person typing in either chat lifts the pause and the queue drains in order")
    func humanTurnLiftsPause() throws {
        let sink = QueueSink()
        let relay = engine(sink)
        for body in ["1", "2", "3"] { try submit(relay, a, b, body) }
        let paused = try (4 ... 7).map { try submit(relay, a, b, "\($0)") }
        #expect(paused.allSatisfy { if case .queued(_, .loopPause) = $0.delivery { true } else { false } })
        // Typing in the sender's chat counts as well as the receiver's.
        relay.noteHumanTurn(chatId: a)
        #expect(Array(sink.bodies(to: b).suffix(4)) == rendered(paused))
        #expect(relay.state.queued.isEmpty)
        // All four were released by the person, so the guard starts from zero.
        #expect(relay.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == nil)
        // An unrelated chat's human turn does not lift a pause.
        for body in ["8", "9", "10"] { try submit(relay, a, b, body) }
        let again = try submit(relay, a, b, "11")
        relay.noteHumanTurn(chatId: c)
        #expect(relay.queuedMessages(for: b).map(\.message.id) == [again.message.id])
    }

    @Test("Deliver Waiting Messages hands over a paused queue in order")
    func ownerDelivers() throws {
        let sink = QueueSink()
        let relay = engine(sink)
        for body in ["1", "2", "3"] { try submit(relay, a, b, body) }
        let paused = try ["4", "5"].map { try submit(relay, a, b, $0) }
        relay.deliverWaiting(to: b)
        #expect(Array(sink.bodies(to: b).suffix(2)) == rendered(paused))
        #expect(relay.waitingCounts.isEmpty)
        // Delivering to a chat with nothing waiting changes nothing.
        relay.deliverWaiting(to: c)
        #expect(sink.woken.count == 5)
    }

    @Test("the queue survives a save and reload in order, and drains after the relaunch")
    func persistenceKeepsOrder() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-relay-queue-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("chat-relay.json")
        let sink = QueueSink()
        sink.refusing = [c]
        let relay = engine(sink, saved: { ChatRelayStore.save($0, to: url) })
        let receipts = try [a, b, a].enumerated().map { try submit(relay, $0.element, c, "q\($0.offset)") }
        ChatRelayStore.flushSync(timeout: 5)

        let loaded = ChatRelayStore.load(from: url)
        #expect(loaded == relay.state)
        #expect(loaded.queued.map(\.message.id) == receipts.map(\.message.id))
        #expect(loaded.queued.allSatisfy { $0.reason == nil || $0.reason == .wakeLimit })

        let sink2 = QueueSink()
        let relaunched = engine(sink2, state: loaded)
        relaunched.drainQueues()
        #expect(sink2.bodies(to: c) == rendered(receipts))
        #expect(relaunched.state.queued.isEmpty)
    }

    @Test("state saved before the queue existed loads with an empty queue")
    func oldStateHasNoQueue() throws {
        let state = try JSONDecoder().decode(ChatRelayState.self, from: Data(#"{"pendingReplies":[]}"#.utf8))
        #expect(state.queued.isEmpty)
    }

    @Test("replies still bypass the loop guard's pause")
    func repliesBypassPause() throws {
        let sink = QueueSink()
        let relay = engine(sink)
        let question = try submit(relay, a, b, "1")
        try submit(relay, a, b, "2")
        try submit(relay, a, b, "3")
        // B answers A at the limit: delivered, not counted.
        let reply = try submit(relay, b, a, "answer", inReplyTo: question.message.id)
        #expect(reply.delivery == .delivered)
        #expect(reply.message.inReplyTo == question.message.id)
        #expect(sink.bodies(to: a) == rendered([reply]))
        #expect(relay.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 3)
        // A new message from B to A at the limit is paused.
        let paused = try submit(relay, b, a, "new topic")
        #expect(paused.delivery == .queued(position: 1, reason: .loopPause))
        // A later reply to A waits behind it, so A still gets them in send order.
        let late = try submit(relay, b, a, "more", inReplyTo: question.message.id)
        #expect(late.delivery == .queued(position: 2, reason: .loopPause))
        relay.noteHumanTurn(chatId: a)
        #expect(sink.bodies(to: a) == rendered([reply, paused, late]))
    }

    @Test("an invalid body and a send to yourself still throw and queue nothing")
    func callerMistakesStillThrow() {
        let sink = QueueSink()
        sink.refusing = [b]
        let relay = engine(sink)
        #expect(throws: ChatRelaySendError.invalidBody(.emptyBody)) {
            try submit(relay, a, b, "   ")
        }
        #expect(throws: ChatRelaySendError.isSender) {
            try submit(relay, a, a, "hi")
        }
        #expect(relay.state == ChatRelayState())
    }

    @Test("a queued message is kept for 7 days and only then dropped")
    func queuedAgeLimit() throws {
        let sink = QueueSink()
        sink.refusing = [b]
        let clock = QueueClock()
        let relay = engine(sink, clock: clock)
        let old = try submit(relay, a, b, "old")
        clock.now = clock.now.addingTimeInterval(6 * 24 * 3600)
        let young = try submit(relay, a, b, "young")
        relay.prune()
        #expect(relay.state.queued.count == 2)
        clock.now = clock.now.addingTimeInterval(2 * 24 * 3600)
        relay.prune()
        #expect(relay.state.queued.map(\.message.id) == [young.message.id])
        #expect(!relay.state.queued.contains { $0.message.id == old.message.id })
    }
}
