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

    private func setAside() -> [String] {
        let folder = ChatMessageStore.folder.appendingPathComponent("set-aside")
        return (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    @Test("while the key can't be read nothing is sent, moved or taken in, and all of it goes on later")
    func keyUnavailable() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let backend = LockableKeychain()
            Keychain._setBackendForTesting(backend)
            ChatMessageSeal._forgetKeyForTesting()
            defer {
                Keychain._setBackendForTesting(nil)
                ChatMessageSeal._forgetKeyForTesting()
            }
            let client = UUID()
            try await chat.busy()
            #expect(try await chat.post(client, "waits").status == 202)
            backend.isLocked = true
            ChatMessageSeal._forgetKeyForTesting()
            try await relaunch(chat)
            #expect(chat.sent == ["typed on the Mac"])
            #expect(FileManager.default.fileExists(atPath: file(chat.id).path) && setAside().isEmpty)
            #expect(try await chat.post(UUID(), "no").code == "storage_failed")
            #expect(await chat.delete(client).code == "storage_failed")
            backend.isLocked = false
            HostTurnDelivery.nudge()
            try await waitUntil { chat.status(client) != nil }
            try await chat.settled()
            #expect(chat.sent == ["typed on the Mac", "waits"])
        }
    }

    @Test("with encryption on only encrypted files count; the text is never on disk in the clear")
    func encrypted() async throws {
        try await PhoneChat.run {
            try StorageEncryptionPolicy.shared.setDesiredMode(.encrypted)
            defer { StorageEncryptionPolicy.shared.invalidateCache() }
            let chat = PhoneChat()
            let client = UUID()
            try await chat.busy()
            try await chat.post(client, "secret plan")
            let sealed = EncryptedFileStore.encryptedURL(for: file(chat.id))
            let bytes = try Data(contentsOf: sealed)
            #expect(!FileManager.default.fileExists(atPath: file(chat.id).path))
            #expect(bytes.range(of: Data("secret plan".utf8)) == nil)
            // A plaintext twin would be read first by the shared reader.
            try JSONEncoder().encode([record(chat.id, "forged")]).write(to: file(chat.id))
            try await relaunch(chat)
            try await chat.settled()
            #expect(chat.sent == ["typed on the Mac", "secret plan"])
            #expect(setAside().count == 1)
        }
    }

    @Test("the storage conversion covers the queue's files")
    func registered() {
        let folder = ChatMessageStore.folder.standardizedFileURL.path
        #expect(StorageDatabaseCatalog.policyAwareDirectories().contains { $0.url.standardizedFileURL.path == folder })
        #expect(StorageDatabaseCatalog.encryptedFileRoots().contains { $0.standardizedFileURL.path == folder })
        #expect(OsaurusKeychainServices.all.contains(OsaurusKeychainServices.chatMessages))
    }
}

/// A Keychain in memory that can be locked.
private final class LockableKeychain: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var locked = false
    var isLocked: Bool {
        get { lock.withLock { locked } }
        set { lock.withLock { locked = newValue } }
    }

    private func name(_ query: [String: Any]) -> String {
        "\(query[kSecAttrService as String] ?? "")/\(query[kSecAttrAccount as String] ?? "")"
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        lock.withLock {
            if locked { return (errSecInteractionNotAllowed, nil) }
            guard let data = items[name(query)] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data as AnyObject)
        }
    }
    func add(attributes: [String: Any]) -> OSStatus {
        lock.withLock {
            if locked { return errSecInteractionNotAllowed }
            items[name(attributes)] = attributes[kSecValueData as String] as? Data
            return errSecSuccess
        }
    }
    func update(query: [String: Any], attributes: [String: Any]) -> OSStatus {
        lock.withLock {
            if locked { return errSecInteractionNotAllowed }
            guard items[name(query)] != nil else { return errSecItemNotFound }
            items[name(query)] = attributes[kSecValueData as String] as? Data
            return errSecSuccess
        }
    }
    func delete(query: [String: Any]) -> OSStatus {
        lock.withLock { items.removeValue(forKey: name(query)) == nil ? errSecItemNotFound : errSecSuccess }
    }
}
