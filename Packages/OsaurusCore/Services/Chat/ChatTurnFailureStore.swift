//
//  ChatTurnFailureStore.swift
//  osaurus
//
//  Disk copy of the chats flagged "failed, needs your attention", so the
//  red X survives a relaunch until the user opens the chat. One small JSON
//  file beside the chat history, written through the at-rest encryption
//  policy like the other chat-history side files.
//

import Foundation
import os

actor ChatTurnFailureStore {
    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "chat.status")

    /// Keys are lowercased chat ids, so the file reads as a plain object.
    struct Snapshot: Codable, Equatable, Sendable {
        var failures: [String: ChatTurnFailure] = [:]
    }

    static let shared = ChatTurnFailureStore(
        url: OsaurusPaths.chatHistory().appendingPathComponent("chat-status.json")
    )

    nonisolated let url: URL

    init(url: URL) {
        self.url = url
    }

    /// Reads the saved failures. Synchronous and small; an unreadable or
    /// missing file is an empty map.
    nonisolated func load() -> [UUID: ChatTurnFailure] {
        guard let data = try? EncryptedFileStore.readPolicyAware(plaintextURL: url),
            let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data)
        else { return [:] }
        var failures: [UUID: ChatTurnFailure] = [:]
        for (key, failure) in snapshot.failures {
            if let id = UUID(uuidString: key) { failures[id] = failure }
        }
        return failures
    }

    /// Replaces the file with `failures` (removes it when empty). Callers
    /// order their saves; `SessionActivityMonitor` chains them.
    func save(_ failures: [UUID: ChatTurnFailure]) {
        do {
            if failures.isEmpty {
                EncryptedFileStore.removeTwins(forPlaintextURL: url)
                return
            }
            try EncryptedFileStore.writePolicyAware(
                JSONEncoder().encode(
                    Snapshot(
                        failures: Dictionary(
                            uniqueKeysWithValues: failures.map { ($0.key.uuidString.lowercased(), $0.value) }
                        )
                    )
                ),
                toPlaintextURL: url
            )
        } catch {
            Self.log.error("save failed: \(String(describing: error), privacy: .public)")
        }
    }
}
