//
//  DispatchSessionContinuation.swift
//  osaurus
//
//  `POST /agents/{id}/dispatch` with `osaurus_session_id`: the owner's phone
//  sends its next message into one of the Mac's own chats, a coder (harness)
//  agent's included, which `/agents/{id}/run` refuses. The message becomes
//  the chat's next user turn and the chat's own agent answers it there, so
//  the task id the dispatch returns is the chat's id
//  (docs/MOBILE_PROTOCOL.md, dispatch).
//
//  Every way it can't go is refused with its reason; a new chat is never
//  started in its place, and a message the chat would not answer (a local
//  command, a chat another Mac runs, a busy local model) is refused up front rather than
//  accepted as a task that never starts. `/agents/{id}/run` applies the
//  same owner rule and refusal codes to its own `osaurus_session_id`
//  (`runRefusal`).
//

import Foundation
import NIOHTTP1

enum DispatchSessionContinuation {

    /// Why the chat the caller named can't take the message.
    enum Refusal: Error, Equatable, Sendable {
        /// Only this Mac's owner (loopback, or a master key) may name a chat.
        case ownerOnly
        /// The value isn't a chat id.
        case invalidSessionId
        /// The prompt is a command the chat handles locally (`/fast` in a
        /// Claude Code chat), not a message its agent answers.
        case localCommand(String)
        /// A built-in agent (the Default agent, the Architect, …): never
        /// reachable from outside the app.
        case builtInAgent
        /// No chat with that id, or one the owner may not continue (a
        /// teammate's shared-agent chat).
        case sessionNotFound
        /// The chat belongs to another agent.
        case agentMismatch
        /// A reply is running in that chat right now.
        case busy
        /// The local model is generating for another chat, and this chat's
        /// model would compete with it.
        case localModelBusy
        /// The chat is walking the person through first-run setup.
        case onboarding
        /// Another of the owner's Macs runs this chat's agent.
        case hostedElsewhere
        /// The dispatcher refused for a reason none of the above names.
        case dispatchFailed

        var status: HTTPResponseStatus {
            switch self {
            case .ownerOnly, .builtInAgent: return .forbidden
            case .invalidSessionId, .localCommand: return .badRequest
            case .sessionNotFound: return .notFound
            case .agentMismatch, .busy, .localModelBusy, .onboarding, .hostedElsewhere: return .conflict
            case .dispatchFailed: return .internalServerError
            }
        }

        var code: String {
            switch self {
            case .ownerOnly: return "owner_only"
            case .invalidSessionId, .localCommand: return "invalid_request"
            case .builtInAgent: return "built_in_agent_not_exposable"  // `BuiltInAgentGuardError.code`
            case .sessionNotFound: return "session_not_found"
            case .agentMismatch: return "session_agent_mismatch"
            case .busy, .localModelBusy, .onboarding: return "session_busy"
            case .hostedElsewhere: return "session_hosted_elsewhere"
            case .dispatchFailed: return "dispatch_failed"
            }
        }

        var message: String {
            switch self {
            case .ownerOnly:
                return "Only this Mac's owner can continue one of its chats."
            case .invalidSessionId:
                return "osaurus_session_id must be a chat id (UUID string)."
            case .localCommand(let command):
                return "\(command) changes a setting of the chat on the Mac and isn't a message to the agent; "
                    + "change it on the Mac."
            case .builtInAgent:
                return "Built-in agents are only available inside the Osaurus app."
            case .sessionNotFound:
                return "No chat on this Mac has that osaurus_session_id."
            case .agentMismatch:
                return "That chat belongs to a different agent."
            case .busy:
                return "That chat is replying right now. Try again when it finishes."
            case .localModelBusy:
                return "The local model is answering another chat. Try again when it finishes."
            case .onboarding:
                return "That chat is running Osaurus setup. Finish it on the Mac."
            case .hostedElsewhere:
                return "Another of your Macs runs that chat's agent. Send the message there."
            case .dispatchFailed:
                return "The message could not be sent into that chat."
            }
        }

        var bodyJSON: String {
            let body = ["error": code, "message": message]
            return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        }
    }

    /// The chat the request body names, nil when it names none (the
    /// field is absent or null): the dispatch then runs as it always has.
    static func requestedSessionId(in json: [String: Any]) -> Result<UUID, Refusal>? {
        guard let raw = json["osaurus_session_id"], !(raw is NSNull) else { return nil }
        guard let text = raw as? String, let id = UUID(uuidString: text) else { return .failure(.invalidSessionId) }
        return .success(id)
    }

    /// The chat's live copy: its Mac window, another live owner, or the
    /// dispatch still holding it.
    @MainActor
    static func liveSession(_ sessionId: UUID, manager: BackgroundTaskManager = .shared) -> ChatSession? {
        ChatWindowManager.shared.session(forSessionId: sessionId)
            ?? LiveChatSessionRegistry.shared.liveSession(for: sessionId)
            ?? manager.backgroundTasks[sessionId]?.chatSession
    }

    /// The one built-in agent a dispatch may reach: the Default agent while it
    /// runs on a harness, for a caller holding the owner's all-agents key
    /// (`HTTPHandler.callerMayReadChatContent`: loopback or the Secure
    /// Channel, never a browser, the app or CLI token, or another key).
    @MainActor
    static func reachesDefaultAgent(_ agentId: UUID?, holdsAllAgentsKey: Bool) -> Bool {
        guard holdsAllAgentsKey, agentId == Agent.defaultId,
            case .resolved? = AgentManager.shared.effectiveHarness(for: Agent.defaultId)
        else { return false }
        return true
    }

    /// Whether `sessionId` can take `prompt` as the next message for
    /// `agentId` now. `callerOwnsThisMac` is the same gate
    /// `/agents/{id}/run` applies to `osaurus_session_id`: loopback, or a
    /// master-scoped key.
    @MainActor
    static func refusal(
        sessionId: UUID,
        agentId: UUID,
        prompt: String,
        callerOwnsThisMac: Bool,
        reachesDefaultAgent: Bool = false,
        manager: BackgroundTaskManager = .shared
    ) -> Refusal? {
        guard callerOwnsThisMac else { return .ownerOnly }
        // `dispatchChat` refuses a built-in agent on every surface but the
        // in-app chat, loopback included, with one exception
        // (`reachesDefaultAgent`).
        if !reachesDefaultAgent,
            Agent.rejectBuiltInForExternalSurface(agentId, source: "http/agents/dispatch") != nil
        {
            return .builtInAgent
        }
        let db = ConversationStores.current
        do { try db.open() } catch { return .sessionNotFound }
        guard let data = db.loadSession(id: sessionId) else { return .sessionNotFound }
        // A teammate's shared-agent chat (or another hosted row) is not the
        // owner's to continue.
        guard data.workspace == nil else { return .sessionNotFound }
        guard BackgroundTaskManager.continues(data, agentId: agentId, workspace: nil) else {
            return .agentMismatch
        }
        if manager.backgroundTasks[sessionId]?.status.isActive == true { return .busy }
        if RemoteSessionContinuation.isPhoneReplying(sessionId) { return .busy }
        if let live = liveSession(sessionId, manager: manager) {
            guard live.isAvailableForDispatchReattachment else { return .busy }
            return sendRefusal(prompt: prompt, session: live)
        }
        // No live copy: the dispatch loads the stored chat into a session
        // of its own, with no window, under the chat's stored model.
        let harness = AgentManager.shared.effectiveHarness(for: agentId)
        return sendRefusal(
            prompt: prompt,
            harness: harness,
            hostDeviceElsewhere: hostDeviceElsewhere(data.hostDevice),
            localModelBusy: localModelBusy(for: data, harness: harness),
            onboarding: false
        )
    }

    #if DEBUG
        /// Stands in for another chat streaming a local model.
        @MainActor static var localModelBusyForTesting = false
    #endif

    /// Whether another chat's local model keeps a chat without a live copy
    /// from replying: with its stored model, or with `model`.
    @MainActor
    static func localModelBusy(
        for data: ChatSessionData,
        harness: HarnessSelection?,
        model: String? = nil
    ) -> Bool {
        #if DEBUG
            if localModelBusyForTesting { return true }
        #endif
        guard harness == nil, let model = model ?? data.selectedModel,
            ChatWindowManager.shared.isOtherWindowStreamingLocalModel(excluding: nil, forModel: model)
        else { return false }
        return ChatSession.refusesLocalBusySend(
            source: data.source,
            localModelBusyInOtherWindow: ModelManager.findInstalledModelFromCache(named: model) != nil
        )
    }

    /// Whether `/agents/{id}/run` may continue `sessionId`: the same owner
    /// rule and refusals as the dispatch above, for the chats `/run` loads
    /// (`RemoteSessionContinuation.isContinuable`, the phone's own hosted
    /// rows included). `startsChat` is `osaurus_create_session` sent with a
    /// paired phone's key: an id no chat has yet is then the chat the run
    /// starts. Any other caller naming an unknown id is refused.
    @MainActor
    static func runRefusal(
        sessionId: UUID,
        agentId: UUID,
        callerOwnsThisMac: Bool,
        startsChat: Bool,
        manager: BackgroundTaskManager = .shared
    ) -> Refusal? {
        guard callerOwnsThisMac else { return .ownerOnly }
        guard RemoteSessionContinuation.isContinuable(sessionId),
            let data = ChatSessionsManager.shared.session(for: sessionId)
        else { return startsChat ? nil : .sessionNotFound }
        guard (data.agentId ?? Agent.defaultId) == agentId else { return .agentMismatch }
        if RemoteSessionContinuation.isDispatchReplying(sessionId, manager: manager) { return .busy }
        return nil
    }

    /// The in-band error a streaming `/run` ends with for `refusal`: the
    /// code first, so a client can tell the cases apart.
    static func streamErrorMessage(_ refusal: Refusal) -> String {
        "\(refusal.code): \(refusal.message)"
    }

    /// The answer when `dispatchChat` returned nil for a continuation the
    /// check had passed: the chat changed meanwhile (a reply started in
    /// it), so ask again for the reason. A refusal the check doesn't know
    /// is the dispatcher's own (`isDispatchRequestValid`, a store that
    /// would not open), reported as such and never as "busy".
    @MainActor
    static func refusalAfterDispatchFailed(
        sessionId: UUID,
        agentId: UUID,
        prompt: String,
        reachesDefaultAgent: Bool = false,
        manager: BackgroundTaskManager = .shared
    ) -> Refusal {
        refusal(
            sessionId: sessionId,
            agentId: agentId,
            prompt: prompt,
            callerOwnsThisMac: true,
            reachesDefaultAgent: reachesDefaultAgent,
            manager: manager
        )
            ?? .dispatchFailed
    }

    /// Why `session`'s `send` would start no reply for `prompt`: the early
    /// returns `ChatSession.send` takes for a typed message, other than the
    /// run-in-progress ones `isAvailableForDispatchReattachment` covers.
    /// Checked again by the dispatcher right before it sends, so a chat
    /// that changed after the HTTP check fails its task instead of leaving
    /// it running with nothing to wait for.
    @MainActor
    static func sendRefusal(prompt: String, session: ChatSession) -> Refusal? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return sendRefusal(
            prompt: prompt,
            harness: session.harnessSelection,
            hostDeviceElsewhere: session.hostDeviceElsewhere,
            localModelBusy: session.refusesLocalBusySend,
            onboarding: session.source == .chat && !trimmed.isEmpty
                && OnboardingFirstRun.shared.routesTypedMessage(in: session)
        )
    }

    /// The pure decision behind both `sendRefusal` overloads, in the order
    /// `ChatSession.send` takes its early returns.
    static func sendRefusal(
        prompt: String,
        harness: HarnessSelection?,
        hostDeviceElsewhere: String?,
        localModelBusy: Bool,
        onboarding: Bool
    ) -> Refusal? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        // `/fast` (`/fast on`, `/fast off`) in a Claude Code chat toggles a
        // setting and starts no turn. It is the only text `send` handles
        // locally; every other slash command is resolved by the Mac's
        // composer before `send`, so through dispatch it is ordinary text.
        // `/agents/{id}/run` refuses coder agents before `runRefusal`, so
        // only the dispatch reaches this.
        if hostDeviceElsewhere == nil, ClaudeCodeFastMode.command(for: trimmed, harness: harness) != nil {
            return .localCommand("/fast")
        }
        if hostDeviceElsewhere != nil { return .hostedElsewhere }
        if localModelBusy { return .localModelBusy }
        if onboarding { return .onboarding }
        return nil
    }

    /// `ChatSession.hostDeviceElsewhere` for a stored chat.
    @MainActor
    static func hostDeviceElsewhere(_ hostDevice: String?) -> String? {
        guard let hostDevice, !hostDevice.isEmpty else { return nil }
        if let me = SyncService.shared.core?.deviceKey(), me == hostDevice { return nil }
        return hostDevice
    }

    /// The dispatch that sends `prompt` into `sessionId` as its next user
    /// turn. Same surface binding as a new dispatch from this caller. The
    /// chat keeps its own folder (`ExecutionContext.keepsSessionFolder`).
    /// No toast while the chat is open in a Mac window: the reply shows
    /// there.
    @MainActor
    static func request(
        prompt: String,
        agentId: UUID,
        sessionId: UUID,
        externalSurface: Bool,
        attachments: [Attachment] = []
    ) -> DispatchRequest {
        var request = DispatchRequest(
            prompt: prompt,
            agentId: agentId,
            showToast: ChatWindowManager.shared.session(forSessionId: sessionId) == nil,
            source: .http,
            externalSurface: externalSurface,
            continueSessionId: sessionId
        )
        request.continuesWithUserTurn = true
        request.attachments = attachments
        return request
    }
}
