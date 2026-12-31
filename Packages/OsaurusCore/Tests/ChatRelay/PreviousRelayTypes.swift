// Copyright © 2026 osaurus.

import Foundation

/// The relay's saved types as the version before trust levels had them. That
/// version sets the whole file aside when one value in it can't be read, so
/// after a rollback it has to read what this one wrote. Never update these.
enum PreviousRelay {
    struct ChatRelayHold: Codable, Sendable, Equatable {
        let heldAt: Date
        let note: String?
        let deadline: Date

    }
    enum ChatRelayNotice: Codable, Sendable, Equatable {
        case working(note: String?)
        case holdExpired
        case undeliverable
    }

    struct ChatRelayMessage: Codable, Sendable, Equatable, Identifiable {
        let id: UUID
        let fromChatId: UUID
        let fromTitle: String
        let toChatId: UUID
        let body: String
        let inReplyTo: UUID?
        let regarding: UUID?
        let replyNeeded: Bool
        let isAutoAck: Bool
        let createdAt: Date
        let notice: ChatRelayNotice?
        let failedAttempts: Int?
        var hold: ChatRelayHold?

        init(from decoder: Decoder) throws {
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
        }
        var requiresReply: Bool { inReplyTo == nil && replyNeeded }
        var acceptsReply: Bool { inReplyTo == nil }
    }

    struct ChatRelayCreatedChat: Codable, Equatable, Sendable {
        let chatId: UUID
        let createdBy: UUID
        let createdAt: Date

    }
    struct ChatRelayRoute: Codable, Equatable, Sendable {
        let messageId: UUID
        let fromChatId: UUID
        let toChatId: UUID
        let createdAt: Date

    }
    enum ChatRelayQueueReason: String, Codable, Sendable, Equatable {
        case busy
        case paced
        case starting
    }
    struct ChatRelayQueuedMessage: Codable, Equatable, Sendable {
        let message: ChatRelayMessage
        let text: String
        let queuedAt: Date
        var reason: ChatRelayQueueReason?
        var handedOver: Bool
        var failedAttempts: Int

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            message = try container.decode(ChatRelayMessage.self, forKey: .message)
            let saved = try container.decode(String.self, forKey: .text)
            text = saved
            queuedAt = try container.decode(Date.self, forKey: .queuedAt)
            reason = (try? container.decodeIfPresent(String.self, forKey: .reason))
                .flatMap { $0 }.flatMap(ChatRelayQueueReason.init(rawValue:))
            handedOver = try container.decodeIfPresent(Bool.self, forKey: .handedOver) ?? false
            failedAttempts = try container.decodeIfPresent(Int.self, forKey: .failedAttempts) ?? 0
        }

    }
    struct ChatRelayState: Codable, Equatable, Sendable {
        var pendingReplies: [ChatRelayMessage]
        var exchangeCounts: [String: Int]
        var lastExchanges: [String: Date]
        var unrecordedNotes: [ChatRelayMessage]
        var createdChats: [ChatRelayCreatedChat]
        var routes: [ChatRelayRoute]
        var queued: [ChatRelayQueuedMessage]

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            pendingReplies = try container.decodeIfPresent([ChatRelayMessage].self, forKey: .pendingReplies) ?? []
            exchangeCounts = try container.decodeIfPresent([String: Int].self, forKey: .exchangeCounts) ?? [:]
            unrecordedNotes = try container.decodeIfPresent([ChatRelayMessage].self, forKey: .unrecordedNotes) ?? []
            createdChats = try container.decodeIfPresent([ChatRelayCreatedChat].self, forKey: .createdChats) ?? []
            routes = try container.decodeIfPresent([ChatRelayRoute].self, forKey: .routes) ?? []
            queued = try container.decodeIfPresent([ChatRelayQueuedMessage].self, forKey: .queued) ?? []
            lastExchanges = try container.decodeIfPresent([String: Date].self, forKey: .lastExchanges) ?? [:]
        }
    }
}
