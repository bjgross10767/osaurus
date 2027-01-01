//
//  ChatSession+Hooks.swift
//  osaurus
//
//  The chat side of user hooks (docs/HOOKS.md): SessionStart and
//  UserPromptSubmit before a typed message reaches the model, Stop after a
//  turn ends. Tool hooks live in `ToolRegistry+Hooks.swift`.
//

import Foundation

/// Per-chat hook bookkeeping.
struct ChatHookState {
    /// SessionStart already ran for this chat.
    var sessionStartFired = false
    /// Stop-hook continuations in a row; a typed message resets it.
    var consecutiveStopContinuations = 0
    /// The surface the running turn came from, captured at send time so the
    /// Stop hook, which fires after the run's task-locals are gone, sees it.
    var runOrigin: HookOrigin?
}

/// Which pre-send hooks one message needs.
struct ChatPromptHookPlan {
    let origin: HookOrigin
    let firesSessionStart: Bool
    let firesPrompt: Bool
}

extension ChatSession {
    /// File name of the attachment that carries hook context to the model.
    static let hookContextFilename = "hook-context.md"

    /// The surface this chat's own events come from, or nil when Osaurus
    /// fires no chat hooks for it: a chat another Mac or a harness (Claude
    /// Code runs its own hooks) answers, or a delegated subagent session.
    func chatHookOrigin() -> HookOrigin? {
        guard !isRemoteAgentTarget, harnessSelection == nil, hostDeviceElsewhere == nil, source != .delegation
        else { return nil }
        return HookOrigin.resolve(
            sessionSource: source,
            isExternalSurface: ChatExecutionContext.isExternalSurface,
            isUnattendedDispatch: ChatExecutionContext.isUnattendedDispatch,
            isHarnessBridgeCall: false,
            isRemoteHosted: ChatExecutionContext.syncReviewerScope != nil
                || ChatExecutionContext.hasRemoteReviewer
                || ChatExecutionContext.ownerApprovalRoute != nil
        )
    }

    /// Called at the start of every send. Returns the hooks a typed message
    /// must pass first, or nil when none would run (the send then stays
    /// synchronous, exactly as without hooks).
    func preparePromptHooks(hasContent: Bool, isHostContinuation: Bool) -> ChatPromptHookPlan? {
        let origin = chatHookOrigin()
        hookState.runOrigin = origin
        guard hasContent, !isHostContinuation else { return nil }
        hookState.consecutiveStopContinuations = 0
        guard let origin else { return nil }
        let firesSessionStart =
            turns.isEmpty && !hookState.sessionStartFired
            && HookService.hasHandlers(for: .sessionStart, matching: "startup", origin: origin)
        let firesPrompt = HookService.hasHandlers(for: .userPromptSubmit, origin: origin)
        guard firesSessionStart || firesPrompt else { return nil }
        return ChatPromptHookPlan(origin: origin, firesSessionStart: firesSessionStart, firesPrompt: firesPrompt)
    }

    var hookWorkingDirectory: URL {
        folderState.context?.rootPath ?? FileManager.default.homeDirectoryForCurrentUser
    }

    /// Hooks key their state on `session_id`, so a new chat gets its id now.
    private func hookSessionId() -> String {
        if let sessionId { return sessionId.uuidString }
        let id = UUID()
        sessionId = id
        createdAt = Date()
        isDirty = true
        return id.uuidString
    }

    /// SessionStart (first message only), then UserPromptSubmit.
    func runPromptHooks(_ plan: ChatPromptHookPlan, prompt: String) async -> PromptHookResult {
        let sessionId = hookSessionId()
        let directory = hookWorkingDirectory
        var combined = PromptHookResult()
        if plan.firesSessionStart {
            hookState.sessionStartFired = true
            let start = await HookService.sessionStart(
                sessionId: sessionId,
                workingDirectory: directory,
                origin: plan.origin
            )
            combined.additionalContext += start.additionalContext
        }
        if plan.firesPrompt {
            let submit = await HookService.userPromptSubmit(
                prompt: prompt,
                sessionId: sessionId,
                workingDirectory: directory,
                origin: plan.origin
            )
            if submit.blocked { return submit }
            combined.additionalContext += submit.additionalContext
        }
        return combined
    }

    /// Hook context rides with the message as a visible document, the way
    /// the Architect's sidebar edits do, so the user can see what the model
    /// was told.
    static func hookContextAttachment(_ context: [String]) -> Attachment? {
        let text = context.filter { !$0.isEmpty }.joined(separator: "\n\n")
        guard !text.isEmpty else { return nil }
        return .document(filename: hookContextFilename, content: text, fileSize: text.utf8.count)
    }

    /// The error line above the composer: bad turn parameters, or a hook
    /// that blocked the last message.
    var composerNotice: String? { turnParametersError ?? promptHookNotice }

    /// The line above the composer while a less trusted agent's text lowers
    /// this chat: what that means, and that typing here ends it.
    var trustNotice: String? {
        let store = AgentTrustStore.shared
        if carriedTextTrust != nil {
            return L(
                "This chat carries text from a less trusted agent, so it is limited: tools ask first, and Claude Code can't run commands or change files. The first message, which takes that text along, does not lift this; the next one does."
            )
        }
        guard let sessionId, let trust = store.turnTrust(ofChat: sessionId) else { return nil }
        if trust.isLimited {
            return L(
                "This chat is limited: a less trusted agent answered here and nobody has checked its text. Tools ask first, and Claude Code can't run commands or change files. Send a message here to lift this."
            )
        }
        guard !store.isUnreadable, trust.level < store.level(asCaller: agentId ?? Agent.defaultId) else { return nil }
        return L(
            "This chat acts at the \(trust.level.displayName) trust level, because a less trusted agent may have written in it. Send a message here to lift this."
        )
    }

    /// The message shown above the composer when a hook blocks a prompt.
    static func promptBlockedNotice(reason: String?) -> String {
        guard let reason, !reason.isEmpty else { return L("A hook blocked this message.") }
        return L("A hook blocked this message: \(reason)")
    }

    /// Stop hooks after a clean turn. A block (or added context) sends the
    /// hook's text back as a host continuation so the agent keeps working;
    /// after `maxConsecutiveStopContinuations` in a row the turn just ends.
    func runStopHooksIfEligible(turnRan: Bool, folderContinuationPending: Bool) {
        guard turnRan, !stopRequested, lastStreamError == nil, !folderContinuationPending,
            let origin = hookState.runOrigin,
            HookService.hasHandlers(for: .stop, origin: origin)
        else { return }
        guard hookState.consecutiveStopContinuations < HookService.maxConsecutiveStopContinuations else {
            hookState.consecutiveStopContinuations = 0
            return
        }
        let lastMessage = turns.last(where: { $0.role == .assistant })?.content ?? ""
        let stopHookActive = hookState.consecutiveStopContinuations > 0
        let sessionId = hookSessionId()
        let directory = hookWorkingDirectory
        Task { @MainActor [weak self] in
            let result = await HookService.stop(
                lastAssistantMessage: lastMessage,
                stopHookActive: stopHookActive,
                sessionId: sessionId,
                workingDirectory: directory,
                origin: origin
            )
            guard let self else { return }
            guard let continuation = result.continuation else {
                self.hookState.consecutiveStopContinuations = 0
                return
            }
            // The user (or a queued message) moved on while the hook ran.
            guard self.isIdleForHookContinuation, !self.queuedSends.contains(where: \.goesByItself) else { return }
            self.hookState.consecutiveStopContinuations += 1
            self.send("Stop hook feedback:\n" + continuation, taskIntent: .hostContinuation)
        }
    }
}
