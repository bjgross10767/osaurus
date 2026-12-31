//
//  ChatSetProjectTool.swift
//  osaurus
//
//  `chat_set_project`: put a chat in a project, move it to another, or take
//  it out of its project, by title or id. The calling chat may target
//  itself. It sets only the chat's project, the same as the sidebar's Move
//  to Project; no project is ever deleted from here.
//

import Foundation

public final class ChatSetProjectTool: OsaurusTool, PermissionedTool, @unchecked Sendable {
    public static let toolName = ChatRelayPolicy.setProjectToolName

    public let name = ChatSetProjectTool.toolName
    public let description =
        "Put a chat in a project, move it to another project, or take it out of its project. `to` is the "
        + "chat's title or id (see `chat_list`; this chat may target itself). `project` is the project's "
        + "name or id; leave it out (or null) to remove the chat from its project. A project that does "
        + "not exist is refused unless `create_project` is true, which creates it. Nothing is deleted. If "
        + "a title matches more than one chat, or a name more than one project, nothing changes; retry "
        + "with the id."

    public let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "to": .object([
                "type": .string("string"),
                "description": .string(
                    "Title or id of the chat to change (an active chat; this chat's own id works too)."
                ),
            ]),
            "project": .object([
                "type": .array([.string("string"), .string("null")]),
                "description": .string(
                    "Optional. Project name (exact, ignoring case) or id to move the chat into. "
                        + "Omit or null to remove the chat from its project."
                ),
            ]),
            "create_project": .object([
                "type": .string("boolean"),
                "description": .string(
                    "Optional. Create the project when no project has that name. Default false."
                ),
            ]),
        ]),
        "required": .array([.string("to")]),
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
        let toReq = requireString(args, "to", expected: "the title or id of a chat", tool: name)
        guard case .value(let toRaw) = toReq else { return toReq.failureEnvelope ?? "" }
        if toRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Argument `to` must not be empty (the title or id of a chat).",
                field: "to",
                expected: "the title or id of a chat",
                tool: name
            )
        }
        let projectReq = optionalString(args, "project", expected: "a project name or id, or null", tool: name)
        guard case .value(let projectRaw) = projectReq else { return projectReq.failureEnvelope ?? "" }
        let projectAddress = projectRaw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if projectRaw != nil, projectAddress.isEmpty {
            // An empty string is more likely a slip than a request to remove.
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    "Argument `project` must not be empty. Leave it out (or pass null) to remove the chat "
                    + "from its project. Nothing was changed.",
                field: "project",
                expected: "a project name or id, or null",
                tool: name
            )
        }
        let createFlag = ChatRelayProjectResolver.createFlag(args, tool: name)
        guard case .success(let createProject) = createFlag else {
            if case .failure(let failure) = createFlag { return failure.envelope }
            return ""
        }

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
            // Active chats only, the calling chat included, as chat_archive.
            let active = backend.chats().filter { !$0.isArchived }
            let target: ChatRelayChatInfo
            switch ChatAddressResolver.resolve(toRaw, among: active.map(\.addressCandidate), senderId: nil) {
            case .resolved(let match):
                guard let found = active.first(where: { $0.id == match.id }) else { return Self.notFound(toRaw, tool) }
                target = found
            case .ambiguous(let matches):
                return ChatRelayToolResults.ambiguous(matches, address: toRaw, outcome: "changed", tool: tool)
            case .notFound, .isSender:
                return Self.notFound(toRaw, tool)
            }
            if let refusal = ChatRelayToolResults.trustRefusal(
                chatId: target.id,
                caller: callerId,
                backend: backend,
                tool: tool
            ) {
                return refusal
            }

            var project: ChatRelayProjectInfo?
            if !projectAddress.isEmpty {
                switch ChatRelayProjectResolver.outcome(
                    for: projectAddress,
                    among: backend.projects(),
                    createMissing: createProject,
                    nothingDone: "Nothing was changed.",
                    tool: tool
                ) {
                case .existing(let found):
                    project = found
                case .create(let name):
                    project = backend.createProject(name: name)
                case .refused(let envelope):
                    return envelope
                }
            }

            let changed = target.projectId != project?.id
            if changed { backend.setProject(chatId: target.id, projectId: project?.id) }
            return ToolEnvelope.success(
                tool: tool,
                result: [
                    "ok": true,
                    "chat_id": target.id.uuidString.lowercased(),
                    "title": target.title,
                    "project_id": project.map { $0.id.uuidString.lowercased() as Any } ?? NSNull(),
                    "project_name": project.map { $0.name as Any } ?? NSNull(),
                    "changed": changed,
                ] as [String: Any]
            )
        }
    }

    private static func notFound(_ address: String, _ tool: String) -> String {
        ToolEnvelope.failure(
            kind: .notFound,
            message: "No active chat matches `\(address)`. Nothing was changed. Use `chat_list` to see the chats.",
            field: "to",
            tool: tool,
            retryable: false
        )
    }
}
