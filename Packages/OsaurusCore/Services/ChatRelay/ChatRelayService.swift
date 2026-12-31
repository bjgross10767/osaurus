// Copyright © 2026 osaurus.

import Foundation
import os

/// One chat sending a message to another by id. The decisions live in
/// `ChatRelayEngine`; this wires it to the app:
///   - a delivery goes through `HostTurnDelivery`, the path a finished
///     background process also takes back to its chat (open: sent as a turn;
///     closed: continued headless), which says whether the chat took it;
///   - a message stays in the engine's queue, on disk, until it is in the
///     receiver's stored transcript. It is offered again whenever a chat may
///     have become free (`HostTurnDelivery.nudge`), when a pacing delay
///     ends, every `queueRetryInterval` while anything waits, and at launch;
///   - an automatic acknowledgement is appended to the sender's transcript
///     without starting a run;
///   - `ChatSession` reports human-typed turns (`noteHumanTurn`) and turn
///     ends (`turnEnded`).
/// Pending replies (with any `chat_hold`), pacing counts, unwritten
/// acknowledgements and queued messages are kept in
/// `chat-history/chat-relay.json`. `waitingCounts` drives the sidebar's
/// waiting-messages badge.
@MainActor
final class ChatRelayService: ObservableObject {
    static let shared = ChatRelayService()

    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "chat.relay")

    private let sink = ChatRelayLiveSink()
    private lazy var engine = makeEngine(state: Self.loadState())
    private var started = false
    private var holdTimer: Task<Void, Never>?
    private var queueTimer: Task<Void, Never>?
    private var queueTimerFires = Date.distantFuture
    /// How often held messages are checked for a passed deadline.
    static let holdCheckInterval: Duration = .seconds(600)
    /// The longest a queued message waits before it is offered again. The
    /// events that free a chat normally come first.
    static let queueRetryInterval: TimeInterval = 30

    /// Messages waiting to be handed to each chat, by chat id.
    @Published private(set) var waitingCounts: [UUID: Int] = [:]

    private init() {}

    private func makeEngine(state: ChatRelayState) -> ChatRelayEngine {
        ChatRelayEngine(
            state: state,
            sink: sink,
            persist: { [weak self] state in
                ChatRelayStore.save(state)
                self?.stateChanged()
            }
        )
    }

    /// The saved state, without messages the host inbox also holds. An
    /// earlier version passed messages on to the inbox, in a separate file,
    /// so quitting between the two writes left a message in both.
    private static func loadState() -> ChatRelayState {
        var state = ChatRelayStore.load()
        state.queued.removeAll { HostContinuationInbox.shared.holds(text: $0.text, for: $0.message.toChatId) }
        return state
    }

    /// Loads saved state, forgets routes and replies past their age, settles
    /// holds past their deadline, offers queued messages and unwritten
    /// acknowledgements left over from the last launch, and starts the
    /// periodic hold check. Idempotent.
    func start() {
        guard !started else { return }
        started = true
        engine.prune()
        engine.expireHolds()
        engine.drainQueues()
        stateChanged()
        holdTimer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.holdCheckInterval)
                guard let self, !Task.isCancelled else { return }
                self.engine.expireHolds()
            }
        }
    }

    /// Publishes the waiting counts and keeps the retry timer running while
    /// anything waits, set for the end of a pacing delay when that is sooner.
    private func stateChanged() {
        let counts = engine.waitingCounts
        if counts != waitingCounts { waitingCounts = counts }
        guard !engine.state.queued.isEmpty || !engine.state.unrecordedNotes.isEmpty else {
            queueTimer?.cancel()
            queueTimer = nil
            queueTimerFires = .distantFuture
            return
        }
        let backstop = Date().addingTimeInterval(Self.queueRetryInterval)
        // A little late rather than early, so the delay is over when it fires.
        let paced = engine.nextPacedDelivery.map { $0.addingTimeInterval(0.1) } ?? .distantFuture
        let fires = min(backstop, paced)
        guard queueTimer == nil || fires < queueTimerFires else { return }
        queueTimer?.cancel()
        queueTimerFires = fires
        queueTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, fires.timeIntervalSinceNow)))
            guard let self, !Task.isCancelled else { return }
            self.queueTimer = nil
            self.engine.drainQueues()
            // Sets the timer again while anything still waits.
            self.stateChanged()
        }
    }

    /// A chat may have become free: every queue is offered again.
    func retry() {
        guard started else { return }
        engine.drainQueues()
    }

    #if DEBUG
        /// Reads the saved state again, as a relaunch does, or starts empty.
        func _reloadForTesting(empty: Bool = false) {
            queueTimer?.cancel()
            queueTimer = nil
            holdTimer?.cancel()
            engine = makeEngine(state: empty ? ChatRelayState() : Self.loadState())
            started = false
            stateChanged()
        }

        /// Whether the message is still open for its receiver's reply.
        func isAwaitingReplyForTesting(_ id: UUID) -> Bool {
            engine.state.pendingReplies.contains { $0.id == id }
        }
    #endif

    // MARK: - API for the chat tools

    /// Sends `body` from `fromChatId` to `toChatId`, waking the receiver now
    /// or, when it is busy or messages are waiting for it, later and in order.
    /// `fromChatId` must be the calling chat as bound by the host (never an
    /// id the model supplied). `inReplyTo` nil: a new message, which the
    /// receiver is asked to answer and is acknowledged automatically if it
    /// doesn't. Set: a reply to that message, which needs none, when
    /// `fromChatId` is its receiver and `toChatId` its sender, even after it
    /// was answered or acknowledged; otherwise a new message about it (see `ChatRelayEngine.submit`).
    /// `replyNeeded` false: a new message that asks for no reply and gets no
    /// automatic acknowledgement. Throws `ChatRelaySendError` only for an
    /// invalid body or a send to the sender's own chat.
    @discardableResult
    func send(
        fromChatId: UUID,
        fromTitle: String,
        toChatId: UUID,
        body: String,
        inReplyTo: UUID?,
        replyNeeded: Bool = true
    ) throws -> ChatRelaySendReceipt {
        start()
        let receipt = try engine.submit(
            fromChatId: fromChatId,
            fromTitle: fromTitle,
            toChatId: toChatId,
            body: body,
            inReplyTo: inReplyTo,
            replyNeeded: replyNeeded
        )
        let id = receipt.message.id
        switch receipt.delivery {
        case .delivered:
            Self.log.info(
                "relayed \(id, privacy: .public) from \(fromChatId, privacy: .public) to \(toChatId, privacy: .public)"
            )
        case .queued(let position, let reason):
            Self.log.info(
                """
                queued \(id, privacy: .public) from \(fromChatId, privacy: .public) to \(toChatId, privacy: .public) \
                at \(position) (\(reason.rawValue, privacy: .public))
                """
            )
        }
        return receipt
    }

    /// The owner chose Deliver Waiting Messages for `chatId`: any pacing
    /// delay ends and its queue is offered now, in order.
    func deliverWaitingMessages(to chatId: UUID) {
        start()
        HostTurnDelivery.clearRest(chatId)
        engine.deliverWaiting(to: chatId)
        Self.log.info("offered waiting messages to \(chatId, privacy: .public) at the owner's request")
    }

    /// `chatId` will answer `messageId` later: its automatic acknowledgement
    /// waits up to 24 hours and the sender is told a reply is coming.
    /// `chatId` must be the calling chat as bound by the host. Throws
    /// `ChatRelayHoldError`.
    @discardableResult
    func hold(messageId: UUID, chatId: UUID, note: String?) throws -> ChatRelayMessage {
        start()
        let held = try engine.hold(messageId: messageId, chatId: chatId, note: note)
        Self.log.info("\(chatId, privacy: .public) held \(messageId, privacy: .public)")
        return held
    }

    /// Throws `ChatRelayCreateError` when `createdBy` may not start another
    /// chat yet. Creates nothing.
    func checkCanCreateChat(createdBy: UUID) throws {
        start()
        try engine.checkCanCreate(by: createdBy)
    }

    /// Starts a new, empty chat with `agentId` for `createdBy` (the calling
    /// chat as bound by the host), through `ChatSessionsManager.createNew`,
    /// the same headless creation the app uses elsewhere. `open`: shown in a
    /// new window; otherwise it only joins the sidebar. Throws
    /// `ChatRelayCreateError` when `createdBy` started too many chats lately.
    func createChat(createdBy: UUID, agentId: UUID, title: String?, projectId: UUID?, open: Bool) throws -> UUID {
        start()
        try engine.checkCanCreate(by: createdBy)
        let manager = ChatSessionsManager.shared
        let id =
            title.map { manager.createNew(agentId: agentId, title: $0, projectId: projectId) }
            ?? manager.createNew(agentId: agentId, projectId: projectId)
        engine.noteCreated(chatId: id, by: createdBy)
        if open, let data = manager.session(for: id) {
            ChatWindowManager.shared.openSessionInNewWindow(data, agentId: agentId)
        }
        Self.log.info("\(createdBy, privacy: .public) created \(id, privacy: .public)")
        return id
    }

    /// The chat that started `chatId` with `chat_create`, if one did.
    func creator(of chatId: UUID) -> UUID? {
        start()
        return engine.creator(of: chatId)
    }

    // MARK: - Hooks from ChatSession

    /// A turn that wasn't a host continuation is starting in `chatId` (a
    /// person typed): pacing starts over for every pair it is in. Queues are
    /// tried after this turn has started, so nothing gets in ahead of it.
    func noteHumanTurn(chatId: UUID) {
        start()
        engine.noteHumanTurn(chatId: chatId)
        HostTurnDelivery.nudge()
    }

    /// Messages waiting to be handed to `chatId`.
    func waitingCount(for chatId: UUID) -> Int {
        waitingCounts[chatId] ?? 0
    }

    /// `chatId`'s turn ended. `transcriptHasUserText` tells whether a user
    /// turn in its transcript contains the given text; a message counts as
    /// delivered when its id is there.
    func turnEnded(chatId: UUID, transcriptHasUserText: (String) -> Bool) {
        start()
        engine.turnEnded(chatId: chatId) { message in
            transcriptHasUserText(message.id.uuidString.lowercased())
        }
    }
}

// MARK: - Delivery into real chats

@MainActor
final class ChatRelayLiveSink: ChatRelayDeliverySink {
    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "chat.relay")

    private static func liveSession(_ id: UUID) -> ChatSession? {
        LiveChatSessionRegistry.shared.liveSession(for: id)
            ?? ChatWindowManager.shared.session(forSessionId: id)
            ?? BackgroundTaskManager.shared.backgroundTasks[id]?.chatSession
    }

    private static func storedSummary(_ id: UUID) -> ChatSessionData? {
        ChatSessionsManager.shared.sessions.first { $0.id == id }
    }

    /// The chat's agent, from its live session or its stored row.
    static func agentId(of chatId: UUID) -> UUID? {
        liveSession(chatId)?.agentId ?? storedSummary(chatId)?.agentId
    }

    static func isKnown(_ chatId: UUID) -> Bool { liveSession(chatId) != nil || storedSummary(chatId) != nil }

    func sender(_ chatId: UUID) -> ChatRelaySender? {
        AgentStartPolicy.trust(ofChat: chatId).map {
            ChatRelaySender(agentId: AgentStartPolicy.agentId(ofChat: chatId), level: $0.level)
        }
    }

    func receiver(_ chatId: UUID) -> ChatRelayReceiver {
        let agentId = AgentStartPolicy.agentId(ofChat: chatId)
        let canAskOrGoWithoutShell: Bool
        switch agentId.flatMap({ AgentManager.shared.effectiveHarness(for: $0) }) {
        case nil: canAskOrGoWithoutShell = true
        case .resolved(let runtime): canAskOrGoWithoutShell = runtime.kind == .claudeCode
        case .missing: canAskOrGoWithoutShell = false
        }
        let host = Self.storedSummary(chatId)?.hostDevice ?? ""
        let runsElsewhere = !host.isEmpty && host != SyncService.shared.core?.deviceKey()
        return ChatRelayReceiver(
            agentId: agentId,
            level: AgentTrustStore.shared.level(asTarget: agentId),
            canLimitTurn: !runsElsewhere && canAskOrGoWithoutShell
        )
    }

    func agentLevel(_ agentId: UUID?) -> AgentTrustLevel { AgentTrustStore.shared.level(asCaller: agentId) }

    func askOwner(
        _ message: ChatRelayMessage,
        sender: ChatRelaySender,
        receiver: ChatRelayReceiver,
        done: @escaping @MainActor (Bool?) -> Void
    ) {
        let title = title(of: message.toChatId)
        // The card outlives the tool call that sent the message.
        ChatExecutionContext.withoutCallerIdentity {
            cards[message.id] = Task { @MainActor in
                let answer = await AgentStartPolicy.ask(
                    callerAgent: sender.agentId,
                    callerLevel: sender.level,
                    targetAgent: receiver.agentId,
                    chatTitle: title,
                    text: message.body,
                    timeout: nil
                )
                done(answer == .unanswered ? nil : answer == .allowed)
            }
        }
    }

    /// The task behind each message's last card; one that ended is harmless
    /// to cancel.
    private var cards: [UUID: Task<Void, Never>] = [:]

    func withdrawCard(about messageId: UUID) { cards.removeValue(forKey: messageId)?.cancel() }

    var knowsAllChats: Bool { ChatSessionsManager.shared.isListLoaded }

    /// The turn id each chat was last offered, reused when the same text is
    /// offered again.
    private var offered: [UUID: (text: String, turnId: UUID)] = [:]

    func wake(
        chatId: UUID,
        text: String,
        trust: AgentTurnTrust,
        done: @escaping @MainActor (HostTurnOutcome) -> Void
    ) {
        // Results kept there came first (an earlier version put messages there).
        guard !HostContinuationInbox.shared.hasEntries(for: chatId) else { return done(.busy) }
        let turnId = offered[chatId].flatMap { $0.text == text ? $0.turnId : nil } ?? UUID()
        offered[chatId] = (text, turnId)
        // This may run inside the sender's own tool call.
        ChatExecutionContext.withoutCallerIdentity {
            HostTurnDelivery.offer(text, turnId: turnId, to: chatId, trust: trust) { [weak self] outcome in
                if outcome == .accepted || outcome == .gone { self?.offered[chatId] = nil }
                done(outcome)
            }
        }
    }

    func findSaved(
        _ texts: [UUID: String],
        in chatId: UUID,
        done: @escaping @MainActor (Set<UUID>?) -> Void
    ) {
        Task { @MainActor in
            switch await HostTurnDelivery.stored(chatId) {
            case .unreadable: done(nil)
            case .missing: done([])
            case .found(let session):
                let userTexts = session.turns.filter { $0.role == .user }.map(\.content)
                done(Set(texts.filter { _, text in userTexts.contains { $0.contains(text) } }.keys))
            }
        }
    }

    func record(chatId: UUID, text: String) -> ChatRelayRecordOutcome {
        let turn = ChatTurnData(role: .user, content: text, createdAt: Date())
        if let live = Self.liveSession(chatId) {
            // A transcript still loading would be saved back with only this turn.
            guard live.isFreeForHostNote else { return .busy }
            live.appendHostedTurns([turn])
            live.markHostedTranscriptChanged()
            live.save()
            return .recorded
        }
        guard var stored = ChatSessionStore.load(id: chatId) else {
            // Not gone while the store is still opening, or it could not read a chat it lists.
            guard ConversationStores.current.isOpenNonBlocking, ChatSessionStore.pendingSave(id: chatId) == nil,
                !ChatSessionsManager.shared.sessions.contains(where: { $0.id == chatId })
            else { return .busy }
            Self.log.notice("dropped an acknowledgement for \(chatId, privacy: .public): the chat is gone")
            return .gone
        }
        stored.turns.append(turn)
        stored.updatedAt = Date()
        ChatSessionsManager.shared.saveAsync(stored)
        return .recorded
    }

    func title(of chatId: UUID) -> String? {
        Self.liveSession(chatId)?.title ?? Self.storedSummary(chatId)?.title
    }
}

// MARK: - Storage

enum ChatRelayStore {
    static var url: URL { OsaurusPaths.chatHistory().appendingPathComponent("chat-relay.json") }

    static func load(from url: URL = ChatRelayStore.url) -> ChatRelayState {
        guard EncryptedFileStore.existingTwin(forPlaintextURL: url) != nil else { return ChatRelayState() }
        do {
            return try JSONDecoder().decode(
                ChatRelayState.self,
                from: EncryptedFileStore.readPolicyAware(plaintextURL: url)
            )
        } catch {
            Logger(subsystem: "ai.osaurus", category: "chat.relay")
                .error("saved state is unreadable: \(String(describing: error), privacy: .public)")
            HostContinuationInbox.Store.setAside(url)
            return ChatRelayState()
        }
    }

    /// Queues `state` for disk and returns at once (callers are on the main
    /// actor).
    static func save(_ state: ChatRelayState, to url: URL = ChatRelayStore.url) {
        writer.enqueue(state, to: url)
    }

    /// Blocks until every queued save is on disk, or `timeout` passes.
    static func flushSync(timeout: TimeInterval = 2) {
        writer.flushSync(timeout: timeout)
    }

    private static let writer = Writer()

    /// Writes on a serial background queue; only the newest pending state
    /// is written, since each replaces the whole file.
    final class Writer: @unchecked Sendable {
        private let queue = DispatchQueue(label: "ai.osaurus.chat-relay.write", qos: .utility)
        private let lock = NSLock()
        private var pending: (state: ChatRelayState, url: URL)?
        private var isDraining = false

        func enqueue(_ state: ChatRelayState, to url: URL) {
            lock.lock()
            pending = (state, url)
            let shouldSchedule = !isDraining
            if shouldSchedule { isDraining = true }
            lock.unlock()
            guard shouldSchedule else { return }
            queue.async { [self] in drain() }
        }

        func flushSync(timeout: TimeInterval) {
            let done = DispatchSemaphore(value: 0)
            queue.async { [self] in
                drain()
                done.signal()
            }
            _ = done.wait(timeout: .now() + timeout)
        }

        private func drain() {
            while true {
                lock.lock()
                guard let job = pending else {
                    isDraining = false
                    lock.unlock()
                    return
                }
                pending = nil
                lock.unlock()
                do {
                    let data = try JSONEncoder().encode(job.state)
                    try EncryptedFileStore.writePolicyAware(data, toPlaintextURL: job.url)
                } catch {
                    Logger(subsystem: "ai.osaurus", category: "chat.relay")
                        .error("save failed: \(String(describing: error), privacy: .public)")
                }
            }
        }
    }
}
