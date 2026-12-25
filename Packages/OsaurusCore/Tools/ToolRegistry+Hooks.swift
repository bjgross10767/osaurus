//
//  ToolRegistry+Hooks.swift
//  osaurus
//
//  The registry side of user PreToolUse, PostToolUse and PostToolUseFailure hooks. Every tool
//  call from every surface passes `ToolRegistry.execute`, so this one seam
//  covers in-app chats, subagents, plugins, the HTTP API and harness chats;
//  `HookService` decides per call whether that surface fires hooks.
//

import Foundation

/// A PreToolUse result a parallel batch took in its approval phase, kept
/// until the same call executes.
struct RememberedPreToolHook {
    let key: String
    let createdAt: Date
    let result: PreToolUseHookResult
}

extension ToolRegistry {
    /// A remembered result older than this is dropped; its call never ran.
    static let rememberedPreToolHookLifetime: TimeInterval = 600

    private static func preToolHookKey(name: String, argumentsJSON: String) -> String {
        name + "\u{1F}" + argumentsJSON
    }

    func rememberPreToolHook(_ result: PreToolUseHookResult, name: String, argumentsJSON: String) {
        let now = Date()
        rememberedPreToolHooks.removeAll { now.timeIntervalSince($0.createdAt) > Self.rememberedPreToolHookLifetime }
        rememberedPreToolHooks.append(
            RememberedPreToolHook(
                key: Self.preToolHookKey(name: name, argumentsJSON: argumentsJSON),
                createdAt: now,
                result: result
            )
        )
    }

    /// The oldest remembered result for this call, removed as it is taken.
    func takeRememberedPreToolHook(name: String, argumentsJSON: String) -> PreToolUseHookResult? {
        let key = Self.preToolHookKey(name: name, argumentsJSON: argumentsJSON)
        guard let index = rememberedPreToolHooks.firstIndex(where: { $0.key == key }) else { return nil }
        return rememberedPreToolHooks.remove(at: index).result
    }

    nonisolated static func hookDenialMessage(tool: String, reason: String?) -> String {
        let base = "A PreToolUse hook blocked '\(tool)'."
        guard let reason, !reason.isEmpty else { return base }
        return base + " Reason: " + reason
    }

    nonisolated static func hookDenialEnvelope(tool: String, reason: String?) -> String {
        ToolEnvelope.failure(
            kind: .rejected,
            message: hookDenialMessage(tool: tool, reason: reason),
            tool: tool,
            retryable: false
        )
    }

    /// PostToolUse for a call that succeeded, or PostToolUseFailure for one
    /// whose body ran and failed, then any PreToolUse context. A failure hook
    /// only adds notes: the result stays the failure it was.
    func applyPostToolHooks(
        name: String,
        argumentsJSON: String,
        result: String,
        startedAt: CFAbsoluteTime,
        bodyRan: Bool,
        preToolContext: [String]
    ) async -> String {
        var final = result
        var notes = preToolContext
        let durationMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
        if !ToolEnvelope.isError(result) {
            if let post = await HookService.postToolUse(
                toolName: name,
                argumentsJSON: argumentsJSON,
                result: result,
                durationMs: durationMs
            ) {
                if let replacement = post.updatedToolOutput { final = replacement }
                notes += post.feedback + post.additionalContext
            }
        } else if bodyRan, !Task.isCancelled, Self.isHookableFailure(result),
            let post = await HookService.postToolUseFailure(
                toolName: name,
                argumentsJSON: argumentsJSON,
                error: result,
                durationMs: durationMs
            )
        {
            notes += post.feedback + post.additionalContext
        }
        return HookService.attach(notes, to: final)
    }

    /// False for a failure that is really a refusal (policy, the person, a
    /// missing macOS permission) or a cancelled call: as in Claude Code,
    /// none of those is a tool failure.
    nonisolated static func isHookableFailure(_ result: String) -> Bool {
        if result.drop(while: \.isWhitespace).hasPrefix("[REJECTED]") { return false }
        guard let object = try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
        else { return true }
        if object["cancelled"] as? Bool == true { return false }
        let refusals: [ToolEnvelope.Kind] = [.rejected, .userDenied, .permissionDenied]
        return !refusals.contains { $0.rawValue == object["kind"] as? String }
    }
}
