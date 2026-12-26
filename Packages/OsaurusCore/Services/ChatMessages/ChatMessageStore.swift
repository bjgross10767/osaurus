//
//  ChatMessageStore.swift
//  osaurus
//
//  The phone's messages on disk: one JSON file per chat in
//  `chat-history/messages/`, and one more per message with attachments until
//  its turn is saved. The folder is 0700 and the files 0600. Each is sealed
//  (`ChatMessageSeal`), so only what this app wrote is ever used, and
//  encrypted when at-rest encryption is on. A file that can't be used stays
//  where it is until the person says otherwise. A save returns once the bytes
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
        /// Told what every save is about to write.
        let savesForTesting = OSAllocatedUnfairLock<(@Sendable ([ChatMessageRecord]) -> Void)?>(initialState: nil)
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
        #if DEBUG
            savesForTesting.withLock { $0 }?(job.records)
        #endif
        let result = Result {
            if job.records.isEmpty {
                EncryptedFileStore.removeTwins(forPlaintextURL: url)
            } else {
                let name = url.lastPathComponent
                let number = try ChatMessageSeal.newestNumber(of: name) + 1
                try writeDurably(JSONEncoder().encode(job.records), to: url, number: number)
                if !ChatMessageSeal.noteNumber(number, of: name) { Self.log.error("the file's number was not kept") }
            }
        }
        if case .failure(let error) = result {
            // The error names a file, never its contents.
            Self.log.error("save failed: \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
        }
        for waiter in job.waiters { waiter.resume(with: result) }
    }

    /// Why a chat's saved messages can't be used. They stay where they are.
    enum Unreadable: Sendable {
        /// The Keychain is locked, or the storage is being converted: it
        /// passes by itself.
        case forNow
        /// Damaged, not written by this app, or their key is gone. Only the
        /// person can say what becomes of them (`setAside`).
        case forGood
    }

    struct Saved: Sendable {
        var chats: [UUID: [ChatMessageRecord]] = [:]
        var unreadable: [UUID: Unreadable] = [:]
        /// When a chat's messages were last set aside by the person.
        var setAside: [UUID: Date] = [:]
    }

    /// Everything saved, or only what `chats` have. Reading everything also
    /// removes attachment files no waiting message owns (left by a crash
    /// between two writes).
    func load(only chats: Set<UUID>? = nil) async -> Saved {
        let folder = Self.folder
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: Self.read(folder, only: chats)) }
        }
    }

    private static func read(_ folder: URL, only wanted: Set<UUID>?) -> Saved {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var saved = Saved()
        saved.setAside = setAsideTimes(in: folder)
        for name in Set(names.map { $0.hasSuffix(".osec") ? String($0.dropLast(5)) : $0 }) where name.hasSuffix(".json")
        {
            guard let chat = UUID(uuidString: String(name.dropLast(5))), wanted?.contains(chat) != false else {
                continue
            }
            do {
                let file = try contents(of: folder.appendingPathComponent(name))
                guard file.number >= (try ChatMessageSeal.newestNumber(of: name)) else {
                    throw ChatMessageSeal.Failure.outdated
                }
                saved.chats[chat] = try JSONDecoder().decode([ChatMessageRecord].self, from: file.content)
            } catch {
                saved.unreadable[chat] = isTemporary(error) || error is CocoaError ? .forNow : .forGood
            }
        }
        // Not while a file that can't be read may name one of them.
        guard wanted == nil, saved.unreadable.isEmpty else { return saved }
        let setAside = newestSetAside(in: folder)
        let owned = Set(saved.chats.values.joined().filter { $0.fileBytes > 0 }.map(\.id))
        for name in names where name.contains(".files") || name.hasSuffix(".tmp") {
            let url = folder.appendingPathComponent(name)
            let id = name.split(separator: ".").first.flatMap { UUID(uuidString: String($0)) }
            if !name.hasSuffix(".tmp") {
                guard !(id.map(owned.contains) ?? false) else { continue }
                // Those of a file set aside were written before that.
                let written = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let setAside, written.map({ $0 <= setAside }) ?? true { continue }
            }
            try? FileManager.default.removeItem(at: url)
        }
        return saved
    }

    private struct NotEncryptedYet: Error {}

    /// Whether the file may be fine and can only not be checked now.
    private static func isTemporary(_ error: any Error) -> Bool {
        switch error {
        // `NotEncryptedYet`: unencrypted although encryption is on. Used once
        // the storage conversion of the launch has encrypted it.
        case ChatMessageSeal.Failure.keyUnavailable, is StorageKeyError, is NotEncryptedYet: return true
        default: return false
        }
    }

    /// What this app wrote to `url`. In encrypted mode only an encrypted file
    /// counts; a plaintext one next to it is set aside.
    private static func contents(of url: URL) throws -> (content: Data, number: UInt64) {
        let manager = FileManager.default
        let encrypted = EncryptedFileStore.encryptedURL(for: url)
        let hasEncrypted = manager.fileExists(atPath: encrypted.path)
        if hasEncrypted { StorageMutationGate.blockingAwaitNotMutating() }
        let isEncryptionOn = StorageEncryptionPolicy.shared.isEncryptionEnabled
        if isEncryptionOn, hasEncrypted, manager.fileExists(atPath: url.path) { setAsideFile(url, as: "copy-") }
        let sealed = try EncryptedFileStore.readPolicyAware(plaintextURL: url)
        let file = try ChatMessageSeal.open(sealed, for: url.lastPathComponent)
        guard !isEncryptionOn || hasEncrypted else { throw NotEncryptedYet() }
        // The storage conversion writes files with the usual permissions.
        if let twin = EncryptedFileStore.existingTwin(forPlaintextURL: url) {
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: twin.path)
        }
        return file
    }

    /// Moves the chat's unreadable file out of the way of the next save. Only
    /// by the person's choice. The file is kept, in `set-aside/`, and its name
    /// says since when. Nil when that didn't work.
    func setAside(chat: UUID) async -> Date? {
        let url = Self.chatFile(chat)
        return await withCheckedContinuation { continuation in
            queue.async {
                for file in [url, EncryptedFileStore.encryptedURL(for: url)]
                where FileManager.default.fileExists(atPath: file.path) { Self.setAsideFile(file) }
                let isGone = EncryptedFileStore.existingTwin(forPlaintextURL: url) == nil
                let times = Self.setAsideTimes(in: url.deletingLastPathComponent())
                continuation.resume(returning: isGone ? times[chat] : nil)
            }
        }
    }

    /// The person deleted the chat: what was set aside for it stays, and is
    /// not told of any more.
    func forgetSetAside(chat: UUID) {
        let folder = Self.folder.appendingPathComponent("set-aside", isDirectory: true)
        queue.async {
            for (name, file) in Self.setAsideFiles(in: folder) where file.name.hasPrefix("\(chat.uuidString).json") {
                try? FileManager.default.moveItem(
                    at: folder.appendingPathComponent(name),
                    to: folder.appendingPathComponent("\(file.milliseconds)-deleted-\(file.name)")
                )
            }
        }
    }

    /// The files in `set-aside/`: `<milliseconds>-<what it was>.aside`.
    private static func setAsideFiles(in folder: URL) -> [String: (milliseconds: Int64, name: String)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.reduce(into: [:]) { files, name in
            let parts = name.split(separator: "-", maxSplits: 1)
            if parts.count == 2, let time = Int64(parts[0]) { files[name] = (time, String(parts[1])) }
        }
    }

    private static func date(ofMilliseconds time: Int64) -> Date { Date(timeIntervalSince1970: Double(time) / 1000) }

    /// When each chat's messages were last set aside by the person.
    private static func setAsideTimes(in folder: URL) -> [UUID: Date] {
        setAsideFiles(in: folder.appendingPathComponent("set-aside")).values.reduce(into: [:]) { times, file in
            guard file.name.dropFirst(36).hasPrefix(".json"), let chat = UUID(uuidString: String(file.name.prefix(36)))
            else { return }
            times[chat] = max(times[chat] ?? .distantPast, date(ofMilliseconds: file.milliseconds))
        }
    }

    /// When any file was last set aside.
    private static func newestSetAside(in folder: URL) -> Date? {
        setAsideFiles(in: folder.appendingPathComponent("set-aside")).values.map(\.milliseconds).max()
            .map(date(ofMilliseconds:))
    }

    /// `kind`: not the chat's messages, only a copy beside them.
    private static func setAsideFile(_ file: URL, as kind: String = "") {
        let folder = file.deletingLastPathComponent().appendingPathComponent("set-aside", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // Not named as an encrypted file: it is none the storage key covers.
        let name = "\(HostContinuationInbox.nowMs())-\(kind)\(file.lastPathComponent).aside"
        try? FileManager.default.moveItem(at: file, to: folder.appendingPathComponent(name))
    }

    // MARK: - Attachments

    static func encode(_ attachments: [Attachment]) throws -> Data { try JSONEncoder().encode(attachments) }

    func saveAttachments(_ data: Data, message: UUID) async throws {
        let url = Self.attachmentsFile(message)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in continuation.resume(with: Result { try writeDurably(data, to: url) }) }
        }
    }

    enum StoredAttachments: Sendable {
        case found([Attachment])
        /// The keys are missing now; the file may be fine.
        case unavailable
        /// Gone, damaged or not written by this app.
        case unreadable
    }

    func loadAttachments(message: UUID) async -> StoredAttachments {
        let url = Self.attachmentsFile(message)
        return await withCheckedContinuation { continuation in
            queue.async {
                let result: StoredAttachments
                do {
                    result = .found(try JSONDecoder().decode([Attachment].self, from: Self.contents(of: url).content))
                } catch {
                    result = Self.isTemporary(error) ? .unavailable : .unreadable
                }
                continuation.resume(returning: result)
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
    private func writeDurably(_ data: Data, to url: URL, number: UInt64 = 0) throws {
        #if DEBUG
            if failsForTesting.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
        #endif
        let folder = url.deletingLastPathComponent()
        let data = try ChatMessageSeal.seal(data, for: url.lastPathComponent, number: number)
        let manager = FileManager.default
        if !manager.fileExists(atPath: folder.path) {
            try manager.createDirectory(
                at: folder,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let encrypts = StorageEncryptionPolicy.shared.isEncryptionEnabled
        // Not with a key that is being replaced.
        if encrypts { StorageMutationGate.blockingAwaitNotMutating() }
        let target = encrypts ? EncryptedFileStore.encryptedURL(for: url) : url
        let draft = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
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
