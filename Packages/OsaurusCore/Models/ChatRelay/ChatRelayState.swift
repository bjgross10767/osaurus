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

/// What the chat relay keeps across launches: messages still owed a reply,
/// the loop guard's counts, automatic acknowledgements waiting for their
/// chat to be idle, and the chats other chats created. Pure data;
/// `ChatRelayEngine` changes it.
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

    public init(
        pendingReplies: [ChatRelayMessage] = [],
        exchangeCounts: [String: Int] = [:],
        unrecordedNotes: [ChatRelayMessage] = [],
        createdChats: [ChatRelayCreatedChat] = [],
        routes: [ChatRelayRoute] = []
    ) {
        self.pendingReplies = pendingReplies
        self.exchangeCounts = exchangeCounts
        self.unrecordedNotes = unrecordedNotes
        self.createdChats = createdChats
        self.routes = routes
    }

    /// Fields added after the first release decode as empty when missing.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pendingReplies = try container.decodeIfPresent([ChatRelayMessage].self, forKey: .pendingReplies) ?? []
        exchangeCounts = try container.decodeIfPresent([String: Int].self, forKey: .exchangeCounts) ?? [:]
        unrecordedNotes = try container.decodeIfPresent([ChatRelayMessage].self, forKey: .unrecordedNotes) ?? []
        createdChats = try container.decodeIfPresent([ChatRelayCreatedChat].self, forKey: .createdChats) ?? []
        routes = try container.decodeIfPresent([ChatRelayRoute].self, forKey: .routes) ?? []
    }

    /// The same key whichever chat is the sender.
    public static func pairKey(_ a: UUID, _ b: UUID) -> String {
        [a.uuidString.lowercased(), b.uuidString.lowercased()].sorted().joined(separator: "|")
    }
}
