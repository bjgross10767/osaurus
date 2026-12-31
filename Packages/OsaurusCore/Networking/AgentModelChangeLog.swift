//
//  AgentModelChangeLog.swift
//  osaurus
//
//  The lasting record of changes to what an agent runs on: one JSON line per
//  change in `audit/model-changes.jsonl`, on disk before a change over HTTP is made and right
//  after one made in the app. Whoever tells the owner reads it there, so a notice depends on
//  neither the app nor the caller. Lines are only ever added.
//

import Foundation
import os

/// Who changed an agent's runtime or model.
enum AgentModelChangeSource: Encodable, Equatable, Sendable {
    enum Route: String, Sendable {
        case model
        case coderModel = "coder-model"
    }

    case http(Route)
    /// A settings document or an import bundle, whoever applied it.
    case configApply
    /// The owner's iPhone, through Sync.
    case sync
    /// Anything else in the app.
    case mac

    var name: String {
        switch self {
        case .http: return "http"
        case .configApply: return "config_apply"
        case .sync: return "sync"
        case .mac: return "mac"
        }
    }

    var route: Route? {
        if case .http(let route) = self { return route }
        return nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(name)
    }
}

struct AgentModelChange: Encodable {
    let id: UUID
    let at: Date
    let source: AgentModelChangeSource
    /// Nil for a default that agents inherit.
    let agentId: UUID?
    let agentName: String?
    let old: AgentModelAPI.Selection
    let new: AgentModelAPI.Selection

    /// Another runtime counts even under the same name: it may be another account.
    var providerChanged: Bool { old.provider != new.provider || old.runtimeId != new.runtimeId }

    enum CodingKeys: String, CodingKey {
        case v, id, at, source, route, old, new
        case agentId = "agent_id"
        case agentName = "agent_name"
        case providerChanged = "provider_changed"
    }

    /// Every key is always there, null when it has no value.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(1, forKey: .v)
        try container.encode(id.uuidString, forKey: .id)
        try container.encode(at.formatted(.iso8601), forKey: .at)
        try container.encode(source, forKey: .source)
        try container.encode(source.route?.rawValue, forKey: .route)
        try container.encode(agentId?.uuidString, forKey: .agentId)
        try container.encode(agentName, forKey: .agentName)
        try container.encode(old, forKey: .old)
        try container.encode(new, forKey: .new)
        try container.encode(providerChanged, forKey: .providerChanged)
    }

    /// Ids only: names stay out of the system log.
    var logLine: String {
        func text(_ selection: AgentModelAPI.Selection) -> String {
            "runtime=\(selection.runtimeId?.uuidString ?? "built-in") model=\(selection.model ?? "none")"
        }
        return "Agent model changed (\(source.name)): id=\(id.uuidString) agent=\(agentId?.uuidString ?? "default") "
            + "old: \(text(old)) new: \(text(new))"
    }
}

/// Notices each save that changes what an agent runs on, or a default model
/// agents inherit. Those saves are `AgentManager.update`,
/// `AgentManager.updateDefaultModel` and `updateLastUsedModel`, the stores of the Default agent and the
/// Architect, and `AppConfiguration.updateChatConfig`; each wraps its write
/// here. Reading from disk goes past them, and a new agent changes nothing.
/// Unlike a change over HTTP, one made here goes through without its line.
@MainActor
enum AgentModelChanges {
    /// Who makes the changes under way. Nil: they are not recorded here.
    private static var source: AgentModelChangeSource? = .mac

    /// Runs `body`, whose saves are made by `source`. It can't suspend, and a
    /// task started inside it runs after it, so neither takes the source along.
    static func from<T>(_ source: AgentModelChangeSource?, _ body: () throws -> T) rethrows -> T {
        let outer = self.source
        self.source = source
        defer { self.source = outer }
        return try body()
    }

    static let inheritedName = "default for all agents that inherit"

    /// An agent before a save.
    private struct Before {
        let agent: UUID
        let runsOn: AgentModelAPI.Selection
        /// What it would run on without its runtime.
        let ownLoop: AgentModelAPI.Selection
    }

    /// The pick under way, if any: each agent it touched. `asOnePick` never
    /// suspends, so only its own saves can add to it.
    private static var pick: [Before]?

    /// The parts of an agent a change is seen in.
    struct Stored: Equatable {
        var runtime: AgentRuntime?
        var claudeModel: String?
        var model: String?
    }

    /// Makes `save`, the write of `new` over `old`.
    static func track(_ agentId: UUID, from old: Stored?, to new: Stored, save: () -> Void) {
        guard let source, let old, old != new else { return save() }
        let before = state(of: agentId)
        save()
        if let touched = pick {
            if !touched.contains(where: { $0.agent == agentId }) { pick?.append(before) }
        } else {
            record(before, source: source)
        }
    }

    /// The same for a default model agents inherit.
    static func trackInherited(from old: String?, to new: String?, save: () -> Void) {
        save()
        guard let source, old != new else { return }
        let items = ModelPickerItemCache.shared.items
        _ = AgentModelChangeLog.record(
            agentId: nil,
            named: inheritedName,
            from: AgentModelAPI.selection(ofModel: old, items: items),
            to: AgentModelAPI.selection(ofModel: new, items: items),
            source: source
        )
    }

    /// One line per agent for everything `body` saves. Inside another pick it
    /// is part of that one.
    static func asOnePick(_ body: () -> Void) {
        guard pick == nil else { return body() }
        pick = []
        body()
        let touched = pick ?? []
        pick = nil
        guard let source else { return }
        for before in touched { record(before, source: source) }
    }

    /// Records a runtime just added (`old` nil), removed (`new` nil) or changed.
    static func runtimeChanged(from old: HarnessRuntime?, to new: HarnessRuntime?) {
        guard let source, let change = HarnessRuntimeChange(from: old, to: new, source: source) else { return }
        _ = AgentModelChangeLog.add(change, id: change.id, logLine: change.logLine)
    }

    private static func state(of agentId: UUID) -> Before {
        let items = ModelPickerItemCache.shared.items
        return Before(
            agent: agentId,
            runsOn: AgentModelAPI.selection(of: agentId, items: items),
            ownLoop: AgentModelAPI.selection(
                ofModel: AgentModelAPI.builtInModel(of: agentId, items: items),
                items: items
            )
        )
    }

    private static func record(_ before: Before, source: AgentModelChangeSource) {
        let after = state(of: before.agent)
        // On a runtime, its other model is still a change, seen once it is back.
        let (old, new) =
            before.runsOn != after.runsOn || before.agent == Agent.defaultId
            ? (before.runsOn, after.runsOn) : (before.ownLoop, after.ownLoop)
        _ = AgentModelChangeLog.record(
            agentId: before.agent,
            named: AgentManager.shared.agent(for: before.agent)?.name,
            from: old,
            to: new,
            source: source
        )
    }
}

extension Agent {
    var modelChangeFields: AgentModelChanges.Stored {
        .init(runtime: runtime, claudeModel: claudeCode?.model, model: defaultModel ?? lastUsedModel)
    }
}

extension DefaultAgentConfiguration {
    /// Without its model, which is a default others inherit (`trackInherited`).
    var modelChangeFields: AgentModelChanges.Stored {
        .init(runtime: runtime, claudeModel: claudeCode?.model)
    }
}

extension ArchitectConfiguration {
    var modelChangeFields: AgentModelChanges.Stored {
        .init(runtime: runtime, claudeModel: claudeCode?.model, model: model)
    }
}

enum AgentModelChangeLog {
    private static let log = Logger(subsystem: "ai.osaurus", category: "agent.model")

    static func file() -> URL {
        OsaurusPaths.root().appendingPathComponent("audit", isDirectory: true)
            .appendingPathComponent("model-changes.jsonl")
    }

    static let notRecorded = ModelsAPI.error(
        .internalServerError,
        "record_failed",
        "The change could not be written to the change record, so it was not made."
    )

    /// Writes down a change; false when that failed. Nothing to write when
    /// both are the same.
    @MainActor
    static func record(
        agentId: UUID?,
        named name: String?,
        from old: AgentModelAPI.Selection,
        to new: AgentModelAPI.Selection,
        source: AgentModelChangeSource
    ) -> Bool {
        guard old != new else { return true }
        let change = AgentModelChange(
            id: UUID(),
            at: Date(),
            source: source,
            agentId: agentId,
            agentName: name,
            old: old,
            new: new
        )
        return add(change, id: change.id, logLine: change.logLine)
    }

    /// Adds `entry` to the record and `logLine` to the system log; false when
    /// the first failed.
    static func add(_ entry: some Encodable, id: UUID, logLine: String) -> Bool {
        do {
            try append(line(for: entry), to: file())
        } catch {
            log.error("Change \(id.uuidString, privacy: .public) not recorded: \(error, privacy: .public)")
            return false
        }
        log.notice("\(logLine, privacy: .public)")
        return true
    }

    /// One line, without its end. JSON escapes the ASCII control characters;
    /// the other line breaks some readers know are escaped here, so no name
    /// can begin a line.
    static func line(for change: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = String(decoding: try encoder.encode(change), as: UTF8.self)
        var line = ""
        for scalar in json.unicodeScalars {
            switch scalar.value {
            case 0x7F ... 0x9F, 0x2028, 0x2029: line += String(format: "\\u%04x", scalar.value)
            default: line.unicodeScalars.append(scalar)
            }
        }
        return Data(line.utf8)
    }

    /// Adds `line` in one write and waits until it is on disk. A symlink in
    /// the place of the file or its folder is refused, not followed.
    static func append(_ line: Data, to file: URL) throws {
        func check(_ succeeded: Bool) throws {
            guard succeeded else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        func restrict(_ descriptor: Int32, _ type: mode_t, to mode: mode_t) throws -> stat {
            var info = stat()
            try check(fstat(descriptor, &info) == 0)
            guard info.st_mode & S_IFMT == type else { throw POSIXError(.EFTYPE) }
            if info.st_mode & 0o777 != mode { try check(fchmod(descriptor, mode) == 0) }
            return info
        }
        let folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try check(directory >= 0)
        defer { close(directory) }
        _ = try restrict(directory, S_IFDIR, to: 0o700)
        let descriptor = openat(
            directory,
            file.lastPathComponent,
            O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC,
            0o600
        )
        try check(descriptor >= 0)
        defer { close(descriptor) }
        let info = try restrict(descriptor, S_IFREG, to: 0o600)

        var entry = line + Data("\n".utf8)
        if info.st_size > 0 {
            // A crash can leave half a line. The next one still gets its own.
            var last: UInt8 = 0
            try check(pread(descriptor, &last, 1, info.st_size - 1) == 1)
            if last != UInt8(ascii: "\n") { entry = Data("\n".utf8) + entry }
        }
        let written = entry.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        try check(written >= 0)
        guard written == entry.count else { throw POSIXError(.ENOSPC) }
        // `fsync` alone leaves the bytes in the drive's cache on macOS.
        try check(fcntl(descriptor, F_FULLFSYNC) != -1 || fsync(descriptor) == 0)
    }
}
