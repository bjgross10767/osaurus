// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

/// Chats that take one turn at a time, like real ones. `turns` is what each
/// chat has taken; `saved` is what its stored transcript holds.
@MainActor
private final class QueueSink: ChatRelayDeliverySink {
    var turns: [UUID: [String]] = [:]
    var saved: [UUID: [String]] = [:]
    var recorded: [(chatId: UUID, text: String)] = []
    var busy: Set<UUID> = []
    var gone: Set<UUID> = []
    /// Chats that begin a turn and lose it.
    var failing: Set<UUID> = []
    /// Chats that stay free after taking a turn.
    var alwaysFree = false
    var savesTurns = true
    /// The stored transcript can't be read.
    var unreadable = false
    /// Offers are answered by the test, as for a closed chat being resumed.
    var answersLater = false
    var pending: [@MainActor (HostTurnOutcome) -> Void] = []

    func wake(chatId: UUID, text: String, done: @escaping @MainActor (HostTurnOutcome) -> Void) {
        if answersLater {
            pending.append { outcome in
                if outcome == .accepted { self.take(chatId, text) }
                done(outcome)
            }
            return
        }
        if gone.contains(chatId) { return done(.gone) }
        guard !busy.contains(chatId) else { return done(.busy) }
        if failing.contains(chatId) { return done(.failed) }
        take(chatId, text)
        done(.accepted)
    }

    private func take(_ chatId: UUID, _ text: String) {
        turns[chatId, default: []].append(text)
        if savesTurns { saved[chatId, default: []].append(text) }
        if !alwaysFree { busy.insert(chatId) }
    }

    func findSaved(
        _ texts: [UUID: String],
        in chatId: UUID,
        done: @escaping @MainActor (Set<UUID>?) -> Void
    ) {
        guard !unreadable else { return done(nil) }
        let stored = saved[chatId] ?? []
        done(Set(texts.filter { _, text in stored.contains { $0.contains(text) } }.keys))
    }

    func record(chatId: UUID, text: String) -> ChatRelayRecordOutcome {
        recorded.append((chatId, text))
        return .recorded
    }

    func title(of chatId: UUID) -> String? { nil }
}

@MainActor
private final class QueueClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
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
        inReplyTo: UUID? = nil,
        replyNeeded: Bool = true
    ) throws -> ChatRelaySendReceipt {
        try engine.submit(
            fromChatId: from,
            fromTitle: "T",
            toChatId: to,
            body: body,
            inReplyTo: inReplyTo,
            replyNeeded: replyNeeded
        )
    }

    /// The chat's turn ends and it is free again, as the app reports it.
    private func endTurn(_ relay: ChatRelayEngine, _ sink: QueueSink, _ chat: UUID) {
        let turns = sink.turns[chat] ?? []
        sink.busy.remove(chat)
        relay.turnEnded(chatId: chat) { message in
            turns.contains { $0.contains(message.id.uuidString.lowercased()) }
        }
        relay.drainQueues()
    }

    private func text(_ receipts: ChatRelaySendReceipt...) -> String {
        ChatRelayFormatter.turnText(receipts.map { ChatRelayFormatter.render($0.message) })
    }

    // MARK: - Nothing lost, in order

    @Test("10 messages from 4 senders to a busy chat arrive once each, in order, in one turn")
    func burstToABusyChat() throws {
        let sink = QueueSink()
        sink.busy = [c]
        let relay = engine(sink)
        let senders = (0 ..< 4).map { _ in UUID() }
        let receipts = try (0 ..< 10).map { try submit(relay, senders[$0 % 4], c, "body \($0)") }
        #expect(receipts.map(\.delivery) == (1 ... 10).map { .queued(position: $0, reason: .busy) })
        #expect(relay.waitingCounts == [c: 10])
        // Still busy: trying again changes nothing.
        relay.drainQueues()
        #expect(sink.turns[c] == nil)

        endTurn(relay, sink, c)
        let turn = try #require(sink.turns[c]?.first)
        #expect(sink.turns[c]?.count == 1)
        var last = turn.startIndex
        for receipt in receipts {
            let rendered = ChatRelayFormatter.render(receipt.message)
            #expect(turn.components(separatedBy: rendered).count == 2)
            let range = try #require(turn.range(of: rendered))
            #expect(range.lowerBound >= last)
            last = range.upperBound
        }
        #expect(relay.state.queued.isEmpty)
        for _ in 0 ..< 3 { endTurn(relay, sink, c) }
        #expect(sink.turns[c]?.count == 1)
    }

    @Test("a turn is capped in size and in number; the rest goes in the next one, in order")
    func batchCap() throws {
        let sink = QueueSink()
        sink.busy = [c]
        let relay = engine(sink)
        let long = String(repeating: "x", count: 7_500)
        let big = try (0 ..< 5).map { try submit(relay, UUID(), c, "\($0)" + long) }
        endTurn(relay, sink, c)
        endTurn(relay, sink, c)
        #expect(sink.turns[c] == [text(big[0], big[1], big[2]), text(big[3], big[4])])
        for body in 0 ..< 25 { try submit(relay, UUID(), c, "\(body)") }
        endTurn(relay, sink, c)
        #expect(relay.queuedMessages(for: c).count == 25 - ChatRelayEngine.maxBatchMessages)
        endTurn(relay, sink, c)
        #expect(relay.state.queued.isEmpty)
    }

    @Test("each message in a shared turn keeps its reply, its hold and its acknowledgement")
    func batchBookkeeping() throws {
        let sink = QueueSink()
        sink.busy = [c]
        let relay = engine(sink)
        let (d, e) = (UUID(), UUID())
        let answered = try submit(relay, a, c, "answer me")
        let held = try submit(relay, b, c, "later is fine")
        let ignored = try submit(relay, d, c, "ignored")
        let quiet = try submit(relay, e, c, "fyi", replyNeeded: false)
        endTurn(relay, sink, c)
        #expect(sink.turns[c] == [text(answered, held, ignored, quiet)])
        #expect(sink.recorded.isEmpty)

        let reply = try submit(relay, c, a, "yes", inReplyTo: answered.message.id)
        #expect(reply.message.inReplyTo == answered.message.id && reply.delivery == .delivered)
        try relay.hold(messageId: held.message.id, chatId: c, note: "building")
        #expect(sink.recorded.map(\.chatId) == [b])
        endTurn(relay, sink, c)
        // Only the ignored one is acknowledged automatically.
        #expect(sink.recorded.map(\.chatId) == [b, d])
        #expect(sink.recorded.last?.text.contains(ignored.message.id.uuidString.lowercased()) == true)
        #expect(relay.state.pendingReplies.map(\.id) == [held.message.id, quiet.message.id])
    }

    @Test("a queued message is not acknowledged at a turn end before it arrived")
    func queuedIsNotAcknowledged() throws {
        let sink = QueueSink()
        sink.busy = [c]
        let relay = engine(sink)
        let sent = try submit(relay, a, c, "hello")
        relay.turnEnded(chatId: c) { _ in false }
        #expect(sink.recorded.isEmpty)
        #expect(relay.state.pendingReplies.map(\.id) == [sent.message.id])
    }

    @Test("a chat being resumed says so, holds one offer at a time, and a failed start keeps everything")
    func resumedChat() throws {
        let sink = QueueSink()
        sink.answersLater = true
        let relay = engine(sink)
        let first = try submit(relay, a, c, "1")
        let second = try submit(relay, b, c, "2")
        #expect(first.delivery == .queued(position: 1, reason: .starting))
        #expect(second.delivery == .queued(position: 2, reason: .starting))
        relay.drainQueues()
        #expect(sink.pending.count == 1)
        // The run never started: nothing left the queue.
        sink.pending.removeFirst()(.busy)
        #expect(relay.queuedMessages(for: c).count == 2)
        relay.drainQueues()
        sink.pending.removeFirst()(.accepted)
        #expect(sink.turns[c] == [text(first, second)])
        #expect(relay.state.queued.isEmpty)
    }

    @Test("a chat that is gone is reported to every sender, and nothing is left behind")
    func goneChatIsReported() throws {
        let sink = QueueSink()
        sink.gone = [c]
        let relay = engine(sink)
        let sent = try submit(relay, a, c, "anyone?")
        let returned = try #require(sink.turns[a]?.first)
        #expect(returned.contains(sent.message.id.uuidString.lowercased()))
        #expect(returned.contains("could not be delivered") && returned.contains("anyone?"))
        #expect(relay.state.queued.isEmpty && relay.state.pendingReplies.isEmpty)
    }

    @Test("a message whose deliveries keep failing goes back to its sender with its text")
    func failedMessageIsReturned() throws {
        let sink = QueueSink()
        sink.failing = [c]
        let relay = engine(sink)
        let sent = try submit(relay, a, c, "please build it")
        for attempt in 1 ..< ChatRelayEngine.maxFailedAttempts {
            #expect(relay.queuedMessages(for: c).map(\.failedAttempts) == [attempt])
            #expect(sink.turns[a] == nil)
            relay.drainQueues()
        }
        #expect(sink.turns[a]?.count == 1)
        let returned = try #require(sink.turns[a]?.first)
        #expect(returned.contains(sent.message.id.uuidString.lowercased()))
        #expect(returned.contains("4 tries failed") && returned.contains("please build it"))
        #expect(sink.turns[c] == nil)
        #expect(relay.state.queued.isEmpty && relay.state.pendingReplies.isEmpty)
    }

    @Test("waiting for a busy chat never counts as a failed delivery")
    func waitingIsNotFailing() throws {
        let sink = QueueSink()
        sink.busy = [c]
        let relay = engine(sink)
        let sent = try submit(relay, a, c, "later")
        for _ in 0 ..< 50 { relay.drainQueues() }
        #expect(relay.queuedMessages(for: c).map(\.failedAttempts) == [0])
        endTurn(relay, sink, c)
        #expect(sink.turns[c] == [text(sent)])
    }

    @Test("only the messages that used up their tries go back; a newer one keeps its own count")
    func eachMessageHasItsOwnCount() throws {
        let sink = QueueSink()
        sink.failing = [c]
        let relay = engine(sink)
        try submit(relay, a, c, "old")
        relay.drainQueues()
        let newer = try submit(relay, b, c, "new")
        relay.drainQueues()
        #expect(sink.turns[a]?.count == 1)
        #expect(relay.queuedMessages(for: c).map(\.message.id) == [newer.message.id])
        sink.failing = []
        relay.drainQueues()
        #expect(sink.turns[c] == [text(newer)])
        #expect(sink.turns[b] == nil)
    }

    @Test("the count of failed deliveries survives a relaunch")
    func failedCountSurvivesRelaunch() throws {
        let sink = QueueSink()
        sink.failing = [c]
        let relay = engine(sink)
        try submit(relay, a, c, "hello")
        relay.drainQueues()
        let data = try JSONEncoder().encode(relay.state)
        let restored = try JSONDecoder().decode(ChatRelayState.self, from: data)
        #expect(restored.queued.map(\.failedAttempts) == [2])
        let next = engine(sink, state: restored)
        next.drainQueues()
        #expect(sink.turns[a] == nil)
        next.drainQueues()
        #expect(sink.turns[a]?.count == 1)
    }

    @Test("a returned message its sender can't take is written into the sender's chat")
    func returnedMessageIsNeverLost() throws {
        let sink = QueueSink()
        sink.gone = [c]
        sink.busy = [a]
        let relay = engine(sink)
        try submit(relay, a, c, "keep me")
        #expect(relay.queuedMessages(for: a).count == 1)
        sink.failing = [a]
        sink.busy = []
        for _ in 0 ..< 10 { relay.drainQueues() }
        #expect(sink.recorded.map(\.chatId) == [a])
        #expect(sink.recorded[0].text.contains("keep me"))
        #expect(relay.state.queued.isEmpty)
    }

    @Test("a queued message never expires, and keeps its bookkeeping")
    func queuedNeverExpires() throws {
        let sink = QueueSink()
        sink.busy = [b]
        let clock = QueueClock()
        let relay = engine(sink, clock: clock)
        let old = try submit(relay, a, b, "old")
        clock.advance(30 * 24 * 3600)
        relay.prune()
        endTurn(relay, sink, b)
        #expect(sink.turns[b] == [text(old)])
        let reply = try submit(relay, b, a, "at last", inReplyTo: old.message.id)
        #expect(reply.message.inReplyTo == old.message.id)
    }

    @Test("an invalid body and a send to yourself still throw and queue nothing")
    func callerMistakesStillThrow() {
        let relay = engine(QueueSink())
        #expect(throws: ChatRelaySendError.invalidBody(.emptyBody)) { try submit(relay, a, b, "   ") }
        #expect(throws: ChatRelaySendError.isSender) { try submit(relay, a, a, "hi") }
        #expect(relay.state == ChatRelayState())
    }

    // MARK: - Pacing

    @Test("the delay grows from nothing to its cap")
    func paceDelays() {
        #expect((0 ... 9).map(ChatRelayEngine.paceDelay) == [0, 0, 0, 15, 30, 60, 120, 180, 180, 180])
        #expect(ChatRelayEngine.paceDelay(afterExchanges: 10_000) == 180)
    }

    @Test("two unattended chats keep getting through, spaced out from the end of each turn, until a person types")
    func pacingGrowsCapsAndResets() throws {
        let sink = QueueSink()
        let clock = QueueClock()
        let relay = engine(sink, clock: clock)
        for count in 0 ..< 9 {
            let delay = ChatRelayEngine.paceDelay(afterExchanges: count)
            let sent = try submit(relay, a, b, "\(count)")
            if delay > 0 {
                #expect(sent.delivery == .queued(position: 1, reason: .paced))
                #expect(relay.nextPacedDelivery == clock.now.addingTimeInterval(delay))
                clock.advance(delay - 1)
                relay.drainQueues()
                #expect(sink.turns[b]?.count == count)
                clock.advance(1)
                relay.drainQueues()
            }
            #expect(sink.turns[b]?.count == count + 1)
            // The turn itself takes a while; the pause starts when it ends.
            clock.advance(500)
            endTurn(relay, sink, b)
        }
        #expect(relay.nextPacedDelivery == nil)

        #expect(try submit(relay, a, b, "waits").delivery == .queued(position: 1, reason: .paced))
        // A person typing somewhere else changes nothing; in the sender's chat it does.
        relay.noteHumanTurn(chatId: c)
        relay.drainQueues()
        #expect(sink.turns[b]?.count == 9)
        relay.noteHumanTurn(chatId: a)
        relay.drainQueues()
        #expect(sink.turns[b]?.count == 10)
        endTurn(relay, sink, b)
        #expect(try submit(relay, a, b, "fresh").delivery == .delivered)
    }

    @Test("Deliver Waiting Messages ends the delay")
    func ownerDelivers() throws {
        let sink = QueueSink()
        let relay = engine(sink)
        sink.alwaysFree = true
        for body in ["1", "2", "3"] { try submit(relay, a, b, body) }
        let paced = try ["4", "5"].map { try submit(relay, a, b, $0) }
        #expect(paced[1].delivery == .queued(position: 2, reason: .paced))
        relay.deliverWaiting(to: b)
        #expect(sink.turns[b]?.last == text(paced[0], paced[1]))
        #expect(relay.waitingCounts.isEmpty)
        relay.deliverWaiting(to: c)
        #expect(sink.turns[c] == nil)
    }

    @Test("a reply is never paced, and takes paced messages ahead of it along in order")
    func repliesAreNotPaced() throws {
        let sink = QueueSink()
        sink.alwaysFree = true
        let relay = engine(sink)
        let question = try submit(relay, a, b, "1")
        try submit(relay, a, b, "2")
        try submit(relay, a, b, "3")
        let reply = try submit(relay, b, a, "answer", inReplyTo: question.message.id)
        #expect(reply.delivery == .delivered)
        #expect(relay.state.exchangeCounts[ChatRelayState.pairKey(a, b)] == 3)
        let paced = try submit(relay, b, a, "new topic")
        #expect(paced.delivery == .queued(position: 1, reason: .paced))
        let late = try submit(relay, b, a, "more", inReplyTo: question.message.id)
        #expect(late.delivery == .delivered)
        #expect(sink.turns[a] == [text(reply), text(paced, late)])
    }

    @Test("a clock set back does not stretch a delay")
    func clockSetBack() throws {
        let sink = QueueSink()
        sink.alwaysFree = true
        let clock = QueueClock()
        let relay = engine(sink, clock: clock)
        for body in ["1", "2", "3", "4"] { try submit(relay, a, b, body) }
        clock.advance(-86_400)
        let next = try #require(relay.nextPacedDelivery)
        #expect(next <= clock.now.addingTimeInterval(ChatRelayEngine.maxPaceDelay))
    }

    // MARK: - Relaunch

    @Test("a relaunch at every stage delivers each message exactly once")
    func relaunchAtEveryStage() throws {
        let sink = QueueSink()
        sink.busy = [c]
        var disk: [ChatRelayState] = []
        let relay = engine(sink, saved: { disk.append($0) })
        let first = try submit(relay, a, c, "same body")
        let second = try submit(relay, b, c, "same body")
        let queued = try #require(disk.last)
        endTurn(relay, sink, c)
        #expect(sink.turns[c] == [text(first, second)])
        let takenOnly = try #require(disk.last { $0.queued.contains { $0.handedOver } })

        // Quit while both waited: they go out once.
        let waiting = QueueSink()
        let afterQueued = engine(waiting, state: queued)
        afterQueued.drainQueues()
        #expect(waiting.turns[c] == [text(first, second)])
        #expect(afterQueued.state.queued.isEmpty)

        // Quit after the turn was saved, before the queue noticed: not sent again.
        for state in [queued, takenOnly] {
            let savedTurn = QueueSink()
            savedTurn.saved[c] = [text(first, second)]
            let relaunched = engine(savedTurn, state: state)
            relaunched.drainQueues()
            #expect(savedTurn.turns[c] == nil)
            #expect(relaunched.state.queued.isEmpty)
        }

        // Quit after the chat took the turn, before the turn was saved: sent again.
        let lostTurn = QueueSink()
        let afterLoss = engine(lostTurn, state: takenOnly)
        afterLoss.drainQueues()
        #expect(lostTurn.turns[c] == [text(first, second)])
    }

    @Test("a queue from the last launch waits until the transcript can be read")
    func unreadableTranscript() throws {
        let sink = QueueSink()
        sink.busy = [c]
        let relay = engine(sink)
        let sent = try submit(relay, a, c, "hi")
        let next = QueueSink()
        next.unreadable = true
        let relaunched = engine(next, state: relay.state)
        relaunched.drainQueues()
        #expect(next.turns[c] == nil && relaunched.queuedMessages(for: c).count == 1)
        next.unreadable = false
        relaunched.drainQueues()
        #expect(next.turns[c] == [text(sent)])
    }

    @Test("a turn that isn't saved yet keeps its messages on disk without offering them again")
    func unsavedTurn() throws {
        let sink = QueueSink()
        sink.savesTurns = false
        let relay = engine(sink)
        let sent = try submit(relay, a, c, "hi")
        #expect(sent.delivery == .delivered)
        #expect(relay.state.queued.map(\.handedOver) == [true])
        #expect(relay.waitingCounts.isEmpty)
        endTurn(relay, sink, c)
        #expect(sink.turns[c]?.count == 1)
        sink.saved = sink.turns
        relay.drainQueues()
        #expect(relay.state.queued.isEmpty)
    }

    @Test("state survives the disk and drains in order after a relaunch")
    func persistenceKeepsOrder() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-relay-queue-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("chat-relay.json")
        let sink = QueueSink()
        sink.busy = [c]
        let relay = engine(sink, saved: { ChatRelayStore.save($0, to: url) })
        let receipts = try [a, b, a].enumerated().map { try submit(relay, $0.element, c, "q\($0.offset)") }
        ChatRelayStore.flushSync(timeout: 5)
        let loaded = ChatRelayStore.load(from: url)
        #expect(loaded == relay.state)
        let next = QueueSink()
        engine(next, state: loaded).drainQueues()
        #expect(next.turns[c] == [text(receipts[0], receipts[1], receipts[2])])
    }

    // MARK: - Saved state from earlier versions

    @Test("state saved before the queue existed loads with an empty queue, and its counts only pace")
    func releasedStateLoads() throws {
        let key = ChatRelayState.pairKey(a, b)
        let json = #"{"pendingReplies":[],"exchangeCounts":{"\#(key)":3},"unrecordedNotes":[]}"#
        let state = try JSONDecoder().decode(ChatRelayState.self, from: Data(json.utf8))
        #expect(state.queued.isEmpty && state.lastExchanges.isEmpty)
        let sink = QueueSink()
        // The old guard would hold this one until a person typed.
        #expect(try submit(engine(sink, state: state), a, b, "4").delivery == .delivered)
    }

    @Test("a queue saved with the old pause reasons loads and drains by itself, in order")
    func pausedQueueStateLoads() throws {
        let messages = [
            ChatRelayMessage(fromChatId: a, fromTitle: "A", toChatId: b, body: "first"),
            ChatRelayMessage(fromChatId: a, fromTitle: "A", toChatId: b, body: "ok", inReplyTo: UUID()),
            ChatRelayMessage(fromChatId: a, fromTitle: "A", toChatId: b, body: "third"),
        ]
        let reasons = [#""loopPause""#, #""wakeLimit""#, "null"]
        let items = try zip(messages, reasons).map { message, reason -> String in
            let encoded = String(decoding: try JSONEncoder().encode(message), as: UTF8.self)
            // A reply's text had no message id then.
            let text = message.inReplyTo == nil ? "message id \(message.id.uuidString.lowercased())" : "Reply: ok"
            return
                #"{"message":\#(encoded),"text":"\#(text)","queuedAt":800000000,"reason":\#(reason),"released":false}"#
        }
        let key = ChatRelayState.pairKey(a, b)
        let json = #"{"exchangeCounts":{"\#(key)":3},"queued":[\#(items.joined(separator: ","))]}"#
        let state = try JSONDecoder().decode(ChatRelayState.self, from: Data(json.utf8))
        #expect(state.queued.map(\.message.id) == messages.map(\.id))
        #expect(state.queued.allSatisfy { $0.reason == nil && !$0.handedOver })
        // Every text names its own message now, so it can be found in a transcript.
        for item in state.queued { #expect(item.text.contains(item.message.id.uuidString.lowercased())) }
        let sink = QueueSink()
        engine(sink, state: state).drainQueues()
        #expect(sink.turns[b] == [ChatRelayFormatter.turnText(state.queued.map(\.text))])
    }

    @Test("a saved file that can't be read is kept aside, not written over")
    func unreadableFileIsKept() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-relay-bad-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("chat-relay.json")
        try Data("not json".utf8).write(to: url)
        #expect(ChatRelayStore.load(from: url) == ChatRelayState())
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(names.contains { $0.hasPrefix("unreadable-") })
    }
}
