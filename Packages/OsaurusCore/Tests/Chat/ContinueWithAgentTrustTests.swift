//
//  ContinueWithAgentTrustTests.swift
//  osaurusTests
//
//  A chat that continues a less trusted one stays limited for the message
//  that carries the text, through the composer's own send path.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
@Suite("Trust of a continued chat", .serialized)
struct ContinueWithAgentTrustTests {
    private typealias Frame = ScriptedClaude
    private static let limited = AgentTurnTrust(level: .restricted, isLimited: true)
    nonisolated private static let modes: [HistoryHandoffMode] = [.summary, .full]

    @MainActor
    private final class Bench {
        let claude: ScriptedClaude
        /// Full agents, on Claude Code with every option on and on Osaurus.
        let coder: Agent
        let native: Agent
        let restricted: Agent
        private(set) var chats: [ChatSession] = []
        private var ids: Set<UUID> = []
        private let previousPort = HarnessTurnDriver.apiPortOverride
        private let previousDelays = ChatSession.resendDelays

        init() throws {
            claude = try ScriptedClaude()
            HarnessRuntimeStore.shared.upsert(claude.runtime)
            let noSandbox = AutonomousExecConfig(enabled: false)
            var coder = Agent(name: "Coder", autonomousExec: noSandbox)
            coder.runtime = .harness(claude.runtime.id)
            coder.claudeCode = ClaudeCodeAgentConfig(allowWrites: true, allowShell: true)
            self.coder = coder
            native = Agent(name: "Native", autonomousExec: noSandbox)
            restricted = Agent(name: "Reader", autonomousExec: noSandbox)
            for agent in [coder, native, restricted] { AgentManager.shared.add(agent) }
            AgentTrustStore.shared._reloadForTesting()
            AgentTrustStore.shared.setLevel(.full, for: coder.id)
            AgentTrustStore.shared.setLevel(.full, for: native.id)
            AgentTrustStore.shared.setLevel(.restricted, for: restricted.id)
            HarnessTurnDriver.apiPortOverride = 1
            ChatSession.resendDelays = []
        }

        /// A saved chat of `agent` with one exchange.
        func original(_ agent: Agent, trust: AgentTurnTrust? = nil) -> ChatSession {
            let chat = make(agent)
            chat.sessionId = UUID()
            chat.turns = [
                ChatTurn(role: .user, content: "ORIGINAL-ASK"), ChatTurn(role: .assistant, content: "ORIGINAL-ANSWER"),
            ]
            chat.isDirty = true
            chat.save()
            if let trust, let id = chat.sessionId { AgentTrustStore.shared.noteTurn(inChat: id, startedWith: trust) }
            return chat
        }

        /// What the menu does, up to the window: a chat with no id yet.
        func continuing(
            _ source: ChatSession,
            with agent: Agent,
            mode: HistoryHandoffMode = .summary
        ) throws -> ChatSession {
            let taken = try ContinueWithAgent.source(
                for: #require(source.sessionId),
                live: source,
                stored: nil,
                isWorking: false,
                skipped: []
            ).get()
            let chat = make(agent)
            chat.beginContinuation(of: taken)
            chat.carriedHistory?.mode = mode
            #expect(chat.sessionId == nil)
            return chat
        }

        private func make(_ agent: Agent) -> ChatSession {
            let chat = ChatSession()
            chat.agentId = agent.id
            // Never a real model, whatever runtime the agent has.
            chat.forceChatEngineRouteForTests = true
            chat.chatEngineFactory = { _ in MockChatEngine(deltas: ["OK"]) }
            chats.append(chat)
            return chat
        }

        func type(_ text: String, in chat: ChatSession) {
            chat.input = text
            chat.sendCurrent(directUserSend: true)
            if let id = chat.sessionId { ids.insert(id) }
        }

        func idle(_ chat: ChatSession) async throws {
            try await waitUntil { !chat.hasRunUnderWay && !chat.isStreaming }
        }

        /// Types `text` and answers it, as message `n` of `process`.
        func exchange(_ text: String, in chat: ChatSession, message n: Int = 1, process: Int) async throws -> [String] {
            type(text, in: chat)
            let read = try await claude.texts(n, process: process)
            let id = try await claude.message(n, process: process)
            try claude.emit(Frame.initFrame, Frame.reply("FINE", to: id), Frame.result([id]), process: process)
            try await idle(chat)
            return read
        }

        /// The tools `process` was started with that write or run commands.
        func strongTools(process: Int) -> Set<String> {
            let allowed = claude.arguments(process: process).components(separatedBy: "--disallowedTools").first ?? ""
            let names = Set(allowed.components(separatedBy: CharacterSet.letters.inverted))
            return names.intersection(["Bash", "Monitor", "Edit", "Write", "NotebookEdit"])
        }

        func finish() async {
            for chat in chats {
                chat.stop()
                if let id = chat.sessionId { ids.insert(id) }
            }
            for id in ids { await HarnessSessionManager.shared.close(chatId: id) }
            HarnessTurnDriver.apiPortOverride = previousPort
            ChatSession.resendDelays = previousDelays
            for agent in [coder, native, restricted] { _ = await AgentManager.shared.delete(id: agent.id) }
            HarnessRuntimeStore.shared.remove(id: claude.runtime.id)
            claude.remove()
        }
    }

    private func withBench(_ body: @MainActor @Sendable @escaping (Bench) async throws -> Void) async throws {
        try await ChatHistoryTestStorage.run {
            HistoryHandoffStore.shared.reloadForTesting()
            let bench = try Bench()
            do { try await body(bench) } catch {
                await bench.finish()
                throw error
            }
            await bench.finish()
        }
    }

    private func trust(_ chat: ChatSession) -> AgentTurnTrust? {
        chat.sessionId.flatMap(AgentTrustStore.shared.turnTrust(ofChat:))
    }

    /// Whether a native tool call of the chat would have to ask.
    private func mustAsk(_ chat: ChatSession) -> Bool {
        ChatExecutionContext.$currentSessionId.withValue(chat.sessionId?.uuidString) {
            AgentStartPolicy.mustAsk(tool: "file_read")
        }
    }

    // MARK: - Claude Code

    @Test("the first message of a chat that continues a limited one is limited, the second lifts it", arguments: modes)
    func limitedSource(mode: HistoryHandoffMode) async throws {
        try await withBench { bench in
            let chat = try bench.continuing(
                bench.original(bench.native, trust: Self.limited),
                with: bench.coder,
                mode: mode
            )
            #expect(chat.trustNotice?.contains("does not lift this") == true, "said before the first message")
            let read = try await bench.exchange("B1", in: chat, process: 1)
            #expect(read.first?.contains("ORIGINAL-ANSWER") == true)
            #expect(bench.strongTools(process: 1).isEmpty)
            #expect(trust(chat) == Self.limited)
            #expect(chat.trustNotice?.contains("Send a message here to lift this") == true)

            _ = try await bench.exchange("B2", in: chat, process: 2)
            #expect(bench.strongTools(process: 2).isSuperset(of: ["Bash", "Write"]))
            #expect(trust(chat) == nil)
            #expect(chat.trustNotice == nil)
        }
    }

    @Test("a Restricted agent's chat limits a Full agent's, also when it was never lowered", arguments: modes)
    func restrictedSource(mode: HistoryHandoffMode) async throws {
        try await withBench { bench in
            let chat = try bench.continuing(bench.original(bench.restricted), with: bench.coder, mode: mode)
            _ = try await bench.exchange("B1", in: chat, process: 1)
            #expect(bench.strongTools(process: 1).isEmpty)
            #expect(trust(chat) == Self.limited)
        }
    }

    @Test("between Full agents nothing is limited", arguments: modes)
    func fullSource(mode: HistoryHandoffMode) async throws {
        try await withBench { bench in
            let chat = try bench.continuing(bench.original(bench.native), with: bench.coder, mode: mode)
            #expect(chat.trustNotice == nil)
            _ = try await bench.exchange("B1", in: chat, process: 1)
            #expect(bench.strongTools(process: 1).isSuperset(of: ["Bash", "Write"]))
            #expect(trust(chat) == nil)
            _ = try await bench.exchange("B2", in: chat, message: 2, process: 1)
        }
    }

    @Test("a chain stays limited while nobody types a second time in the middle", arguments: modes)
    func chain(mode: HistoryHandoffMode) async throws {
        try await withBench { bench in
            let b = try bench.continuing(
                bench.original(bench.native, trust: Self.limited),
                with: bench.native,
                mode: mode
            )
            bench.type("B1", in: b)
            try await bench.idle(b)
            #expect(trust(b) == Self.limited)
            let c = try bench.continuing(b, with: bench.coder, mode: mode)
            let read = try await bench.exchange("C1", in: c, process: 1)
            #expect(read.first?.contains("ORIGINAL-ANSWER") == true)
            #expect(bench.strongTools(process: 1).isEmpty)
            #expect(trust(c) == Self.limited)
        }
    }

    @Test("a first message that failed or was stopped leaves the limit for the next", arguments: [false, true])
    func firstSendLost(isStopped: Bool) async throws {
        try await withBench { bench in
            let chat = try bench.continuing(bench.original(bench.native, trust: Self.limited), with: bench.coder)
            bench.type("LOST", in: chat)
            _ = try await bench.claude.message()
            if isStopped { chat.stop() } else { try bench.claude.emit(Frame.exit) }
            try await bench.idle(chat)
            if isStopped, let id = chat.sessionId { await HarnessSessionManager.shared.close(chatId: id) }
            #expect(chat.trustNotice?.contains("does not lift this") == true)

            let read = try await bench.exchange("AGAIN", in: chat, process: 2)
            #expect(read.first?.contains("ORIGINAL-ANSWER") == true)
            #expect(bench.strongTools(process: 2).isEmpty)
            #expect(trust(chat) == Self.limited)
            _ = try await bench.exchange("NEXT", in: chat, process: 3)
            #expect(bench.strongTools(process: 3).contains("Bash"))
        }
    }

    @Test("a command that goes without the carried text does not use up the limit")
    func commandFirst() async throws {
        try await withBench { bench in
            let chat = try bench.continuing(bench.original(bench.native, trust: Self.limited), with: bench.coder)
            #expect(try await bench.exchange("/compact", in: chat, process: 1) == ["/compact"])
            let read = try await bench.exchange("B1", in: chat, message: 2, process: 1)
            #expect(read.first?.contains("ORIGINAL-ANSWER") == true)
            #expect(trust(chat) == Self.limited)
        }
    }

    @Test("with an unreadable levels file the first message is limited")
    func unreadableLevels() async throws {
        try await withBench { bench in
            let source = bench.original(bench.native)
            try Data("{".utf8).write(to: OsaurusPaths.config().appendingPathComponent("agent-trust.json"))
            AgentTrustStore.shared._reloadForTesting()
            #expect(AgentTrustStore.shared.isUnreadable)
            let chat = try bench.continuing(source, with: bench.coder)
            _ = try await bench.exchange("B1", in: chat, process: 1)
            #expect(bench.strongTools(process: 1).isEmpty)
            #expect(trust(chat) == Self.limited)
            // The owner setting a level again does not lift it.
            AgentTrustStore.shared.setLevel(.full, for: bench.coder.id)
            #expect(trust(chat) == Self.limited)
        }
    }

    // MARK: - Osaurus's own loop

    @Test("a native agent's tools ask on the first message, not on the second", arguments: modes)
    func nativeTarget(mode: HistoryHandoffMode) async throws {
        try await withBench { bench in
            let chat = try bench.continuing(bench.original(bench.restricted), with: bench.native, mode: mode)
            var asked: [Bool] = []
            chat.chatEngineFactory = { _ in
                asked.append(self.mustAsk(chat))
                return MockChatEngine(deltas: ["OK"])
            }
            bench.type("B1", in: chat)
            try await bench.idle(chat)
            #expect(chat.carriedBlock?.contains("ORIGINAL-ANSWER") == true)
            #expect(asked.last == true)
            #expect(trust(chat) == Self.limited)
            bench.type("B2", in: chat)
            try await bench.idle(chat)
            #expect(asked.last == false)
            #expect(trust(chat) == nil)
        }
    }

    @Test("a native first message called off, then sent again, is limited")
    func nativeCalledOff() async throws {
        try await withBench { bench in
            let chat = try bench.continuing(bench.original(bench.native, trust: Self.limited), with: bench.native)
            chat.chatEngineFactory = { _ in CancellingEngine() }
            bench.type("never mind", in: chat)
            try await waitUntil { !chat.isStreaming && chat.input == "never mind" }
            #expect(chat.sessionId == nil)
            #expect(chat.trustNotice?.contains("does not lift this") == true)
            chat.chatEngineFactory = { _ in MockChatEngine(deltas: ["OK"]) }
            bench.type("again", in: chat)
            #expect(trust(chat) == Self.limited)
            try await bench.idle(chat)
            #expect(trust(chat) == Self.limited)
        }
    }

    /// Types `text` and says whether the agent's tools had to ask.
    private func isLimited(_ text: String, in chat: ChatSession, _ bench: Bench) async throws -> Bool {
        var asked: [Bool] = []
        chat.chatEngineFactory = { _ in
            asked.append(self.mustAsk(chat))
            return MockChatEngine(deltas: ["OK"])
        }
        bench.type(text, in: chat)
        try await bench.idle(chat)
        return try #require(asked.first)
    }

    /// The chat as a relaunch opens it.
    private func reopened(_ chat: ChatSession) async throws -> ChatSession {
        let id = try #require(chat.sessionId)
        guard case .found(let data) = await HostTurnDelivery.stored(id) else {
            throw CocoaError(.fileNoSuchFile)
        }
        AgentTrustStore.shared._reloadForTesting()
        HistoryHandoffStore.shared.reloadForTesting()
        let opened = ChatSession()
        opened.forceChatEngineRouteForTests = true
        opened.load(from: data)
        try await waitUntil { !opened.isHydratingTranscript }
        #expect(opened.sessionId == id && opened.carriedHistory == nil && opened.lastStreamError == nil)
        #expect(opened.carriedBlock != nil)
        return opened
    }

    @Test("native messages that failed never use up the limit", arguments: [1, 2, 3])
    func nativeFailures(count: Int) async throws {
        try await withBench { bench in
            let chat = try bench.continuing(bench.original(bench.native, trust: Self.limited), with: bench.native)
            for n in 1 ... count {
                chat.chatEngineFactory = { _ in FailingEngine() }
                bench.type("fail \(n)", in: chat)
                try await bench.idle(chat)
                #expect(chat.lastStreamError != nil)
                #expect(trust(chat) == Self.limited, "after failure \(n)")
            }
            #expect(try await isLimited("works", in: chat, bench))
            #expect(trust(chat) == Self.limited)
            #expect(try await !isLimited("next", in: chat, bench))
            #expect(trust(chat) == nil)
        }
    }

    @Test("a failed native message still leaves the limit after a relaunch, and an answer counts after one")
    func nativeFailureThenRelaunch() async throws {
        try await withBench { bench in
            let first = try bench.continuing(bench.original(bench.native, trust: Self.limited), with: bench.native)
            first.chatEngineFactory = { _ in FailingEngine() }
            bench.type("fail", in: first)
            try await bench.idle(first)

            let second = try await reopened(first)
            #expect(second.trustNotice?.contains("does not lift this") == true)
            #expect(try await isLimited("works", in: second, bench))

            let third = try await reopened(second)
            #expect(try await !isLimited("next", in: third, bench))
        }
    }

    @Test("a stopped native answer does not count as read, though part of it is there")
    func nativeStopped() async throws {
        try await withBench { bench in
            let chat = try bench.continuing(bench.original(bench.native, trust: Self.limited), with: bench.native)
            chat.chatEngineFactory = { _ in EndlessEngine() }
            bench.type("B1", in: chat)
            try await waitUntil { chat.turns.last?.content.contains("PART") == true }
            chat.stop()
            try await bench.idle(chat)
            #expect(chat.turns.last?.content.contains("PART") == true)
            #expect(try await isLimited("B2", in: chat, bench))
            #expect(try await !isLimited("B3", in: chat, bench))
        }
    }

    @Test("a blank native reply does not count as read, though the chat shows a notice for it")
    func nativeBlankReply() async throws {
        try await withBench { bench in
            let chat = try bench.continuing(bench.original(bench.native, trust: Self.limited), with: bench.native)
            chat.chatEngineFactory = { _ in MockChatEngine(deltas: ["  \n"]) }
            bench.type("B1", in: chat)
            try await bench.idle(chat)
            #expect(chat.turns.last?.runOutcome?.kind == .emptyResponse)
            #expect(chat.lastStreamError == nil)
            #expect(try await isLimited("B2", in: chat, bench))
            #expect(try await !isLimited("B3", in: chat, bench))
        }
    }

    @Test("when the record of what was read is damaged, the limit stays for one more message")
    func nativeRecordDamaged() async throws {
        try await withBench { bench in
            let chat = try bench.continuing(bench.original(bench.native, trust: Self.limited), with: bench.native)
            #expect(try await isLimited("B1", in: chat, bench))
            let id = try #require(chat.sessionId)
            let file = OsaurusPaths.config().appendingPathComponent(
                "harness-history/\(id.uuidString.lowercased()).json"
            )
            #expect(FileManager.default.fileExists(atPath: file.path))
            try Data("{".utf8).write(to: file)
            HistoryHandoffStore.shared.reloadForTesting()
            #expect(try await isLimited("B2", in: chat, bench))
            #expect(try await !isLimited("B3", in: chat, bench))
        }
    }

    // MARK: - Agents that can't be limited

    @Test("an agent that can't be limited is offered and sent only text that needs no limit")
    func unlimitableAgent() async throws {
        try await withBench { bench in
            let pi = HarnessRuntime(name: "Fake Pi", kind: .piRPC, executable: "/usr/bin/false")
            HarnessRuntimeStore.shared.upsert(pi)
            defer { HarnessRuntimeStore.shared.remove(id: pi.id) }
            AgentManager.shared.updateRuntime(.harness(pi.id), for: bench.coder.id)
            @MainActor func offered(_ chat: ChatSession) throws -> [UUID] {
                ContinueWithAgent.agents(forChat: try #require(chat.sessionId), excluding: chat.agentId).map(\.id)
            }
            let clean = bench.original(bench.native)
            #expect(try offered(clean).contains(bench.coder.id))
            let low = bench.original(bench.restricted)
            #expect(try !offered(low).contains(bench.coder.id))
            #expect(try offered(low).contains(bench.native.id))

            // The runtime changed after the chat was opened.
            let chat = try bench.continuing(low, with: bench.coder)
            bench.type("B1", in: chat)
            #expect(chat.turns.isEmpty && chat.sessionId == nil && !chat.hasRunUnderWay)
            #expect(chat.input == "B1")
            #expect(chat.composerNotice == ContinueWithAgent.Failure.unlimitable.message)
        }
    }
}

private struct FailingEngine: ChatEngineProtocol {
    struct Down: LocalizedError { var errorDescription: String? { "the model is down" } }

    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> { throw Down() }

    func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse { throw Down() }
}

/// Starts an answer and never ends it.
private struct EndlessEngine: ChatEngineProtocol {
    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield("PART of an answer")
            let task = Task {
                try? await Task.sleep(for: .seconds(600))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw CancellationError()
    }
}

private struct CancellingEngine: ChatEngineProtocol {
    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish(throwing: CancellationError()) }
    }

    func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw CancellationError()
    }
}
