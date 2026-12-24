// Copyright © 2026 osaurus.

import Foundation
import os

/// Reports whether a host turn handed to a background run was taken by its
/// chat. A run can wait for a slot, be stopped before it starts, or find the
/// chat unable to take the turn, so a dispatch handle alone proves nothing.
@MainActor
final class HostTurnTicket {
    /// The id the user turn gets, so it can be found in the transcript. Nil
    /// for a run that continues the chat without a new turn.
    let turnId: UUID?
    private var taken: Bool?
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    init(turnId: UUID?) { self.turnId = turnId }

    /// The first answer stands.
    func settle(_ taken: Bool) {
        guard self.taken == nil else { return }
        self.taken = taken
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume(returning: taken) }
    }

    func wasTaken() async -> Bool {
        if let taken { return taken }
        return await withCheckedContinuation { waiters.append($0) }
    }

    /// The chat began the turn and lost it, unlike one that could not take it
    /// yet. Set before `settle`.
    var failed = false

    /// The run shows this turn of the chat's harness instead of sending text.
    var ownTurn: HarnessOwnTurn?
}

/// What came of offering a host turn to a chat.
enum HostTurnOutcome: Equatable, Sendable {
    /// The turn is in the chat's transcript and its run started.
    case accepted
    /// The chat can't take it now. Nothing changed: offer it again later.
    case busy
    /// The chat began the turn, but its run ended without taking the text:
    /// the harness could not start, quit or refused it. The text is still the
    /// caller's, to offer again or give up on.
    case failed
    /// The chat was deleted, or its agent can't run on this Mac any more.
    case gone
}

/// Puts a host-authored turn (a chat relay message, a finished process) into
/// a chat, open or closed, and says whether the chat really took it. Callers
/// keep the text until then. One offer per chat at a time.
@MainActor
enum HostTurnDelivery {
    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "host.turn")

    private static var offering: Set<UUID> = []
    private static var nudged = false
    /// Closed chats that refused a run once it had started, until when they
    /// are left alone. Each refused run ends with a nudge, so without a rest
    /// it would be started over and over.
    private static var resting: [UUID: Date] = [:]
    private static let restAfterRefusal: TimeInterval = 20
    /// The rest doubles with every refusal in a row, up to this: a runtime
    /// that can't start is tried again, but never in a loop.
    private static let maxRest: TimeInterval = 600
    private static var refusals: [UUID: Int] = [:]
    /// Open chats rest only after their harness didn't take a turn.
    private static var openResting: Set<UUID> = []

    /// The chat's session in a window or held by another live surface.
    static func openSession(_ id: UUID) -> ChatSession? {
        LiveChatSessionRegistry.shared.liveSession(for: id) ?? ChatWindowManager.shared.session(forSessionId: id)
    }

    /// Offers `text` to the chat. `done` is called once: before this returns
    /// when an open chat answers at once, else later.
    static func offer(
        _ text: String,
        turnId: UUID,
        to sessionId: UUID,
        done: @escaping @MainActor (HostTurnOutcome) -> Void
    ) {
        guard !offering.contains(sessionId) else { return done(.busy) }
        if openResting.contains(sessionId), isResting(sessionId) { return done(.busy) }
        if let live = openSession(sessionId) {
            switch live.takeHostTurn(text, turnId: turnId) {
            case .taken:
                clearRest(sessionId)
                return done(.accepted)
            case .refused: return done(.busy)
            case .settling: break
            }
            offering.insert(sessionId)
            Task { @MainActor in
                let taken = await live.hostTurnSettled(turnId)
                offering.remove(sessionId)
                let failed = live.failedHostTurn == turnId
                if taken {
                    clearRest(sessionId)
                } else if failed || live.returnedHostTurn == turnId {
                    openResting.insert(sessionId)
                    _ = answer(false, from: sessionId)
                }
                done(taken ? .accepted : failed ? .failed : .busy)
            }
            return
        }
        // A background run has it: no need to read the transcript to know.
        guard BackgroundTaskManager.shared.backgroundTasks[sessionId]?.status.isActive != true,
            !RemoteSessionContinuation.isPhoneReplying(sessionId), !isResting(sessionId)
        else { return done(.busy) }
        offering.insert(sessionId)
        Task { @MainActor in
            let outcome = await offerToStored(text, turnId: turnId, sessionId: sessionId)
            offering.remove(sessionId)
            done(outcome)
        }
    }

    private static func offerToStored(_ text: String, turnId: UUID, sessionId: UUID) async -> HostTurnOutcome {
        let session: ChatSessionData
        switch await stored(sessionId) {
        case .found(let data): session = data
        case .unreadable: return .busy
        case .missing: return .gone
        }
        if session.turns.contains(where: { $0.id == turnId }) { return .accepted }
        // Opened while it was read: the next offer goes to the open copy.
        guard openSession(sessionId) == nil else {
            nudge()
            return .busy
        }
        if let host = session.hostDevice, !host.isEmpty, host != SyncService.shared.core?.deviceKey() {
            // Another Mac answers this chat: the turn is written as a
            // request to it, and nothing runs here.
            let copy = ChatSession()
            copy.hasComposer = false
            copy.load(from: session)
            return answer(copy.takeHostTurn(text, turnId: turnId) == .taken, from: sessionId)
        }
        return await continueStored(session, text: text, turnId: turnId)
    }

    /// Continues a closed chat: as a hosted run when other devices see it,
    /// else as any local chat. `text` empty and `turnId` nil continues from
    /// a tool row. The run uses the chat's own agent as stored now.
    static func continueStored(
        _ session: ChatSessionData,
        text: String,
        turnId: UUID?,
        ownTurn: HarnessOwnTurn? = nil
    ) async -> HostTurnOutcome {
        guard !isResting(session.id) else { return .busy }
        let ticket = HostTurnTicket(turnId: turnId)
        ticket.ownTurn = ownTurn
        switch await SyncHostRunner.shared.continueWithHostText(text, sessionId: session.id, hostTurn: ticket) {
        case .started:
            let taken = await ticket.wasTaken()
            return answer(taken, failed: ticket.failed, from: session.id)
        case .busy: return .busy
        case .refused: return .gone
        case .notSynced: break
        }
        var request = DispatchRequest(
            prompt: text,
            agentId: session.agentId,
            showToast: false,
            source: .chat,
            continueSessionId: session.id,
            taskIntent: .hostContinuation,
            generationOverrides: ChatTurnOverrides()
        )
        request.hostTurn = ticket
        guard await BackgroundTaskManager.shared.dispatchChat(request) != nil else { return .busy }
        let taken = await ticket.wasTaken()
        return answer(taken, failed: ticket.failed, from: session.id)
    }

    /// Shows a turn the chat's harness started itself as a reply in the
    /// chat, open or closed.
    static func offer(_ ownTurn: HarnessOwnTurn) async -> HostTurnOutcome {
        let sessionId = ownTurn.chatId
        guard !offering.contains(sessionId) else { return .busy }
        if let live = openSession(sessionId) { return live.takeOwnTurn(ownTurn) ? .accepted : .busy }
        guard BackgroundTaskManager.shared.backgroundTasks[sessionId]?.status.isActive != true,
            !RemoteSessionContinuation.isPhoneReplying(sessionId), !isResting(sessionId)
        else { return .busy }
        offering.insert(sessionId)
        defer { offering.remove(sessionId) }
        switch await stored(sessionId) {
        case .unreadable: return .busy
        case .missing: return .gone
        case .found(let session):
            guard openSession(sessionId) == nil else { return .busy }
            return await continueStored(session, text: "", turnId: nil, ownTurn: ownTurn)
        }
    }

    private static func answer(_ taken: Bool, failed: Bool = false, from sessionId: UUID) -> HostTurnOutcome {
        if taken {
            clearRest(sessionId)
        } else {
            let count = min(refusals[sessionId, default: 0], 10)
            refusals[sessionId] = count + 1
            resting[sessionId] = Date().addingTimeInterval(min(restAfterRefusal * pow(2, Double(count)), maxRest))
        }
        return taken ? .accepted : failed ? .failed : .busy
    }

    /// The chat takes turns again, or the owner asked to try now.
    static func clearRest(_ sessionId: UUID) {
        resting[sessionId] = nil
        refusals[sessionId] = nil
        openResting.remove(sessionId)
    }

    private static func isResting(_ sessionId: UUID) -> Bool {
        guard let until = resting[sessionId] else { return false }
        if until > Date() { return true }
        resting[sessionId] = nil
        return false
    }

    // MARK: - Reading the stored chat

    enum StoredChat {
        case found(ChatSessionData)
        /// The store is not open yet, or could not read the chat.
        case unreadable
        case missing
    }

    static func stored(_ id: UUID) async -> StoredChat {
        let store = ConversationStores.current
        let data = await Task.detached(priority: .utility, operation: { store.loadSession(id: id) }).value
        if let data { return .found(data) }
        // Missing only when every place that would know agrees.
        guard store.isOpenNonBlocking, ChatSessionStore.pendingSave(id: id) == nil, openSession(id) == nil,
            !ChatSessionsManager.shared.sessions.contains(where: { $0.id == id })
        else { return .unreadable }
        return .missing
    }

    /// Whether the turn is in the stored transcript, so a crash can't lose
    /// it. The store reads after its queued writes.
    static func isSaved(turnId: UUID, in sessionId: UUID) async -> Bool {
        guard case .found(let data) = await stored(sessionId) else { return false }
        return data.turns.contains { $0.id == turnId }
    }

    // MARK: - Trying again

    /// Something a chat was waiting on ended (a turn, a transcript load, a
    /// question, compaction, a phone or background run): everything kept for
    /// chats is offered again. Runs after the current work, so a message the
    /// person queued has already gone first.
    static func nudge() {
        guard !nudged else { return }
        nudged = true
        Task { @MainActor in
            nudged = false
            HostContinuationInbox.shared.retry()
            ChatRelayService.shared.retry()
            HarnessOwnTurns.retry()
        }
    }
}
