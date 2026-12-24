//
//  ChatMessageStore.swift
//  osaurus
//
//  The phone's messages on disk: one JSON file per chat in
//  `chat-history/messages/`, and one more per message with attachments until
//  its turn is saved. The folder is 0700 and the files 0600; they are
//  encrypted when at-rest encryption is on. A save returns once the bytes
//  are on the disk itself, since the phone forgets a message it was told is
//  accepted.
//

import Foundation
import os

final class ChatMessageStore: Sendable {
    static let shared = ChatMessageStore()

    private static let log = Logger(subsystem: "ai.osaurus", category: "chat.messages")

    static var folder: URL { OsaurusPaths.chatHistory().appendingPathComponent("messages", isDirectory: true) }

    private struct Pending {
        var records: [ChatMessageRecord]
        var waiters: [CheckedContinuation<Void, any Error>] = []
    }

    private let queue = DispatchQueue(label: "ai.osaurus.chat-messages.write", qos: .userInitiated)
    /// The newest state of each chat not written yet, by file. States handed
    /// over while one is being written share the next write.
    private let pending = OSAllocatedUnfairLock<[URL: Pending]>(initialState: [:])
    #if DEBUG
        /// Makes saves fail, as a full disk does.
        let failsForTesting = OSAllocatedUnfairLock(initialState: false)
    #endif

    private static func chatFile(_ chat: UUID) -> URL {
        folder.appendingPathComponent("\(chat.uuidString).json")
    }

    private static func attachmentsFile(_ message: UUID) -> URL {
        folder.appendingPathComponent("\(message.uuidString).files")
    }

    // MARK: - Chats

    /// Writes the chat's messages; returns when they (or a newer state) are
    /// on disk. Called in order on the main actor.
    @MainActor
    func save(_ records: [ChatMessageRecord], chat: UUID) async throws {
        let url = Self.chatFile(chat)
        try await withCheckedThrowingContinuation { continuation in
            hand(records, to: url, waiter: continuation)
        }
    }

    /// `save` for a change nobody waits on.
    @MainActor
    func saveSoon(_ records: [ChatMessageRecord], chat: UUID) {
        hand(records, to: Self.chatFile(chat), waiter: nil)
    }

    private func hand(_ records: [ChatMessageRecord], to url: URL, waiter: CheckedContinuation<Void, any Error>?) {
        pending.withLock { pending in
            pending[url, default: Pending(records: records)].records = records
            if let waiter { pending[url]?.waiters.append(waiter) }
        }
        queue.async { [self] in write(url) }
    }

    private func write(_ url: URL) {
        guard let job = pending.withLock({ $0.removeValue(forKey: url) }) else { return }
        let result = Result {
            if job.records.isEmpty {
                EncryptedFileStore.removeTwins(forPlaintextURL: url)
            } else {
                try writeDurably(JSONEncoder().encode(job.records), to: url)
            }
        }
        if case .failure(let error) = result {
            // The error names a file, never its contents.
            Self.log.error("save failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
        }
        for waiter in job.waiters { waiter.resume(with: result) }
    }

    /// Everything saved, by chat. Attachment files no waiting message owns
    /// (left by a crash between two writes) are removed.
    func load() async -> [UUID: [ChatMessageRecord]] {
        let folder = Self.folder
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: Self.read(folder)) }
        }
    }

    private static func read(_ folder: URL) -> [UUID: [ChatMessageRecord]] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var chats: [UUID: [ChatMessageRecord]] = [:]
        var unreadable = false
        for name in Set(names.map { $0.hasSuffix(".osec") ? String($0.dropLast(5)) : $0 }) where name.hasSuffix(".json")
        {
            guard let chat = UUID(uuidString: String(name.dropLast(5))) else { continue }
            let url = folder.appendingPathComponent(name)
            do {
                chats[chat] = try JSONDecoder().decode(
                    [ChatMessageRecord].self,
                    from: EncryptedFileStore.readPolicyAware(plaintextURL: url)
                )
            } catch {
                log.error("saved messages of \(chat, privacy: .public) are unreadable; set aside")
                setAside(url)
                unreadable = true
            }
        }
        guard !unreadable else { return chats }
        let owned = Set(chats.values.joined().filter { $0.fileBytes > 0 }.map(\.id))
        for name in names where name.contains(".files") || name.hasSuffix(".tmp") {
            let id = name.split(separator: ".").first.flatMap { UUID(uuidString: String($0)) }
            if name.hasSuffix(".tmp") || !(id.map(owned.contains) ?? false) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
        return chats
    }

    /// Moves a file that can't be read out of the way of the next save.
    private static func setAside(_ url: URL) {
        guard let file = EncryptedFileStore.existingTwin(forPlaintextURL: url) else { return }
        let name = "unreadable-\(HostContinuationInbox.nowMs())-\(file.lastPathComponent)"
        try? FileManager.default.moveItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent(name))
    }

    // MARK: - Attachments

    static func encode(_ attachments: [Attachment]) throws -> Data { try JSONEncoder().encode(attachments) }

    func saveAttachments(_ data: Data, message: UUID) async throws {
        let url = Self.attachmentsFile(message)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in continuation.resume(with: Result { try writeDurably(data, to: url) }) }
        }
    }

    /// Nil when the file is gone or can't be read.
    func loadAttachments(message: UUID) async -> [Attachment]? {
        let url = Self.attachmentsFile(message)
        return await withCheckedContinuation { continuation in
            queue.async {
                let data = try? EncryptedFileStore.readPolicyAware(plaintextURL: url)
                continuation.resume(returning: data.flatMap { try? JSONDecoder().decode([Attachment].self, from: $0) })
            }
        }
    }

    func removeAttachments(message: UUID) {
        let url = Self.attachmentsFile(message)
        queue.async { EncryptedFileStore.removeTwins(forPlaintextURL: url) }
    }

    // MARK: - Files

    /// Blocks until every save handed over is on disk, or `timeout` passes.
    func flushSync(timeout: TimeInterval = 2) {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    /// Replaces `url` (its encrypted twin when encryption is on) in one step:
    /// a crash leaves the old file or the new one, whole.
    private func writeDurably(_ data: Data, to url: URL) throws {
        #if DEBUG
            if failsForTesting.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
        #endif
        let manager = FileManager.default
        let folder = url.deletingLastPathComponent()
        if !manager.fileExists(atPath: folder.path) {
            try manager.createDirectory(
                at: folder,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let encrypts = StorageEncryptionPolicy.shared.isEncryptionEnabled
        let target = encrypts ? EncryptedFileStore.encryptedURL(for: url) : url
        let draft = folder.appendingPathComponent("\(UUID().uuidString).tmp")
        defer { try? manager.removeItem(at: draft) }
        guard manager.createFile(atPath: draft.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if encrypts {
            try EncryptedFileStore.write(data, to: draft)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: draft.path)
        }
        let handle = try FileHandle(forWritingTo: draft)
        do {
            if !encrypts { try handle.write(contentsOf: data) }
            try Self.sync(handle.fileDescriptor)
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard rename(draft.path, target.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let directory = open(folder.path, O_RDONLY)
        if directory >= 0 {
            try? Self.sync(directory)
            close(directory)
        }
        try? manager.removeItem(at: encrypts ? url : EncryptedFileStore.encryptedURL(for: url))
    }

    /// `fsync` alone leaves the bytes in the drive's cache on macOS.
    private static func sync(_ descriptor: Int32) throws {
        guard fcntl(descriptor, F_FULLFSYNC) == -1, fsync(descriptor) == -1 else { return }
        throw POSIXError(.init(rawValue: errno) ?? .EIO)
    }
}
