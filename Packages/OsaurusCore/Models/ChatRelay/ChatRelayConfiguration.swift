// Copyright © 2026 osaurus.

import Foundation

/// Global switches for the chat relay tools (`chat_list`, `chat_send`,
/// `chat_hold`, `chat_archive`, `chat_unarchive`, `chat_create`,
/// `chat_set_project`).
public struct ChatRelayConfiguration: Codable, Equatable, Sendable {
    /// "Chat relay: let every agent message other chats". Off (the upstream
    /// default): the two tools behave like any opt-in built-in, so only an
    /// agent that loads or picks them can call them, and each call asks for
    /// approval. On: every agent, native and harness, has both tools and
    /// they run without an approval prompt.
    public var allAgentsEnabled: Bool

    public init(allAgentsEnabled: Bool = false) {
        self.allAgentsEnabled = allAgentsEnabled
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.allAgentsEnabled = (try? container.decode(Bool.self, forKey: .allAgentsEnabled)) ?? false
    }
}

/// Thread-safe store for `ChatRelayConfiguration`, persisted as
/// `chat-relay-settings.json` in the config directory. HTTP handlers and tool
/// bodies read it off the main actor, so reads use an in-memory snapshot.
public final class ChatRelayConfigurationStore: @unchecked Sendable {
    public static let shared = ChatRelayConfigurationStore()

    /// When set, reads and writes use this directory instead of the default
    /// config path. Tests set this before any access.
    public var overrideDirectory: URL? {
        didSet {
            lock.lock()
            cached = nil
            lock.unlock()
        }
    }

    private let lock = NSLock()
    private var cached: ChatRelayConfiguration?

    init(overrideDirectory: URL? = nil) {
        self.overrideDirectory = overrideDirectory
    }

    public func configuration() -> ChatRelayConfiguration {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let loaded = loadFromDisk() ?? ChatRelayConfiguration()
        cached = loaded
        return loaded
    }

    public var allAgentsEnabled: Bool { configuration().allAgentsEnabled }

    public func setAllAgentsEnabled(_ enabled: Bool) {
        lock.lock()
        var value = cached ?? loadFromDisk() ?? ChatRelayConfiguration()
        value.allAgentsEnabled = enabled
        cached = value
        lock.unlock()
        persist(value)
    }

    private func fileURL() -> URL {
        let directory = overrideDirectory ?? OsaurusPaths.config()
        return directory.appendingPathComponent("chat-relay-settings.json")
    }

    private func loadFromDisk() -> ChatRelayConfiguration? {
        let url = fileURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try JSONDecoder().decode(ChatRelayConfiguration.self, from: Data(contentsOf: url))
        } catch {
            print("[Osaurus] Failed to load ChatRelayConfiguration: \(error)")
            return nil
        }
    }

    private func persist(_ value: ChatRelayConfiguration) {
        let url = fileURL()
        OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(value)
            ConfigDiskWriter.write(
                data,
                to: url,
                synchronous: overrideDirectory != nil || OsaurusPaths.overrideRoot != nil,
                onError: { print("[Osaurus] Failed to save ChatRelayConfiguration: \($0)") }
            )
        } catch {
            print("[Osaurus] Failed to save ChatRelayConfiguration: \(error)")
        }
    }
}

/// What the rest of the app asks about the chat relay tools.
enum ChatRelayPolicy {
    static let listToolName = "chat_list"
    static let sendToolName = "chat_send"
    static let holdToolName = "chat_hold"
    static let archiveToolName = "chat_archive"
    static let unarchiveToolName = "chat_unarchive"
    static let createToolName = "chat_create"
    static let setProjectToolName = "chat_set_project"
    static let toolNames: Set<String> = [
        listToolName, sendToolName, holdToolName, archiveToolName, unarchiveToolName, createToolName,
        setProjectToolName,
    ]

    /// True when every agent gets the chat tools with no approval prompt.
    static var allAgentsEnabled: Bool { ChatRelayConfigurationStore.shared.allAgentsEnabled }

    /// A harness token's chat (`ChatExecutionContext.harnessChatId`) is
    /// bound only after the token is verified, so a call carrying it is
    /// that chat's own harness, not an external caller.
    nonisolated static func isVerifiedHarnessCall(_ name: String) -> Bool {
        toolNames.contains(name) && ChatExecutionContext.harnessChatId != nil
    }
}
