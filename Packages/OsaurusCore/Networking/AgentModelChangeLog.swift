//
//  AgentModelChangeLog.swift
//  osaurus
//
//  The lasting record of changes to what an agent runs on: one JSON line per
//  change in `audit/model-changes.jsonl`, on disk before the change is made. Whoever tells the owner reads it there, so a notice depends on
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

    var name: String {
        switch self {
        case .http: return "http"
        }
    }

    var route: Route? {
        switch self {
        case .http(let route): return route
        }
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
    let agentId: UUID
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
        try container.encode(agentId.uuidString, forKey: .agentId)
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
        return "Agent model changed (\(source.name)): id=\(id.uuidString) agent=\(agentId.uuidString) "
            + "old: \(text(old)) new: \(text(new))"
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

    /// Writes down a change about to be saved; false when that failed. Nothing
    /// to write when the agent runs on the same as before.
    @MainActor
    static func record(
        agentId: UUID,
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
            agentName: AgentManager.shared.agent(for: agentId)?.name,
            old: old,
            new: new
        )
        do {
            try append(line(for: change), to: file())
        } catch {
            log.error(
                "Agent model change \(change.id.uuidString, privacy: .public) not recorded: \(error, privacy: .public)"
            )
            return false
        }
        log.notice("\(change.logLine, privacy: .public)")
        return true
    }

    /// One line, without its end. JSON escapes the ASCII control characters;
    /// the other line breaks some readers know are escaped here, so no name
    /// can begin a line.
    static func line(for change: AgentModelChange) throws -> Data {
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
    /// the file's place is refused, not followed.
    static func append(_ line: Data, to file: URL) throws {
        func check(_ succeeded: Bool) throws {
            guard succeeded else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let descriptor = open(
            file.path,
            O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC,
            0o600
        )
        try check(descriptor >= 0)
        defer { close(descriptor) }
        var info = stat()
        try check(fstat(descriptor, &info) == 0)
        guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EFTYPE) }
        if info.st_mode & 0o777 != 0o600 { try check(fchmod(descriptor, 0o600) == 0) }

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
        try check(fsync(descriptor) == 0)
    }
}
