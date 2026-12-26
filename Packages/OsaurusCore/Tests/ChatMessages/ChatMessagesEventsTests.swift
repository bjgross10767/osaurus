// Copyright © 2026 osaurus.

import Foundation
import NIOCore
import NIOEmbedded
import Testing

@testable import OsaurusCore

/// One parsed server-sent event.
struct StreamedEvent {
    var name = ""
    var id: String?
    var data: [String: Any] = [:]

    init(_ frame: String) {
        for line in frame.split(separator: "\n") {
            if line.hasPrefix("event: ") { name = String(line.dropFirst(7)) }
            if line.hasPrefix("id: ") { id = String(line.dropFirst(4)) }
            if line.hasPrefix("data: ") {
                data = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8))) as? [String: Any] ?? [:]
            }
        }
    }
}

final class EventListener: ChatEventReceiver, @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [String] = []
    private(set) var ended = false

    func deliver(_ frames: [String], fresh _: Bool) { lock.withLock { self.frames += frames } }
    func end() { lock.withLock { ended = true } }

    /// What came since the last call.
    func take() -> [StreamedEvent] {
        lock.withLock {
            defer { frames = [] }
            return frames.map(StreamedEvent.init)
        }
    }
}

@Suite("ChatMessages event hub")
struct ChatMessagesEventHubTests {
    private let hub = ChatEventHub()
    private let chat = UUID()
    private let reply = ChatEventFrame.Reply(id: UUID(), turnId: UUID())
    private let turn = UUID()

    private func join(
        _ listener: EventListener,
        after id: String? = nil,
        frame: ChatEventFrame = .init(),
        secrets: [String: String] = [:]
    ) async throws -> UUID {
        let token = try #require(hub.reserve(chat))
        hub.join(
            chat,
            token: token,
            receiver: listener,
            lastEventId: id,
            frame: frame,
            messages: #"[{"status":"queued"}]"#,
            secrets: secrets
        )
        await hub.drain()
        return token
    }

    private func frame(_ text: String, tools: [ChatEventFrame.Tool] = []) -> ChatEventFrame {
        .init(reply: reply, texts: [.init(turnId: turn, content: text)], tools: tools)
    }

    @Test func aReplyFromStartToEnd() async throws {
        let listener = EventListener()
        _ = try await join(listener)
        let state = try #require(listener.take().first)
        #expect(state.name == "state" && state.data["replying"] as? Bool == false)
        #expect((state.data["messages"] as? [Any])?.count == 1 && (state.data["tools"] as? [Any])?.isEmpty == true)

        hub.update(chat, to: frame("He"))
        hub.update(chat, to: frame("He"))
        hub.update(chat, to: frame("Hello 👋 there"))
        hub.update(chat, to: frame("Rewritten"))
        hub.replyEnded(reply, in: chat, .init(outcome: .failed, detail: "no"))
        hub.update(chat, to: .init())
        await hub.drain()
        let events = listener.take()
        #expect(
            events.map(\.name) == ["replying", "text", "text", "text", "turn_finished", "replying"]
        )
        #expect(events[0].data["reply_id"] as? String == reply.id?.uuidString)
        #expect(events[1].data["delta"] as? String == "He" && events[1].data["offset"] as? Int == 0)
        #expect(events[2].data["delta"] as? String == "llo 👋 there" && events[2].data["offset"] as? Int == 2)
        #expect(events[3].data["replace"] as? Bool == true && events[3].data["delta"] as? String == "Rewritten")
        #expect(events[4].data["outcome"] as? String == "failed")
        #expect(events[4].data["reason"] as? String == "reply_failed" && events[4].data["detail"] as? String == "no")
        #expect(events[5].data["replying"] as? Bool == false)
        #expect(Set(events.compactMap(\.id)).count == events.count)
    }

    @Test func aReplyShorterThanALookIsStillTold() async throws {
        let listener = EventListener()
        _ = try await join(listener)
        _ = listener.take()
        hub.replyEnded(reply, in: chat, .init(outcome: .done))
        let next = ChatEventFrame.Reply(id: UUID(), turnId: UUID())
        hub.update(chat, to: .init(reply: next))
        // Stopped before its run began: nobody reports that one.
        hub.update(chat, to: .init())
        await hub.drain()
        let events = listener.take()
        #expect(
            events.map(\.name) == [
                "replying", "turn_finished", "replying", "turn_finished", "replying",
            ]
        )
        #expect(events[3].data["outcome"] as? String == "stopped")
    }

    @Test func toolsAreMaskedAndCapped() async throws {
        let listener = EventListener()
        _ = try await join(listener, secrets: ["KEY": "hunter2-secret"])
        _ = listener.take()
        var tool = ChatEventFrame.Tool(
            turnId: turn,
            id: "c1",
            name: "shell_run",
            status: .running,
            arguments: #"{"k":"hunter2-secret"}"#
        )
        hub.update(chat, to: frame("", tools: [tool]))
        tool.status = .ok
        // The secret straddles the cut.
        tool.output = String(repeating: "x", count: ChatEventHub.maxToolBytes - 4) + "hunter2-secret"
        hub.update(chat, to: frame("", tools: [tool]))
        hub.update(chat, to: frame("", tools: [tool]))
        await hub.drain()
        let events = listener.take().filter { $0.name == "tool" }
        #expect(events.map { $0.data["status"] as? String } == ["running", "ok"])
        #expect(events[0].data["arguments"] as? String == #"{"k":"[REDACTED:KEY]"}"#)
        #expect(events[0].data["output"] is NSNull && events[0].data["truncated"] as? Bool == false)
        let output = try #require(events[1].data["output"] as? String)
        #expect(output.utf8.count <= ChatEventHub.maxToolBytes && !output.contains("hunter2"))
        #expect(events[1].data["truncated"] as? Bool == true)

        // Someone who joins now sees the same.
        let late = EventListener()
        _ = try await join(late, frame: frame("", tools: [tool]), secrets: ["KEY": "hunter2-secret"])
        let state = try #require(late.take().first)
        #expect((state.data["tools"] as? [[String: Any]])?.first?["output"] as? String == output)
    }

    @Test func resumesWhereItLeftOrStartsOver() async throws {
        let first = EventListener()
        let token = try await join(first, frame: frame("one"))
        let state = try #require(first.take().first)
        #expect((state.data["text"] as? [[String: Any]])?.first?["text"] as? String == "one")
        hub.update(chat, to: frame("one two"))
        await hub.drain()
        let seen = try #require(first.take().last?.id)
        hub.leave(chat, token: token)
        hub.update(chat, to: frame("one two three"))
        hub.messagesChanged([#"{"status":"done"}"#], all: "[]", in: chat)
        await hub.drain()
        #expect(first.take().isEmpty)

        let second = EventListener()
        _ = try await join(second, after: seen, frame: frame("one two three"))
        let missed = second.take()
        #expect(missed.map(\.name) == ["text", "message", "replying"])
        #expect(missed[0].data["delta"] as? String == " three")
        #expect(missed[2].data["replying"] as? Bool == true)

        // From the state that began a stream, too.
        let third = EventListener()
        _ = try await join(third, after: state.id, frame: frame("one two three"))
        #expect(third.take().map(\.name) == ["text", "text", "message", "replying"])

        let stranger = EventListener()
        _ = try await join(stranger, after: "deadbeef-5", frame: frame("one two three"))
        let resync = stranger.take()
        #expect(resync.map(\.name) == ["resync", "state"])
        #expect(resync[0].data["reason"] as? String == "unknown_event_id")
    }

    @Test func keepsOnlyTheNewestEvents() async throws {
        let listener = EventListener()
        let token = try await join(listener)
        let old = try #require(listener.take().first?.id)
        for index in 0 ... ChatEventHub.maxEvents { hub.messagesChanged(["{\"n\":\(index)}"], all: "[]", in: chat) }
        await hub.drain()
        #expect(listener.take().count == ChatEventHub.maxEvents + 1)
        hub.leave(chat, token: token)
        let late = EventListener()
        _ = try await join(late, after: old)
        #expect(late.take().first?.data["reason"] as? String == "expired")

        let big = String(repeating: "x", count: 300_000)
        for _ in 0 ..< 5 { hub.messagesChanged(["{\"n\":\"\(big)\"}"], all: "[]", in: chat) }
        await hub.drain()
        #expect(late.take().count > 4, "a listener still gets each")
    }

    @Test func boundsStreamsAndForgetsLater() async throws {
        let tokens = try (0 ..< ChatEventHub.maxStreamsPerChat).map { _ in try #require(hub.reserve(chat)) }
        #expect(hub.reserve(chat) == nil)
        let others = (0 ..< 20).compactMap { _ in hub.reserve(UUID()) }
        #expect(others.count == ChatEventHub.maxStreams - ChatEventHub.maxStreamsPerChat)
        let now = Date()
        for token in tokens { hub.leave(chat, token: token, now: now) }
        #expect(hub.isWanted(chat, now: now.addingTimeInterval(ChatEventHub.linger - 1)))
        #expect(!hub.isWanted(chat, now: now.addingTimeInterval(ChatEventHub.linger)))
        #expect(!hub.isWanted(chat, now: now))
        #expect(hub.reserve(chat) != nil)
    }

    @Test func endsWithTheChat() async throws {
        let listener = EventListener()
        _ = try await join(listener)
        _ = listener.take()
        hub.chatDeleted(chat)
        await hub.drain()
        #expect(listener.take().map(\.name) == ["chat_deleted"] && listener.ended)
    }
}

/// The connection on a clock the test moves.
@Suite("ChatMessages event connection")
struct ChatMessagesEventConnectionTests {
    private final class Wire {
        let loop = EmbeddedEventLoop()
        var written: [String] = []
        var promises: [EventLoopPromise<Void>] = []
        var (ended, closed, resyncs) = (0, 0, 0)
        /// Whether the client takes what is written.
        var reads = true
        /// Whether the caller's key is still good.
        var allowed = true
        var expiresAt: Date?
        lazy var connection = ChatEventConnection(
            loop: loop,
            transport: .init(
                write: { [unowned self] text, promise in
                    written.append(text)
                    if reads { promise.succeed(()) } else { promises.append(promise) }
                },
                end: { [unowned self] in ended += 1 },
                close: { [unowned self] in closed += 1 },
                resync: { [unowned self] in resyncs += 1 },
                isAllowed: { [unowned self] in allowed }
            ),
            expiresAt: expiresAt
        )
        func read() {
            let waiting = promises
            promises = []
            for promise in waiting { promise.succeed(()) }
            loop.run()
        }
    }

    @Test func heartbeatOnlyWhenQuiet() {
        let wire = Wire()
        wire.connection.receive(["a"], fresh: true)
        wire.loop.advanceTime(by: .seconds(14))
        wire.connection.receive(["b"], fresh: false)
        wire.loop.advanceTime(by: .seconds(14))
        #expect(wire.written == ["a", "b"])
        wire.loop.advanceTime(by: .seconds(1))
        #expect(wire.written.count == 3 && wire.written[2].hasPrefix("event: heartbeat\ndata: {\"at\":"))
        wire.loop.advanceTime(by: .seconds(30))
        #expect(wire.written.count == 5)
        wire.connection.stop()
        wire.loop.advanceTime(by: .seconds(60))
        #expect(wire.written.count == 5 && wire.closed == 0)
    }

    @Test func theStreamEndsWithItsKey() {
        let wire = Wire()
        wire.expiresAt = Date(timeIntervalSinceNow: 5)
        wire.connection.receive(["a"], fresh: true)
        wire.loop.advanceTime(by: .seconds(4))
        #expect(wire.closed == 0)
        // Before the next heartbeat.
        wire.loop.advanceTime(by: .seconds(1))
        #expect(wire.closed == 1)

        // The timer stood still while the Mac slept.
        let slept = Wire()
        slept.expiresAt = Date(timeIntervalSinceNow: 0.05)
        slept.connection.receive(["a"], fresh: true)
        Thread.sleep(forTimeInterval: 0.1)
        slept.connection.receive(["b"], fresh: false)
        #expect(slept.written == ["a"] && slept.closed == 1)
    }

    @Test func aRevokedKeyEndsTheStream() {
        let wire = Wire()
        wire.connection.receive(["a"], fresh: true)
        wire.allowed = false
        wire.connection.receive(["b"], fresh: false)
        #expect(wire.written == ["a"] && wire.closed == 1)

        // A quiet stream ends with its next heartbeat.
        let quiet = Wire()
        quiet.connection.receive(["a"], fresh: true)
        quiet.allowed = false
        quiet.loop.advanceTime(by: .seconds(15))
        #expect(quiet.written == ["a"] && quiet.closed == 1)
    }

    @Test func slowClientLosesEventsNotTheConnection() {
        let wire = Wire()
        wire.reads = false
        wire.connection.receive(["first"], fresh: true)
        let half = String(repeating: "x", count: ChatEventConnection.maxPending / 2 + 1)
        wire.connection.receive([half], fresh: false)
        #expect(wire.written == ["first"], "one write at a time")
        wire.connection.receive([half], fresh: false)
        wire.connection.receive(["dropped too"], fresh: false)
        #expect(wire.resyncs == 0)
        wire.read()
        #expect(wire.resyncs == 1 && wire.written == ["first"])
        wire.connection.receive(["on its way before the fresh start"], fresh: false)
        wire.connection.receive(["resync", "state"], fresh: true)
        wire.connection.receive(["next"], fresh: false)
        wire.read()
        wire.read()
        #expect(wire.written == ["first", "resyncstate", "next"])
        #expect(wire.closed == 0)
        wire.connection.stop()
    }

    @Test func clientThatTakesNothingIsDropped() {
        let wire = Wire()
        wire.reads = false
        wire.connection.receive(["a"], fresh: true)
        wire.loop.advanceTime(by: .seconds(59))
        #expect(wire.closed == 0)
        wire.loop.advanceTime(by: .seconds(1))
        #expect(wire.closed == 1)
        wire.connection.receive(["b"], fresh: false)
        wire.read()
        #expect(wire.written == ["a"])
    }

    @Test func failedWriteCloses() {
        let wire = Wire()
        wire.reads = false
        wire.connection.receive(["a"], fresh: true)
        wire.promises[0].fail(ChannelError.ioOnClosedChannel)
        wire.promises = []
        #expect(wire.closed == 1)
    }

    @Test func endsAfterTheLastEvent() {
        let wire = Wire()
        wire.reads = false
        wire.connection.receive(["a"], fresh: true)
        wire.connection.receive(["chat_deleted"], fresh: false)
        wire.connection.end()
        wire.loop.run()
        #expect(wire.ended == 0)
        wire.read()
        wire.read()
        #expect(wire.written == ["a", "chat_deleted"] && wire.ended == 1)
    }
}
