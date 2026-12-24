//
//  ChatSessionOwnTurnTests.swift
//  osaurusTests
//
//  Turns a harness starts itself, in real chats on a fake `claude` whose
//  frames each test writes.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
@Suite("Chat harness own turns", .serialized)
struct ChatSessionOwnTurnTests {
    private typealias Frame = ScriptedClaude

    /// A saved chat whose agent runs on the fake, with one exchange done.
    @MainActor
    private final class Bench {
        let claude: ScriptedClaude
        let chat: ChatSession
        let chatId = UUID()
        private let agent: Agent
        private let previousPort: Int?

        init() throws {
            claude = try ScriptedClaude()
            HarnessRuntimeStore.shared.upsert(claude.runtime)
            var agent = Agent(name: "Own turns", autonomousExec: AutonomousExecConfig(enabled: false))
            agent.runtime = .harness(claude.runtime.id)
            AgentManager.shared.add(agent)
            self.agent = agent
            previousPort = HarnessTurnDriver.apiPortOverride
            HarnessTurnDriver.apiPortOverride = 1
            chat = ChatSession()
            chat.agentId = agent.id
            chat.sessionId = chatId
            LiveChatSessionRegistry.shared.register(chat, id: chatId)
        }

        func start() async throws {
            chat.send("go")
            let id = try await claude.message()
            try claude.emit(Frame.initFrame, Frame.text("STARTED"), Frame.result([id]))
            try await waitUntil { !self.chat.hasRunUnderWay && !self.chat.isStreaming }
            #expect(replies == ["STARTED"])
        }

        var replies: [String] { chat.turns.filter { $0.role == .assistant }.map(\.content) }
        var userTexts: [String] { chat.turns.filter { $0.role == .user }.map(\.content) }

        func stored() async -> ChatSessionData? {
            guard case .found(let data) = await HostTurnDelivery.stored(chatId) else { return nil }
            return data
        }

        func finish() async {
            chat.stop()
            await HarnessSessionManager.shared.close(chatId: chatId)
            BackgroundTaskManager.shared.finalizeTask(chatId)
            LiveChatSessionRegistry.shared.unregister(id: chatId)
            HarnessTurnDriver.apiPortOverride = previousPort
            _ = await AgentManager.shared.delete(id: agent.id)
            HarnessRuntimeStore.shared.remove(id: claude.runtime.id)
            claude.remove()
        }
    }

    private func withBench(_ body: @MainActor @Sendable @escaping (Bench) async throws -> Void) async throws {
        try await ChatHistoryTestStorage.run {
            HostContinuationInbox.shared._reloadForTesting(empty: true)
            ChatRelayService.shared._reloadForTesting(empty: true)
            let bench = try Bench()
            do {
                try await bench.start()
                try await body(bench)
            } catch {
                await bench.finish()
                throw error
            }
            await bench.finish()
            HostContinuationInbox.shared._reloadForTesting(empty: true)
            ChatRelayService.shared._reloadForTesting(empty: true)
        }
    }

    @Test("an own turn streams into the open chat as a reply of its own, and is saved")
    func openChat() async throws {
        try await withBench { bench in
            let chat = bench.chat
            let title = chat.title
            try bench.claude.emit(Frame.taskEnded, Frame.initFrame, Frame.text("The tests "))
            try await waitUntil { bench.replies.last == "The tests " && chat.isStreaming }
            // A run like any other, but nobody asked for it.
            #expect(chat.hasRunUnderWay)
            #expect(!HarnessBridgeCall.hasAttendedTurn(chatId: bench.chatId))
            #expect(SessionActivityMonitor.shared.status(for: bench.chatId) == .working)

            try bench.claude.emit(
                #"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","id":"t1","name":"Read"}}}"#,
                Frame.text("passed."),
                Frame.result(origin: Frame.taskOrigin)
            )
            try await waitUntil { !chat.hasRunUnderWay && !chat.isStreaming }
            #expect(bench.userTexts == ["go"])
            #expect(bench.replies.count == 2)
            #expect(bench.replies.last?.hasSuffix("passed.") == true)
            #expect(chat.lastStreamError == nil)
            #expect(chat.title == title)
            let events = ConversationEventLog.shared.events(for: bench.chatId)
            #expect(events.map(\.text) == [L("Continued after a background task")])

            let stored = await bench.stored()
            #expect(stored?.turns.map(\.role) == [.user, .assistant, .assistant])
            #expect(stored?.turns.last?.content == bench.replies.last)
        }
    }

    @Test("a closed chat gets the reply in its history")
    func closedChat() async throws {
        try await withBench { bench in
            LiveChatSessionRegistry.shared.unregister(id: bench.chatId)
            try bench.claude.emit(Frame.taskEnded, Frame.initFrame, Frame.text("done while "))
            try await waitUntil { BackgroundTaskManager.shared.backgroundTasks[bench.chatId]?.status == .running }
            try bench.claude.emit(Frame.text("closed"), Frame.result(origin: Frame.subagentOrigin))
            try await waitUntil {
                BackgroundTaskManager.shared.backgroundTasks[bench.chatId]?.status.isActive != true
            }
            let stored = await bench.stored()
            #expect(stored?.turns.map(\.content) == ["go", "STARTED", "done while closed"])
            #expect(stored?.turns.last?.role == .assistant)
        }
    }

    @Test("completions with nothing to say show nothing")
    func emptyResult() async throws {
        try await withBench { bench in
            try bench.claude.emit(
                Frame.taskEnded,
                Frame.initFrame,
                Frame.result(origin: Frame.taskOrigin, turns: 0)
            )
            try await Task.sleep(for: .milliseconds(500))
            #expect(!bench.chat.hasRunUnderWay)
            #expect(bench.chat.turns.count == 2)
            #expect(ConversationEventLog.shared.events(for: bench.chatId).isEmpty)
        }
    }

    @Test("a chat that isn't free gets the whole turn once it is")
    func busyChat() async throws {
        try await withBench { bench in
            bench.chat.isHydratingTranscript = true
            try bench.claude.emit(
                Frame.taskEnded,
                Frame.initFrame,
                Frame.text("nothing "),
                Frame.text("lost"),
                Frame.result(origin: Frame.taskOrigin)
            )
            try await Task.sleep(for: .milliseconds(400))
            #expect(bench.chat.turns.count == 2)
            bench.chat.isHydratingTranscript = false
            try await waitUntil { bench.replies.last == "nothing lost" && !bench.chat.hasRunUnderWay }
            #expect(bench.chat.turns.count == 3)
        }
    }

    @Test("messages wait for an own turn, then go in order")
    func messagesWait() async throws {
        try await withBench { bench in
            let chat = bench.chat
            try bench.claude.emit(Frame.taskEnded, Frame.initFrame, Frame.text("working"))
            try await waitUntil { chat.isStreaming }

            // A relayed message finds the chat busy.
            let host = UUID()
            #expect(chat.takeHostTurn("relay", turnId: host) == .refused)
            chat.enqueueSend("typed", attachments: [])
            #expect(bench.userTexts == ["go"])
            try bench.claude.emit(Frame.result(origin: Frame.taskOrigin))

            let id = try await bench.claude.message(2)
            try bench.claude.emit(Frame.initFrame, Frame.text("answer"), Frame.result([id]))
            try await waitUntil { bench.replies.last == "answer" && !chat.hasRunUnderWay }
            #expect(bench.replies == ["STARTED", "working", "answer"])
            #expect(bench.userTexts == ["go", "typed"])
        }
    }

    @Test("Stop ends an own turn, and the next message works")
    func stop() async throws {
        try await withBench { bench in
            let chat = bench.chat
            try bench.claude.emit(Frame.taskEnded, Frame.initFrame, Frame.text("partial"))
            try await waitUntil { chat.isStreaming && bench.replies.last == "partial" }
            chat.stop()
            #expect(!chat.hasRunUnderWay)
            try await waitUntil {
                bench.claude.received().contains { $0["type"] as? String == "control_request" }
            }
            try bench.claude.emit(Frame.result(origin: Frame.taskOrigin, error: "aborted"))

            chat.send("next")
            let id = try await bench.claude.message(2)
            try bench.claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([id]))
            try await waitUntil { bench.replies.last == "ok" && !chat.hasRunUnderWay }
            #expect(bench.replies == ["STARTED", "partial", "ok"])
        }
    }

    /// The live case: the chat's task ended just before the message, and its
    /// empty result used to end the reply and acknowledge the message.
    @Test("a relayed message isn't acknowledged before its own answer")
    func relayedMessage() async throws {
        try await withBench { bench in
            let sent = try ChatRelayService.shared.send(
                fromChatId: UUID(),
                fromTitle: "Sender",
                toChatId: bench.chatId,
                body: "please check",
                inReplyTo: nil,
                replyNeeded: true
            )
            let id = try await bench.claude.message(2)
            try bench.claude.emit(Frame.initFrame, Frame.result(origin: Frame.taskOrigin, turns: 0), Frame.initFrame)
            try await Task.sleep(for: .milliseconds(400))
            #expect(bench.chat.hasRunUnderWay)
            #expect(ChatRelayService.shared.isAwaitingReplyForTesting(sent.message.id))
            try bench.claude.emit(Frame.text("checked"), Frame.result([id]))
            try await waitUntil { bench.replies.last == "checked" && !bench.chat.hasRunUnderWay }
            #expect(!ChatRelayService.shared.isAwaitingReplyForTesting(sent.message.id))
        }
    }
}

@MainActor
private func waitUntil(
    timeout: Duration = .seconds(15),
    _ predicate: @MainActor () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if predicate() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw NSError(domain: "ChatSessionOwnTurnTests.timeout", code: 2)
}
