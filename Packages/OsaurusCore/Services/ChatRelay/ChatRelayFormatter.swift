// Copyright © 2026 osaurus.

import Foundation

public enum ChatRelayError: Error, Equatable, Sendable {
    case emptyBody
    case bodyTooLong(count: Int, limit: Int)
}

public enum ChatRelayFormatter {
    public static let maxBodyLength = 8000
    public static let maxTitleLength = 80
    /// Longest note `chat_hold` passes on to the sender.
    public static let maxHoldNoteLength = 500

    /// Trims whitespace/newlines; throws .emptyBody if empty, .bodyTooLong if
    /// the trimmed body has more than maxBodyLength Characters. Returns the trimmed body.
    public static func validatedBody(_ body: String) throws -> String {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { throw ChatRelayError.emptyBody }
        if trimmed.count > maxBodyLength {
            throw ChatRelayError.bodyTooLong(count: trimmed.count, limit: maxBodyLength)
        }
        return trimmed
    }

    /// Title for display in a label: newlines, carriage returns and tabs become
    /// single spaces, double quotes are removed, runs of spaces collapse to
    /// one, result trimmed; if longer than maxTitleLength Characters, cut to
    /// maxTitleLength - 1 Characters and append "…". Empty result becomes "Untitled chat".
    public static func displayTitle(_ title: String) -> String {
        var s = ""
        s.reserveCapacity(title.count)
        for ch in title {
            if ch == "\"" { continue }
            if ch == "\n" || ch == "\r" || ch == "\t" || ch == "\r\n" {
                s.append(" ")
            } else {
                s.append(ch)
            }
        }
        var collapsed = ""
        var lastWasSpace = false
        for ch in s {
            if ch == " " {
                if lastWasSpace { continue }
                lastWasSpace = true
            } else {
                lastWasSpace = false
            }
            collapsed.append(ch)
        }
        var result = collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isEmpty { return "Untitled chat" }
        if result.count > maxTitleLength {
            result = String(result.prefix(maxTitleLength - 1)) + "…"
        }
        return result
    }

    /// The turn that carries `texts`, rendered messages in the order they were
    /// sent. Each keeps its header and reply instructions, word for word.
    public static func turnText(_ texts: [String]) -> String {
        guard texts.count > 1 else { return texts.first ?? "" }
        let lead = "\(texts.count) messages from other chats, in the order they were sent. Handle each one on its own."
        return ([lead] + texts).joined(separator: "\n\n")
    }

    /// The text delivered into the receiving chat. `regardsReceiversMessage`:
    /// the message a new message is about (`regarding`) was sent by the
    /// receiver, so it reads "your message".
    public static func render(_ message: ChatRelayMessage, regardsReceiversMessage: Bool = false) -> String {
        let t = displayTitle(message.fromTitle)
        let f = message.fromChatId.uuidString.lowercased()
        let m = message.id.uuidString.lowercased()
        let r = message.inReplyTo?.uuidString.lowercased()

        switch message.notice {
        case .working(let note):
            let said = note.map { " Note: \($0)" } ?? ""
            return "📨 \"\(t)\" is working on your message \(r ?? m) and will reply later.\(said) No reply needed."
        case .holdExpired:
            return "📨 \"\(t)\" did not reply to your message \(r ?? m) within 24 hours "
                + "(automatic acknowledgement). No reply needed."
        case .undeliverable:
            let why =
                message.failedAttempts.map {
                    "\($0) tries failed because that chat could not start its reply. It got no reply and will not "
                        + "be tried again. Tell the person, and send it again only if they ask."
                } ?? "that chat was deleted or its agent is no longer on this Mac. No reply will come."
            let heading = "📨 Your message \(r ?? m) to \"\(t)\" (chat id \(f)) could not be delivered: \(why)"
            guard !message.body.isEmpty else { return heading }
            return [
                heading, "", "Your message was:", "", message.body, "", "---", "Returned message (notice id \(m)).",
            ]
            .joined(separator: "\n")
        case nil:
            break
        }
        if message.isAutoAck {
            return "📨 \"\(t)\" received your message \(r ?? m) (automatic acknowledgement). No reply needed."
        }
        if let r {
            return [
                "📨 Reply from \"\(t)\" (chat id \(f), message id \(m)) to your message \(r):",
                "",
                message.body,
                "",
                "---",
                "No reply needed.",
            ].joined(separator: "\n")
        }
        var heading = "📨 Message from \"\(t)\" (chat id \(f), message id \(m))"
        if let about = message.regarding?.uuidString.lowercased() {
            heading += regardsReceiversMessage ? " about your message \(about)" : " about message \(about)"
            heading += " (a new message, not the reply to it)"
        }
        guard message.replyNeeded else {
            return [
                heading + ":",
                "",
                message.body,
                "",
                "---",
                "No reply needed. If you want to answer anyway, use chat_send with to: \"\(f)\" and "
                    + "in_reply_to: \"\(m)\".",
            ].joined(separator: "\n")
        }
        return [
            heading + ":",
            "",
            message.body,
            "",
            "---",
            "A reply is required. Answer with chat_send using to: \"\(f)\" and in_reply_to: \"\(m)\". "
                + "If you will answer later (for example after background work), call chat_hold with "
                + "message_id: \"\(m)\" first, then reply when ready. "
                + "If you have nothing to add, send a short acknowledgement.",
        ].joined(separator: "\n")
    }
}
