// Copyright © 2026 osaurus.

import Foundation

/// What the chat relay keeps across launches: messages still owed a reply,
/// the loop guard's counts, and automatic acknowledgements waiting for
/// their chat to be idle. Pure data; `ChatRelayEngine` changes it.
public struct ChatRelayState: Codable, Equatable, Sendable {
    /// New messages (`requiresReply`) whose receiver has not replied yet.
    public var pendingReplies: [ChatRelayMessage]
    /// Pair key (`ChatRelayState.pairKey`) → automatic exchanges between
    /// the two chats since a human-typed turn in either.
    public var exchangeCounts: [String: Int]
    /// Automatic acknowledgements not yet written into the sender's chat,
    /// because it was running a turn when they were made.
    public var unrecordedNotes: [ChatRelayMessage]

    public init(
        pendingReplies: [ChatRelayMessage] = [],
        exchangeCounts: [String: Int] = [:],
        unrecordedNotes: [ChatRelayMessage] = []
    ) {
        self.pendingReplies = pendingReplies
        self.exchangeCounts = exchangeCounts
        self.unrecordedNotes = unrecordedNotes
    }

    /// The same key whichever chat is the sender.
    public static func pairKey(_ a: UUID, _ b: UUID) -> String {
        [a.uuidString.lowercased(), b.uuidString.lowercased()].sorted().joined(separator: "|")
    }
}
