//
//  ChatListTool.swift
//  osaurus
//
//  `chat_list` — the chats another chat can message with `chat_send`, newest
//  activity first. The caller's own chat is left out.
//

import Foundation

public final class ChatListTool: OsaurusTool, PermissionedTool, @unchecked Sendable {
    public static let toolName = ChatRelayPolicy.listToolName
    static let defaultLimit = 25
    static let maxLimit = 100

    public let name = ChatListTool.toolName
    public let description =
        "List your other chats, most recently active first, so you can pick one for `chat_send`. "
        + "Each entry has its id, title, last active time, whether it is open, and whether its "
        + "agent is a Claude Code (harness) agent. Your own chat is not listed."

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

        guard let callerId = ChatRelayCaller.chatId() else {
            return ToolEnvelope.failure(
                kind: .rejected,
                message: ChatRelayCaller.noChatContextMessage,
                tool: name,
                retryable: false
            )
        }

        let override = backendOverride
        let chats = await MainActor.run {
            (override ?? LiveChatRelayToolBackend()).chats()
        }
        let needle = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let matching =
            chats
            .filter { $0.id != callerId }
            .filter { needle.isEmpty || $0.title.range(of: needle, options: .caseInsensitive) != nil }
            .sorted { a, b in
                if a.lastActive != b.lastActive { return a.lastActive > b.lastActive }
                return a.id.uuidString < b.id.uuidString
            }
        let shown = matching.prefix(limit).map { chat -> [String: Any] in
            [
                "id": chat.id.uuidString.lowercased(),
                "title": chat.title,
                "last_active": ChatRelayDateFormat.iso8601(chat.lastActive),
                "is_open": chat.isOpen,
                "is_harness_agent": chat.isHarnessAgent,
            ]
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
