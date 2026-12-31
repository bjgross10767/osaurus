//
//  ChatArchiveTool.swift
//  osaurus
//
//  `chat_archive`: archive a chat by title or id, the calling chat included
//  (a chat may archive itself when its work is done). Archiving only sets
//  the chat's archive flag, the same as the sidebar's Archive; nothing is
//  deleted and `chat_unarchive` reverses it.
//

import Foundation

public final class ChatArchiveTool: OsaurusTool, PermissionedTool, @unchecked Sendable {
    public static let toolName = ChatRelayPolicy.archiveToolName

    public let name = ChatArchiveTool.toolName
    public let description =
        "Archive a chat, by its title or id (see `chat_list`). This chat may archive itself when its "
        + "work is done. Archiving hides the chat from the sidebar's recent list and from `chat_send`; "
        + "nothing is deleted, and `chat_unarchive` brings it back. If a title matches more than one "
        + "chat nothing changes; retry with the id."

    public let parameters: JSONValue? = ChatArchiveToggle.parameters(
        toDescription: "Title or id of the chat to archive (an active chat; this chat's own id works too)."
    )

    var requirements: [String] { [] }
    var defaultPermissionPolicy: ToolPermissionPolicy {
        ChatRelayPolicy.allAgentsEnabled ? .auto : .ask
    }

    private let backendOverride: (any ChatRelayToolBackend)?

    public init() { self.backendOverride = nil }

    init(backend: any ChatRelayToolBackend) { self.backendOverride = backend }

    public func execute(argumentsJSON: String) async throws -> String {
        await ChatArchiveToggle.run(
            self,
            argumentsJSON: argumentsJSON,
            archive: true,
            backend: { [self] in self.backendOverride ?? LiveChatRelayToolBackend() }
        )
    }
}

/// What `chat_archive` and `chat_unarchive` share: they differ only in the
/// direction of the flag.
enum ChatArchiveToggle {
    static func parameters(toDescription: String) -> JSONValue {
        .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "properties": .object([
                "to": .object([
                    "type": .string("string"),
                    "description": .string(toDescription),
                ])
            ]),
            "required": .array([.string("to")]),
        ])
    }

    /// Resolves `to` among the chats in the other state (active chats to
    /// archive, archived chats to unarchive) and sets the flag. A chat
    /// already in the wanted state is reported with `changed: false`.
    static func run(
        _ owner: any OsaurusTool,
        argumentsJSON: String,
        archive: Bool,
        backend makeBackend: @escaping @MainActor @Sendable () -> any ChatRelayToolBackend
    ) async -> String {
        let tool = owner.name
        let argsReq = owner.requireArgumentsDictionary(argumentsJSON, tool: tool)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }
        let toReq = owner.requireString(args, "to", expected: "the title or id of a chat", tool: tool)
        guard case .value(let toRaw) = toReq else { return toReq.failureEnvelope ?? "" }
        if toRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Argument `to` must not be empty (the title or id of a chat).",
                field: "to",
                expected: "the title or id of a chat",
                tool: tool
            )
        }

        // Only a chat may change chats; the caller comes from the context.
        guard let callerId = ChatRelayCaller.chatId() else {
            return ToolEnvelope.failure(
                kind: .rejected,
                message: ChatRelayCaller.noChatContextMessage,
                tool: tool,
                retryable: false
            )
        }

        return await MainActor.run {
            let backend = makeBackend()
            let all = backend.chats()
            // `senderId: nil`: the calling chat is a valid target.
            let toChange = all.filter { $0.isArchived != archive }.map(\.addressCandidate)
            let unchanged = all.filter { $0.isArchived == archive }.map(\.addressCandidate)
            switch ChatAddressResolver.resolve(toRaw, among: toChange, senderId: nil) {
            case .resolved(let target):
                if let refusal = ChatRelayToolResults.trustRefusal(
                    chatId: target.id,
                    caller: callerId,
                    backend: backend,
                    tool: tool
                ) {
                    return refusal
                }
                backend.setArchived(chatId: target.id, archived: archive)
                return success(target, archived: archive, changed: true, tool: tool)
            case .ambiguous(let matches):
                return ChatRelayToolResults.ambiguous(matches, address: toRaw, outcome: "changed", tool: tool)
            case .notFound, .isSender:
                break
            }
            switch ChatAddressResolver.resolve(toRaw, among: unchanged, senderId: nil) {
            case .resolved(let target):
                return success(target, archived: archive, changed: false, tool: tool)
            case .ambiguous(let matches):
                return ChatRelayToolResults.ambiguous(matches, address: toRaw, outcome: "changed", tool: tool)
            case .notFound, .isSender:
                return ToolEnvelope.failure(
                    kind: .notFound,
                    message:
                        "No chat matches `\(toRaw)`. Nothing was changed. "
                        + "Use `chat_list` (with `archived: \"include\"`) to see the chats.",
                    field: "to",
                    tool: tool,
                    retryable: false
                )
            }
        }
    }

    private static func success(
        _ target: ChatAddressCandidate,
        archived: Bool,
        changed: Bool,
        tool: String
    ) -> String {
        ToolEnvelope.success(
            tool: tool,
            result: [
                "ok": true,
                "chat_id": target.id.uuidString.lowercased(),
                "title": target.title,
                "archived": archived,
                "changed": changed,
            ] as [String: Any]
        )
    }
}
