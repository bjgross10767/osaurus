//
//  CarriedHistory.swift
//  osaurus
//
//  The conversation a new chat takes over from another one ("Continue with
//  Another Agent…"). It waits on the new chat until the first message, which
//  then carries it, as one `HistoryHandoffBuilder` block, in front of what
//  the user wrote (`ChatTurn.injectedContextPrefix`, never shown).
//

import Foundation

struct CarriedHistory: Sendable {
    /// The turns of the original chat, as they were when it was continued.
    var turns: [HistoryTurn]
    /// A summary the original already had of its oldest turns.
    var prior: HistoryHandoffBuilder.PriorSummary?
    /// Summary or full history.
    var mode: HistoryHandoffMode = .summary

    /// The choices offered; starting fresh is not continuing.
    static let modes: [HistoryHandoffMode] = [.summary, .full]

    /// The carried block at the front of a user turn's prefix, with its
    /// trailing blank line. Nil when the turn carries none.
    static func block(in prefix: String?) -> String? {
        guard let prefix, prefix.hasPrefix("<\(HistoryHandoffBuilder.tag) "),
            let end = prefix.range(of: "</\(HistoryHandoffBuilder.tag)>\n\n")
        else { return nil }
        return String(prefix[..<end.upperBound])
    }

    /// The agents a chat of `current` can move to: not the hidden built-ins,
    /// not the Architect, not the agent it is with.
    static func agents(_ all: [Agent], excluding current: UUID?) -> [Agent] {
        let current = current ?? Agent.defaultId
        return all.filter { $0.id != current && $0.id != Agent.architectId && !Agent.isHiddenBuiltIn($0.id) }
    }

    /// The title of the chat that continues `original`.
    static func title(continuing original: String) -> String {
        String(format: L("%@ (continued)"), original)
    }
}
