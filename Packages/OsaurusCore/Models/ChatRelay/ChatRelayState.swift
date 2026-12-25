// Copyright © 2026 osaurus.

import Foundation

/// A chat `chat_create` started, and the chat that started it.
public struct ChatRelayCreatedChat: Codable, Equatable, Sendable {
    public let chatId: UUID
    public let createdBy: UUID
    public let createdAt: Date

    public init(chatId: UUID, createdBy: UUID, createdAt: Date) {
        self.chatId = chatId
        self.createdBy = createdBy
        self.createdAt = createdAt
    }
}

/// Who sent a new message to whom, kept after it is answered so a later
/// reply from its receiver is still recognized as a reply.
public struct ChatRelayRoute: Codable, Equatable, Sendable {
    public let messageId: UUID
    public let fromChatId: UUID
    public let toChatId: UUID
    public let createdAt: Date

    public init(messageId: UUID, fromChatId: UUID, toChatId: UUID, createdAt: Date) {
        self.messageId = messageId
        self.fromChatId = fromChatId
        self.toChatId = toChatId
        self.createdAt = createdAt
    }
}

/// Why a chat's queued messages have not been delivered yet. Each clears by
/// itself.
public enum ChatRelayQueueReason: String, Codable, Sendable, Equatable {
    /// The receiver is running a turn, or waiting on a question, an
    /// approval, a compaction or a message the person queued.
    case busy
    /// The two chats have messaged each other several times in a row with no
    /// person typing in either: the next turn is spaced out.
    case paced
    /// The receiver is closed and being resumed to take the message.
    case starting
}

/// A message `chat_send` accepted that is not in the receiving chat's stored
/// transcript yet. Kept in send order in `ChatRelayState.queued`.
public struct ChatRelayQueuedMessage: Codable, Equatable, Sendable {
    public let message: ChatRelayMessage
    /// What the receiver reads, rendered when the message was accepted. It
    /// has the message's id, so it is recognized in the transcript.
    public let text: String
    public let queuedAt: Date
    /// Why the message could not go the last time it was first in line.
    public var reason: ChatRelayQueueReason?
    /// The receiver has taken the message in a turn that is not known to be
    /// saved yet. It is not offered again unless a relaunch finds it missing.
    public var handedOver: Bool
    /// Deliveries the receiver began and lost. Waiting for a busy chat does
    /// not count.
    public var failedAttempts: Int

    public init(
        message: ChatRelayMessage,
        text: String,
        queuedAt: Date,
        reason: ChatRelayQueueReason? = nil,
        handedOver: Bool = false,
        failedAttempts: Int = 0
    ) {
        self.message = message
        self.text = text
        self.queuedAt = queuedAt
        self.reason = reason
        self.handedOver = handedOver
        self.failedAttempts = failedAttempts
    }

    /// Reads entries of earlier formats: a reason that no longer exists is
    /// dropped (the next attempt sets one), and a text without the message's
    /// id is rendered again with it.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        message = try container.decode(ChatRelayMessage.self, forKey: .message)
        let saved = try container.decode(String.self, forKey: .text)
        text = saved.contains(message.id.uuidString.lowercased()) ? saved : ChatRelayFormatter.render(message)
        queuedAt = try container.decode(Date.self, forKey: .queuedAt)
        reason = (try? container.decodeIfPresent(String.self, forKey: .reason))
            .flatMap { $0 }.flatMap(ChatRelayQueueReason.init(rawValue:))
        handedOver = try container.decodeIfPresent(Bool.self, forKey: .handedOver) ?? false
        failedAttempts = try container.decodeIfPresent(Int.self, forKey: .failedAttempts) ?? 0
    }

    func isHandedOver(to chatId: UUID) -> Bool { handedOver && message.toChatId == chatId }
}

/// What the chat relay keeps across launches: messages still owed a reply,
/// the pacing counts, automatic acknowledgements waiting for their chat to
/// be idle, accepted messages waiting to be delivered, and the chats other
/// chats created. Pure data; `ChatRelayEngine` changes it.
public struct ChatRelayState: Codable, Equatable, Sendable {
    /// New messages (`acceptsReply`) whose receiver has not replied yet:
    /// those that need a reply, and those that don't but may still get one.
    public var pendingReplies: [ChatRelayMessage]
    /// Pair key (`ChatRelayState.pairKey`) → automatic exchanges between
    /// the two chats since a human-typed turn in either.
    public var exchangeCounts: [String: Int]
    /// Pair key → when the pair's last automatic exchange was delivered, or
    /// the turn it started ended. Pacing delays count from it.
    public var lastExchanges: [String: Date]
    /// Automatic acknowledgements not yet written into the sender's chat,
    /// because it was running a turn when they were made.
    public var unrecordedNotes: [ChatRelayMessage]
    /// Chats started with `chat_create`, oldest first.
    public var createdChats: [ChatRelayCreatedChat]
    /// Every new message of the last `ChatRelayEngine.maxAge`, answered or
    /// not, oldest first.
    public var routes: [ChatRelayRoute]
    /// Accepted messages not yet saved in their receiver, in the order they
    /// were sent (all receivers together; each receiver's are taken in this
    /// order).
    public var queued: [ChatRelayQueuedMessage]

    public init(
        pendingReplies: [ChatRelayMessage] = [],
        exchangeCounts: [String: Int] = [:],
        unrecordedNotes: [ChatRelayMessage] = [],
        createdChats: [ChatRelayCreatedChat] = [],
        routes: [ChatRelayRoute] = [],
        queued: [ChatRelayQueuedMessage] = [],
        lastExchanges: [String: Date] = [:]
    ) {
        self.pendingReplies = pendingReplies
        self.exchangeCounts = exchangeCounts
        self.unrecordedNotes = unrecordedNotes
        self.createdChats = createdChats
        self.routes = routes
        self.queued = queued
        self.lastExchanges = lastExchanges
    }

    /// Fields added after the first release decode as empty when missing.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pendingReplies = try container.decodeIfPresent([ChatRelayMessage].self, forKey: .pendingReplies) ?? []
        exchangeCounts = try container.decodeIfPresent([String: Int].self, forKey: .exchangeCounts) ?? [:]
        unrecordedNotes = try container.decodeIfPresent([ChatRelayMessage].self, forKey: .unrecordedNotes) ?? []
        createdChats = try container.decodeIfPresent([ChatRelayCreatedChat].self, forKey: .createdChats) ?? []
        routes = try container.decodeIfPresent([ChatRelayRoute].self, forKey: .routes) ?? []
        queued = try container.decodeIfPresent([ChatRelayQueuedMessage].self, forKey: .queued) ?? []
        lastExchanges = try container.decodeIfPresent([String: Date].self, forKey: .lastExchanges) ?? [:]
    }

    /// The same key whichever chat is the sender.
    public static func pairKey(_ a: UUID, _ b: UUID) -> String {
        [a.uuidString.lowercased(), b.uuidString.lowercased()].sorted().joined(separator: "|")
    }
}
