// Copyright © 2026 osaurus.

import Foundation

public struct ChatRelayMessage: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let fromChatId: UUID
    public let fromTitle: String
    public let toChatId: UUID
    public let body: String
    public let inReplyTo: UUID?
    public let isAutoAck: Bool
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        fromChatId: UUID,
        fromTitle: String,
        toChatId: UUID,
        body: String,
        inReplyTo: UUID? = nil,
        isAutoAck: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.fromChatId = fromChatId
        self.fromTitle = fromTitle
        self.toChatId = toChatId
        self.body = body
        self.inReplyTo = inReplyTo
        self.isAutoAck = isAutoAck
        self.createdAt = createdAt
    }

    /// A new message needs a reply; a reply never does.
    public var requiresReply: Bool { inReplyTo == nil }
}
