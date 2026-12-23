//
//  ChatSendTool.swift
//  osaurus
//
//  `chat_send`: message another chat by title or id. The message wakes the
//  other chat as a new turn and a reply is expected. The sender is always the
//  calling chat as bound in the execution context; no argument can set it.
//

import Foundation

public final class ChatSendTool: OsaurusTool, PermissionedTool, @unchecked Sendable {
    public static let toolName = ChatRelayPolicy.sendToolName

    public let name = ChatSendTool.toolName
    public let description =
        "Send a message to another chat, by its title or id (see `chat_list`). It arrives there as a "
        + "new turn and wakes that chat. A reply is expected: it comes back into this chat as a new "
        + "turn, so end your turn after sending instead of waiting. If a title matches more than one "
        + "chat nothing is sent; retry with the id. To answer a message sent to this chat, pass its id as "
        + "`in_reply_to` and send to the sender's id. Only the chat a message was sent to can reply to it "
        + "(late or more than once is fine); any other send naming `in_reply_to` arrives as a new message about that one, which "
        + "needs its own reply. Pass `reply_needed: false` for a message that needs no answer (a status "
        + "update, a result): the other chat is told no reply is needed and no automatic "
        + "acknowledgement comes back, though a reply it sends anyway still arrives. A valid message is never "
        + "refused: when the other chat can't take it yet (the loop guard paused the two chats, or that chat "
        + "was woken too many times in a row), the result says `status: \"queued\"` with its place in line, "
        + "and it arrives in the order sent once a person types there. Do not send it again; end your turn."

    public let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "to": .object([
                "type": .string("string"),
                "description": .string("Title or id of the chat to message."),
            ]),
            "message": .object([
                "type": .string("string"),
                "description": .string("The message text (up to 8000 characters)."),
            ]),
            "in_reply_to": .object([
                "type": .string("string"),
                "description": .string(
                    "Optional. The id of a message sent to this chat that you are answering."
                ),
            ]),
            "reply_needed": .object([
                "type": .string("boolean"),
                "description": .string(
                    "Optional. Default true. False: the other chat is told no reply is needed and no automatic "
                        + "acknowledgement is sent; a reply it sends anyway still arrives."
                ),
            ]),
        ]),
        "required": .array([.string("to"), .string("message")]),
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

        let toReq = requireString(args, "to", expected: "the title or id of the chat to message", tool: name)
        guard case .value(let toRaw) = toReq else { return toReq.failureEnvelope ?? "" }
        if toRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Argument `to` must not be empty (the title or id of the chat to message).",
                field: "to",
                expected: "the title or id of the chat to message",
                tool: name
            )
        }
        let messageReq = requireString(args, "message", expected: "the message text", tool: name)
        guard case .value(let body) = messageReq else { return messageReq.failureEnvelope ?? "" }
        let replyReq = optionalString(args, "in_reply_to", expected: "a message id", tool: name)
        guard case .value(let replyRaw) = replyReq else { return replyReq.failureEnvelope ?? "" }
        var inReplyTo: UUID?
        if let replyRaw, !replyRaw.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let parsed = UUID(uuidString: replyRaw.trimmingCharacters(in: .whitespaces)) else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "Argument `in_reply_to` must be a message id (a UUID). Got `\(replyRaw)`.",
                    field: "in_reply_to",
                    expected: "a message id",
                    tool: name
                )
            }
            inReplyTo = parsed
        }
        var replyNeeded = true
        if let raw = args["reply_needed"], !(raw is NSNull) {
            guard let value = raw as? Bool else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "Argument `reply_needed` must be true or false.",
                    field: "reply_needed",
                    expected: "a boolean",
                    tool: name
                )
            }
            replyNeeded = value
        }

        // The sender comes from the execution context and nowhere else.
        guard let senderId = ChatRelayCaller.chatId() else {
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
            let all = backend.chats()
            let candidates = all.filter { !$0.isArchived }.map(\.addressCandidate)
            switch ChatAddressResolver.resolve(toRaw, among: candidates, senderId: senderId) {
            case .notFound:
                let archived = all.filter(\.isArchived).map(\.addressCandidate)
                if case .resolved = ChatAddressResolver.resolve(toRaw, among: archived, senderId: senderId) {
                    return ToolEnvelope.failure(
                        kind: .notFound,
                        message:
                            "`\(toRaw)` is not an active chat: that chat is archived; unarchive it first "
                            + "(`chat_unarchive`). Nothing was sent.",
                        field: "to",
                        tool: name,
                        retryable: false
                    )
                }
                return ToolEnvelope.failure(
                    kind: .notFound,
                    message:
                        "No chat matches `\(toRaw)`. Nothing was sent. Use `chat_list` to see the chats you can message.",
                    field: "to",
                    tool: name,
                    retryable: false
                )
            case .isSender:
                return ToolEnvelope.failure(
                    kind: .rejected,
                    message: ChatRelaySendError.isSender.localizedDescription,
                    field: "to",
                    tool: name,
                    retryable: false
                )
            case .ambiguous(let matches):
                return ChatRelayToolResults.ambiguous(matches, address: toRaw, outcome: "sent", tool: name)
            case .resolved(let target):
                let senderTitle = backend.title(of: senderId) ?? "Untitled chat"
                do {
                    let receipt = try backend.send(
                        fromChatId: senderId,
                        fromTitle: senderTitle,
                        toChatId: target.id,
                        body: body,
                        inReplyTo: inReplyTo,
                        replyNeeded: replyNeeded
                    )
                    let sent = receipt.message
                    let queued: (position: Int, reason: ChatRelayQueueReason)?
                    if case .queued(let position, let reason) = receipt.delivery {
                        queued = (position, reason)
                    } else {
                        queued = nil
                    }
                    // What kind of message it is, then what happens next.
                    var parts: [String] = []
                    if let queued {
                        parts.append(ChatRelayToolResults.queuedNote(position: queued.position, reason: queued.reason))
                    }
                    let status = queued == nil ? "Delivered" : "Accepted"
                    if sent.inReplyTo != nil {
                        parts.append("\(status) as a reply. No answer is required.")
                    } else {
                        if let about = sent.regarding?.uuidString.lowercased() {
                            parts.append(
                                "\(status) as a new message about \(about), not as a reply: only the chat that "
                                    + "message was sent to can reply to it, and only to the chat that sent it."
                            )
                        } else if queued == nil {
                            parts.append("Delivered.")
                        }
                        parts.append(
                            sent.replyNeeded
                                ? "A reply will arrive in this chat as a new turn; end your turn instead of waiting."
                                : "No reply was asked for and no automatic acknowledgement will come; if the other "
                                    + "chat replies anyway, it arrives in this chat as a new turn."
                        )
                    }
                    if queued == nil {
                        parts.append("If that chat is running a turn now, it gets the message when that turn ends.")
                    }
                    let note = parts.joined(separator: " ")
                    var result: [String: Any] = [
                        "message_id": sent.id.uuidString.lowercased(),
                        "to_chat_id": target.id.uuidString.lowercased(),
                        "to_title": target.title,
                        "is_reply": sent.inReplyTo != nil,
                        "reply_needed": sent.requiresReply,
                        "status": queued == nil ? "delivered" : "queued",
                    ]
                    if let queued {
                        result["queue_position"] = queued.position
                        result["queue_reason"] = ChatRelayToolResults.queueReasonCode(queued.reason)
                    }
                    result["note"] = note
                    if let about = sent.regarding { result["regarding"] = about.uuidString.lowercased() }
                    return ToolEnvelope.success(tool: name, result: result)
                } catch let error as ChatRelaySendError {
                    return ToolEnvelope.failure(
                        kind: .rejected,
                        message: error.localizedDescription,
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
}
