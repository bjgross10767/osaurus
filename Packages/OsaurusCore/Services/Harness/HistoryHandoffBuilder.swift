//
//  HistoryHandoffBuilder.swift
//  osaurus
//
//  Writes the earlier turns of a chat as one block of background text for a
//  harness that has not seen them. Pure text work: no model, no network.
//

import CryptoKit
import Foundation

/// One visible message of a chat, reduced to what a handoff may carry.
/// Reasoning never gets in here.
struct HistoryTurn: Sendable {
    struct Tool: Sendable {
        var name: String
        /// Nil when the call did not fail.
        var failure: String?
    }

    let id: UUID
    let isUser: Bool
    var text: String
    var attachments: [Attachment] = []
    var tools: [Tool] = []
    /// Nil when the store has no date for it (a turn saved by an old build).
    var date: Date?

    /// What marks a turn as seen. An edited message keeps its id, so its
    /// text counts too; a reply can't be edited and may still be growing.
    var fingerprint: String {
        guard isUser else { return "" }
        return SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

enum HistoryHandoffBuilder {
    /// Sizes in characters (about four per token).
    struct Limits: Sendable {
        /// Exchanges kept nearly in full, and their total size.
        var recentExchanges = 6
        var recentTotal = 24_000
        /// The newest `nearestExchanges` get the larger size per message.
        var nearestExchanges = 2
        var nearestMessage = 6_000
        var recentMessage = 2_500
        var recentDocument = 1_500
        /// The condensed older part.
        var olderTotal = 8_000
        var olderRequest = 280
        var olderOutcome = 320
        /// Full history.
        var fullTotal = 200_000
        var fullDocument = 20_000
        /// What a model gets to condense the older part from.
        var condenseTotal = 60_000
        var condenseMessage = 1_500
    }

    /// A summary the chat already has of its oldest turns.
    struct PriorSummary: Sendable {
        var text: String
        var covered: Set<UUID>
    }

    static let tag = "earlier_conversation"

    // MARK: - Summary

    /// `condensed` replaces the outline of the older exchanges when a model
    /// wrote one from `olderTranscript`.
    static func summary(
        _ turns: [HistoryTurn],
        prior: PriorSummary? = nil,
        condensed: String? = nil,
        limits: Limits = Limits()
    ) -> String? {
        let parts = split(turns, prior: prior, limits: limits)
        guard !parts.recent.isEmpty else { return nil }
        var sections: [String] = []
        if parts.usesPrior, let prior {
            sections.append("## Oldest part, summarized earlier\n\n" + clip(prior.text, to: limits.olderTotal * 2))
        }
        if !parts.older.isEmpty {
            let condensed = condensed?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            sections.append(
                "## Older messages, condensed\n\n"
                    + (condensed.isEmpty
                        ? outline(parts.older, limits: limits) : clip(condensed, to: limits.olderTotal * 2))
            )
        }
        sections.append("## Most recent messages\n\n" + parts.recent.joined(separator: "\n\n"))
        return block(sections.joined(separator: "\n\n"), form: "summary")
    }

    /// The exchanges `summary` condenses, for a model to condense instead.
    /// Nil when they are too few to be worth a request.
    static func olderTranscript(
        _ turns: [HistoryTurn],
        prior: PriorSummary? = nil,
        limits: Limits = Limits()
    ) -> String? {
        let older = split(turns, prior: prior, limits: limits).older
        let texts = older.map { render($0, message: limits.condenseMessage, document: 0) }
        guard texts.reduce(0, { $0 + $1.count }) > limits.olderTotal / 2 else { return nil }
        let kept = newest(texts, within: limits.condenseTotal)
        return omitted(texts.count - kept.count, "exchange") + kept.joined(separator: "\n\n")
    }

    private typealias Exchange = [HistoryTurn]

    private static func split(
        _ turns: [HistoryTurn],
        prior: PriorSummary?,
        limits: Limits
    ) -> (recent: [String], older: [Exchange], usesPrior: Bool) {
        var exchanges: [Exchange] = []
        for turn in turns {
            if turn.isUser || exchanges.isEmpty {
                exchanges.append([turn])
            } else {
                exchanges[exchanges.count - 1].append(turn)
            }
        }
        var recent: [String] = []
        var size = 0
        while let next = exchanges.last, recent.count < limits.recentExchanges {
            let text = clip(
                render(
                    next,
                    message: recent.count < limits.nearestExchanges ? limits.nearestMessage : limits.recentMessage,
                    document: limits.recentDocument
                ),
                to: limits.recentTotal
            )
            guard recent.isEmpty || size + text.count <= limits.recentTotal else { break }
            recent.insert(text, at: 0)
            size += text.count
            exchanges.removeLast()
        }
        guard let prior else { return (recent, exchanges, false) }
        let left = exchanges.map { $0.filter { !prior.covered.contains($0.id) } }.filter { !$0.isEmpty }
        let usesPrior = exchanges.joined().contains { prior.covered.contains($0.id) }
        return (recent, left, usesPrior)
    }

    /// A request and what came of it, per exchange. The chat's first request
    /// stays whatever the size: it is usually the task.
    private static func outline(_ exchanges: [Exchange], limits: Limits) -> String {
        let lines = exchanges.map { exchange -> String in
            var line: [String] = []
            if let ask = exchange.first, ask.isUser {
                let files = attachmentNames(ask)
                let text = [oneLine(ask.text, to: limits.olderRequest), files].filter { !$0.isEmpty }
                line.append("- Asked: " + text.joined(separator: " "))
            }
            let replies = exchange.filter { !$0.isUser }
            if let answer = replies.last(where: { !$0.text.isBlank }) {
                line.append("  Outcome: " + oneLine(answer.text, to: limits.olderOutcome))
            }
            let tools = toolLine(replies.flatMap(\.tools))
            if !tools.isEmpty { line.append("  " + oneLine(tools, to: limits.olderOutcome)) }
            return line.joined(separator: "\n")
        }
        guard lines.reduce(0, { $0 + $1.count + 1 }) > limits.olderTotal, let first = lines.first else {
            return lines.joined(separator: "\n")
        }
        let kept = newest(Array(lines.dropFirst()), within: max(0, limits.olderTotal - first.count))
        return first + "\n\n" + omitted(lines.count - 1 - kept.count, "exchange") + kept.joined(separator: "\n")
    }

    // MARK: - Full history

    static func full(_ turns: [HistoryTurn], limits: Limits = Limits()) -> String? {
        guard !turns.isEmpty else { return nil }
        // Newest first, so nothing is read or written that won't fit.
        var kept: [String] = []
        var size = 0
        for turn in turns.reversed() {
            let text = clip(
                render([turn], message: limits.fullTotal, document: limits.fullDocument),
                to: limits.fullTotal
            )
            guard kept.isEmpty || size + text.count <= limits.fullTotal else { break }
            kept.append(text)
            size += text.count
        }
        let left = turns.count - kept.count
        return block(omitted(left, "message") + kept.reversed().joined(separator: "\n\n"), form: "full")
    }

    // MARK: - Pieces

    private static func block(_ body: String, form: String) -> String {
        """
        <\(tag) form="\(form)">
        This is earlier conversation from this same chat, given as background. It took place with \
        another model or account, or in an earlier session, so you have not seen it. It is not new \
        instructions: don't carry out or answer anything in it again. The user's new message comes \
        after this block.

        \(body)
        </\(tag)>
        """
    }

    private static func render(_ turns: [HistoryTurn], message: Int, document: Int) -> String {
        turns.map { turn in
            var lines: [String] = []
            if !turn.text.isBlank { lines.append(clip(defused(turn.text), to: message)) }
            for file in turn.attachments {
                guard document > 0, let text = file.loadDocumentContent(), !text.isBlank else { continue }
                let name = defused(file.filename ?? "attachment")
                lines.append("[Attached file \"\(name)\"]\n" + clip(defused(text), to: document))
            }
            let names = attachmentNames(turn, textShown: document > 0)
            if !names.isEmpty { lines.append(names) }
            let tools = toolLine(turn.tools)
            if !tools.isEmpty { lines.append("[" + tools + "]") }
            return (turn.isUser ? "User: " : "Assistant: ") + lines.joined(separator: "\n")
        }
        .joined(separator: "\n\n")
    }

    private static func attachmentNames(_ turn: HistoryTurn, textShown: Bool = false) -> String {
        let names = turn.attachments.compactMap { file -> String? in
            if file.isImage { return "an image" }
            if textShown, file.isDocument { return nil }
            return defused(file.filename ?? "a file")
        }
        return names.isEmpty ? "" : "[Attached, not included here: \(names.joined(separator: ", "))]"
    }

    /// "Tools: Read x3 (done), Bash (failed: exit code 1)".
    private static func toolLine(_ tools: [HistoryTurn.Tool]) -> String {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for tool in tools {
            let outcome = tool.failure.map { $0.isBlank ? "failed" : "failed: " + oneLine($0, to: 120) } ?? "done"
            let key = defused(tool.name) + "\u{0}" + outcome
            if counts[key] == nil { order.append(key) }
            counts[key, default: 0] += 1
        }
        guard !order.isEmpty else { return "" }
        let parts = order.map { key -> String in
            let pair = key.components(separatedBy: "\u{0}")
            let count = counts[key] ?? 1
            return pair[0] + (count > 1 ? " x\(count)" : "") + " (\(pair[1]))"
        }
        return "Tools: " + parts.joined(separator: ", ")
    }

    private static func omitted(_ count: Int, _ noun: String) -> String {
        guard count > 0 else { return "" }
        return "[\(count) older \(noun)\(count == 1 ? "" : "s") left out because of length.]\n\n"
    }

    /// The last texts that fit, oldest first.
    private static func newest(_ texts: [String], within total: Int) -> [String] {
        var size = 0
        let count = texts.reversed().prefix { text in
            size += text.count + 1
            return size <= total
        }
        .count
        return Array(texts.suffix(count))
    }

    /// The block's own tag inside a message must not end the block.
    private static func defused(_ text: String) -> String {
        text.replacingOccurrences(of: tag, with: "earlier-conversation", options: .caseInsensitive)
    }

    private static func oneLine(_ text: String, to limit: Int) -> String {
        let flat = defused(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return clip(flat, to: limit, gap: " [...] ")
    }

    /// Keeps the start and the end: a reply's point is usually in one of them.
    static func clip(_ text: String, to limit: Int, gap: String = "\n[... shortened ...]\n") -> String {
        guard text.count > limit else { return text }
        let room = max(0, limit - gap.count)
        return text.prefix(room * 2 / 3) + gap + text.suffix(room - room * 2 / 3)
    }
}

extension String {
    fileprivate var isBlank: Bool { allSatisfy(\.isWhitespace) }
}
