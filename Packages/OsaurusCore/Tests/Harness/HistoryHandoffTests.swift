//
//  HistoryHandoffTests.swift
//  osaurusTests
//
//  Chats that move between models and accounts, on fake `claude` processes:
//  what each really read on stdin, and what the chat shows.
//

import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite("History handoff", .serialized)
struct HistoryHandoffTests {
    private typealias Frame = ScriptedClaude

    /// A chat with one built-in exchange, and two Claude Code accounts.
    @MainActor
    private final class Bench {
        let work: ScriptedClaude
        let personal: ScriptedClaude
        let chat = ChatSession()
        let chatId = UUID()
        let agentId: UUID
        private let previousPort = HarnessTurnDriver.apiPortOverride
        private let previousDelays = ChatSession.resendDelays

        init() throws {
            work = try ScriptedClaude()
            personal = try ScriptedClaude()
            HarnessRuntimeStore.shared.upsert(work.runtime)
            HarnessRuntimeStore.shared.upsert(personal.runtime)
            let agent = Agent(name: "Handoff", autonomousExec: AutonomousExecConfig(enabled: false))
            AgentManager.shared.add(agent)
            agentId = agent.id
            HarnessTurnDriver.apiPortOverride = 1
            ChatSession.resendDelays = [.milliseconds(10)]
            HistoryHandoffStore.shared.reloadForTesting()
            HistoryHandoffStore.shared.trackingSince()
            chat.agentId = agentId
            chat.sessionId = chatId
            let asked = ChatTurn(role: .user, content: "OLD-ASK")
            let answered = ChatTurn(role: .assistant, content: "OLD-ANSWER")
            answered.thinking = "OLD-REASONING"
            let hidden = ChatTurn(role: .assistant, content: "HIDDEN")
            hidden.modelContextExcluded = true
            chat.turns = [asked, answered, hidden]
            LiveChatSessionRegistry.shared.register(chat, id: chatId)
        }

        func move(to claude: ScriptedClaude?) {
            AgentManager.shared.updateRuntime(claude.map { .harness($0.runtime.id) } ?? .builtIn, for: agentId)
        }

        func idle() async throws { try await waitUntil { !self.chat.hasRunUnderWay && !self.chat.isStreaming } }

        /// Sends `text`, answers it with `reply`, and returns the text blocks
        /// the process read.
        @discardableResult
        func exchange(
            _ text: String,
            _ reply: String,
            on claude: ScriptedClaude,
            message n: Int = 1,
            process: Int = 1
        ) async throws -> [String] {
            chat.send(text)
            return try await answer(reply, on: claude, message: n, process: process)
        }

        func answer(
            _ reply: String,
            on claude: ScriptedClaude,
            message n: Int = 1,
            process: Int = 1
        ) async throws -> [String] {
            let texts = try await claude.texts(n, process: process)
            let id = try await claude.message(n, process: process)
            try claude.emit(Frame.initFrame, Frame.reply(reply, to: id), Frame.result([id]), process: process)
            try await idle()
            return texts
        }

        /// As if the chat and its harness use were older than the records.
        func makeLegacy() {
            let old = Date(timeIntervalSinceNow: -86_400)
            chat.turns = chat.turns.map {
                let turn = ChatTurn(role: $0.role, content: $0.content, id: $0.id, createdAt: old)
                turn.modelContextExcluded = $0.modelContextExcluded
                return turn
            }
        }

        func finish() async {
            chat.stop()
            await HarnessSessionManager.shared.close(chatId: chatId)
            LiveChatSessionRegistry.shared.unregister(id: chatId)
            HarnessTurnDriver.apiPortOverride = previousPort
            ChatSession.resendDelays = previousDelays
            HistoryHandoff.condenserForTesting = nil
            _ = await AgentManager.shared.delete(id: agentId)
            HarnessRuntimeStore.shared.remove(id: work.runtime.id)
            HarnessRuntimeStore.shared.remove(id: personal.runtime.id)
            work.remove()
            personal.remove()
        }
    }

    private func withBench(_ body: @MainActor @Sendable @escaping (Bench) async throws -> Void) async throws {
        try await ChatHistoryTestStorage.run {
            let bench = try Bench()
            do { try await body(bench) } catch {
                await bench.finish()
                throw error
            }
            await bench.finish()
        }
    }

    private func setDefault(_ mode: HistoryHandoffMode) {
        var config = ChatConfigurationStore.load()
        config.historyHandoff = mode
        ChatConfigurationStore.save(config)
    }

    // MARK: - What goes out

    @Test("a chat that moves to Claude Code carries its history, and shows only what was typed")
    func builtInToClaude() async throws {
        try await withBench { bench in
            bench.move(to: bench.work)
            let preview = await bench.chat.historyHandoffPreview()
            #expect(preview?.count == 2)
            #expect(preview?.runtimeName == "Fake Claude")

            let texts = try await bench.exchange("NEXT", "FINE", on: bench.work)
            #expect(texts.count == 2)
            #expect(texts.last == "NEXT")
            let block = texts.first ?? ""
            #expect(block.hasPrefix("<earlier_conversation"))
            #expect(block.contains("User: OLD-ASK"))
            #expect(block.contains("Assistant: OLD-ANSWER"))
            #expect(!block.contains("OLD-REASONING"))
            #expect(!block.contains("HIDDEN"))
            #expect(!block.contains("NEXT"))
            let arguments = bench.work.arguments()
            #expect(arguments.contains("--print"))
            #expect(!arguments.contains("OLD-ASK"))

            #expect(bench.chat.turns.map(\.content) == ["OLD-ASK", "OLD-ANSWER", "HIDDEN", "NEXT", "FINE"])
            guard case .found(let stored) = await HostTurnDelivery.stored(bench.chatId) else {
                Issue.record("not stored")
                return
            }
            #expect(stored.turns.map(\.content) == bench.chat.turns.map(\.content))

            #expect(await bench.chat.historyHandoffPreview() == nil)
            #expect(try await bench.exchange("MORE", "YES", on: bench.work, message: 2) == ["MORE"])
        }
    }

    @Test("a chat continued with Claude Code takes the original with its first message")
    func continuedChat() async throws {
        try await withBench { bench in
            bench.move(to: bench.work)
            bench.chat.turns = []
            bench.chat.carriedHistory = CarriedHistory(
                turns: [
                    HistoryTurn(id: UUID(), isUser: true, text: "ORIGINAL-ASK"),
                    HistoryTurn(id: UUID(), isUser: false, text: "ORIGINAL-ANSWER"),
                ],
                mode: .full
            )
            #expect(bench.work.arguments().isEmpty, "nothing runs before the first message")
            // Even with switches set to carry nothing.
            setDefault(.fresh)
            defer { setDefault(.summary) }
            let texts = try await bench.exchange("NEXT", "FINE", on: bench.work)
            #expect(texts.count == 2)
            #expect(texts.last == "NEXT")
            #expect(texts.first?.contains("ORIGINAL-ASK") == true)
            #expect(texts.first?.contains("ORIGINAL-ANSWER") == true)
            #expect(bench.chat.turns.map(\.content) == ["NEXT", "FINE"])
            #expect(try await bench.exchange("MORE", "YES", on: bench.work, message: 2) == ["MORE"])

            // Another account later hears of it too, also once the chat was
            // compacted past its first message.
            bench.chat.conversationSummary = ConversationSummary(
                summaryText: "condensed",
                coveredTurnIds: bench.chat.turns.prefix(2).map(\.id),
                modelIdentifier: "m",
                savedTokensEstimate: 1
            )
            setDefault(.summary)
            bench.move(to: bench.personal)
            let switched = try await bench.exchange("P1", "R", on: bench.personal)
            #expect(switched.first?.contains("ORIGINAL-ANSWER") == true)
            #expect(switched.first?.contains("User: NEXT") == true)
        }
    }

    @Test("Start Fresh keeps the carried history back, on that message and later ones")
    func freshLeavesCarriedHistory() async throws {
        try await withBench { bench in
            let block = "<earlier_conversation form=\"full\">\nCARRIED\n</earlier_conversation>\n\n"
            bench.chat.turns[0].injectedContextPrefix = block
            bench.move(to: bench.work)
            let work = HistoryOwner(bench.work.runtime)
            HistoryHandoffStore.shared.choose(.fresh, chatId: bench.chatId, owner: work)
            #expect(try await bench.exchange("W1", "R1", on: bench.work) == ["W1"])
            #expect(try await bench.exchange("W2", "R2", on: bench.work, message: 2) == ["W2"])

            // Osaurus's own loop sends the whole chat, the carrying turn too.
            bench.move(to: nil)
            let native = bench.chat.buildWarmupMessages(systemPrompt: "sys")
            #expect(native.contains { $0.content?.hasPrefix(block) == true })

            // A later switch with history takes it, as it takes those turns.
            bench.move(to: bench.personal)
            let switched = try await bench.exchange("P1", "R3", on: bench.personal)
            #expect(switched.first?.contains("CARRIED") == true)
            #expect(switched.first?.contains("OLD-ANSWER") == true)
        }
    }

    @Test("a continued chat whose first message failed sends the history with the next one")
    func failedFirstMessageKeepsCarriedHistory() async throws {
        try await withBench { bench in
            ChatSession.resendDelays = []
            bench.move(to: bench.work)
            bench.chat.turns = []
            bench.chat.carriedHistory = CarriedHistory(
                turns: [HistoryTurn(id: UUID(), isUser: true, text: "ORIGINAL-ASK")],
                mode: .full
            )
            bench.chat.send("LOST")
            _ = try await bench.work.message()
            try bench.work.emit(Frame.exit)
            try await bench.idle()
            let texts = try await bench.exchange("NEXT", "FINE", on: bench.work, process: 2)
            #expect(texts.first?.contains("ORIGINAL-ASK") == true)
            #expect(try await bench.exchange("MORE", "YES", on: bench.work, message: 2, process: 2) == ["MORE"])
        }
    }

    @Test(
        "Claude Code keeps the first original through two continuations and a switch",
        arguments: [HistoryHandoffMode.summary, .full]
    )
    func continuedTwice(mode: HistoryHandoffMode) async throws {
        try await withBench { bench in
            /// Makes the bench's chat the continuation of what it now holds.
            @MainActor func continueChat() throws {
                var carried = try ContinueWithAgent.source(
                    for: bench.chatId,
                    live: bench.chat,
                    stored: nil,
                    isWorking: false,
                    skipped: []
                ).get().carried
                carried.mode = mode
                bench.chat.turns = []
                bench.chat.carriedHistory = carried
                HistoryHandoffStore.shared.forget(chatIds: [bench.chatId])
            }
            // A is the bench's chat ("OLD-ASK"); B and C continue it.
            bench.move(to: bench.work)
            try continueChat()
            try await bench.exchange("B-ASK", "B-ANSWER", on: bench.work)
            await HarnessSessionManager.shared.close(chatId: bench.chatId)
            try continueChat()
            bench.move(to: bench.personal)
            let first = try await bench.exchange("C-ASK", "C-ANSWER", on: bench.personal)
            #expect(first.count == 2)
            let block = first.first ?? ""
            for text in ["OLD-ASK", "OLD-ANSWER", "B-ASK", "B-ANSWER"] {
                #expect(block.contains(text), "\(text)")
            }
            #expect(block.components(separatedBy: "<earlier_conversation").count == 2, "one block")

            // The model switch inside C still has the first original.
            bench.move(to: bench.work)
            setDefault(mode)
            defer { setDefault(.summary) }
            let switched = try await bench.exchange("C-MORE", "R", on: bench.work, process: 2)
            #expect(switched.first?.contains("OLD-ASK") == true)
            #expect(switched.first?.contains("C-ANSWER") == true)
        }
    }

    @Test("going back to an account sends only what it missed, also after a relaunch")
    func thereAndBack() async throws {
        try await withBench { bench in
            bench.move(to: bench.work)
            try await bench.exchange("W1", "W1-REPLY", on: bench.work)
            bench.move(to: bench.personal)
            let toPersonal = try await bench.exchange("P1", "P1-REPLY", on: bench.personal)
            #expect(toPersonal.first?.contains("OLD-ASK") == true)
            #expect(toPersonal.first?.contains("W1-REPLY") == true)

            HistoryHandoffStore.shared.reloadForTesting()
            await HarnessSessionManager.shared.close(chatId: bench.chatId)
            bench.move(to: bench.work)
            #expect(await bench.chat.historyHandoffPreview()?.count == 2)
            let back = try await bench.exchange("W2", "W2-REPLY", on: bench.work, process: 2)
            #expect(back.count == 2)
            #expect(back.first?.contains("P1-REPLY") == true)
            #expect(back.first?.contains("OLD-ASK") == false)
            #expect(back.first?.contains("W1") == false)

            HistoryHandoffStore.shared.reloadForTesting()
            #expect(await bench.chat.historyHandoffPreview() == nil)
        }
    }

    @Test("a reply Claude Code starts by itself is one it knows, and news to the other account")
    func ownTurn() async throws {
        try await withBench { bench in
            bench.move(to: bench.work)
            try await bench.exchange("W1", "R1", on: bench.work)
            try bench.work.emit(
                Frame.taskEnded,
                Frame.initFrame,
                Frame.text("TESTS-PASSED"),
                Frame.result(origin: Frame.taskOrigin)
            )
            try await waitUntil { bench.chat.turns.last?.content == "TESTS-PASSED" }
            try await bench.idle()
            #expect(await bench.chat.historyHandoffPreview() == nil)
            #expect(try await bench.exchange("W2", "R2", on: bench.work, message: 2) == ["W2"])
            bench.move(to: bench.personal)
            let texts = try await bench.exchange("P1", "R3", on: bench.personal)
            #expect(texts.first?.contains("TESTS-PASSED") == true)
        }
    }

    @Test("two runtimes with one config directory are one owner")
    func sharedDirectory() async throws {
        try await withBench { bench in
            var other = bench.work.runtime
            other = HarnessRuntime(
                name: "Other",
                kind: .claudeCode,
                executable: other.executable,
                environment: other.environment
            )
            HarnessRuntimeStore.shared.upsert(other)
            defer { HarnessRuntimeStore.shared.remove(id: other.id) }
            bench.move(to: bench.work)
            try await bench.exchange("W1", "R1", on: bench.work)
            AgentManager.shared.updateRuntime(.harness(other.id), for: bench.agentId)
            #expect(try await bench.exchange("W2", "R2", on: bench.work, process: 2) == ["W2"])
        }
    }

    @Test("the mode chosen for a switch holds for that switch, else the default")
    func modes() async throws {
        try await withBench { bench in
            let store = HistoryHandoffStore.shared
            let work = HistoryOwner(bench.work.runtime)
            let personal = HistoryOwner(bench.personal.runtime)
            bench.move(to: bench.work)
            store.choose(.fresh, chatId: bench.chatId, owner: work)
            store.reloadForTesting()
            #expect(store.mode(bench.chatId, owner: work) == .fresh)
            #expect(store.mode(bench.chatId, owner: personal) == .summary)
            #expect(try await bench.exchange("W1", "R1", on: bench.work) == ["W1"])
            // Fresh means never, not later.
            #expect(await bench.chat.historyHandoffPreview() == nil)
            #expect(store.mode(bench.chatId, owner: work) == .summary)

            self.setDefault(.full)
            bench.move(to: bench.personal)
            let full = try await bench.exchange("P1", "R2", on: bench.personal)
            #expect(full.first?.hasPrefix(#"<earlier_conversation form="full">"#) == true)
            self.setDefault(.summary)
        }
    }

    @Test("a command goes alone, and the history with the message after it")
    func commandsGoAlone() async throws {
        try await withBench { bench in
            bench.move(to: bench.work)
            #expect(try await bench.exchange("/context", "CTX", on: bench.work) == ["/context"])
            #expect(await bench.chat.historyHandoffPreview()?.count == 2)
            let texts = try await bench.exchange("NEXT", "FINE", on: bench.work, message: 2)
            #expect(texts.first?.contains("OLD-ANSWER") == true)
            #expect(texts.first?.contains("CTX") == false)
        }
    }

    // MARK: - Sends that fail

    @Test("a message that never arrived is sent again with the history, which then counts once")
    func resend() async throws {
        try await withBench { bench in
            bench.move(to: bench.work)
            bench.chat.send("NEXT")
            _ = try await bench.work.message()
            try bench.work.emit(Frame.exit)
            let texts = try await bench.answer("FINE", on: bench.work, process: 2)
            #expect(texts.count == 2)
            #expect(texts.first?.contains("OLD-ASK") == true)
            #expect(try await bench.exchange("MORE", "YES", on: bench.work, message: 2, process: 2) == ["MORE"])
        }
    }

    @Test("a failed message leaves the history for the next one, without its error text")
    func failure() async throws {
        try await withBench { bench in
            ChatSession.resendDelays = []
            bench.move(to: bench.work)
            bench.chat.send("LOST")
            _ = try await bench.work.message()
            try bench.work.emit(Frame.exit)
            try await bench.idle()
            let error = bench.chat.turns.last?.content ?? ""
            #expect(!error.isEmpty)
            #expect(await bench.chat.historyHandoffPreview()?.count == 2)
            let texts = try await bench.exchange("NEXT", "FINE", on: bench.work, process: 2)
            #expect(texts.first?.contains("OLD-ANSWER") == true)
            // The person saw it fail: this harness is not told of it later.
            #expect(texts.first?.contains("LOST") == false)
            #expect(await bench.chat.historyHandoffPreview() == nil)
            // The other account is, but not of the error.
            bench.move(to: bench.personal)
            let other = try await bench.exchange("P1", "OK", on: bench.personal)
            #expect(other.first?.contains("LOST") == true)
            #expect(other.first?.contains(error) == false)
        }
    }

    @Test("a stopped message keeps the history back only if the harness took it", arguments: [true, false])
    func stopped(taken: Bool) async throws {
        try await withBench { bench in
            bench.move(to: bench.work)
            bench.chat.send("STOPPED")
            let id = try await bench.work.message()
            try bench.work.emit(Frame.initFrame)
            if taken {
                try bench.work.emit(Frame.reply("half", to: id))
                try await waitUntil { bench.chat.turns.last?.content == "half" }
            }
            bench.chat.stop()
            try await waitUntil {
                bench.work.received().contains { $0["type"] as? String == "control_request" }
            }
            let request = bench.work.received().last { $0["type"] as? String == "control_request" }
            let requestId = request?["request_id"] as? String ?? ""
            let dropped = taken ? "" : "\"\(id)\""
            try bench.work.emit(
                #"{"type":"control_response","response":{"subtype":"success","request_id":"\#(requestId)","response":{"cancelled":[\#(dropped)],"still_queued":[]}}}"#
            )
            if taken { try bench.work.emit(Frame.result([id])) } else { try bench.work.emit(Frame.exit) }
            try await bench.idle()
            let process = taken ? 1 : 2
            let texts = try await bench.exchange(
                "NEXT",
                "FINE",
                on: bench.work,
                message: taken ? 2 : 1,
                process: process
            )
            if taken {
                #expect(texts == ["NEXT"])
            } else {
                #expect(texts.first?.contains("OLD-ANSWER") == true)
                #expect(texts.first?.contains("STOPPED") == false)
            }
        }
    }

    @Test("a reply asked for again does not repeat the history")
    func regenerate() async throws {
        try await withBench { bench in
            bench.move(to: bench.work)
            try await bench.exchange("NEXT", "FINE", on: bench.work)
            let reply = try #require(bench.chat.turns.last)
            bench.chat.regenerate(turnId: reply.id)
            #expect(try await bench.answer("AGAIN", on: bench.work, message: 2) == ["NEXT"])
        }
    }

    // MARK: - Sessions

    @Test("a chat from before the records: its session file decides", arguments: [true, false])
    func legacy(hasFile: Bool) async throws {
        try await withBench { bench in
            bench.makeLegacy()
            if hasFile { try bench.work.writeSessionFile(bench.chatId) }
            // Added since, on the built-in model: no session can have it.
            bench.chat.turns += [ChatTurn(role: .user, content: "SINCE"), ChatTurn(role: .assistant, content: "NEW")]
            bench.move(to: bench.work)
            #expect(await bench.chat.historyHandoffPreview()?.count == (hasFile ? 2 : 4))
            let texts = try await bench.exchange("NEXT", "FINE", on: bench.work)
            #expect(texts.first?.contains("SINCE") == true)
            #expect(texts.first?.contains("OLD-ASK") == !hasFile)
            #expect(bench.work.arguments().contains("--resume") == hasFile)
        }
    }

    /// Turns a minute apart, on Personal, then Work, then the built-in model;
    /// both sessions' files say when they ran.
    @Test("a chat that moved between accounts before the records", arguments: [true, false])
    func legacyMove(toWork: Bool) async throws {
        try await withBench { bench in
            let start = Date(timeIntervalSinceNow: -86_400)
            bench.chat.turns = ["P1", "P2", "W1", "W2", "B1"].enumerated().flatMap { index, name in
                let at = start.addingTimeInterval(Double(index) * 60)
                return [
                    ChatTurn(role: .user, content: "\(name)-ASK", createdAt: at),
                    ChatTurn(role: .assistant, content: "\(name)-REPLY", createdAt: at.addingTimeInterval(1)),
                ]
            }
            // Each process was up 8 seconds after its first message.
            let line = SessionLines(start: start)
            try bench.personal.writeSessionFile(bench.chatId, line.message(8) + line.message(90))
            try bench.work.writeSessionFile(bench.chatId, line.message(128) + line.message(200))
            let claude = toWork ? bench.work : bench.personal
            bench.move(to: claude)
            let carried = toWork ? ["P1", "P2", "B1"] : ["W1", "W2", "B1"]
            #expect(await bench.chat.historyHandoffPreview()?.count == 6)
            let block = try await bench.exchange("NEXT", "FINE", on: claude).first ?? ""
            for name in ["P1", "P2", "W1", "W2", "B1"] {
                #expect(block.contains("\(name)-ASK") == carried.contains(name), "\(name)")
                #expect(block.contains("\(name)-REPLY") == carried.contains(name), "\(name)")
            }
            // Recorded now: the file's dates no longer matter.
            #expect(await bench.chat.historyHandoffPreview() == nil)
            #expect(try await bench.exchange("MORE", "YES", on: claude, message: 2) == ["MORE"])
        }
    }

    @Test("a session Claude Code can't resume starts again with the whole chat")
    func resumeFails() async throws {
        try await withBench { bench in
            bench.makeLegacy()
            try bench.work.writeSessionFile(bench.chatId)
            bench.move(to: bench.work)
            bench.chat.send("NEXT")
            #expect(try await bench.work.texts() == ["NEXT"])
            try bench.work.fail("No conversation found with session ID")
            let texts = try await bench.answer("FINE", on: bench.work, process: 2)
            #expect(texts.first?.contains("OLD-ASK") == true)
            #expect(texts.last == "NEXT")
            #expect(bench.chat.turns.last?.content.contains("couldn't continue its earlier session") == true)
            #expect(bench.chat.turns.last?.content.hasSuffix("FINE") == true)
        }
    }

    @Test("a session that turns out to exist is not told what it knows")
    func alreadyInUse() async throws {
        try await withBench { bench in
            bench.makeLegacy()
            bench.move(to: bench.work)
            bench.chat.send("NEXT")
            #expect(try await bench.work.texts().count == 2)
            try bench.work.fail("Session ID is already in use")
            #expect(try await bench.answer("FINE", on: bench.work, process: 2) == ["NEXT"])
            #expect(bench.chat.turns.last?.content == "FINE")
        }
    }

    @Test("a session whose file is gone gets the chat again")
    func prunedSession() async throws {
        try await withBench { bench in
            bench.move(to: bench.work)
            try bench.work.writeSessionFile(bench.chatId)
            try await bench.exchange("W1", "R1", on: bench.work)
            #expect(await bench.chat.historyHandoffPreview() == nil)
            try bench.work.removeSessionFiles()
            #expect(await bench.chat.historyHandoffPreview()?.count == 4)
        }
    }

    // MARK: - Records

    @Test("edited turns count as new, deleted ones are gone, and so is a deleted chat's record")
    func editsAndDeletes() async throws {
        try await withBench { bench in
            let store = HistoryHandoffStore.shared
            bench.move(to: bench.work)
            try await bench.exchange("W1", "W1-REPLY", on: bench.work)
            bench.move(to: bench.personal)
            try await bench.exchange("P1", "P1-REPLY", on: bench.personal)
            bench.chat.turns.removeAll { $0.content == "P1-REPLY" }
            bench.chat.turns.first { $0.content == "W1" }?.content = "W1-EDITED"
            bench.move(to: bench.work)
            await HarnessSessionManager.shared.close(chatId: bench.chatId)
            let texts = try await bench.exchange("W2", "R", on: bench.work, process: 2)
            #expect(texts.first?.contains("P1") == true)
            #expect(texts.first?.contains("P1-REPLY") == false)
            #expect(texts.first?.contains("W1-EDITED") == true)

            let file = OsaurusPaths.config().appendingPathComponent(
                "harness-history/\(bench.chatId.uuidString.lowercased()).json"
            )
            #expect(FileManager.default.fileExists(atPath: file.path))
            store.forget(chatIds: [bench.chatId])
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test("an unreadable record never repeats a chat to a session that is there")
    func unreadableRecord() async throws {
        try await withBench { bench in
            bench.move(to: bench.work)
            try bench.work.writeSessionFile(bench.chatId)
            try await bench.exchange("W1", "R1", on: bench.work)
            let file = OsaurusPaths.config().appendingPathComponent(
                "harness-history/\(bench.chatId.uuidString.lowercased()).json"
            )
            try Data("{".utf8).write(to: file)
            HistoryHandoffStore.shared.reloadForTesting()
            #expect(await bench.chat.historyHandoffPreview() == nil)
        }
    }

    @Test("Pi: one that can't resume has seen nothing without its process; one that can keeps old chats")
    func piOwners() async throws {
        try await withBench { bench in
            let store = HistoryHandoffStore.shared
            let id = bench.chatId.uuidString.lowercased()
            let turns = bench.chat.historyTurns()
            let old = turns.map { turn in
                var turn = turn
                turn.date = nil
                return turn
            }
            let resumes = HistoryOwner(HarnessRuntime(name: "Pi", kind: .piRPC))
            let forgets = HistoryOwner(HarnessRuntime(name: "Pi", kind: .piRPC, arguments: ["--mode", "rpc"]))
            #expect(resumes != HistoryOwner(HarnessRuntime(name: "Pi", kind: .piRPC)))
            @MainActor func unseen(_ turns: [HistoryTurn], _ owner: HistoryOwner, _ state: HistorySessionState) -> Int {
                store.unseen(turns, chatId: bench.chatId, owner: owner, sessionId: id, state: state).count
            }
            #expect(unseen(turns, resumes, .unknown) == 2)
            #expect(unseen(old, resumes, .unknown) == 0)
            #expect(unseen(old, forgets, .absent) == 2)

            let session = HarnessSession(chatId: bench.chatId)
            let seen = Dictionary(uniqueKeysWithValues: turns.map { ($0.id.uuidString, $0.fingerprint) })
            store.sent(
                .init(owner: forgets, sessionId: id, message: UUID(), turns: seen, settlesChoice: true),
                chatId: bench.chatId,
                session: session
            )
            #expect(unseen(turns, forgets, .present) == 2)
            store.taken(bench.chatId)
            #expect(unseen(turns, forgets, .present) == 0)
            #expect(unseen(turns, forgets, .absent) == 2)
            store.reloadForTesting()
            #expect(unseen(turns, forgets, .present) == 2)
        }
    }

    // MARK: - Condensing

    @Test(
        "a compaction model condenses the older part, and its failure changes nothing else",
        arguments: [true, false]
    )
    func condensing(works: Bool) async throws {
        try await withBench { bench in
            bench.chat.turns = (1 ... 30).flatMap { n in
                [
                    ChatTurn(role: .user, content: "ask-\(n). " + String(repeating: "q", count: 400)),
                    ChatTurn(role: .assistant, content: "answer-\(n)"),
                ]
            }
            HistoryHandoff.condenserForTesting = { transcript in
                guard works else { throw CancellationError() }
                return transcript.contains("ask-24.") && !transcript.contains("ask-25.") ? "MODEL" : "WRONG"
            }
            bench.move(to: bench.work)
            let block = try await bench.exchange("NEXT", "FINE", on: bench.work).first ?? ""
            #expect(block.contains("MODEL") == works)
            #expect(block.contains("Asked: ask-24.") == !works)
            #expect(block.contains("answer-30"))
        }
    }

    @Test("without a compaction model none is used, and a local one that isn't loaded stays that way")
    func noModel() async throws {
        try await withBench { bench in
            #expect(ContextCompactionService.usesChatModelFallback())
            let text = try await ContextCompactionService.shared.condenseForHandoff(
                "x",
                sessionId: nil,
                agentId: bench.agentId,
                seconds: 1
            )
            #expect(text == nil)
        }
    }

    // MARK: - Back to a built-in model

    @Test("a built-in model reads what Claude Code wrote, with nothing added")
    func claudeToBuiltIn() async throws {
        try await withBench { bench in
            bench.move(to: bench.work)
            try await bench.exchange("TO-CLAUDE", "FROM-CLAUDE", on: bench.work)
            bench.move(to: nil)
            #expect(await bench.chat.historyHandoffPreview() == nil)
            let replies = HandWrittenReplies()
            bench.chat.forceChatEngineRouteForTests = true
            bench.chat.toolsDisabledForTestingOverride = true
            bench.chat.chatEngineFactory = { _ in replies }
            bench.chat.send("LOCAL")
            try await waitUntil { replies.count > 0 }
            let request = replies.lastRequest ?? ""
            for text in ["OLD-ASK", "OLD-ANSWER", "TO-CLAUDE", "FROM-CLAUDE", "LOCAL"] {
                #expect(request.contains(text), "\(text)")
            }
            #expect(!request.contains("earlier_conversation"))
            #expect(!request.contains("HIDDEN"))
            replies.end()
            try await bench.idle()
        }
    }

    // MARK: - The line above the composer

    @Test func theLineNamesTheModeTheCountAndTheDestination() {
        let text = HistoryHandoffRow.text(count: 24, mode: .summary, runtime: "Claude Work")
        #expect(text.contains("24") && text.contains("Claude Work"))
        let all = HistoryHandoffMode.allCases.flatMap { mode in
            [1, 24].map { HistoryHandoffRow.text(count: $0, mode: mode, runtime: "X") }
        }
        // One message is sent the same way as a summary and in full.
        #expect(Set(all).count == 5)
    }

    /// Off screen: the window is never shown.
    @Test("the line comes up by itself above the composer, and goes once the history is sent")
    func theLineAppears() async throws {
        try await withBench { bench in
            bench.move(to: bench.work)
            let view = NSHostingView(
                rootView: VStack(spacing: 0) {
                    HistoryHandoffNotice(session: bench.chat).readableColumnRow()
                    Color.clear.frame(height: 1)
                }
                .frame(width: 640).fixedSize()
            )
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 100),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = view
            func height() -> CGFloat {
                window.layoutIfNeeded()
                return view.fittingSize.height
            }
            try await waitUntil { height() > 10 }
            try await bench.exchange("NEXT", "FINE", on: bench.work)
            try await waitUntil { height() < 2 }
        }
    }

    @Test func theLineRenders() throws {
        let runtime = HarnessRuntime(name: "Claude Code Work", kind: .claudeCode)
        let row = HistoryHandoffRow(
            count: 24,
            runtimeName: runtime.displayName,
            mode: .summary,
            choose: { _ in }
        )
        .frame(width: 640)
        let view = NSHostingView(rootView: row)
        view.frame = NSRect(x: 0, y: 0, width: 640, height: view.fittingSize.height)
        view.layoutSubtreeIfNeeded()
        #expect(view.fittingSize.height > 10 && view.fittingSize.height < 80)
        if let path = ProcessInfo.processInfo.environment["HANDOFF_RENDER_PATH"],
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    }
}
