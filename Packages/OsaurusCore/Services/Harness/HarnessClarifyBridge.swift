//
//  HarnessClarifyBridge.swift
//  osaurus
//
//  `clarify` for a harness agent. The built-in tool only works inside
//  Osaurus's own loop, which pauses and takes the person's next message as
//  the answer; a harness waits on its tool call instead. So the question
//  goes on the open chat's question card, and the answer comes back as the
//  call's result. For agents other than the Architect the question is also
//  raised on the attention channels (notification, paired phone).
//

import Foundation

enum HarnessClarifyBridge {
    static let toolName = "clarify"

    /// How long the card waits: under Claude Code's MCP tool timeout, so an
    /// answer given in time still reaches the harness.
    static let answerWindow: TimeInterval =
        TimeInterval(ClaudeCodeConfiguration.mcpToolTimeoutMilliseconds) / 1000 - 60

    /// The listing description: the built-in one promises the person's next
    /// message, which isn't how a harness gets the answer.
    static let description =
        "Ask the person a single critical question ONLY when the task is genuinely under-specified "
        + "— a required input is missing or contradictory and guessing wrong would change the result. "
        + "The question appears on the chat's question card and this call returns the person's answer. "
        + "For minor preferences, pick a sensible default and proceed. When the answer is one of a few "
        + "short choices (≤6), pass them as `options`; set `allowMultiple` only when more than one may "
        + "be picked."

    /// The listing description for every agent but the Architect.
    static let agentToolDescription =
        "Ask the person a question whenever you need their answer before you can continue: a missing or "
        + "ambiguous input, a choice between approaches, or a go-ahead for something they should decide. "
        + "The question appears on the chat's question card and this call returns the person's answer. "
        + "Pass 2 to 4 short `options`, your recommended option first; the person can still type their own "
        + "answer. Set `allowMultiple` only when more than one may be picked. Ask only here: do not also "
        + "write the question in your reply. For minor preferences, pick a sensible default and proceed."

    /// What an agent other than the Architect gets when nobody can answer.
    static let nobodyToAskMessage = "No one is here to answer; ask in your reply instead."

    enum Outcome: Sendable, Equatable {
        case answered(String)
        case dismissed
        case noWindow
        case expired
        case stopped
    }

    /// Eval seam: answers in place of the person. Nil is "nobody answered".
    @MainActor static var answerOverride: (@MainActor (_ chatId: UUID, _ question: String) -> String?)?

    /// The question queue of the window showing the chat, or nil.
    @MainActor static var queue: @MainActor (UUID) -> PromptQueue? = { chatId in
        ChatWindowManager.shared.session(forSessionId: chatId)?.promptQueue
    }

    /// The attention center a question is mirrored on; a seam for tests.
    @MainActor static var attention: @MainActor () -> AttentionCenter = { .shared }

    /// Whether `/mcp/tools` lists `clarify` to `grant`: the Architect, or any
    /// token bound to a chat. Not whether a person can answer now: Claude
    /// Code reads its tool list once per process, so a process started on an
    /// unattended turn would never get it. A call checks `canAsk`.
    static func canList(grant: HarnessGrant) -> Bool {
        grant.agentId == Agent.architectId || grant.chatId != nil
    }

    /// Whether `grant`'s harness may call `clarify` now. The
    /// Architect always may (its card says when no window shows the chat);
    /// any other agent only while a person can answer in its chat
    /// (`HarnessBridgeCall.personCanAnswer`).
    @MainActor
    static func canAsk(grant: HarnessGrant) -> Bool {
        if grant.agentId == Agent.architectId { return true }
        guard let chatId = grant.chatId else { return false }
        return HarnessBridgeCall.personCanAnswer(chatId)
    }

    /// A call from any agent but the Architect: refused when nobody can
    /// answer, else asked with the question mirrored on the attention
    /// channels.
    static func executeForAgent(grant: HarnessGrant, argumentsJSON: String) async -> String {
        guard let chatId = grant.chatId, await MainActor.run(body: { canAsk(grant: grant) }) else {
            return refusal(nobodyToAskMessage)
        }
        return await execute(chatId: chatId, argumentsJSON: argumentsJSON, askingAgentId: grant.agentId)
    }

    /// Validates like the built-in tool, asks, and returns the answer or a
    /// failure that tells the model how to continue. `askingAgentId` mirrors
    /// the question on the attention channels under that agent's name.
    static func execute(
        chatId: UUID,
        argumentsJSON: String,
        window: TimeInterval = answerWindow,
        askingAgentId: UUID? = nil
    ) async -> String {
        let validation = (try? await ClarifyTool().execute(argumentsJSON: argumentsJSON)) ?? ""
        if ToolEnvelope.isError(validation) { return validation }
        guard let payload = ClarifyTool.parse(argumentsJSON: argumentsJSON) else {
            return ToolEnvelope.failure(
                kind: .invalidArgs, message: "`question` must be a non-empty string.", field: "question",
                tool: toolName)
        }
        switch await ask(chatId: chatId, payload: payload, window: window, askingAgentId: askingAgentId) {
        case .answered(let answer):
            return ToolEnvelope.success(tool: toolName, result: ["answer": answer])
        case .dismissed:
            return refusal(
                "The person closed the question without answering. Continue with a sensible default, or "
                    + "ask in a short plain reply and end your turn.")
        case .noWindow:
            return refusal(
                "No window shows this chat, so nobody can answer the question card. Ask in a short plain "
                    + "reply and end your turn.")
        case .expired:
            return refusal(
                "Nobody answered within \(Int(window / 60)) minutes and the question card closed. Ask in a "
                    + "short plain reply and end your turn.")
        case .stopped:
            return refusal("The person stopped this turn before answering. End your turn now.")
        }
    }

    private static func refusal(_ message: String) -> String {
        ToolEnvelope.failure(kind: .unavailable, message: message, tool: toolName, retryable: false)
    }

    @MainActor
    private final class Pending {
        var state: ClarifyPromptState?
        var continuation: CheckedContinuation<Outcome, Never>?
        var attentionId: UUID?
        var center: AttentionCenter?

        func finish(_ outcome: Outcome) {
            continuation?.resume(returning: outcome)
            continuation = nil
            guard let id = attentionId, let center else { return }
            attentionId = nil
            if case .answered = outcome, center.resolve(id: id, with: AttentionProducers.inline(.replied)) { return }
            center.retract(id: id)
        }
    }

    /// Waits on the card until it's answered, closed, or expires. Cancelling
    /// the task (Stop) takes the card down. With `askingAgentId` the
    /// question is also a blocking attention item for the chat, which marks
    /// it waiting and can be answered from a notification or the phone.
    @MainActor
    static func ask(
        chatId: UUID,
        payload: ClarifyPayload,
        window: TimeInterval,
        askingAgentId: UUID? = nil
    ) async -> Outcome {
        if let answerOverride {
            return answerOverride(chatId, payload.question).map(Outcome.answered) ?? .noWindow
        }
        guard let queue = queue(chatId) else { return .noWindow }
        let pending = Pending()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .dismissed)
                    return
                }
                pending.continuation = continuation
                let state = ClarifyPromptState(
                    question: payload.question,
                    options: payload.options,
                    allowMultiple: payload.allowMultiple,
                    expiresAt: Date().addingTimeInterval(window),
                    onSubmit: { pending.finish(.answered($0)) },
                    onCancel: { pending.finish(.dismissed) }
                )
                pending.state = state
                queue.enqueue(.clarify(state))
                if let askingAgentId {
                    raiseAttention(
                        chatId: chatId,
                        agentId: askingAgentId,
                        payload: payload,
                        state: state,
                        expiresAt: Date().addingTimeInterval(window),
                        pending: pending,
                        queue: queue
                    )
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(window))
                    guard pending.continuation != nil else { return }
                    pending.finish(.expired)
                    queue.dismiss([ObjectIdentifier(state)])
                }
            }
        } onCancel: {
            Task { @MainActor in
                pending.finish(.stopped)
                if let state = pending.state { queue.dismiss([ObjectIdentifier(state)]) }
            }
        }
    }

    /// Mirrors the card the way a built-in loop's question is
    /// (`ChatSession.syncClarifyAttention`): an answer from another surface
    /// is the call's result and takes the card down.
    @MainActor
    private static func raiseAttention(
        chatId: UUID,
        agentId: UUID,
        payload: ClarifyPayload,
        state: ClarifyPromptState,
        expiresAt: Date,
        pending: Pending,
        queue: PromptQueue
    ) {
        let center = attention()
        let agent = AgentManager.shared.agent(for: agentId)
        var item = AttentionItem(
            kind: .clarification,
            agent: agent.map { Participant.agent(name: $0.name, address: $0.agentAddress) },
            agentId: agentId,
            sessionId: chatId,
            title: L("\(agent?.name ?? L("Your agent")) has a question"),
            body: payload.question,
            expiresAt: expiresAt
        )
        item.replyOptions = payload.options
        item.allowsMultipleReplies = payload.allowMultiple
        pending.center = center
        pending.attentionId = item.id
        center.raise(item) { resolution in
            // Nil once the card settled it first.
            guard pending.attentionId != nil else { return }
            pending.attentionId = nil
            let reply = resolution.replyText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            switch resolution.outcome {
            case .replied where !reply.isEmpty: pending.finish(.answered(reply))
            case .timedOut: pending.finish(.expired)
            default: pending.finish(.dismissed)
            }
            queue.dismiss([ObjectIdentifier(state)])
        }
    }
}
