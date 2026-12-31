//
//  ChatStatusNotificationPolicy.swift
//  osaurus
//
//  Decides when a chat's status change becomes a macOS notification: a
//  chat the user isn't looking at failed (the red X) or needs their input
//  (the question mark). Ordinary finished turns notify only in a chat the
//  user flagged (`notifiesReply`), which also gets the other two with the
//  setting off. At most one notification per chat per state: while the chat stays failed, or stays
//  waiting, nothing repeats. Pure value type; `ChatStatusNotifier` feeds it
//  and posts.
//

import Foundation

struct ChatStatusNotificationPolicy: Equatable, Sendable {
    /// What a notification says.
    enum Kind: Equatable, Sendable {
        case needsInput
        case failed(reason: String)
        /// A finished reply in a flagged chat.
        case reply(preview: String)

        /// Two notifications of the same state are one, whatever the
        /// reason text.
        var state: State {
            switch self {
            case .needsInput: return .needsInput
            case .failed: return .failed
            case .reply: return .reply
            }
        }
    }

    enum State: Equatable, Sendable {
        case needsInput
        case failed
        case reply
    }

    /// What the moment looks like when an event arrives.
    struct Context: Equatable, Sendable {
        /// The Notify When a Chat Fails or Needs You setting.
        var isEnabled: Bool
        /// Osaurus is frontmost and the chat is the visible tab of the key
        /// window.
        var isViewing: Bool
        /// A blocking attention item for this chat already went to the
        /// desktop (its own approval or question notification).
        var hasDesktopAttention: Bool = false
        /// The chat is a subagent chat its parent is waiting on; the
        /// parent's own state is the one reported.
        var isLinkedSubagent: Bool = false
        /// The user asked to be told about this chat (Notify Me About This
        /// Chat).
        var isFlagged: Bool = false
        /// A delegated subagent's chat: flagging it adds nothing, its parent
        /// reports.
        var isDelegated: Bool = false

        /// Flagged, in a chat that reports for itself.
        var reportsOwnFlag: Bool { isFlagged && !isDelegated && !isLinkedSubagent }
    }

    /// Whether a finished reply becomes a notification.
    static func notifiesReply(_ context: Context) -> Bool {
        context.reportsOwnFlag && !context.isViewing
    }

    /// The state each chat was last notified for.
    private(set) var notified: [UUID: State] = [:]

    /// The notification to post for `event`, if any. Records it, so the
    /// same state is not notified twice.
    mutating func decide(_ event: ChatStatusEvent, context: Context) -> Kind? {
        let kind: Kind
        switch event {
        case .finished(let sessionId):
            notified.removeValue(forKey: sessionId)
            return nil
        case .failed(_, let failure):
            kind = .failed(reason: failure.reason)
        case .needsInput:
            kind = .needsInput
        }
        let sessionId = event.sessionId
        guard context.isEnabled || context.reportsOwnFlag, !context.isViewing, !context.isLinkedSubagent
        else { return nil }
        if case .needsInput = kind, context.hasDesktopAttention { return nil }
        guard notified[sessionId] != kind.state else { return nil }
        notified[sessionId] = kind.state
        return kind
    }

    /// The chat's shown state changed. Leaving the notified state (opened,
    /// answered, new turn) lets the next change notify again. Returns true
    /// when the notified state was left, so its notification can go.
    @discardableResult
    mutating func indicatorChanged(_ sessionId: UUID, to status: SessionActivityMonitor.Status?) -> Bool {
        guard let last = notified[sessionId] else { return false }
        let current: State?
        switch status {
        case .waitingForInput: current = .needsInput
        case .failed: current = .failed
        case .working, nil: current = nil
        }
        guard current != last else { return false }
        notified.removeValue(forKey: sessionId)
        return true
    }
}
