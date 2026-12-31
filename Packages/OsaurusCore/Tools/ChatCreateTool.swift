//
//  ChatCreateTool.swift
//  osaurus
//
//  `chat_create`: start a new chat with an agent, from a chat. The new chat
//  joins the sidebar like any other (in the background unless `open`), and
//  an optional first message goes through the chat relay exactly as
//  `chat_send` would, so its reply comes back to the calling chat. The
//  creating chat is always the calling chat as bound in the execution
//  context; no argument can set it.
//

import Foundation

public final class ChatCreateTool: OsaurusTool, PermissionedTool, @unchecked Sendable {
    public static let toolName = ChatRelayPolicy.createToolName
    static let maxTitleLength = 200

    public let name = ChatCreateTool.toolName
    public let description =
        "Start a new chat with an agent (by name or id; default: this chat's own agent). It appears in "
        + "the sidebar like any chat; it opens in a window only with `open: true`. Give `title` to name "
        + "it (kept; otherwise it is titled automatically after its first turn). Give `message` to start "
        + "it working: the message is delivered as with `chat_send`, and the reply comes back to this "
        + "chat as a new turn, so end your turn instead of waiting. Without `message` the chat is "
        + "created empty and idle. Give `project` (a project name or id) to put the chat in that project "
        + "before its first turn; an unknown name is refused unless `create_project: true`, which makes "
        + "the project. At most 10 chats per hour from one chat."

    public let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "agent": .object([
                "type": .string("string"),
                "description": .string("Optional. Agent name or id. Default: this chat's own agent."),
            ]),
            "title": .object([
                "type": .string("string"),
                "description": .string("Optional. Title for the new chat (up to 200 characters)."),
            ]),
            "message": .object([
                "type": .string("string"),
                "description": .string(
                    "Optional. First message, delivered as with `chat_send` (up to 8000 characters)."
                ),
            ]),
            "open": .object([
                "type": .string("boolean"),
                "description": .string("Optional. Open the new chat in a window. Default false (background)."),
            ]),
            "project": .object([
                "type": .string("string"),
                "description": .string(
                    "Optional. Project name (exact, ignoring case) or id to put the new chat in."
                ),
            ]),
            "create_project": .object([
                "type": .string("boolean"),
                "description": .string(
                    "Optional. With `project`: create the project when no project has that name. Default false."
                ),
            ]),
        ]),
    ])

    var requirements: [String] { [] }
    var defaultPermissionPolicy: ToolPermissionPolicy {
        ChatRelayPolicy.allAgentsEnabled ? .auto : .ask
    }

    private let backendOverride: (any ChatRelayToolBackend)?

    public init() { self.backendOverride = nil }

    init(backend: any ChatRelayToolBackend) { self.backendOverride = backend }

    public func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let agentReq = optionalString(args, "agent", expected: "an agent name or id", tool: name)
        guard case .value(let agentRaw) = agentReq else { return agentReq.failureEnvelope ?? "" }
        let agentAddress = agentRaw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let titleReq = optionalString(args, "title", expected: "a chat title", tool: name)
        guard case .value(let titleRaw) = titleReq else { return titleReq.failureEnvelope ?? "" }
        let title = titleRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let title, title.count > Self.maxTitleLength {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Argument `title` is \(title.count) characters; the limit is \(Self.maxTitleLength).",
                field: "title",
                expected: "at most \(Self.maxTitleLength) characters",
                tool: name
            )
        }
        let customTitle = (title?.isEmpty ?? true) ? nil : title

        let messageReq = optionalString(args, "message", expected: "the first message", tool: name)
        guard case .value(let messageRaw) = messageReq else { return messageReq.failureEnvelope ?? "" }
        if let messageRaw {
            do {
                _ = try ChatRelayFormatter.validatedBody(messageRaw)
            } catch {
                let text = ChatRelaySendError.invalidBody(error as? ChatRelayError ?? .emptyBody).localizedDescription
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "Argument `message`: \(text) No chat was created.",
                    field: "message",
                    expected: "1 to \(ChatRelayFormatter.maxBodyLength) characters",
                    tool: name
                )
            }
        }

        var open = false
        if let raw = args["open"], !(raw is NSNull) {
            guard let value = raw as? Bool else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "Argument `open` must be true or false.",
                    field: "open",
                    expected: "a boolean",
                    tool: name
                )
            }
            open = value
        }

        let projectReq = optionalString(args, "project", expected: "a project name or id", tool: name)
        guard case .value(let projectRaw) = projectReq else { return projectReq.failureEnvelope ?? "" }
        let projectAddress = projectRaw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if projectRaw != nil, projectAddress.isEmpty {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Argument `project` must not be empty; leave it out for no project. No chat was created.",
                field: "project",
                expected: "a project name or id",
                tool: name
            )
        }
        let createFlag = ChatRelayProjectResolver.createFlag(args, tool: name)
        guard case .success(let createProject) = createFlag else {
            if case .failure(let failure) = createFlag { return failure.envelope }
            return ""
        }

        // The creating chat comes from the execution context and nowhere else.
        guard let callerId = ChatRelayCaller.chatId() else {
            return ToolEnvelope.failure(
                kind: .rejected,
                message: ChatRelayCaller.noChatContextMessage,
                tool: name,
                retryable: false
            )
        }

        let override = backendOverride
        let tool = name
        return await MainActor.run {
            let backend: any ChatRelayToolBackend = override ?? LiveChatRelayToolBackend()
            let agents = backend.agents()
            let agent: ChatRelayAgentInfo
            let callerAgent = backend.agentId(ofChat: callerId)
            switch Self.resolveAgent(agentAddress, among: agents, callerAgent: callerAgent, tool: tool) {
            case .found(let found):
                agent = found
            case .refused(let envelope):
                return envelope
            }
            // With a message, the chat is made and the message held for the
            // owner. An empty one would only leave a trusted chat lying open.
            if messageRaw == nil, !backend.mayStart(agentId: agent.id, by: callerId) {
                return ToolEnvelope.failure(
                    kind: .rejected,
                    message: "\(agent.name) has a higher trust level than this chat's agent, so it can only be "
                        + "started with a `message`, which the owner of this Mac is asked to allow. "
                        + "No chat was created.",
                    field: "message",
                    tool: tool,
                    retryable: false
                )
            }
            // Every refusal comes before anything exists: the hourly limit
            // here, an unknown or ambiguous project below.
            do {
                try backend.checkCanCreateChat(createdBy: callerId)
            } catch let error as ChatRelayCreateError {
                return ToolEnvelope.failure(
                    kind: .rejected,
                    message: error.localizedDescription,
                    tool: tool,
                    retryable: false
                )
            } catch {
                return ToolEnvelope.failure(kind: .executionError, message: error.localizedDescription, tool: tool)
            }
            var project: ChatRelayProjectInfo?
            var madeProject = false
            if !projectAddress.isEmpty {
                switch ChatRelayProjectResolver.outcome(
                    for: projectAddress,
                    among: backend.projects(),
                    createMissing: createProject,
                    nothingDone: "No chat was created.",
                    tool: tool
                ) {
                case .existing(let found):
                    project = found
                case .create(let name):
                    project = backend.createProject(name: name)
                    madeProject = true
                case .refused(let envelope):
                    return envelope
                }
            }
            let chatId: UUID
            do {
                chatId = try backend.createChat(
                    createdBy: callerId,
                    agentId: agent.id,
                    title: customTitle,
                    projectId: project?.id,
                    open: open
                )
            } catch {
                // A project made for this chat must not outlive the refusal.
                if madeProject, let project { backend.discardNewProject(id: project.id) }
                if let error = error as? ChatRelayCreateError {
                    return ToolEnvelope.failure(
                        kind: .rejected,
                        message: error.localizedDescription,
                        tool: tool,
                        retryable: false
                    )
                }
                return ToolEnvelope.failure(kind: .executionError, message: error.localizedDescription, tool: tool)
            }

            var result: [String: Any] = [
                "ok": true,
                "chat_id": chatId.uuidString.lowercased(),
                "title": customTitle ?? "New Chat",
                "agent_id": agent.id.uuidString.lowercased(),
                "agent_name": agent.name,
                "opened": open,
            ]
            if let project {
                result["project_id"] = project.id.uuidString.lowercased()
                result["project_name"] = project.name
            }
            if let messageRaw {
                do {
                    let receipt = try backend.send(
                        fromChatId: callerId,
                        fromTitle: backend.title(of: callerId) ?? "Untitled chat",
                        toChatId: chatId,
                        body: messageRaw,
                        inReplyTo: nil,
                        replyNeeded: true
                    )
                    result["message_id"] = receipt.message.id.uuidString.lowercased()
                    let next = "A reply will arrive in this chat as a new turn; end your turn instead of waiting."
                    if case .queued(let position, let reason) = receipt.delivery {
                        result["message_status"] = "queued"
                        result["note"] =
                            "Created. " + ChatRelayToolResults.queuedNote(position: position, reason: reason) + " "
                            + next
                    } else {
                        result["message_status"] = "delivered"
                        result["note"] = "Created and delivered. " + next
                    }
                } catch {
                    // The chat exists either way; say so rather than invite a
                    // retry that would start a second one.
                    result["message_error"] =
                        "The chat was created, but the message was not delivered: "
                        + "\(error.localizedDescription) Use chat_send with this chat_id to try again."
                }
            } else {
                result["note"] = "Created empty and idle."
            }
            return ToolEnvelope.success(tool: tool, result: result)
        }
    }

    /// The agent a new chat is for, or the failure envelope to return.
    enum AgentResolution {
        case found(ChatRelayAgentInfo)
        case refused(String)
    }

    /// `address` empty: the calling chat's agent (the Default agent when
    /// unknown). Otherwise an agent id, or a name matched exactly after
    /// trimming, ignoring case; a name shared by several agents is refused
    /// with the list.
    static func resolveAgent(
        _ address: String,
        among agents: [ChatRelayAgentInfo],
        callerAgent: UUID?,
        tool: String
    ) -> AgentResolution {
        func refuse(_ kind: ToolEnvelope.Kind, _ message: String, metadata: [String: Any]? = nil) -> AgentResolution {
            .refused(
                ToolEnvelope.failure(
                    kind: kind,
                    message: message,
                    field: "agent",
                    tool: tool,
                    retryable: kind == .invalidArgs,
                    metadata: metadata
                )
            )
        }
        if address.isEmpty {
            let id = callerAgent ?? Agent.defaultId
            if let own = agents.first(where: { $0.id == id }) { return .found(own) }
            return refuse(
                .invalidArgs,
                "This chat's agent can't start chats of its own. Name an agent with `agent`. No chat was created."
            )
        }
        let candidates = agents.map { ChatAddressCandidate(id: $0.id, title: $0.name, lastActive: .distantPast) }
        switch ChatAddressResolver.resolve(address, among: candidates, senderId: nil) {
        case .resolved(let match):
            if let found = agents.first(where: { $0.id == match.id }) { return .found(found) }
        case .ambiguous(let matches):
            let lines = matches.map { "- id \($0.id.uuidString.lowercased()) | \"\($0.title)\"" }
            return refuse(
                .invalidArgs,
                "\(matches.count) agents are named \"\(address)\". No chat was created. "
                    + "Retry with the id of the one you mean:\n" + lines.joined(separator: "\n"),
                metadata: ["matches": matches.map { ["id": $0.id.uuidString.lowercased(), "name": $0.title] }]
            )
        case .notFound, .isSender:
            break
        }
        return refuse(.notFound, "No agent matches `\(address)`. No chat was created.")
    }
}
