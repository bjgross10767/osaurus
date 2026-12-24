//
//  ChatHoldTool.swift
//  osaurus
//
//  `chat_hold`: tell the chat that messaged this one that the reply will
//  come later. The automatic acknowledgement at the end of this turn is
//  skipped for that message; if no reply is sent within 24 hours the sender
//  gets the acknowledgement then. The holding chat is always the calling
//  chat as bound in the execution context; no argument can set it.
//

import Foundation

public final class ChatHoldTool: OsaurusTool, PermissionedTool, @unchecked Sendable {
    public static let toolName = ChatRelayPolicy.holdToolName

    public let name = ChatHoldTool.toolName
    public let description =
        "Promise a reply later to a message another chat sent you with `chat_send`. Use it when you "
        + "will answer after this turn ends (for example once background work finishes): without it, "
        + "the sender gets an automatic acknowledgement when your turn ends. The sender is told you are "
        + "working on it, without being woken. Then answer with `chat_send` (`in_reply_to` = the message "
        + "id) when ready. If you have not replied within 24 hours, the sender gets an automatic "
        + "acknowledgement. Holding again resets the 24 hours and replaces the note. A message sent "
        + "with no reply needed can't be held (there is nothing to defer); reply to it any time."

    public let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "message_id": .object([
                "type": .string("string"),
                "description": .string("The id of the message you will answer later."),
            ]),
            "note": .object([
                "type": .string("string"),
                "description": .string(
                    "Optional. A short note for the sender, such as what you are waiting on (up to 500 characters)."
                ),
            ]),
        ]),
        "required": .array([.string("message_id")]),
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

        let idReq = requireString(args, "message_id", expected: "a message id", tool: name)
        guard case .value(let idRaw) = idReq else { return idReq.failureEnvelope ?? "" }
        guard let messageId = UUID(uuidString: idRaw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Argument `message_id` must be a message id (a UUID). Got `\(idRaw)`.",
                field: "message_id",
                expected: "a message id",
                tool: name
            )
        }
        let noteReq = optionalString(args, "note", expected: "a short note for the sender", tool: name)
        guard case .value(let noteRaw) = noteReq else { return noteReq.failureEnvelope ?? "" }
        let note = noteRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = ChatRelayFormatter.maxHoldNoteLength
        if let note, note.count > limit {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Argument `note` is \(note.count) characters; the limit is \(limit).",
                field: "note",
                expected: "at most \(limit) characters",
                tool: name
            )
        }

        // The holding chat comes from the execution context and nowhere else.
        guard let callerId = ChatRelayCaller.chatId() else {
            return ToolEnvelope.failure(
                kind: .rejected,
                message: ChatRelayCaller.noChatContextMessage,
                tool: name,
                retryable: false
            )
        }

        let override = backendOverride
        return await MainActor.run {
            let backend: any ChatRelayToolBackend = override ?? LiveChatRelayToolBackend()
            do {
                let held = try backend.hold(messageId: messageId, chatId: callerId, note: note)
                let deadline = held.hold?.deadline ?? Date().addingTimeInterval(ChatRelayEngine.holdDuration)
                return ToolEnvelope.success(
                    tool: name,
                    result: [
                        "message_id": held.id.uuidString.lowercased(),
                        "from_chat_id": held.fromChatId.uuidString.lowercased(),
                        "deadline": ChatRelayDateFormat.iso8601(deadline),
                        "note":
                            "Held. The sender was told a reply is coming. Answer with chat_send using to: "
                            + "\"\(held.fromChatId.uuidString.lowercased())\" and in_reply_to: "
                            + "\"\(held.id.uuidString.lowercased())\" before the deadline.",
                    ] as [String: Any]
                )
            } catch let error as ChatRelayHoldError {
                return ToolEnvelope.failure(
                    kind: .rejected,
                    message: error.localizedDescription,
                    field: "message_id",
                    tool: name,
                    retryable: false
                )
            } catch {
                return ToolEnvelope.failure(
                    kind: .executionError,
                    message: error.localizedDescription,
                    tool: name
                )
            }
        }
    }
}
