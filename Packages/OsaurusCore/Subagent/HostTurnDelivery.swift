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
    /// What an owner's message from the phone is sent with; nil for text the
    /// host wrote (`ChatSession.take`).
    var owner: OwnerTurn?
    /// Why the chat can never take the message, when that is so.
    var rejection: ChatMessageRecord.Reason?
    /// An access key of the owner's messages is not known to be good any
    /// more. The queue finds out which.
    var isKeyRefused = false
    /// The transcript, when some of the owner's messages turned out to be in
    /// it already. Nothing was sent then.
    var alreadySentIn: [ChatTurnData]?
    /// The turn is in the transcript, or is being put there: too late to
    /// withdraw it.
    private(set) var isClaimed = false
    private(set) var isWithdrawn = false
    private var taken: Bool?
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    init(turnId: UUID?) { self.turnId = turnId }

    func claim() { isClaimed = true }

    /// The sender takes the text back; a run being prepared for it ends.
    func withdraw() {
        guard !isClaimed else { return }
        isWithdrawn = true
        settle(false)
    }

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

    /// What an agent's message starts the turn with (`AgentTrustStore`). Nil
    /// for the host's own text, which leaves the chat as it is.
    var trust: AgentTurnTrust?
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
        trust: AgentTurnTrust? = nil,
        done: @escaping @MainActor (HostTurnOutcome) -> Void
    ) {
        // The owner's own messages from the phone go ahead of host text.
        guard !ChatMessageQueue.shared.goesFirst(in: sessionId) else { return done(.busy) }
        let ticket = HostTurnTicket(turnId: turnId)
        ticket.trust = trust
        offer(ticket, text: text, to: sessionId, done: done)
    }

    /// The same for a turn with a ticket of its caller's.
    static func offer(
        _ ticket: HostTurnTicket,
        text: String,
        to sessionId: UUID,
        done: @escaping @MainActor (HostTurnOutcome) -> Void
    ) {
        guard !offering.contains(sessionId), let turnId = ticket.turnId else { return done(.busy) }
        // It would limit the chat, which restarts its harness and ends the
        // subagents that harness still runs. The nudge at their end offers again.
        if ticket.trust?.isLimited == true, AgentTrustStore.shared.turnTrust(ofChat: sessionId)?.isLimited != true,
            SessionActivityMonitor.shared.harnessWorksInBackground(sessionId)
        {
            return done(.busy)
        }
        if openResting.contains(sessionId), isResting(sessionId) { return done(.busy) }
        if let live = openSession(sessionId) ?? askingSession(sessionId, for: ticket) {
            switch live.take(ticket, text: text) {
            case .taken:
                clearRest(sessionId)
                return done(.accepted)
            case .refused: return done(.busy)
            case .settling: break
            }
            offering.insert(sessionId)
            Task { @MainActor in
                let taken = await live.settled(ticket)
                offering.remove(sessionId)
                let failed = ticket.failed
                if taken {
                    clearRest(sessionId)
                } else if !ticket.isKeyRefused, failed || live.returnedHostTurn == turnId {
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
            let outcome = await offerToStored(text, turnId: turnId, ticket: ticket, sessionId: sessionId)
            offering.remove(sessionId)
            done(outcome)
        }
    }

    /// The session of a chat run in the background that ended its turn with a
    /// question. The owner's next message answers it, as if typed there.
    private static func askingSession(_ id: UUID, for ticket: HostTurnTicket) -> ChatSession? {
        guard ticket.owner != nil, let task = BackgroundTaskManager.shared.backgroundTasks[id],
            task.status == .waitingForInput, !task.isInboundRun, let session = task.chatSession,
            session.awaitingClarify != nil
        else { return nil }
        return session
    }

    private static func offerToStored(
        _ text: String,
        turnId: UUID,
        ticket: HostTurnTicket,
        sessionId: UUID
    ) async -> HostTurnOutcome {
        let session: ChatSessionData
        switch await stored(sessionId) {
        case .found(let data):
            session = data
            if let ids = ticket.owner?.messageIds,
                data.turns.contains(where: { turn in ids.contains { turn.holds(phoneMessage: $0) } })
            {
                ticket.alreadySentIn = data.turns
                return .busy
            }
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
            guard ticket.owner == nil else {
                ticket.rejection = .hostedElsewhere
                return .busy
            }
            // Another Mac answers this chat: the turn is written as a
            // request to it, and nothing runs here.
            let copy = ChatSession()
            copy.hasComposer = false
            copy.load(from: session)
            return answer(copy.takeHostTurn(text, turnId: turnId) == .taken, from: sessionId)
        }
        if ticket.owner != nil { return await continueStored(session, text: text, as: ticket) }
        return await continueStored(session, text: text, turnId: turnId, trust: ticket.trust)
    }

    /// Continues a closed chat: as a hosted run when other devices see it,
    /// else as any local chat. `text` empty and `turnId` nil continues from
    /// a tool row. The run uses the chat's own agent as stored now.
    static func continueStored(
        _ session: ChatSessionData,
        text: String,
        turnId: UUID?,
        ownTurn: HarnessOwnTurn? = nil,
        trust: AgentTurnTrust? = nil
    ) async -> HostTurnOutcome {
        guard !isResting(session.id) else { return .busy }
        let ticket = HostTurnTicket(turnId: turnId)
        ticket.ownTurn = ownTurn
        ticket.trust = trust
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

    /// Continues a closed chat with the owner's next message, the way a
    /// dispatch naming the chat does.
    private static func continueStored(
        _ session: ChatSessionData,
        text: String,
        as ticket: HostTurnTicket
    ) async -> HostTurnOutcome {
        guard !ticket.isWithdrawn else { return .busy }
        let external = ticket.owner?.external ?? false
        var request = DispatchSessionContinuation.request(
            prompt: text,
            agentId: session.agentId ?? Agent.defaultId,
            sessionId: session.id,
            externalSurface: external,
            attachments: ticket.owner?.attachments ?? []
        )
        request.hostTurn = ticket
        let handle = await ChatExecutionContext.$isExternalSurface.withValue(external) {
            await BackgroundTaskManager.shared.dispatchChat(request)
        }
        // A refusal nothing explains counts as a failed try, so that it ends.
        func answered(_ taken: Bool, failed: Bool = false) -> HostTurnOutcome {
            let mustWait =
                openSession(session.id) != nil
                || ChatMessageQueue.blocker(of: session.id, model: ticket.owner?.model) != nil
            return answer(taken, failed: failed || !mustWait, from: session.id)
        }
        guard handle != nil else { return answered(false) }
        let taken = await ticket.wasTaken()
        guard !ticket.isWithdrawn, !ticket.isKeyRefused, ticket.rejection == nil, ticket.alreadySentIn == nil else {
            return .busy
        }
        return answered(taken, failed: ticket.failed)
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

    static func isResting(_ sessionId: UUID) -> Bool {
        guard let until = resting[sessionId] else { return false }
        if until > Date() { return true }
        resting[sessionId] = nil
        return false
    }

    /// Whether an offer to the chat would only be refused for its rest.
    static func mustRest(_ sessionId: UUID) -> Bool {
        (openSession(sessionId) == nil || openResting.contains(sessionId)) && isResting(sessionId)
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

    /// Whether the chat really is not on this Mac: `missing` alone can come
    /// from a read of a store that opened only after it, before the chat list
    /// was read from it. This one asks an open store, for both.
    static func isGone(_ id: UUID) async -> Bool {
        guard ConversationStores.current.isOpenNonBlocking, case .missing = await stored(id) else { return false }
        let listed = await ChatSessionStore.loadAllAsync()
        return ConversationStores.current.isOpenNonBlocking && !listed.contains { $0.id == id }
            && !ChatSessionsManager.shared.sessions.contains { $0.id == id } && openSession(id) == nil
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
            // In a task of its own: this one may carry the ended run's context.
            await Task.detached { @MainActor in ChatMessageQueue.shared.retry() }.value
            HostContinuationInbox.shared.retry()
            ChatRelayService.shared.retry()
            HarnessOwnTurns.retry()
        }
    }
}
