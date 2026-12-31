//
//  SessionActivityMonitor.swift
//  osaurus
//
//  Observable "session id → live activity" map for the History sidebar.
//
//  Live run state is otherwise keyed by objects, not persisted session ids:
//  windowed runs live on per-window `ChatSession` instances and detached runs
//  in `BackgroundTaskManager.backgroundTasks`. This monitor aggregates both
//  into a single published dictionary the sidebar can observe to show an
//  animated "working" ring, a "needs your input" state, float active rows to
//  the top, and offer a per-row Stop.
//
//  Updates are push-based:
//  - Every `ChatSession` reports its own status (streaming / pre-send
//    handshake → working; mounted clarify/secret prompt card → waiting).
//    This covers windowed AND detached runs, since a background task retains
//    the same `ChatSession` object.
//  - `BackgroundTaskState` additionally reports `.queued` registry tasks,
//    whose session isn't streaming yet and therefore reports nothing itself.
//  - `AttentionCenter`'s pending blocking items mark their session waiting:
//    an owner approval on a hosted run, a tool approval in its own panel, a
//    workflow form. Waiting outranks working, since the run can't go on
//    without an answer.
//  - Work a chat owns after its turn: background sandbox jobs it started
//    (`reportBackgroundJob`), results queued for it in
//    `HostContinuationInbox` (`reportPendingRelay`), and delegated subagent
//    chats (`linkChild`), whose working or waiting state rolls up to the
//    parent. A harness process still running background tasks, or a turn
//    of its own, reports through `reportBackgroundJob`
//    (`HarnessActivityRelay`).
//
//  Separately from live activity, a chat whose turn ended in an error the
//  user must see carries a `ChatTurnFailure` (the red X) until the user
//  opens it or a new turn starts in it. `indicators` merges both for
//  display: waiting on you first, then failed, then working. `events`
//  publishes each failure, each start of waiting and each finish, the hook
//  for desktop notifications.
//

import Combine
import Foundation

@MainActor
final class SessionActivityMonitor: ObservableObject {
    static let shared = SessionActivityMonitor(attention: .shared, persistence: .shared)

    enum Status: Equatable {
        /// A run is executing (streaming, warming up, or queued for a slot),
        /// or work the chat owns is still going (a background job, a queued
        /// result, a subagent chat).
        case working
        /// The run is paused on a user response (clarify / secret prompt,
        /// an approval, a workflow form), its own or a subagent chat's.
        case waitingForInput
        /// The last turn ended in an error the user must see. Only in
        /// `indicators`, never in `statuses`.
        case failed(reason: String)

        /// Working or waiting: something is running, so Stop applies.
        var isLive: Bool {
            if case .failed = self { return false }
            return true
        }

        /// Display rank when several states apply: waiting on the user,
        /// then failed, then working.
        fileprivate var precedence: Int {
            switch self {
            case .waitingForInput: return 2
            case .failed: return 1
            case .working: return 0
            }
        }
    }

    /// Live activity per persisted session id (working / waiting only).
    /// Absent key means idle. Drives ordering, archived-row retention and
    /// Stop.
    @Published private(set) var statuses: [UUID: Status] = [:]
    /// Chats whose last turn failed and that the user hasn't opened since.
    @Published private(set) var failures: [UUID: ChatTurnFailure] = [:]
    /// What each row, tab and agent icon shows: `statuses` merged with
    /// `failures` by precedence.
    @Published private(set) var indicators: [UUID: Status] = [:]

    /// Every failure, start of waiting and finish, in order. Subscribers run
    /// on the main actor.
    let events = PassthroughSubject<ChatStatusEvent, Never>()
    /// Each turn a chat ends and how it ended, whatever it still has running
    /// (`events` says `.finished` only once the whole chat is idle).
    let turnEnds = PassthroughSubject<(sessionId: UUID, outcome: ChatReplyEnd.Outcome), Never>()
    /// Each chat the user comes to look at.
    let viewed = PassthroughSubject<UUID, Never>()

    /// Status reported by the live `ChatSession` driving each session id.
    private var sessionReported: [UUID: Status] = [:]
    /// Session ids of registry tasks still queued for an execution slot.
    private var queuedSessionIds: Set<UUID> = []
    /// Session ids with a pending blocking attention item.
    private var attentionWaitingIds: Set<UUID> = []
    /// Background jobs still running, per launching session.
    private var backgroundJobs: [UUID: Set<String>] = [:]
    /// Sessions with a result queued in `HostContinuationInbox`.
    private var pendingRelayIds: Set<UUID> = []
    /// Delegated child session → the parent chat that is waiting on it.
    private var parents: [UUID: UUID] = [:]
    private var children: [UUID: Set<UUID>] = [:]
    /// The chat the user is looking at (frontmost window, active tab, app
    /// active), if any. A failure there is seen at once and not kept.
    private(set) var viewingSessionId: UUID?

    private var attentionCancellable: AnyCancellable?
    private var attentionObserver: UUID?
    private weak var attentionCenter: AttentionCenter?
    private let persistence: ChatTurnFailureStore?
    /// False until `restoreFailures` read the file; saves wait for it so
    /// an early failure can't overwrite the saved ones.
    private var restored = false
    /// The newest queued save; each save waits for the one before it, so
    /// the file always ends at the newest state.
    private var lastSave: Task<Void, Never>?

    /// Tests pass no center and drive `reportAttention` directly, and no
    /// persistence unless they test it.
    init(attention: AttentionCenter? = nil, persistence: ChatTurnFailureStore? = nil) {
        self.persistence = persistence
        restored = persistence == nil
        attentionCenter = attention
        attentionCancellable = attention?.$pending.sink { [weak self] pending in
            MainActor.assumeIsolated {
                self?.reportAttention(waitingSessionIds: Self.waitingSessionIds(in: pending))
            }
        }
        attentionObserver = attention?.observe { [weak self] event in
            guard let self, let sessionId = Self.timedOutApprovalSessionId(event) else { return }
            self.recordFailure(
                sessionId,
                ChatTurnFailure(
                    kind: .approvalTimedOut, reason: ChatTurnFailure.defaultReason(for: .approvalTimedOut)))
        }
    }

    func status(for sessionId: UUID) -> Status? {
        statuses[sessionId]
    }

    /// What the row for `sessionId` shows, by precedence.
    func indicator(for sessionId: UUID) -> Status? {
        indicators[sessionId]
    }

    /// Called by `ChatSession` whenever its own activity changes, and by
    /// `InboundSharedRunBridge` for the read-only transcript of a run hosted
    /// for a remote caller (that session never streams itself).
    /// `nil` clears the session's contribution (run finished / stopped).
    /// A session going from idle to working is a new turn: its red X clears.
    func reportSession(_ sessionId: UUID, status: Status?) {
        let status = status?.isLive == false ? nil : status
        let previous = sessionReported[sessionId]
        if previous == status { return }
        if let status {
            sessionReported[sessionId] = status
        } else {
            sessionReported.removeValue(forKey: sessionId)
        }
        if previous == nil, status == .working { clearFailure(sessionId) }
        rebuild(sessionId)
    }

    func reportTurnEnd(_ sessionId: UUID, outcome: ChatReplyEnd.Outcome) {
        turnEnds.send((sessionId, outcome))
    }

    /// A reply of the chat's own is running or queued. Background work and
    /// subagent chats don't count.
    func isReplying(_ sessionId: UUID) -> Bool {
        sessionReported[sessionId] == .working || queuedSessionIds.contains(sessionId)
    }

    /// Called by `BackgroundTaskState` on status transitions so queued
    /// dispatches surface as working before their stream starts.
    func reportQueued(_ sessionId: UUID, isQueued: Bool) {
        let changed =
            isQueued
            ? queuedSessionIds.insert(sessionId).inserted
            : queuedSessionIds.remove(sessionId) != nil
        guard changed else { return }
        if isQueued { clearFailure(sessionId) }
        rebuild(sessionId)
    }

    /// A background job the chat started began (`running`) or ended.
    /// `jobId` is any id unique among the chat's jobs.
    func reportBackgroundJob(_ sessionId: UUID, jobId: String, running: Bool) {
        var jobs = backgroundJobs[sessionId] ?? []
        let changed = running ? jobs.insert(jobId).inserted : jobs.remove(jobId) != nil
        guard changed else { return }
        backgroundJobs[sessionId] = jobs.isEmpty ? nil : jobs
        rebuild(sessionId)
    }

    /// Whether the chat's harness still works on its own, on background
    /// subagents for example (`HarnessActivityRelay`).
    func harnessWorksInBackground(_ sessionId: UUID) -> Bool {
        backgroundJobs[sessionId]?.contains(HarnessActivityRelay.jobId) == true
    }

    /// Replaces the set of sessions with a pending blocking attention item.
    func reportAttention(waitingSessionIds: Set<UUID>) {
        guard waitingSessionIds != attentionWaitingIds else { return }
        let changed = waitingSessionIds.symmetricDifference(attentionWaitingIds)
        attentionWaitingIds = waitingSessionIds
        for id in changed { rebuild(id) }
    }

    /// Replaces the set of chats with a result queued for delivery.
    func reportPendingRelay(sessionIds: Set<UUID>) {
        guard sessionIds != pendingRelayIds else { return }
        let changed = sessionIds.symmetricDifference(pendingRelayIds)
        pendingRelayIds = sessionIds
        for id in changed { rebuild(id) }
    }

    /// `child` is a delegated subagent chat `parent` is waiting on: the
    /// child's working or waiting state shows on the parent too.
    func linkChild(_ child: UUID, toParent parent: UUID) {
        guard child != parent, parents[child] != parent, !isAncestor(child, of: parent) else { return }
        if let old = parents[child] { unlinkChild(child, from: old) }
        parents[child] = parent
        children[parent, default: []].insert(child)
        rebuild(parent)
    }

    /// The parent stopped waiting on `child` (it finished, failed or was
    /// cancelled).
    func unlinkChild(_ child: UUID) {
        guard let parent = parents[child] else { return }
        unlinkChild(child, from: parent)
        rebuild(parent)
    }

    /// The parent chat waiting on `sessionId`, if it is a linked subagent.
    func parent(of sessionId: UUID) -> UUID? {
        parents[sessionId]
    }

    private func unlinkChild(_ child: UUID, from parent: UUID) {
        parents.removeValue(forKey: child)
        children[parent]?.remove(child)
        if children[parent]?.isEmpty == true { children.removeValue(forKey: parent) }
    }

    private func isAncestor(_ candidate: UUID, of id: UUID) -> Bool {
        var seen: Set<UUID> = []
        var current = parents[id]
        while let next = current, seen.insert(next).inserted {
            if next == candidate { return true }
            current = parents[next]
        }
        return false
    }

    // MARK: - Failures

    /// Flags `sessionId` failed. Not kept when the user is looking at the
    /// chat (they see the error in the transcript), but always published
    /// on `events`.
    func recordFailure(_ sessionId: UUID, _ failure: ChatTurnFailure) {
        if sessionId != viewingSessionId, failures[sessionId] != failure {
            failures[sessionId] = failure
            rebuildIndicator(sessionId)
            persist()
        }
        events.send(.failed(sessionId: sessionId, failure: failure))
    }

    /// Clears the red X (the user opened the chat or a new turn started).
    func clearFailure(_ sessionId: UUID) {
        guard failures.removeValue(forKey: sessionId) != nil else { return }
        rebuildIndicator(sessionId)
        persist()
    }

    /// The chat the user now looks at (nil: none, or Osaurus isn't
    /// frontmost). Opening or focusing a chat clears its red X.
    func noteViewing(_ sessionId: UUID?) {
        viewingSessionId = sessionId
        guard let sessionId else { return }
        clearFailure(sessionId)
        viewed.send(sessionId)
    }

    /// A saved red X older than this is dropped at launch, so a chat
    /// deleted or never reopened doesn't keep an entry forever.
    static let failureRetention: TimeInterval = 30 * 24 * 3600

    /// Reads the saved failures once storage is available, keeping any
    /// recorded meanwhile.
    func restoreFailures(now: Date = Date()) {
        guard !restored, let persistence else { return }
        restored = true
        let saved = persistence.load()
        for (id, failure) in saved
        where failures[id] == nil && id != viewingSessionId
            && now.timeIntervalSince(failure.failedAt) < Self.failureRetention
        {
            failures[id] = failure
            rebuildIndicator(id)
        }
        // Always written once: drops expired entries from the file.
        persist()
    }

    private func persist() {
        guard restored, let persistence else { return }
        let snapshot = failures
        let previous = lastSave
        lastSave = Task {
            await previous?.value
            await persistence.save(snapshot)
        }
    }

    // MARK: - Roll-ups

    /// One status for several sessions (an agent's row): waiting on the
    /// owner outranks a failure, which outranks working, so a row never
    /// hides a question or an error behind a spinner.
    nonisolated static func rollUp(_ statuses: some Sequence<Status>) -> Status? {
        var rolled: Status?
        for status in statuses {
            if status == .waitingForInput { return .waitingForInput }
            if rolled.map({ status.precedence > $0.precedence }) ?? true { rolled = status }
        }
        return rolled
    }

    static func waitingSessionIds(in pending: [AttentionItem]) -> Set<UUID> {
        Set(pending.lazy.filter { $0.kind.isBlocking }.compactMap(\.sessionId))
    }

    /// Approval kinds whose timeout ends the request unanswered.
    static let approvalKinds: Set<AttentionKind> = [.toolApproval, .ownerApproval, .configApproval, .computerUse]

    /// The session of an approval that just timed out, if `event` is one.
    static func timedOutApprovalSessionId(_ event: AttentionEvent) -> UUID? {
        guard case .resolved(let item) = event, approvalKinds.contains(item.kind),
            case .resolved(let resolution) = item.state, resolution.outcome == .timedOut
        else { return nil }
        return item.sessionId
    }

    /// Whether a pending blocking attention item for `sessionId` or one of
    /// its linked subagent chats already went to the desktop channel.
    func hasDesktopAttention(for sessionId: UUID) -> Bool {
        guard let center = attentionCenter else { return false }
        var ids: Set<UUID> = [sessionId]
        var frontier = [sessionId]
        while let next = frontier.popLast() {
            for child in children[next] ?? [] where ids.insert(child).inserted { frontier.append(child) }
        }
        return center.pending.contains { item in
            item.kind.isBlocking && item.sessionId.map(ids.contains) == true
                && item.deliveredTo.contains(NotificationChannelID.desktop.rawValue)
        }
    }

    // MARK: - Merge

    private func liveStatus(_ sessionId: UUID) -> Status? {
        let childStatuses = (children[sessionId] ?? []).compactMap { statuses[$0] }
        if attentionWaitingIds.contains(sessionId) || sessionReported[sessionId] == .waitingForInput
            || childStatuses.contains(.waitingForInput)
        {
            return .waitingForInput
        }
        let working =
            sessionReported[sessionId] == .working || queuedSessionIds.contains(sessionId)
            || backgroundJobs[sessionId] != nil || pendingRelayIds.contains(sessionId)
            || !childStatuses.isEmpty
        return working ? .working : nil
    }

    private func rebuild(_ sessionId: UUID) {
        var visited: Set<UUID> = []
        var next: UUID? = sessionId
        while let id = next, visited.insert(id).inserted {
            let merged = liveStatus(id)
            let previous = statuses[id]
            guard previous != merged else { return }
            if let merged {
                statuses[id] = merged
            } else {
                statuses.removeValue(forKey: id)
            }
            rebuildIndicator(id)
            if merged == .waitingForInput {
                events.send(.needsInput(sessionId: id))
            } else if merged == nil, failures[id] == nil {
                events.send(.finished(sessionId: id))
            }
            next = parents[id]
        }
    }

    private func rebuildIndicator(_ sessionId: UUID) {
        let failure = failures[sessionId].map { Status.failed(reason: $0.reason) }
        let merged = Self.rollUp([statuses[sessionId], failure].compactMap { $0 })
        guard indicators[sessionId] != merged else { return }
        if let merged {
            indicators[sessionId] = merged
        } else {
            indicators.removeValue(forKey: sessionId)
        }
    }

    /// Stop the run driving `sessionId`, wherever it lives. Detached
    /// registry tasks go through `cancelTask` so the task row is marked
    /// cancelled (which also stops the session); windowed runs call the
    /// session's own `stop()`.
    func stop(sessionId: UUID) {
        if let task = BackgroundTaskManager.shared.liveTask(forSessionId: sessionId) {
            BackgroundTaskManager.shared.cancelTask(task.id)
            return
        }
        ChatWindowManager.shared.session(forSessionId: sessionId)?.stop()
    }
}

// MARK: - Sidebar Ordering

/// Pure ordering helper for the sidebar list: active sessions first, then
/// pinned, then the rest, preserving the incoming (recency-descending) order
/// within each tier. Extracted from the view for unit testing.
enum SessionActivityOrdering {
    static func ordered(
        _ list: [ChatSessionData],
        activeIds: Set<UUID>
    ) -> [ChatSessionData] {
        guard !activeIds.isEmpty || list.contains(where: { $0.pinned }) else { return list }
        var active: [ChatSessionData] = []
        var pinned: [ChatSessionData] = []
        var rest: [ChatSessionData] = []
        for session in list {
            if activeIds.contains(session.id) {
                active.append(session)
            } else if session.pinned {
                pinned.append(session)
            } else {
                rest.append(session)
            }
        }
        return active + pinned + rest
    }
}
