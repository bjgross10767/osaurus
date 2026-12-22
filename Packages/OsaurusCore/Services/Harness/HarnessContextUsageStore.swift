//
//  HarnessContextUsageStore.swift
//  osaurus
//
//  The latest context reading per harness chat, at
//  `~/.osaurus/config/harness-context-usage.json`, so the composer's context
//  chip shows after a relaunch before the chat's next turn.
//

import Combine
import Foundation

@MainActor
public final class HarnessContextUsageStore: ObservableObject {
    /// Loaded on first use, so a view can read `records` without publishing
    /// a change from inside its body.
    public static let shared: HarnessContextUsageStore = {
        let store = HarnessContextUsageStore()
        store.loadIfNeeded()
        return store
    }()

    /// Optional directory override for tests.
    public static var overrideDirectory: URL?

    @Published public private(set) var records: [UUID: HarnessContextUsageRecord] = [:]

    private struct FileContents: Codable {
        var chats: [String: HarnessContextUsageRecord]
    }

    private var loaded = false

    init() {}

    public func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: Self.fileURL()),
            let decoded = try? Self.decoder.decode(FileContents.self, from: data)
        else { return }
        var restored: [UUID: HarnessContextUsageRecord] = [:]
        for (key, record) in decoded.chats {
            if let id = UUID(uuidString: key) { restored[id] = record }
        }
        records = restored
    }

    public func record(chatId: UUID) -> HarnessContextUsageRecord? {
        loadIfNeeded()
        return records[chatId]
    }

    /// Store a new reading for a chat. `persist` is false for mid-turn
    /// readings; the turn's final reading writes the file once.
    public func update(chatId: UUID, reading: HarnessContextUsage, at date: Date = Date(), persist: Bool = true) {
        loadIfNeeded()
        let merged = HarnessContextUsageRecord.merged(previous: records[chatId], reading: reading, at: date)
        guard merged != records[chatId] else { return }
        records[chatId] = merged
        if persist { save() }
    }

    /// Write whatever is in memory (a turn that ended before its final
    /// reading still keeps its mid-turn one).
    public func flush() {
        loadIfNeeded()
        save()
    }

    public func remove(chatIds: some Sequence<UUID>) {
        loadIfNeeded()
        var changed = false
        for id in chatIds where records.removeValue(forKey: id) != nil { changed = true }
        if changed { save() }
    }

    /// Test seam: forget cached state so the next read reloads.
    public func resetForTests() {
        loaded = false
        records = [:]
    }

    // MARK: - Disk

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    static func fileURL() -> URL {
        let dir = overrideDirectory ?? OsaurusPaths.config()
        return dir.appendingPathComponent("harness-context-usage.json")
    }

    private func save() {
        let url = Self.fileURL()
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let chats = Dictionary(uniqueKeysWithValues: records.map { ($0.key.uuidString, $0.value) })
            let data = try encoder.encode(FileContents(chats: chats))
            try data.write(to: url, options: .atomic)
        } catch {
            print("[Osaurus] Failed to save harness-context-usage.json: \(error)")
        }
    }
}
