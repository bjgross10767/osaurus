//
//  HarnessSession.swift
//  osaurus
//
//  One chat's harness: a long-lived process that receives one user message
//  per turn and streams events back until the turn settles.
//

import Foundation
import os

actor HarnessSession {
    nonisolated let chatId: UUID

    /// How long Stop waits for the harness to settle on its own before the
    /// process is killed (the next send relaunches it).
    static let interruptGrace: TimeInterval = 8

    /// How long a sent message may wait for its turn once the harness ended
    /// one of its own without answering it. Claude Code gives no result for
    /// a message a hook dropped while that turn ran, and versions before
    /// 2.1.265 don't say they took one in.
    private let unansweredGrace: TimeInterval
    /// The same with no turn of its own before it, counted from the last
    /// line it wrote: the process may still be starting, compacting or
    /// running a prompt hook. Past it the harness doesn't read its input,
    /// and the next message relaunches it.
    private let silentGrace: TimeInterval
    private var lastLineAt = Date.distantPast

    private struct ActiveTurn {
        let id: UUID
        let continuation: AsyncThrowingStream<HarnessEvent, Error>.Continuation
        /// Nil for a turn the harness started itself.
        var message: HarnessUserMessage?
        var context: HarnessLaunchContext?
        var freshProcess: Bool
        var retried = false
        var interruptRequested = false
        var sawOutput = false
        /// `.messageTaken` went out.
        var taken = false

        var isOwn: Bool { message == nil }
    }

    private var adapter: HarnessAdapter?
    private var process: HarnessProcess?
    private var codec: HarnessCodec?
    private var plan: HarnessLaunchPlan?
    private var token: String?
    private var launchedFingerprint: HarnessLaunchContext.Fingerprint?
    private var generation = 0
    private var turn: ActiveTurn?
    private var settleWaiters: [CheckedContinuation<Bool, Never>] = []
    /// Sends under way, in the order they came. Only the first goes on.
    private var sendLine: [UUID] = []
    private static let waitInterval: UInt64 = 50_000_000
    /// Whether the harness took the last sent message that settled.
    private var lastMessageTaken = false
    private var stale = false
    /// Set for good by `close`: the chat's next message gets a new session.
    private var closed = false
    /// Work the process is still doing outside a turn Osaurus sent.
    private var background = HarnessBackgroundActivity()
    /// The last `background.isActive` handed to `activitySink`.
    private var reportedBackgroundActive = false
    /// Receives (chat id, active) whenever the process's background activity
    /// starts or stops, in order.
    private let activitySink: @Sendable (UUID, Bool) -> Void
    /// The last subagent count handed to `subagentSink`.
    private var reportedSubagents = 0
    /// Receives (chat id, count) whenever the number of running subagents
    /// changes, in order.
    private let subagentSink: @Sendable (UUID, Int) -> Void
    /// Turns the harness started itself that no chat shows yet, running or
    /// over. The stream keeps every event until its chat claims it.
    private var unclaimed: [UUID: AsyncThrowingStream<HarnessEvent, Error>] = [:]
    /// Told about each such turn at its first output.
    private let ownTurnSink: @Sendable (HarnessOwnTurn) -> Void
    private var unansweredWait: Task<Void, Never>?
    /// The codec's `confirmsMessages`, kept once the process is gone.
    private var confirmsMessages = false

    private static let log = Logger(subsystem: "com.dinoki.osaurus", category: "HarnessSession")

    /// `activitySink` defaults to the chat's running ring, `ownTurnSink` to
    /// its transcript and `subagentSink` to its subagent count; tests pass
    /// their own.
    init(
        chatId: UUID,
        unansweredGrace: TimeInterval = 30,
        silentGrace: TimeInterval = 300,
        activitySink: @escaping @Sendable (UUID, Bool) -> Void = HarnessActivityRelay.report,
        ownTurnSink: @escaping @Sendable (HarnessOwnTurn) -> Void = HarnessOwnTurns.report,
        subagentSink: @escaping @Sendable (UUID, Int) -> Void = HarnessActivityRelay.reportSubagents
    ) {
        self.chatId = chatId
        self.unansweredGrace = unansweredGrace
        self.silentGrace = silentGrace
        self.ownTurnSink = ownTurnSink
        self.activitySink = activitySink
        self.subagentSink = subagentSink
    }

    // MARK: - State

    /// A turn is running, one the harness started itself included, even
    /// before its first output.
    var isBusy: Bool { turn != nil || codec?.isTurnRunning == true }
    private var hasSentTurn: Bool { turn.map { !$0.isOwn } ?? false }
    var hasLiveProcess: Bool { process?.isRunning ?? false }
    var launchedRuntime: HarnessRuntime? { launchedFingerprint?.runtime }
    var runtimeId: UUID? { launchedFingerprint?.runtime.id }
    var agentId: UUID? { launchedFingerprint?.agentId }
    /// The folder the last launched process started in, kept after it exits
    /// so a relaunch elsewhere can be reported.
    var launchedWorkingDirectory: String? { launchedFingerprint?.workingDirectory }
    var processId: Int32? { process?.pid }
    /// Whether the process is still working after its turn: background tasks
    /// it reported, or a turn it started itself to handle one.
    var hasBackgroundActivity: Bool { background.isActive }

    /// Whether the next send would start a new process rather than reuse the
    /// running one.
    func needsRelaunch(for context: HarnessLaunchContext) -> Bool {
        guard let process, process.isRunning, !stale else { return true }
        return launchedFingerprint != context.fingerprint && !isStillLimited(for: context)
    }

    /// The chat's limit was lifted, but the process still runs with it because
    /// a restart would end its background subagents. A message goes to it
    /// meanwhile; the first one after they end restarts it. Never the other
    /// way round: a limited message always gets a limited process.
    func isStillLimited(for context: HarnessLaunchContext) -> Bool {
        background.isActive && launchedFingerprint?.isLimitedForm(of: context.fingerprint) == true
    }

    /// The working folder changed: the process's cwd is fixed at launch, so
    /// the next send restarts it there.
    func markStale() {
        stale = true
    }

    /// Stop the process now when no turn is running, so the next send
    /// relaunches (resuming the conversation) with new launch settings. A
    /// busy session keeps going; its next send relaunches on the changed
    /// fingerprint instead. Returns true when a process was stopped.
    @discardableResult
    func endProcessIfIdle(grace: TimeInterval = 5) async -> Bool {
        guard !isBusy, let process, process.isRunning else { return false }
        await shutdownProcess(grace: grace)
        return true
    }

    // MARK: - Turns

    /// Send the newest user message, after the ones sent before it and once
    /// the reply under way has ended. Throws for launch failures, and
    /// `CancellationError` when stopped before the message was written;
    /// failures after launch arrive through the stream.
    func send(
        _ message: HarnessUserMessage,
        context: HarnessLaunchContext
    ) async throws -> AsyncThrowingStream<HarnessEvent, Error> {
        let place = UUID()
        sendLine.append(place)
        defer { sendLine.removeAll { $0 == place } }
        while sendLine.first != place { try await Task.sleep(nanoseconds: Self.waitInterval) }
        try checkOpen(context)

        var fresh = false
        repeat {
            try await waitForOwnTurn(before: context)
            while var current = turn {
                if current.isOwn, let stream = unclaimed.removeValue(forKey: current.id) {
                    // The harness takes the message into the turn it is in, so
                    // that turn's output, from its start, is the reply.
                    current.message = message
                    current.context = context
                    current.sawOutput = false
                    turn = current
                    await writeTurnStart(message)
                    return stream
                }
                // Another reply of this chat, perhaps another copy's. The
                // message waits for it; refusing it here would lose it.
                while turn?.id == current.id { try await Task.sleep(nanoseconds: Self.waitInterval) }
            }
            try Task.checkCancellation()
            try checkOpen(context)
            if try await ensureProcess(context: context) { fresh = true }
            if closed { await shutdownProcess(grace: 5) }
            try checkOpen(context)
            // Stopped while the process started: the message must not run.
            try Task.checkCancellation()
            // The new process may have begun a turn of its own meanwhile.
        } while turn != nil

        let (_, stream) = openTurn(message: message, context: context, freshProcess: fresh)
        await writeTurnStart(message)
        return stream
    }

    private func openTurn(
        message: HarnessUserMessage?,
        context: HarnessLaunchContext?,
        freshProcess: Bool
    ) -> (id: UUID, stream: AsyncThrowingStream<HarnessEvent, Error>) {
        let (stream, continuation) = AsyncThrowingStream<HarnessEvent, Error>.makeStream()
        let turnId = UUID()
        turn = ActiveTurn(
            id: turnId,
            continuation: continuation,
            message: message,
            context: context,
            freshProcess: freshProcess
        )
        continuation.onTermination = { [weak self] termination in
            guard case .cancelled = termination else { return }
            Task { await self?.consumerCancelled(turnId: turnId) }
        }
        return (turnId, stream)
    }

    private func checkOpen(_ context: HarnessLaunchContext) throws {
        if closed { throw HarnessError.messageNotTaken(runtime: context.runtime.displayName) }
    }

    /// A relaunch for changed settings never cuts off a turn the harness
    /// started itself. One that shows nothing for a minute doesn't hold up
    /// the message any longer.
    private func waitForOwnTurn(before context: HarnessLaunchContext) async throws {
        let started = Date()
        while needsRelaunch(for: context),
            turn?.isOwn ?? (codec?.isTurnRunning == true && Date().timeIntervalSince(started) < 60)
        {
            try await Task.sleep(nanoseconds: Self.waitInterval)
        }
    }

    // MARK: - Turns the harness starts itself

    private func openOwnTurn() {
        let (id, stream) = openTurn(message: nil, context: nil, freshProcess: false)
        unclaimed[id] = stream
        ownTurnSink(HarnessOwnTurn(id: id, session: self))
    }

    /// Whether the turn still waits for its chat. False once claimed, or
    /// once a message sent meanwhile was taken into it.
    func isUnclaimed(_ turnId: UUID) -> Bool { unclaimed[turnId] != nil }

    /// The turn's events from its first output on; its chat reads them as it
    /// does a reply's.
    func claim(_ turnId: UUID) -> AsyncThrowingStream<HarnessEvent, Error>? {
        unclaimed.removeValue(forKey: turnId)
    }

    /// Stop the running turn: ask the harness, then kill it if it doesn't
    /// settle within `interruptGrace`.
    func interrupt() async {
        guard var current = turn, !current.interruptRequested else { return }
        current.interruptRequested = true
        turn = current

        if let codec {
            for id in codec.pendingDialogIds {
                if let record = codec.dialogResponse(id: id, response: .cancelled) {
                    try? await process?.send(record)
                }
            }
            for record in codec.interruptRecords() {
                try? await process?.send(record)
            }
        }
        publishSubagentCount()

        let turnId = current.id
        let processGeneration = generation
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.interruptGrace * 1_000_000_000))
            await self?.interruptDeadlinePassed(turnId: turnId, generation: processGeneration)
        }
    }

    func respondToDialog(id: String, response: HarnessDialogResponse) async {
        guard let record = codec?.dialogResponse(id: id, response: response) else { return }
        try? await process?.send(record)
    }

    /// Shut the process down (close stdin, grace, then signals). A running
    /// turn ends without error, unless its message was not taken: that one
    /// has to be sent again.
    func close(grace: TimeInterval = 5) async {
        closed = true
        let runtimeName = launchedFingerprint?.runtime.displayName ?? L("The harness")
        let untaken = turn.map { !$0.isOwn && !$0.taken } == true
        finishTurn(error: untaken ? HarnessError.messageNotTaken(runtime: runtimeName) : nil)
        await shutdownProcess(grace: grace)
    }

    // MARK: - Process lifecycle

    /// Returns true when a new process was started.
    private func ensureProcess(context: HarnessLaunchContext) async throws -> Bool {
        guard needsRelaunch(for: context) else { return false }
        await shutdownProcess(grace: 5)
        try await launch(context: context)
        return true
    }

    private func launch(context: HarnessLaunchContext) async throws {
        let adapter = HarnessAdapters.adapter(for: context.runtime)
        let token = HarnessGrantStore.shared.mint(
            agentId: context.agentId,
            chatId: context.chatId,
            allowsConfigWrites: !context.isArchitect && adapter.tokenAllowsConfigWrites(context: context),
            // The Architect's surface is fixed on every harness, whatever
            // the adapter would otherwise defer to.
            allowedToolNames: context.isArchitect
                ? HarnessGrantStore.architectToolNames : adapter.tokenToolScope(context: context)
        )
        let plan: HarnessLaunchPlan
        let process: HarnessProcess
        do {
            plan = try adapter.launchPlan(context: context, token: token)
        } catch {
            HarnessGrantStore.shared.revoke(token)
            throw error
        }
        do {
            await HarnessLeftovers.shared.end(chatId: chatId)
            process = try await HarnessProcess.launch(plan.spec, chatId: chatId)
        } catch {
            HarnessGrantStore.shared.revoke(token)
            Self.removeFiles(plan.temporaryFiles)
            throw error
        }

        generation += 1
        let processGeneration = generation
        self.adapter = adapter
        self.process = process
        self.codec = adapter.makeCodec()
        confirmsMessages = false
        self.plan = plan
        self.token = token
        self.launchedFingerprint = context.fingerprint
        self.stale = false
        Self.log.info(
            "Launched \(context.runtime.kind.rawValue, privacy: .public) harness pid \(process.pid, privacy: .public) for chat \(self.chatId.uuidString, privacy: .public)"
        )

        let lines = process.lines
        Task { [weak self] in
            for await line in lines {
                guard let self else { return }
                await self.handle(line: line, generation: processGeneration)
            }
            await self?.processEnded(generation: processGeneration)
        }
    }

    /// Detach and stop the current process. Its reader's late callbacks are
    /// ignored via `generation`.
    private func shutdownProcess(grace: TimeInterval) async {
        generation += 1
        let process = self.process
        releaseProcessResources()
        if let process { await process.shutdown(grace: grace) }
    }

    private func releaseProcessResources() {
        if let token { HarnessGrantStore.shared.revoke(token) }
        if let plan { Self.removeFiles(plan.temporaryFiles) }
        process = nil
        codec = nil
        plan = nil
        token = nil
        background.reset()
        publishBackgroundActivity()
        publishSubagentCount()
    }

    private func publishBackgroundActivity() {
        let active = background.isActive
        guard active != reportedBackgroundActive else { return }
        reportedBackgroundActive = active
        activitySink(chatId, active)
    }

    private func publishSubagentCount() {
        let count = codec?.runningSubagentCount ?? 0
        guard count != reportedSubagents else { return }
        reportedSubagents = count
        subagentSink(chatId, count)
    }

    private func processEnded(generation processGeneration: Int) async {
        guard processGeneration == generation else { return }
        let exitCode = process?.exitCode ?? -1
        let stderr = process?.stderrText() ?? ""
        let runtimeName = launchedFingerprint?.runtime.displayName ?? L("The harness")
        releaseProcessResources()

        guard let current = turn else { return }
        if current.interruptRequested {
            finishTurn(error: nil)
            return
        }
        var error = HarnessError.exited(runtime: runtimeName, code: exitCode, stderrTail: stderr)
        if !stderr.isEmpty {
            switch HarnessError.classify(runtime: runtimeName, detail: stderr) {
            case .notAuthenticated(let runtime, let detail):
                error = .notAuthenticated(runtime: runtime, detail: detail)
            case .rateLimited(let runtime, let detail):
                error = .rateLimited(runtime: runtime, detail: detail)
            default:
                break
            }
        }
        await failTurn(error)
    }

    // MARK: - Decoding

    private func handle(line: Data, generation processGeneration: Int) async {
        guard processGeneration == generation, let codec else { return }
        lastLineAt = Date()
        let (events, replies) = codec.decode(line: line)
        confirmsMessages = codec.confirmsMessages
        for reply in replies {
            try? await process?.send(reply)
        }
        for event in events {
            background.note(event, duringTurn: hasSentTurn)
            await deliver(event)
        }
        // A turn ending in a failure can have shut this process down already.
        guard processGeneration == generation else { return }
        if codec.isTurnRunning { endUnansweredWait() }
        background.noteCodec(
            liveTasks: codec.liveBackgroundTaskIds,
            awaitsFollowUp: codec.awaitsBackgroundFollowUp,
            duringTurn: hasSentTurn
        )
        publishBackgroundActivity()
        publishSubagentCount()
    }

    private func deliver(_ event: HarnessEvent) async {
        if turn == nil {
            switch event {
            case .text, .reasoning, .toolStarted, .toolFinished:
                // A background subagent's tool results arrive between turns.
                guard codec?.isTurnRunning == true else { return }
                openOwnTurn()
            case .ownTurnEnded(.some, _):
                openOwnTurn()
            case .dialog(let request):
                // Nobody is listening; never leave the harness blocked on a
                // question no one will see.
                await respondToDialog(id: request.id, response: .cancelled)
            default:
                break
            }
        }
        noteTaken(by: event)
        guard var current = turn else { return }
        switch event {
        case .messageTaken:
            break
        case .turnCompleted:
            finishTurn(error: nil)
        case .turnFailed(let error):
            if current.interruptRequested {
                finishTurn(error: nil)
            } else {
                await failTurn(error)
            }
        case .ownTurnEnded(let error, let isEmpty):
            if current.interruptRequested {
                finishTurn(error: nil)
            } else if !current.isOwn {
                waitForAnswer(turnId: current.id, for: unansweredGrace)
            } else if !isEmpty {
                finishTurn(error: error)
            }
        case .dialog(let request):
            if current.interruptRequested {
                await respondToDialog(id: request.id, response: .cancelled)
            } else {
                current.continuation.yield(event)
            }
        case .contextUsage:
            // A usage report is not output: it must not stop a failed first
            // turn from retrying.
            current.continuation.yield(event)
        default:
            current.sawOutput = true
            turn = current
            current.continuation.yield(event)
        }
    }

    /// Reports, once, that the harness took the open message. One that never
    /// says so has taken it when it answers, and a turn that ends well was
    /// the message's.
    private func noteTaken(by event: HarnessEvent) {
        guard var current = turn, !current.isOwn, !current.taken else { return }
        switch event {
        case .messageTaken:
            break
        case .text, .reasoning, .toolStarted, .toolFinished, .dialog:
            guard !confirmsMessages else { return }
        case .turnCompleted:
            guard !confirmsMessages || !current.interruptRequested else { return }
        default:
            return
        }
        current.taken = true
        turn = current
        current.continuation.yield(.messageTaken)
    }

    /// Fail the turn, unless this is the first turn of a fresh process and
    /// the adapter knows a session mode that recovers (e.g. Claude's
    /// "session already in use" → resume).
    private func failTurn(_ error: HarnessError) async {
        guard var current = turn else { return }
        if current.freshProcess, !current.retried, !current.sawOutput,
            var message = current.message, var context = current.context,
            let mode = (adapter ?? HarnessAdapters.adapter(for: context.runtime))
                .retryMode(after: error, context: context)
        {
            context.sessionMode = mode
            current.retried = true
            if mode == .forceNew, let other = message.ifSessionIsNew {
                message.background = other.text
                if other.text != nil {
                    let notice = L(
                        "%@ couldn't continue its earlier session. This chat's earlier messages were sent to a new one."
                    )
                    current.continuation.yield(
                        .notice(String(format: notice, context.runtime.displayName), isError: false)
                    )
                }
            } else if mode == .forceResume, let other = message.ifSessionExists {
                message.background = other.text
            }
            current.message = message
            turn = current
            await shutdownProcess(grace: 1)
            do {
                try await launch(context: context)
                await writeTurnStart(message)
            } catch {
                finishTurn(error: error)
            }
            return
        }
        finishTurn(error: error)
    }

    private func writeTurnStart(_ message: HarnessUserMessage) async {
        guard let codec, let process else {
            finishTurn(error: HarnessError.exited(runtime: L("The harness"), code: -1, stderrTail: ""))
            return
        }
        do {
            for record in try codec.beginTurn(message) {
                try await process.send(record)
            }
            // Its first frames may be in already.
            if let turn, !turn.isOwn, !turn.taken, codec.reportsTurns, !codec.isTurnRunning, unansweredWait == nil {
                waitForAnswer(turnId: turn.id, for: silentGrace, silent: true)
            }
        } catch {
            finishTurn(error: error)
        }
    }

    /// The harness ended a turn of its own and the sent message is still
    /// unanswered: its turn normally begins right after.
    private func waitForAnswer(turnId: UUID, for grace: TimeInterval, silent: Bool = false) {
        unansweredWait?.cancel()
        unansweredWait = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.answerOverdue(turnId: turnId, silent: silent)
        }
    }

    private func endUnansweredWait() {
        unansweredWait?.cancel()
        unansweredWait = nil
    }

    private func answerOverdue(turnId: UUID, silent: Bool) async {
        guard let current = turn, current.id == turnId, codec?.isTurnRunning != true else { return }
        if current.taken {
            finishTurn(error: nil)
            return
        }
        if silent {
            let quiet = Date().timeIntervalSince(lastLineAt)
            if quiet < silentGrace {
                waitForAnswer(turnId: turnId, for: silentGrace - quiet, silent: true)
                return
            }
            stale = true
        }
        // It may be sent again, so it must not run later after all.
        for record in codec?.interruptRecords() ?? [] { try? await process?.send(record) }
        guard turn?.id == turnId, turn?.taken == false else { return }
        let runtimeName = launchedFingerprint?.runtime.displayName ?? L("The harness")
        finishTurn(error: HarnessError.messageNotTaken(runtime: runtimeName))
    }

    private func finishTurn(error: Error?) {
        // A Stop before the first output of a harness that never confirms:
        // the message was written, so it counts as taken.
        if error == nil, !confirmsMessages { noteTaken(by: .messageTaken) }
        guard let current = turn else { return }
        turn = nil
        if !current.isOwn { lastMessageTaken = current.taken }
        endUnansweredWait()
        if let error {
            current.continuation.finish(throwing: error)
        } else {
            current.continuation.finish()
        }
        let waiters = settleWaiters
        settleWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: current.taken) }
    }

    /// Waits for the sent message's turn to end; whether the harness took it.
    func messageWasTaken() async -> Bool {
        guard hasSentTurn else { return lastMessageTaken }
        return await waitForSettle()
    }

    @discardableResult
    private func waitForSettle() async -> Bool {
        guard turn != nil else { return false }
        return await withCheckedContinuation { continuation in
            settleWaiters.append(continuation)
        }
    }

    private func consumerCancelled(turnId: UUID) async {
        guard turn?.id == turnId else { return }
        await interrupt()
    }

    private func interruptDeadlinePassed(turnId: UUID, generation processGeneration: Int) {
        guard turn?.id == turnId, processGeneration == generation else { return }
        Self.log.info("Harness did not settle after Stop; killing it (next message relaunches)")
        process?.kill()
    }

    private static func removeFiles(_ urls: [URL]) {
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }
}

/// Every chat's harness session, keyed by the chat's session id.
actor HarnessSessionManager {
    static let shared = HarnessSessionManager()

    private var sessions: [UUID: HarnessSession] = [:]

    func session(for chatId: UUID) -> HarnessSession {
        if let existing = sessions[chatId] { return existing }
        let session = HarnessSession(chatId: chatId)
        sessions[chatId] = session
        return session
    }

    #if DEBUG
        /// Tests pass a session with short waits.
        func registerForTesting(_ session: HarnessSession) { sessions[session.chatId] = session }
    #endif

    func existingSession(for chatId: UUID) -> HarnessSession? {
        sessions[chatId]
    }

    func markStale(chatId: UUID) async {
        await sessions[chatId]?.markStale()
    }

    /// See `HarnessSession.endProcessIfIdle`.
    @discardableResult
    func endProcessIfIdle(chatId: UUID) async -> Bool {
        guard let session = sessions[chatId] else { return false }
        return await session.endProcessIfIdle()
    }

    func close(chatId: UUID) async {
        guard let session = sessions.removeValue(forKey: chatId) else { return }
        await session.close()
    }

    /// Close idle sessions running a runtime that was edited or deleted. Busy
    /// ones relaunch (or fail with `runtimeMissing`) on their next send.
    func closeIdleSessions(runtimeId: UUID) async {
        for (chatId, session) in sessions {
            guard await session.runtimeId == runtimeId, await !session.isBusy else { continue }
            sessions[chatId] = nil
            await session.close()
        }
    }

    /// Close idle sessions of an agent whose runtime changed, so a chat that
    /// moved back to the built-in loop doesn't keep a harness process alive.
    func closeIdleSessions(agentId: UUID) async {
        for (chatId, session) in sessions {
            guard await session.agentId == agentId, await !session.isBusy else { continue }
            sessions[chatId] = nil
            await session.close()
        }
    }

    func closeAll() async {
        let all = sessions
        sessions.removeAll()
        for session in all.values { await session.close(grace: 2) }
    }

    func liveSessionCount() async -> Int {
        var count = 0
        for session in sessions.values where await session.hasLiveProcess { count += 1 }
        return count
    }
}
