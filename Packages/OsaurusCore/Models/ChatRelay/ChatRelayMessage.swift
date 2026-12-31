// Copyright © 2026 osaurus.

import Foundation

/// A receiving chat's promise to answer a message later (`chat_hold`). While
/// it stands, the turn-end automatic acknowledgement is not sent.
public struct ChatRelayHold: Codable, Sendable, Equatable {
    public let heldAt: Date
    /// What the holder told the sender, if anything.
    public let note: String?
    /// When the sender gets an automatic acknowledgement instead.
    public let deadline: Date

    public init(heldAt: Date, note: String?, deadline: Date) {
        self.heldAt = heldAt
        self.note = note
        self.deadline = deadline
    }
}

/// A non-waking note the relay writes into a sender's chat about one of its
/// messages, other than the plain automatic acknowledgement.
public enum ChatRelayNotice: Codable, Sendable, Equatable {
    /// The receiver called `chat_hold`: it will reply later.
    case working(note: String?)
    /// The receiver held the message and did not reply before the deadline.
    case holdExpired
    /// The message can't be delivered: its receiver no longer exists or
    /// can't run on this Mac.
    case undeliverable
}

/// What a notice says more exactly. Kept beside the notice, whose cases an
/// earlier version has to be able to read: it would set the whole saved file
/// aside for one it doesn't know.
enum ChatRelayNoticeDetail: String, Codable, Sendable {
    /// On `undeliverable`: the owner declined the message, as its receiver
    /// has a higher trust level.
    case declined
    /// On `undeliverable`, to the chat that asked: the owner declined the
    /// reply to its message.
    case replyDeclined
    /// On `working`, to the chat that asked: the reply waits for the owner.
    case replyAwaitsOwner
}

public struct ChatRelayMessage: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let fromChatId: UUID
    public let fromTitle: String
    public let toChatId: UUID
    public let body: String
    /// Set on a reply: the message it answers. Only the message's receiver,
    /// answering its sender while the message is still open, sends one.
    public let inReplyTo: UUID?
    /// Set on a new message that names another message without answering it
    /// (`chat_send` with an `in_reply_to` the sending chat may not answer).
    public let regarding: UUID?
    /// False on a new message its sender said needs no reply: the receiver
    /// may still answer it, but no automatic acknowledgement is sent.
    public let replyNeeded: Bool
    public let isAutoAck: Bool
    public let createdAt: Date
    /// Set on a non-waking note that is not a plain acknowledgement.
    public let notice: ChatRelayNotice?
    /// On an `undeliverable` notice: how many deliveries failed before the
    /// message was given up on. Nil when its receiver is gone.
    public let failedAttempts: Int?
    /// Set on a pending message its receiver has promised to answer later.
    public var hold: ChatRelayHold?
    /// Set when the sender acted below the receiver's trust level: its level
    /// then. The receiver reads the text as fenced data.
    public var lowerSender: AgentTrustLevel?
    /// The owner allowed the message of a `lowerSender`.
    var isAllowed: Bool?
    var detail: ChatRelayNoticeDetail?

    public init(
        id: UUID = UUID(),
        fromChatId: UUID,
        fromTitle: String,
        toChatId: UUID,
        body: String,
        inReplyTo: UUID? = nil,
        regarding: UUID? = nil,
        replyNeeded: Bool = true,
        isAutoAck: Bool = false,
        createdAt: Date = Date(),
        notice: ChatRelayNotice? = nil,
        failedAttempts: Int? = nil,
        hold: ChatRelayHold? = nil
    ) {
        self.id = id
        self.fromChatId = fromChatId
        self.fromTitle = fromTitle
        self.toChatId = toChatId
        self.body = body
        self.inReplyTo = inReplyTo
        self.regarding = regarding
        self.replyNeeded = replyNeeded
        self.isAutoAck = isAutoAck
        self.createdAt = createdAt
        self.notice = notice
        self.failedAttempts = failedAttempts
        self.hold = hold
    }

    /// Fields added after the first release decode as their defaults when
    /// missing.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        fromChatId = try container.decode(UUID.self, forKey: .fromChatId)
        fromTitle = try container.decode(String.self, forKey: .fromTitle)
        toChatId = try container.decode(UUID.self, forKey: .toChatId)
        body = try container.decode(String.self, forKey: .body)
        inReplyTo = try container.decodeIfPresent(UUID.self, forKey: .inReplyTo)
        regarding = try container.decodeIfPresent(UUID.self, forKey: .regarding)
        replyNeeded = try container.decodeIfPresent(Bool.self, forKey: .replyNeeded) ?? true
        isAutoAck = try container.decode(Bool.self, forKey: .isAutoAck)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        notice = try container.decodeIfPresent(ChatRelayNotice.self, forKey: .notice)
        failedAttempts = try container.decodeIfPresent(Int.self, forKey: .failedAttempts)
        hold = try container.decodeIfPresent(ChatRelayHold.self, forKey: .hold)
        lowerSender = try container.decodeIfPresent(AgentTrustLevel.self, forKey: .lowerSender)
        isAllowed = try container.decodeIfPresent(Bool.self, forKey: .isAllowed)
        // One a later version adds is dropped, not a reason to lose the file.
        detail = (try container.decodeIfPresent(String.self, forKey: .detail))
            .flatMap(ChatRelayNoticeDetail.init(rawValue:))
    }

    /// A new message needs a reply unless its sender said none is needed; a
    /// reply never does.
    public var requiresReply: Bool { inReplyTo == nil && replyNeeded }

    /// A new message can be answered, whether or not it needs a reply.
    public var acceptsReply: Bool { inReplyTo == nil }
}
