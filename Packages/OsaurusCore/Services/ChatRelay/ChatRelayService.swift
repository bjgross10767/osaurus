// Copyright © 2026 osaurus.

import Foundation
import os

/// One chat sending a message to another by id. The decisions live in
/// `ChatRelayEngine`; this wires it to the app:
///   - a waking delivery goes through `HostContinuationInbox`, the same path
///     a finished background process takes back to its chat (open and idle:
///     sent now; busy: retried until free, one at a time in the order
///     added; closed: continued headless; all persisted across relaunch);
///   - a message that can't be handed over yet (loop guard pause, wake
///     limit, or an earlier message for the same chat still waiting) stays
///     in the engine's queue and is tried again at every turn end and human
///     turn, every `queueRetryInterval` while anything waits, and at launch;
///   - an automatic acknowledgement is appended to the sender's transcript
///     without starting a run;
///   - `ChatSession` reports human-typed turns (`noteHumanTurn`) and turn
///     ends (`turnEnded`).
/// Pending replies (with any `chat_hold`), loop-guard counts, unwritten
/// acknowledgements and queued messages are kept in
/// `chat-history/chat-relay.json`. `waitingCounts` drives the sidebar's
/// waiting-messages badge.
@MainActor
final class ChatRelayService: ObservableObject {
    static let shared = ChatRelayService()

    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "chat.relay")

    private let sink = ChatRelayLiveSink()
    private lazy var engine = ChatRelayEngine(
        state: ChatRelayStore.load(),
        sink: sink,
        persist: { [weak self] state in
            ChatRelayStore.save(state)
            self?.stateChanged()
        }
    )
    private var started = false
    private var holdTimer: Task<Void, Never>?
    private var queueTimer: Task<Void, Never>?
    /// How often held messages are checked for a passed deadline.
    static let holdCheckInterval: Duration = .seconds(600)
    /// How often queued messages are tried again while any wait.
    static let queueRetryInterval: Duration = .seconds(30)

    /// Messages waiting to be handed to each chat, by chat id.
    @Published private(set) var waitingCounts: [UUID: Int] = [:]

    private init() {}

    /// Loads saved state, drops what expired, settles holds past their
    /// deadline, writes acknowledgements left over from the last launch,
    /// hands over queued messages that can go, and starts the periodic hold
    /// check. Idempotent.
    func start() {
        guard !started else { return }
        started = true
        engine.prune()
        engine.expireHolds()
        engine.flushNotes(for: nil)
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
    /// anything waits.
    private func stateChanged() {
        let counts = engine.waitingCounts
        if counts != waitingCounts { waitingCounts = counts }
        if counts.isEmpty {
            queueTimer?.cancel()
            queueTimer = nil
        } else if queueTimer == nil {
            queueTimer = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.queueRetryInterval)
                    guard let self, !Task.isCancelled else { return }
                    self.engine.drainQueues()
                    if self.engine.state.queued.isEmpty {
                        self.queueTimer = nil
                        return
                    }
                }
            }
        }
    }

    // MARK: - API for the chat tools

    /// Sends `body` from `fromChatId` to `toChatId`, waking the receiver now
    /// or, when messages are waiting for it, in turn after them.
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

    /// The owner chose Deliver Waiting Messages for `chatId`: its wake limit
    /// starts over and every message waiting for it goes, in order.
    func deliverWaitingMessages(to chatId: UUID) {
        start()
        HostContinuationInbox.shared.noteTurn(sessionId: chatId)
        engine.deliverWaiting(to: chatId)
        Self.log.info("delivered waiting messages to \(chatId, privacy: .public) at the owner's request")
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

    /// A turn that wasn't a host continuation started in `chatId` (a person
    /// typed): the loop guard starts over for every pair it is in, messages
    /// paused between it and other chats are released, and the queues are
    /// tried again.
    func noteHumanTurn(chatId: UUID) {
        start()
        engine.noteHumanTurn(chatId: chatId)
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

    func wake(chatId: UUID, text: String) -> Bool {
        // Asked first, so the retry timer doesn't log a refusal every pass.
        guard HostContinuationInbox.shared.acceptsMore(sessionId: chatId) else { return false }
        let agentId = Self.agentId(of: chatId)
        return HostContinuationInbox.shared.add(text: text, sessionId: chatId, agentId: agentId)
    }

    func record(chatId: UUID, text: String) -> ChatRelayRecordOutcome {
        let turn = ChatTurnData(role: .user, content: text, createdAt: Date())
        if let live = Self.liveSession(chatId) {
            guard !live.isStreaming, live.awaitingClarify == nil else { return .busy }
            live.appendHostedTurns([turn])
            live.markHostedTranscriptChanged()
            live.save()
            return .recorded
        }
        guard var stored = ChatSessionStore.load(id: chatId) else {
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
        guard let data = try? EncryptedFileStore.readPolicyAware(plaintextURL: url),
            let state = try? JSONDecoder().decode(ChatRelayState.self, from: data)
        else { return ChatRelayState() }
        return state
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
