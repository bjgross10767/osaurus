// Copyright © 2026 osaurus.

import Foundation

@testable import OsaurusCore

/// A chat of the Default agent to send relay messages from. An id no chat has
/// is nobody the relay knows, and its messages wait for the owner.
@MainActor
enum RelayTestSender {
    private static var kept: [UUID: ChatSession] = [:]

    static func make(_ id: UUID = UUID()) -> UUID {
        let session = kept[id] ?? ChatSession()
        session.sessionId = id
        kept[id] = session
        LiveChatSessionRegistry.shared.register(session, id: id)
        return id
    }
}
