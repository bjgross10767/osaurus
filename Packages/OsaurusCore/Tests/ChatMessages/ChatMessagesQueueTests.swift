// Copyright © 2026 osaurus.

import Combine
import Foundation
import SwiftUI
import Testing
import os

@testable import OsaurusCore

/// Messages from the phone going into a real `ChatSession` through the API,
/// the queue, its files and the chat store.
@MainActor
@Suite("ChatMessages queue", .serialized)
struct ChatMessagesQueueTests {
    // MARK: - Taking messages in

    @Test("a free chat starts the message at once, as an ordinary turn")
    func startsAtOnce() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            chat.session.input = "a draft"
            let client = UUID()
            let answer = try await chat.post(client, "  run the tests\n")
            #expect(answer.status == 202)
            #expect(answer.object["status"] as? String == "started")
            #expect(answer.object["queue_position"] is NSNull && answer.object["queue_reason"] is NSNull)
            #expect(answer.object["duplicate"] as? Bool == false)
            #expect(chat.sent == ["run the tests"])
            #expect(chat.session.input == "a draft")
            chat.replies.endAll()
            try await chat.settled()
            let row = try #require(await chat.message(client))
            #expect(row["status"] as? String == "done")
            #expect(row["turn_id"] as? String == answer.messageId)
            #expect(row["text"] is NSNull)
            let stored = try #require(ChatSessionStore.load(id: chat.id))
            #expect(stored.turns.filter { $0.role == .user }.last?.id.uuidString == answer.messageId)
        }
    }

    @Test("ten messages sent during a reply go in together, once, in order")
    func batchOfTen() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            let clients = (0 ..< 10).map { _ in UUID() }
            var answers: [PhoneChat.Answer] = []
            for (index, client) in clients.enumerated() { answers.append(try await chat.post(client, "part \(index)")) }
            #expect(answers.allSatisfy { $0.status == 202 && $0.object["status"] as? String == "queued" })
            #expect(answers.map { $0.object["queue_position"] as? Int } == Array(1 ... 10))
            #expect(answers.allSatisfy { $0.object["queue_reason"] as? String == "busy" })
            #expect(chat.sent == ["typed on the Mac"])

            chat.replies.endAll()
            try await chat.settled()
            #expect(chat.sent == ["typed on the Mac", (0 ..< 10).map { "part \($0)" }.joined(separator: "\n\n")])
            #expect(chat.replies.count == 2)
            for (client, answer) in zip(clients, answers) {
                let row = try #require(await chat.message(client))
                #expect(row["message_id"] as? String == answer.messageId)
                #expect(row["turn_id"] as? String == answers[0].messageId)
                #expect(row["status"] as? String == "done")
            }
        }
    }

    @Test("a message that comes after the others were handed over waits for the next turn")
    func lateArrival() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let (first, second) = (UUID(), UUID())
            try await chat.post(first, "first")
            try await chat.post(second, "second")
            #expect(chat.status(first) == .running && chat.status(second) == .queued)
            chat.replies.endAll()
            try await chat.settled()
            #expect(chat.sent == ["first", "second"])
        }
    }

    @Test("a slower earlier request is not overtaken")
    func orderOfArrival() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let slow = ChatMessageArrivals.shared.take(chat: chat.id)
            try await chat.post(UUID(), "second")
            #expect(chat.sent.isEmpty)
            let body = Data(#"{"client_message_id":"\#(UUID().uuidString)","text":"first"}"#.utf8)
            _ = await ChatMessagesAPI.post(body, to: chat.id, number: slow, external: false)
            chat.replies.endAll()
            try await chat.settled()
            #expect(chat.sent == ["first\n\nsecond"])
        }
    }

    @Test("a refused earlier request lets the next one go")
    func refusedRequestFreesTheLine() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let bad = ChatMessageArrivals.shared.take(chat: chat.id)
            try await chat.post(UUID(), "good")
            #expect(chat.sent.isEmpty)
            let answer = PhoneChat.Answer(
                await ChatMessagesAPI.post(Data("{}".utf8), to: chat.id, number: bad, external: false)
            )
            #expect(answer.status == 400 && answer.code == "invalid_request")
            try await waitUntil { chat.sent == ["good"] }
            chat.replies.endAll()
            try await chat.settled()
        }
    }

    // MARK: - Resending

    @Test("the same id never adds a second turn: queued, running, finished, relaunched")
    func resend() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let clients = [UUID(), UUID(), UUID()]
            func resendAll(_ expected: String, _ stage: Comment) async throws {
                for (index, client) in clients.enumerated() {
                    let again = try await chat.post(client, "m\(index)")
                    #expect(again.status == 202, stage)
                    #expect(again.object["duplicate"] as? Bool == true, stage)
                    #expect(again.object["status"] as? String == expected, stage)
                    let id = ChatMessageRecord.messageId(chatId: chat.id, clientId: client)
                    #expect(again.messageId == id.uuidString, stage)
                }
            }
            try await chat.busy()
            for (index, client) in clients.enumerated() { try await chat.post(client, "m\(index)") }
            try await resendAll("queued", "queued")
            chat.replies.end()
            try await waitUntil { clients.allSatisfy { chat.status($0) == .running } }
            try await resendAll("started", "running")
            chat.replies.endAll()
            try await chat.settled()
            try await resendAll("started", "finished")
            await chat.relaunch()
            try await resendAll("started", "relaunched")
            #expect(chat.sent == ["typed on the Mac", "m0\n\nm1\n\nm2"])
        }
    }

    @Test("two requests with the same id at the same moment add one message")
    func simultaneousResend() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let client = UUID()
            async let one = chat.post(client, "once")
            async let two = chat.post(client, "once")
            let answers = try await [one, two]
            #expect(answers.map { $0.object["duplicate"] as? Bool }.filter { $0 == true }.count == 1)
            #expect(answers[0].messageId == answers[1].messageId)
            chat.replies.endAll()
            try await chat.settled()
            #expect(chat.sent == ["once"])
        }
    }

    @Test("a resend that arrived first and is read last doesn't hold up the message")
    func resendHoldsNobodyUp() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let client = UUID()
            let early = ChatMessageArrivals.shared.take(chat: chat.id)
            #expect(try await chat.post(client, "once").object["status"] as? String == "queued")
            let body = Data(#"{"client_message_id":"\#(client.uuidString)","text":"once"}"#.utf8)
            let again = PhoneChat.Answer(
                await ChatMessagesAPI.post(body, to: chat.id, number: early, external: false)
            )
            #expect(again.object["duplicate"] as? Bool == true && again.object["status"] as? String == "started")
            chat.replies.endAll()
            try await chat.settled()
            #expect(chat.sent == ["once"])
        }
    }

    @Test("a resend after the ids were forgotten finds its turn, for every message of a batch")
    func resendAfterRetention() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            let clients = [UUID(), UUID(), UUID()]
            for client in clients { try await chat.post(client, "old") }
            chat.replies.endAll()
            try await chat.settled()
            let before = chat.sent
            await chat.relaunch(at: Date().addingTimeInterval(ChatMessageQueue.retention + 60))
            #expect(await ChatMessageQueue.shared.messages(in: chat.id).isEmpty)
            // Together with a new one, which must still go.
            try await chat.busy()
            for client in clients {
                #expect(try await chat.post(client, "old").object["duplicate"] as? Bool == false)
            }
            try await chat.post(UUID(), "new")
            chat.replies.endAll()
            try await chat.settled()
            #expect(chat.sent == before + ["typed on the Mac", "new"])
            for client in clients {
                let row = try #require(await chat.message(client))
                #expect(row["status"] as? String == "done")
                let first = ChatMessageRecord.messageId(chatId: chat.id, clientId: clients[0])
                #expect(row["turn_id"] as? String == first.uuidString)
            }
        }
    }

    @Test("the same id with other content is refused; a deleted id stays deleted")
    func conflictAndGone() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            let client = UUID()
            try await chat.post(client, "one")
            let conflict = try await chat.post(client, "two")
            #expect(conflict.status == 409 && conflict.code == "message_id_conflict")
            #expect(await chat.delete(client).status == 200)
            let gone = try await chat.post(client, "one")
            #expect(gone.status == 410 && gone.code == "message_deleted")
            chat.replies.endAll()
            try await chat.idle()
        }
    }

    // MARK: - Order against others

    @Test("the owner's messages go before relay messages, each in turns of their own")
    func aheadOfRelay() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            _ = try ChatRelayService.shared.send(
                fromChatId: RelayTestSender.make(),
                fromTitle: "Other",
                toChatId: chat.id,
                body: "from a chat",
                inReplyTo: nil,
                replyNeeded: false
            )
            try await chat.post(UUID(), "mine 1")
            try await chat.post(UUID(), "mine 2")
            chat.replies.endAll()
            try await waitUntil { chat.sent.count == 3 && !chat.session.isStreaming }
            #expect(chat.sent[1] == "mine 1\n\nmine 2")
            #expect(chat.sent[2].contains("from a chat"))
            try await chat.settled()
        }
    }

    @Test("a message typed on the Mac goes first and is neither lost nor joined", arguments: [false, true])
    func typedOnTheMac(stopped: Bool) async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            try await chat.post(UUID(), "from the phone")
            chat.session.enqueueSend("typed meanwhile", attachments: [])
            if stopped { #expect(ChatReplies.stop(in: chat.id).stopped) }
            chat.replies.endAll()
            try await chat.settled()
            #expect(chat.sent == ["typed on the Mac", "typed meanwhile", "from the phone"])
        }
    }

    // MARK: - Taking back

    @Test("one message of several is taken back before the start, none after")
    func deleteFromABatch() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            let clients = [UUID(), UUID(), UUID()]
            for (index, client) in clients.enumerated() { try await chat.post(client, "m\(index)") }
            for _ in 0 ..< 2 { #expect(await chat.delete(clients[1]).object["deleted"] as? Bool == true) }
            #expect(await chat.message(clients[1]) == nil)
            #expect(await chat.message(clients[2])?["queue_position"] as? Int == 2)
            #expect(await chat.delete(UUID()).code == "message_not_found")
            chat.replies.end()
            try await waitUntil { chat.status(clients[2]) == .running }
            for client in [clients[0], clients[2]] {
                let late = await chat.delete(client)
                #expect(late.status == 409 && late.code == "message_started")
            }
            chat.replies.endAll()
            try await chat.settled()
            #expect(await chat.delete(clients[0]).status == 409)
            #expect(chat.sent.last == "m0\n\nm2")
        }
    }

    // MARK: - Stop and interrupt

    @Test("stop keeps the partial reply and the queue goes on")
    func stopKeepsTheQueue() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let (running, waiting) = (UUID(), UUID())
            try await chat.post(running, "long one")
            try await waitUntil { chat.replies.count == 1 }
            chat.replies.say("so far")
            try await waitUntil { chat.session.turns.last?.content.contains("so far") == true }
            try await chat.post(waiting, "next")
            let reply = try #require(ChatReplies.current(in: chat.id)?.id)
            #expect(ChatReplies.stop(in: chat.id, replyId: reply) == .init(stopped: true, replyId: reply))
            try await waitUntil { chat.status(waiting) == .running }
            // Late and repeated: the reply that runs now is another one.
            let late = ChatReplies.stop(in: chat.id, replyId: reply)
            #expect(!late.stopped && late.stale && late.replyId != reply && late.replyId != nil)
            #expect(chat.status(waiting) == .running)
            chat.replies.endAll()
            try await chat.settled()
            let row = try #require(await chat.message(running))
            #expect(row["status"] as? String == "failed" && row["reason"] as? String == "stopped")
            #expect(await chat.message(waiting)?["status"] as? String == "done")
            #expect(chat.session.turns.contains { $0.role == .assistant && $0.content.contains("so far") })
            #expect(ChatReplies.stop(in: chat.id) == .init())
            #expect(ChatReplies.stop(in: chat.id, replyId: reply) == .init(stale: true))
        }
    }

    @Test("an interrupt stops the named reply and everything waiting goes")
    func interrupt() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            let (waiting, urgent) = (UUID(), UUID())
            try await chat.post(waiting, "waiting")
            let reply = try #require(ChatReplies.current(in: chat.id)?.id)
            let interrupt = ["interrupt": ["reply_id": reply.uuidString]]
            let answer = try await chat.post(urgent, "now", interrupt)
            #expect(answer.status == 202 && answer.object["interrupted"] as? Bool == true)
            try await waitUntil { chat.status(urgent) == .running }
            #expect(chat.sent == ["typed on the Mac", "waiting\n\nnow"])

            // The resend names a reply that is over; one that names the reply
            // to this very message must not stop it either.
            let current = try #require(ChatReplies.current(in: chat.id)?.id)
            for named in [reply, current] {
                let again = try await chat.post(urgent, "now", ["interrupt": ["reply_id": named.uuidString]])
                #expect(again.object["duplicate"] as? Bool == true)
                #expect(again.object["interrupted"] as? Bool == false)
            }
            #expect(ChatReplies.current(in: chat.id)?.id == current)
            chat.replies.endAll()
            try await chat.settled()
            #expect(await chat.message(urgent)?["status"] as? String == "done")
        }
    }

    @Test("a stale interrupt stops nothing, a refused message interrupts nothing")
    func staleInterrupt() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            let reply = try #require(ChatReplies.current(in: chat.id)?.id)
            let stale = try await chat.post(UUID(), "a", ["interrupt": ["reply_id": UUID().uuidString]])
            #expect(stale.status == 202 && stale.object["interrupted"] as? Bool == false)
            let refused = try await chat.post(UUID(), "", ["interrupt": ["reply_id": reply.uuidString]])
            #expect(refused.status == 400)
            #expect(try await chat.post(UUID(), "b", ["interrupt": "now"]).status == 400)
            #expect(ChatReplies.current(in: chat.id)?.id == reply)
            chat.replies.endAll()
            try await chat.settled()
        }
    }

    @Test("an interrupt racing the reply's own end never hits the next reply")
    func interruptRacesTheEnd() async throws {
        try await PhoneChat.run {
            for round in 0 ..< 6 {
                let chat = PhoneChat()
                try await chat.busy()
                let reply = try #require(ChatReplies.current(in: chat.id)?.id)
                let client = UUID()
                async let answer = chat.post(client, "after", ["interrupt": ["reply_id": reply.uuidString]])
                if round % 2 == 0 { await Task.yield() }
                chat.replies.end()
                #expect(try await answer.status == 202)
                try await waitUntil { chat.status(client) == .running }
                #expect(ChatReplies.current(in: chat.id)?.id != reply)
                chat.replies.endAll()
                try await chat.settled()
                #expect(chat.sent == ["typed on the Mac", "after"])
                #expect(await chat.message(client)?["status"] as? String == "done")
            }
        }
    }

    @Test("a failed reply fails its messages and the next ones still go")
    func failureGoesOn() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let (first, second) = (UUID(), UUID())
            try await chat.post(first, "breaks")
            try await waitUntil { chat.replies.count == 1 }
            try await chat.post(second, "works")
            chat.replies.end(NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "Provider said no."]))
            try await waitUntil { chat.status(second) == .running }
            chat.replies.endAll()
            try await chat.settled()
            let row = try #require(await chat.message(first))
            #expect(row["status"] as? String == "failed" && row["reason"] as? String == "reply_failed")
            #expect((row["detail"] as? String)?.isEmpty == false)
            #expect(await chat.message(second)?["status"] as? String == "done")
        }
    }

    // MARK: - Relaunch

    private func record(
        _ chat: PhoneChat,
        _ client: UUID,
        _ text: String?,
        sequence: Int64,
        status: ChatMessageRecord.Status = .queued
    ) -> ChatMessageRecord {
        ChatMessageRecord(
            clientId: client,
            id: ChatMessageRecord.messageId(chatId: chat.id, clientId: client),
            sequence: sequence,
            digest: "",
            status: status,
            text: text,
            createdAt: Date()
        )
    }

    enum Crash: CaseIterable, Sendable {
        case waiting, handedOver, startedBeforeTheTurnWasSaved, turnSaved, turnSavedAndMarked, replySaved, mayHaveActed
    }

    @Test("a relaunch at any stage neither loses nor repeats a message of a batch", arguments: Crash.allCases)
    func relaunch(crash: Crash) async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let clients = [UUID(), UUID(), UUID()]
            var records = clients.enumerated().map { record(chat, $1, "m\($0)", sequence: Int64($0 + 1)) }
            let late = UUID()
            let turnId = records[0].id
            if [.startedBeforeTheTurnWasSaved, .turnSavedAndMarked, .mayHaveActed].contains(crash) {
                for index in records.indices {
                    records[index].status = .running
                    records[index].turnId = turnId
                    records[index].startedAt = Date()
                    records[index].mayHaveActed = crash == .mayHaveActed
                }
            }
            if [.turnSaved, .turnSavedAndMarked, .replySaved].contains(crash) {
                let turn = ChatTurn(role: .user, content: "m0\n\nm1\n\nm2", id: turnId)
                turn.phoneMessageIds = records.map(\.id)
                chat.session.turns.append(turn)
                if crash == .replySaved {
                    let reply = ChatTurn(role: .assistant, content: "answer")
                    reply.completedAt = Date()
                    chat.session.turns.append(reply)
                }
                chat.session.isDirty = true
                chat.session.save()
            }
            // One that came while the batch was handed over.
            if crash != .waiting { records.append(record(chat, late, "late", sequence: 9)) }
            try await ChatMessageStore.shared.save(records, chat: chat.id)
            chat.replies.endAll()

            await chat.relaunch()
            try await waitUntil { chat.status(clients[0]) != nil }
            try await chat.settled()
            let expected: [String]
            var status = "done"
            switch crash {
            case .waiting: expected = ["m0\n\nm1\n\nm2"]
            // The turn never got there: they go now, with the late one.
            case .handedOver, .startedBeforeTheTurnWasSaved: expected = ["m0\n\nm1\n\nm2\n\nlate"]
            case .turnSaved, .turnSavedAndMarked:
                expected = ["m0\n\nm1\n\nm2", "late"]
                status = "failed"
            case .replySaved: expected = ["m0\n\nm1\n\nm2", "late"]
            case .mayHaveActed:
                expected = ["late"]
                status = "failed"
            }
            #expect(chat.sent == expected)
            for client in clients {
                let row = try #require(await chat.message(client))
                #expect(row["status"] as? String == status)
                #expect(row["reason"] as? String == (status == "failed" ? "interrupted" : nil))
                // One that may have run and isn't in the chat keeps its text.
                #expect(row["turn_id"] as? String == (crash == .mayHaveActed ? nil : turnId.uuidString))
                let text = clients.firstIndex(of: client).map { "m\($0)" }
                #expect(row["text"] as? String == (crash == .mayHaveActed ? text : nil))
            }
            // The disk agrees, and a second relaunch changes nothing.
            await chat.relaunch()
            try await chat.settled()
            #expect(chat.sent == expected)
        }
    }

    @Test("a message the app ends with each time is not sent at every launch for ever")
    func diesWithTheApp() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let (poison, next) = (UUID(), UUID())
            var bad = record(chat, poison, "poison", sequence: 1, status: .running)
            bad.turnId = bad.id
            bad.startedAt = Date()
            bad.attempts = ChatMessageQueue.maxAttempts - 1
            try await ChatMessageStore.shared.save([bad, record(chat, next, "next", sequence: 2)], chat: chat.id)
            chat.replies.endAll()
            await chat.relaunch()
            try await waitUntil { chat.status(next) == .done }
            #expect(chat.sent == ["next"])
            let row = try #require(await chat.message(poison))
            #expect(row["status"] as? String == "failed" && row["reason"] as? String == "not_delivered")
            #expect(row["text"] as? String == "poison" && row["turn_id"] as? String == nil)
        }
    }

    @Test("the disk says a message is handed over before the chat gets it, and a crash then counts as a try")
    func crashInTheHandover() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let marked = OSAllocatedUnfairLock<[Bool]>(initialState: [])
            ChatMessageStore.shared.savesForTesting.withLock { hook in
                hook = { records in
                    let isMarked = records.contains { $0.handedOver != nil && $0.status == .queued }
                    marked.withLock { $0.append(isMarked) }
                }
            }
            defer { ChatMessageStore.shared.savesForTesting.withLock { $0 = nil } }
            chat.replies.endAll()
            try await chat.post(UUID(), "first")
            try await chat.settled()
            // Accepted, then marked, before anything else.
            #expect(marked.withLock { Array($0.prefix(2)) } == [false, true])

            // As a crash between the mark and the turn leaves it.
            let poison = UUID()
            var record = self.record(chat, poison, "poison", sequence: 1000)
            record.handedOver = Date()
            for attempt in 1 ... ChatMessageQueue.maxAttempts {
                chat.session.compactionState = .running(.preparing)
                try await ChatMessageStore.shared.save([record], chat: chat.id)
                await chat.relaunch()
                try await waitUntil {
                    ChatMessageQueue.shared.currentMessages(in: chat.id).first?.attempts == attempt
                }
                ChatMessageStore.shared.flushSync(timeout: 5)
                record = try #require(await chat.saved(poison))
                #expect(record.attempts == attempt && record.handedOver == nil)
                record.handedOver = Date()
            }
            chat.session.compactionState = .idle
            HostTurnDelivery.nudge()
            try await Task.sleep(for: .milliseconds(300))
            let row = try #require(await chat.message(poison))
            #expect(row["reason"] as? String == "not_delivered" && row["text"] as? String == "poison")
            #expect(chat.sent == ["first"])
        }
    }

    @Test("the text stays on disk until the transcript is on the drive")
    func transcriptNotFlushed() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let client = UUID()
            ChatTranscriptFlush.failsForTesting.withLock { $0 = true }
            defer { ChatTranscriptFlush.failsForTesting.withLock { $0 = false } }
            chat.replies.endAll()
            try await chat.post(client, "keep me", files())
            try await waitUntil { chat.status(client) == .done }
            // Long enough for the turn to be found in the stored transcript.
            try await Task.sleep(for: .milliseconds(1500))
            #expect(await HostTurnDelivery.isSaved(turnId: chat.session.turns[2].id, in: chat.id))
            ChatMessageStore.shared.flushSync(timeout: 5)
            #expect(await chat.saved(client)?.text == "keep me")
            guard
                case .found(let kept) = await ChatMessageStore.shared.loadAttachments(
                    message: ChatMessageRecord.messageId(chatId: chat.id, clientId: client)
                )
            else {
                Issue.record("the files are gone")
                return
            }
            #expect(kept.count == 1)
            ChatTranscriptFlush.failsForTesting.withLock { $0 = false }
            // On a slow machine the queue's own next look is 30 seconds away.
            HostTurnDelivery.nudge()
            try await chat.settled()
            ChatMessageStore.shared.flushSync(timeout: 5)
            #expect(await chat.saved(client)?.text == nil)
            let flushed = ChatTranscriptFlush.flushedForTesting.withLock { $0 }
            #expect(flushed.contains("sync.db-wal") && flushed.last == "sync")
        }
    }

    @Test("a store that opens during the read, or doesn't have the chat, never costs a message")
    func chatNotFound() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let client = UUID()
            chat.session.compactionState = .running(.preparing)
            try await chat.post(client, "keep me", files())
            LiveChatSessionRegistry.shared.unregister(id: chat.id)
            ChatSessionsManager.shared._forgetForTesting(chat.id)

            // Closed when the chat was read, open when that was judged.
            let late = LateStore(ConversationStores.current)
            let real = ConversationStores._setForTesting(late)
            defer { ConversationStores._setForTesting(real) }
            late.misses.withLock { $0 = 1 }
            await chat.relaunch()
            try await waitUntil { late.misses.withLock { $0 } == 0 }
            try await Task.sleep(for: .milliseconds(300))
            #expect(chat.status(client) == .queued)

            // It really isn't there: failed, with its text and files.
            late.misses.withLock { $0 = .max }
            await chat.relaunch()
            HostTurnDelivery.nudge()
            try await waitUntil { chat.status(client) == .failed }
            for relaunched in [false, true] {
                if relaunched {
                    ChatMessageStore.shared.flushSync(timeout: 5)
                    await chat.relaunch()
                }
                let row = try #require(await chat.message(client))
                #expect(row["reason"] as? String == "chat_not_found" && row["text"] as? String == "keep me")
            }
            let id = ChatMessageRecord.messageId(chatId: chat.id, clientId: client)
            guard case .found = await ChatMessageStore.shared.loadAttachments(message: id) else {
                Issue.record("the files are gone")
                return
            }
            #expect(await chat.delete(client).status == 200)
            #expect(await chat.list().status == 404)
        }
    }

    // MARK: - Keys

    private func key(_ expiresAt: Date? = nil) -> ChatMessageKey {
        ChatMessageKey(nonce: UUID().uuidString, issuer: "0xabc", counter: 1, expiresAt: expiresAt)
    }

    @Test("messages of a revoked or ended key are not run, also after a relaunch", arguments: [false, true])
    func revokedKey(relaunched: Bool) async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            let (lost, kept) = (self.key(), self.key())
            let brief = self.key(Date(timeIntervalSinceNow: 1))
            let clients = [UUID(), UUID(), UUID()]
            for (client, key) in zip(clients, [lost, brief, kept]) {
                #expect(try await chat.post(client, "\(client)", key: key).status == 202)
            }
            RevocationStore.shared.revokeKey(address: lost.issuer, nonce: lost.nonce)
            try await Task.sleep(for: .seconds(1))
            if relaunched { await chat.relaunch() }
            chat.replies.endAll()
            try await waitUntil { chat.status(clients[2]) == .done }
            try await chat.settled()
            #expect(chat.sent == ["typed on the Mac", "\(clients[2])"])
            for (client, reason) in zip(clients, ["key_revoked", "key_expired"]) {
                let row = try #require(await chat.message(client))
                #expect(row["status"] as? String == "failed" && row["reason"] as? String == reason)
                #expect(row["text"] as? String == "\(client)")
            }
        }
    }

    @Test("a key revoked while its message is being handed over stops it")
    func revokedDuringTheHandover() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let (key, client) = (self.key(), UUID())
            ChatMessageStore.shared.savesForTesting.withLock { hook in
                hook = { records in
                    guard records.contains(where: { $0.handedOver != nil }) else { return }
                    RevocationStore.shared.revokeKey(address: key.issuer, nonce: key.nonce)
                }
            }
            defer { ChatMessageStore.shared.savesForTesting.withLock { $0 = nil } }
            chat.replies.endAll()
            try await chat.post(client, "too late", key: key)
            try await waitUntil { chat.status(client) == .failed }
            #expect(chat.sent.isEmpty)
            #expect(await chat.message(client)?["reason"] as? String == "key_revoked")
        }
    }

    @Test("a key revoked while its run waits for a slot stops the message, and the next one goes")
    func revokedWhileItsRunWaits() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            LiveChatSessionRegistry.shared._resetForTesting()
            let scheduler = TaskScheduler.shared
            let taken = (0 ..< scheduler.store.policy(for: TaskQueue.defaultID).maxConcurrent).map { _ in UUID() }
            for id in taken { scheduler.occupy(id) }
            defer { for id in taken { scheduler.finish(id) } }
            let (lost, client, next) = (self.key(), UUID(), UUID())
            try await chat.post(client, "from the lost phone", key: lost)
            try await waitUntil { BackgroundTaskManager.shared.backgroundTasks[chat.id]?.status == .queued }
            try await chat.post(next, "mine", key: self.key())
            RevocationStore.shared.revokeKey(address: lost.issuer, nonce: lost.nonce)
            for id in taken { scheduler.finish(id) }
            try await waitUntil(timeout: .seconds(30)) {
                [client, next].allSatisfy { chat.status($0)?.isFinal == true }
            }
            #expect(await chat.message(client)?["reason"] as? String == "key_revoked")
            #expect(await chat.message(client)?["text"] as? String == "from the lost phone")
            try await chat.settled()
            let turns = try #require(ChatSessionStore.load(id: chat.id)).turns.filter { $0.role == .user }
            #expect(turns.dropFirst().map(\.content) == ["mine"])
            try await waitUntil { BackgroundTaskManager.shared.backgroundTasks[chat.id]?.status.isActive != true }
            BackgroundTaskManager.shared.finalizeTask(chat.id)
        }
    }

    @Test(
        "a key revoked before the model is asked stops the reply; no model reads the message later either",
        arguments: KeyEnds.allCases
    )
    func revokedDuringTheRun(_ ends: KeyEnds) async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            chat.replies.endAll()
            let (lost, client) = (self.key(), UUID())
            let watch = ends.revoke(lost, in: chat.session)
            defer { watch.cancel() }
            try await chat.post(client, "from the lost phone", key: lost)
            try await waitUntil { chat.status(client) == .failed }
            try await chat.idle()
            #expect(chat.replies.count == 0)
            #expect(await chat.message(client)?["reason"] as? String == "key_revoked")
            try await chat.settled()
            let turns = try #require(ChatSessionStore.load(id: chat.id)).turns
            let left = try #require(turns.firstIndex { $0.content == "from the lost phone" })
            #expect(turns[left...].allSatisfy { $0.modelContextExcluded })
            #expect(await chat.message(client)?["turn_id"] as? String == turns[left].id.uuidString)

            try await chat.post(UUID(), "mine")
            try await waitUntil { chat.replies.count == 1 }
            #expect(chat.replies.lastRequest?.contains("mine") == true)
            #expect(chat.replies.lastRequest?.contains("from the lost phone") == false)
            try await chat.settled()
        }
    }

    @Test("while the list of keys can't be read messages wait, and one deleted from it stops them")
    func unknownKey() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            chat.replies.endAll()
            let (known, deleted) = (key(), key())
            let info = AccessKeyInfo(
                id: UUID(),
                label: "Phone",
                prefix: "",
                nonce: known.nonce,
                cnt: 1,
                iss: known.issuer,
                aud: known.issuer,
                createdAt: Date(),
                expiration: .never,
                expiresAt: nil
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let list = try encoder.encode([info])
            let clients = [UUID(), UUID()]
            try await LockableKeychain.run { backend in
                Keychain.write(service: OsaurusKeychainServices.accessKeys, account: "key-metadata", data: list)
                // The queue's own key is read already; only the list is locked.
                try await ChatMessageStore.shared.save([], chat: UUID())
                try await ChatMessageStore.shared.save([record(chat, UUID(), nil, sequence: 1)], chat: UUID())
                backend.isLocked = true
                APIKeyManager.shared.reload()
                defer {
                    Keychain._setBackendForTesting(nil)
                    APIKeyManager.shared.reload()
                }
                for (client, key) in zip(clients, [known, deleted]) {
                    #expect(try await chat.post(client, "\(client)", key: key).status == 202)
                }
                try await Task.sleep(for: .milliseconds(300))
                #expect(chat.sent.isEmpty && clients.allSatisfy { chat.status($0) == .queued })
                backend.isLocked = false
                HostTurnDelivery.nudge()
                try await waitUntil { clients.allSatisfy { chat.status($0)?.isFinal == true } }
                #expect(chat.sent == ["\(clients[0])"])
                #expect(await chat.message(clients[1])?["reason"] as? String == "key_revoked")
                try await chat.settled()
            }
        }
    }

    @Test("the Mac shows what waits from the phone and what failed, and removes it")
    func shownOnTheMac() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            let (waits, failed) = (UUID(), UUID())
            let lost = key()
            @MainActor func height() -> CGFloat {
                NSHostingView(rootView: PhoneMessageChips(chat: chat.id, inset: 0)).fittingSize.height
            }
            #expect(height() == 0)
            try await chat.post(failed, "from the lost phone", key: lost)
            RevocationStore.shared.revokeKey(address: lost.issuer, nonce: lost.nonce)
            try await chat.post(waits, "waits")
            HostTurnDelivery.nudge()
            try await waitUntil { chat.status(failed) == .failed }
            let queue = ChatMessageQueue.shared
            #expect(queue.outside(of: chat.id).map(\.text) == ["from the lost phone", "waits"])
            #expect(height() > 0)
            for client in [failed, waits] { _ = await queue.delete(client: client, in: chat.id) }
            #expect(queue.outside(of: chat.id).isEmpty && height() == 0)
            chat.replies.endAll()
            try await chat.idle()
            #expect(chat.sent == ["typed on the Mac"])
        }
    }

    @Test("a stop while a prompt hook still runs lets the waiting message go at once")
    func stopBeforeTheRun() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let config = FileManager.default.temporaryDirectory.appendingPathComponent(
                "hooks-\(UUID().uuidString).json"
            )
            try Data(
                #"{"hooks": {"UserPromptSubmit": [{"hooks": [{"type": "command", "command": "sleep 20"}]}]}}"#.utf8
            ).write(to: config)
            defer { try? FileManager.default.removeItem(at: config) }
            chat.replies.endAll()
            HookService.$runtimeOverride.withValue(HookRuntime(enabled: true, configURL: config)) {
                chat.session.send("held by a hook")
            }
            #expect(chat.session.hasRunUnderWay && !chat.session.isStreaming)
            let client = UUID()
            #expect(try await chat.post(client, "next").object["queue_reason"] as? String == "busy")
            chat.session.stop()
            // The queue's own next look would be up to 30 seconds away.
            try await waitUntil { chat.status(client) == .done }
            try await chat.settled()
        }
    }

    @Test("a failed message keeps its text and files through a relaunch, and is sent again or taken back")
    func undelivered() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let (first, second) = (UUID(), UUID())
            try await chat.busy()
            for (client, text) in [(first, "one"), (second, "two")] {
                // The model goes away while the messages wait.
                #expect(try await chat.post(client, text, files()).status == 202)
            }
            chat.session.compactionState = .running(.preparing)
            chat.replies.end()
            try await chat.idle()
            ChatMessageStore.shared.flushSync(timeout: 5)
            var records = ChatMessageQueue.shared.currentMessages(in: chat.id)
            for index in records.indices {
                records[index].status = .failed
                records[index].reason = .notDelivered
                records[index].finishedAt = Date(timeIntervalSinceNow: -30 * 24 * 3600)
            }
            try await ChatMessageStore.shared.save(records, chat: chat.id)
            await chat.relaunch()
            chat.session.compactionState = .idle
            HostTurnDelivery.nudge()
            try await Task.sleep(for: .milliseconds(300))
            #expect(chat.sent == ["typed on the Mac"])
            for (client, text) in [(first, "one"), (second, "two")] {
                #expect(await chat.message(client)?["text"] as? String == text)
            }
            // A save that fails leaves it as it was.
            ChatMessageStore.shared.failsForTesting.withLock { $0 = true }
            defer { ChatMessageStore.shared.failsForTesting.withLock { $0 = false } }
            #expect(try await chat.post(first, "one", files()).code == "storage_failed")
            #expect(await chat.message(first)?["text"] as? String == "one")
            ChatMessageStore.shared.failsForTesting.withLock { $0 = false }
            // Other content is another message.
            #expect(try await chat.post(first, "changed", files()).code == "message_id_conflict")

            #expect(await chat.delete(second).status == 200)
            chat.replies.endAll()
            #expect(try await chat.post(first, "one", files()).status == 202)
            try await chat.settled()
            #expect(chat.sent == ["typed on the Mac", "one"])
            #expect(chat.session.turns.last { $0.role == .user }?.attachments.count == 1)
            #expect(await chat.message(second) == nil)
            #expect(try await chat.post(first, "one", files()).object["duplicate"] as? Bool == true)
            try await chat.settled()
            #expect(chat.sent.count == 2)
        }
    }

    @Test("a message whose files can't be read fails after a few tries and lets the next one go")
    func unreadableFiles() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let (first, second) = (UUID(), UUID())
            try await chat.busy()
            try await chat.post(first, "with a file", files())
            try await chat.post(second, "after it")
            let id = ChatMessageRecord.messageId(chatId: chat.id, clientId: first)
            let file = ChatMessageStore.folder.appendingPathComponent("\(id.uuidString).files")
            try Data("damaged".utf8).write(to: file)
            await chat.relaunch()
            chat.replies.endAll()
            try await waitUntil {
                HostTurnDelivery.nudge()
                return chat.status(second) == .done
            }
            try await chat.settled()
            let row = try #require(await chat.message(first))
            #expect(row["reason"] as? String == "attachment_unreadable")
            #expect(row["text"] as? String == "with a file")
            #expect(chat.sent == ["typed on the Mac", "after it"])
            // The resend brings the file again.
            #expect(try await chat.post(first, "with a file", files()).status == 202)
            try await chat.settled()
            #expect(chat.sent.last == "with a file")
            #expect(chat.session.turns.last { $0.role == .user }?.attachments.count == 1)
        }
    }

    // MARK: - What holds a message

    @Test("a closed chat waits for the local model without starting runs that can only be refused")
    func closedChatWaitsForTheLocalModel() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            LiveChatSessionRegistry.shared._resetForTesting()
            var runs = 0
            let subscriber = BackgroundTaskManager.shared.$backgroundTasks.sink { if $0[chat.id] != nil { runs += 1 } }
            defer { subscriber.cancel() }
            DispatchSessionContinuation.localModelBusyForTesting = true
            defer { DispatchSessionContinuation.localModelBusyForTesting = false }
            let client = UUID()
            let answer = try await chat.post(client, "later")
            #expect(answer.object["queue_reason"] as? String == "local_model")
            for _ in 0 ..< 3 {
                HostTurnDelivery.nudge()
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(runs == 0 && chat.status(client) == .queued)
            DispatchSessionContinuation.localModelBusyForTesting = false
            HostTurnDelivery.nudge()
            try await waitUntil(timeout: .seconds(30)) { chat.status(client)?.isFinal == true }
            #expect(runs > 0)
            try await chat.settled()
            try await waitUntil { BackgroundTaskManager.shared.backgroundTasks[chat.id]?.status.isActive != true }
            BackgroundTaskManager.shared.finalizeTask(chat.id)
        }
    }

    @Test("messages left at the Mac go out as unattended when the phone's message sets them off")
    func parkedMessagesAreUnattended() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            #expect(!chat.session.isUnattendedRun)
            chat.session.enqueueSend("left one", attachments: [])
            // With a file, so the first one's run doesn't take it in.
            let file = Attachment.document(filename: "a.txt", content: "hello", fileSize: 5)
            chat.session.enqueueSend("left two", attachments: [file])
            chat.session.stop()
            try await chat.idle()
            #expect(chat.session.queuedSends.count == 2)
            let started = chat.replies.count
            try await chat.post(UUID(), "from the phone")
            for (index, text) in ["left one", "left two", "from the phone"].enumerated() {
                try await waitUntil { chat.replies.count > started + index && chat.session.isStreaming }
                #expect(chat.sent.last == text && chat.session.isUnattendedRun, "\(text)")
                chat.replies.end()
            }
            try await chat.settled()
            try await chat.busy()
            #expect(!chat.session.isUnattendedRun)
            chat.replies.endAll()
            try await chat.idle()
        }
    }

    enum Guard: String, CaseIterable, Sendable {
        case loading, compacting, localModel = "local_model", phoneRun, remoteReply
    }

    @Test("a chat that can't take a turn keeps the message and gets it once it can", arguments: Guard.allCases)
    func heldBack(kind: Guard) async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let session = chat.session
            chat.replies.endAll()
            switch kind {
            case .loading: session.isHydratingTranscript = true
            case .compacting: session.compactionState = .running(.preparing)
            case .localModel: session.refusesLocalBusySendForTesting = true
            case .phoneRun: RemoteSessionContinuation.beginPhoneRun(chat.id)
            case .remoteReply: session.showRemoteReply(.init(messageId: "m", deviceName: "Mac", text: "x"))
            }
            let answer = try await chat.post(UUID(), "later")
            #expect(answer.object["status"] as? String == "queued")
            let busy = kind == .phoneRun || kind == .remoteReply
            #expect(answer.object["queue_reason"] as? String == (busy ? "busy" : kind.rawValue))
            #expect(chat.sent.isEmpty)
            switch kind {
            case .loading: session.isHydratingTranscript = false
            case .compacting: session.compactionState = .idle
            case .localModel: session.refusesLocalBusySendForTesting = false
            case .phoneRun: RemoteSessionContinuation.endPhoneRun(chat.id)
            case .remoteReply: session.endRemoteReply()
            }
            HostTurnDelivery.nudge()
            try await chat.settled()
            #expect(chat.sent == ["later"])
        }
    }

    @Test("the model's own question is answered by the next message")
    func answersAQuestion() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            chat.session.awaitingClarify = ClarifyPayload(question: "which?")
            #expect(ChatReplies.current(in: chat.id) == nil)
            #expect(try await chat.post(UUID(), "the second").object["status"] as? String == "started")
            #expect(chat.session.awaitingClarify == nil)
            chat.replies.endAll()
            try await chat.settled()
        }
    }

    @Test("an interrupt cancels an open approval with the reply that asked")
    func interruptsAnApproval() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            var cancelled = false
            chat.session.promptQueue.enqueue(
                .clarify(
                    ClarifyPromptState(question: "ok?", options: [], onSubmit: { _ in }, onCancel: { cancelled = true })
                )
            )
            #expect(try await chat.post(UUID(), "a").object["queue_reason"] as? String == "question")
            let reply = try #require(ChatReplies.current(in: chat.id)?.id)
            let answer = try await chat.post(UUID(), "b", ["interrupt": ["reply_id": reply.uuidString]])
            #expect(answer.object["interrupted"] as? Bool == true)
            #expect(cancelled && chat.session.promptQueue.current == nil)
            chat.replies.endAll()
            try await chat.settled()
            #expect(chat.sent.last == "a\n\nb")
        }
    }

    @Test("a closed chat is run in the background")
    func closedChat() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            LiveChatSessionRegistry.shared._resetForTesting()
            let clients = [UUID(), UUID()]
            let first = try await chat.post(clients[0], "wake up")
            #expect(first.status == 202)
            try await chat.post(clients[1], "and this")
            // No model here, so the replies fail; the turns are what counts.
            try await waitUntil(timeout: .seconds(30)) { clients.allSatisfy { chat.status($0)?.isFinal == true } }
            try await chat.settled()
            let turns = try #require(ChatSessionStore.load(id: chat.id)).turns.filter { $0.role == .user }
            let text = turns.dropFirst().map(\.content).joined(separator: "\n\n")
            #expect(text == "wake up\n\nand this")
            try await waitUntil { BackgroundTaskManager.shared.backgroundTasks[chat.id]?.status.isActive != true }
            BackgroundTaskManager.shared.finalizeTask(chat.id)
        }
    }

    // MARK: - Files and limits

    private static let picture =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

    private func files(_ count: Int = 1) -> [String: Any] {
        let item = ["type": "document", "mime": "text/plain", "filename": "a.txt", "data": "aGVsbG8="]
        return ["osaurus_attachments": Array(repeating: item, count: count)]
    }

    @Test("attachments wait on disk, go in with their batch in order, and are erased")
    func attachments() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            let picture = ["type": "image", "mime": "image/png", "data": Self.picture]
            #expect(try await chat.post(UUID(), "one", files()).status == 202)
            #expect(try await chat.post(UUID(), "", ["osaurus_attachments": [picture]]).status == 202)
            let folder = ChatMessageStore.folder
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(names.filter { $0.contains(".files") }.count == 2)
            for name in names + [""] {
                let path = folder.appendingPathComponent(name).path
                let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
                #expect(mode == (name.isEmpty ? 0o700 : 0o600), "\(name)")
            }
            // Read back from disk, as after a relaunch.
            await chat.relaunch()
            chat.replies.endAll()
            try await chat.settled()
            let turn = try #require(chat.session.turns.last { $0.role == .user })
            #expect(turn.content == "one")
            #expect(turn.attachments.map(\.isImage) == [false, true])
            ChatMessageStore.shared.flushSync()
            let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(left.filter { $0.contains(".files") }.isEmpty)
        }
    }

    @Test("full queues and stores refuse instead of dropping")
    func limits() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            var records = (0 ..< ChatMessageQueue.maxQueued).map {
                record(chat, UUID(), "m\($0)", sequence: Int64($0 + 1))
            }
            // Loaded behind the queue's back; the chat's reply still runs.
            try await ChatMessageStore.shared.save(records, chat: chat.id)
            await chat.relaunch()
            try await waitUntil { ChatMessageQueue.shared.currentMessages(in: chat.id).count == records.count }
            let full = try await chat.post(UUID(), "one too many")
            #expect(full.status == 429 && full.code == "queue_full")

            // The queue must not save the old ones over these.
            await ChatMessageQueue.shared._reloadForTesting(empty: true)
            records = [record(chat, UUID(), "big", sequence: 1)]
            records[0].fileBytes = ChatMessageQueue.maxAttachmentBytes
            try await ChatMessageStore.shared.save(records, chat: chat.id)
            await chat.relaunch()
            let storage = try await chat.post(UUID(), "x", files())
            #expect(storage.status == 429 && storage.code == "attachment_storage_full")
            #expect(try await chat.post(UUID(), "no files").status == 202)

            let long = try await chat.post(UUID(), String(repeating: "é", count: 100_001))
            #expect(long.status == 413 && long.code == "message_too_long")
            #expect(try await chat.post(UUID(), "x", files(9)).code == "attachment_too_large")
            #expect(try await chat.post(UUID(), " \n").code == "invalid_request")
            #expect(try await chat.post(UUID(), "x", ["model": "no-such-model"]).code == "model_not_found")
        }
    }

    @Test("a message that can't be saved is refused and can be sent again")
    func storageFails() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let client = UUID()
            ChatMessageStore.shared.failsForTesting.withLock { $0 = true }
            defer { ChatMessageStore.shared.failsForTesting.withLock { $0 = false } }
            let failed = try await chat.post(client, "keep me")
            #expect(failed.status == 500 && failed.code == "storage_failed")
            #expect(chat.sent.isEmpty)
            ChatMessageStore.shared.failsForTesting.withLock { $0 = false }
            #expect(try await chat.post(client, "keep me").object["duplicate"] as? Bool == false)
            chat.replies.endAll()
            try await chat.settled()
            #expect(chat.sent == ["keep me"])
        }
    }

    @Test("taking a message back that can't be saved says so, and the message still goes")
    func deleteFails() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let client = UUID()
            try await chat.busy()
            try await chat.post(client, "still here", files())
            ChatMessageStore.shared.failsForTesting.withLock { $0 = true }
            defer { ChatMessageStore.shared.failsForTesting.withLock { $0 = false } }
            let failed = await chat.delete(client)
            #expect(failed.status == 500 && failed.code == "storage_failed")
            ChatMessageStore.shared.failsForTesting.withLock { $0 = false }
            #expect(await chat.message(client)?["status"] as? String == "queued")
            chat.replies.endAll()
            try await chat.settled()
            #expect(chat.sent.last == "still here")
            #expect(chat.session.turns.last { $0.role == .user }?.attachments.count == 1)
        }
    }

    @Test("deleting the chat erases its messages")
    func chatDeleted() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            try await chat.post(UUID(), "secret plans", files())
            chat.session.stop()
            ChatSessionsManager.shared.delete(id: chat.id)
            #expect(try await chat.post(UUID(), "hello?").code == "chat_not_found")
            ChatMessageStore.shared.flushSync()
            let left = try FileManager.default.contentsOfDirectory(atPath: ChatMessageStore.folder.path)
            #expect(left.isEmpty, "\(left)")
        }
    }

    // MARK: - Replying

    @Test("a reply is seen, named and stopped wherever it began")
    func replyingEverywhere() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            @MainActor func row() -> [String: Any] { ChatReplies.Listing.current().fields(for: chat.id) }
            #expect(row()["replying"] as? Bool == false && row()["reply_id"] is NSNull)
            try await chat.busy()
            let typed = try #require(ChatReplies.current(in: chat.id)?.id)
            #expect(row()["replying"] as? Bool == true && row()["reply_id"] as? String == typed.uuidString)
            chat.replies.end()
            try await chat.idle()
            #expect(row()["replying"] as? Bool == false)

            // The phone's `/run`: its own reply, stopped through its control.
            let control = DetachedPhoneRun(id: "r")
            let stops = LockedCount()
            control.onStop { stops.add() }
            RemoteSessionContinuation.beginPhoneRun(chat.id, control: control)
            let run = try #require(ChatReplies.current(in: chat.id)?.id)
            #expect(run != typed)
            #expect(ChatReplies.stop(in: chat.id, replyId: typed).stale && stops.value == 0)
            #expect(ChatReplies.stop(in: chat.id, replyId: run).stopped && stops.value == 1)
            RemoteSessionContinuation.endPhoneRun(chat.id)
            #expect(row()["replying"] as? Bool == false)

            // Another device's reply can't be stopped from here.
            chat.session.showRemoteReply(.init(messageId: "m", deviceName: "Mac", text: "x"))
            #expect(row()["replying"] as? Bool == true && row()["reply_id"] is NSNull)
            #expect(!ChatReplies.stop(in: chat.id).stopped)
            chat.session.endRemoteReply()
        }
    }

    @Test("a dispatched reply keeps its id from before it starts and is stopped")
    func dispatchedReply() async throws {
        try await PhoneChat.run {
            // The built-in agent is refused by dispatches.
            let agent = Agent(name: "Dispatch test", autonomousExec: AutonomousExecConfig(enabled: false))
            AgentManager.shared.add(agent)
            let chat = PhoneChat(agent: agent.id)
            try await waitUntil { ChatSessionStore.load(id: chat.id) != nil }
            let request = DispatchSessionContinuation.request(
                prompt: "dispatched",
                agentId: agent.id,
                sessionId: chat.id,
                externalSurface: false,
                attachments: []
            )
            #expect(await BackgroundTaskManager.shared.dispatchChat(request) != nil)
            let id = try #require(ChatReplies.current(in: chat.id)?.id)
            try await waitUntil { chat.replies.count == 1 && chat.session.isStreaming }
            #expect(ChatReplies.current(in: chat.id)?.id == id)
            let waiting = UUID()
            try await chat.post(waiting, "next")
            #expect(ChatReplies.stop(in: chat.id, replyId: id).stopped)
            try await waitUntil { chat.status(waiting) == .running }
            chat.replies.endAll()
            try await chat.settled()
            #expect(chat.sent == ["dispatched", "next"])
            BackgroundTaskManager.shared.finalizeTask(chat.id)
            _ = await AgentManager.shared.delete(id: agent.id)
        }
    }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

@Suite("ChatMessages batches")
struct ChatMessagesBatchTests {
    private func message(
        _ text: String = "x",
        model: String? = nil,
        reasoning: String? = nil,
        files: Int = 0,
        pictures: Int = 0,
        bytes: Int = 0
    ) -> ChatMessageRecord {
        ChatMessageRecord(
            clientId: UUID(),
            id: UUID(),
            sequence: 0,
            digest: "",
            text: text,
            model: model,
            reasoning: reasoning,
            attachmentCount: files,
            pictureCount: pictures,
            attachmentBytes: bytes,
            createdAt: Date()
        )
    }

    private func sizes(_ queued: [ChatMessageRecord]) -> [Int] {
        var (rest, sizes) = (queued, [Int]())
        while !rest.isEmpty {
            let batch = ChatMessageBatch.next(of: rest)
            sizes.append(batch.count)
            rest.removeFirst(batch.count)
        }
        return sizes
    }

    @Test func splitsWhereASingleTurnCannotHoldThem() {
        #expect(sizes([]) == [])
        #expect(sizes([message(), message(), message()]) == [3])
        #expect(sizes([message(), message(model: "a"), message(model: "a"), message(model: "b")]) == [1, 2, 1])
        #expect(sizes([message(reasoning: "high"), message(), message()]) == [1, 2])
        #expect(sizes([message(), message(" /compact"), message(), message()]) == [1, 1, 2])
        #expect(sizes([message(files: 5), message(files: 3), message(files: 1)]) == [2, 1])
        #expect(sizes([message(files: 3, pictures: 3), message(files: 2, pictures: 2), message()]) == [1, 2])
        #expect(sizes([message(files: 1, bytes: 5 << 20), message(files: 1, bytes: 3 << 20)]) == [1, 1])
    }

    @Test func countsTheBlankLinesAsText() {
        let half = String(repeating: "a", count: ChatMessageBatch.maxTextBytes / 2)
        #expect(sizes([message(half), message(half)]) == [1, 1])
        let fits = [message(half), message(String(half.dropLast(2)))]
        #expect(sizes(fits) == [2])
        #expect(ChatMessageBatch.text(of: fits).utf8.count == ChatMessageBatch.maxTextBytes)
        #expect(sizes([message(half + half), message("", files: 1)]) == [2])
    }

    @Test func joinsTextsOnly() {
        #expect(ChatMessageBatch.text(of: [message(" a\n"), message("", files: 1), message("b")]) == "a\n\nb")
    }

    @Test func turnSaysWhichMessagesItHolds() throws {
        var turn = ChatTurnData(role: .user, content: "a")
        turn.phoneMessageIds = [UUID(), UUID()]
        let encoded = try SyncConversationMapper.encode(turn: turn, toolName: nil)
        let object = try #require(SyncConversationMapper.parseObject(encoded.appData))
        #expect((object["phoneMessageIds"] as? [String])?.count == 2)
        #expect(!encoded.content.contains(turn.phoneMessageIds![1].uuidString))
        #expect(turn.holds(phoneMessage: turn.phoneMessageIds![1]) && turn.holds(phoneMessage: turn.id))
        #expect(!turn.holds(phoneMessage: UUID()))
    }
}

/// The conversation store, not finding any chat for a while, or refusing to
/// delete turns.
final class LateStore: ConversationStore, @unchecked Sendable {
    let refusesRemovals = OSAllocatedUnfairLock(initialState: false)
    let misses = OSAllocatedUnfairLock(initialState: 0)
    private let store: any ConversationStore
    init(_ store: any ConversationStore) { self.store = store }

    func loadSession(id: UUID) -> ChatSessionData? {
        let isMiss = misses.withLock { left in
            guard left > 0 else { return false }
            if left != .max { left -= 1 }
            return true
        }
        return isMiss ? nil : store.loadSession(id: id)
    }
    func loadAllMetadata() -> [ChatSessionData] { misses.withLock { $0 } == .max ? [] : store.loadAllMetadata() }

    func open() throws { try store.open() }
    var isOpenNonBlocking: Bool { store.isOpenNonBlocking }
    func saveSession(_ session: ChatSessionData) throws { try store.saveSession(session) }
    func saveSessionAsync(
        _ session: ChatSessionData,
        onSaved: (@Sendable () -> Void)?,
        onDropped: (@Sendable (ChatSessionData) -> Void)?
    ) { store.saveSessionAsync(session, onSaved: onSaved, onDropped: onDropped) }
    func retrySessionSaveAsync(
        _ session: ChatSessionData,
        onSaved: (@Sendable () -> Void)?,
        onDropped: (@Sendable (ChatSessionData) -> Void)?
    ) { store.retrySessionSaveAsync(session, onSaved: onSaved, onDropped: onDropped) }
    func updateSessionTitleAsync(id: UUID, title: String, updatedAt: Date?) {
        store.updateSessionTitleAsync(id: id, title: title, updatedAt: updatedAt)
    }
    func updateSessionProjectAsync(id: UUID, projectId: UUID?) {
        store.updateSessionProjectAsync(id: id, projectId: projectId)
    }
    func clearProjectAsync(projectId: UUID) { store.clearProjectAsync(projectId: projectId) }
    func updateSessionArchivedAsync(id: UUID, archived: Bool) {
        store.updateSessionArchivedAsync(id: id, archived: archived)
    }
    func updateSessionPinnedAsync(id: UUID, pinned: Bool) { store.updateSessionPinnedAsync(id: id, pinned: pinned) }
    func updateSessionModelAsync(id: UUID, model: String) { store.updateSessionModelAsync(id: id, model: model) }
    func loadMetadata(forAgent agentId: UUID?, source: SessionSource?) -> [ChatSessionData] {
        store.loadMetadata(forAgent: agentId, source: source)
    }
    func loadMetadata(ids: [UUID]) -> [ChatSessionData] {
        misses.withLock { $0 } == .max ? [] : store.loadMetadata(ids: ids)
    }
    func turnCounts(forAgent agentId: UUID?) -> [UUID: Int] { store.turnCounts(forAgent: agentId) }
    func sessionIds(withContentContaining text: String) -> Set<UUID> { store.sessionIds(withContentContaining: text) }
    func findSession(source: SessionSource, externalKey: String, agentId: UUID?) -> ChatSessionData? {
        store.findSession(source: source, externalKey: externalKey, agentId: agentId)
    }
    func findSession(pluginId: String, externalKey: String, agentId: UUID?) -> ChatSessionData? {
        store.findSession(pluginId: pluginId, externalKey: externalKey, agentId: agentId)
    }
    func removeTurns(_ ids: Set<UUID>, fromSession id: UUID, shown: Set<UUID>) throws -> TurnRemoval {
        if refusesRemovals.withLock({ $0 }) { throw SyncConversationStoreError.notOpen }
        return try store.removeTurns(ids, fromSession: id, shown: shown)
    }
    func unusedAttachmentFiles(among hashes: Set<String>) -> Set<String> { store.unusedAttachmentFiles(among: hashes) }
    func deleteSession(id: UUID) throws { try store.deleteSession(id: id) }
    func deleteSessionsAsync(
        ids: [UUID],
        onDropped: (@Sendable ([UUID]) -> Void)?,
        completion: (@Sendable () -> Void)?
    ) { store.deleteSessionsAsync(ids: ids, onDropped: onDropped, completion: completion) }
}
