//
//  ChatSession+Harness.swift
//  osaurus
//
//  Chat turns for agents that run on an external harness (Claude Code, Pi).
//  The harness owns the agent loop and its own history; a turn sends the
//  newest user message and renders what streams back.
//

import Foundation

extension ChatSession {
    /// The harness this chat's agent runs on, or nil for the built-in loop.
    /// A remote agent target always runs on its host.
    var harnessSelection: HarnessSelection? {
        guard !isRemoteAgentTarget else { return nil }
        return AgentManager.shared.effectiveHarness(for: agentId ?? Agent.defaultId)
    }

    var isHarnessAgentActive: Bool { harnessSelection != nil }

    /// Tool steps render in their own group, away from the text, so text
    /// that resumes after one starts a new paragraph instead of running on
    /// from the sentence before it.
    nonisolated static func harnessTextLead(resumingAfterTool: Bool, content: String) -> String {
        guard resumingAfterTool,
            !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !content.hasSuffix("\n\n")
        else { return "" }
        return content.hasSuffix("\n") ? "\n" : "\n\n"
    }

    /// Waits before a message its harness never got is sent again.
    static var resendDelays: [Duration] = [.seconds(1), .seconds(5), .seconds(15)]

    /// Run one turn on the agent's harness, streaming into `turn`. With
    /// `ownTurn` nothing is sent: the harness started that turn itself, and
    /// only its output is shown.
    func runHarnessTurn(
        _ selection: HarnessSelection?,
        prompt: String,
        attachments: [Attachment],
        agentId: UUID,
        folderRoot: URL?,
        into turn: ChatTurn,
        runId: UUID,
        ownTurn: HarnessOwnTurn? = nil
    ) async {
        var runtime: HarnessRuntime?
        if case .resolved(let resolved)? = selection { runtime = resolved }
        guard runtime != nil || ownTurn != nil else {
            failHarnessTurn(HarnessError.runtimeMissing, on: turn)
            return
        }
        guard let chatId = sessionId else {
            failHarnessTurn(
                HarnessError.launchFailed(
                    runtime: runtime?.displayName ?? L("The harness"),
                    detail: L("This chat has no id yet.")
                ),
                on: turn
            )
            return
        }

        // Computer Use over the bridge runs only for a turn a person started
        // in this chat's window (`HarnessBridgeCall.attendedScope`).
        if HarnessBridgeCall.isAttendedTurn(
            hasWindow: windowState != nil && !isUnattendedRun,
            personPresent: ChatExecutionContext.hasPersonPresent,
            reviewsElsewhere: ChatExecutionContext.reviewsElsewhere
                || ChatExecutionContext.hasInteractiveToolReviewer
        ) {
            // Nobody asked for a turn the harness started itself.
            if ownTurn == nil { HarnessBridgeCall.beginAttendedTurn(chatId: chatId, runId: runId) }
        }
        defer { HarnessBridgeCall.endAttendedTurn(chatId: chatId, runId: runId) }

        let streamStart = Date()
        let processor = StreamingDeltaProcessor(turn: turn) { [weak self] in
            self?.rebuildVisibleBlocks()
        }
        var rollingRate = RollingTokenRate()
        var lastRateRefreshAt = Date.distantPast
        var authoritativeRate: Double?
        var firstOutputAt: Date?
        var lastNotice: String?
        var openDialogs: [String: ClarifyPromptState] = [:]
        var textFollowsTool = false
        var sawContextUsage = false

        func noteOutput(_ text: String) {
            let now = Date()
            if firstOutputAt == nil { firstOutputAt = now }
            harnessReplyHasOutput = true
            rollingRate.observe(tokens: ContextBudgetManager.estimateTokens(for: text), at: now)
            refreshLiveRate(rolling: &rollingRate, lastRefreshAt: &lastRateRefreshAt, now: now, turn: turn)
            turn.lastOutputAt = now
        }

        func appendNotice(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != lastNotice else { return }
            lastNotice = trimmed
            let quoted = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
                .map { "> \($0)" }
                .joined(separator: "\n")
            let lead = turn.contentIsEmpty ? "" : "\n\n"
            processor.receiveDelta("\(lead)\(quoted)\n\n")
        }

        let trace = ChatToolTraces.Key(chat: chatId, turn: turn.id)
        let environment = runtime?.environment ?? [:]
        let store = CredentialStore.current
        ChatToolTraces.shared.begin(
            trace,
            folder: folderRoot ?? HarnessScratch.root().appendingPathComponent(chatId.uuidString),
            secrets: { HarnessTurnDriver.secretsToMask(agentId: agentId, environment: environment, store: store) }
        )

        // Which turns each harness has seen (`HistoryHandoffStore`).
        let history = HistoryHandoffStore.shared
        var handoff: HistoryHandoff?
        let outbound = ownTurn == nil ? turns.last { $0.role == .user }?.id : nil
        var messageTaken = false
        let owner = ownTurn == nil ? runtime.map(HistoryOwner.init) : nil
        if let owner { history.runBegan(runId, chatId: chatId, owner: owner) }
        func endHistoryRun() {
            guard let owner else { return }
            history.runEnded(runId, chatId: chatId, owner: owner, untaken: messageTaken ? nil : outbound)
        }
        defer { endHistoryRun() }

        var failed = false
        var resends = 0
        while true {
            do {
                let session: HarnessSession
                let stream: AsyncThrowingStream<HarnessEvent, Error>
                if let ownTurn {
                    // Nil when a message sent meanwhile was taken into it.
                    guard let claimed = await ownTurn.session.claim(ownTurn.id) else { return }
                    session = ownTurn.session
                    stream = claimed
                    if let owner = await session.launchedRuntime.map(HistoryOwner.init) {
                        history.noteOwnReply(turn.id, chatId: chatId, owner: owner)
                    }
                    ConversationEventLog.shared.record(
                        sessionId: chatId,
                        text: L("Continued after a background task"),
                        icon: "arrow.turn.down.right",
                        at: turn.createdAt.addingTimeInterval(-0.001)
                    )
                } else if let runtime {
                    let context = try await HarnessTurnDriver.launchContext(
                        runtime: runtime,
                        chatId: chatId,
                        agentId: agentId,
                        folderRoot: folderRoot
                    )
                    guard isRunActive(runId) else { return }

                    session = await HarnessSessionManager.shared.session(for: chatId)
                    let previousFolder = await session.launchedWorkingDirectory
                    var message = HarnessTurnDriver.userMessage(text: prompt, attachments: attachments)
                    try checkPhoneKey()
                    if handoff == nil {
                        handoff = await prepareHistoryHandoff(
                            runtime: runtime,
                            context: context,
                            session: session,
                            prompt: prompt,
                            reply: turn.id,
                            runId: runId
                        )
                        guard isRunActive(runId) else { return }
                        // It may have ended while a model condensed.
                        try checkPhoneKey()
                    }
                    message.background = handoff?.background
                    message.ifSessionIsNew = handoff?.ifSessionIsNew
                    message.ifSessionExists = handoff?.ifSessionExists
                    stream = try await session.send(message, context: context)
                    if await session.isStillLimited(for: context) {
                        appendNotice(
                            L(
                                "Claude Code still runs without commands and file changes, so its background work isn't cut off. The first message after that work ends restarts it with everything."
                            )
                        )
                    }
                    if let handoff { history.sent(handoff.delivery, chatId: chatId, session: session) }
                    if isRunActive(runId) { hostTurnSession = session }

                    let newFolder = context.workingDirectory.standardizedFileURL.path
                    if let previousFolder, previousFolder != newFolder {
                        appendNotice(
                            String(
                                format: L("Working folder changed to %@. Restarted %@."),
                                context.isUserFolder ? newFolder : L("this chat's scratch folder"),
                                runtime.displayName
                            )
                        )
                    }
                } else {
                    return
                }

                for try await event in stream {
                    noteRunProgress(.stream)
                    guard isRunActive(runId) else { break }
                    switch event {
                    case .text(let text):
                        noteOutput(text)
                        let lead = Self.harnessTextLead(resumingAfterTool: textFollowsTool, content: turn.content)
                        textFollowsTool = false
                        processor.receiveDelta(lead + text)
                    case .reasoning(let text):
                        noteOutput(text)
                        processor.receiveReasoning(text)
                    case .toolStarted(let callId, let name):
                        textFollowsTool = true
                        harnessReplyHasOutput = true
                        await processor.finalize()
                        turn.noteRemoteToolStarted(callId: callId ?? name, name: name)
                        ChatToolTraces.shared.started(callId ?? name, name: name, in: trace)
                        rebuildVisibleBlocks()
                    // The card shows neither.
                    case .toolArguments(let callId, let name, let json):
                        ChatToolTraces.shared.arguments(json, of: callId, name: name, in: trace)
                    case .toolResult(let result):
                        ChatToolTraces.shared.result(result, in: trace)
                    case .toolFinished(let callId, let name, let isError, let message):
                        ChatToolTraces.shared.finished(callId ?? name, name: name, isError: isError, in: trace)
                        turn.noteRemoteToolFinished(
                            callId: callId ?? name,
                            name: name,
                            isError: isError,
                            failureMessage: message
                        )
                        if let callId,
                            let record = await HarnessBridgeCalls.shared.record(chatId: chatId, toolCallId: callId)
                        {
                            turn.noteRemoteToolDetail(
                                callId: callId,
                                arguments: record.arguments,
                                result: record.result
                            )
                        }
                        rebuildVisibleBlocks()
                    case .notice(let text, _):
                        appendNotice(text)
                    case .fastModeUnavailable:
                        if ClaudeCodeFastModeStore.shared.turnOffForMissingCredits(chatId: chatId) {
                            appendNotice(ClaudeCodeFastMode.creditsUnavailableNotice())
                        }
                    case .dialog(let request):
                        if let state = presentHarnessDialog(request, session: session) {
                            openDialogs[request.id] = state
                        }
                    case .stats(let outputTokens, let tokensPerSecond, let stopReason, _):
                        if outputTokens > 0 { turn.generationTokenCount = outputTokens }
                        if tokensPerSecond.isFinite, tokensPerSecond > 0 { authoritativeRate = tokensPerSecond }
                        if let stopReason { turn.terminalStopReason = stopReason }
                    case .contextUsage(let usage):
                        // Live in memory while the turn runs; written once below.
                        sawContextUsage = true
                        HarnessContextUsageStore.shared.update(chatId: chatId, reading: usage, persist: false)
                    case .messageTaken:
                        messageTaken = true
                        history.taken(chatId)
                        noteHostTurnTaken()
                    case .turnCompleted, .turnFailed, .ownTurnEnded:
                        // The session ends the stream for these.
                        break
                    }
                }
                break
            } catch is CancellationError {
                break
            } catch {
                guard isRunActive(runId) else { break }
                if ownTurn == nil { history.notTaken(chatId) }
                // The harness never got the person's message: send it again
                // rather than leave it behind. Host text goes back to its sender.
                if ownTurn == nil, !isHostTurnRun, !messageTaken, !harnessReplyHasOutput,
                    resends < Self.resendDelays.count,
                    (error as? HarnessError)?.canResend == true
                {
                    try? await Task.sleep(for: Self.resendDelays[resends])
                    resends += 1
                    if isRunActive(runId) { continue }
                    break
                }
                await processor.finalize()
                failed = turn.contentIsBlank
                failHarnessTurn(error, on: turn)
                break
            }
        }

        endHistoryRun()
        // Only an error message: nothing to tell another harness.
        if failed { history.skip(turn.id, chatId: chatId) }
        if let runtime, messageTaken { await noteHistorySessionFile(runtime, chatId: chatId) }

        if sawContextUsage { HarnessContextUsageStore.shared.flush() }

        // Nothing waits for an Osaurus tool call once the turn is over
        // (Stop, a failure, or a harness that exited mid-call).
        await HarnessBridgeCalls.shared.cancelAll(chatId: chatId)

        // Questions the harness stopped waiting for must not stay on screen.
        if !openDialogs.isEmpty {
            promptQueue.dismiss(Set(openDialogs.values.map { ObjectIdentifier($0) }))
        }
        await processor.finalize()
        turn.finalizeRemoteToolActivity()
        // Before anyone hears that the reply is over, unless it takes too long.
        await ChatToolTraces.shared.settle(within: ChatToolTraces.replyWait)

        // Same card as the built-in loop's; only its Save writes.
        if let proposal = WorkflowDraftStore.shared.takeSaveProposal(sessionID: chatId.uuidString),
            isRunActive(runId)
        {
            promptQueue.enqueue(
                .workflowSave(
                    WorkflowSavePromptState(
                        draftID: proposal.draftID,
                        name: proposal.name,
                        version: proposal.version,
                        changelog: proposal.changelog,
                        updates: proposal.updates,
                        trigger: WorkflowDraftTrigger.proposed(for: proposal.draftID)
                    )
                )
            )
        }

        if let firstOutputAt, ownTurn == nil {
            turn.timeToFirstToken = max(0, firstOutputAt.timeIntervalSince(streamStart))
        }
        turn.generationTokensPerSecond = rollingRate.finalRate(authoritativeTokensPerSecond: authoritativeRate)
        if turn.generationTokenCount == nil, rollingRate.totalTokens > 0 {
            turn.generationTokenCount = rollingRate.totalTokens
        }
        let endedAt = Date()
        if turn.completedAt == nil { turn.completedAt = endedAt }
        if turn.lastOutputAt == nil { turn.lastOutputAt = endedAt }
        isDirty = true
        rebuildVisibleBlocks()
    }

    private func failHarnessTurn(_ error: Error, on turn: ChatTurn) {
        let message = error.localizedDescription
        if turn.contentIsBlank {
            turn.content = message
        } else {
            turn.content += "\n\n" + message
        }
        lastStreamError = message
        lastStreamFailureKind = .harnessError
        rebuildVisibleBlocks()
    }

    /// Show a harness question in the clarify overlay and send the answer
    /// back. A chat with no window (a headless run) can't answer, so the
    /// question is cancelled immediately rather than left blocking.
    private func presentHarnessDialog(
        _ request: HarnessDialogRequest,
        session: HarnessSession
    ) -> ClarifyPromptState? {
        let respond: @MainActor (HarnessDialogResponse) -> Void = { response in
            Task { await session.respondToDialog(id: request.id, response: response) }
        }
        guard windowState != nil else {
            respond(.cancelled)
            return nil
        }

        let question: String
        var options: [String] = []
        let answer: (String) -> HarnessDialogResponse
        switch request.kind {
        case .select(let choices):
            question = request.title
            options = choices
            answer = { .value($0) }
        case .confirm(let message):
            question = [request.title, message].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            let yes = L("Yes")
            options = [yes, L("No")]
            answer = { .confirmed($0 == yes || $0.lowercased() == "yes") }
        case .input(let placeholder):
            question = [request.title, placeholder].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            answer = { .value($0) }
        case .editor(let prefill):
            if let prefill, !prefill.isEmpty {
                question = "\(request.title)\n\n```\n\(prefill)\n```"
            } else {
                question = request.title
            }
            answer = { .value($0) }
        }

        let state = ClarifyPromptState(
            question: question,
            options: options,
            onSubmit: { respond(answer($0)) },
            onCancel: { respond(.cancelled) }
        )
        promptQueue.enqueue(.clarify(state))
        return state
    }

    /// The composer chip's click: the same path as typing `/fast off`.
    func turnOffClaudeCodeFastMode() {
        _ = handleClaudeCodeFastModeCommand(ClaudeCodeFastMode.chipOffCommandText)
    }

    /// Run `/fast`, `/fast on` or `/fast off` typed in a Claude Code harness
    /// chat: no model turn, just the stored setting, transcript notices, and
    /// an idle process stopped so the next send relaunches with it. Returns
    /// false (and changes nothing) for any other text or chat.
    func handleClaudeCodeFastModeCommand(_ text: String, attachments: [Attachment] = []) -> Bool {
        guard attachments.isEmpty, hostDeviceElsewhere == nil,
            let command = ClaudeCodeFastMode.command(for: text, harness: harnessSelection)
        else { return false }
        if sessionId == nil {
            sessionId = UUID()
            createdAt = Date()
            isDirty = true
        }
        guard let chatId = sessionId else { return false }

        let history = ClaudeCodeFastMode.HistorySize(
            messages: turns.filter { $0.role == .user || $0.role == .assistant }.count,
            approximateTokens: ContextBudgetManager.estimateTokens(for: turns)
        )
        let change = ClaudeCodeFastModeStore.shared.apply(command, chatId: chatId)
        let notices = ClaudeCodeFastMode.notices(
            enabled: change.enabled,
            changed: change.changed,
            firstEnable: change.firstEnable,
            history: history
        )
        // The re-billing warning, when there is one, is the first row.
        let leadsWithWarning = change.enabled && change.changed && !history.isEmpty
        // Distinct times keep the rows in order once placed by time.
        let now = Date()
        for (offset, notice) in notices.enumerated() {
            ConversationEventLog.shared.record(
                sessionId: chatId,
                text: notice,
                icon: offset == 0 && leadsWithWarning ? "exclamationmark.triangle" : "bolt",
                at: now.addingTimeInterval(Double(offset) * 0.001)
            )
        }
        if change.changed {
            Task { await HarnessSessionManager.shared.endProcessIfIdle(chatId: chatId) }
        }
        return true
    }

    /// Shut down this chat's harness process (it resumes on the next send
    /// when the runtime supports it).
    func closeHarnessSession(for chatId: UUID? = nil) {
        guard let id = chatId ?? sessionId else { return }
        Task {
            await HarnessBridgeCalls.shared.cancelAll(chatId: id)
            await HarnessBridgeCalls.shared.clearRecords(chatId: id)
            await HarnessSessionManager.shared.close(chatId: id)
        }
    }
}
