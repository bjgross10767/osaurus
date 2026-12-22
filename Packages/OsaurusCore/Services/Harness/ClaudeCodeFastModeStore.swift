//
//  ClaudeCodeFastModeStore.swift
//  osaurus
//
//  Per-chat Claude Code fast mode at `~/.osaurus/config/claude-code-fast-mode.json`.
//  A chat with no entry is off. The store is observable so the composer chip
//  and the sidebar badge follow a change at once; reads are in-memory.
//

import Foundation

@MainActor
final class ClaudeCodeFastModeStore: ObservableObject {
    static let shared = ClaudeCodeFastModeStore()

    struct ChatFastMode: Codable, Equatable {
        var enabled: Bool
        /// Fast mode was turned on in this chat at least once, so the billing
        /// note has been shown.
        var everEnabled: Bool
    }

    /// The outcome of a `/fast` command.
    struct ToggleResult: Equatable {
        let enabled: Bool
        let changed: Bool
        let firstEnable: Bool
    }

    private struct FileContents: Codable {
        var version = 1
        var chats: [String: ChatFastMode]
    }

    private let directory: URL?
    private var chats: [String: ChatFastMode]?

    /// - Parameter directory: test override; nil uses `OsaurusPaths.config()`.
    init(directory: URL? = nil) {
        self.directory = directory
    }

    func isEnabled(chatId: UUID) -> Bool {
        loaded()[Self.key(chatId)]?.enabled ?? false
    }

    @discardableResult
    func apply(_ command: ClaudeCodeFastMode.Command, chatId: UUID) -> ToggleResult {
        var all = loaded()
        let key = Self.key(chatId)
        let previous = all[key] ?? ChatFastMode(enabled: false, everEnabled: false)
        let enabled = ClaudeCodeFastMode.resolve(command, current: previous.enabled)
        let firstEnable = enabled && !previous.everEnabled
        let entry = ChatFastMode(enabled: enabled, everEnabled: previous.everEnabled || enabled)
        if entry != previous {
            objectWillChange.send()
            all[key] = entry
            chats = all
            save(all)
        }
        return ToggleResult(enabled: enabled, changed: enabled != previous.enabled, firstEnable: firstEnable)
    }

    /// Fast mode off because Claude Code ran out of usage credits. True when
    /// it was on (and is now off); false when there is nothing to change.
    @discardableResult
    func turnOffForMissingCredits(chatId: UUID) -> Bool {
        guard isEnabled(chatId: chatId) else { return false }
        return apply(.off, chatId: chatId).changed
    }

    /// Drops a deleted chat's entry.
    func forget(chatId: UUID) {
        var all = loaded()
        guard all.removeValue(forKey: Self.key(chatId)) != nil else { return }
        objectWillChange.send()
        chats = all
        save(all)
    }

    /// Forgets the in-memory copy so the next read comes from disk (tests).
    func reloadForTesting() {
        objectWillChange.send()
        chats = nil
    }

    // MARK: - Disk

    private static func key(_ chatId: UUID) -> String { chatId.uuidString.lowercased() }

    private var fileURL: URL {
        (directory ?? OsaurusPaths.config()).appendingPathComponent("claude-code-fast-mode.json")
    }

    private func loaded() -> [String: ChatFastMode] {
        if let chats { return chats }
        var decoded: [String: ChatFastMode] = [:]
        if let data = try? Data(contentsOf: fileURL) {
            if let contents = try? JSONDecoder().decode(FileContents.self, from: data) {
                decoded = contents.chats
            } else {
                print("[Osaurus] Failed to decode claude-code-fast-mode.json; every chat starts off")
            }
        }
        chats = decoded
        return decoded
    }

    private func save(_ all: [String: ChatFastMode]) {
        let url = fileURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(FileContents(chats: all)).write(to: url, options: .atomic)
        } catch {
            print("[Osaurus] Failed to save claude-code-fast-mode.json: \(error)")
        }
    }
}
