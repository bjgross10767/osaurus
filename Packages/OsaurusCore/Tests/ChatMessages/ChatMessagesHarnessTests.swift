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

    enum AfterTheCrash: CaseIterable, Sendable {
        /// Claude Code's own file says nothing that helps.
        case nothing
        /// It has a line that contains the text, and is not the message.
        case taskNotification
        /// It has the message, without the space the phone sent at its end.
        case trimmed
        case agentIsNativeNow
        case onPi
    }

    @Test(
        "after a crash in the handover a message is neither sent again nor called done: the owner decides",
        arguments: AfterTheCrash.allCases
    )
    func crashInTheHandover(_ found: AfterTheCrash) async throws {
        try await withClaude { chat, claude in
            let client = UUID()
            let text = found == .trimmed ? "run once " : "run once"
            try await chat.post(client, text)
            _ = try await claude.message(2)
            let record = try #require(await chat.saved(client))
            // Known before Claude Code says it has it.
            #expect(record.status == .queued && record.handedOver != nil)
            try claude.emit(Frame.exit)
            // The live chat's own answer first, with the rest it brings.
            try await waitUntil { ChatMessageQueue.shared.currentMessages(in: chat.id).last?.attempts == 1 }
            try await chat.idle()
            ChatMessageStore.shared.flushSync(timeout: 5)
            HostTurnDelivery.clearRest(chat.id)
            await ChatMessageQueue.shared._reloadForTesting(empty: true)
            switch found {
            case .nothing: break
            case .taskNotification: try writeSession(claude, chat, "<task-notification>run once</task-notification>")
            case .trimmed: try writeSession(claude, chat, "run once")
            case .agentIsNativeNow:
                AgentManager.shared.updateRuntime(.builtIn, for: try #require(chat.session.agentId))
            case .onPi:
                var runtime = claude.runtime
                runtime.kind = .piRPC
                HarnessRuntimeStore.shared.upsert(runtime)
            }
            // As the disk was when the app ended.
            try await ChatMessageStore.shared.save([record], chat: chat.id)
            for _ in 1 ... 2 {
                await chat.relaunch()
                try await waitUntil { chat.status(client)?.isFinal == true }
                HostTurnDelivery.nudge()
                try await Task.sleep(for: .milliseconds(300))
                #expect(claude.received(process: 2).isEmpty && chat.sent == ["go"])
                let row = try #require(await chat.message(client))
                #expect(row["status"] as? String == "failed" && row["reason"] as? String == "interrupted")
                #expect(row["turn_id"] is NSNull && row["text"] as? String == text)
                ChatMessageStore.shared.flushSync(timeout: 5)
            }
            guard found == .nothing else { return }
            // The owner sends it again.
            #expect(try await chat.post(client, text).status == 202)
            let id = try await claude.message(process: 2)
            try claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([id]), process: 2)
            try await chat.settled()
            #expect(chat.status(client) == .done)
        }
    }

    /// A `user` row in Claude Code's own session file, written now.
    private func writeSession(_ claude: ScriptedClaude, _ chat: PhoneChat, _ text: String) throws {
        let folder = claude.directory.appendingPathComponent("projects/p")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dates = ISO8601DateFormatter()
        dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let row: [String: Any] = [
            "type": "user", "uuid": UUID().uuidString, "timestamp": dates.string(from: Date()),
            "message": ["role": "user", "content": text],
        ]
        var line = try JSONSerialization.data(withJSONObject: row)
        line.append(UInt8(ascii: "\n"))
        try line.write(to: folder.appendingPathComponent("\(chat.id.uuidString.lowercased()).jsonl"))
    }

    @Test("a message that comes just as a try fails takes the lost one along at once")
    func newMessageDuringAFailingTry() async throws {
        try await withClaude { chat, claude in
            let (first, second) = (UUID(), UUID())
            try await chat.post(first, "one")
            _ = try await claude.message(2)
            try await chat.post(second, "two")
            try claude.emit(Frame.exit)
            // The rest after a lost try is 20 seconds, longer than this waits.
            let id = try await claude.message(process: 2)
            #expect(chat.sent == ["go", "one\n\ntwo"])
            try claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([id]), process: 2)
            try await chat.settled()
            #expect(chat.status(first) == .done && chat.status(second) == .done)
        }
    }

    @Test("messages typed during a Claude Code reply go to it as one message, then a command on its own")
    func typedTogether() async throws {
        try await withClaude { chat, claude in
            chat.session.send("work")
            let work = try await claude.message(2)
            try claude.emit(Frame.initFrame, Frame.text("working"))
            try await waitUntil { chat.session.isStreaming }
            for text in ["one", "two", "/compact", "three"] {
                chat.session.enqueueSend(text, attachments: [], isTyped: true)
            }
            try claude.emit(Frame.result([work]))
            let joined = try await claude.message(3)
            #expect(chat.sent == ["go", "work", "one\n\ntwo"])
            try claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([joined]))
            let command = try await claude.message(4)
            #expect(chat.sent.last == "/compact")
            try claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([command]))
            let last = try await claude.message(5)
            try claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([last]))
            try await chat.idle()
            #expect(chat.sent == ["go", "work", "one\n\ntwo", "/compact", "three"])
            #expect(chat.session.queuedSends.isEmpty)
        }
    }

    @Test("a queued /fast is applied, not sent, and the rest go")
    func queuedFastMode() async throws {
        try await withClaude { chat, claude in
            for text in ["/fast on", "one", "two"] {
                chat.session.queuedSends.append(QueuedSend(text: text, attachments: []))
            }
            chat.session.sendNowInterrupting()
            // Fast mode starts Claude Code anew.
            let id = try await claude.message(process: 2)
            #expect(chat.sent == ["go", "one\n\ntwo"] && chat.session.queuedSends.isEmpty)
            try claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([id]), process: 2)
            try await chat.idle()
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

    @Test("quitting while a run still waits for its slot puts the message back, and the next launch sends it")
    func quitsBeforeTheSlot() async throws {
        try await withClaude { chat, claude in
            LiveChatSessionRegistry.shared.unregister(id: chat.id)
            let scheduler = TaskScheduler.shared
            let taken = (0 ..< scheduler.store.policy(for: TaskQueue.defaultID).maxConcurrent).map { _ in UUID() }
            for id in taken { scheduler.occupy(id) }
            defer { for id in taken { scheduler.finish(id) } }
            let client = UUID()
            try await chat.post(client, "one")
            try await waitUntil { BackgroundTaskManager.shared.backgroundTasks[chat.id]?.status == .queued }
            #expect(await chat.saved(client)?.handedOver != nil)
            ChatMessageQueue.shared.quit()
            BackgroundTaskManager.shared.cancelTask(chat.id)
            try await waitUntil { await chat.saved(client)?.handedOver == nil }
            BackgroundTaskManager.shared.finalizeTask(chat.id)
            for id in taken { scheduler.finish(id) }
            HostTurnDelivery.clearRest(chat.id)

            await chat.relaunch()
            let id = try await claude.message(2)
            try claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([id]))
            try await chat.settled()
            #expect(chat.status(client) == .done)
            #expect(await userTurns(chat).filter { $0.content == "one" }.count == 1)
        }
    }

    @Test(
        "a key revoked before Claude Code is given the message stops it; it waits as failed with its text",
        arguments: KeyEnds.allCases
    )
    func revokedDuringTheRun(_ ends: KeyEnds) async throws {
        try await withClaude { chat, claude in
            let (lost, mine) = (UUID(), UUID())
            let key = ChatMessageKey(nonce: UUID().uuidString, issuer: "0xabc", counter: 1, expiresAt: nil)
            let watch = ends.revoke(key, in: chat.session)
            defer { watch.cancel() }
            try await chat.post(lost, "from the lost phone", key: key)
            try await waitUntil { chat.status(lost) == .failed }
            let row = try #require(await chat.message(lost))
            #expect(row["reason"] as? String == "key_revoked" && row["turn_id"] is NSNull)
            #expect(row["text"] as? String == "from the lost phone")
            #expect(claude.messageIds().count == 1 && chat.sent == ["go"])
            // The chat doesn't rest for it: the next one goes at once.
            try await chat.idle()
            try await chat.post(mine, "mine")
            let id = try await claude.message(2)
            #expect(chat.sent == ["go", "mine"])
            try claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([id]))
            try await chat.settled()
            #expect(chat.status(mine) == .done)
        }
    }

    @Test("quitting while Claude Code hasn't said it has the message leaves it to the owner")
    func quits() async throws {
        try await withClaude { chat, claude in
            let client = UUID()
            try await chat.post(client, "one")
            _ = try await claude.message(2)
            ChatMessageQueue.shared.quit()
            chat.session.stop()
            try claude.emit(Frame.initFrame, Frame.result(error: "aborted"))
            // The chat has given the message back before the app is gone.
            let id = ChatMessageRecord.messageId(chatId: chat.id, clientId: client)
            try await waitUntil { !ChatMessageQueue.shared.isBeingTaken(id, in: chat.id) }
            ChatMessageStore.shared.flushSync(timeout: 5)
            #expect(await chat.saved(client)?.handedOver != nil)
            await chat.relaunch()
            #expect(await userTurns(chat).count == 2)
            HostTurnDelivery.clearRest(chat.id)
            try await waitUntil { chat.status(client) == .failed }
            #expect(await chat.message(client)?["reason"] as? String == "interrupted")
            try await Task.sleep(for: .milliseconds(300))
            #expect(claude.messageIds().count == 2)
            #expect(try await chat.post(client, "one").status == 202)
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
