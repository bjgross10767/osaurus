//
//  HookOutcome.swift
//  osaurus
//
//  How one hook command's exit code and output turn into a decision, and how
//  the decisions of several hooks for one event combine. Mirrors Claude Code:
//  exit 0 applies the JSON on stdout, exit 2 blocks with stderr as the
//  reason, any other exit (or a crash, timeout or unreadable output) is a
//  non-blocking error and the action goes ahead.
//

import Foundation

/// What a finished (or stopped) hook command left behind.
public struct HookProcessResult: Sendable, Equatable {
    public var exitCode: Int32?
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool
    /// Set when the command could not be started at all.
    public var launchError: String?

    public init(
        exitCode: Int32?,
        stdout: String = "",
        stderr: String = "",
        timedOut: Bool = false,
        launchError: String? = nil
    ) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.launchError = launchError
    }
}

/// `hookSpecificOutput.permissionDecision` of a PreToolUse hook. `defer`
/// has no Osaurus meaning and is read as no decision.
public enum HookPermissionDecision: String, Sendable, Equatable {
    case allow
    case ask
    case deny

    /// Claude Code precedence when hooks disagree: deny > ask > allow.
    var precedence: Int {
        switch self {
        case .deny: return 3
        case .ask: return 2
        case .allow: return 1
        }
    }
}

/// One hook command's result, read for one event.
public struct HookHandlerOutcome: Sendable, Equatable {
    /// Exit code 2: the event's blocking behavior applies.
    public var exitTwo = false
    /// Top-level `decision: "block"` from JSON.
    public var decisionBlock = false
    /// Top-level `reason`, or stderr for exit 2.
    public var reason: String?
    public var permissionDecision: HookPermissionDecision?
    public var permissionDecisionReason: String?
    /// `hookSpecificOutput.additionalContext`, or plain stdout on events that
    /// read it as context (UserPromptSubmit, SessionStart).
    public var additionalContext: [String] = []
    /// PreToolUse `hookSpecificOutput.updatedInput`, re-encoded as JSON.
    public var updatedInputJSON: String?
    /// PostToolUse `hookSpecificOutput.updatedToolOutput`, as the text the
    /// model receives.
    public var updatedToolOutput: String?
    /// `continue: false`.
    public var stopsTurn = false
    public var stopReason: String?
    public var systemMessage: String?
    /// Why the hook counted as a non-blocking error (crash, timeout, bad JSON).
    public var failure: String?

    public init() {}

    /// Largest amount of text one field may pass to the model, as in Claude Code.
    static let fieldCharacterCap = 10_000

    static func capped(_ text: String) -> String {
        guard text.count > fieldCharacterCap else { return text }
        return String(text.prefix(fieldCharacterCap)) + "\n[hook output truncated]"
    }

    /// Read one process result for `event`.
    public static func interpret(_ result: HookProcessResult, event: HookEventName) -> HookHandlerOutcome {
        var outcome = HookHandlerOutcome()
        if let launchError = result.launchError {
            outcome.failure = "could not start: \(launchError)"
            return outcome
        }
        if result.timedOut {
            outcome.failure = "timed out"
            return outcome
        }
        let exitCode = result.exitCode ?? -1
        let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let stdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        let json: [String: Any]?
        var parseFailed = false
        if stdout.hasPrefix("{"), stdout.hasSuffix("}") {
            if let data = stdout.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                validates(object)
            {
                json = object
            } else {
                json = nil
                parseFailed = true
            }
        } else {
            json = nil
        }

        if exitCode == 2, event == .stop, stdout.isEmpty, Self.looksLikeMissingScript(stderr) {
            // Claude Code reads this as a wrong script path, not a block, so a
            // typo cannot keep the agent working forever.
            outcome.failure = "exit code 2 from a missing script: \(stderr.prefix(500))"
            return outcome
        }
        if exitCode == 2 {
            outcome.exitTwo = true
            outcome.reason = stderr.isEmpty ? nil : capped(stderr)
            if let json { outcome.apply(json, event: event) }
            return outcome
        }

        if let json {
            // A JSON object that validates decides on its own, whatever the
            // exit code (Claude Code: "the fields alone decide").
            outcome.apply(json, event: event)
            return outcome
        }
        if exitCode != 0 {
            outcome.failure = "exit code \(exitCode)" + (stderr.isEmpty ? "" : ": \(stderr.prefix(500))")
            return outcome
        }
        if parseFailed {
            outcome.failure = "stdout looked like JSON but could not be read"
            return outcome
        }
        if !stdout.isEmpty, event == .userPromptSubmit || event == .sessionStart {
            outcome.additionalContext.append(capped(stdout))
        }
        return outcome
    }

    /// Schema check for the fields Osaurus reads: a known field of the wrong
    /// type makes the whole object invalid, as in Claude Code.
    static func validates(_ object: [String: Any]) -> Bool {
        let stringFields = ["decision", "reason", "stopReason", "systemMessage"]
        for key in stringFields where object[key] != nil && !(object[key] is String) { return false }
        if let value = object["continue"], !isBool(value) { return false }
        if let value = object["hookSpecificOutput"], !(value is [String: Any]) { return false }
        if let specific = object["hookSpecificOutput"] as? [String: Any] {
            for key in ["hookEventName", "permissionDecision", "permissionDecisionReason", "additionalContext"]
            where specific[key] != nil && !(specific[key] is String) {
                return false
            }
            if let value = specific["updatedInput"], !(value is [String: Any]) { return false }
        }
        return true
    }

    static func looksLikeMissingScript(_ stderr: String) -> Bool {
        let lowered = stderr.lowercased()
        return lowered.contains("no such file") || lowered.contains("can't open")
    }

    private static func isBool(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private mutating func apply(_ json: [String: Any], event: HookEventName) {
        if let value = json["continue"] as? NSNumber, value.boolValue == false {
            stopsTurn = true
            stopReason = (json["stopReason"] as? String).map(Self.capped)
        }
        if let message = json["systemMessage"] as? String, !message.isEmpty {
            systemMessage = Self.capped(message)
        }
        if json["decision"] as? String == "block" {
            decisionBlock = true
            if let jsonReason = json["reason"] as? String, !jsonReason.isEmpty {
                reason = Self.capped(jsonReason)
            }
        }
        guard let specific = json["hookSpecificOutput"] as? [String: Any] else { return }
        // A hookSpecificOutput for another event is ignored.
        if let named = specific["hookEventName"] as? String, named != event.rawValue { return }
        if let context = specific["additionalContext"] as? String, !context.isEmpty {
            additionalContext.append(Self.capped(context))
        }
        switch event {
        case .preToolUse:
            if let raw = specific["permissionDecision"] as? String {
                permissionDecision = HookPermissionDecision(rawValue: raw)
            }
            if let text = specific["permissionDecisionReason"] as? String, !text.isEmpty {
                permissionDecisionReason = Self.capped(text)
            }
            if let input = specific["updatedInput"] as? [String: Any],
                let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
            {
                updatedInputJSON = String(decoding: data, as: UTF8.self)
            }
        case .postToolUse:
            let replacement = specific["updatedToolOutput"] ?? specific["updatedMCPToolOutput"]
            if let text = replacement as? String {
                updatedToolOutput = text
            } else if let value = replacement,
                JSONSerialization.isValidJSONObject(value),
                let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            {
                updatedToolOutput = String(decoding: data, as: UTF8.self)
            }
        case .postToolUseFailure, .userPromptSubmit, .stop, .sessionStart:
            break
        }
    }
}

// MARK: - Combined results per event

/// PreToolUse across every matching hook.
public struct PreToolUseHookResult: Sendable, Equatable {
    public var decision: HookPermissionDecision?
    public var reason: String?
    public var updatedInputJSON: String?
    public var additionalContext: [String] = []

    public init() {}

    public static func combine(_ outcomes: [HookHandlerOutcome]) -> PreToolUseHookResult {
        var result = PreToolUseHookResult()
        var reasons: [HookPermissionDecision: [String]] = [:]
        for outcome in outcomes {
            result.additionalContext += outcome.additionalContext
            var decision = outcome.permissionDecision
            var reason = outcome.permissionDecisionReason
            // Exit 2 always blocks, even when the JSON said allow. The
            // deprecated top-level `decision: "block"` reads as deny.
            if outcome.exitTwo || outcome.decisionBlock {
                decision = .deny
                reason = outcome.permissionDecisionReason ?? outcome.reason
            }
            // A rewrite stands on its own; with no decision the normal
            // approval flow sees the rewritten input.
            if let updated = outcome.updatedInputJSON, decision != .deny {
                result.updatedInputJSON = updated
            }
            guard let decision else { continue }
            if let reason, !reason.isEmpty { reasons[decision, default: []].append(reason) }
            if result.decision.map({ decision.precedence > $0.precedence }) ?? true {
                result.decision = decision
            }
        }
        if let decision = result.decision {
            let joined = (reasons[decision] ?? []).joined(separator: "\n")
            result.reason = joined.isEmpty ? nil : joined
        }
        if result.decision == .deny { result.updatedInputJSON = nil }
        return result
    }
}

/// PostToolUse and PostToolUseFailure across every matching hook. A failure
/// hook never yields `updatedToolOutput`, so the failed result stands.
public struct PostToolUseHookResult: Sendable, Equatable {
    /// `decision: "block"` reasons and exit-2 stderr: feedback shown to the
    /// model next to the result (the tool already ran).
    public var feedback: [String] = []
    public var additionalContext: [String] = []
    public var updatedToolOutput: String?

    public init() {}

    public static func combine(_ outcomes: [HookHandlerOutcome]) -> PostToolUseHookResult {
        var result = PostToolUseHookResult()
        for outcome in outcomes {
            if outcome.exitTwo || outcome.decisionBlock, let reason = outcome.reason, !reason.isEmpty {
                result.feedback.append(reason)
            }
            result.additionalContext += outcome.additionalContext
            if let output = outcome.updatedToolOutput { result.updatedToolOutput = output }
        }
        return result
    }
}

/// UserPromptSubmit and SessionStart across every matching hook.
public struct PromptHookResult: Sendable, Equatable {
    public var blocked = false
    public var blockReason: String?
    public var additionalContext: [String] = []

    public init() {}

    /// `canBlock` is false for SessionStart, which only adds context.
    public static func combine(_ outcomes: [HookHandlerOutcome], canBlock: Bool) -> PromptHookResult {
        var result = PromptHookResult()
        var reasons: [String] = []
        for outcome in outcomes {
            result.additionalContext += outcome.additionalContext
            guard canBlock else { continue }
            if outcome.exitTwo || outcome.decisionBlock || outcome.stopsTurn {
                result.blocked = true
                if let reason = outcome.reason ?? outcome.stopReason, !reason.isEmpty { reasons.append(reason) }
            }
        }
        if result.blocked {
            // A blocked prompt never reaches the model, so its context is moot.
            result.additionalContext = []
            result.blockReason = reasons.isEmpty ? nil : reasons.joined(separator: "\n")
        }
        return result
    }
}

/// Stop across every matching hook.
public struct StopHookResult: Sendable, Equatable {
    /// The agent keeps working with this text as its next instruction.
    public var continuation: String?

    public init() {}

    public static func combine(_ outcomes: [HookHandlerOutcome]) -> StopHookResult {
        var result = StopHookResult()
        // `continue: false` takes precedence over a block: the turn ends.
        if outcomes.contains(where: { $0.stopsTurn }) { return result }
        var parts: [String] = []
        for outcome in outcomes {
            if outcome.exitTwo || outcome.decisionBlock {
                parts.append(outcome.reason ?? "A Stop hook asked the agent to keep working.")
            }
            parts += outcome.additionalContext
        }
        if !parts.isEmpty { result.continuation = parts.joined(separator: "\n") }
        return result
    }
}
