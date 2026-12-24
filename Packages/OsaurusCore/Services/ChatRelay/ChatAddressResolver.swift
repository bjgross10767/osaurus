// Copyright © 2026 osaurus.

import Foundation

public struct ChatAddressCandidate: Sendable, Equatable {
    public let id: UUID
    public let title: String
    public let lastActive: Date
    public init(id: UUID, title: String, lastActive: Date) {
        self.id = id
        self.title = title
        self.lastActive = lastActive
    }
}

public enum ChatAddressResolution: Sendable, Equatable {
    case resolved(ChatAddressCandidate)
    case ambiguous([ChatAddressCandidate])
    case notFound
    case isSender
}

public enum ChatAddressResolver {
    public static func resolve(
        _ address: String,
        among candidates: [ChatAddressCandidate],
        senderId: UUID?
    ) -> ChatAddressResolution {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .notFound }

        if let uuid = UUID(uuidString: trimmed) {
            if let senderId, uuid == senderId { return .isSender }
            if let candidate = candidates.first(where: { $0.id == uuid }) {
                return .resolved(candidate)
            }
            return .notFound
        }

        var matches = candidates.filter {
            $0.title.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(trimmed) == .orderedSame
        }

        matches.removeAll { $0.id == senderId }

        // Sender was the only title match
        if matches.isEmpty {
            let senderOnly = candidates.filter {
                $0.id == senderId
                    && $0.title.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(trimmed)
                        == .orderedSame
            }
            if !senderOnly.isEmpty { return .isSender }
            return .notFound
        }

        if matches.count == 1 { return .resolved(matches[0]) }

        let sorted = matches.sorted { a, b in
            if a.lastActive != b.lastActive { return a.lastActive > b.lastActive }
            return a.id.uuidString < b.id.uuidString
        }
        return .ambiguous(sorted)
    }
}
