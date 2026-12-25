// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

/// The phone's messages and what Claude Code says it took: each test writes
/// the CLI's frames itself.
@MainActor
@Suite("ChatMessages taken by Claude Code", .serialized)
struct ChatMessagesHarnessTests {
    private typealias Frame = ScriptedClaude

    private func withClaude(
        exitDelay: Double = 0,
        _ body: @MainActor @Sendable @escaping (PhoneChat, ScriptedClaude) async throws -> Void
    ) async throws {
        try await PhoneChat.run {
            let claude = try ScriptedClaude(exitDelay: exitDelay)
            HarnessRuntimeStore.shared.upsert(claude.runtime)
            var agent = Agent(name: "Coder", autonomousExec: AutonomousExecConfig(enabled: false))
            agent.runtime = .harness(claude.runtime.id)
            AgentManager.shared.add(agent)
            let port = HarnessTurnDriver.apiPortOverride
            HarnessTurnDriver.apiPortOverride = 1
            let chat = PhoneChat(agent: agent.id, answers: true)
            await HarnessSessionManager.shared.registerForTesting(
                HarnessSession(chatId: chat.id, unansweredGrace: 0.5)
            )
            let result: Result<Void, any Error>
            do {
                chat.session.send("go")
                let id = try await claude.message()
                try claude.emit(Frame.initFrame, Frame.text("STARTED"), Frame.result([id]))
                try await chat.idle()
                result = .success(try await body(chat, claude))
            } catch { result = .failure(error) }
            chat.session.stop()
            await HarnessSessionManager.shared.close(chatId: chat.id)
            BackgroundTaskManager.shared.finalizeTask(chat.id)
            HostTurnDelivery.clearRest(chat.id)
            HarnessTurnDriver.apiPortOverride = port
            _ = await AgentManager.shared.delete(id: agent.id)
            HarnessRuntimeStore.shared.remove(id: claude.runtime.id)
            claude.remove()
            try result.get()
        }
    }

    private func userTurns(_ chat: PhoneChat) async -> [ChatTurnData] {
        guard case .found(let data) = await HostTurnDelivery.stored(chat.id) else { return [] }
        return data.turns.filter { $0.role == .user }
    }

    /// The background task's answer ends without the message.
    private static let ignored = [Frame.initFrame, Frame.result(origin: Frame.taskOrigin, turns: 0)]

    @Test("a message Claude Code ignores goes back in line and is sent again, once, with the later ones")
    func ignored() async throws {
        try await withClaude { chat, claude in
            let (first, second) = (UUID(), UUID())
            let answer = try await chat.post(first, "one")
            #expect(answer.object["status"] as? String == "queued")
            #expect(answer.object["queue_reason"] as? String == "starting")
            _ = try await claude.message(2)
            // Shown in the chat, but not stored: quitting now must not lose it.
            #expect(chat.sent == ["go", "one"])
            chat.session.save()
            #expect(await userTurns(chat).count == 2)
            #expect(await chat.message(first)?["status"] as? String == "queued")

            try claude.emit(Self.ignored[0], Self.ignored[1])
            try await chat.idle()
            #expect(chat.sent == ["go"])
            #expect(chat.status(first) == .queued)
            // It rests instead of being sent in a loop.
            HostTurnDelivery.nudge()
            try await Task.sleep(for: .milliseconds(300))
            #expect(claude.messageIds().count == 2)

            // The owner writes again: both are tried at once.
            try await chat.post(second, "two")
            let id = try await claude.message(3)
            #expect(chat.sent == ["go", "one\n\ntwo"])
            try claude.emit(Frame.initFrame, Frame.text("both"), Frame.result([id]))
            try await chat.settled()
            #expect(chat.status(first) == .done && chat.status(second) == .done)
            let turnId = ChatMessageRecord.messageId(chatId: chat.id, clientId: first)
            #expect(await userTurns(chat).filter { $0.id == turnId }.count == 1)
            #expect(chat.session.turns.last?.content == "both")
            #expect(claude.messageIds().count == 3)
        }
    }

    @Test("a message is running once Claude Code has it, not before")
    func takenLater() async throws {
        try await withClaude { chat, claude in
            let client = UUID()
            try await chat.post(client, "one")
            let id = try await claude.message(2)
            try await Task.sleep(for: .milliseconds(200))
            #expect(chat.status(client) == .queued)
            #expect(await chat.delete(client).status == 409)
            try claude.emit(Frame.initFrame, Frame.reply("on it", to: id))
            try await waitUntil { chat.status(client) == .running }
            #expect(await userTurns(chat).last?.content == "one")
            try claude.emit(Frame.result([id]))
            try await chat.settled()
            #expect(chat.status(client) == .done)
        }
    }

    @Test("a process that dies before taking the message leaves it in line", arguments: [false, true])
    func dies(closed: Bool) async throws {
        try await withClaude { chat, claude in
            if closed { LiveChatSessionRegistry.shared.unregister(id: chat.id) }
            let client = UUID()
            try await chat.post(client, "one")
            _ = try await claude.message(2)
            try claude.emit(Frame.exit)
            try await waitUntil { ChatReplies.current(in: chat.id) == nil }
            #expect(chat.status(client) == .queued)
            #expect(await userTurns(chat).count == 2)

            HostTurnDelivery.clearRest(chat.id)
            HostTurnDelivery.nudge()
            let again = try await claude.message(process: 2)
            try claude.emit(Frame.initFrame, Frame.text("here"), Frame.result([again]), process: 2)
            try await chat.settled()
            #expect(chat.status(client) == .done)
            #expect(await userTurns(chat).filter { $0.content == "one" }.count == 1)
        }
    }

    @Test(
        "a message that keeps failing stops after four tries and waits as failed for a resend",
        arguments: [false, true]
    )
    func givesUp(closed: Bool) async throws {
        try await withClaude { chat, claude in
            if closed { LiveChatSessionRegistry.shared.unregister(id: chat.id) }
            let client = UUID()
            try await chat.post(client, "keep me")
            for attempt in 1 ... ChatMessageQueue.maxAttempts {
                if attempt > 1 {
                    #expect(chat.status(client) == .queued)
                    // The count survives a power cut between two tries.
                    await chat.relaunch()
                    HostTurnDelivery.clearRest(chat.id)
                    HostTurnDelivery.nudge()
                }
                _ = try await claude.message(attempt == 1 ? 2 : 1, process: attempt)
                try claude.emit(Frame.exit, process: attempt)
                try await waitUntil {
                    ChatReplies.current(in: chat.id) == nil
                        && ChatMessageQueue.shared.currentMessages(in: chat.id).last?.attempts == attempt
                }
            }
            for relaunched in [false, true] {
                if relaunched { await chat.relaunch() }
                let row = try #require(await chat.message(client))
                #expect(row["status"] as? String == "failed" && row["reason"] as? String == "not_delivered")
                #expect(row["text"] as? String == "keep me" && row["turn_id"] is NSNull)
                #expect((row["detail"] as? String)?.isEmpty == false)
                HostTurnDelivery.clearRest(chat.id)
                HostTurnDelivery.nudge()
                try await Task.sleep(for: .milliseconds(300))
                #expect(claude.received(process: ChatMessageQueue.maxAttempts + 1).isEmpty)
                #expect(await userTurns(chat).count == 2)
            }
            // The owner's own resend, with the same id, starts over.
            let again = try await chat.post(client, "keep me")
            #expect(again.status == 202 && again.object["status"] as? String == "queued")
            let process = ChatMessageQueue.maxAttempts + 1
            let id = try await claude.message(process: process)
            try claude.emit(Frame.initFrame, Frame.text("here"), Frame.result([id]), process: process)
            try await chat.settled()
            #expect(chat.status(client) == .done)
            #expect(await userTurns(chat).filter { $0.content == "keep me" }.count == 1)
        }
    }

    @Test("Send now while Claude Code is still starting: the stopped message never runs, the new one goes alone")
    func sendNowDuringTheLaunch() async throws {
        // The old process takes its time to end, and the launch waits for it.
        try await withClaude(exitDelay: 3) { chat, claude in
            await HarnessSessionManager.shared.markStale(chatId: chat.id)
            let (first, second) = (UUID(), UUID())
            try await chat.post(first, "STOPPED")
            let reply = try #require(ChatReplies.current(in: chat.id)?.id)
            let now = try await chat.post(second, "NEW", ["interrupt": ["reply_id": reply.uuidString]])
            #expect(now.object["interrupted"] as? Bool == true)
            let id = try await claude.message(process: 2)
            try claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([id]), process: 2)
            try await chat.settled()
            #expect(chat.status(second) == .done)
            #expect(await chat.message(first)?["reason"] as? String == "stopped")
            #expect(chat.sent == ["go", "STOPPED", "NEW"])
            let written = "\(claude.received(process: 2))"
            #expect(written.contains("NEW") && !written.contains("STOPPED"))
            #expect(claude.received(process: 3).isEmpty)
        }
    }

    /// What Claude Code writes down when it begins with a message.
    private func writeSession(_ claude: ScriptedClaude, _ chat: PhoneChat, _ text: String, at date: Date) throws {
        let folder = claude.directory.appendingPathComponent("projects/p")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dates = ISO8601DateFormatter()
        dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let row: [String: Any] = [
            "type": "user", "uuid": UUID().uuidString, "timestamp": dates.string(from: date),
            "message": ["role": "user", "content": [["type": "text", "text": text]]],
        ]
        var line = try JSONSerialization.data(withJSONObject: row)
        line.append(UInt8(ascii: "\n"))
        try line.write(to: folder.appendingPathComponent("\(chat.id.uuidString.lowercased()).jsonl"))
    }

    @Test(
        "after a crash in the handover, a message Claude Code wrote down is done, any other is tried again",
        arguments: [true, false]
    )
    func crashInTheHandover(wasTaken: Bool) async throws {
        try await withClaude { chat, claude in
            let client = UUID()
            try await chat.post(client, "run once")
            _ = try await claude.message(2)
            let record = try #require(await chat.saved(client))
            // Known before Claude Code says it has it.
            #expect(record.status == .queued)
            let handedOver = try #require(record.handedOver)
            try claude.emit(Frame.exit)
            // The live chat's own answer first, with the rest it brings.
            try await waitUntil { ChatMessageQueue.shared.currentMessages(in: chat.id).last?.attempts == 1 }
            try await chat.idle()
            // As the disk was when the app ended.
            ChatMessageStore.shared.flushSync(timeout: 5)
            // The same words from before that don't count.
            try writeSession(claude, chat, "run once", at: handedOver.addingTimeInterval(wasTaken ? 0.05 : -60))
            HostTurnDelivery.clearRest(chat.id)
            await ChatMessageQueue.shared._reloadForTesting(empty: true)
            try await ChatMessageStore.shared.save([record], chat: chat.id)
            await chat.relaunch()
            if wasTaken {
                try await waitUntil { chat.status(client) == .done }
                HostTurnDelivery.nudge()
                try await Task.sleep(for: .milliseconds(300))
                #expect(claude.received(process: 2).isEmpty)
                let row = try #require(await chat.message(client))
                #expect(row["turn_id"] is NSNull && row["text"] as? String == "run once")
                try await chat.settled()
            } else {
                let id = try await claude.message(process: 2)
                #expect(ChatMessageQueue.shared.currentMessages(in: chat.id).last?.attempts == 1)
                try claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([id]), process: 2)
                try await chat.settled()
                #expect(chat.status(client) == .done)
            }
        }
    }

    @Test(
        "a message left at the Mac may use Computer Use when a relay message sets it off, unless the phone can send",
        arguments: [false, true]
    )
    func parkedMessage(released: Bool) async throws {
        try await withClaude { chat, claude in
            let window = ChatWindowState(windowId: UUID(), agentId: chat.session.agentId ?? Agent.defaultId)
            defer { window.cleanup() }
            chat.session.windowState = window
            defer { chat.session.windowState = nil }
            let openChat = HarnessBridgeCall.openChat
            HarnessBridgeCall.openChat = { _ in .init(folderRoot: nil) }
            defer { HarnessBridgeCall.openChat = openChat }
            @MainActor func mayUseComputer() -> Bool {
                let grant = HarnessGrant(
                    agentId: Agent.defaultId,
                    chatId: chat.id,
                    allowsConfigWrites: false,
                    allowedToolNames: nil,
                    expiresAt: nil
                )
                return HarnessBridgeCall.attendedScope(grant: grant, toolName: HarnessComputerUse.toolName) != nil
            }
            try await ChatMessagesAPI.withAvailability(released) {
                chat.session.queuedSends = [QueuedSend(text: "left here", attachments: [])]
                let later = Date().addingTimeInterval(ChatSession.parkedQueuedSendGrace + 1)
                #expect(chat.session.takeHostTurn("from another chat", turnId: UUID(), now: later) == .refused)
                let id = try await claude.message(2)
                #expect(chat.sent.last == "left here")
                #expect(mayUseComputer() == !released)
                try claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([id]))
                try await chat.idle()
            }
        }
    }

    @Test("quitting while Claude Code hasn't taken the message keeps it in line")
    func quits() async throws {
        try await withClaude { chat, claude in
            let client = UUID()
            try await chat.post(client, "one")
            _ = try await claude.message(2)
            ChatMessageQueue.shared.quit()
            chat.session.stop()
            await chat.relaunch()
            #expect(await userTurns(chat).count == 2)
            HostTurnDelivery.clearRest(chat.id)
            try await waitUntil { ChatReplies.current(in: chat.id) == nil || claude.messageIds().count > 2 }
            HostTurnDelivery.nudge()
            try claude.emit(Frame.initFrame, Frame.result(error: "aborted"))
            let again = try await claude.message(3)
            try claude.emit(Frame.initFrame, Frame.text("here"), Frame.result([again]))
            try await chat.settled()
            #expect(chat.status(client) == .done)
            #expect(await userTurns(chat).filter { $0.content == "one" }.count == 1)
        }
    }

    @Test("a message stopped before Claude Code has it is stopped for good")
    func stoppedUntaken() async throws {
        try await withClaude { chat, claude in
            let client = UUID()
            try await chat.post(client, "one")
            let id = try await claude.message(2)
            let reply = try #require(ChatReplies.current(in: chat.id)?.id)
            #expect(ChatReplies.stop(in: chat.id, replyId: reply).stopped)
            try await waitUntil { chat.status(client)?.isFinal == true }
            #expect(await chat.message(client)?["reason"] as? String == "stopped")
            try claude.emit(Frame.initFrame, Frame.result([id], error: "aborted"))
            try await chat.settled()
            #expect(chat.sent == ["go", "one"])
            HostTurnDelivery.clearRest(chat.id)
            await chat.relaunch()
            HostTurnDelivery.nudge()
            try await Task.sleep(for: .milliseconds(400))
            #expect(claude.messageIds().count == 2)
            #expect(chat.status(client) == .failed)
        }
    }

    @Test("a turn Claude Code starts itself is a reply of its own, without the old answer")
    func ownTurn() async throws {
        try await withClaude { chat, claude in
            let listener = EventListener()
            let token = try #require(ChatEventHub.shared.reserve(chat.id))
            let stored = try #require(ChatSessionsManager.shared.session(for: chat.id))
            await ChatEventWatcher.shared.follow(stored, token: token, receiver: listener, lastEventId: nil)
            try claude.emit(Frame.taskEnded, Frame.initFrame, Frame.text("The tests "))
            try await waitUntil { chat.session.turns.last?.content == "The tests " }
            let reply = try #require(ChatReplies.current(in: chat.id)?.id)
            try claude.emit(Frame.text("passed."), Frame.result(origin: Frame.taskOrigin))
            try await chat.idle()
            try await Task.sleep(for: .milliseconds(200))
            await ChatEventHub.shared.drain()
            ChatEventHub.shared.leave(chat.id, token: token)
            let events = listener.take()
            let text = events.filter { $0.name == "text" }.compactMap { $0.data["delta"] as? String }.joined()
            #expect(text == "The tests passed.")
            let began = try #require(events.first { $0.name == "replying" && $0.data["replying"] as? Bool == true })
            #expect(began.data["reply_id"] as? String == reply.uuidString && began.data["turn_id"] is NSNull)
            let ended = try #require(events.first { $0.name == "turn_finished" })
            #expect(ended.data["reply_id"] as? String == reply.uuidString && ended.data["turn_id"] is NSNull)
            #expect(ended.data["outcome"] as? String == "done")
        }
    }
}
