//
//  ClaudeCodeSessionIdStore.swift
//  osaurus
//
//  The Claude Code session of each chat whose messages were all deleted, at
//  `~/.osaurus/config/claude-code-sessions.json`. A chat with no entry uses
//  its own id. Claude Code keeps the old session's file; the chat no longer
//  resumes it.
//

import Foundation

@MainActor
final class ClaudeCodeSessionIdStore {
    static let shared = ClaudeCodeSessionIdStore()

    private struct FileContents: Codable {
        var version = 1
        var chats: [String: UUID]
    }

    func sessionId(chatId: UUID) -> UUID? { load()[Self.key(chatId)] }

    /// The chat's next message starts a new session.
    func startOver(chatId: UUID) {
        var chats = load()
        chats[Self.key(chatId)] = UUID()
        save(chats)
    }

    /// Drops deleted chats' entries.
    func forget(chatIds: [UUID]) {
        let chats = load()
        let left = chats.filter { entry in !chatIds.contains { Self.key($0) == entry.key } }
        if left.count != chats.count { save(left) }
    }

    // MARK: - Disk

    private static func key(_ chatId: UUID) -> String { chatId.uuidString.lowercased() }

    private var fileURL: URL { OsaurusPaths.config().appendingPathComponent("claude-code-sessions.json") }

    private func load() -> [String: UUID] {
        guard let data = try? Data(contentsOf: fileURL) else { return [:] }
        return (try? JSONDecoder().decode(FileContents.self, from: data))?.chats ?? [:]
    }

    private func save(_ chats: [String: UUID]) {
        do {
            try FileManager.default.createDirectory(at: OsaurusPaths.config(), withIntermediateDirectories: true)
            try JSONEncoder().encode(FileContents(chats: chats)).write(to: fileURL, options: .atomic)
        } catch {
            print("[Osaurus] Failed to save claude-code-sessions.json: \(error)")
        }
    }
}
