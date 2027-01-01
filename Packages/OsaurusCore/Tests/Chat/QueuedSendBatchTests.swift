//
//  QueuedSendBatchTests.swift
//  osaurusTests
//
//  Messages typed while a chat is busy go in together, as one turn, where
//  that changes nothing about them, and none is lost or sent twice.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Queued messages that go together")
struct QueuedSendBatchRuleTests {
    private func batch(_ waiting: [QueuedSend]) -> [String] { QueuedSend.nextBatch(of: waiting).map(\.text) }
    private func send(_ text: String, _ attachments: [OsaurusCore.Attachment] = []) -> QueuedSend {
        QueuedSend(text: text, attachments: attachments)
    }

    @Test("all that wait, in order, with a blank line between the texts")
    func joins() {
        let picture = OsaurusCore.Attachment(kind: .image(Data([1])))
        let waiting = [send("one"), send("", [picture]), send("three")]
        #expect(QueuedSend.nextBatch(of: waiting) == waiting)
        #expect(QueuedSend.text(of: waiting) == "one\n\nthree")
        #expect(QueuedSend.nextBatch(of: []).isEmpty)
    }

    @Test("a command goes alone, wherever it stands")
    func commands() {
        #expect(batch([send("one"), send("/compact"), send("three")]) == ["one"])
        #expect(batch([send("/compact"), send("three")]) == ["/compact"])
        #expect(batch([send("one"), send(" /compact")]) == ["one"])
        #expect(batch([send("one"), send("a/b")]) == ["one", "a/b"])
    }

    @Test("a picked skill is only for its own message")
    func skills() {
        var skilled = send("skilled")
        skilled.oneOffSkillId = UUID()
        #expect(batch([send("one"), skilled]) == ["one"])
        #expect(batch([skilled, send("one")]) == ["skilled"])
        // The same skill twice is still two.
        #expect(batch([skilled, skilled]) == ["skilled"])
    }

    @Test("other generation settings or one-turn overrides end the turn")
    func controls() {
        let plain = ChatTurnGenerationControls.capture(activeModelOptions: [:])
        var warm = plain
        warm.overrides = ChatTurnOverrides(temperature: 1)
        let thinks = ChatTurnGenerationControls.capture(activeModelOptions: ["disableThinking": .bool(false)])
        func send(_ controls: ChatTurnGenerationControls?) -> QueuedSend {
            QueuedSend(text: "x", attachments: [], generationControls: controls)
        }
        for other in [warm, thinks, nil] {
            #expect(batch([send(plain), send(other)]).count == 1)
            #expect(batch([send(other), send(plain)]).count == 1)
            #expect(batch([send(other), send(other)]).count == 2)
        }
    }

    @Test("another inference source or task intent ends the turn")
    func origins() {
        var evaluation = send("x")
        evaluation.inferenceSourceOverride = .evaluation
        var host = send("x")
        host.taskIntent = .hostContinuation
        for other in [evaluation, host] {
            #expect(batch([send("one"), other]) == ["one"])
            #expect(batch([other, send("one")]) == ["x"])
            #expect(batch([other, other]).count == 2)
        }
    }

    @Test("one that goes unattended isn't joined with one that doesn't")
    func unattended() {
        var unattended = send("left here")
        unattended.isUnattended = true
        #expect(batch([unattended, send("typed now")]) == ["left here"])
        #expect(batch([send("typed now"), unattended]) == ["typed now"])
        #expect(batch([unattended, unattended]).count == 2)
    }

    @Test("a turn stays within what one message may carry, and one message always goes")
    func limits() {
        let half = String(repeating: "x", count: ChatMessageBatch.maxTextBytes / 2)
        #expect(batch([send(half), send(half)]).count == 1)
        #expect(batch([send(half), send(String(half.dropLast(2)))]).count == 2)
        #expect(batch([send(half + half + half), send("one")]).count == 1)

        func documents(_ count: Int, bytes: Int = 1) -> [OsaurusCore.Attachment] {
            (0 ..< count).map {
                .document(filename: "\($0).txt", content: String(repeating: "a", count: bytes), fileSize: bytes)
            }
        }
        let most = RequestAttachments.maxItems
        #expect(batch([send("a", documents(most - 1)), send("b", documents(1))]).count == 2)
        #expect(batch([send("a", documents(most)), send("b", documents(1))]).count == 1)
        #expect(batch([send("a", documents(most)), send("b")]).count == 2)

        let pictures = (0 ..< RequestAttachments.maxImages).map { _ in OsaurusCore.Attachment(kind: .image(Data([1]))) }
        #expect(batch([send("a", pictures), send("b", documents(1))]).count == 2)
        #expect(batch([send("a", pictures), send("b", [pictures[0]])]).count == 1)

        let bytes = RequestAttachments.maxTotalBytes / 2
        #expect(batch([send("a", documents(1, bytes: bytes)), send("b", documents(1, bytes: bytes))]).count == 2)
        #expect(batch([send("a", documents(1, bytes: bytes)), send("b", documents(1, bytes: bytes + 2))]).count == 1)
        let stored = OsaurusCore.Attachment(kind: .videoRef(hash: "h", byteCount: bytes + 2, filename: nil))
        #expect(batch([send("a", [stored]), send("b", [stored])]).count == 1)
    }

    @Test("one the model can only take on its own goes alone")
    func alone() {
        let waiting = ["one", "two", "three"].map { send($0) }
        #expect(QueuedSend.nextBatch(of: waiting) { $0.text == "two" }.map(\.text) == ["one"])
        #expect(QueuedSend.nextBatch(of: waiting) { $0.text == "one" }.map(\.text) == ["one"])
    }

    @Test("everything about a message but who typed it survives the disk")
    func saved() throws {
        var send = QueuedSend(
            text: "one",
            attachments: [.document(filename: "a.txt", content: "a", fileSize: 1)],
            oneOffSkillId: UUID(),
            taskIntent: .init(userText: "task"),
            inferenceSourceOverride: .evaluation,
            generationControls: .capture(activeModelOptions: ["disableThinking": .bool(true)]),
            isHeld: true,
            isUnattended: true,
            isTyped: true,
            sentAs: UUID()
        )
        func read(_ send: QueuedSend) throws -> QueuedSend {
            let data = try JSONEncoder().encode(SavedQueuedSend(send, key: "k"))
            return try JSONDecoder().decode(SavedQueuedSend.self, from: data).send
        }
        var back = try read(send)
        #expect(!back.isTyped)
        (back.isTyped, back.order) = (true, send.order)
        #expect(back == send)
        send.taskIntent = .hostContinuation
        #expect(try read(send).taskIntent == .hostContinuation)
    }

    @Test("a file from before messages were kept one by one still reads")
    func savedBefore() throws {
        let data = Data(#"{"key":"k","text":"one\n\ntwo \n","attachments":[]}"#.utf8)
        let send = try JSONDecoder().decode(SavedQueuedSend.self, from: data).send
        #expect(send.text == "one\n\ntwo" && !send.isTyped && !send.isHeld)
    }
}

@Suite("Queued messages go in as one turn", .serialized)
@MainActor
struct QueuedSendBatchTests {
    private func users(_ session: ChatSession) -> [String] {
        session.turns.filter { $0.role == .user }.map(\.content)
    }

    /// A stored chat whose replies the test ends.
    private func chat(_ replies: HandWrittenReplies) -> ChatSession {
        let session = ChatSession()
        session.forceChatEngineRouteForTests = true
        session.chatEngineFactory = { _ in replies }
        session.sessionId = UUID()
        session.turns = [ChatTurn(role: .user, content: "hello"), ChatTurn(role: .assistant, content: "hi")]
        session.isDirty = true
        session.save()
        return session
    }

    private func run(
        _ body: @MainActor @Sendable @escaping (ChatSession, HandWrittenReplies) async throws -> Void
    ) async throws {
        try await ChatHistoryTestStorage.run {
            ChatDraftStore.shared.removeAll()
            let replies = HandWrittenReplies()
            let session = chat(replies)
            let result: Result<Void, any Error>
            do { result = .success(try await body(session, replies)) } catch { result = .failure(error) }
            replies.endAll()
            session.stop()
            session.cancelQueuedSend()
            ChatDraftStore.shared.removeAll()
            try result.get()
        }
    }

    private func busy(_ session: ChatSession, _ replies: HandWrittenReplies) async throws {
        let before = replies.count
        session.send("go")
        try await waitUntil { replies.count > before && session.isStreaming }
    }

    private func idle(_ session: ChatSession) async throws {
        try await waitUntil { !session.isStreaming && !session.hasRunUnderWay }
    }

    /// Ends the app and opens the chat again, as a new launch does.
    private func relaunched(_ session: ChatSession) throws -> ChatSession {
        ChatSessionStore.flushPendingSaves()
        ChatDraftStore.shared.removeAll()
        ChatDraftStore.shared.restoreQueues()
        let opened = ChatSession()
        opened.forceChatEngineRouteForTests = true
        opened.chatEngineFactory = session.chatEngineFactory
        let id = try #require(session.sessionId)
        opened.load(from: try #require(ChatSessionStore.load(id: id)))
        return opened
    }

    private var file: OsaurusCore.Attachment { .document(filename: "a.txt", content: "a", fileSize: 1) }
    private var other: OsaurusCore.Attachment { .document(filename: "b.txt", content: "b", fileSize: 1) }
    private var isOnDisk: Bool { FileManager.default.fileExists(atPath: ChatDraftStore.queueURL().path) }

    @Test("when the reply ends, all go in one turn with their attachments, and are answered once")
    func endOfReply() async throws {
        try await run { session, replies in
            try await busy(session, replies)
            let (file, other) = (file, other)
            session.enqueueSend("one", attachments: [file], isTyped: true)
            session.enqueueSend("two", attachments: [], isTyped: true)
            session.enqueueSend("three", attachments: [other], isTyped: true)
            replies.end()
            try await waitUntil { replies.count == 2 && session.isStreaming }
            #expect(session.queuedSends.isEmpty)
            #expect(users(session) == ["hello", "go", "one\n\ntwo\n\nthree"])
            #expect(session.turns.last { $0.role == .user }?.attachments.map(\.id) == [file.id, other.id])
            replies.end()
            try await idle(session)
            #expect(replies.count == 2)
            try await waitUntil { !isOnDisk }
        }
    }

    @Test("what can't join goes in the next turns, in order, and a held one stays without blocking")
    func splits() async throws {
        try await run { session, replies in
            try await busy(session, replies)
            for text in ["one", "two", "/compact", "three", "held", "four"] {
                // With a file, so the run before doesn't take them in.
                session.enqueueSend(text, attachments: [file])
            }
            session.queuedSends[4].isHeld = true
            replies.endAll()
            try await waitUntil { session.queuedSends.count == 1 && !session.hasRunUnderWay }
            #expect(users(session).dropFirst(2) == ["one\n\ntwo", "/compact", "three\n\nfour"])
            #expect(session.queuedSends.map(\.text) == ["held"])
        }
    }

    @Test("a file the model can't take fails only its own message")
    func unsupportedFile() async throws {
        try await run { session, replies in
            let picture = OsaurusCore.Attachment(kind: .image(Data([1])))
            for (text, files) in [("one", [file]), ("look", [picture]), ("three", [other])] {
                session.enqueueSend(text, attachments: files)
            }
            session.sendNowInterrupting()
            try await waitUntil { replies.count == 1 && session.isStreaming }
            #expect(users(session).last == "one")
            replies.end()
            try await waitUntil { users(session).last == "look" && !session.hasRunUnderWay }
            #expect(session.lastStreamError != nil && replies.count == 1)
            #expect(session.queuedSends.map(\.text) == ["three"])
        }
    }

    @Test("with a model that makes pictures each message is a picture of its own")
    func pictures() async throws {
        try await run { _, _ in
            let model = ModelPickerItem(
                id: "test/queued-pictures",
                displayName: "Pictures",
                source: .imageGeneration,
                imageCapabilities: ImageModelCapabilities(textToImage: true),
                imageReady: true
            )
            let items = ModelPickerItemCache.shared._setItemsForTesting([model])
            defer { ModelPickerItemCache.shared._setItemsForTesting(items) }
            let session = ChatSession()
            session.selectedModel = model.id
            for text in ["a cat", "a dog"] { session.enqueueSend(text, attachments: []) }
            session.sendNowInterrupting()
            #expect(users(session) == ["a cat"])
            session.stop()
            #expect(session.queuedSends.map(\.text) == ["a dog"])
            session.cancelQueuedSend()
        }
    }

    @Test("after the phone's run in the chat, all go together")
    func afterThePhone() async throws {
        try await run { session, replies in
            let id = try #require(session.sessionId)
            RemoteSessionContinuation.beginPhoneRun(id)
            session.send("one")
            session.send("two")
            #expect(session.queuedSends.count == 2)
            RemoteSessionContinuation.endPhoneRun(id)
            session.sendHeldForPhone()
            try await waitUntil { replies.count == 1 }
            #expect(users(session).last == "one\n\ntwo" && session.queuedSends.isEmpty)
        }
    }

    @Test("a message typed after a stop takes the waiting ones along")
    func typedAfterStop() async throws {
        try await run { session, replies in
            try await busy(session, replies)
            session.enqueueSend("one", attachments: [], isTyped: true)
            session.enqueueSend("two", attachments: [], isTyped: true)
            session.stop()
            #expect(session.queuedSends.map(\.text) == ["one", "two"])
            session.input = "three"
            session.sendCurrent(directUserSend: true)
            #expect(users(session).last == "one\n\ntwo\n\nthree" && session.queuedSends.isEmpty)
        }
    }

    @Test("Send Now on one message sends that one, then the rest together")
    func sendNowOnOne() async throws {
        try await run { session, replies in
            try await busy(session, replies)
            for text in ["one", "two", "three"] { session.enqueueSend(text, attachments: [file]) }
            session.sendNowInterrupting(session.queuedSends[1].id)
            #expect(users(session).last == "two")
            #expect(session.queuedSends.map(\.text) == ["one", "three"])
            try await waitUntil { replies.count == 2 && session.isStreaming }
            replies.end()
            try await waitUntil { replies.count == 3 }
            #expect(users(session).last == "one\n\nthree")
        }
    }

    @Test("Send Now for all sends all, and cancelling one leaves it out")
    func sendNowForAll() async throws {
        try await run { session, replies in
            try await busy(session, replies)
            for text in ["one", "two", "three"] { session.enqueueSend(text, attachments: []) }
            session.cancelQueuedSend(session.queuedSends[1].id)
            session.sendNowInterrupting()
            #expect(users(session).last == "one\n\nthree" && session.queuedSends.isEmpty)
        }
    }

    @Test("a refused send leaves every message as it was, in its place", arguments: [false, true])
    func refused(one: Bool) async throws {
        try await run { session, _ in
            session.enqueueSend("held", attachments: [])
            session.queuedSends[0].isHeld = true
            session.enqueueSend("one", attachments: [file])
            session.enqueueSend("two", attachments: [other], isTyped: true)
            session.enqueueSend("/three", attachments: [])
            @MainActor func content() -> [QueuedSend] {
                session.queuedSends.map { send in
                    var send = send
                    send.sentAs = nil
                    return send
                }
            }
            let before = content()
            session.refusesLocalBusySendForTesting = true
            session.sendNowInterrupting(one ? session.queuedSends[2].id : nil)
            #expect(content() == before)
            #expect(session.turns.count == 2 && session.unsavedQueuedSends.isEmpty)
        }
    }

    @Test("a send called off before the reply began gives all back, each on its own, held")
    func calledOff() async throws {
        try await run { session, _ in
            session.chatEngineFactory = { _ in CallsOffBeforeReply() }
            session.enqueueSend("one", attachments: [file])
            session.enqueueSend("two", attachments: [other])
            session.enqueueSend("/three", attachments: [])
            session.sendNowInterrupting()
            #expect(users(session).last == "one\n\ntwo")
            try await waitUntil { !session.hasRunUnderWay && session.queuedSends.count == 3 }
            #expect(session.queuedSends.map(\.text) == ["one", "two", "/three"])
            #expect(session.queuedSends.map(\.isHeld) == [true, true, false])
            #expect(session.queuedSends.map(\.attachments.count) == [1, 1, 0])
            #expect(users(session) == ["hello"] && session.input.isEmpty)
            let opened = try relaunched(session)
            #expect(opened.turns.map(\.content) == ["hello", "hi"])
        }
    }

    @Test("stopped after they went in, all are in the chat and none waits")
    func stopped() async throws {
        try await run { session, replies in
            session.enqueueSend("one", attachments: [])
            session.enqueueSend("two", attachments: [])
            session.sendNowInterrupting()
            session.stop()
            try await idle(session)
            #expect(users(session) == ["hello", "one\n\ntwo"] && session.queuedSends.isEmpty)
            try await waitUntil { !isOnDisk }
            let opened = try relaunched(session)
            #expect(users(opened) == ["hello", "one\n\ntwo"] && opened.queuedSends.isEmpty)
        }
    }

    @Test("an app that ends while messages wait brings each back, and they go together once the person sends")
    func relaunchWhileWaiting() async throws {
        try await run { session, replies in
            try await busy(session, replies)
            let skill = UUID()
            session.enqueueSend("one", attachments: [file], isTyped: true)
            session.enqueueSend("two", attachments: [other], isTyped: true)
            session.pendingOneOffSkillId = skill
            session.enqueueSend("skilled", attachments: [])
            let waiting = session.queuedSends
            session.cancelQueuedSend()
            session.queuedSends = waiting
            let opened = try relaunched(session)
            defer { opened.stop() }
            #expect(opened.queuedSends.map(\.id) == waiting.map(\.id))
            #expect(opened.queuedSends.map(\.attachments) == waiting.map(\.attachments))
            #expect(opened.queuedSends.map(\.generationControls) == waiting.map(\.generationControls))
            #expect(opened.queuedSends.map(\.oneOffSkillId) == [nil, nil, skill])
            #expect(opened.input.isEmpty)

            // Nothing goes until the person sends, not even for a relay message.
            let later = Date().addingTimeInterval(ChatSession.parkedQueuedSendGrace + 1)
            #expect(opened.takeHostTurn("relay", turnId: UUID(), now: later) == .taken)
            try await waitUntil { replies.count == 2 && opened.isStreaming }
            #expect(!opened.injectQueuedSteerIfEligible())
            replies.end()
            try await idle(opened)
            #expect(opened.queuedSends.count == 3)

            opened.input = "three"
            opened.sendCurrent(directUserSend: true)
            #expect(users(opened).last == "one\n\ntwo")
            #expect(opened.queuedSends.map(\.text) == ["skilled", "three"])
        }
    }

    @Test("an app that ends while they are being sent neither loses nor doubles them", arguments: [false, true])
    func relaunchWhileSending(isStored: Bool) async throws {
        try await run { session, _ in
            let turn = UUID()
            session.queuedSends = ["one", "two"].map { QueuedSend(text: $0, attachments: [], sentAs: turn) }
            session.queuedSends.append(QueuedSend(text: "three", attachments: []))
            let id = try #require(session.sessionId)
            var data = try #require(ChatSessionStore.load(id: id))
            if isStored { data.turns.append(ChatTurnData(id: turn, role: .user, content: "one\n\ntwo")) }
            ChatSessionStore.save(data)
            // Opened before its transcript is read, as from the sidebar.
            ChatDraftStore.shared.removeAll()
            ChatDraftStore.shared.restoreQueues()
            data.turns = []
            let opened = ChatSession()
            opened.load(from: data)
            try await waitUntil { opened.unsavedQueuedSends.isEmpty }
            #expect(opened.queuedSends.map(\.text) == (isStored ? ["three"] : ["one", "two", "three"]))
            opened.cancelQueuedSend()
        }
    }

    @Test("sent messages stay on disk until the stored chat has them on the drive")
    func keptUntilStored() async throws {
        try await run { session, replies in
            ChatTranscriptFlush.failsForTesting.withLock { $0 = true }
            defer { ChatTranscriptFlush.failsForTesting.withLock { $0 = false } }
            session.enqueueSend("one", attachments: [])
            session.enqueueSend("two", attachments: [])
            session.sendNowInterrupting()
            try await waitUntil { replies.count == 1 }
            try await Task.sleep(for: .milliseconds(200))
            #expect(session.unsavedQueuedSends.map(\.text) == ["one", "two"] && isOnDisk)
            ChatTranscriptFlush.failsForTesting.withLock { $0 = false }
            replies.end()
            try await waitUntil { session.unsavedQueuedSends.isEmpty && !isOnDisk }
        }
    }

    @Test("a joined turn counts as typed only when all of it was", arguments: [false, true])
    func trust(allTyped: Bool) async throws {
        try await run { session, _ in
            let id = try #require(session.sessionId)
            AgentTrustStore.shared.noteTurn(
                inChat: id,
                startedWith: AgentTurnTrust(level: .restricted, isLimited: true)
            )
            session.enqueueSend("one", attachments: [], isTyped: true)
            session.enqueueSend("two", attachments: [], isTyped: allTyped)
            session.sendNowInterrupting()
            #expect(users(session).last == "one\n\ntwo")
            #expect((AgentTrustStore.shared.turnTrust(ofChat: id) == nil) == allTyped)
        }
    }

    @Test("Send Now for all makes only the first attended; others that came unattended go later, as such")
    func sendNowKeepsUnattended() async throws {
        try await run { session, replies in
            for text in ["one", "two"] { session.enqueueSend(text, attachments: [file]) }
            for index in session.queuedSends.indices { session.queuedSends[index].isUnattended = true }
            session.sendNowInterrupting()
            #expect(users(session).last == "one" && !session.isUnattendedRun)
            try await waitUntil { replies.count == 1 && session.isStreaming }
            replies.end()
            try await waitUntil { replies.count == 2 }
            #expect(users(session).last == "two" && session.isUnattendedRun)
        }
    }

    @Test("a New Chat's waiting messages stay with the agent they were written for")
    func otherAgent() async throws {
        try await run { _, _ in
            let (first, second) = (UUID(), UUID())
            let session = ChatSession()
            session.reset(for: first)
            session.enqueueSend("for the first", attachments: [])
            session.reset(for: second)
            #expect(session.queuedSends.isEmpty)
            session.reset(for: first)
            #expect(session.queuedSends.map(\.text) == ["for the first"])
        }
    }

    // MARK: - Joining a run under way

    private func limit(_ session: ChatSession) throws -> UUID {
        let id = try #require(session.sessionId)
        AgentTrustStore.shared.noteTurn(inChat: id, startedWith: AgentTurnTrust(level: .restricted, isLimited: true))
        return id
    }

    private func isLimited(_ id: UUID) -> Bool { AgentTrustStore.shared.turnTrust(ofChat: id)?.isLimited == true }

    enum Steer: CaseIterable, Sendable {
        case typed, restored, channel, carried
    }

    @Test("joining a run lifts a chat's limit only when the person typed all of it", arguments: Steer.allCases)
    func steerTrust(kind: Steer) async throws {
        try await run { session, replies in
            var chat = session
            if kind == .restored {
                session.enqueueSend("from the file", attachments: [], isTyped: true)
                chat = try relaunched(session)
            }
            defer { chat.stop() }
            try await busy(chat, replies)
            let id = try limit(chat)
            switch kind {
            case .typed: chat.enqueueSend("one", attachments: [], isTyped: true)
            case .restored: break
            case .channel: chat.remoteSteers = ["from a channel"]
            case .carried:
                let tag = HistoryHandoffBuilder.tag
                chat.turns[0].injectedContextPrefix = "<\(tag) a>\n\nold\n</\(tag)>\n\n"
                #expect(chat.carriedTextTrust != nil)
            }
            chat.enqueueSend("two", attachments: [], isTyped: true)
            #expect(chat.injectQueuedSteerIfEligible() && chat.queuedSends.isEmpty)
            let joined: [Steer: String] = [
                .typed: "one\n\ntwo", .restored: "from the file\n\ntwo", .channel: "from a channel\n\ntwo",
                .carried: "two",
            ]
            #expect(users(chat).last == joined[kind])
            #expect(isLimited(id) == (kind != .typed))
        }
    }

    @Test("messages restored from the file don't lift the limit when they go with a typed one")
    func restoredTrust() async throws {
        try await run { session, _ in
            session.enqueueSend("from the file", attachments: [], isTyped: true)
            let opened = try relaunched(session)
            defer { opened.stop() }
            let id = try limit(opened)
            opened.input = "typed"
            opened.sendCurrent(directUserSend: true)
            #expect(users(opened).last == "from the file\n\ntyped" && isLimited(id))
        }
    }

    @Test("an unattended message never joins a run the person started, nor a turn with one that isn't")
    func steerUnattended() async throws {
        try await run { session, replies in
            try await busy(session, replies)
            session.enqueueSend("left", attachments: [], isTyped: true)
            session.queuedSends[0].isUnattended = true
            session.enqueueSend("typed", attachments: [], isTyped: true)
            #expect(!session.injectQueuedSteerIfEligible() && session.queuedSends.count == 2)
            session.stop()
            session.cancelQueuedSend()

            // In a run nobody is here for it may join, still on its own.
            session.queuedSends = ["start", "left"].map { text in
                QueuedSend(text: text, attachments: text == "start" ? [file] : [], isUnattended: true)
            }
            session.queuedSends[1].isHeld = true
            session.sendHeldForPhone()
            #expect(session.isUnattendedRun)
            session.queuedSends[0].isHeld = false
            session.enqueueSend("typed", attachments: [], isTyped: true)
            #expect(session.injectQueuedSteerIfEligible())
            #expect(users(session).last == "left" && session.queuedSends.map(\.text) == ["typed"])
        }
    }

    @Test("a command doesn't join a run, and holds back those behind it")
    func steerCommand() async throws {
        try await run { session, replies in
            try await busy(session, replies)
            for text in ["one", "/compact", "two"] { session.enqueueSend(text, attachments: []) }
            #expect(session.injectQueuedSteerIfEligible())
            #expect(users(session).last == "one" && session.queuedSends.map(\.text) == ["/compact", "two"])
            #expect(!session.injectQueuedSteerIfEligible())
        }
    }

    @Test("messages that joined a run stay on disk until the stored chat has them")
    func steerKeptUntilStored() async throws {
        try await run { session, replies in
            try await busy(session, replies)
            ChatTranscriptFlush.failsForTesting.withLock { $0 = true }
            defer { ChatTranscriptFlush.failsForTesting.withLock { $0 = false } }
            session.enqueueSend("one", attachments: [])
            session.enqueueSend("two", attachments: [])
            ChatDraftStore.shared.writesForTesting = []
            defer { ChatDraftStore.shared.writesForTesting = nil }
            #expect(session.injectQueuedSteerIfEligible())
            try await Task.sleep(for: .milliseconds(200))
            #expect(ChatDraftStore.shared.writesForTesting?.allSatisfy { $0 == ["one", "two"] } == true)
            #expect(isOnDisk && session.unsavedQueuedSends.map(\.text) == ["one", "two"])
            ChatTranscriptFlush.failsForTesting.withLock { $0 = false }
            replies.end()
            try await waitUntil { session.unsavedQueuedSends.isEmpty && !isOnDisk }
            #expect(users(session).last == "one\n\ntwo")
        }
    }

    // MARK: - Never fewer on disk than there are

    @Test("bringing messages back never writes the file with some of them missing")
    func restoreWrites() async throws {
        try await run { session, _ in
            session.queuedSends = [
                QueuedSend(text: "one", attachments: [], sentAs: UUID()), QueuedSend(text: "two", attachments: []),
            ]
            ChatDraftStore.shared.writesForTesting = []
            defer { ChatDraftStore.shared.writesForTesting = nil }
            let opened = try relaunched(session)
            try await waitUntil { opened.queuedSends.count == 2 }
            let other = ChatSessionData(id: UUID(), title: "Other")
            opened.load(from: other)
            #expect(ChatDraftStore.shared.writesForTesting?.allSatisfy { $0 == ["one", "two"] } == true)
            ChatDraftStore.shared.discardQueue(for: .session(try #require(session.sessionId)))
        }
    }

    @Test("a chat left and opened again before its send is stored gets the messages back")
    func leftAndOpenedAgain() async throws {
        try await run { session, _ in
            let id = try #require(session.sessionId)
            var data = session.toSessionData()
            session.enqueueSend("one", attachments: [])
            session.enqueueSend("two", attachments: [])
            session.sendNowInterrupting()
            let turn = try #require(session.turns.last { $0.role == .user }?.id)
            session.load(from: ChatSessionData(id: UUID(), title: "Other"))
            // The save of that turn didn't make it.
            _ = try ChatSessionStore.removeTurns([turn], from: id)
            data.turns = []
            session.load(from: data)
            try await Task.sleep(for: .milliseconds(500))
            try await waitUntil { session.unsavedQueuedSends.isEmpty }
            #expect(session.queuedSends.map(\.text) == ["one", "two"])
        }
    }

    @Test("messages the person deletes from the chat don't come back")
    func deleted() async throws {
        try await run { session, replies in
            ChatTranscriptFlush.failsForTesting.withLock { $0 = true }
            defer { ChatTranscriptFlush.failsForTesting.withLock { $0 = false } }
            session.enqueueSend("one", attachments: [])
            session.sendNowInterrupting()
            try await waitUntil { replies.count == 1 }
            replies.end()
            try await idle(session)
            #expect(session.unsavedQueuedSends.count == 1)
            session.deleteTurn(id: try #require(session.turns.last { $0.role == .user }?.id))
            #expect(session.unsavedQueuedSends.isEmpty && !isOnDisk)
        }
    }

    // MARK: - Another Mac answers

    private func hosted(_ session: ChatSession) {
        session.hostDevice = "studio"
        SyncHostedRunMonitor.shared._setConnectedForTesting(["studio"])
    }

    @Test("in a chat another Mac answers, a typed message goes with the restored ones, after them")
    func hostedRestored() async throws {
        try await run { session, _ in
            defer { SyncHostedRunMonitor.shared._setConnectedForTesting([]) }
            for text in ["one", "two"] { session.enqueueSend(text, attachments: []) }
            let opened = try relaunched(session)
            hosted(opened)
            opened.input = "three"
            opened.sendCurrent(directUserSend: true)
            #expect(users(opened) == ["hello", "one\n\ntwo\n\nthree"])
            #expect(opened.queuedSends.isEmpty && opened.input.isEmpty)
        }
    }

    enum HostEnd: CaseIterable, Sendable {
        case withPreview, doneFirst
    }

    @Test("what couldn't join waits for the person, however the other Mac's reply ends", arguments: HostEnd.allCases)
    func hostedNext(end: HostEnd) async throws {
        try await run { session, _ in
            defer { SyncHostedRunMonitor.shared._setConnectedForTesting([]) }
            let id = try #require(session.sessionId)
            hosted(session)
            for text in ["one", "/two", "three"] { session.enqueueSend(text, attachments: []) }
            session.sendNowInterrupting()
            let asked = try #require(session.turns.last)
            #expect(asked.content == "one" && session.queuedSends.count == 2)
            @MainActor func state(_ state: SyncHostedRunContract.HostRun.State) {
                session.hostRunState = .init(turn: asked.id.uuidString.lowercased(), state: state, updatedMs: 1)
            }

            // A reply in two parts: a tool call, then the answer.
            state(.running)
            var copy = session.toSessionData()
            var step = ChatTurnData(role: .assistant, content: "looking")
            step.toolCalls = [
                ToolCall(id: "call", type: "function", function: ToolCallFunction(name: "file_read", arguments: "{}"))
            ]
            step.toolResults = ["call": "text"]
            copy.turns.append(step)
            #expect(session.applyRemoteChanges(from: copy))
            copy.turns.append(ChatTurnData(role: .assistant, content: "answer"))
            switch end {
            case .withPreview:
                session.showRemoteReply(.init(messageId: "m", deviceName: "Studio", text: "ans"))
                state(.done)
                session.endRemoteReply()
            case .doneFirst:
                state(.done)
            }
            session.applyRemoteChanges(from: copy)
            #expect(users(session) == ["hello", "one"] && session.turns.last?.content == "answer")
            #expect(session.queuedSends.map(\.text) == ["/two", "three"])

            let readAt = Date()
            session.sendNowInterrupting()
            #expect(users(session).last == "/two" && session.queuedSends.map(\.text) == ["three"])
            // A copy from before that send doesn't take it away again.
            session.applyRemoteChanges(from: copy, readAt: readAt)
            #expect(users(session).last == "/two")
            session.isDirty = true
            session.save()
            #expect(ChatSessionStore.load(id: id)?.turns.last?.content == "/two")
            // One read after it does: another device removed the turn.
            session.applyRemoteChanges(from: copy)
            #expect(users(session) == ["hello", "one"])
        }
    }

    // MARK: - Skills

    @Test("a queued message uses the skill picked for it, not one picked for the next message")
    func ownSkill() async throws {
        try await run { session, replies in
            let skills = [
                await SkillManager.shared.create(name: "Queued Own", instructions: "OWN-SKILL-TEXT"),
                await SkillManager.shared.create(name: "Queued Next", instructions: "NEXT-SKILL-TEXT"),
            ]
            session.enqueueSend("plain", attachments: [file])
            session.pendingOneOffSkillId = skills[0].id
            session.enqueueSend("skilled", attachments: [file])
            session.pendingOneOffSkillId = skills[1].id
            session.sendNowInterrupting()
            try await waitUntil { replies.count == 1 && session.isStreaming }
            #expect(replies.lastRequest?.contains("SKILL-TEXT") == false)
            replies.end()
            try await waitUntil { replies.count == 2 && session.isStreaming }
            #expect(replies.lastRequest?.contains("OWN-SKILL-TEXT") == true)
            #expect(replies.lastRequest?.contains("NEXT-SKILL-TEXT") == false)
            #expect(session.pendingOneOffSkillId == skills[1].id)
            for skill in skills { _ = await SkillManager.shared.delete(id: skill.id) }
        }
    }

    @Test("restored messages that fill the context are compacted for, as a typed one is")
    func compactsFirst() async throws {
        try await run { session, _ in
            session.agentId = UUID()
            session.selectedModel = "test/queued-compaction"
            session.turns = (0 ..< 12).flatMap { n in
                [ChatTurn(role: .user, content: "q\(n)"), ChatTurn(role: .assistant, content: "a\(n)")]
            }
            session.queuedSends = [QueuedSend(text: String(repeating: "word ", count: 2_000_000), attachments: [])]
            let before = session.turns.count
            session.input = "typed"
            session.sendCurrent(directUserSend: true)
            #expect(session.showCompactionDialog && session.turns.count == before)
            #expect(session.queuedSends.count == 2)
        }
    }
}

/// Ends a send as a cancelled privacy review does.
private struct CallsOffBeforeReply: ChatEngineProtocol {
    func streamChat(request _: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish(throwing: CancellationError()) }
    }

    func completeChat(request _: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw CancellationError()
    }
}
