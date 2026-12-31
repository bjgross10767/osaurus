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
            await HarnessSessionManager.shared.registerForTesting(
                HarnessSession(chatId: chatId, unansweredGrace: 0.5)
            )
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
                fromChatId: RelayTestSender.make(),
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

    // MARK: - Messages the harness never took

    private func relay(_ body: String, to bench: Bench) throws -> UUID {
        try ChatRelayService.shared.send(
            fromChatId: RelayTestSender.make(),
            fromTitle: "Sender",
            toChatId: bench.chatId,
            body: body,
            inReplyTo: nil,
            replyNeeded: true
        ).message.id
    }

    @Test("a relayed message the CLI ignores goes back in line and is offered again")
    func ignoredRelayedMessage() async throws {
        try await withBench { bench in
            let relay = ChatRelayService.shared
            let id = try self.relay("please check", to: bench)
            let first = try await bench.claude.message(2)
            #expect(bench.userTexts.count == 2)
            // Shown, but not saved: quitting now must not lose it.
            bench.chat.save()
            #expect(await bench.stored()?.turns.count == 2)

            try bench.claude.emit(Frame.initFrame, Frame.result(origin: Frame.taskOrigin, turns: 0))
            try await waitUntil { !bench.chat.hasRunUnderWay && bench.chat.returnedHostTurn != nil }
            #expect(bench.userTexts == ["go"])
            #expect(bench.replies == ["STARTED"])
            #expect(relay.waitingCount(for: bench.chatId) == 1)
            #expect(relay.isAwaitingReplyForTesting(id))
            // It rests instead of being sent in a loop.
            relay.retry()
            try await Task.sleep(for: .milliseconds(300))
            #expect(bench.claude.messageIds().count == 2)

            relay.deliverWaitingMessages(to: bench.chatId)
            let second = try await bench.claude.message(3)
            #expect(first != second)
            try bench.claude.emit(Frame.initFrame, Frame.text("checked"), Frame.result([second]))
            try await waitUntil { !bench.chat.hasRunUnderWay && relay.waitingCount(for: bench.chatId) == 0 }
            #expect(bench.userTexts.count == 2)
            #expect(bench.replies == ["STARTED", "checked"])
            #expect(!relay.isAwaitingReplyForTesting(id))
            #expect(await bench.stored()?.turns.count == 4)
        }
    }

    @Test("a relayed message survives a CLI that dies before taking it")
    func relayedMessageAndADyingProcess() async throws {
        try await withBench { bench in
            let relay = ChatRelayService.shared
            let id = try self.relay("please check", to: bench)
            _ = try await bench.claude.message(2)
            try bench.claude.emit(Frame.exit)
            try await waitUntil { !bench.chat.hasRunUnderWay && bench.chat.returnedHostTurn != nil }
            #expect(bench.userTexts == ["go"])
            #expect(relay.waitingCount(for: bench.chatId) == 1)
            #expect(relay.isAwaitingReplyForTesting(id))
            // The relay hears of the lost try a moment after the chat. Asked
            // before that, it offers nothing, and then the chat rests.
            try await waitUntil {
                ChatRelayStore.flushSync()
                return ChatRelayStore.load().queued.first { $0.message.id == id }?.failedAttempts == 1
            }

            relay.deliverWaitingMessages(to: bench.chatId)
            let again = try await bench.claude.message(process: 2)
            try bench.claude.emit(Frame.initFrame, Frame.text("checked"), Frame.result([again]), process: 2)
            try await waitUntil { !bench.chat.hasRunUnderWay && relay.waitingCount(for: bench.chatId) == 0 }
            #expect(bench.replies == ["STARTED", "checked"])
        }
    }

    @Test("a relayed message goes back to its sender once its deliveries keep failing")
    func relayedMessageIsReturned() async throws {
        try await withBench { bench in
            let relay = ChatRelayService.shared
            let id = try self.relay("please check", to: bench)
            for attempt in 1 ... ChatRelayEngine.maxFailedAttempts {
                #expect(relay.waitingCount(for: bench.chatId) == 1)
                if attempt == 1 {
                    _ = try await bench.claude.message(2)
                } else {
                    relay.deliverWaitingMessages(to: bench.chatId)
                    _ = try await bench.claude.message(process: attempt)
                }
                try bench.claude.emit(Frame.exit, process: attempt)
                try await waitUntil { !bench.chat.hasRunUnderWay && bench.userTexts == ["go"] }
                try await Task.sleep(for: .milliseconds(200))
            }
            #expect(relay.waitingCount(for: bench.chatId) == 0)
            #expect(!relay.isAwaitingReplyForTesting(id))
        }
    }

    @Test("an unchecked reply waits while the harness still works in the background")
    func limitedReplyWaits() async throws {
        try await withBench { bench in
            AgentTrustStore.shared._reloadForTesting()
            // Nobody the relay knows, so below the chat's agent.
            let stranger = UUID()
            let agent = try #require(bench.chat.agentId)
            #expect(AgentTrustStore.shared.setLevel(.full, for: agent))
            AgentManager.shared.updateClaudeCodeConfig(
                ClaudeCodeAgentConfig(allowWrites: true, allowShell: true),
                for: agent
            )
            let relay = ChatRelayService.shared
            let asked = try relay.send(
                fromChatId: bench.chatId,
                fromTitle: "Me",
                toChatId: stranger,
                body: "which?",
                inReplyTo: nil
            )
            let monitor = SessionActivityMonitor.shared
            monitor.reportBackgroundJob(bench.chatId, jobId: HarnessActivityRelay.jobId, running: true)
            let reply = try relay.send(
                fromChatId: stranger,
                fromTitle: "S",
                toChatId: bench.chatId,
                body: "blue",
                inReplyTo: asked.message.id
            )
            #expect(reply.delivery == .queued(position: 1, reason: .busy))
            #expect(AgentTrustStore.shared.turnTrust(ofChat: bench.chatId) == nil)

            monitor.reportBackgroundJob(bench.chatId, jobId: HarnessActivityRelay.jobId, running: false)
            relay.retry()
            #expect(AgentTrustStore.shared.turnTrust(ofChat: bench.chatId)?.isLimited == true)
            // The limit changes the options, so the old process is replaced.
            _ = try await bench.claude.message(1, process: 2)
            #expect(!bench.claude.arguments(process: 2).contains("Edit("))
        }
    }

    @Test("stopping a closed chat's run before the CLI took the message keeps it in line")
    func stoppedMessageInAClosedChat() async throws {
        try await withBench { bench in
            LiveChatSessionRegistry.shared.unregister(id: bench.chatId)
            let relay = ChatRelayService.shared
            _ = try self.relay("please check", to: bench)
            let id = try await bench.claude.message(2)
            BackgroundTaskManager.shared.cancelTask(bench.chatId)
            try await waitUntil {
                bench.claude.received().contains { $0["type"] as? String == "control_request" }
            }
            try bench.claude.emit(
                #"{"type":"control_response","response":{"subtype":"success","request_id":"i","response":{"still_queued":[],"cancelled":[""#
                    + id + #""]}}}"#
            )
            // The relay has heard that the message was not taken.
            try await waitUntil { HostTurnDelivery.isResting(bench.chatId) }
            #expect(relay.waitingCount(for: bench.chatId) == 1)
            relay.deliverWaitingMessages(to: bench.chatId)
            let again = try await bench.claude.message(3)
            try bench.claude.emit(Frame.initFrame, Frame.text("checked"), Frame.result([again]))
            try await waitUntil { relay.waitingCount(for: bench.chatId) == 0 }
        }
    }

    @Test("a closed chat's ignored message stays in line too")
    func ignoredMessageInAClosedChat() async throws {
        try await withBench { bench in
            LiveChatSessionRegistry.shared.unregister(id: bench.chatId)
            let relay = ChatRelayService.shared
            _ = try self.relay("please check", to: bench)
            _ = try await bench.claude.message(2)
            try bench.claude.emit(Frame.initFrame, Frame.result(origin: Frame.taskOrigin, turns: 0))
            try await waitUntil {
                BackgroundTaskManager.shared.backgroundTasks[bench.chatId]?.status.isActive != true
            }
            #expect(relay.waitingCount(for: bench.chatId) == 1)
            #expect(await bench.stored()?.turns.count == 2)

            relay.deliverWaitingMessages(to: bench.chatId)
            let id = try await bench.claude.message(3)
            try bench.claude.emit(Frame.initFrame, Frame.text("checked"), Frame.result([id]))
            try await waitUntil { relay.waitingCount(for: bench.chatId) == 0 }
            let stored = await bench.stored()
            #expect(stored?.turns.map(\.role) == [.user, .assistant, .user, .assistant])
        }
    }

    @Test("a message behind an own turn waits in line until the CLI names it")
    func relayedMessageBehindAnOwnTurn() async throws {
        try await withBench { bench in
            let relay = ChatRelayService.shared
            // Begun with nothing to show yet, so the chat looks free.
            try bench.claude.emit(Frame.taskEnded, Frame.initFrame)
            try await Task.sleep(for: .milliseconds(200))
            let message = try self.relay("please check", to: bench)
            let id = try await bench.claude.message(2)
            try bench.claude.emit(Frame.text("task. "), Frame.result(origin: Frame.taskOrigin), Frame.initFrame)
            try await waitUntil { bench.replies.last == "task. " }
            try await Task.sleep(for: .milliseconds(700))
            #expect(bench.chat.hasRunUnderWay)
            #expect(relay.waitingCount(for: bench.chatId) == 1)
            #expect(relay.isAwaitingReplyForTesting(message))
            try bench.claude.emit(Frame.text("checked"), Frame.result([id]))
            try await waitUntil { !bench.chat.hasRunUnderWay && relay.waitingCount(for: bench.chatId) == 0 }
            #expect(bench.replies.last == "task. checked")
            #expect(bench.userTexts.count == 2)
            #expect(bench.claude.messageIds().count == 2)
        }
    }

    @Test("two messages during a long turn arrive after it, in order, once")
    func twoRelayedMessagesDuringALongTurn() async throws {
        try await withBench { bench in
            let relay = ChatRelayService.shared
            bench.chat.send("long work")
            let long = try await bench.claude.message(2)
            try bench.claude.emit(Frame.initFrame, Frame.text("working"))
            try await waitUntil { bench.replies.last == "working" }
            let first = try self.relay("first message", to: bench)
            let second = try self.relay("second message", to: bench)
            #expect(relay.waitingCount(for: bench.chatId) == 2)
            // Another task's end in the middle changes nothing.
            try bench.claude.emit(Frame.result(origin: Frame.taskOrigin, turns: 0), Frame.initFrame)
            try await Task.sleep(for: .milliseconds(700))
            #expect(relay.waitingCount(for: bench.chatId) == 2)
            try bench.claude.emit(Frame.result([long]))

            var sent = 2
            while relay.waitingCount(for: bench.chatId) > 0 {
                sent += 1
                let id = try await bench.claude.message(sent)
                try bench.claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([id]))
                try await waitUntil { !bench.chat.hasRunUnderWay }
                try await Task.sleep(for: .milliseconds(300))
            }
            let received = bench.userTexts.dropFirst(2).joined(separator: "\n")
            #expect(received.components(separatedBy: "first message").count == 2)
            #expect(received.components(separatedBy: "second message").count == 2)
            let a = try #require(received.range(of: "first message"))
            let b = try #require(received.range(of: "second message"))
            #expect(a.lowerBound < b.lowerBound)
            #expect(!relay.isAwaitingReplyForTesting(first))
            #expect(!relay.isAwaitingReplyForTesting(second))
        }
    }

    @Test("Stop keeps a relayed message the CLI had begun with, and returns one it had not", arguments: [true, false])
    func stoppedRelayedMessage(begun: Bool) async throws {
        try await withBench { bench in
            let relay = ChatRelayService.shared
            let message = try self.relay("please check", to: bench)
            let id = try await bench.claude.message(2)
            if begun { try bench.claude.emit(Frame.initFrame) }
            try await Task.sleep(for: .milliseconds(300))
            bench.chat.stop()
            try await waitUntil {
                bench.claude.received().contains { $0["type"] as? String == "control_request" }
            }
            // Not known yet: nothing is acknowledged or sent again.
            #expect(relay.waitingCount(for: bench.chatId) == 1)
            #expect(relay.isAwaitingReplyForTesting(message))
            try bench.claude.emit(
                begun
                    ? Frame.result([id], error: "aborted")
                    : #"{"type":"control_response","response":{"subtype":"success","request_id":"i","response":{"still_queued":[],"cancelled":[""#
                        + id + #""]}}}"#
            )
            if begun {
                try await waitUntil { relay.waitingCount(for: bench.chatId) == 0 }
                #expect(bench.userTexts.count == 2)
                #expect(!relay.isAwaitingReplyForTesting(message))
            } else {
                try await waitUntil { bench.chat.returnedHostTurn != nil }
                #expect(bench.userTexts == ["go"])
                #expect(relay.waitingCount(for: bench.chatId) == 1)
                #expect(relay.isAwaitingReplyForTesting(message))
            }
            #expect(bench.claude.messageIds().count == 2)
        }
    }

    @Test("a typed message the CLI never took is sent again by itself", arguments: [true, false])
    func typedMessageIsResent(processDies: Bool) async throws {
        try await withBench { bench in
            bench.chat.send("typed")
            let lost = try await bench.claude.message(2)
            if processDies {
                try bench.claude.emit(Frame.exit)
            } else {
                try bench.claude.emit(Frame.initFrame, Frame.result(origin: Frame.taskOrigin, turns: 0))
            }
            let process = processDies ? 2 : 1
            let again = try await bench.claude.message(processDies ? 1 : 3, process: process)
            #expect(again != lost)
            try bench.claude.emit(Frame.initFrame, Frame.text("got it"), Frame.result([again]), process: process)
            try await waitUntil { !bench.chat.hasRunUnderWay }
            #expect(bench.userTexts == ["go", "typed"])
            #expect(bench.replies == ["STARTED", "got it"])
            #expect(bench.chat.lastStreamError == nil)
        }
    }

    @Test("a typed message that can't be delivered stays and shows the failure")
    func typedMessageNeverTaken() async throws {
        let delays = ChatSession.resendDelays
        ChatSession.resendDelays = [.milliseconds(10)]
        defer { ChatSession.resendDelays = delays }
        try await withBench { bench in
            bench.chat.send("typed")
            for attempt in 2 ... 3 {
                _ = try await bench.claude.message(attempt)
                try bench.claude.emit(Frame.initFrame, Frame.result(origin: Frame.taskOrigin, turns: 0))
            }
            try await waitUntil { !bench.chat.hasRunUnderWay }
            #expect(bench.userTexts == ["go", "typed"])
            #expect(bench.chat.lastStreamError?.contains("finished without answering this message") == true)
            #expect(await bench.stored()?.turns.contains { $0.role == .user && $0.content == "typed" } == true)
        }
    }

    @Test("a message the CLI took is never sent twice, even if it then dies")
    func takenMessageIsNotResent() async throws {
        try await withBench { bench in
            bench.chat.send("typed")
            let id = try await bench.claude.message(2)
            let taken =
                #"{"type":"assistant","message":{"id":"m1","role":"assistant","content":[]},"user_message_uuid":"\#(id)"}"#
            try bench.claude.emit(Frame.initFrame, taken)
            try await Task.sleep(for: .milliseconds(200))
            try bench.claude.emit(Frame.exit)
            try await waitUntil { !bench.chat.hasRunUnderWay }
            #expect(bench.chat.lastStreamError != nil)
            #expect(bench.claude.messageIds(process: 2).isEmpty)
        }
    }

    @Test("another copy of the chat sends while a reply runs: the message waits")
    func secondCopyWaits() async throws {
        try await withBench { bench in
            bench.chat.send("one")
            let one = try await bench.claude.message(2)
            let copy = ChatSession()
            copy.agentId = bench.chat.agentId
            copy.sessionId = bench.chatId
            copy.send("two")
            try await Task.sleep(for: .milliseconds(400))
            #expect(bench.claude.messageIds().count == 2)
            #expect(copy.lastStreamError == nil)
            try bench.claude.emit(Frame.initFrame, Frame.text("1"), Frame.result([one]))
            let two = try await bench.claude.message(3)
            try bench.claude.emit(Frame.initFrame, Frame.text("2"), Frame.result([two]))
            try await waitUntil { !copy.hasRunUnderWay && !bench.chat.hasRunUnderWay }
            #expect(bench.replies.last == "1")
            #expect(copy.turns.last?.content == "2")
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
