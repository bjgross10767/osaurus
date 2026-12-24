//
//  ChatListTool.swift
//  osaurus
//
//  `chat_list`: the chats another chat can message with `chat_send`, newest
//  activity first. The caller's own chat is left out; archived chats only
//  when asked for.
//

import Foundation

public final class ChatListTool: OsaurusTool, PermissionedTool, @unchecked Sendable {
    public static let toolName = ChatRelayPolicy.listToolName
    static let defaultLimit = 25
    static let maxLimit = 100

    public let name = ChatListTool.toolName
    public let description =
        "List your other chats, most recently active first, so you can pick one for `chat_send`. "
        + "Each entry has its id, title, last active time, whether it is open, whether its "
        + "agent is a Claude Code (harness) agent, whether it is archived, and `created_by` when "
        + "another chat started it with `chat_create`, and `project` (its name) when it is in a "
        + "project, and `waiting_messages` when messages sent to it are queued (they arrive in order). "
        + "Give `project` (a name or id) to list only that project's chats. Archived chats are "
        + "left out unless `archived` is \"only\" or \"include\". Your own chat is not listed."

    public let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "query": .object([
                "type": .string("string"),
                "description": .string("Optional. Only chats whose title contains this text (case-insensitive)."),
            ]),
            "limit": .object([
                "type": .string("integer"),
                "description": .string("Optional. Most chats to return (default 25, at most 100)."),
            ]),
            "project": .object([
                "type": .string("string"),
                "description": .string("Optional. Only chats in this project (name, exact ignoring case, or id)."),
            ]),
            "archived": .object([
                "type": .string("string"),
                "enum": .array([.string("exclude"), .string("only"), .string("include")]),
                "description": .string(
                    "Optional. \"exclude\" (default) lists active chats, \"only\" archived chats, "
                        + "\"include\" both."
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

        let queryReq = optionalString(args, "query", expected: "text to look for in chat titles", tool: name)
        guard case .value(let query) = queryReq else { return queryReq.failureEnvelope ?? "" }

        var limit = Self.defaultLimit
        if let raw = args["limit"], !(raw is NSNull) {
            guard let value = coerceInt(raw), value >= 1 else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "Argument `limit` must be a whole number from 1 to \(Self.maxLimit).",
                    field: "limit",
                    expected: "an integer from 1 to \(Self.maxLimit)",
                    tool: name
                )
            }
            limit = min(value, Self.maxLimit)
        }

        let archivedReq = optionalString(args, "archived", expected: "exclude, only or include", tool: name)
        guard case .value(let archivedRaw) = archivedReq else { return archivedReq.failureEnvelope ?? "" }
        let archivedMode = archivedRaw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "exclude"
        guard ["exclude", "only", "include"].contains(archivedMode) else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    "Argument `archived` must be \"exclude\", \"only\" or \"include\". Got `\(archivedRaw ?? "")`.",
                field: "archived",
                expected: "exclude, only or include",
                tool: name
            )
        }

        let projectReq = optionalString(args, "project", expected: "a project name or id", tool: name)
        guard case .value(let projectRaw) = projectReq else { return projectReq.failureEnvelope ?? "" }
        let projectAddress = projectRaw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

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
        let (chats, projectFilter) = await MainActor.run { () -> ([ChatRelayChatInfo], ProjectFilter) in
            let backend: any ChatRelayToolBackend = override ?? LiveChatRelayToolBackend()
            let all = backend.chats()
            guard !projectAddress.isEmpty else { return (all, .none) }
            switch ChatRelayProjectResolver.outcome(
                for: projectAddress,
                among: backend.projects(),
                createMissing: false,
                offerCreate: false,
                nothingDone: "Nothing was listed.",
                tool: tool
            ) {
            case .existing(let project): return (all, .project(project.id))
            case .create: return (all, .none)
            case .refused(let envelope): return (all, .refused(envelope))
            }
        }
        if case .refused(let envelope) = projectFilter { return envelope }
        let needle = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let matching =
            chats
            .filter { $0.id != callerId }
            .filter { chat in
                switch archivedMode {
                case "only": return chat.isArchived
                case "include": return true
                default: return !chat.isArchived
                }
            }
            .filter { chat in
                if case .project(let id) = projectFilter { return chat.projectId == id }
                return true
            }
            .filter { needle.isEmpty || $0.title.range(of: needle, options: .caseInsensitive) != nil }
            .sorted { a, b in
                if a.lastActive != b.lastActive { return a.lastActive > b.lastActive }
                return a.id.uuidString < b.id.uuidString
            }
        let shown = matching.prefix(limit).map { chat -> [String: Any] in
            var row: [String: Any] = [
                "id": chat.id.uuidString.lowercased(),
                "title": chat.title,
                "last_active": ChatRelayDateFormat.iso8601(chat.lastActive),
                "is_open": chat.isOpen,
                "is_harness_agent": chat.isHarnessAgent,
                "archived": chat.isArchived,
            ]
            if let createdBy = chat.createdBy { row["created_by"] = createdBy.uuidString.lowercased() }
            if let project = chat.projectName { row["project"] = project }
            if chat.waitingMessages > 0 { row["waiting_messages"] = chat.waitingMessages }
            return row
        }
        return ToolEnvelope.success(
            tool: name,
            result: [
                "chats": Array(shown),
                "total_matching": matching.count,
                "truncated": matching.count > shown.count,
            ] as [String: Any]
        )
    }
}

/// What `chat_list`'s `project` argument decided.
private enum ProjectFilter {
    case none
    case project(UUID)
    case refused(String)
}
