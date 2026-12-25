//
//  HookService.swift
//  osaurus
//
//  Fires user hooks (docs/HOOKS.md). Reads `~/.osaurus/config/hooks.json`,
//  picks the handlers whose matcher and surface fit the event, runs them in
//  parallel, and combines their answers. Every failure fails open: a hook
//  that crashes, times out or prints garbage never blocks anything, and only
//  exit code 2 or an explicit decision does.
//

import Foundation
import OsaurusRepository
import os

/// The on/off switch (Tools & MCP → All Tools → Run Hooks). Off by default.
enum HookSettings {
    static let enabledDefaultsKey = "hooksEnabled"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledDefaultsKey)
    }
}

/// Where hooks read their switch and file from. Tests bind their own through
/// `HookService.$runtimeOverride` so they never touch the real switch or
/// home directory.
struct HookRuntime: Sendable {
    var enabled: Bool
    var configURL: URL
}

enum HookService {
    private static let log = Logger(subsystem: "ai.osaurus", category: "hooks")

    @TaskLocal static var runtimeOverride: HookRuntime?

    /// `~/.osaurus/config/hooks.json` for the active data root.
    static func defaultConfigURL() -> URL {
        OsaurusPaths.config().appendingPathComponent("hooks.json")
    }

    static var runtime: HookRuntime {
        runtimeOverride ?? HookRuntime(enabled: HookSettings.isEnabled, configURL: defaultConfigURL())
    }

    // MARK: - Configuration

    private struct CacheEntry: Sendable {
        let path: String
        let modified: Date?
        let size: Int?
        let configuration: HookConfiguration
    }

    private static let cache = OSAllocatedUnfairLock<CacheEntry?>(initialState: nil)

    /// The parsed file, re-read whenever it changes on disk. A missing file
    /// is an empty configuration with no warnings.
    static func configuration(at url: URL) -> HookConfiguration {
        // A test process never reads hooks from the developer's real data.
        if TestProcessIsolation.isolatesRealRoot, TestProcessIsolation.isRealData(url) { return .empty }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let attributes else { return .empty }
        let modified = attributes[.modificationDate] as? Date
        let size = (attributes[.size] as? NSNumber)?.intValue
        if let hit = cache.withLock({ entry -> HookConfiguration? in
            guard let entry, entry.path == url.path, entry.modified == modified, entry.size == size else { return nil }
            return entry.configuration
        }) {
            return hit
        }
        let parsed: HookConfiguration
        if let data = try? Data(contentsOf: url) {
            parsed = HookConfiguration.parse(data)
        } else {
            parsed = HookConfiguration(warnings: [
                .init(location: "hooks.json", message: L("Osaurus could not read the file."))
            ])
        }
        cache.withLock {
            $0 = CacheEntry(path: url.path, modified: modified, size: size, configuration: parsed)
        }
        return parsed
    }

    /// Handlers that would run, or empty when hooks are off.
    static func handlers(for event: HookEventName, matching value: String?, origin: HookOrigin) -> [HookCommandHandler]
    {
        let runtime = runtime
        guard runtime.enabled else { return [] }
        return configuration(at: runtime.configURL).handlers(for: event, matching: value, origin: origin)
    }

    /// Cheap check for callers that take a slower path only when a hook
    /// would actually run.
    static func hasHandlers(for event: HookEventName, matching value: String? = nil, origin: HookOrigin) -> Bool {
        !handlers(for: event, matching: value, origin: origin).isEmpty
    }

    // MARK: - Origin

    /// The surface the current task runs for, from the provenance the run
    /// bound on `ChatExecutionContext`.
    static func currentOrigin() -> HookOrigin {
        HookOrigin.resolve(
            sessionSource: ChatExecutionContext.currentSessionSource,
            isExternalSurface: ChatExecutionContext.isExternalSurface,
            isUnattendedDispatch: ChatExecutionContext.isUnattendedDispatch,
            isHarnessBridgeCall: ChatExecutionContext.harnessTokenAgentId != nil
                || ChatExecutionContext.harnessChatId != nil,
            isRemoteHosted: ChatExecutionContext.syncReviewerScope != nil
                || ChatExecutionContext.hasRemoteReviewer
                || ChatExecutionContext.ownerApprovalRoute != nil
        )
    }

    // MARK: - Running

    /// Run every handler for one event in parallel and read each result.
    static func run(
        _ event: HookEventName,
        handlers: [HookCommandHandler],
        input: [String: Any],
        workingDirectory: URL
    ) async -> [HookHandlerOutcome] {
        guard !handlers.isEmpty else { return [] }
        let data =
            (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data("{}".utf8)
        let environment = processEnvironment(event: event, projectDirectory: workingDirectory)
        let directory = usableDirectory(workingDirectory)
        return await withTaskGroup(of: (Int, HookHandlerOutcome).self) { group in
            for (index, handler) in handlers.enumerated() {
                group.addTask {
                    let result = await HookCommandRunner.run(
                        handler,
                        input: data,
                        workingDirectory: directory,
                        environment: environment
                    )
                    let outcome = HookHandlerOutcome.interpret(result, event: event)
                    if let failure = outcome.failure {
                        log.error(
                            "\(event.rawValue, privacy: .public) hook failed (\(failure, privacy: .private)): \(handler.command, privacy: .private)"
                        )
                    }
                    if let message = outcome.systemMessage {
                        log.notice("\(event.rawValue, privacy: .public) hook says: \(message, privacy: .private)")
                    }
                    return (index, outcome)
                }
            }
            var outcomes = [HookHandlerOutcome?](repeating: nil, count: handlers.count)
            for await (index, outcome) in group { outcomes[index] = outcome }
            return outcomes.compactMap { $0 }
        }
    }

    /// The caller's environment plus the project directory under both the
    /// Osaurus and the Claude Code names, so a script written for Claude
    /// Code finds it.
    private static func processEnvironment(event: HookEventName, projectDirectory: URL) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["OSAURUS_HOOK_EVENT"] = event.rawValue
        environment["OSAURUS_PROJECT_DIR"] = projectDirectory.path
        environment["CLAUDE_PROJECT_DIR"] = projectDirectory.path
        return environment
    }

    private static func usableDirectory(_ url: URL) -> URL {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return url
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// Fields every event carries.
    static func commonInput(
        event: HookEventName,
        sessionId: String?,
        workingDirectory: URL,
        origin: HookOrigin
    ) -> [String: Any] {
        var input: [String: Any] = [
            "hook_event_name": event.rawValue,
            "cwd": workingDirectory.path,
            "origin": origin.rawValue,
            "session_id": sessionId ?? "",
        ]
        if let model = ChatExecutionContext.currentModelName { input["model"] = model }
        if let agentId = ChatExecutionContext.currentAgentId { input["osaurus_agent_id"] = agentId.uuidString }
        return input
    }

    private static func jsonValue(_ text: String) -> Any {
        if let data = text.data(using: .utf8),
            let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        {
            return value
        }
        return text
    }

    private static var toolWorkingDirectory: URL {
        ChatExecutionContext.currentFolderRoot ?? FileManager.default.homeDirectoryForCurrentUser
    }

    // MARK: - Tool events

    /// PreToolUse for one tool call. `nil` when no hook ran.
    static func preToolUse(toolName: String, argumentsJSON: String) async -> PreToolUseHookResult? {
        let origin = currentOrigin()
        let handlers = handlers(for: .preToolUse, matching: toolName, origin: origin)
        guard !handlers.isEmpty else { return nil }
        let directory = toolWorkingDirectory
        var input = commonInput(
            event: .preToolUse,
            sessionId: ChatExecutionContext.currentSessionId,
            workingDirectory: directory,
            origin: origin
        )
        input["tool_name"] = toolName
        input["tool_input"] = jsonValue(argumentsJSON)
        input["tool_use_id"] = ChatExecutionContext.currentToolCallId ?? ""
        let outcomes = await run(.preToolUse, handlers: handlers, input: input, workingDirectory: directory)
        let result = PreToolUseHookResult.combine(outcomes)
        if let decision = result.decision {
            log.notice(
                "PreToolUse hook decided \(decision.rawValue, privacy: .public) for \(toolName, privacy: .public)"
            )
        }
        return result
    }

    /// PostToolUse after a successful tool call. `nil` when no hook ran.
    static func postToolUse(
        toolName: String,
        argumentsJSON: String,
        result: String,
        durationMs: Int
    ) async -> PostToolUseHookResult? {
        let origin = currentOrigin()
        let handlers = handlers(for: .postToolUse, matching: toolName, origin: origin)
        guard !handlers.isEmpty else { return nil }
        let directory = toolWorkingDirectory
        var input = commonInput(
            event: .postToolUse,
            sessionId: ChatExecutionContext.currentSessionId,
            workingDirectory: directory,
            origin: origin
        )
        input["tool_name"] = toolName
        input["tool_input"] = jsonValue(argumentsJSON)
        input["tool_response"] = jsonValue(result)
        input["tool_use_id"] = ChatExecutionContext.currentToolCallId ?? ""
        input["duration_ms"] = durationMs
        let outcomes = await run(.postToolUse, handlers: handlers, input: input, workingDirectory: directory)
        return PostToolUseHookResult.combine(outcomes)
    }

    /// PostToolUseFailure after a tool that ran ended in failure. `error` is
    /// the failed result the model receives, or `Exit code N` and the output
    /// for a command that exited non-zero. `nil` when no hook ran.
    static func postToolUseFailure(
        toolName: String,
        argumentsJSON: String,
        error: String,
        durationMs: Int
    ) async -> PostToolUseHookResult? {
        let origin = currentOrigin()
        let handlers = handlers(for: .postToolUseFailure, matching: toolName, origin: origin)
        guard !handlers.isEmpty else { return nil }
        let directory = toolWorkingDirectory
        var input = commonInput(
            event: .postToolUseFailure,
            sessionId: ChatExecutionContext.currentSessionId,
            workingDirectory: directory,
            origin: origin
        )
        input["tool_name"] = toolName
        input["tool_input"] = jsonValue(argumentsJSON)
        input["error"] = error
        // A cancelled call never gets here, so no failure is an interrupt.
        input["is_interrupt"] = false
        input["tool_use_id"] = ChatExecutionContext.currentToolCallId ?? ""
        input["duration_ms"] = durationMs
        let outcomes = await run(.postToolUseFailure, handlers: handlers, input: input, workingDirectory: directory)
        return PostToolUseHookResult.combine(outcomes)
    }

    /// Key the model reads hook context and feedback under in a JSON result.
    static let resultContextKey = "hook_context"

    /// Attach hook text to a tool result. A JSON object result gains a
    /// `hook_context` array, so envelope parsing downstream still works;
    /// any other result gets the text appended.
    static func attach(_ notes: [String], to result: String) -> String {
        let notes = notes.filter { !$0.isEmpty }
        guard !notes.isEmpty else { return result }
        if let data = result.data(using: .utf8),
            var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            let existing = object[resultContextKey] as? [String] ?? []
            object[resultContextKey] = existing + notes
            // A tool envelope keeps `ok` first: `isError`/`isSuccess` read only
            // the head, and sorted keys would push `ok` past a long note.
            if let ok = object["ok"] as? Bool,
                let envelope = ToolEnvelope.canonicalJSONLeadingOK(object, ok: ok)
            {
                return envelope
            }
            if let encoded = try? JSONSerialization.data(withJSONObject: object, options: .osaurusCanonical) {
                return String(decoding: encoded, as: UTF8.self)
            }
        }
        return result + "\n\n[hook context]\n" + notes.joined(separator: "\n")
    }

    // MARK: - Chat events

    /// SessionStart for a native chat's first turn. Only context comes back.
    static func sessionStart(
        sessionId: String,
        workingDirectory: URL,
        origin: HookOrigin
    ) async -> PromptHookResult {
        let handlers = handlers(for: .sessionStart, matching: "startup", origin: origin)
        guard !handlers.isEmpty else { return PromptHookResult() }
        var input = commonInput(
            event: .sessionStart,
            sessionId: sessionId,
            workingDirectory: workingDirectory,
            origin: origin
        )
        input["source"] = "startup"
        let outcomes = await run(.sessionStart, handlers: handlers, input: input, workingDirectory: workingDirectory)
        return PromptHookResult.combine(outcomes, canBlock: false)
    }

    /// UserPromptSubmit before a typed message reaches the model.
    static func userPromptSubmit(
        prompt: String,
        sessionId: String,
        workingDirectory: URL,
        origin: HookOrigin
    ) async -> PromptHookResult {
        let handlers = handlers(for: .userPromptSubmit, matching: nil, origin: origin)
        guard !handlers.isEmpty else { return PromptHookResult() }
        var input = commonInput(
            event: .userPromptSubmit,
            sessionId: sessionId,
            workingDirectory: workingDirectory,
            origin: origin
        )
        input["prompt"] = prompt
        let outcomes = await run(
            .userPromptSubmit,
            handlers: handlers,
            input: input,
            workingDirectory: workingDirectory
        )
        return PromptHookResult.combine(outcomes, canBlock: true)
    }

    /// Stop after a turn finished cleanly.
    static func stop(
        lastAssistantMessage: String,
        stopHookActive: Bool,
        sessionId: String,
        workingDirectory: URL,
        origin: HookOrigin
    ) async -> StopHookResult {
        let handlers = handlers(for: .stop, matching: nil, origin: origin)
        guard !handlers.isEmpty else { return StopHookResult() }
        var input = commonInput(event: .stop, sessionId: sessionId, workingDirectory: workingDirectory, origin: origin)
        input["stop_hook_active"] = stopHookActive
        input["last_assistant_message"] = lastAssistantMessage
        let outcomes = await run(.stop, handlers: handlers, input: input, workingDirectory: workingDirectory)
        return StopHookResult.combine(outcomes)
    }

    /// Claude Code ends a turn after this many Stop-hook continuations in a
    /// row, whatever the hooks say.
    static let maxConsecutiveStopContinuations = 8
}
