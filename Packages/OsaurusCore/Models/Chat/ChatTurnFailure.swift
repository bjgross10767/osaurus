//
//  ChatTurnFailure.swift
//  osaurus
//
//  A chat whose last turn ended in an error the user has to see: the red X
//  on its sidebar row, its tab and its agent's icon. Set when a turn ends on
//  a model or provider error, a harness (Claude Code, Pi) launch or process
//  failure or error result, an approval that timed out, or a tool loop
//  aborted by an error. Never for a user Stop or a tool the user declined.
//  Cleared when the user opens or focuses the chat, or a new turn starts in
//  it. Persisted per chat id so it survives a relaunch.
//

import Foundation

struct ChatTurnFailure: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        /// The model or its provider failed (stream error, context too long,
        /// output limit, an unusable reply).
        case modelError = "model_error"
        /// An external harness failed to launch, its process died, or it
        /// returned an error result.
        case harnessError = "harness_error"
        /// An approval nobody answered in time.
        case approvalTimedOut = "approval_timed_out"
        /// The tool loop ended on a failed tool call.
        case toolLoopError = "tool_loop_error"
    }

    var kind: Kind
    /// Short, single-line reason for the tooltip and the accessibility label.
    var reason: String
    var failedAt: Date

    init(kind: Kind, reason: String, failedAt: Date = Date()) {
        self.kind = kind
        self.reason = Self.shortReason(reason)
        self.failedAt = failedAt
    }

    /// Longest reason kept; the full error stays in the transcript.
    static let reasonLimit = 120

    /// First non-empty line of `text`, trimmed to `reasonLimit` characters
    /// and without a trailing period, so it reads inside a sentence.
    static func shortReason(_ text: String) -> String {
        let line =
            text.split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        var reason = line
        if reason.count > reasonLimit {
            reason = String(reason.prefix(reasonLimit - 1)).trimmingCharacters(in: .whitespaces) + "…"
        }
        while reason.hasSuffix(".") { reason.removeLast() }
        return reason
    }

    /// The failure a finished run leaves behind, or nil when the user must
    /// not be flagged: a Stop, a clean run, or a tool the user declined.
    /// Pure, so the chat session's end-of-run decision is unit tested.
    static func forFinishedRun(
        stopRequested: Bool,
        errorMessage: String?,
        kind: Kind?,
        userDeclinedTool: Bool,
        now: Date = Date()
    ) -> ChatTurnFailure? {
        guard !stopRequested, !userDeclinedTool, let errorMessage else { return nil }
        let trimmed = errorMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedKind = kind ?? .modelError
        let reason = trimmed.isEmpty ? defaultReason(for: resolvedKind) : trimmed
        return ChatTurnFailure(kind: resolvedKind, reason: reason, failedAt: now)
    }

    /// Whether a tool result is the user declining the call (an approval
    /// answered Deny), which ends the loop but is not a failure.
    static func isUserDeclinedToolResult(_ result: String) -> Bool {
        guard let data = result.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return object["kind"] as? String == ToolEnvelope.Kind.userDenied.rawValue
    }

    static func defaultReason(for kind: Kind) -> String {
        switch kind {
        case .modelError: return L("The model returned an error")
        case .harnessError: return L("The agent's harness failed")
        case .approvalTimedOut: return L("An approval timed out")
        case .toolLoopError: return L("A tool call failed")
        }
    }

    /// "Failed: <reason>; needs your attention", the tooltip and the
    /// accessibility label of the red X.
    var attentionLabel: String {
        Self.attentionLabel(reason: reason)
    }

    static func attentionLabel(reason: String) -> String {
        L("Failed: \(reason); needs your attention")
    }
}

/// One change of a chat's status that a person might want to hear about
/// while looking elsewhere. Published by `SessionActivityMonitor.events`.
enum ChatStatusEvent: Equatable, Sendable {
    /// A turn ended in a failure the user must see.
    case failed(sessionId: UUID, failure: ChatTurnFailure)
    /// The chat (or a subagent chat it owns) started waiting on the user.
    case needsInput(sessionId: UUID)
    /// The chat's work ended without a failure.
    case finished(sessionId: UUID)

    var sessionId: UUID {
        switch self {
        case .failed(let id, _), .needsInput(let id), .finished(let id): return id
        }
    }
}
