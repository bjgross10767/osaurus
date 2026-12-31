//
//  ChatReplyPreview.swift
//  osaurus
//
//  The finished reply of a chat as a notification shows it: the first lines
//  as plain text, without thinking, tool output or Markdown marks.
//

import Foundation

enum ChatReplyPreview {
    struct Reply: Equatable, Sendable {
        /// Identifies this state of the reply.
        let key: String
        /// The reply's visible text, as written.
        let text: String
    }

    static let maxLines = 4
    static let maxLength = 220

    /// The assistant's answer to the newest user message. Nil when there is
    /// none yet.
    static func reply(in turns: [(id: UUID, role: MessageRole, content: String)]) -> Reply? {
        let start = turns.lastIndex { $0.role == .user }.map { $0 + 1 } ?? 0
        let replies = turns[start...].filter { $0.role == .assistant }
        guard let last = replies.last(where: { !$0.content.allSatisfy(\.isWhitespace) }) ?? replies.last
        else { return nil }
        return Reply(key: "\(last.id.uuidString):\(last.content.count)", text: last.content)
    }

    /// `markdown` as a few lines of plain text.
    static func plainText(_ markdown: String) -> String {
        var text = markdown
        for pattern in [
            #"(?s)<(think|thinking)>.*?(</\1>|\z)"#,
            #"(?s)<!--.*?-->"#,
            // Fenced blocks: code and pasted output don't read in a banner.
            #"(?ms)^[ \t]*(```|~~~).*?(^[ \t]*\1[ \t]*$|\z)"#,
        ] {
            text = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        var lines: [String] = []
        var length = 0
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = plainLine(String(raw))
            guard !line.isEmpty else { continue }
            lines.append(line)
            length += line.count
            if lines.count == maxLines || length >= maxLength { break }
        }
        let joined = lines.joined(separator: "\n")
        return joined.count > maxLength ? joined.prefix(maxLength - 1) + "…" : joined
    }

    private static func plainLine(_ raw: String) -> String {
        var line = raw.trimmingCharacters(in: .whitespaces)
        // Rules and table dividers.
        if line.range(of: #"^[-*_=|:\s]{3,}$"#, options: .regularExpression) != nil { return "" }
        // Heading, quote and list marks.
        line = line.replacingOccurrences(
            of: #"^(>\s*)*(#{1,6}\s+|[-*+]\s+(\[[ xX]\]\s+)?)?"#,
            with: "",
            options: .regularExpression
        )
        // Images keep their description.
        line = line.replacingOccurrences(of: #"!\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        if line.hasPrefix("|") {
            line = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: ", ")
        }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let parsed = try? AttributedString(markdown: line, options: options) {
            line = String(parsed.characters)
        }
        return line.trimmingCharacters(in: .whitespaces)
    }
}
