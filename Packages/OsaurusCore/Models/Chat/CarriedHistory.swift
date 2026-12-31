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
    /// What the original had itself taken over from an earlier chat
    /// (`body(of:)` of its block).
    var inherited: String?
    /// What the original acted with when this was taken: its text may come
    /// from an agent at that level.
    var trust = AgentTurnTrust(level: .restricted)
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

    private static let inheritedHeading = "## From the conversations before that one"

    /// What a carried block says, without its tags and introduction.
    static func body(of block: String) -> String? {
        guard let start = block.range(of: "\n\n"),
            let end = block.range(of: "\n</\(HistoryHandoffBuilder.tag)>", options: .backwards),
            start.upperBound <= end.lowerBound
        else { return nil }
        return String(block[start.upperBound ..< end.lowerBound])
    }

    /// `block` with `inherited` as its oldest part, so a chain of continued
    /// chats stays one block. The inherited part is held to `restoredLimit`,
    /// keeping mostly its start: the first original.
    static func adding(_ inherited: String?, to block: String) -> String {
        guard let inherited, let start = block.range(of: "\n\n") else { return block }
        let kept = HistoryHandoffBuilder.clip(inherited, to: restoredLimit)
        let heading = kept.hasPrefix(inheritedHeading) ? "" : inheritedHeading + "\n\n"
        return String(block[..<start.upperBound]) + heading + kept + "\n\n" + String(block[start.upperBound...])
    }

    /// The most of a carried block that is put back once the message that
    /// had it is no longer sent: a summary's size, so it can't undo the
    /// compaction.
    static let restoredLimit = 40_000

    /// `messages` with `block` still in them. Compaction and the
    /// Orchestrator's context policy drop old messages, the carrying one with
    /// them; the carried conversation then goes in front of what is left.
    static func restoring(_ block: String?, in messages: [ChatMessage]) -> [ChatMessage] {
        guard let block else { return messages }
        let isThere = messages.contains { message in
            if message.content?.contains(block) == true { return true }
            return message.contentParts?.contains { part in
                if case .text(let text) = part { return text.contains(block) }
                return false
            } ?? false
        }
        guard !isThere else { return messages }
        let kept =
            HistoryHandoffBuilder.clip(block.trimmingCharacters(in: .newlines), to: restoredLimit) + "\n\n"
        var result = messages
        let index = messages.prefix { $0.role == "system" }.count
        if index < result.count, result[index].role == "user", result[index].contentParts == nil {
            result[index] = ChatMessage(role: "user", content: kept + (result[index].content ?? ""))
        } else {
            result.insert(ChatMessage(role: "user", content: kept), at: index)
        }
        return result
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
