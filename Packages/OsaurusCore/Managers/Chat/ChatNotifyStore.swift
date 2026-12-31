//
//  ChatNotifyStore.swift
//  osaurus
//
//  The chats flagged "Notify Me About This Chat", and which of them have a
//  reply the user hasn't seen. Local to this Mac: a small JSON file beside
//  the chat history, written through the at-rest encryption policy. The flag
//  is not part of the chat's saved data, so it never reaches Sync and older
//  versions of the app never see it.
//

import Combine
import Foundation
import os

@MainActor
final class ChatNotifyStore: ObservableObject {
    static let shared = ChatNotifyStore(
        url: OsaurusPaths.chatHistory().appendingPathComponent("chat-notify.json")
    )

    struct Entry: Codable, Equatable, Sendable {
        var unread = false
        /// The newest reply already accounted for (`ChatReplyPreview.Reply.key`),
        /// so the same reply never notifies twice.
        var seenReply: String?
    }

    /// Keys are lowercased chat ids, so the file reads as a plain object.
    private struct Snapshot: Codable {
        var chats: [String: Entry] = [:]
    }

    private static let log = Logger(subsystem: "ai.osaurus", category: "chat.status")

    /// The flagged chats. A chat that isn't flagged has no entry.
    @Published private(set) var chats: [UUID: Entry] = [:]

    private let url: URL?
    /// False until `restore` read the file; saves wait for it so an early
    /// change can't overwrite the saved flags.
    private var restored: Bool

    /// A nil `url` keeps the flags in memory only.
    init(url: URL?) {
        self.url = url
        restored = url == nil
    }

    func isFlagged(_ id: UUID) -> Bool { chats[id] != nil }
    func isUnread(_ id: UUID) -> Bool { chats[id]?.unread == true }
    var unreadIds: Set<UUID> { Set(chats.filter(\.value.unread).keys) }

    /// `seenReply` is the reply already there when the chat is flagged.
    func setFlagged(_ flagged: Bool, for id: UUID, seenReply: String? = nil) {
        guard flagged != isFlagged(id) else { return }
        chats[id] = flagged ? Entry(seenReply: seenReply) : nil
        persist()
    }

    /// Records a finished reply in a flagged chat. False when the chat isn't
    /// flagged or the reply was already accounted for.
    func noteReply(_ key: String, in id: UUID, unread: Bool) -> Bool {
        guard var entry = chats[id], entry.seenReply != key else { return false }
        entry.seenReply = key
        entry.unread = unread
        chats[id] = entry
        persist()
        return true
    }

    /// A reply that is not to be notified (the user stopped it).
    func noteSeen(_ key: String, in id: UUID) {
        guard var entry = chats[id], entry.seenReply != key else { return }
        entry.seenReply = key
        chats[id] = entry
        persist()
    }

    func markRead(_ id: UUID) {
        guard isUnread(id) else { return }
        chats[id]?.unread = false
        persist()
    }

    /// Deleted chats.
    func forget(chatIds: some Sequence<UUID>) {
        let known = chatIds.filter(isFlagged)
        guard !known.isEmpty else { return }
        for id in known { chats[id] = nil }
        persist()
    }

    /// Reads the saved flags once storage is available, keeping any set
    /// meanwhile.
    func restore() {
        guard !restored, let url else { return }
        restored = true
        if let data = try? EncryptedFileStore.readPolicyAware(plaintextURL: url),
            let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data)
        {
            var merged = chats
            for (key, entry) in snapshot.chats {
                if let id = UUID(uuidString: key), merged[id] == nil { merged[id] = entry }
            }
            chats = merged
        }
        persist()
    }

    private func persist() {
        guard restored, let url else { return }
        do {
            if chats.isEmpty {
                EncryptedFileStore.removeTwins(forPlaintextURL: url)
                return
            }
            let snapshot = Snapshot(
                chats: Dictionary(uniqueKeysWithValues: chats.map { ($0.key.uuidString.lowercased(), $0.value) })
            )
            try EncryptedFileStore.writePolicyAware(JSONEncoder().encode(snapshot), toPlaintextURL: url)
        } catch {
            Self.log.error("notify flags save failed: \(String(describing: error), privacy: .public)")
        }
    }
}
