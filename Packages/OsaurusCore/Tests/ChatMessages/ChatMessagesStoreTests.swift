// Copyright © 2026 osaurus.

import Foundation
import Security
import Testing

@testable import OsaurusCore

/// What the queue does with files it can't trust or read.
@MainActor
@Suite("ChatMessages files", .serialized)
struct ChatMessagesStoreTests {
    private func file(_ chat: UUID) -> URL {
        ChatMessageStore.folder.appendingPathComponent("\(chat.uuidString).json")
    }

    private func record(_ chat: UUID, _ text: String) -> ChatMessageRecord {
        let client = UUID()
        return ChatMessageRecord(
            clientId: client,
            id: ChatMessageRecord.messageId(chatId: chat, clientId: client),
            sequence: 1,
            digest: "",
            text: text,
            createdAt: Date()
        )
    }

    /// Relaunches and gives a message that would be sent the time to go.
    private func relaunch(_ chat: PhoneChat) async throws {
        chat.replies.endAll()
        await chat.relaunch()
        try await Task.sleep(for: .milliseconds(400))
    }

    @Test("a message written by anything but this app is never sent")
    func forged() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try FileManager.default.createDirectory(at: ChatMessageStore.folder, withIntermediateDirectories: true)
            try JSONEncoder().encode([record(chat.id, "forged")]).write(to: file(chat.id))
            try await relaunch(chat)
            #expect(chat.sent.isEmpty)
            #expect(ChatMessageQueue.shared.currentMessages(in: chat.id).isEmpty)
            // The queue works on.
            try await chat.post(UUID(), "real")
            try await chat.settled()
            #expect(chat.sent == ["real"])
        }
    }

    @Test("a changed message, or one moved to another chat, is never sent")
    func tampered() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            try await chat.post(UUID(), "pay Alice")
            let genuine = try Data(contentsOf: file(chat.id))
            let other = PhoneChat()
            try genuine.write(to: file(other.id))
            let changed = String(decoding: genuine, as: UTF8.self).replacingOccurrences(of: "Alice", with: "Mallo")
            #expect(Data(changed.utf8) != genuine)
            try Data(changed.utf8).write(to: file(chat.id))
            other.replies.endAll()
            chat.replies.endAll()
            chat.session.stop()
            try await relaunch(chat)
            #expect(chat.sent == ["typed on the Mac"])
            #expect(other.sent.isEmpty)
        }
    }
}
