//
//  HarnessRuntimeChange.swift
//  osaurus
//
//  A runtime added, removed or changed, as one line of the change record
//  (`AgentModelChangeLog`). A runtime's arguments and environment can hold
//  secrets, so a line has their names and never a value.
//

import Foundation

struct HarnessRuntimeChange: Encodable {
    struct Runtime: Encodable, Equatable {
        let name: String
        let type: String
        let executable: String
        let argumentNames: [String]
        let argumentCount: Int
        let environmentNames: [String]

        enum CodingKeys: String, CodingKey {
            case name, type, executable
            case argumentNames = "argument_names"
            case argumentCount = "argument_count"
            case environmentNames = "environment_names"
        }

        init(_ runtime: HarnessRuntime) {
            name = runtime.name
            type = runtime.kind == .claudeCode ? "claude_code" : "pi"
            executable = runtime.executable
            argumentNames = HarnessRuntimeChange.argumentNames(runtime.arguments)
            argumentCount = runtime.arguments.count
            environmentNames = runtime.environment.keys.sorted()
        }
    }

    let id = UUID()
    let at = Date()
    let source: AgentModelChangeSource
    let runtimeId: UUID
    let action: String
    let old: Runtime?
    let new: Runtime?
    let changed: [String]
    let environmentChanged: [String]

    /// Nil when nothing changed.
    init?(from old: HarnessRuntime?, to new: HarnessRuntime?, source: AgentModelChangeSource) {
        guard old != new, let runtimeId = (new ?? old)?.id else { return nil }
        self.source = source
        self.runtimeId = runtimeId
        action = old == nil ? "added" : new == nil ? "removed" : "changed"
        self.old = old.map(Runtime.init)
        self.new = new.map(Runtime.init)
        let (before, after) = (old?.environment ?? [:], new?.environment ?? [:])
        environmentChanged = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
        changed = [
            old?.name != new?.name ? "name" : nil,
            old?.kind != new?.kind ? "type" : nil,
            old?.executable != new?.executable ? "executable" : nil,
            old?.arguments != new?.arguments ? "arguments" : nil,
            environmentChanged.isEmpty ? nil : "environment",
        ].compactMap { $0 }
    }

    /// The names of the flags in `arguments`. What follows a flag without `=`
    /// may be its value, even when it looks like a flag, so it is left out.
    static func argumentNames(_ arguments: [String]) -> [String] {
        var names: [String] = []
        var mayBeValue = false
        for argument in arguments {
            guard !mayBeValue, let name = argumentName(argument) else {
                mayBeValue = false
                continue
            }
            names.append(name)
            mayBeValue = !argument.contains("=")
        }
        return names
    }

    /// `--token` of `--token=abc` and `-k` of `-kabc`; nil for an argument that
    /// is no flag. A long name ends at the first character flags don't have.
    static func argumentName(_ argument: String) -> String? {
        guard argument.hasPrefix("-") else { return nil }
        let name = argument.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
        return String(argument.hasPrefix("--") ? name : name.prefix(2))
    }

    enum CodingKeys: String, CodingKey {
        case v, kind, id, at, source, action, old, new, changed
        case runtimeId = "runtime_id"
        case environmentChanged = "environment_changed"
    }

    /// Every key is always there, null when it has no value.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(1, forKey: .v)
        try container.encode("runtime", forKey: .kind)
        try container.encode(id.uuidString, forKey: .id)
        try container.encode(at.formatted(.iso8601), forKey: .at)
        try container.encode(source, forKey: .source)
        try container.encode(action, forKey: .action)
        try container.encode(runtimeId.uuidString, forKey: .runtimeId)
        try container.encode(old, forKey: .old)
        try container.encode(new, forKey: .new)
        try container.encode(changed, forKey: .changed)
        try container.encode(environmentChanged, forKey: .environmentChanged)
    }

    var logLine: String {
        "Runtime \(action) (\(source.name)): id=\(id.uuidString) runtime=\(runtimeId.uuidString) "
            + "changed: \(changed.joined(separator: ","))"
    }
}
