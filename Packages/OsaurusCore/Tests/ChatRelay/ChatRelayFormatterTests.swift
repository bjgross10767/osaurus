// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Chat relay formatter")
struct ChatRelayFormatterTests {
    let fromId = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    let toId = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    let msgId = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
    let replyToId = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!

    @Test func rendersNewMessage() {
        let m = ChatRelayMessage(
            id: msgId,
            fromChatId: fromId,
            fromTitle: "Planner",
            toChatId: toId,
            body: "Hello there"
        )
        let expected = [
            "📨 Message from \"Planner\" (chat id 11111111-1111-1111-1111-111111111111, message id 33333333-3333-3333-3333-333333333333):",
            "",
            "Hello there",
            "",
            "---",
            "A reply is required. Answer with chat_send using to: \"11111111-1111-1111-1111-111111111111\" "
                + "and in_reply_to: \"33333333-3333-3333-3333-333333333333\". If you will answer later "
                + "(for example after background work), call chat_hold with message_id: "
                + "\"33333333-3333-3333-3333-333333333333\" first, then reply when ready. "
                + "If you have nothing to add, send a short acknowledgement.",
        ].joined(separator: "\n")
        #expect(ChatRelayFormatter.render(m) == expected)
    }

    @Test func rendersANewMessageAboutAnother() {
        let m = ChatRelayMessage(
            id: msgId,
            fromChatId: fromId,
            fromTitle: "Planner",
            toChatId: toId,
            body: "Seen it.",
            regarding: replyToId
        )
        let heading =
            "📨 Message from \"Planner\" (chat id 11111111-1111-1111-1111-111111111111, message id "
            + "33333333-3333-3333-3333-333333333333) about your message 44444444-4444-4444-4444-444444444444 "
            + "(a new message, not the reply to it):"
        let rendered = ChatRelayFormatter.render(m, regardsReceiversMessage: true)
        #expect(rendered.hasPrefix(heading + "\n\nSeen it.\n\n---\nA reply is required."))
        #expect(rendered.contains("in_reply_to: \"33333333-3333-3333-3333-333333333333\""))
        #expect(
            ChatRelayFormatter.render(m).contains(
                "about message 44444444-4444-4444-4444-444444444444 (a new message"
            )
        )
    }

    @Test func rendersANewMessageThatNeedsNoReply() {
        let m = ChatRelayMessage(
            id: msgId,
            fromChatId: fromId,
            fromTitle: "Planner",
            toChatId: toId,
            body: "Build finished.",
            replyNeeded: false
        )
        let expected = [
            "📨 Message from \"Planner\" (chat id 11111111-1111-1111-1111-111111111111, message id 33333333-3333-3333-3333-333333333333):",
            "",
            "Build finished.",
            "",
            "---",
            "No reply needed. If you want to answer anyway, use chat_send with to: "
                + "\"11111111-1111-1111-1111-111111111111\" and in_reply_to: \"33333333-3333-3333-3333-333333333333\".",
        ].joined(separator: "\n")
        #expect(ChatRelayFormatter.render(m) == expected)
        #expect(!m.requiresReply)
    }

    @Test func rendersReplyWithContent() {
        let m = ChatRelayMessage(
            id: msgId,
            fromChatId: fromId,
            fromTitle: "Planner",
            toChatId: toId,
            body: "Done.",
            inReplyTo: replyToId
        )
        let expected = [
            "📨 Reply from \"Planner\" (chat id 11111111-1111-1111-1111-111111111111, message id \(msgId.uuidString.lowercased())) to your message 44444444-4444-4444-4444-444444444444:",
            "",
            "Done.",
            "",
            "---",
            "No reply needed.",
        ].joined(separator: "\n")
        #expect(ChatRelayFormatter.render(m) == expected)
    }

    @Test func rendersAutoAck() {
        let m = ChatRelayMessage(
            id: msgId,
            fromChatId: fromId,
            fromTitle: "Planner",
            toChatId: toId,
            body: "ignored",
            inReplyTo: replyToId,
            isAutoAck: true
        )
        let expected =
            "📨 \"Planner\" received your message 44444444-4444-4444-4444-444444444444 (automatic acknowledgement). No reply needed."
        #expect(ChatRelayFormatter.render(m) == expected)
    }

    @Test func validatedBodyTrims() throws {
        #expect(try ChatRelayFormatter.validatedBody("  \n hi there \t\n") == "hi there")
    }

    @Test func validatedBodyRejectsEmpty() {
        #expect(throws: ChatRelayError.emptyBody) { try ChatRelayFormatter.validatedBody("") }
        #expect(throws: ChatRelayError.emptyBody) { try ChatRelayFormatter.validatedBody(" \n\t ") }
    }

    @Test func validatedBodyLimit() throws {
        let ok = String(repeating: "a", count: 8000)
        #expect(try ChatRelayFormatter.validatedBody(ok) == ok)
        let tooLong = String(repeating: "a", count: 8001)
        #expect(throws: ChatRelayError.bodyTooLong(count: 8001, limit: 8000)) {
            try ChatRelayFormatter.validatedBody(tooLong)
        }
    }

    @Test func displayTitleCleansUp() {
        #expect(ChatRelayFormatter.displayTitle("a\nb\r\nc\td") == "a b c d")
        #expect(ChatRelayFormatter.displayTitle("say \"hi\"") == "say hi")
        #expect(ChatRelayFormatter.displayTitle("a    b   c") == "a b c")
        #expect(ChatRelayFormatter.displayTitle("  padded  ") == "padded")
    }

    @Test func displayTitleTruncates() {
        let title = String(repeating: "x", count: 100)
        let out = ChatRelayFormatter.displayTitle(title)
        #expect(out.count == 80)
        #expect(out.hasSuffix("…"))
        #expect(out == String(repeating: "x", count: 79) + "…")
    }

    @Test func displayTitleEmptyBecomesUntitled() {
        #expect(ChatRelayFormatter.displayTitle("  ") == "Untitled chat")
        #expect(ChatRelayFormatter.displayTitle("\"\"") == "Untitled chat")
    }

    @Test func requiresReply() {
        let a = ChatRelayMessage(fromChatId: fromId, fromTitle: "A", toChatId: toId, body: "x")
        let b = ChatRelayMessage(fromChatId: fromId, fromTitle: "A", toChatId: toId, body: "x", inReplyTo: replyToId)
        #expect(a.requiresReply)
        #expect(!b.requiresReply)
    }

    @Test func codableRoundTrip() throws {
        let m = ChatRelayMessage(
            id: msgId,
            fromChatId: fromId,
            fromTitle: "A",
            toChatId: toId,
            body: "x",
            inReplyTo: replyToId,
            isAutoAck: true,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let data = try JSONEncoder().encode(m)
        let back = try JSONDecoder().decode(ChatRelayMessage.self, from: data)
        #expect(back == m)
    }

    @Test func rendersWorkingOnItNote() {
        let m = ChatRelayMessage(
            id: msgId,
            fromChatId: fromId,
            fromTitle: "Planner",
            toChatId: toId,
            body: "",
            inReplyTo: replyToId,
            notice: .working(note: "Waiting on the build.")
        )
        #expect(
            ChatRelayFormatter.render(m)
                == "📨 \"Planner\" is working on your message 44444444-4444-4444-4444-444444444444 "
                + "and will reply later. Note: Waiting on the build. No reply needed."
        )
    }

    @Test func rendersWorkingOnItNoteWithoutANote() {
        let m = ChatRelayMessage(
            id: msgId,
            fromChatId: fromId,
            fromTitle: "Planner",
            toChatId: toId,
            body: "",
            inReplyTo: replyToId,
            notice: .working(note: nil)
        )
        #expect(
            ChatRelayFormatter.render(m)
                == "📨 \"Planner\" is working on your message 44444444-4444-4444-4444-444444444444 "
                + "and will reply later. No reply needed."
        )
    }

    @Test func rendersHoldExpiredAcknowledgement() {
        let m = ChatRelayMessage(
            id: msgId,
            fromChatId: fromId,
            fromTitle: "Planner",
            toChatId: toId,
            body: "",
            inReplyTo: replyToId,
            isAutoAck: true,
            notice: .holdExpired
        )
        #expect(
            ChatRelayFormatter.render(m)
                == "📨 \"Planner\" did not reply to your message 44444444-4444-4444-4444-444444444444 "
                + "within 24 hours (automatic acknowledgement). No reply needed."
        )
    }

    @Test func codableRoundTripWithHoldAndNotice() throws {
        let held = ChatRelayMessage(
            id: msgId,
            fromChatId: fromId,
            fromTitle: "A",
            toChatId: toId,
            body: "x",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            hold: ChatRelayHold(
                heldAt: Date(timeIntervalSince1970: 1_700_000_100),
                note: "soon",
                deadline: Date(timeIntervalSince1970: 1_700_086_500)
            )
        )
        let notice = ChatRelayMessage(
            fromChatId: fromId,
            fromTitle: "A",
            toChatId: toId,
            body: "",
            inReplyTo: msgId,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            notice: .working(note: nil)
        )
        for m in [held, notice] {
            let back = try JSONDecoder().decode(ChatRelayMessage.self, from: JSONEncoder().encode(m))
            #expect(back == m)
        }
    }
}
