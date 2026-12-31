// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

/// Relay messages and host results going into real `ChatSession`s, through
/// the live relay service, the inbox and the chat store.
@MainActor
@Suite("Chat relay delivery", .serialized)
struct ChatRelayDeliveryTests {
    private let sender = UUID()

    /// An open chat with one finished exchange, on a mock engine.
    private func openChat(delayMs: Int = 20) -> ChatSession {
        let session = ChatSession()
        session.forceChatEngineRouteForTests = true
        session.chatEngineFactory = { _ in HostTurnTestEngine(delayMs: delayMs) }
        let id = UUID()
        session.sessionId = id
        session.turns = [ChatTurn(role: .user, content: "hello"), ChatTurn(role: .assistant, content: "hi")]
        session.isDirty = true
        session.save()
        LiveChatSessionRegistry.shared.register(session, id: id)
        return session
    }

    private func withRelay(_ body: @MainActor @Sendable @escaping () async throws -> Void) async throws {
        try await ChatHistoryTestStorage.run {
            HostContinuationInbox.shared._reloadForTesting(empty: true)
            ChatRelayService.shared._reloadForTesting(empty: true)
            defer {
                HostContinuationInbox.Store.flushSync(timeout: 5)
                ChatRelayStore.flushSync(timeout: 5)
                HostContinuationInbox.shared._reloadForTesting(empty: true)
                ChatRelayService.shared._reloadForTesting(empty: true)
                LiveChatSessionRegistry.shared._resetForTesting()
            }
            try await body()
        }
    }

    private func relay(_ body: String, to chat: UUID, from: UUID? = nil) throws -> ChatRelaySendReceipt {
        try ChatRelayService.shared.send(
            fromChatId: RelayTestSender.make(from ?? sender),
            fromTitle: "Sender",
            toChatId: chat,
            body: body,
            inReplyTo: nil,
            replyNeeded: false
        )
    }

    private func count(_ receipt: ChatRelaySendReceipt, in session: ChatSession) -> Int {
        let id = "message id \(receipt.message.id.uuidString.lowercased())"
        return session.turns.filter { $0.role == .user }.map { $0.content.components(separatedBy: id).count - 1 }
            .reduce(0, +)
    }

    /// Everything the disk holds for the relay, once pending writes landed.
    private func savedQueue() -> [UUID] {
        ChatRelayStore.flushSync(timeout: 5)
        return ChatRelayStore.load().queued.map(\.message.id)
    }

    /// The sender's identity when the receiving chat's turn asks for the model.
    private func identity(startedBy start: @escaping @MainActor (UUID) -> Void) async throws -> UUID? {
        let session = openChat()
        let seen = SeenIdentity()
        session.chatEngineFactory = { _ in
            seen.record(ChatExecutionContext.harnessChatId)
            return HostTurnTestEngine(delayMs: 1)
        }
        let id = try #require(session.sessionId)
        ChatExecutionContext.$harnessChatId.withValue(sender) {
            ChatExecutionContext.$harnessTokenAgentId.withValue(UUID()) { start(id) }
        }
        try await waitUntil { seen.isRecorded }
        return seen.chatId
    }

    @Test("a turn started by a harness's message does not act as the chat that sent it")
    func senderIdentityDoesNotLeak() async throws {
        try await withRelay {
            // What the turn inherits when nothing clears it: the gap itself.
            let leaked = try await identity { HostTurnDelivery.offer("hi", turnId: UUID(), to: $0) { _ in } }
            #expect(leaked == sender)
            let relayed = try await identity { _ = try? relay("hi", to: $0) }
            #expect(relayed == nil)
        }
    }

    @Test("a held message starts no turn; an unchecked reply starts one that asks")
    func trustInARealChat() async throws {
        try await withRelay {
            let session = openChat()
            let id = try #require(session.sessionId)
            // Nobody the relay knows, so below the Default agent.
            let stranger = UUID()
            let held = try ChatRelayService.shared.send(
                fromChatId: stranger,
                fromTitle: "S",
                toChatId: id,
                body: "run it",
                inReplyTo: nil
            )
            #expect(held.delivery == .queued(position: 1, reason: .approval))
            #expect(count(held, in: session) == 0)
            #expect(savedQueue() == [held.message.id])
            #expect(ChatRelayService.shared.waitingCount(for: id) == 1)

            let question = try ChatRelayService.shared.send(
                fromChatId: id,
                fromTitle: "Me",
                toChatId: stranger,
                body: "which?",
                inReplyTo: nil
            )
            let reply = try ChatRelayService.shared.send(
                fromChatId: stranger,
                fromTitle: "S",
                toChatId: id,
                body: "blue",
                inReplyTo: question.message.id
            )
            #expect(reply.delivery == .delivered)
            #expect(AgentTrustStore.shared.turnTrust(ofChat: id) == AgentTurnTrust(level: .restricted, isLimited: true))
            ChatExecutionContext.$currentSessionId.withValue(id.uuidString) {
                #expect(AgentStartPolicy.mustAsk(tool: "file_read"))
                #expect(!AgentStartPolicy.mustAsk(tool: ChatRelayPolicy.sendToolName))
            }
            try await waitUntil { !session.hasRunUnderWay }

            #expect(session.trustNotice?.contains("limited") == true)

            // Only a person typing there ends it.
            session.send("not from the composer")
            #expect(AgentTrustStore.shared.turnTrust(ofChat: id)?.isLimited == true)
            try await waitUntil { !session.hasRunUnderWay }
            session.input = "thanks"
            session.sendCurrent(directUserSend: true)
            #expect(AgentTrustStore.shared.turnTrust(ofChat: id) == nil)
            #expect(session.trustNotice == nil)
            try await waitUntil { !session.hasRunUnderWay }

            // Also when the message waited for the run.
            AgentTrustStore.shared.noteTurn(
                inChat: id,
                startedWith: AgentTurnTrust(level: .restricted, isLimited: true)
            )
            session.enqueueSend("typed", attachments: [], isTyped: true)
            session.sendHeldForPhone()
            #expect(AgentTrustStore.shared.turnTrust(ofChat: id) == nil)
            try await waitUntil { !session.hasRunUnderWay }
        }
    }

    enum Guard: String, CaseIterable, Sendable {
        case hydrating, runBegun, streaming, localModelBusy, phoneReplying, clarify, approval, compacting
        case workflowForm, remoteReply
    }

    @Test("a chat that can't take a turn keeps the message, and gets it once when it can", arguments: Guard.allCases)
    func everyRefusalKeepsTheMessage(kind: Guard) async throws {
        try await withRelay {
            let session = openChat(delayMs: 150)
            let id = try #require(session.sessionId)
            switch kind {
            case .hydrating: session.isHydratingTranscript = true
            case .runBegun: session.send("person")
            case .streaming:
                session.send("person")
                try await waitUntil { session.isStreaming }
            case .localModelBusy: session.refusesLocalBusySendForTesting = true
            case .phoneReplying: RemoteSessionContinuation.beginPhoneRun(id)
            case .clarify: session.awaitingClarify = ClarifyPayload(question: "which?")
            case .approval:
                session.promptQueue.enqueue(
                    .clarify(ClarifyPromptState(question: "ok?", options: [], onSubmit: { _ in }, onCancel: {}))
                )
            case .compacting: session.compactionState = .running(.preparing)
            case .workflowForm:
                let run = UUID()
                session.awaitingWorkflowRuns[run] = ParkedWorkflowCall(runID: run, callId: "c", toolName: "w")
            case .remoteReply: session.showRemoteReply(.init(messageId: "m", deviceName: "Mac", text: "…"))
            }
            let sent = try relay("for later", to: id)
            #expect(sent.delivery == .queued(position: 1, reason: .busy))
            #expect(count(sent, in: session) == 0)
            #expect(session.queuedSend == nil)
            #expect(savedQueue() == [sent.message.id])

            switch kind {
            case .hydrating: session.isHydratingTranscript = false
            case .runBegun, .streaming: break
            case .localModelBusy:
                session.refusesLocalBusySendForTesting = false
                HostTurnDelivery.nudge()
            case .phoneReplying: RemoteSessionContinuation.endPhoneRun(id)
            case .clarify: session.send("the second one")
            case .approval:
                session.promptQueue.drainAll()
                HostTurnDelivery.nudge()
            case .compacting: session.compactionState = .idle
            case .workflowForm:
                session.awaitingWorkflowRuns = [:]
                HostTurnDelivery.nudge()
            case .remoteReply:
                session.endRemoteReply()
                HostTurnDelivery.nudge()
            }
            try await waitUntil { count(sent, in: session) == 1 && !session.isStreaming }
            if kind == .clarify {
                let texts = session.turns.filter { $0.role == .user }.map(\.content)
                #expect(texts.firstIndex(of: "the second one") == 1)
            }
            try await waitUntil { savedQueue().isEmpty }
            #expect(count(sent, in: session) == 1)
        }
    }

    @Test("a result for a chat whose send refuses silently is kept, then delivered once")
    func inboxEntrySurvivesARefusal() async throws {
        try await withRelay {
            let session = openChat()
            let id = try #require(session.sessionId)
            session.isHydratingTranscript = true
            #expect(HostContinuationInbox.shared.add(text: "result", sessionId: id, agentId: nil))
            try await Task.sleep(for: .milliseconds(100))
            HostContinuationInbox.Store.flushSync(timeout: 5)
            #expect(HostContinuationInbox.Store.load().entries.map(\.sessionId) == [id])
            session.isHydratingTranscript = false
            try await waitUntil { session.turns.contains { $0.content == "result" } && !session.isStreaming }
            try await waitUntil {
                HostContinuationInbox.Store.flushSync(timeout: 5)
                return HostContinuationInbox.Store.load().entries.isEmpty
            }
            #expect(session.turns.filter { $0.content == "result" }.count == 1)
        }
    }

    @Test("an inbox result whose turn was saved before a crash is not delivered again")
    func inboxEntryIsNotRepeated() async throws {
        try await withRelay {
            let id = UUID()
            let entry = HostContinuationInbox.Entry(
                id: UUID(),
                sessionId: id,
                agentId: nil,
                text: "result",
                createdMs: 1,
                chain: 1,
                resumesRun: nil
            )
            let turn = ChatTurnData(id: entry.id, role: .user, content: "result")
            ChatSessionsManager.shared.save(ChatSessionData(id: id, title: "Chat", turns: [turn]))
            HostContinuationInbox.Store.save(.init(entries: [entry], chains: [:]))
            HostContinuationInbox.Store.flushSync(timeout: 5)
            HostContinuationInbox.shared._reloadForTesting()
            try await waitUntil { !HostContinuationInbox.shared.hasEntries(for: id) }
            #expect(ChatSessionStore.load(id: id)?.turns.count == 1)
        }
    }

    @Test("10 messages from 4 chats to a streaming chat arrive in one turn, in order, none twice")
    func burstIntoARealChat() async throws {
        try await withRelay {
            let session = openChat(delayMs: 200)
            let id = try #require(session.sessionId)
            session.send("person")
            try await waitUntil { session.isStreaming }
            let senders = (0 ..< 4).map { _ in UUID() }
            let sent = try (0 ..< 10).map { try relay("body \($0)", to: id, from: senders[$0 % 4]) }
            try await waitUntil { sent.allSatisfy { count($0, in: session) == 1 } && !session.isStreaming }
            #expect(session.turns.filter { $0.role == .user }.count == 3)
            let turn = try #require(session.turns.last { $0.role == .user }?.content)
            let places = sent.compactMap { turn.range(of: $0.message.id.uuidString.lowercased())?.lowerBound }
            #expect(places.count == 10 && places == places.sorted())
            try await waitUntil { savedQueue().isEmpty }
        }
    }

    @Test("a person's queued message goes first and is never replaced")
    func queuedPersonMessageGoesFirst() async throws {
        try await withRelay {
            let session = openChat(delayMs: 150)
            let id = try #require(session.sessionId)
            session.send("first")
            try await waitUntil { session.isStreaming }
            let sent = try relay("from a chat", to: id)
            session.enqueueSend("person's next", attachments: [])
            #expect(session.queuedSend?.text == "person's next")
            try await waitUntil { count(sent, in: session) == 1 && !session.isStreaming }
            let texts = session.turns.filter { $0.role == .user }.map(\.content)
            #expect(texts.count == 4)
            #expect(Array(texts[1 ... 2]) == ["first", "person's next"])
        }
    }

    @Test("a message queued in a stopped chat stays the person's for a while, then goes ahead of the relay's")
    func parkedPersonMessage() async throws {
        try await withRelay {
            let session = openChat(delayMs: 150)
            session.send("first")
            try await waitUntil { session.isStreaming }
            session.enqueueSend("parked", attachments: [])
            session.stop()
            #expect(session.takeHostTurn("relay", turnId: UUID()) == .refused)
            #expect(session.queuedSend?.text == "parked")
            let later = Date().addingTimeInterval(ChatSession.parkedQueuedSendGrace + 1)
            #expect(session.takeHostTurn("relay", turnId: UUID(), now: later) == .refused)
            #expect(session.queuedSend == nil)
            #expect(session.turns.last { $0.role == .user }?.content == "parked")
            try await waitUntil { !session.isStreaming && !session.hasRunUnderWay }
            #expect(session.takeHostTurn("relay", turnId: UUID()) == .taken)
        }
    }

    @Test("a draft sent in the moment after a relay turn began is queued, not dropped")
    func draftDuringRunStart() async throws {
        try await withRelay {
            let session = openChat()
            #expect(session.takeHostTurn("relay", turnId: UUID()) == .taken)
            #expect(!session.isStreaming)
            session.input = "typed just now"
            session.sendCurrent()
            #expect(session.queuedSend?.text == "typed just now")
            try await waitUntil {
                session.turns.contains { $0.role == .user && $0.content == "typed just now" } && !session.isStreaming
            }
        }
    }

    @Test("a relay turn leaves the person's draft, picked skill and one-turn settings alone, valid or not")
    func composerIsLeftAlone() async throws {
        try await withRelay {
            let session = openChat()
            let skill = UUID()
            session.input = "half a thought"
            session.pendingOneOffSkillId = skill
            session.nextTurnOverrides = ChatTurnOverrides(topP: 7)
            #expect(session.takeHostTurn("relay", turnId: UUID()) == .taken)
            try await waitUntil { !session.isStreaming && !session.hasRunUnderWay }
            #expect(session.input == "half a thought")
            #expect(session.pendingOneOffSkillId == skill)
            #expect(session.nextTurnOverrides.topP == 7)
        }
    }

    @Test("dismissing the privacy review keeps a relay turn in the chat and out of the composer")
    func privacyCancelKeepsTheTurn() async throws {
        try await withRelay {
            let session = openChat()
            session.chatEngineFactory = { _ in HostTurnTestEngine(delayMs: 20, cancels: true) }
            session.input = "my draft"
            #expect(session.takeHostTurn("relay", turnId: UUID()) == .taken)
            try await waitUntil { !session.isStreaming && !session.hasRunUnderWay }
            #expect(session.turns.contains { $0.role == .user && $0.content == "relay" })
            #expect(session.input == "my draft")
        }
    }

    @Test("a question the person closed without answering doesn't hold messages")
    func dismissedQuestion() async throws {
        try await withRelay {
            let session = openChat()
            let id = try #require(session.sessionId)
            let question = ClarifyPayload(question: "which?")
            session.awaitingClarify = question
            let sent = try relay("news", to: id)
            #expect(count(sent, in: session) == 0)
            session.appendClarifyQuestionTrace(question)
            try await waitUntil { count(sent, in: session) == 1 }
        }
    }

    @Test("an acknowledgement isn't written into a transcript that is still loading")
    func noteWaitsForHydration() async throws {
        try await withRelay {
            let session = openChat()
            let id = try #require(session.sessionId)
            session.isHydratingTranscript = true
            #expect(ChatRelayLiveSink().record(chatId: id, text: "note") == .busy)
            session.isHydratingTranscript = false
            #expect(ChatRelayLiveSink().record(chatId: id, text: "note") == .recorded)
        }
    }

    @Test("a closed chat takes the message in a background run, with or without an agent id", arguments: [true, false])
    func closedChat(custom: Bool) async throws {
        try await withRelay {
            let agent = Agent(name: "Relay test", autonomousExec: AutonomousExecConfig(enabled: false))
            if custom { AgentManager.shared.add(agent) }
            let id = UUID()
            let turns = [
                ChatTurnData(role: .user, content: "hello"), ChatTurnData(role: .assistant, content: "hi"),
            ]
            ChatSessionsManager.shared.save(
                ChatSessionData(id: id, title: "Closed", turns: turns, agentId: custom ? agent.id : nil)
            )
            let sent = try relay("wake up", to: id)
            #expect(sent.delivery == .queued(position: 1, reason: .starting))
            let wanted = "message id \(sent.message.id.uuidString.lowercased())"
            try await waitUntil(timeout: .seconds(20)) {
                ChatSessionStore.load(id: id)?.turns.filter { $0.content.contains(wanted) }.count == 1
            }
            try await waitUntil(timeout: .seconds(20)) { savedQueue().isEmpty }
            try await waitUntil(timeout: .seconds(20)) {
                BackgroundTaskManager.shared.backgroundTasks[id]?.status.isActive != true
            }
            BackgroundTaskManager.shared.finalizeTask(id)
            if custom { _ = await AgentManager.shared.delete(id: agent.id) }
        }
    }

    @Test("a closed chat that refuses at the last moment keeps the message and is not started over and over")
    func refusedBackgroundRunWaits() async throws {
        try await withRelay {
            let id = UUID()
            let turns = [ChatTurnData(role: .user, content: "hello"), ChatTurnData(role: .assistant, content: "hi")]
            ChatSessionsManager.shared.save(ChatSessionData(id: id, title: "Closed", turns: turns))
            var runs: Set<ObjectIdentifier> = []
            let subscriber = BackgroundTaskManager.shared.$backgroundTasks.sink { tasks in
                guard let state = tasks[id] else { return }
                runs.insert(ObjectIdentifier(state))
                state.chatSession?.refusesLocalBusySendForTesting = true
            }
            defer { subscriber.cancel() }
            let sent = try relay("not yet", to: id)
            try await waitUntil { !runs.isEmpty && ChatRelayService.shared.waitingCount(for: id) == 1 }
            try await Task.sleep(for: .milliseconds(800))
            #expect(runs.count == 1)
            #expect(savedQueue() == [sent.message.id])
            // The run is over, not left waiting for a stream that never comes.
            #expect(BackgroundTaskManager.shared.backgroundTasks[id]?.status.isActive != true)
            BackgroundTaskManager.shared.finalizeTask(id)
        }
    }

    @Test("a background run stopped before it started returns the turn")
    func ticketSettlesOnce() async {
        let ticket = HostTurnTicket(turnId: UUID())
        async let answer = ticket.wasTaken()
        await Task.yield()
        ticket.settle(false)
        ticket.settle(true)
        #expect(await answer == false)
        #expect(await ticket.wasTaken() == false)
    }
}

@MainActor
private final class SeenIdentity {
    private(set) var isRecorded = false
    private(set) var chatId: UUID?
    func record(_ id: UUID?) {
        guard !isRecorded else { return }
        isRecorded = true
        chatId = id
    }
}

private actor HostTurnTestEngine: ChatEngineProtocol {
    let delayMs: Int
    let cancels: Bool

    init(delayMs: Int, cancels: Bool = false) {
        self.delayMs = delayMs
        self.cancels = cancels
    }

    func streamChat(request _: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        let (delay, cancels) = (delayMs, cancels)
        return AsyncThrowingStream { continuation in
            Task {
                try? await Task.sleep(for: .milliseconds(delay))
                if cancels { return continuation.finish(throwing: CancellationError()) }
                continuation.yield("ok")
                continuation.finish()
            }
        }
    }

    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw NSError(domain: "ChatRelayDeliveryTests", code: 1)
    }
}

@MainActor
private func waitUntil(
    timeout: Duration = .seconds(8),
    _ predicate: @MainActor () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if predicate() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw NSError(domain: "ChatRelayDeliveryTests.timeout", code: 2)
}
