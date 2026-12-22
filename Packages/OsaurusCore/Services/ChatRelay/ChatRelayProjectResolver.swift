// Copyright © 2026 osaurus.

import Foundation

/// How the chat tools turn a project name or id into a project: the
/// name is matched exactly after trimming, ignoring case, like chat titles.
enum ChatRelayProjectResolver {
    enum Resolution {
        case found(ChatRelayProjectInfo)
        case ambiguous([ChatRelayProjectInfo])
        case notFound
    }

    static func resolve(_ address: String, among projects: [ChatRelayProjectInfo]) -> Resolution {
        let candidates = projects.map { ChatAddressCandidate(id: $0.id, title: $0.name, lastActive: .distantPast) }
        switch ChatAddressResolver.resolve(address, among: candidates, senderId: nil) {
        case .resolved(let match):
            if let found = projects.first(where: { $0.id == match.id }) { return .found(found) }
            return .notFound
        case .ambiguous(let matches):
            return .ambiguous(matches.compactMap { match in projects.first { $0.id == match.id } })
        case .notFound, .isSender:
            return .notFound
        }
    }

    /// What a tool call decided about its `project` argument.
    enum Outcome {
        case existing(ChatRelayProjectInfo)
        /// A missing project the caller asked to have created.
        case create(name: String)
        case refused(String)
    }

    /// Looks `address` up. An unknown name is refused unless `createMissing`
    /// is set, in which case it is to be created (an id is never created).
    /// `nothingDone` ends the refusal ("No chat was created.").
    static func outcome(
        for address: String,
        among projects: [ChatRelayProjectInfo],
        createMissing: Bool,
        offerCreate: Bool = true,
        nothingDone: String,
        tool: String
    ) -> Outcome {
        func refuse(_ kind: ToolEnvelope.Kind, _ message: String, metadata: [String: Any]? = nil) -> Outcome {
            .refused(
                ToolEnvelope.failure(
                    kind: kind,
                    message: message,
                    field: "project",
                    tool: tool,
                    retryable: kind == .invalidArgs,
                    metadata: metadata
                )
            )
        }
        switch resolve(address, among: projects) {
        case .found(let project):
            return .existing(project)
        case .ambiguous(let matches):
            let lines = matches.map { "- id \($0.id.uuidString.lowercased()) | \"\($0.name)\"" }
            return refuse(
                .invalidArgs,
                "\(matches.count) projects are named \"\(address)\". \(nothingDone) "
                    + "Retry with the id of the one you mean:\n" + lines.joined(separator: "\n"),
                metadata: ["matches": matches.map { ["id": $0.id.uuidString.lowercased(), "name": $0.name] }]
            )
        case .notFound:
            if createMissing, UUID(uuidString: address) == nil { return .create(name: address) }
            let known = projects.map { "\"\($0.name)\"" }.joined(separator: ", ")
            return refuse(
                .notFound,
                "No project matches `\(address)`. \(nothingDone) "
                    + (offerCreate ? "Pass `create_project: true` to create it" : "Use a project that exists")
                    + (known.isEmpty ? "." : (offerCreate ? ", or use" : ":") + " one of: \(known).")
            )
        }
    }

    /// The `create_project` argument: absent or null is false.
    static func createFlag(_ args: [String: Any], tool: String) -> Result<Bool, ToolEnvelopeFailure> {
        guard let raw = args["create_project"], !(raw is NSNull) else { return .success(false) }
        guard let value = raw as? Bool else {
            return .failure(
                ToolEnvelopeFailure(
                    ToolEnvelope.failure(
                        kind: .invalidArgs,
                        message: "Argument `create_project` must be true or false.",
                        field: "create_project",
                        expected: "a boolean",
                        tool: tool
                    )
                )
            )
        }
        return .success(value)
    }
}

/// A failure envelope carried as an error value.
struct ToolEnvelopeFailure: Error {
    let envelope: String
    init(_ envelope: String) { self.envelope = envelope }
}
