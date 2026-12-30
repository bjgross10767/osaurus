//
//  ModelsAPI.swift
//  osaurus
//
//  The owner's model, coder, agent and artifact routes for HTTP clients
//  (the owner's phone, scripts): the Mac's model picker rows, a model's
//  options, favourites, a Claude Code agent's model and skills, an agent's
//  tool catalog and avatar, and the files agents shared. Each answer is
//  built from the same source the Mac's own control reads, so the two never
//  drift: `HTTPHandler.pickerModels` and `HTTPHandler.agentToolDTO` (also
//  the iPhone's Sync detail), `ModelOptionsSnapshot`, `FavoriteModelsStore`,
//  the agent's `ClaudeCodeAgentConfig` and `customAvatarURL`, and
//  `SessionTurnImages.artifactFile`.
//
//  `HTTPHandler` matches the route (`ModelsAPIRoute`), applies the caller
//  rule each route names (`ModelsAPIRoute.access`), and sends the reply;
//  everything else is here. Routes and JSON shapes: guide-server-api.md.
//

import Foundation
import NIOHTTP1

/// One of the routes `ModelsAPI` answers. Paths are normalized (no `/v1`
/// or `/api` prefix, no query).
enum ModelsAPIRoute: Equatable, Sendable {
    /// `GET /models/picker`
    case picker
    /// `POST /models/options` (read), `PUT /models/options` (store one).
    case options(write: Bool)
    /// `PUT /models/favorites`
    case favorites
    /// `GET` / `PUT /agents/{id}/coder-model`
    case coderModel(agent: String, write: Bool)
    /// `GET` / `PUT /agents/{id}/model` (`AgentModelAPI`)
    case agentModel(agent: String, write: Bool)
    /// `GET /agents/{id}/coder-skills`
    case coderSkills(agent: String)
    /// `GET /agents/{id}/tools`
    case agentTools(agent: String)
    /// `GET /agents/{id}/avatar`
    case agentAvatar(agent: String)
    /// `GET /artifacts/{context id}/{filename}`
    case artifact(contextId: String, filename: String)

    /// Who may call a route, beyond the gate every locked route has.
    enum Access: Equatable, Sendable {
        /// This Mac's owner: loopback with the app or CLI token, or an
        /// all-agents key.
        case owner
        /// The owner, or an agent-scoped key for the agent in the path.
        case ownerOrPathAgent
    }

    init?(method: HTTPMethod, path: String) {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        switch (method, parts.count, parts.first) {
        case (.GET, 2, "models") where parts[1] == "picker":
            self = .picker
        case (.POST, 2, "models") where parts[1] == "options":
            self = .options(write: false)
        case (.PUT, 2, "models") where parts[1] == "options":
            self = .options(write: true)
        case (.PUT, 2, "models") where parts[1] == "favorites":
            self = .favorites
        case (.GET, 3, "agents") where parts[2] == "coder-model":
            self = .coderModel(agent: parts[1], write: false)
        case (.PUT, 3, "agents") where parts[2] == "coder-model":
            self = .coderModel(agent: parts[1], write: true)
        case (.GET, 3, "agents") where parts[2] == "model":
            self = .agentModel(agent: parts[1], write: false)
        case (.PUT, 3, "agents") where parts[2] == "model":
            self = .agentModel(agent: parts[1], write: true)
        case (.GET, 3, "agents") where parts[2] == "coder-skills":
            self = .coderSkills(agent: parts[1])
        case (.GET, 3, "agents") where parts[2] == "tools":
            self = .agentTools(agent: parts[1])
        case (.GET, 3, "agents") where parts[2] == "avatar":
            self = .agentAvatar(agent: parts[1])
        case (.GET, 3, "artifacts"):
            self = .artifact(
                contextId: parts[1].removingPercentEncoding ?? parts[1],
                filename: parts[2].removingPercentEncoding ?? parts[2]
            )
        default:
            return nil
        }
    }

    var access: Access {
        switch self {
        case .picker, .options, .favorites: return .owner
        case .coderModel(_, let write): return write ? .owner : .ownerOrPathAgent
        case .agentModel, .coderSkills, .agentTools, .agentAvatar, .artifact: return .owner
        }
    }

    /// Reads this Mac's agent or chat data, so a remote caller needs the
    /// Secure Channel (the `ownerChannelRoutes` rule for reads).
    var readsOwnerData: Bool {
        switch self {
        case .coderModel, .agentModel, .coderSkills, .agentTools, .agentAvatar, .artifact: return true
        case .picker, .options, .favorites: return false
        }
    }

    /// The `{id}` of an `/agents/{id}/…` route.
    var agentPathId: String? {
        switch self {
        case .coderModel(let agent, _), .agentModel(let agent, _), .coderSkills(let agent), .agentTools(let agent),
            .agentAvatar(let agent):
            return agent
        default: return nil
        }
    }

    /// Changes something on this Mac (the owner-channel rule for writes).
    var isWrite: Bool {
        switch self {
        case .options(let write), .coderModel(_, let write), .agentModel(_, let write): return write
        case .favorites: return true
        default: return false
        }
    }
}

/// What a `ModelsAPI` route answers. An `Error` so a check can return it
/// as the failure of a `Result`.
enum ModelsAPIReply: Error, Sendable, Equatable {
    case json(HTTPResponseStatus, String)
    /// A shared file, sent whole with its type.
    case file(URL, contentType: String)

    var status: HTTPResponseStatus {
        switch self {
        case .json(let status, _): return status
        case .file: return .ok
        }
    }
}

enum ModelsAPI {

    // MARK: - Errors

    static func error(_ status: HTTPResponseStatus, _ code: String, _ message: String) -> ModelsAPIReply {
        let body = ["error": code, "message": message]
        let json =
            (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) } ?? #"{"error":"\#(code)"}"#
        return .json(status, json)
    }

    static func encoded(_ value: some Encodable) -> ModelsAPIReply {
        guard let data = try? JSONEncoder.osaurusCanonical().encode(value) else {
            return error(.internalServerError, "encoding_failed", "The answer could not be encoded.")
        }
        return .json(.ok, String(decoding: data, as: UTF8.self))
    }

    // MARK: - GET /models/picker

    /// The rows the Mac's composer picker lists (chat models, ready
    /// on-device image models, available cloud image models), in its tab
    /// order, and the favourites. A row that can't be encoded (a NaN in its
    /// numbers) is left out rather than the whole list.
    static func picker(
        items allItems: [ModelPickerItem],
        favorites: [String]
    ) -> ModelsAPIReply {
        let items = allItems.filter {
            $0.isLikelyChatCapable || $0.isPhoneImageModel || HTTPHandler.PickerCloudImageDTO($0) != nil
        }
        let models = HTTPHandler.pickerModels(items, allItems: allItems)
        let encoder = JSONEncoder.osaurusCanonical()
        let rows = models.compactMap { model in
            (try? encoder.encode(model)).map { String(decoding: $0, as: UTF8.self) }
        }
        let favoritesJSON = (try? encoder.encode(favorites)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        return .json(.ok, #"{"favorites":"# + favoritesJSON + #","models":["# + rows.joined(separator: ",") + "]}")
    }

    static func picker() async -> ModelsAPIReply {
        let items = await ModelPickerItemCache.shared.currentItems()
        let favorites = await MainActor.run { FavoriteModelsStore.shared.favoriteKeys }
        return picker(items: items, favorites: favorites)
    }

    // MARK: - POST / PUT /models/options

    struct OptionsRequest: Decodable, Equatable {
        let model: String
        /// PUT only: an option id from the answer, or `thinking`.
        let option: String?
        /// PUT only: a segment id or a bool; null or absent resets it to
        /// the model's default.
        let value: ModelOptionValue?

        private enum CodingKeys: String, CodingKey { case model, option, value }

        init(model: String, option: String? = nil, value: ModelOptionValue? = nil) {
            self.model = model
            self.option = option
            self.value = value
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            model = try container.decode(String.self, forKey: .model).trimmingCharacters(in: .whitespacesAndNewlines)
            option = try container.decodeIfPresent(String.self, forKey: .option)
            if let flag = try? container.decodeIfPresent(Bool.self, forKey: .value) {
                value = .bool(flag)
            } else if let text = try? container.decodeIfPresent(String.self, forKey: .value) {
                value = .string(text)
            } else if container.contains(.value), try container.decodeNil(forKey: .value) {
                value = nil
            } else if container.contains(.value) {
                throw DecodingError.dataCorruptedError(
                    forKey: .value,
                    in: container,
                    debugDescription: "value must be a segment id, a bool or null"
                )
            } else {
                value = nil
            }
        }
    }

    /// The parsed body, or the 400 it earns. A write must name an option.
    static func optionsRequest(from body: Data, write: Bool) -> Result<OptionsRequest, ModelsAPIReply> {
        guard let request = try? JSONDecoder().decode(OptionsRequest.self, from: body), !request.model.isEmpty
        else {
            return .failure(error(.badRequest, "invalid_request", #"Expected {"model": "<id>"}."#))
        }
        if write, (request.option ?? "").isEmpty {
            return .failure(
                error(.badRequest, "invalid_request", #"Expected {"model": "<id>", "option": "<id>", "value": ...}."#)
            )
        }
        return .success(request)
    }

    static func options(body: Data, write: Bool) async -> ModelsAPIReply {
        let request: OptionsRequest
        switch optionsRequest(from: body, write: write) {
        case .success(let parsed): request = parsed
        case .failure(let reply): return reply
        }
        let items = await ModelPickerItemCache.shared.currentItems()
        guard items.contains(where: { $0.id == request.model }) else {
            return error(.notFound, "model_not_found", "No model in the picker has that id.")
        }
        let change = write ? request.option.map { (option: $0, value: request.value) } : nil
        do {
            return encoded(try await ModelOptionsSnapshot.answer(model: request.model, write: change))
        } catch ModelOptionsSnapshot.ApplyError.unknownOption {
            return error(.notFound, "unknown_option", "This model has no such option.")
        } catch {
            return Self.error(.badRequest, "invalid_value", "That value isn't one this option takes.")
        }
    }

    // MARK: - PUT /models/favorites

    struct FavoriteRequest: Decodable, Equatable {
        /// `favorite_key` of a `/models/picker` row.
        let key: String
        let favorite: Bool
    }

    /// Longest `key` accepted.
    static let maxFavoriteKeyLength = 512

    /// Marks or clears a favorite. `known` is every `favorite_key` the
    /// picker shows now; a key outside it may only be removed, and only
    /// when it is already stored.
    @MainActor
    static func favorites(
        body: Data,
        known: Set<String>,
        store: FavoriteModelsStore = .shared
    ) -> ModelsAPIReply {
        guard let request = try? JSONDecoder().decode(FavoriteRequest.self, from: body),
            !request.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            request.key.count <= maxFavoriteKeyLength
        else {
            return error(.badRequest, "invalid_request", #"Expected {"key": "<favorite_key>", "favorite": true}."#)
        }
        let removable = !request.favorite && store.favoriteKeys.contains(request.key)
        guard known.contains(request.key) || removable else {
            return error(.badRequest, "unknown_favorite_key", "No picker row has that favorite_key.")
        }
        if request.favorite { store.add(request.key) } else { store.remove(request.key) }
        return encoded(["favorites": store.favoriteKeys])
    }

    // MARK: - /agents/{id}/coder-model, /agents/{id}/coder-skills

    struct RuntimeDTO: Encodable, Equatable {
        let id: String
        let name: String
    }

    struct CoderChoiceDTO: Encodable, Equatable {
        let id: String
        let label: String
    }

    struct CoderModelDTO: Encodable, Equatable {
        let agentId: String
        let runtime: RuntimeDTO
        let model: String
        let label: String
        let effort: String?
        let choices: [CoderChoiceDTO]

        enum CodingKeys: String, CodingKey {
            case runtime, model, label, effort, choices
            case agentId = "agent_id"
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(agentId, forKey: .agentId)
            try container.encode(runtime, forKey: .runtime)
            try container.encode(model, forKey: .model)
            try container.encode(label, forKey: .label)
            try container.encode(effort, forKey: .effort)
            try container.encode(choices, forKey: .choices)
        }
    }

    struct CoderSkillDTO: Encodable, Equatable {
        let name: String
        let description: String
    }

    struct CoderSkillsDTO: Encodable, Equatable {
        let agentId: String
        let runtime: RuntimeDTO
        let skills: [CoderSkillDTO]

        enum CodingKeys: String, CodingKey {
            case runtime, skills
            case agentId = "agent_id"
        }
    }

    /// The "Claude model" choices the agent editor offers for `config`:
    /// Claude Code's aliases, then the stored value when it is a full model
    /// id (`ClaudeCodeOptionsSection`).
    static func coderChoices(for config: ClaudeCodeAgentConfig) -> [CoderChoiceDTO] {
        let current = config.resolvedModel
        let aliases = ClaudeCodeModel.allCases.map { CoderChoiceDTO(id: $0.rawValue, label: $0.rawValue.capitalized) }
        return ClaudeCodeModel(rawValue: current) == nil
            ? aliases + [CoderChoiceDTO(id: current, label: current)] : aliases
    }

    static func coderModelDTO(agentId: UUID, runtime: HarnessRuntime, config: ClaudeCodeAgentConfig) -> CoderModelDTO {
        let choices = coderChoices(for: config)
        let model = config.resolvedModel
        return CoderModelDTO(
            agentId: agentId.uuidString,
            runtime: RuntimeDTO(id: runtime.id.uuidString, name: runtime.displayName),
            model: model,
            label: choices.first(where: { $0.id == model })?.label ?? model,
            effort: config.resolvedEffort?.rawValue,
            choices: choices
        )
    }

    /// The Claude Code runtime `agentId` runs on, or the 404 that says why
    /// not: `agent_not_found`, or `not_claude_code_agent` for an agent on
    /// the built-in loop or another harness.
    @MainActor
    static func claudeCodeRuntime(for agentId: UUID) -> Result<HarnessRuntime, ModelsAPIReply> {
        let manager = AgentManager.shared
        guard agentId == Agent.defaultId || agentId == Agent.architectId || manager.agent(for: agentId) != nil else {
            return .failure(error(.notFound, "agent_not_found", "No agent on this Mac has that id."))
        }
        guard case .resolved(let runtime)? = manager.effectiveHarness(for: agentId), runtime.kind == .claudeCode
        else {
            return .failure(
                error(.notFound, "not_claude_code_agent", "This agent does not run on a Claude Code runtime.")
            )
        }
        return .success(runtime)
    }

    struct CoderModelRequest: Decodable, Equatable {
        let model: String
    }

    /// `GET` (no body) reads the agent's Claude model; `PUT` with
    /// `{"model": "<choice id>"}` stores it as the agent editor does.
    @MainActor
    static func coderModel(agentId: UUID, body: Data?) -> ModelsAPIReply {
        let runtime: HarnessRuntime
        switch claudeCodeRuntime(for: agentId) {
        case .success(let found): runtime = found
        case .failure(let reply): return reply
        }
        let manager = AgentManager.shared
        var config = manager.effectiveClaudeCodeConfig(for: agentId)
        if let body {
            guard let request = try? JSONDecoder().decode(CoderModelRequest.self, from: body) else {
                return error(.badRequest, "invalid_request", #"Expected {"model": "<choice id>"}."#)
            }
            let model = request.model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard coderChoices(for: config).contains(where: { $0.id == model }) else {
                return error(.badRequest, "invalid_model", "That model is not one of this agent's choices.")
            }
            if config.model != model {
                let option = ChatHarnessPickerOption.options(for: runtime, currentClaudeModel: config.resolvedModel)
                    .first { $0.claudeModel == model }
                let recorded = AgentModelChangeLog.record(
                    agentId: agentId,
                    named: manager.agent(for: agentId)?.name,
                    from: AgentModelAPI.selection(of: agentId, items: []),
                    to: AgentModelAPI.selection(option, of: runtime),
                    source: .http(.coderModel)
                )
                guard recorded else { return AgentModelChangeLog.notRecorded }
                config.model = model
                AgentModelChanges.$source.withValue(nil) {
                    manager.updateClaudeCodeConfig(config, for: agentId)
                }
                config = manager.effectiveClaudeCodeConfig(for: agentId)
            }
        }
        return encoded(coderModelDTO(agentId: agentId, runtime: runtime, config: config))
    }

    /// The user-level skills the agent's Claude Code runtime loads, sorted
    /// by name: each `<config dir>/skills/<name>/SKILL.md`, where the
    /// config dir is the runtime's `CLAUDE_CONFIG_DIR` (else `~/.claude`),
    /// as `ClaudeCodeSessionLocator` resolves it. Names and one-line
    /// descriptions only; a missing folder is an empty list.
    static func coderSkills(agentId: UUID) async -> ModelsAPIReply {
        let runtime: HarnessRuntime
        switch await MainActor.run(body: { claudeCodeRuntime(for: agentId) }) {
        case .success(let found): runtime = found
        case .failure(let reply): return reply
        }
        let folder = ClaudeCodeSessionLocator.configDirectory(environment: runtime.environment)
            .appendingPathComponent("skills", isDirectory: true)
        return encoded(
            CoderSkillsDTO(
                agentId: agentId.uuidString,
                runtime: RuntimeDTO(id: runtime.id.uuidString, name: runtime.displayName),
                skills: skills(in: folder)
            )
        )
    }

    /// Longest description sent, and the most of a `SKILL.md` read for its
    /// frontmatter.
    static let skillDescriptionLimit = 200
    static let skillHeaderLimit = 16 * 1024

    static func skills(in folder: URL) -> [CoderSkillDTO] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            return []
        }
        let skills = entries.compactMap { entry -> CoderSkillDTO? in
            let name = entry.lastPathComponent
            guard !name.hasPrefix(".") else { return nil }
            let file = entry.resolvingSymlinksInPath().appendingPathComponent("SKILL.md")
            // Only a regular file: a FIFO or device named SKILL.md would block the read.
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                let handle = try? FileHandle(forReadingFrom: file)
            else { return nil }
            defer { try? handle.close() }
            let head = (try? handle.read(upToCount: skillHeaderLimit)) ?? Data()
            let text = String(decoding: head, as: UTF8.self)
            let fields = Skill.splitFrontmatter(text).map { Skill.parseYamlBlock($0.frontmatterLines) } ?? [:]
            let declared = (fields["name"] as? String).map(oneLine) ?? ""
            let description = (fields["description"] as? String).map(oneLine) ?? ""
            return CoderSkillDTO(
                name: declared.isEmpty ? name : declared,
                description: String(description.prefix(skillDescriptionLimit))
            )
        }
        return skills.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: - GET /agents/{id}/tools, GET /agents/{id}/avatar

    static func agentNotFound() -> ModelsAPIReply {
        error(.notFound, "agent_not_found", "No agent on this Mac has that id.")
    }

    /// The tool catalog with this agent's switches, the rows Sync sends the
    /// iPhone in the agent's detail (`SyncManageDetail.agentPayload`).
    @MainActor
    static func agentTools(agentId: UUID) -> ModelsAPIReply {
        guard let agent = AgentManager.shared.agent(for: agentId) else { return agentNotFound() }
        let tools = ToolRegistry.shared.listTools().map { HTTPHandler.agentToolDTO(for: $0, agent: agent) }
        return encoded(["tools": tools])
    }

    /// The agent's own avatar image, the bytes Sync attaches as
    /// `avatarImage` (`Agent.servableCustomAvatar`: an image inside the
    /// avatars folder, 5 MB at most). 404 `no_custom_avatar` for an agent on
    /// a mascot or whose file fails those checks.
    @MainActor
    static func agentAvatar(agentId: UUID) -> ModelsAPIReply {
        guard let agent = AgentManager.shared.agent(for: agentId) else { return agentNotFound() }
        guard let avatar = agent.servableCustomAvatar() else { return noCustomAvatar }
        return .file(avatar.url, contentType: avatar.contentType)
    }

    static let noCustomAvatar = error(.notFound, "no_custom_avatar", "This agent has no avatar image.")

    /// The 404 for a `.file` answer whose file is gone by the time it is read.
    static func missingFile(_ route: ModelsAPIRoute) -> ModelsAPIReply {
        if case .agentAvatar = route { return noCustomAvatar }
        return error(.notFound, "artifact_not_found", "No shared file has that name.")
    }

    // MARK: - GET /artifacts/{context id}/{filename}

    /// The largest file `GET /artifacts/…` sends: the body goes out whole.
    static let maxArtifactFileBytes = 100 * 1024 * 1024

    /// A file an agent shared (`share_artifact`, the `image` tool), as its
    /// tool result names it. Only files under that chat's own folder in
    /// `~/.osaurus/artifacts/` are served.
    static func artifact(contextId: String, filename: String) -> ModelsAPIReply {
        let notFound = error(.notFound, "artifact_not_found", "No shared file has that name.")
        guard let file = SessionTurnImages.artifactFile(contextId: contextId, filename: filename) else {
            return notFound
        }
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= maxArtifactFileBytes else {
            return error(.payloadTooLarge, "artifact_too_large", "The file is larger than this route sends.")
        }
        return .file(file, contentType: SharedArtifact.mimeType(from: file.lastPathComponent))
    }

    /// `Content-Disposition` for a shared file: always a download, never
    /// rendered inline. The plain `filename` keeps ASCII only; the UTF-8
    /// name goes in `filename*`.
    static func contentDisposition(filename: String) -> String {
        let ascii = String(
            filename.unicodeScalars.map { scalar -> Character in
                (0x20 ..< 0x7f).contains(scalar.value) && scalar != "\"" && scalar != "\\" ? Character(scalar) : "_"
            }
        )
        // Unreserved characters only (RFC 5987 allows these unescaped).
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let encoded = filename.addingPercentEncoding(withAllowedCharacters: safe) ?? ascii
        return "attachment; filename=\"\(ascii)\"; filename*=UTF-8''\(encoded)"
    }

    // MARK: - Dispatch

    /// The answer for `route` once the caller passed its rule. `agentId` is
    /// the resolved `{id}` of an `/agents/{id}/…` route.
    static func respond(_ route: ModelsAPIRoute, agentId: UUID?, body: Data) async -> ModelsAPIReply {
        switch route {
        case .picker:
            return await picker()
        case .options(let write):
            return await options(body: body, write: write)
        case .favorites:
            let known = Set(await ModelPickerItemCache.shared.currentItems().map(\.favoriteKey))
            return await MainActor.run { favorites(body: body, known: known) }
        case .coderModel(_, let write):
            guard let agentId else { return error(.badRequest, "invalid_agent_id", "Invalid agent id in path.") }
            return await MainActor.run { coderModel(agentId: agentId, body: write ? body : nil) }
        case .agentModel(_, let write):
            guard let agentId else { return error(.badRequest, "invalid_agent_id", "Invalid agent id in path.") }
            return await AgentModelAPI.respond(agentId: agentId, body: write ? body : nil)
        case .coderSkills:
            guard let agentId else { return error(.badRequest, "invalid_agent_id", "Invalid agent id in path.") }
            return await coderSkills(agentId: agentId)
        case .agentTools, .agentAvatar:
            guard let agentId else { return error(.badRequest, "invalid_agent_id", "Invalid agent id in path.") }
            if case .agentTools = route { return await MainActor.run { agentTools(agentId: agentId) } }
            return await MainActor.run { agentAvatar(agentId: agentId) }
        case .artifact(let contextId, let filename):
            return artifact(contextId: contextId, filename: filename)
        }
    }
}
