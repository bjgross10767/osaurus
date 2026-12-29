//
//  ClaudeCodeSessionWindow.swift
//  osaurus
//
//  When a Claude Code session began and last ran, from the first and last
//  dated lines of its file. Nothing else in the file is kept, and a file of
//  any size costs two bounded reads.
//

import Foundation
import os

struct ClaudeCodeSessionWindow: Sendable, Equatable {
    /// Nil when the start of the file has no date that could be read.
    var began: Date?
    /// The same for its end.
    var ended: Date?

    /// How much of each end is read.
    static let readLimit = 1 << 20

    private struct Cached {
        let size: UInt64
        let modified: Date?
        let window: ClaudeCodeSessionWindow
    }

    private static let cache = OSAllocatedUnfairLock<[String: Cached]>(initialState: [:])
    private static let reads = OSAllocatedUnfairLock(initialState: 0)
    /// Files opened so far, for tests.
    static var readCountForTesting: Int { reads.withLock { $0 } }

    /// The time all the session's files cover: it has one per folder it ran
    /// in. Read again only once a file changed. Blocks on the disk.
    static func read(id: String, environment: [String: String]) -> ClaudeCodeSessionWindow? {
        let windows = ClaudeCodeSessionLocator.sessionFiles(id: id, environment: environment).map(read)
        guard !windows.isEmpty else { return nil }
        // One end that is unknown in any file is unknown.
        let began = windows.compactMap(\.began)
        let ended = windows.compactMap(\.ended)
        return ClaudeCodeSessionWindow(
            began: began.count == windows.count ? began.min() : nil,
            ended: ended.count == windows.count ? ended.max() : nil
        )
    }

    private static func read(_ file: URL) -> ClaudeCodeSessionWindow {
        guard let values = try? FileManager.default.attributesOfItem(atPath: file.path),
            let size = (values[.size] as? NSNumber)?.uint64Value
        else { return ClaudeCodeSessionWindow() }
        let modified = values[.modificationDate] as? Date
        if let known = cache.withLock({ $0[file.path] }), known.size == size, known.modified == modified {
            return known.window
        }
        let window = scan(file, size: size)
        cache.withLock {
            if $0.count > 500 { $0.removeAll() }
            $0[file.path] = Cached(size: size, modified: modified, window: window)
        }
        return window
    }

    private static func scan(_ file: URL, size: UInt64) -> ClaudeCodeSessionWindow {
        reads.withLock { $0 += 1 }
        guard let handle = try? FileHandle(forReadingFrom: file) else { return ClaudeCodeSessionWindow() }
        defer { try? handle.close() }
        let limit = UInt64(readLimit)

        // A line the read cut off isn't JSON, so it is passed over.
        let head = (try? handle.read(upToCount: readLimit)) ?? Data()
        let began = head.split(separator: UInt8(ascii: "\n")).lazy.compactMap { line(Data($0))?.date }.first

        var tail = head
        if size > limit {
            tail = Data()
            if (try? handle.seek(toOffset: size - limit)) != nil {
                tail = (try? handle.read(upToCount: readLimit)) ?? Data()
            }
        }
        // The last message, not a line some later launch may have added.
        var ended: Date?
        for data in tail.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let line = line(Data(data)) else { continue }
            if line.isMessage {
                ended = line.date
                break
            }
            ended = ended ?? line.date
        }
        return ClaudeCodeSessionWindow(began: began, ended: ended)
    }

    private static func line(_ data: Data) -> (date: Date, isMessage: Bool)? {
        guard let object = HarnessJSON.object(data), let text = object["timestamp"] as? String,
            let date = (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
                ?? (try? Date(text, strategy: .iso8601))
        else { return nil }
        let type = object["type"] as? String
        return (date, type == "user" || type == "assistant")
    }
}

extension ClaudeCodeSessionWindow {
    /// The turns that can be in the session, given the chat's turns in order.
    ///
    /// The process starts, and writes its first line, after the message that
    /// opened the session was sent, so that message is the last one up to
    /// then. Likewise a reply belongs to its message, however late it ended,
    /// so the session's last turn is the one before the first message sent
    /// after it last ran.
    func held(_ turns: [HistoryTurn]) -> ArraySlice<HistoryTurn> {
        let first =
            began.flatMap { began in turns.lastIndex { $0.isUser && $0.date.map { $0 <= began } == true } } ?? 0
        let rest = turns[first...]
        let end = ended.flatMap { ended in rest.firstIndex { $0.isUser && $0.date.map { $0 > ended } == true } }
        return rest[..<(end ?? rest.endIndex)]
    }
}
