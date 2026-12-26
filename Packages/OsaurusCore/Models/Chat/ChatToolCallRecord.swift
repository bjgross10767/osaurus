//
//  ChatToolCallRecord.swift
//  osaurus
//
//  One tool call another runtime made for a chat, as `ChatToolTraces` keeps
//  it. Its texts are masked already.
//

import Foundation

struct ChatToolCallRecord: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        /// No result was seen: it still runs, was stopped, or the app quit.
        case pending
        case ok, error
    }

    struct Change: Codable, Equatable, Sendable {
        /// Relative in the chat's folder.
        var path: String
        var isNew: Bool
        var added: Int?
        var removed: Int?
        var diff: String?
        var truncated = false
    }

    /// What `detail=full` adds.
    struct Details: Codable, Equatable, Sendable {
        /// JSON, unless it was cut.
        var arguments: String?
        var output: String?
        /// Arguments or output were cut or left out.
        var truncated = false
        var changes: [Change]?

        var size: Int {
            (arguments?.utf8.count ?? 0) + (output?.utf8.count ?? 0)
                + (changes ?? []).reduce(0) { $0 + $1.path.utf8.count + ($1.diff?.utf8.count ?? 0) }
        }

        /// Masked with the secrets there are now; key formats were masked
        /// when the call was kept.
        func masked(by mask: ToolDetailMask) -> Details {
            var copy = self
            copy.arguments = arguments.map(mask.maskValues)
            copy.output = output.map(mask.maskValues)
            copy.changes = changes?.map { change in
                var change = change
                change.path = mask.maskValues(change.path)
                change.diff = change.diff.map(mask.maskValues)
                return change
            }
            return copy
        }
    }

    var id: String
    var name: String
    var status = Status.pending
    var durationMs: Int?
    var details = Details()

    /// Without `details`, which are stored apart.
    private enum CodingKeys: String, CodingKey { case id, name, status, durationMs }

    // MARK: - File

    /// Two lines of JSON: the calls, then their details. Whoever only lists
    /// the calls doesn't parse the rest.
    static func encode(_ calls: [ChatToolCallRecord]) throws -> Data {
        let encoder = JSONEncoder()
        return try encoder.encode(calls) + Data("\n".utf8) + encoder.encode(calls.map(\.details))
    }

    static func decode(_ data: Data, details: Bool) throws -> [ChatToolCallRecord] {
        // JSON has no raw line break.
        let parts = data.split(separator: UInt8(ascii: "\n"), maxSplits: 1)
        guard parts.count == 2 else { throw CocoaError(.fileReadCorruptFile) }
        var calls = try JSONDecoder().decode([ChatToolCallRecord].self, from: Data(parts[0]))
        guard details else { return calls }
        let all = try JSONDecoder().decode([Details].self, from: Data(parts[1]))
        guard all.count == calls.count else { throw CocoaError(.fileReadCorruptFile) }
        for index in calls.indices { calls[index].details = all[index] }
        return calls
    }
}
