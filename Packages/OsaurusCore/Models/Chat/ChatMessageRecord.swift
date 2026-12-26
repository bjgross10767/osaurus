//
//  ChatMessageRecord.swift
//  osaurus
//
//  One message the owner's phone handed to this Mac for a chat
//  (`POST /chats/{id}/messages`), from the moment it is accepted until its
//  reply ended, plus a while after so a resend is recognized.
//

import CryptoKit
import Foundation

struct ChatMessageRecord: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case queued
        /// Its turn is in the chat and the reply is under way.
        case running
        case done
        case failed
        /// Taken back while queued. Kept so a late resend doesn't revive it.
        case deleted

        var isFinal: Bool { self == .done || self == .failed || self == .deleted }
    }

    /// Why a message failed. Raw values are API.
    enum Reason: String, Codable, Sendable {
        case replyFailed = "reply_failed"
        case stopped
        /// The app ended during the reply, or while Claude Code was being
        /// given the message.
        case interrupted
        case modelUnavailable = "model_unavailable"
        case blockedByHook = "blocked_by_hook"
        case localCommand = "local_command"
        case hostedElsewhere = "session_hosted_elsewhere"
        case notSupportedForCoder = "not_supported_for_coder"
        case attachmentUnreadable = "attachment_unreadable"
        /// Claude Code failed to take it several times in a row.
        case notDelivered = "not_delivered"
        /// The access key it came with was revoked, or has ended, before the
        /// message could be sent.
        case keyRevoked = "key_revoked"
        case keyExpired = "key_expired"
        /// Its chat is not on this Mac any more.
        case chatNotFound = "chat_not_found"
        /// Of a reply only (`turn_finished`): Claude Code ended it without
        /// having taken the message, which waits again.
        case notTaken = "not_taken"
    }

    let clientId: UUID
    /// The message's id, and the id of the user turn it becomes alone or as
    /// the first of a batch. Derived from the chat and the client's id, so a
    /// resend that outlives this record still finds its turn in the
    /// transcript (`ChatTurnData.holds(phoneMessage:)`).
    let id: UUID
    /// Arrival order, across all chats.
    let sequence: Int64
    /// What the client sent, hashed: the same id with other content is an error.
    let digest: String
    /// The user turn that holds the message, once it is in the chat.
    var turnId: UUID?
    var status: Status = .queued
    var reason: Reason?
    /// A short line about the failure; on a queued message, about the last
    /// try that Claude Code didn't take.
    var detail: String?
    /// Kept until the turn is in the stored transcript, then dropped: while
    /// this is nil, the chat has the text.
    var text: String?
    var model: String?
    var reasoning: String?
    /// Attachments as sent, how many are pictures, and their bytes.
    var attachmentCount = 0
    var pictureCount = 0
    var attachmentBytes = 0
    /// Size of the attachments file; 0 when there is none (any more).
    var fileBytes = 0
    /// Came through the Secure Channel: its run is an external surface, as a
    /// dispatch from there is.
    var external = false
    /// The access key it came with; checked again before it is sent.
    var key: ChatMessageKey?
    /// Set, and saved, before the chat is offered the message, until the try
    /// is over. Still set after a relaunch, the app ended during the try.
    var handedOver: Date?
    /// That chat ran on Claude Code or Pi then, which may have the message
    /// although the transcript doesn't.
    var handedToHarness: Bool?
    /// The turn was seen in the stored transcript.
    var confirmed = false
    /// Tries the chat began and lost. The owner's resend starts over.
    var attempts: Int?
    /// The reply has been under way long enough to have used tools: never
    /// sent again, even when its turn is not in the transcript.
    var mayHaveActed = false
    var createdAt: Date
    var startedAt: Date?
    var finishedAt: Date?

    /// It failed and the chat doesn't have it. The text and files stay until
    /// the owner sends it again or takes it back; it never goes by itself.
    var isUndelivered: Bool { status == .failed && turnId == nil && text != nil }
    /// It waits, runs, or isn't known to be in the stored transcript yet.
    var isOpen: Bool { !status.isFinal || (text != nil && turnId != nil) }

    /// A name-based UUID (RFC 9562, version 8) of the chat and client ids.
    static func messageId(chatId: UUID, clientId: UUID) -> UUID {
        var bytes = Array(
            SHA256.hash(data: Data("osaurus-chat-message/\(chatId.uuidString)/\(clientId.uuidString)".utf8)).prefix(16)
        )
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

/// What a message's turn is sent with, beside its text.
struct OwnerTurn: Sendable {
    /// The messages this turn is made of, in order.
    var messageIds: [UUID] = []
    var attachments: [Attachment] = []
    var model: String?
    var reasoning: String?
    var external = false
    /// The access keys the messages came with, checked as the turn enters the
    /// chat: a background run can wait long for its slot.
    var keys: [ChatMessageKey] = []
}

/// How a reply ended, as its chat reports it.
struct ChatReplyEnd: Equatable, Sendable {
    enum Outcome: String, Sendable { case done, failed, stopped }
    var outcome: Outcome
    var detail: String?
    /// The harness never took the message.
    var wasNotTaken = false
    /// The access key of the message it answers ended before the model was
    /// asked.
    var keyRefusal: ChatMessageRecord.Reason?

    var status: ChatMessageRecord.Status { outcome == .done ? .done : .failed }
    var reason: ChatMessageRecord.Reason? {
        if let keyRefusal { return keyRefusal }
        if wasNotTaken { return .notTaken }
        switch outcome {
        case .done: return nil
        case .failed: return .replyFailed
        case .stopped: return .stopped
        }
    }
}
