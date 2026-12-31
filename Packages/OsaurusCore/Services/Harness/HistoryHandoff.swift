//
//  HistoryHandoff.swift
//  osaurus
//
//  Decides what a harness message carries of the chat's earlier turns, and
//  puts it on the outbound message. The chat's own message never changes.
//

import Foundation

/// What the next message would carry, for the line above the composer.
struct HistoryHandoffPreview: Equatable {
    let owner: HistoryOwner
    let runtimeName: String
    /// Messages the harness has not seen.
    let count: Int
}

/// A handoff ready to go out with one message.
struct HistoryHandoff {
    /// Nil when there is nothing to carry, or nothing should be.
    var background: String?
    /// See `HarnessUserMessage.RetryBackground`.
    var ifSessionIsNew: HarnessUserMessage.RetryBackground?
    var ifSessionExists: HarnessUserMessage.RetryBackground?
    var delivery: HistoryHandoffStore.Delivery

    /// A harness runs a command only when the message starts with it, and
    /// one like `/compact` drops everything else in the message. So the
    /// handoff waits for the message after it.
    static func isCommand(_ prompt: String) -> Bool {
        prompt.range(of: #"^\s*/[A-Za-z][A-Za-z0-9_:.-]*(\s|$)"#, options: .regularExpression) != nil
    }

    static func text(
        _ turns: [HistoryTurn],
        mode: HistoryHandoffMode,
        prior: HistoryHandoffBuilder.PriorSummary?,
        condensed: String? = nil
    ) -> String? {
        switch mode {
        case .summary: return HistoryHandoffBuilder.summary(turns, prior: prior, condensed: condensed)
        case .full: return HistoryHandoffBuilder.full(turns)
        case .fresh: return nil
        }
    }

    /// Longest wait for a model to condense the older part. Past it the
    /// message goes with the built-in outline.
    static let condenseSeconds: Double = 30

    /// Test seam for the compaction model.
    @MainActor static var condenserForTesting: (@Sendable (String) async throws -> String?)?

    @MainActor
    static func condense(_ transcript: String, chatId: UUID, agentId: UUID) async -> String? {
        if let condenserForTesting { return try? await condenserForTesting(transcript) }
        return try? await ContextCompactionService.shared.condenseForHandoff(
            transcript,
            sessionId: chatId,
            agentId: agentId,
            seconds: condenseSeconds
        )
    }
}

extension ChatSession {
    /// The visible turns that can be carried, up to the message that is
    /// going out (`before`).
    func historyTurns(before outbound: UUID? = nil) -> [HistoryTurn] {
        let skipped = sessionId.map { HistoryHandoffStore.shared.record($0).skipped } ?? []
        let end = outbound.flatMap { id in turns.firstIndex { $0.id == id } } ?? turns.endIndex
        return Self.historyTurns(of: turns[..<end], skipped: skipped)
    }

    /// The turns of any chat that can be carried elsewhere.
    static func historyTurns(of turns: ArraySlice<ChatTurn>, skipped: Set<UUID> = []) -> [HistoryTurn] {
        turns.compactMap { turn in
            guard Self.isModelVisible(turn), !turn.isRemotePreview, !skipped.contains(turn.id),
                turn.role == .user || turn.role == .assistant
            else { return nil }
            let calls =
                (turn.toolCalls ?? []).map { ($0, turn.toolResults[$0.id]) }
                + turn.remoteToolActivity.map { ($0, turn.remoteToolResults[$0.id]) }
            let tools = calls.map { call, result in
                HistoryTurn.Tool(
                    name: call.function.name,
                    failure: result.flatMap { ToolEnvelope.isError($0) ? ToolEnvelope.failureMessage($0) : nil }
                )
            }
            guard !turn.contentIsBlank || !turn.attachments.isEmpty || !tools.isEmpty else { return nil }
            return HistoryTurn(
                id: turn.id,
                isUser: turn.role == .user,
                text: turn.content,
                attachments: turn.attachments,
                tools: tools,
                date: turn.isUndated ? nil : turn.createdAt
            )
        }
    }

    /// The harness this Mac would send the chat's next message to.
    var historyDestination: HarnessRuntime? {
        guard hostDeviceElsewhere == nil, case .resolved(let runtime)? = harnessSelection else { return nil }
        return runtime
    }

    /// Nil when the next message carries nothing: no harness, or one that
    /// has seen the whole chat.
    func historyHandoffPreview() async -> HistoryHandoffPreview? {
        guard let runtime = historyDestination, let chatId = sessionId, !isHydratingTranscript, !turns.isEmpty
        else { return nil }
        let owner = HistoryOwner(runtime)
        let store = HistoryHandoffStore.shared
        // Its reply is on screen: what it hasn't seen is on its way.
        guard !store.isReplying(chatId, owner: owner) else { return nil }
        let id = Self.harnessSessionId(runtime, chatId: chatId)
        let state = await Self.historySessionState(runtime, chatId: chatId, sessionId: id) {
            await HarnessSessionManager.shared.existingSession(for: chatId)?.hasLiveProcess ?? false
        }
        let window = await Self.legacyWindow(runtime, chatId: chatId, sessionId: id, state: state)
        let count = store.unseen(
            historyTurns(),
            chatId: chatId,
            owner: owner,
            sessionId: id,
            state: state,
            window: window
        ).count
        guard count > 0 else { return nil }
        return HistoryHandoffPreview(owner: owner, runtimeName: runtime.displayName, count: count)
    }

    /// What this message has to carry, and what its harness will have seen
    /// once it takes it. `reply` is the turn the answer goes into.
    func prepareHistoryHandoff(
        runtime: HarnessRuntime,
        context: HarnessLaunchContext,
        session: HarnessSession,
        prompt: String,
        reply: UUID,
        runId: UUID
    ) async -> HistoryHandoff? {
        guard let outbound = turns.last(where: { $0.role == .user }) else { return nil }
        let chatId = context.chatId
        let store = HistoryHandoffStore.shared
        await store.waitForEarlier(than: runId, chatId: chatId)
        guard !Task.isCancelled else { return nil }

        let owner = HistoryOwner(runtime)
        let id = Self.harnessSessionId(runtime, chatId: chatId)
        let startsProcess = await session.needsRelaunch(for: context)
        let state = await Self.historySessionState(runtime, chatId: chatId, sessionId: id) { !startsProcess }
        if state == .present { store.noteFile(chatId, owner: owner) }

        let window = await Self.legacyWindow(runtime, chatId: chatId, sessionId: id, state: state)
        let earlier = historyTurns(before: outbound.id)
        let unseen = store.unseen(
            earlier,
            chatId: chatId,
            owner: owner,
            sessionId: id,
            state: state,
            window: window
        )
        // What this chat took over from another one rides with its first
        // message; a harness that hasn't seen that message needs it too.
        let carrier = turns.first { $0.role == .user && CarriedHistory.block(in: $0.injectedContextPrefix) != nil }
        let carried = CarriedHistory.block(in: carrier?.injectedContextPrefix)?
            .trimmingCharacters(in: .newlines)
        // Start Fresh keeps it back like any earlier turn. A harness that
        // never took the chat's first message has still to get it.
        let mode = store.mode(chatId, owner: owner)
        let sendsCarried =
            carrier.map { turn in
                turn.id == outbound.id || store.neverTook(turn.id, chatId: chatId, owner: owner)
                    || (mode != .fresh && unseen.contains { $0.id == turn.id })
            } ?? false
        func withCarried(_ text: String?, _ include: Bool) -> String? {
            let parts = [include ? carried : nil, text].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
        }
        let waits = HistoryHandoff.isCommand(prompt) && (!unseen.isEmpty || sendsCarried)
        var missing = Set(waits ? unseen.map(\.id) : [])
        if waits, sendsCarried, let carrier { missing.insert(carrier.id) }
        var seen = Dictionary(
            earlier.filter { !missing.contains($0.id) }.map { ($0.id.uuidString, $0.fingerprint) },
            uniquingKeysWith: { $1 }
        )
        let sent = HistoryTurn(id: outbound.id, isUser: true, text: outbound.content)
        if !missing.contains(outbound.id) { seen[outbound.id.uuidString] = sent.fingerprint }
        seen[reply.uuidString] = ""
        var handoff = HistoryHandoff(
            delivery: .init(
                owner: owner,
                sessionId: id,
                message: outbound.id,
                turns: seen,
                settlesChoice: !waits && !unseen.isEmpty
            )
        )
        if !waits { handoff.background = withCarried(nil, sendsCarried) }
        guard !waits, mode != .fresh else { return handoff }

        let summary = conversationSummary.flatMap {
            ContextCompactionService.summaryIsValid($0, for: turns) ? $0 : nil
        }
        // Usable only for turns this harness has seen none of.
        func prior(_ carried: [HistoryTurn]) -> HistoryHandoffBuilder.PriorSummary? {
            guard let summary else { return nil }
            let covered = Set(summary.coveredTurnIds)
            let known = Set(earlier.map(\.id)).subtracting(carried.map(\.id))
            return covered.isDisjoint(with: known) ? .init(text: summary.summaryText, covered: covered) : nil
        }
        // Reading attached files and joining a long chat is not for the main
        // thread.
        func text(_ carried: [HistoryTurn], condensed: String? = nil) async -> String? {
            let prior = prior(carried)
            return await Task.detached(priority: .userInitiated) {
                HistoryHandoff.text(carried, mode: mode, prior: prior, condensed: condensed)
            }.value
        }

        if !unseen.isEmpty {
            var condensed: String?
            if mode == .summary, let older = HistoryHandoffBuilder.olderTranscript(unseen, prior: prior(unseen)) {
                condensed = await HistoryHandoff.condense(older, chatId: chatId, agentId: context.agentId)
            }
            handoff.background = withCarried(await text(unseen, condensed: condensed), sendsCarried)
        }
        // Osaurus can guess wrong about whether Claude Code has the session;
        // `HarnessSession` then starts it the other way, once.
        if runtime.kind == .claudeCode, startsProcess {
            if state == .present, unseen.count < earlier.count {
                handoff.ifSessionIsNew = .init(text: withCarried(await text(earlier), carrier != nil))
            } else if state == .absent, !store.hasSeen(chatId, owner: owner, sessionId: id) {
                let since = unseen.filter { !store.predatesTracking($0, chatId: chatId) }
                if since.count < unseen.count {
                    handoff.ifSessionExists = .init(text: withCarried(await text(since), sendsCarried))
                }
            }
        }
        return handoff
    }

    /// After a run on a harness: the session's file, if it is there now.
    func noteHistorySessionFile(_ runtime: HarnessRuntime, chatId: UUID) async {
        let id = Self.harnessSessionId(runtime, chatId: chatId)
        guard runtime.kind == .claudeCode,
            await Self.historySessionState(runtime, chatId: chatId, sessionId: id, isLive: { true }) == .present
        else { return }
        HistoryHandoffStore.shared.noteFile(chatId, owner: HistoryOwner(runtime))
    }

    private static func harnessSessionId(_ runtime: HarnessRuntime, chatId: UUID) -> String {
        let own = runtime.kind == .claudeCode ? ClaudeCodeSessionIdStore.shared.sessionId(chatId: chatId) : nil
        return (own ?? chatId).uuidString.lowercased()
    }

    /// When a session nothing is recorded for ran.
    private static func legacyWindow(
        _ runtime: HarnessRuntime,
        chatId: UUID,
        sessionId: String,
        state: HistorySessionState
    ) async -> ClaudeCodeSessionWindow? {
        guard runtime.kind == .claudeCode, state == .present,
            !HistoryHandoffStore.shared.hasSeen(chatId, owner: HistoryOwner(runtime), sessionId: sessionId)
        else { return nil }
        let environment = runtime.environment
        return await Task.detached {
            ClaudeCodeSessionWindow.read(id: sessionId, environment: environment)
        }.value
    }

    private static func historySessionState(
        _ runtime: HarnessRuntime,
        chatId: UUID,
        sessionId: String,
        isLive: () async -> Bool
    ) async -> HistorySessionState {
        switch runtime.kind {
        case .claudeCode:
            let environment = runtime.environment
            let exists = await Task.detached {
                ClaudeCodeSessionLocator.sessionExists(id: sessionId, environment: environment)
            }.value
            return exists ? .present : .absent
        case .piRPC:
            guard !runtime.resumesSessions else { return .unknown }
            return await isLive() ? .present : .absent
        }
    }
}
