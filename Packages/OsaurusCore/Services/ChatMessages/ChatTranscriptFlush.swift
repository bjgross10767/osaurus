//
//  ChatTranscriptFlush.swift
//  osaurus
//
//  Puts what the stored transcript holds on the drive itself. The sync core
//  keeps its database in SQLite's WAL mode, where a commit can be read back
//  at once and still be lost with the power: its log is only flushed at the
//  next checkpoint. The phone's queue drops its own copy of a message after
//  this, never on the read alone.
//

import Foundation
import os

enum ChatTranscriptFlush {
    private static let log = Logger(subsystem: "ai.osaurus", category: "chat.messages")

    #if DEBUG
        /// Makes flushes fail, as a failing drive does.
        static let failsForTesting = OSAllocatedUnfairLock(initialState: false)
        /// The names of the files flushed last.
        static let flushedForTesting = OSAllocatedUnfairLock<[String]>(initialState: [])
    #endif

    /// Flushes every commit made before the call, and the attachments written
    /// since `filesSince`. False when the drive didn't confirm it.
    static func flush(filesSince: Date?) async -> Bool {
        let database = OsaurusPaths.sync()
        let blobs = filesSince == nil ? [] : [database.appendingPathComponent("blobs"), AttachmentBlobStore.blobsDir()]
        return await Task.detached(priority: .utility) {
            #if DEBUG
                if failsForTesting.withLock({ $0 }) { return false }
            #endif
            var files = blobs.flatMap { newFiles(in: $0, since: filesSince ?? .distantPast) }
            // Only the log, never the database: closing a file drops every
            // lock this process holds on it, SQLite's too, and it holds none
            // on the log. What a checkpoint moved out of the log, it flushed.
            let names = (try? FileManager.default.contentsOfDirectory(atPath: database.path)) ?? []
            files += names.filter { $0.hasSuffix("-wal") }.map { database.appendingPathComponent($0) }
            // Last: it also empties the drive's cache, so the checkpoint's
            // flush counts as well.
            files.append(database)
            let isDone = files.allSatisfy(flush)
            if !isDone { log.error("the transcript could not be flushed") }
            #if DEBUG
                let flushed = files.map(\.lastPathComponent)
                flushedForTesting.withLock { $0 = flushed }
            #endif
            return isDone
        }.value
    }

    private static func newFiles(in folder: URL, since: Date) -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
        guard let all = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return [] }
        return all.compactMap { $0 as? URL }.filter { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return false }
            // Its folder's entry has to last too.
            return values.isDirectory == true || values.contentModificationDate.map { $0 >= since } ?? true
        }
    }

    private static func flush(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_RDONLY)
        // Gone: a checkpoint finished with it.
        guard descriptor >= 0 else { return errno == ENOENT }
        defer { close(descriptor) }
        return fcntl(descriptor, F_FULLFSYNC) != -1 || fsync(descriptor) == 0
    }
}
