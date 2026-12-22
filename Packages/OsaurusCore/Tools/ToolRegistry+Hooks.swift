//
//  ToolRegistry+Hooks.swift
//  osaurus
//
//  The registry side of user PreToolUse and PostToolUse hooks. Every tool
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

    /// PostToolUse for a call that succeeded, then any PreToolUse context.
    /// A failed call skips PostToolUse, as in Claude Code (which has a
    /// separate PostToolUseFailure event Osaurus does not fire yet).
    func applyPostToolHooks(
        name: String,
        argumentsJSON: String,
        result: String,
        startedAt: CFAbsoluteTime,
        preToolContext: [String]
    ) async -> String {
        var final = result
        var notes = preToolContext
        if !ToolEnvelope.isError(result),
            let post = await HookService.postToolUse(
                toolName: name,
                argumentsJSON: argumentsJSON,
                result: result,
                durationMs: Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            )
        {
            if let replacement = post.updatedToolOutput { final = replacement }
            notes += post.feedback + post.additionalContext
        }
        return HookService.attach(notes, to: final)
    }
}
