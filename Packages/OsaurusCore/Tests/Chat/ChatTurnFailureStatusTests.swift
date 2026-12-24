//
//  ChatTurnFailureStatusTests.swift
//  osaurusTests
//
//  The "failed, needs your attention" state (the red X) and the activity
//  sources that keep a chat's ring running after its turn: which run
//  endings flag a chat, what clears the flag, persistence across relaunch,
//  precedence against waiting and working, background jobs, queued inbox
//  results and delegated subagent chats.
//

import Combine
import Foundation
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct ChatTurnFailureStatusTests {

    // MARK: - Which run endings flag a chat

    @Test
    func finishedRun_flagsEachFailureKind() {
        for kind in ChatTurnFailure.Kind.allCases {
            let failure = ChatTurnFailure.forFinishedRun(
                stopRequested: false,
                errorMessage: "Provider said no.",
                kind: kind,
                userDeclinedTool: false
            )
            #expect(failure?.kind == kind)
            #expect(failure?.reason == "Provider said no")
        }
    }

    @Test
    func finishedRun_defaultsToModelError() {
        let failure = ChatTurnFailure.forFinishedRun(
            stopRequested: false,
            errorMessage: "HTTP 500",
            kind: nil,
            userDeclinedTool: false
        )
        #expect(failure?.kind == .modelError)
    }

    @Test
    func finishedRun_userStopIsNotAFailure() {
        let failure = ChatTurnFailure.forFinishedRun(
            stopRequested: true,
            errorMessage: "cancelled",
            kind: .modelError,
            userDeclinedTool: false
        )
        #expect(failure == nil)
    }

    @Test
    func finishedRun_cleanRunAndDeclinedToolAreNotFailures() {
        #expect(
            ChatTurnFailure.forFinishedRun(
                stopRequested: false,
                errorMessage: nil,
                kind: nil,
                userDeclinedTool: false
            ) == nil
        )
        #expect(
            ChatTurnFailure.forFinishedRun(
                stopRequested: false,
                errorMessage: "Tool call failed.",
                kind: .toolLoopError,
                userDeclinedTool: true
            ) == nil
        )
    }

    @Test
    func finishedRun_blankMessageGetsTheKindsDefaultReason() {
        let failure = ChatTurnFailure.forFinishedRun(
            stopRequested: false,
            errorMessage: "  \n",
            kind: .harnessError,
            userDeclinedTool: false
        )
        #expect(failure?.reason == ChatTurnFailure.defaultReason(for: .harnessError))
    }

    @Test
    func shortReason_keepsFirstLineAndCapsLength() {
        #expect(ChatTurnFailure.shortReason("\n  First line.\nSecond line") == "First line")
        let long = String(repeating: "x", count: 500)
        let short = ChatTurnFailure.shortReason(long)
        #expect(short.count == ChatTurnFailure.reasonLimit)
        #expect(short.hasSuffix("…"))
    }

    @Test
    func userDeclinedToolResult_isRecognized() {
        #expect(
            ChatTurnFailure.isUserDeclinedToolResult(#"{"ok":false,"kind":"user_denied","message":"Denied"}"#)
        )
        #expect(
            !ChatTurnFailure.isUserDeclinedToolResult(#"{"ok":false,"kind":"execution_error","message":"x"}"#)
        )
        #expect(!ChatTurnFailure.isUserDeclinedToolResult("plain text"))
    }

    @Test
    func attentionLabel_namesTheReason() {
        let label = ChatTurnFailure.attentionLabel(reason: "Rate limited")
        #expect(label.contains("Rate limited"))
        #expect(!label.contains("\u{2014}") && !label.contains("\u{2013}"))
    }

    // MARK: - Set and clear

    private func failure(_ reason: String = "Boom", kind: ChatTurnFailure.Kind = .modelError) -> ChatTurnFailure {
        ChatTurnFailure(kind: kind, reason: reason)
    }

    @Test
    func recordFailure_showsRedXUntilOpened() {
        let monitor = SessionActivityMonitor()
        let id = UUID()

        monitor.recordFailure(id, failure())
        #expect(monitor.indicator(for: id) == .failed(reason: "Boom"))
        // A failure is not live activity: no Stop, no float-to-top.
        #expect(monitor.status(for: id) == nil)

        monitor.noteViewing(id)
        #expect(monitor.indicator(for: id) == nil)
        #expect(monitor.failures.isEmpty)
    }

    @Test
    func recordFailure_onTheViewedChatIsNotKeptButStillPublished() {
        let monitor = SessionActivityMonitor()
        let id = UUID()
        var events: [ChatStatusEvent] = []
        let token = monitor.events.sink { events.append($0) }
        defer { token.cancel() }

        monitor.noteViewing(id)
        monitor.recordFailure(id, failure())
        #expect(monitor.indicator(for: id) == nil)
        #expect(events.count == 1)
        if case .failed(let sessionId, _) = events.first { #expect(sessionId == id) } else { Issue.record("no event") }

        // Looking elsewhere, the next failure is kept.
        monitor.noteViewing(nil)
        monitor.recordFailure(id, failure("Again"))
        #expect(monitor.indicator(for: id) == .failed(reason: "Again"))
    }

    @Test
    func newTurn_clearsTheRedX() {
        let monitor = SessionActivityMonitor()
        let id = UUID()

        monitor.recordFailure(id, failure())
        monitor.reportSession(id, status: .working)
        #expect(monitor.failures[id] == nil)
        #expect(monitor.indicator(for: id) == .working)
    }

    @Test
    func queuedTurn_clearsTheRedX() {
        let monitor = SessionActivityMonitor()
        let id = UUID()

        monitor.recordFailure(id, failure())
        monitor.reportQueued(id, isQueued: true)
        #expect(monitor.failures[id] == nil)
    }

    @Test
    func failureAtRunEnd_survivesTheSessionGoingIdle() {
        let monitor = SessionActivityMonitor()
        let id = UUID()

        // The run records its failure while still streaming, then stops.
        monitor.reportSession(id, status: .working)
        monitor.recordFailure(id, failure())
        monitor.reportSession(id, status: nil)
        #expect(monitor.indicator(for: id) == .failed(reason: "Boom"))
    }

    @Test
    func answeringAQuestion_doesNotClearTheRedX() {
        let monitor = SessionActivityMonitor()
        let id = UUID()

        monitor.reportSession(id, status: .working)
        monitor.recordFailure(id, failure(kind: .approvalTimedOut))
        monitor.reportSession(id, status: .waitingForInput)
        monitor.reportSession(id, status: .working)
        #expect(monitor.failures[id] != nil)
    }

    // MARK: - Precedence

    @Test
    func precedence_waitingThenFailedThenWorking() {
        let monitor = SessionActivityMonitor()
        let id = UUID()

        monitor.reportSession(id, status: .working)
        monitor.recordFailure(id, failure())
        #expect(monitor.indicator(for: id) == .failed(reason: "Boom"))

        monitor.reportAttention(waitingSessionIds: [id])
        #expect(monitor.indicator(for: id) == .waitingForInput)

        monitor.reportAttention(waitingSessionIds: [])
        #expect(monitor.indicator(for: id) == .failed(reason: "Boom"))
    }

    @Test
    func rollUp_ordersWaitingFailedWorking() {
        let failed = SessionActivityMonitor.Status.failed(reason: "x")
        #expect(SessionActivityMonitor.rollUp([.working, failed, .working]) == failed)
        #expect(SessionActivityMonitor.rollUp([failed, .waitingForInput]) == .waitingForInput)
        #expect(SessionActivityMonitor.rollUp([.working]) == .working)
        #expect(!failed.isLive)
        #expect(SessionActivityMonitor.Status.working.isLive)
    }

    // MARK: - Approval timeout

    @Test
    func approvalTimeout_flagsTheChat() {
        let center = AttentionCenter()
        let monitor = SessionActivityMonitor(attention: center)
        let session = UUID()

        let item = AttentionItem(kind: .toolApproval, sessionId: session, title: "Run tool")
        _ = center.raise(item) { _ in }
        _ = center.resolve(id: item.id, with: AttentionResolution(outcome: .timedOut, surface: .system))

        #expect(monitor.failures[session]?.kind == .approvalTimedOut)
        #expect(monitor.indicator(for: session) == .failed(reason: monitor.failures[session]?.reason ?? ""))
    }

    @Test
    func deniedApprovalAndTimedOutQuestion_doNotFlag() {
        let center = AttentionCenter()
        let monitor = SessionActivityMonitor(attention: center)
        let denied = UUID()
        let question = UUID()

        let approval = AttentionItem(kind: .ownerApproval, sessionId: denied, title: "Run tool")
        _ = center.raise(approval) { _ in }
        _ = center.resolve(id: approval.id, with: AttentionProducers.inline(.denied))

        let clarify = AttentionItem(kind: .clarification, sessionId: question, title: "Which?")
        _ = center.raise(clarify) { _ in }
        _ = center.resolve(id: clarify.id, with: AttentionResolution(outcome: .timedOut, surface: .system))

        #expect(monitor.failures.isEmpty)
    }

    // MARK: - Persistence

    private func temporaryStore() -> (ChatTurnFailureStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-status-tests-\(UUID().uuidString)", isDirectory: true)
        return (ChatTurnFailureStore(url: dir.appendingPathComponent("chat-status.json")), dir)
    }

    @Test
    func store_roundTripsFailures() async {
        let (store, dir) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let saved = ChatTurnFailure(kind: .harnessError, reason: "Claude Code exited", failedAt: Date())

        await store.save([id: saved])
        #expect(store.load() == [id: saved])

        await store.save([:])
        #expect(store.load().isEmpty)
    }

    @Test
    func monitor_persistsAndRestoresAcrossRelaunch() async throws {
        let (store, dir) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()

        let first = SessionActivityMonitor(persistence: store)
        first.restoreFailures()
        first.recordFailure(id, failure("Provider down"))
        // Saves run off the main actor; wait for the file.
        for _ in 0 ..< 100 where store.load()[id] == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let relaunched = SessionActivityMonitor(persistence: store)
        #expect(relaunched.indicator(for: id) == nil, "nothing shows before storage is restored")
        relaunched.restoreFailures()
        #expect(relaunched.indicator(for: id) == .failed(reason: "Provider down"))

        relaunched.noteViewing(id)
        for _ in 0 ..< 100 where store.load()[id] != nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(store.load()[id] == nil)
    }

    @Test
    func restore_dropsExpiredFailures() async {
        let (store, dir) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = UUID()
        let recent = UUID()
        let now = Date()
        await store.save(
            [
                old: ChatTurnFailure(
                    kind: .modelError,
                    reason: "old",
                    failedAt: now.addingTimeInterval(-SessionActivityMonitor.failureRetention - 60)
                ),
                recent: ChatTurnFailure(kind: .modelError, reason: "recent", failedAt: now),
            ])

        let monitor = SessionActivityMonitor(persistence: store)
        monitor.restoreFailures(now: now)
        #expect(monitor.failures[old] == nil)
        #expect(monitor.failures[recent]?.reason == "recent")
    }

    // MARK: - Activity sources

    @Test
    func backgroundJob_keepsTheChatRunning() {
        let monitor = SessionActivityMonitor()
        let id = UUID()

        monitor.reportBackgroundJob(id, jobId: "agent:101", running: true)
        monitor.reportBackgroundJob(id, jobId: "agent:102", running: true)
        #expect(monitor.status(for: id) == .working)

        monitor.reportBackgroundJob(id, jobId: "agent:101", running: false)
        #expect(monitor.status(for: id) == .working)
        monitor.reportBackgroundJob(id, jobId: "agent:102", running: false)
        #expect(monitor.status(for: id) == nil)
    }

    @Test
    func backgroundJob_afterAFailedTurnShowsTheRedXFirst() {
        let monitor = SessionActivityMonitor()
        let id = UUID()

        monitor.recordFailure(id, failure())
        monitor.reportBackgroundJob(id, jobId: "agent:7", running: true)
        // The job is not a new turn: the red X stays and outranks the ring.
        #expect(monitor.indicator(for: id) == .failed(reason: "Boom"))
        #expect(monitor.status(for: id) == .working)
    }

    @Test
    func pendingRelay_keepsTheChatRunningUntilDelivered() {
        let monitor = SessionActivityMonitor()
        let a = UUID()
        let b = UUID()

        monitor.reportPendingRelay(sessionIds: [a, b])
        #expect(monitor.status(for: a) == .working)
        #expect(monitor.status(for: b) == .working)

        monitor.reportPendingRelay(sessionIds: [b])
        #expect(monitor.status(for: a) == nil)
        #expect(monitor.status(for: b) == .working)
    }

    @Test
    func inboxPendingSessionIds_listsEachChatWithAQueuedResult() {
        let a = UUID()
        let b = UUID()
        var state = HostContinuationInbox.State()
        for (index, id) in [a, b, a].enumerated() {
            state.entries.append(
                HostContinuationInbox.Entry(
                    id: UUID(),
                    sessionId: id,
                    agentId: nil,
                    text: "done \(index)",
                    createdMs: 0,
                    chain: 1
                )
            )
        }
        #expect(HostContinuationInbox.pendingSessionIds(state) == [a, b])
        #expect(HostContinuationInbox.pendingSessionIds(HostContinuationInbox.State()).isEmpty)
    }

    @Test
    func subagent_workingAndWaitingRollUpToTheParent() {
        let monitor = SessionActivityMonitor()
        let parent = UUID()
        let child = UUID()
        var events: [ChatStatusEvent] = []
        let token = monitor.events.sink { events.append($0) }
        defer { token.cancel() }

        monitor.linkChild(child, toParent: parent)
        #expect(monitor.status(for: parent) == nil, "an idle child adds nothing")

        monitor.reportSession(child, status: .working)
        #expect(monitor.status(for: parent) == .working)

        monitor.reportAttention(waitingSessionIds: [child])
        #expect(monitor.status(for: child) == .waitingForInput)
        #expect(monitor.indicator(for: parent) == .waitingForInput)
        #expect(events.contains(.needsInput(sessionId: parent)))

        monitor.reportAttention(waitingSessionIds: [])
        monitor.reportSession(child, status: nil)
        #expect(monitor.status(for: parent) == nil)

        monitor.reportSession(child, status: .working)
        monitor.unlinkChild(child)
        #expect(monitor.status(for: parent) == nil, "unlinked, the child no longer counts")
        #expect(monitor.parent(of: child) == nil)
    }

    @Test
    func subagent_grandchildQuestionReachesTheTopChat() {
        let monitor = SessionActivityMonitor()
        let top = UUID()
        let middle = UUID()
        let leaf = UUID()

        monitor.linkChild(middle, toParent: top)
        monitor.linkChild(leaf, toParent: middle)
        // A cycle is refused rather than looping.
        monitor.linkChild(top, toParent: leaf)
        #expect(monitor.parent(of: top) == nil)

        monitor.reportAttention(waitingSessionIds: [leaf])
        #expect(monitor.indicator(for: top) == .waitingForInput)
    }

    @Test
    func events_publishFinishedOnlyWithoutAFailure() {
        let monitor = SessionActivityMonitor()
        let clean = UUID()
        let failed = UUID()
        var events: [ChatStatusEvent] = []
        let token = monitor.events.sink { events.append($0) }
        defer { token.cancel() }

        monitor.reportSession(clean, status: .working)
        monitor.reportSession(clean, status: nil)
        monitor.reportSession(failed, status: .working)
        monitor.recordFailure(failed, failure())
        monitor.reportSession(failed, status: nil)

        #expect(events.contains(.finished(sessionId: clean)))
        #expect(!events.contains(.finished(sessionId: failed)))
        #expect(events.contains { if case .failed(failed, _) = $0 { return true } else { return false } })
    }
}
