//
//  ChatSessionSidebarPinnedOrderTests.swift
//  osaurusTests
//
//  The Pinned group keeps the order the user dragged it to: chats pinned
//  since land on top, ids that are no longer pinned drop out, and a move
//  only reorders what is already listed.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite
struct ChatSessionSidebarPinnedOrderTests {
    private struct Chat: Identifiable { let id: UUID }

    private let a = UUID(), b = UUID(), c = UUID(), d = UUID()

    private func chats(_ ids: [UUID]) -> [Chat] { ids.map { Chat(id: $0) } }

    @Test("the saved order is applied")
    func savedOrderApplied() {
        let ordered = ChatSessionSidebar.pinnedOrdered(chats([a, b, c]), saved: [c, a, b])
        #expect(ordered.map(\.id) == [c, a, b])
    }

    @Test("chats pinned since come first, newest first, then the saved ones")
    func newPinsOnTop() {
        let ordered = ChatSessionSidebar.pinnedOrdered(chats([d, a, b, c]), saved: [c, b])
        #expect(ordered.map(\.id) == [d, a, c, b])
    }

    @Test("saved ids that are no longer pinned are dropped; no saved order keeps newest first")
    func staleIdsDropped() {
        #expect(ChatSessionSidebar.pinnedOrdered(chats([a, b]), saved: [d, b, c, a]).map(\.id) == [b, a])
        #expect(ChatSessionSidebar.pinnedOrdered(chats([a, b, c]), saved: []).map(\.id) == [a, b, c])
        #expect(ChatSessionSidebar.pinnedOrdered(chats([]), saved: [a]).isEmpty)
    }

    @Test("move up and down step one place and stop at the ends")
    func moveUpDown() {
        #expect(ChatSessionSidebar.pinnedMoving([a, b, c], id: b, by: -1) == [b, a, c])
        #expect(ChatSessionSidebar.pinnedMoving([a, b, c], id: b, by: 1) == [a, c, b])
        #expect(ChatSessionSidebar.pinnedMoving([a, b, c], id: a, by: -1) == [a, b, c])
        #expect(ChatSessionSidebar.pinnedMoving([a, b, c], id: c, by: 1) == [a, b, c])
        #expect(ChatSessionSidebar.pinnedMoving([a, b, c], id: d, by: 1) == [a, b, c])
    }

    @Test("a drag lands the chat at the target's index, up or down")
    func dragMoveToIndex() {
        #expect(ChatSessionSidebar.pinnedMoving([a, b, c, d], id: d, to: 0) == [d, a, b, c])
        #expect(ChatSessionSidebar.pinnedMoving([a, b, c, d], id: a, to: 2) == [b, c, a, d])
        #expect(ChatSessionSidebar.pinnedMoving([a, b, c, d], id: a, to: 99) == [b, c, d, a])
        #expect(ChatSessionSidebar.pinnedMoving([a, b, c, d], id: b, to: 1) == [a, b, c, d])
        #expect(ChatSessionSidebar.pinnedMoving([a, b], id: c, to: 0) == [a, b])
    }

    @Test("the stored order round-trips, ignoring junk and repeats")
    func storageRoundTrip() {
        let text = ChatSessionSidebar.encodeOrderedIds([c, a, b, a])
        #expect(ChatSessionSidebar.decodeOrderedIds(text) == [c, a, b])
        #expect(ChatSessionSidebar.decodeOrderedIds("") == [])
        #expect(ChatSessionSidebar.decodeOrderedIds("junk,\(b.uuidString)") == [b])
    }

    @Test("only a pinned-row payload is taken for a drag")
    func dragPayload() {
        #expect(ChatSessionSidebar.pinnedDragId(from: ChatSessionSidebar.pinnedDragPrefix + a.uuidString) == a)
        #expect(ChatSessionSidebar.pinnedDragId(from: a.uuidString) == nil)
        #expect(ChatSessionSidebar.pinnedDragId(from: "hello") == nil)
    }
}
