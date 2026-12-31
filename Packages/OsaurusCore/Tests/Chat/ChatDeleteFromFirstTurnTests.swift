//
//  ChatDeleteFromFirstTurnTests.swift
//  OsaurusCoreTests
//
//  Deleting a chat's messages from its first one on. A save of a chat with
//  no turns only writes its metadata, so the messages came back when the
//  chat was opened again.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct ChatDeleteFromFirstTurnTests {
    private static func stored(_ id: UUID) -> [String] {
        SyncConversationStore.shared.invalidateCaches()
        return SyncConversationStore.shared.loadSession(id: id)?.turns.map(\.content) ?? ["no chat"]
    }

    /// Runs `body` with a saved chat of four turns, open in `ChatSession`.
    private func withOpenChat(
        pinned: Bool = false,
        projectId: UUID? = nil,
        _ body: @MainActor @Sendable (ChatSession, ChatSessionData, SyncCore) async throws -> Void
    ) async throws {
        try await ChatHistoryTestStorage.run {
            let core = try SyncService.shared.open()
            let turns = (0 ..< 4).map { ChatTurnData(role: $0 % 2 == 0 ? .user : .assistant, content: "zebra\($0)") }
            var data = ChatSessionData(title: "Trip plan", turns: turns, projectId: projectId)
            data.pinned = pinned
            try SyncConversationStore.shared.saveSession(data)
            ChatSessionsManager.shared.refresh()
            // What another suite left queued would come back in a new chat.
            ChatDraftStore.shared.removeAll()
            HostContinuationInbox.shared._reloadForTesting(empty: true)
            ChatRelayService.shared._reloadForTesting(empty: true)
            defer {
                HostContinuationInbox.Store.flushSync(timeout: 5)
                ChatRelayStore.flushSync(timeout: 5)
                HostContinuationInbox.shared._reloadForTesting(empty: true)
                ChatRelayService.shared._reloadForTesting(empty: true)
                LiveChatSessionRegistry.shared._resetForTesting()
            }
            let live = ChatSession()
            live.forceChatEngineRouteForTests = true
            live.chatEngineFactory = { _ in MockChatEngine() }
            live.load(from: try #require(ChatSessionStore.load(id: data.id)))
            LiveChatSessionRegistry.shared.register(live, id: data.id)
            try await body(live, data, core)
        }
    }

    /// A turn another device adds that no window here has shown yet.
    private func addFromElsewhere(_ text: String, to id: UUID, _ core: SyncCore) throws {
        let scope = try #require(SyncConversationStore.shared.scope(forSession: id))
        var message = OutgoingMessage.text(text)
        let turn = #"{"v":1,"id":"\#(UUID().uuidString.lowercased())","role":"user"}"#
        message.appData = [AppDataWrite(namespace: SyncConversationMapper.turnNamespace, bytes: Data(turn.utf8))]
        _ = try core.sendMessage(scope: scope, message: message)
    }

    @Test func deletingFromTheFirstTurnRemovesTheStoredTurns() async throws {
        try await withOpenChat { live, data, _ in
            #expect(live.deleteTurn(id: data.turns[0].id) == .done)
            #expect(live.turns.isEmpty)
            #expect(Self.stored(data.id) == [])
            #expect(SyncConversationStore.shared.sessionIds(withContentContaining: "zebra1").isEmpty)
            #expect(ChatSessionsManager.shared.session(for: data.id)?.title == "Trip plan", "only its turns went")
        }
    }

    @Test func removingTheOnlyExchangeRemovesTheStoredTurns() async throws {
        try await withOpenChat { live, data, _ in
            live.deleteTurn(id: data.turns[2].id)
            live.removeExchange(anchoredAt: data.turns[1].id)
            #expect(live.turns.isEmpty)
            #expect(Self.stored(data.id) == [])
        }
    }

    /// Regenerate has nothing to answer when the reply is the first turn: it
    /// used to empty the window, and the next message then replaced the chat.
    @Test func regeneratingAReplyWithNoPromptKeepsTheChat() async throws {
        try await withOpenChat { live, data, _ in
            live.removeTurn(id: data.turns[0].id)
            live.regenerate(turnId: data.turns[1].id)
            #expect(live.turns.map(\.content) == ["zebra1", "zebra2", "zebra3"])
            #expect(Self.stored(data.id) == ["zebra1", "zebra2", "zebra3"])
        }
    }

    /// A turn another device added meanwhile isn't deleted: the chat isn't
    /// empty, and the window shows what is left.
    @Test func aTurnAnotherDeviceAddedStays() async throws {
        try await withOpenChat { live, data, core in
            try addFromElsewhere("from the phone", to: data.id, core)
            #expect(live.deleteTurn(id: data.turns[0].id) == .done)
            #expect(live.turns.map(\.content) == ["from the phone"])
            #expect(Self.stored(data.id) == ["from the phone"])
        }
    }

    /// The same with messages kept, when something else (memory, context
    /// usage) read the chat before this window could show the turn.
    @Test func aPartialDeleteKeepsATurnTheWindowNeverShowed() async throws {
        try await withOpenChat { live, data, core in
            try addFromElsewhere("from the phone", to: data.id, core)
            SyncConversationStore.shared.invalidate(sessionId: data.id)
            #expect(SyncConversationStore.shared.loadSession(id: data.id)?.turns.count == 5)
            live.deleteTurn(id: data.turns[1].id)
            live.turns.append(ChatTurn(role: .user, content: "next"))
            live.save()
            #expect(Self.stored(data.id) == ["zebra0", "from the phone", "next"])
        }
    }

    /// Just after the store reopened it has no record of what was shown. A
    /// turn from elsewhere stays, and so does one not saved yet.
    @Test func aPartialDeleteAfterTheStoreReopenedKeepsBothSidesTurns() async throws {
        try await withOpenChat { live, data, core in
            try addFromElsewhere("from the phone", to: data.id, core)
            live.turns.append(ChatTurn(role: .user, content: "not saved yet"))
            SyncConversationStore.shared.invalidateCaches()
            #expect(live.removeTurn(id: data.turns[1].id) == .done)
            let expected: Set = ["zebra0", "zebra2", "zebra3", "from the phone", "not saved yet"]
            #expect(Set(Self.stored(data.id)) == expected)
        }
    }

    /// The store deletes the turns it is given and no others.
    @Test func removesOnlyTheNamedTurns() async throws {
        try await withOpenChat { _, data, _ in
            let other = ChatSessionData(title: "Other", turns: [ChatTurnData(role: .user, content: "other")])
            let store = SyncConversationStore.shared
            try store.saveSession(other)
            #expect(try store.removeTurns([], fromSession: data.id, shown: []).left == 4)
            #expect(try store.removeTurns([UUID(), other.turns[0].id], fromSession: data.id, shown: []).left == 4)
            #expect(
                try store.removeTurns([data.turns[0].id, data.turns[2].id], fromSession: data.id, shown: []).left == 2
            )
            #expect(Self.stored(data.id) == ["zebra1", "zebra3"])
            #expect(Self.stored(other.id) == ["other"])
        }
    }

    /// Both guards stay: a copy without turns, as chat lists carry, never
    /// deletes the transcript.
    @Test func savingACopyWithoutTurnsKeepsTheTranscript() async throws {
        try await withOpenChat { live, data, _ in
            var row = try #require(ChatSessionsManager.shared.session(for: data.id))
            #expect(row.turns.isEmpty)
            row.title = "Renamed"
            try SyncConversationStore.shared.saveSession(row)
            live.turns = []
            live.save()
            #expect(Self.stored(data.id).count == 4)
        }
    }

    @Test func aRefusedDeleteKeepsTheTurnsShown() async throws {
        try await withOpenChat { live, data, _ in
            let store = LateStore(ConversationStores.current)
            store.refusesRemovals.withLock { $0 = true }
            let previous = ConversationStores._setForTesting(store)
            defer { ConversationStores._setForTesting(previous) }
            #expect(live.deleteTurn(id: data.turns[0].id) == .failed)
            #expect(live.turns.count == 4)
            #expect(Self.stored(data.id).count == 4)
            store.refusesRemovals.withLock { $0 = false }
            #expect(live.deleteTurn(id: data.turns[0].id) == .done, "and can be tried again")
            #expect(Self.stored(data.id) == [])
        }
    }

    /// A save still waiting to be retried doesn't bring the turns back.
    @Test func aWaitingSaveDoesNotBringTheTurnsBack() async throws {
        try await withOpenChat { live, data, _ in
            ChatSessionStore._enqueuePendingSaveForTesting(data)
            ChatPersistenceStatus.shared.unsaved.insert(data.id)
            #expect(live.deleteTurn(id: data.turns[0].id) == .done)
            ChatSessionStore.retryUnsaved()
            ChatSessionStore.flushPendingSaves()
            #expect(Self.stored(data.id) == [])
        }
    }

    /// Saving the turns again puts them back, as undoing any other delete does.
    @Test func turnsPutBackAreStoredAgain() async throws {
        try await withOpenChat { live, data, _ in
            live.deleteTurn(id: data.turns[0].id)
            live.turns = data.turns.map { ChatTurn(from: $0) }
            live.save()
            // Not `stored`: dropping the caches would hide a refused save.
            let saved = SyncConversationStore.shared.loadSession(id: data.id)
            #expect(saved?.turns.map(\.id) == data.turns.map(\.id))
        }
    }

    @Test func aNewMessageAfterTheDeleteIsTheOnlyOne() async throws {
        try await withOpenChat { live, data, _ in
            live.deleteTurn(id: data.turns[0].id)
            live.turns = [ChatTurn(role: .user, content: "fresh")]
            live.save()
            #expect(SyncConversationStore.shared.loadSession(id: data.id)?.turns.map(\.content) == ["fresh"])
            #expect(Self.stored(data.id) == ["fresh"])
        }
    }

    /// Images and what this Mac keeps beside the turns: gone for the deleted
    /// turn, kept for the other.
    @Test func whatBelongsToAKeptTurnStays() async throws {
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            let store = SyncConversationStore.shared
            let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])
            let turns = ["a", "b"].map { ChatTurnData(role: .user, content: $0, attachments: [.image(png)]) }
            let data = ChatSessionData(title: "Photos", turns: turns)
            try store.saveSession(data)
            for turn in turns { SyncLocalSessionStore.saveHostPaths(["p": "x"], forTurn: turn.id, session: data.id) }
            #expect(try store.removeTurns([turns[0].id], fromSession: data.id, shown: []).left == 1)
            let local = try #require(SyncLocalSessionStore.load(data.id))
            #expect(local.hostPathsObject(forTurn: turns[0].id) == nil)
            #expect(local.hostPathsObject(forTurn: turns[1].id) != nil)
            store.invalidateCaches()
            let left = try #require(store.loadSession(id: data.id)?.turns.first)
            #expect(left.id == turns[1].id)
            #expect(left.attachments.first?.loadImageData() == png)
        }
    }

    /// Editing the first message saves the cut chat before the reply starts:
    /// one that can't start puts every turn back.
    @Test func aCancelledEditOfTheFirstMessagePutsTheChatBack() async throws {
        try await withOpenChat { live, data, _ in
            live.isStreaming = true
            defer { live.isStreaming = false }
            live.editAndRegenerate(turnId: data.turns[0].id, newContent: "edited")
            #expect(live.turns.map(\.content) == data.turns.map(\.content))
            let saved = SyncConversationStore.shared.loadSession(id: data.id)
            #expect(saved?.turns.map(\.content) == data.turns.map(\.content))
        }
    }

    // MARK: - Files

    private enum Holder: CaseIterable { case none, otherTurn, otherChat, toolResult, composer }

    /// A deleted photo's cached file goes, unless anything else names it.
    @Test(arguments: Holder.allCases)
    private func aDeletedPhotosFileGoesUnlessUsedElsewhere(holder: Holder) async throws {
        try await withOpenChat { live, _, _ in
            var ledger = SyncLegacyImporter.Ledger.load()
            ledger.finish()
            let store = SyncConversationStore.shared
            let photo = Attachment.image(Data(repeating: 7, count: 20_000))
            let hash = AttachmentBlobStore.contentHash(Data(repeating: 7, count: 20_000))
            var turns = [ChatTurnData(role: .user, content: "photo", attachments: [photo])]
            if holder == .otherTurn {
                turns.insert(ChatTurnData(role: .user, content: "same", attachments: [photo]), at: 0)
            }
            let chat = ChatSessionData(title: "Photos", turns: turns)
            try store.saveSession(chat)
            if holder == .otherChat {
                try store.saveSession(
                    ChatSessionData(
                        title: "Other",
                        turns: [
                            ChatTurnData(role: .user, content: "same", attachments: [photo])
                        ]
                    )
                )
            }
            if holder == .toolResult {
                let long = String(repeating: "x", count: 300_000) + hash
                try store.saveSession(
                    ChatSessionData(
                        title: "Tool",
                        turns: [
                            ChatTurnData(role: .assistant, content: "", toolResults: ["call": long])
                        ]
                    )
                )
            }
            _ = AttachmentBlobStore.spillIfNeeded([photo])
            if holder == .composer {
                live.pendingAttachments = [Attachment(kind: .imageRef(hash: hash, byteCount: 20_000))]
            }
            _ = try ChatSessionStore.removeTurns([turns.last!.id], from: chat.id, deletesFiles: true)
            await ChatSessionStore.fileCleanup?.value
            #expect(AttachmentBlobStore.exists(hash) == (holder != .none))
        }
    }

    // MARK: - The chat stays

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0 ..< 1500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    @Test func anEmptiedChatKeepsItsTitlePinAndProject() async throws {
        let project = UUID()
        try await withOpenChat(pinned: true, projectId: project) { live, data, _ in
            live.deleteByOwner(data.turns[0].id, ChatSession.deleteTurn)
            #expect(live.sessionId == data.id)
            #expect(live.turns.isEmpty)
            #expect(Self.stored(data.id) == [])
            let chat = try #require(SyncConversationStore.shared.loadMetadata(ids: [data.id]).first)
            #expect(chat.title == "Trip plan" && chat.pinned && chat.projectId == project)
            #expect(ChatSessionStore.loadAll().contains { $0.id == data.id })
        }
    }

    /// The phone's question and its answer are stored only when its run ends.
    @Test func aPhoneRunUnderWayLandsInTheEmptiedChat() async throws {
        try await withOpenChat { live, data, _ in
            RemoteSessionContinuation.beginPhoneRun(data.id)
            live.deleteByOwner(data.turns[0].id, ChatSession.deleteTurn)
            await RemoteSessionContinuation.append(
                [ChatMessage(role: "user", content: "asked"), ChatMessage(role: "assistant", content: "answered")],
                to: data.id,
                model: nil
            )
            RemoteSessionContinuation.endPhoneRun(data.id)
            #expect(Self.stored(data.id) == ["asked", "answered"])
        }
    }

    @Test func aWaitingRelayMessageStillReachesTheEmptiedChat() async throws {
        try await withOpenChat { live, data, _ in
            live.isHydratingTranscript = true
            _ = try ChatRelayService.shared.send(
                fromChatId: RelayTestSender.make(),
                fromTitle: "Sender",
                toChatId: data.id,
                body: "relayed",
                inReplyTo: nil,
                replyNeeded: false
            )
            #expect(ChatRelayService.shared.waitingCount(for: data.id) == 1)
            live.deleteByOwner(data.turns[0].id, ChatSession.deleteTurn)
            live.isHydratingTranscript = false
            ChatRelayService.shared.retry()
            try await waitUntil { live.turns.contains { $0.content.contains("relayed") } && !live.isStreaming }
            #expect(Self.stored(data.id).contains { $0.contains("relayed") })
        }
    }

    @Test func aBackgroundResultStillReachesTheEmptiedChat() async throws {
        try await withOpenChat { live, data, _ in
            live.isHydratingTranscript = true
            #expect(HostContinuationInbox.shared.add(text: "result", sessionId: data.id, agentId: nil))
            live.deleteByOwner(data.turns[0].id, ChatSession.deleteTurn)
            live.isHydratingTranscript = false
            try await waitUntil { live.turns.contains { $0.content == "result" } && !live.isStreaming }
            #expect(Self.stored(data.id).contains("result"))
        }
    }

    /// Between the delete and anything after it: a message that comes then
    /// finds its conversation still there.
    @Test func aSyncMessageRightAfterTheDeleteIsKept() async throws {
        try await withOpenChat { live, data, core in
            let scope = try #require(SyncConversationStore.shared.scope(forSession: data.id))
            live.deleteByOwner(data.turns[0].id, ChatSession.deleteTurn)
            _ = try core.sendMessage(scope: scope, message: .text("just in time"))
            #expect(Self.stored(data.id) == ["just in time"])
        }
    }

    @Test func aQueuedMessageStaysInTheEmptiedChat() async throws {
        try await withOpenChat { live, data, _ in
            live.enqueueSend("next", attachments: [])
            live.deleteByOwner(data.turns[0].id, ChatSession.deleteTurn)
            #expect(live.sessionId == data.id)
            #expect(live.queuedSends.map(\.text) == ["next"])
        }
    }

    /// Claude Code keeps its own copy of the conversation, by session id.
    @Test func anEmptiedClaudeCodeChatStartsANewSession() async throws {
        try await withOpenChat { live, data, _ in
            let config = try HarnessFixtures.temporaryDirectory("claude-sessions")
            defer { try? FileManager.default.removeItem(at: config) }
            let project = config.appendingPathComponent("projects/p")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            let old = data.id.uuidString.lowercased()
            try Data().write(to: project.appendingPathComponent("\(old).jsonl"))
            var runtime = HarnessRuntime.builtInClaudeCode
            runtime.environment["CLAUDE_CONFIG_DIR"] = config.path
            runtime.executable = config.appendingPathComponent("no-claude").path
            func launch() async throws -> (session: [String], print: HarnessLaunchContext.Fingerprint) {
                let context = try await HarnessTurnDriver.launchContext(
                    runtime: runtime,
                    chatId: data.id,
                    agentId: Agent.defaultId,
                    folderRoot: nil
                )
                let plan = try ClaudeCodeHarnessAdapter(runtime: runtime).launchPlan(context: context, token: nil)
                for url in plan.temporaryFiles { try? FileManager.default.removeItem(at: url) }
                let args = plan.spec.arguments
                let flag = try #require(args.firstIndex { $0 == "--resume" || $0 == "--session-id" })
                return (Array(args[flag ... flag + 1]), context.fingerprint)
            }
            live.deleteTurn(id: data.turns[2].id)
            let before = try await launch()
            #expect(before.session == ["--resume", old], "a partial delete resumes")

            live.deleteByOwner(data.turns[0].id, ChatSession.deleteTurn)
            let after = try await launch()
            #expect(after.session[0] == "--session-id" && after.session[1] != old)
            #expect(after.print != before.print, "a process still running is replaced")
            #expect(try await launch().session == after.session, "the same new session from then on")

            ChatSessionsManager.shared.delete(id: data.id)
            #expect(ClaudeCodeSessionIdStore.shared.sessionId(chatId: data.id) == nil)
        }
    }

    @Test func anotherWindowDoesNotPutTheTurnsBack() async throws {
        try await withOpenChat { live, data, _ in
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId, sessionData: data)
            await ChatWindowManager.shared.withRegisteredWindowStateForTesting(window) {
                #expect(window.session !== live && window.session.turns.count == 4)
                live.deleteByOwner(data.turns[2].id, ChatSession.deleteTurn)
                #expect(window.session.turns.count == 2)
                window.session.save()
                #expect(SyncConversationStore.shared.loadSession(id: data.id)?.turns.count == 2)
                window.cleanup()
            }
        }
    }

    // MARK: - A first message called off

    private func sendAndCallOff(_ live: ChatSession) async throws {
        live.chatEngineFactory = { _ in CalledOffChatEngine() }
        live.send("never mind")
        try await waitUntil { !live.isStreaming && live.input == "never mind" }
    }

    @Test(arguments: [false, true])
    func callingOffTheFirstMessageKeepsAnEmptiedChat(isStillNamed: Bool) async throws {
        try await withOpenChat(pinned: true) { live, data, core in
            live.deleteByOwner(data.turns[0].id, ChatSession.deleteTurn)
            if !isStillNamed { live.title = "New Chat" }
            try await sendAndCallOff(live)
            #expect(live.sessionId == data.id)
            #expect(live.turns.isEmpty)
            #expect(Self.stored(data.id) == [], "the message is back in the composer only")
            let chat = try #require(SyncConversationStore.shared.loadMetadata(ids: [data.id]).first)
            #expect(chat.title == (isStillNamed ? "Trip plan" : "New Chat") && chat.pinned)
        }
    }

    /// Made elsewhere (`chat_create`, the phone) and never written to: its
    /// address must keep working.
    @Test func callingOffTheFirstMessageKeepsAChatMadeEmpty() async throws {
        try await withOpenChat { live, _, _ in
            let id = ChatSessionsManager.shared.createNew(title: "Helper")
            live.load(from: try #require(ChatSessionStore.load(id: id)))
            try await sendAndCallOff(live)
            #expect(live.sessionId == id)
            #expect(ChatSessionsManager.shared.session(for: id)?.title == "Helper")
        }
    }

    /// The chat is only this send's, but something came for it meanwhile.
    @Test func callingOffTheFirstMessageKeepsAChatAPhoneRunWritesTo() async throws {
        try await withOpenChat { live, _, _ in
            live.reset()
            let id = try #require(live.ensurePrivacyScopeId().flatMap(UUID.init(uuidString:)))
            live.chatEngineFactory = { _ in CalledOffChatEngine(delayMs: 200) }
            live.send("never mind")
            try await waitUntil { live.isStreaming }
            RemoteSessionContinuation.beginPhoneRun(id)
            defer { RemoteSessionContinuation.endPhoneRun(id) }
            try await waitUntil { !live.isStreaming && live.input == "never mind" }
            #expect(live.sessionId == id)
            #expect(Self.stored(id) == [])
        }
    }

    /// An ordinary called-off first message leaves no empty chat behind.
    @Test func callingOffTheFirstMessageOfANewChatLeavesNoChat() async throws {
        try await withOpenChat { live, data, _ in
            live.reset()
            try await sendAndCallOff(live)
            #expect(live.sessionId == nil)
            #expect(ChatSessionStore.loadAll().map(\.id) == [data.id])
        }
    }
}

/// Ends as a dismissed privacy review does, before any output.
private struct CalledOffChatEngine: ChatEngineProtocol {
    var delayMs = 0

    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        let delayMs = delayMs
        return AsyncThrowingStream { continuation in
            Task {
                try? await Task.sleep(for: .milliseconds(delayMs))
                continuation.finish(throwing: CancellationError())
            }
        }
    }

    func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw CancellationError()
    }
}
