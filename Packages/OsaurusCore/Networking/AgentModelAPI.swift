//
//  AgentModelAPI.swift
//  osaurus
//
//  `GET` / `PUT /agents/{id}/model`: what an agent runs on (a harness runtime
//  such as Claude Code, or Osaurus's own loop) and its model, read and picked
//  as in the Mac's model picker. `ModelsAPI` matches the route and
//  `HTTPHandler` applies its caller rule; everything else is here.
//
//  The runtime decides which account and which rights the agent works with, so
//  the routes are the owner's alone, everything a pick depends on is checked
//  before the first save, and no change is saved that isn't on record
//  (`AgentModelChangeLog`). `apply` does all of it without suspending.
//

import Foundation
import NIOHTTP1

enum AgentModelAPI {

    /// Longest wait for the runtimes' sign-in checks.
    static let checkTimeout: Duration = .seconds(5)

    /// Largest body of a `PUT`; a real one is a few hundred bytes.
    static let maxBodyBytes = 16 * 1024

    // MARK: - Feature flag

    private struct Announcement: Decodable { let announced: Bool }

    /// Whether `features` lists `agent_model`: only once the owner's
    /// `config/agent-model-api.json` says `{"announced": true}`. Read each
    /// time. The routes answer either way.
    static var isAnnounced: Bool {
        let file = OsaurusPaths.config().appendingPathComponent("agent-model-api.json")
        guard let data = try? Data(contentsOf: file) else { return false }
        return (try? JSONDecoder().decode(Announcement.self, from: data))?.announced ?? false
    }

    // MARK: - JSON

    struct Selection: Encodable, Equatable {
        /// Nil on Osaurus's own loop.
        var runtimeId: UUID?
        var model: String?
        var label: String?
        var provider: String?

        enum CodingKeys: String, CodingKey {
            case model, label, provider
            case runtimeId = "runtime_id"
        }

        /// Writes what is missing as null.
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(runtimeId?.uuidString, forKey: .runtimeId)
            try container.encode(model, forKey: .model)
            try container.encode(label, forKey: .label)
            try container.encode(provider, forKey: .provider)
        }
    }

    struct Choice: Encodable, Equatable {
        /// Nil for a runtime that picks its own model.
        let id: String?
        let label: String

        enum CodingKeys: String, CodingKey { case id, label }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(label, forKey: .label)
        }
    }

    struct Runtime: Encodable, Equatable {
        let id: String
        let name: String
        let kind: String
        let state: String
        /// Always false: a client asks nobody. Kept for apps that read it.
        var needsApproval = false
        let choices: [Choice]

        enum CodingKeys: String, CodingKey {
            case id, name, kind, state, choices
            case needsApproval = "needs_approval"
        }
    }

    struct Answer: Encodable, Equatable {
        let agentId: UUID
        let selection: Selection
        let locked: Bool
        let runtimes: [Runtime]
        /// Only a `PUT` has `previous`: nil inside when it changed nothing.
        var previous: Selection??

        enum CodingKeys: String, CodingKey {
            case locked, runtimes, previous
            case agentId = "agent_id"
        }

        func encode(to encoder: Encoder) throws {
            try selection.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(agentId.uuidString, forKey: .agentId)
            try container.encode(locked, forKey: .locked)
            try container.encode(runtimes, forKey: .runtimes)
            if let previous { try container.encode(previous, forKey: .previous) }
        }
    }

    // MARK: - Body

    struct Pick: Equatable, Sendable {
        /// Nil: Osaurus's own loop.
        var runtimeId: UUID?
        var model: String?
        /// The chat the pick was made in.
        var chatId: UUID?
    }

    /// The parsed body, or its 400 (413 when too large to read). `runtime_id` and `model` must be there,
    /// null or not; a key the route doesn't know, or one given twice, is
    /// refused rather than guessed at.
    static func pick(from body: Data) -> Result<Pick, ModelsAPIReply> {
        let invalid = ModelsAPI.error(
            .badRequest,
            "invalid_request",
            #"Expected {"runtime_id": "<uuid>" | null, "model": "<id>" | null, "chat_id": "<uuid>"}, chat_id optional."#
        )
        guard body.count <= maxBodyBytes else {
            return .failure(
                ModelsAPI.error(.payloadTooLarge, "request_too_large", "The body is larger than \(maxBodyBytes) bytes.")
            )
        }
        // The parser also reads UTF-16 and UTF-32, which `stringCount` can't.
        guard !body.contains(0), String(data: body, encoding: .utf8) != nil,
            let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            Set(object.keys).isSubset(of: ["runtime_id", "model", "chat_id"]),
            let runtime = object["runtime_id"], let model = object["model"],
            object.values.allSatisfy({ $0 is String || $0 is NSNull }),
            // The parser keeps one of two equal keys. The other still counts here.
            stringCount(in: body) == object.count + object.values.filter({ $0 is String }).count
        else { return .failure(invalid) }

        var pick = Pick(model: model as? String)
        if let text = runtime as? String {
            guard let id = UUID(uuidString: text) else { return .failure(invalid) }
            pick.runtimeId = id
        }
        if let chat = object["chat_id"] {
            guard let id = (chat as? String).flatMap(UUID.init(uuidString:)) else { return .failure(invalid) }
            pick.chatId = id
        }
        return .success(pick)
    }

    /// How many strings valid JSON holds, keys included.
    private static func stringCount(in json: Data) -> Int {
        var quotes = 0
        var escaped = false
        for byte in json {
            if escaped {
                escaped = false
            } else if byte == UInt8(ascii: "\\") {
                escaped = true
            } else if byte == UInt8(ascii: "\"") {
                quotes += 1
            }
        }
        return quotes / 2
    }

    // MARK: - Routes

    /// `GET` without a body, `PUT` with one.
    @MainActor
    static func respond(
        agentId: UUID,
        body: Data?,
        availability: HarnessRuntimeAvailability = .shared
    ) async -> ModelsAPIReply {
        var pick: Pick?
        if let body {
            switch Self.pick(from: body) {
            case .success(let parsed): pick = parsed
            case .failure(let reply): return reply
            }
        }
        if let refusal = agentRefusal(agentId) { return refusal }

        let manager = AgentManager.shared
        let items = await ModelPickerItemCache.shared.currentItems()
        var previous: Selection??
        if let pick {
            if let runtime = pick.runtimeId.flatMap(HarnessRuntimeStore.shared.runtime(id:)) {
                await availability.check([runtime], timeout: checkTimeout, trustingReady: false)
            }
            let chat = await chat(pick.chatId, of: agentId)
            // Whoever hung up also ended the wait above, so nothing is known.
            guard !Task.isCancelled else {
                return ModelsAPI.error(.requestTimeout, "cancelled", "The caller hung up, so nothing was changed.")
            }
            let applied = apply(
                pick,
                to: agentId,
                chat: chat,
                items: items,
                availability: availability
            )
            switch applied {
            case .success(let before): previous = .some(before)
            case .failure(let reply): return reply
            }
        }
        if manager.lockedModel(for: agentId) == nil {
            let runtimes = HarnessRuntimeStore.shared.all()
            if pick == nil {
                await availability.check(runtimes, timeout: checkTimeout)
                if let refusal = agentRefusal(agentId) { return refusal }
            } else {
                // The pick is made: answer now, with the states known by now.
                availability.refresh(runtimes)
            }
        }
        var answer = answer(for: agentId, items: items, availability: availability)
        answer.previous = previous
        return ModelsAPI.encoded(answer)
    }

    @MainActor
    private static func agentRefusal(_ agentId: UUID) -> ModelsAPIReply? {
        if let builtIn = Agent.rejectBuiltInForExternalSurface(agentId, source: "http/agents/model") {
            return ModelsAPI.error(.forbidden, builtIn.code, builtIn.message)
        }
        guard let agent = AgentManager.shared.agent(for: agentId) else { return ModelsAPI.agentNotFound() }
        guard agent.isBuiltIn else { return nil }
        return ModelsAPI.error(
            .forbidden,
            "built_in_agent_not_exposable",
            "Built-in agents are only available inside the Osaurus app."
        )
    }

    // MARK: - Reading

    @MainActor
    static func answer(
        for agentId: UUID,
        items: [ModelPickerItem],
        availability: HarnessRuntimeAvailability
    ) -> Answer {
        let locked = AgentManager.shared.lockedModel(for: agentId) != nil
        return Answer(
            agentId: agentId,
            selection: selection(of: agentId, items: items),
            locked: locked,
            // The Mac offers a locked agent none (`offersHarnessRuntimes`).
            runtimes: locked ? [] : runtimes(for: agentId, availability: availability)
        )
    }

    @MainActor
    static func selection(of agentId: UUID, items: [ModelPickerItem]) -> Selection {
        let manager = AgentManager.shared
        switch manager.effectiveHarness(for: agentId) {
        case .missing(let id)?:
            return Selection(runtimeId: id)
        case .resolved(let runtime)?:
            let id = ChatHarnessPickerOption.selectedID(
                runtime: runtime,
                claudeConfig: manager.effectiveClaudeCodeConfig(for: agentId)
            )
            let option = options(for: runtime, agentId: agentId).first { $0.id == id }
            return selection(option, of: runtime)
        case nil:
            return selection(ofModel: builtInModel(of: agentId, items: items), items: items)
        }
    }

    /// An agent on `runtime` with this row of its models.
    static func selection(_ option: ChatHarnessPickerOption?, of runtime: HarnessRuntime) -> Selection {
        Selection(
            runtimeId: runtime.id,
            model: option?.claudeModel,
            label: option?.title,
            provider: runtime.displayName
        )
    }

    /// An agent on Osaurus's own loop with this model.
    static func selection(ofModel model: String?, items: [ModelPickerItem]) -> Selection {
        let item = items.first { $0.id == model }
        return Selection(model: model, label: item?.displayName, provider: item?.source.displayName)
    }

    /// The model the agent uses on Osaurus's own loop, by its picker id.
    @MainActor
    static func builtInModel(of agentId: UUID, items: [ModelPickerItem]) -> String? {
        AgentManager.shared.effectiveModel(for: agentId).map {
            ChatSession.resolvePickerModelId($0, in: items) ?? $0
        }
    }

    /// The runtime's rows in the Mac's picker for this agent.
    @MainActor
    private static func options(for runtime: HarnessRuntime, agentId: UUID) -> [ChatHarnessPickerOption] {
        let manager = AgentManager.shared
        let isCurrent = manager.effectiveRuntime(for: agentId).harnessId == runtime.id
        return ChatHarnessPickerOption.options(
            for: runtime,
            currentClaudeModel: isCurrent ? manager.effectiveClaudeCodeConfig(for: agentId).resolvedModel : nil
        )
    }

    @MainActor
    private static func runtimes(for agentId: UUID, availability: HarnessRuntimeAvailability) -> [Runtime] {
        let manager = AgentManager.shared
        let all = HarnessRuntimeStore.shared.all()
        let current = manager.effectiveRuntime(for: agentId).harnessId
        let columns = ChatModelPickerProvider.harnessProviders(
            runtimes: all,
            current: current.map { ($0, manager.effectiveClaudeCodeConfig(for: agentId).resolvedModel) },
            availability: availability.states,
            listsUnchecked: true
        )
        return columns.compactMap { column in
            guard let id = column.harnessOptions.first?.runtimeId,
                let runtime = all.first(where: { $0.id == id })
            else { return nil }
            let state: String
            switch availability.state(of: id) {
            case .ready?: state = "ready"
            case .needsSignIn?: state = "needs_sign_in"
            case .notInstalled?: state = "not_installed"
            case nil: state = "unknown"
            }
            return Runtime(
                id: id.uuidString,
                name: column.title,
                kind: runtime.kind == .claudeCode ? "claude_code" : "pi",
                state: state,
                choices: column.harnessOptions.map { Choice(id: $0.claudeModel, label: $0.title) }
            )
        }
    }

    // MARK: - The chat

    /// The chat a pick names, when it is this agent's and answered here: not
    /// a teammate's, one of another Mac, or one talking to a remote agent.
    @MainActor
    private static func chat(_ id: UUID?, of agentId: UUID) async -> ChatSessionData? {
        guard let id, let chat = await ChatMessagesAPI.chat(id),
            (chat.agentId ?? Agent.defaultId) == agentId,
            DispatchSessionContinuation.hostDeviceElsewhere(chat.hostDevice) == nil,
            !liveCopies(of: id).contains(where: \.isRemoteAgentTarget)
        else { return nil }
        return chat
    }

    /// Every copy in memory: windows, tabs, and a background task's own.
    @MainActor
    private static func liveCopies(of id: UUID) -> [ChatSession] {
        let tasks = BackgroundTaskManager.sharedIfInitialized?.backgroundTasks.values.compactMap(\.chatSession) ?? []
        var seen = Set<ObjectIdentifier>()
        return (ChatsAPI.liveSessions(id) + tasks.filter { $0.sessionId == id })
            .filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// In a window, as a background task, or in a run of the phone's.
    @MainActor
    private static func isReplying(_ id: UUID) -> Bool {
        BackgroundTaskManager.sharedIfInitialized?.liveTask(forSessionId: id) != nil
            || RemoteSessionContinuation.isPhoneReplying(id)
            || liveCopies(of: id).contains(where: \.isSendActiveForComposer)
    }

    // MARK: - Picking

    /// Checks `pick` and saves it, without suspending: nothing can change
    /// between a check and the save. What the agent had before, or nil when
    /// that is the pick already. `chat` is the one `pick.chatId` names, nil
    /// when it isn't this agent's to change.
    @MainActor
    static func apply(
        _ pick: Pick,
        to agentId: UUID,
        chat: ChatSessionData?,
        items: [ModelPickerItem],
        availability: HarnessRuntimeAvailability
    ) -> Result<Selection?, ModelsAPIReply> {
        if let refusal = agentRefusal(agentId) { return .failure(refusal) }
        if pick.chatId != nil, chat == nil {
            return refuse(.notFound, "chat_not_found", "This agent has no chat with that id on this Mac.")
        }
        let manager = AgentManager.shared
        let agentBefore = manager.agent(for: agentId)
        let before = selection(of: agentId, items: items)

        // Is it something the picker offers?
        var option: ChatHarnessPickerOption?
        var target: HarnessRuntime?
        if let id = pick.runtimeId {
            guard let runtime = HarnessRuntimeStore.shared.runtime(id: id) else {
                return refuse(.notFound, "runtime_not_found", "No runtime on this Mac has that id.")
            }
            target = runtime
            option = options(for: runtime, agentId: agentId).first { $0.claudeModel == pick.model }
            guard option != nil else {
                return refuse(.badRequest, "invalid_model", "That model is not one of this runtime's choices.")
            }
        } else if !items.contains(where: { $0.id == pick.model && isPickableChatModel($0) }) {
            return refuse(.badRequest, "invalid_model", "No available chat model in the picker has that id.")
        }

        let changesRuntime = before.runtimeId != pick.runtimeId
        let locked = manager.lockedModel(for: agentId) != nil
        let ownModel = builtInModel(of: agentId, items: items)
        let copies = chat.map { liveCopies(of: $0.id) } ?? []
        // A locked agent's chats all run its model, whatever they store.
        let chatFollows =
            pick.runtimeId == nil && !locked
            && (copies.contains { $0.selectedModel != pick.model }
                || chat?.selectedModel.map { $0 != pick.model } ?? false)
        if !changesRuntime, before.model == pick.model, !chatFollows { return .success(nil) }

        // Back on its own loop the agent's lock holds again, as on the Mac.
        if locked || (pick.runtimeId == nil && locksOnOwnLoop(agentId) && ownModel != pick.model) {
            return refuse(.conflict, "model_locked", "This agent is locked to its model. Change that on the Mac.")
        }
        if let target, target.kind == .claudeCode {
            switch availability.state(of: target.id) {
            case .needsSignIn?:
                return refuse(.conflict, "runtime_needs_sign_in", "Sign in to this runtime on the Mac first.")
            case .notInstalled?:
                return refuse(.conflict, "runtime_not_installed", "This runtime's command isn't installed on the Mac.")
            case .ready?, nil:
                break
            }
        }
        // The Mac's picker disables these rows during a reply.
        if let chat, changesRuntime || pick.runtimeId != nil, isReplying(chat.id) {
            return refuse(.conflict, "chat_busy", "That chat is replying. Try again when it finishes.")
        }

        let after: Selection
        if let target, let option {
            after = selection(option, of: target)
        } else {
            after = selection(ofModel: pick.model, items: items)
        }
        // On record first: a change nobody could be told of isn't made.
        let recorded = AgentModelChangeLog.record(
            agentId: agentId,
            named: agentBefore?.name,
            from: before,
            to: after,
            source: .http(.model)
        )
        guard recorded else { return .failure(AgentModelChangeLog.notRecorded) }
        AgentModelChanges.from(nil) {
            if changesRuntime || option != nil { manager.applyHarnessPick(option, for: agentId) }
            if option == nil, let model = pick.model, ownModel != model {
                // As in the Mac's picker, a pick never locks the agent.
                manager.updateLastUsedModel(for: agentId, model: model)
            }
        }
        // Not on disk, it would be gone after a restart: undone, on record too.
        if let agentBefore, before != after, !AgentStore.isSaved(agentId) {
            AgentModelChanges.from(nil) { manager.update(agentBefore) }
            _ = AgentModelChangeLog.record(
                agentId: agentId,
                named: agentBefore.name,
                from: after,
                to: before,
                source: .http(.model)
            )
            return refuse(.internalServerError, "save_failed", "The agent could not be saved, so it was not changed.")
        }
        if option == nil, let model = pick.model, let chat {
            for copy in copies { copy.followModelPick(model) }
            ChatSessionsManager.shared.setSelectedModel(id: chat.id, model: model)
        }
        return .success(before)
    }

    private static func refuse(
        _ status: HTTPResponseStatus,
        _ code: String,
        _ message: String
    ) -> Result<Selection?, ModelsAPIReply> {
        .failure(ModelsAPI.error(status, code, message))
    }

    /// A chat row of the Mac's picker that can be picked.
    private static func isPickableChatModel(_ item: ModelPickerItem) -> Bool {
        item.isLikelyChatCapable && item.isMLXFormat && !item.isRetiredBundle
    }

    /// Whether the model set in its settings would hold the agent if it ran on
    /// its own loop.
    @MainActor
    private static func locksOnOwnLoop(_ agentId: UUID) -> Bool {
        guard var agent = AgentManager.shared.agent(for: agentId) else { return false }
        agent.runtime = nil
        return AgentManager.lockedModel(of: agent) != nil
    }
}
