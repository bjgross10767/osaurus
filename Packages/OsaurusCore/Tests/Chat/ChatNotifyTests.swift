//
//  ChatNotifyTests.swift
//  osaurusTests
//
//  "Notify Me About This Chat": which finished replies, failures and
//  questions notify, the saved flags, the Dock badge and the plain-text
//  preview.
//

import Foundation
import Testing
import UserNotifications

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct ChatNotifyTests {
    typealias Context = ChatStatusNotificationPolicy.Context

    private func failed(_ id: UUID) -> ChatStatusEvent {
        .failed(sessionId: id, failure: ChatTurnFailure(kind: .modelError, reason: "Provider down"))
    }

    // MARK: - Policy

    @Test
    func replyNotifiesOnlyAFlaggedChatThatIsNotShowing() {
        let flagged = Context(isEnabled: false, isViewing: false, isFlagged: true)
        #expect(ChatStatusNotificationPolicy.notifiesReply(flagged))
        var other = flagged
        other.isFlagged = false
        #expect(!ChatStatusNotificationPolicy.notifiesReply(other))
        other = flagged
        other.isViewing = true
        #expect(!ChatStatusNotificationPolicy.notifiesReply(other))
        other = flagged
        other.isLinkedSubagent = true
        #expect(!ChatStatusNotificationPolicy.notifiesReply(other))
        other = flagged
        other.isDelegated = true
        #expect(!ChatStatusNotificationPolicy.notifiesReply(other))
    }

    @Test
    func flaggedChatGetsFailuresAndQuestionsWithTheSettingOff() {
        var policy = ChatStatusNotificationPolicy()
        let flagged = Context(isEnabled: false, isViewing: false, isFlagged: true)
        let failure = policy.decide(failed(UUID()), context: flagged)
        #expect(failure == .failed(reason: "Provider down"))
        let question = policy.decide(.needsInput(sessionId: UUID()), context: flagged)
        #expect(question == .needsInput)

        var delivered = flagged
        delivered.hasDesktopAttention = true
        let duplicate = policy.decide(.needsInput(sessionId: UUID()), context: delivered)
        #expect(duplicate == nil, "the attention notification already covers it")

        var delegated = flagged
        delegated.isDelegated = true
        let quiet = policy.decide(failed(UUID()), context: delegated)
        #expect(quiet == nil)
    }

    // MARK: - Saved flags

    @Test
    func flagsSurviveAReload() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("notify-\(UUID().uuidString).json")
        defer { EncryptedFileStore.removeTwins(forPlaintextURL: url) }
        let id = UUID()
        let store = ChatNotifyStore(url: url)
        store.restore()
        #expect(!store.isFlagged(id), "off by default")
        store.setFlagged(true, for: id)
        #expect(store.noteReply("a", in: id, unread: true))

        let reloaded = ChatNotifyStore(url: url)
        reloaded.restore()
        #expect(reloaded.isFlagged(id))
        #expect(reloaded.isUnread(id))
        #expect(!reloaded.noteReply("a", in: id, unread: true), "the same reply is counted once")

        reloaded.setFlagged(false, for: id)
        let cleared = ChatNotifyStore(url: url)
        cleared.restore()
        #expect(cleared.chats.isEmpty)
    }

    @Test
    func flagsSetBeforeTheRestoreAreKept() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("notify-\(UUID().uuidString).json")
        defer { EncryptedFileStore.removeTwins(forPlaintextURL: url) }
        let saved = UUID()
        let first = ChatNotifyStore(url: url)
        first.restore()
        first.setFlagged(true, for: saved)

        let early = UUID()
        let second = ChatNotifyStore(url: url)
        second.setFlagged(true, for: early)
        second.restore()
        #expect(second.isFlagged(saved))
        #expect(second.isFlagged(early))
    }

    @Test
    func theFlagIsNotPartOfTheSavedChat() throws {
        // Older versions read the same chat data as before.
        let data = try JSONEncoder().encode(ChatSessionData(title: "x"))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(!object.keys.contains { $0.localizedCaseInsensitiveContains("notify") })
    }

    // MARK: - Notifier

    final class Box {
        var posted: [UNNotificationRequest] = []
        var removed: [String] = []
        var badges: [String?] = []
        var replies: [UUID: ChatReplyPreview.Reply] = [:]
    }

    private func makeNotifier(
        monitor: SessionActivityMonitor,
        showing: Set<UUID> = []
    ) -> (ChatStatusNotifier, Box) {
        let box = Box()
        let notifier = ChatStatusNotifier()
        notifier.flags = ChatNotifyStore(url: nil)
        notifier.isEnabled = { false }
        notifier.isViewing = { showing.contains($0) }
        notifier.isShowing = { showing.contains($0) }
        notifier.isDelegated = { _ in false }
        notifier.chatTitle = { _ in "Quarterly report" }
        notifier.latestReply = { box.replies[$0] }
        notifier.authorize = { true }
        notifier.poster = { box.posted.append($0) }
        notifier.remover = { box.removed.append(contentsOf: $0) }
        notifier.badge = { box.badges.append($0) }
        notifier.start(monitor: monitor)
        return (notifier, box)
    }

    private func settle(_ until: @escaping () -> Bool = { false }) async throws {
        for _ in 0 ..< 20 where !until() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func run(
        _ id: UUID,
        on monitor: SessionActivityMonitor,
        ending outcome: ChatReplyEnd.Outcome = .done
    ) {
        monitor.reportSession(id, status: .working)
        monitor.reportSession(id, status: nil)
        monitor.reportTurnEnd(id, outcome: outcome)
    }

    @Test
    func aReplyNotifiesWhileBackgroundWorkGoesOnAndEachLaterOneOnce() async throws {
        let monitor = SessionActivityMonitor()
        let (notifier, box) = makeNotifier(monitor: monitor)
        let id = UUID()
        notifier.setNotify(true, for: id)
        monitor.reportBackgroundJob(id, jobId: "build", running: true)
        monitor.linkChild(UUID(), toParent: id)
        box.replies[id] = .init(key: "1", text: "Started the tests.")
        run(id, on: monitor)
        try await settle { !box.posted.isEmpty }
        #expect(monitor.status(for: id) == .working)
        #expect(box.posted.count == 1)

        box.replies[id] = .init(key: "2", text: "The subagent reports back.")
        run(id, on: monitor)
        try await settle { box.posted.count == 2 }
        monitor.reportBackgroundJob(id, jobId: "build", running: false)
        try await settle()
        #expect(box.posted.map(\.content.body) == ["Started the tests.", "The subagent reports back."])
    }

    @Test
    func aStoppedReplyStaysQuiet() async throws {
        let monitor = SessionActivityMonitor()
        let (notifier, box) = makeNotifier(monitor: monitor)
        let id = UUID()
        notifier.setNotify(true, for: id)
        box.replies[id] = .init(key: "half", text: "half")
        run(id, on: monitor, ending: .stopped)
        // Not later either, when some other turn ends without a new reply.
        run(id, on: monitor)
        try await settle()
        #expect(box.posted.isEmpty)
        #expect(box.badges.isEmpty)
    }

    @Test
    func aReplyFollowedAtOnceByTheNextOrAQuestionStaysQuiet() async throws {
        let monitor = SessionActivityMonitor()
        let (notifier, box) = makeNotifier(monitor: monitor)
        let next = UUID()
        let asking = UUID()
        notifier.setNotify(true, for: next)
        notifier.setNotify(true, for: asking)
        box.replies = [next: .init(key: "n", text: "a"), asking: .init(key: "a", text: "b")]
        run(next, on: monitor)
        monitor.reportSession(next, status: .working)
        monitor.reportAttention(waitingSessionIds: [asking])
        monitor.reportTurnEnd(asking, outcome: .done)
        try await settle()
        #expect(!box.posted.contains { $0.content.body == "a" || $0.content.body == "b" })
    }

    @Test
    func finishedReplyNotifiesCountsAndClearsOnOpen() async throws {
        let monitor = SessionActivityMonitor()
        let (notifier, box) = makeNotifier(monitor: monitor)
        let id = UUID()
        let other = UUID()
        notifier.setNotify(true, for: id)
        notifier.setNotify(true, for: other)
        box.replies[id] = .init(key: "1", text: "**Done.** See [the report](https://example.com).")

        run(id, on: monitor)
        try await settle { !box.posted.isEmpty }
        let request = try #require(box.posted.first)
        #expect(request.identifier == ChatStatusNotifier.identifier(id))
        #expect(request.content.title == "Quarterly report")
        #expect(request.content.body == "Done. See the report.")
        #expect(request.content.userInfo[ChatStatusNotifier.userInfoKey] as? String == id.uuidString)
        #expect(box.badges.last == "1")

        // The same reply again (a background job ending) says nothing.
        run(id, on: monitor)
        try await settle()
        #expect(box.posted.count == 1)

        box.replies[other] = .init(key: "2", text: "Second")
        run(other, on: monitor)
        try await settle { box.posted.count == 2 }
        #expect(box.badges.last == "2")

        monitor.noteViewing(id)
        #expect(box.removed == [ChatStatusNotifier.identifier(id)])
        #expect(box.badges.last == "1")
        notifier.setNotify(false, for: other)
        #expect(box.badges.last == .some(nil), "no badge at zero")
    }

    @Test
    func unflaggedViewedAndAlreadyThereRepliesStayQuiet() async throws {
        let monitor = SessionActivityMonitor()
        let viewed = UUID()
        let (notifier, box) = makeNotifier(monitor: monitor, showing: [viewed])
        let plain = UUID()
        let old = UUID()
        box.replies = [
            plain: .init(key: "p", text: "a"), viewed: .init(key: "v", text: "b"), old: .init(key: "o", text: "c"),
        ]
        notifier.setNotify(true, for: viewed)
        notifier.setNotify(true, for: old)

        run(plain, on: monitor)
        run(viewed, on: monitor)
        run(old, on: monitor)
        try await settle()
        #expect(box.posted.isEmpty)
        #expect(box.badges.isEmpty)
    }

    @Test
    func aFailedReplyIsReportedOnce() async throws {
        let monitor = SessionActivityMonitor()
        let (notifier, box) = makeNotifier(monitor: monitor)
        let id = UUID()
        notifier.setNotify(true, for: id)
        box.replies[id] = .init(key: "partial", text: "half")

        monitor.reportSession(id, status: .working)
        monitor.recordFailure(id, ChatTurnFailure(kind: .modelError, reason: "x"))
        monitor.reportSession(id, status: nil)
        monitor.reportTurnEnd(id, outcome: .failed)
        try await settle()
        #expect(box.posted.count == 1)
        #expect(box.posted.first?.content.body == L("Failed: \("x")"))
    }

    /// Clicking marks the reply seen by itself: the window that opens isn't
    /// always focused, and the Dock badge must not stay.
    @Test
    func clickingTheNotificationMarksTheChatRead() async throws {
        let notifier = ChatStatusNotifier.shared
        let saved = notifier.flags
        defer { notifier.flags = saved }
        notifier.flags = ChatNotifyStore(url: nil)
        let id = UUID()
        notifier.flags.setFlagged(true, for: id)
        #expect(notifier.flags.noteReply("r1", in: id, unread: true))

        #expect(ChatStatusNotifier.handle(userInfo: [ChatStatusNotifier.userInfoKey: id.uuidString]))
        try await settle()
        #expect(!notifier.flags.isUnread(id))
        #expect(notifier.flags.isFlagged(id))
    }

    // MARK: - Text

    @Test
    func previewIsPlainText() {
        let markdown = """
            <think>secret plan</think>
            ## Result

            - **Bold** and `code` with ![a chart](x.png)
            > quoted [link](https://example.com)

            ```bash
            rm -rf build
            ```
            | a | b |
            |---|---|
            """
        #expect(ChatReplyPreview.plainText(markdown) == "Result\nBold and code with a chart\nquoted link\na, b")
        #expect(ChatReplyPreview.plainText("<think>still thinking") == "")
        #expect(ChatReplyPreview.plainText(String(repeating: "word ", count: 200)).count == ChatReplyPreview.maxLength)
    }

    @Test
    func replyIsTheAnswerToTheNewestMessage() {
        let answer = UUID()
        let reply = ChatReplyPreview.reply(in: [
            (UUID(), .user, "one"), (UUID(), .assistant, "old"), (UUID(), .user, "two"),
            (answer, .assistant, "new"), (UUID(), .tool, "tool output"), (UUID(), .assistant, " "),
        ])
        #expect(reply?.text == "new")
        #expect(ChatReplyPreview.reply(in: [(UUID(), .assistant, "old"), (UUID(), .user, "q")]) == nil)
    }

    // MARK: - Dock menu

    @Test
    func dockMarksAWindowWithAnUnreadFlaggedChat() {
        let items = DockWindowList.items(for: [
            .init(id: UUID(), title: "A", agentName: nil, createdAt: Date(), isOnScreen: true, hasUnread: true),
            .init(id: UUID(), title: "B", agentName: nil, createdAt: Date(), isOnScreen: true),
        ])
        #expect(items.map(\.title) == ["• A", "B"])
    }
}
