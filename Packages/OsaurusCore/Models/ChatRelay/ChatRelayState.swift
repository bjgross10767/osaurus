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

/// Why the first queued message for a chat has not been handed over yet.
public enum ChatRelayQueueReason: String, Codable, Sendable, Equatable {
    /// The sender and receiver hit the loop guard: the message waits until a
    /// person types in either chat or the owner delivers it.
    case loopPause
    /// The receiver has been woken too many times in a row by background
    /// results (`HostContinuationInbox.maxChain`): the message waits until a
    /// person types there or the owner delivers it.
    case wakeLimit
}

/// A message `chat_send` accepted that has not been handed to the
/// receiving chat yet. Kept in send order in `ChatRelayState.queued`.
public struct ChatRelayQueuedMessage: Codable, Equatable, Sendable {
    public let message: ChatRelayMessage
    /// The turn the receiver gets, rendered when the message was accepted.
    public let text: String
    public let queuedAt: Date
    /// Why the message could not go the last time it was first in line.
    public var reason: ChatRelayQueueReason?
    /// A person lifted the loop guard's pause for this message (typed in
    /// either chat, or chose Deliver Waiting Messages): it goes without
    /// being checked or counted by the guard.
    public var released: Bool

    public init(
        message: ChatRelayMessage,
        text: String,
        queuedAt: Date,
        reason: ChatRelayQueueReason? = nil,
        released: Bool = false
    ) {
        self.message = message
        self.text = text
        self.queuedAt = queuedAt
        self.reason = reason
        self.released = released
    }
}

/// What the chat relay keeps across launches: messages still owed a reply,
/// the loop guard's counts, automatic acknowledgements waiting for their
/// chat to be idle, accepted messages waiting to be handed over, and the
/// chats other chats created. Pure data; `ChatRelayEngine` changes it.
public struct ChatRelayState: Codable, Equatable, Sendable {
    /// New messages (`acceptsReply`) whose receiver has not replied yet:
    /// those that need a reply, and those that don't but may still get one.
    public var pendingReplies: [ChatRelayMessage]
    /// Pair key (`ChatRelayState.pairKey`) → automatic exchanges between
    /// the two chats since a human-typed turn in either.
    public var exchangeCounts: [String: Int]
    /// Automatic acknowledgements not yet written into the sender's chat,
    /// because it was running a turn when they were made.
    public var unrecordedNotes: [ChatRelayMessage]
    /// Chats started with `chat_create`, oldest first.
    public var createdChats: [ChatRelayCreatedChat]
    /// Every new message of the last `ChatRelayEngine.maxAge`, answered or
    /// not, oldest first.
    public var routes: [ChatRelayRoute]
    /// Accepted messages not yet handed to their receiver, in the order they
    /// were sent (all receivers together; each receiver's are taken in this
    /// order).
    public var queued: [ChatRelayQueuedMessage]

    public init(
        pendingReplies: [ChatRelayMessage] = [],
        exchangeCounts: [String: Int] = [:],
        unrecordedNotes: [ChatRelayMessage] = [],
        createdChats: [ChatRelayCreatedChat] = [],
        routes: [ChatRelayRoute] = [],
        queued: [ChatRelayQueuedMessage] = []
    ) {
        self.pendingReplies = pendingReplies
        self.exchangeCounts = exchangeCounts
        self.unrecordedNotes = unrecordedNotes
        self.createdChats = createdChats
        self.routes = routes
        self.queued = queued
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
    }

    /// The same key whichever chat is the sender.
    public static func pairKey(_ a: UUID, _ b: UUID) -> String {
        [a.uuidString.lowercased(), b.uuidString.lowercased()].sorted().joined(separator: "|")
    }
}
