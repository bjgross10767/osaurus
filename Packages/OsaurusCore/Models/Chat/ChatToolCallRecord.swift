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

        /// What is left while the agent's secrets can't be read.
        static let hidden = Details(truncated: true)

        /// Masked with the secrets there are now; key formats were masked
        /// when the call was kept.
        func masked(by mask: ToolDetailMask) -> Details {
            var copy = self
            copy.arguments = arguments.map { truncated ? Self.masked($0, by: mask) : mask.maskValues($0) }
            copy.output = output.map(mask.maskValues)
            copy.changes = changes?.map { change in
                var change = change
                change.path = mask.maskValues(change.path)
                change.diff = change.diff.map(mask.maskValues)
                return change
            }
            return copy
        }

        /// Each text of cut arguments by itself: one that ends in half a
        /// secret isn't at the end of the whole.
        private static func masked(_ arguments: String, by mask: ToolDetailMask) -> String {
            func clean(_ value: Any) -> Any {
                switch value {
                case let text as String: return mask.maskValues(text)
                case let list as [Any]: return list.map(clean)
                case let object as [String: Any]: return object.mapValues(clean)
                default: return value
                }
            }
            guard let object = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)),
                let data = try? JSONSerialization.data(withJSONObject: clean(object), options: .osaurusCanonical)
            else { return mask.maskValues(arguments) }
            return mask.maskValues(String(decoding: data, as: UTF8.self))
        }
    }

    var id: String
    var name: String
    var status = Status.pending
    var durationMs: Int?
    var details = Details()

    var withoutDetails: ChatToolCallRecord {
        var copy = self
        copy.details = .hidden
        return copy
    }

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
