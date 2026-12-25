//
//  HookServiceTests.swift
//  osaurusTests
//
//  Real hook processes: stdin JSON, exit codes, the timeout failing open,
//  and the tool check every surface shares (`ToolRegistry.execute`), driven
//  through temp scripts and a temp hooks.json. Never the real home folder.
//

import Foundation
import OsaurusRepository
import Testing

@testable import OsaurusCore

private struct HookProbeError: LocalizedError {
    var errorDescription: String? { "probe blew up" }
}

private final class HookProbeTool: OsaurusTool, PermissionedTool, @unchecked Sendable {
    let name: String
    let description = "Test-only hook probe."
    /// What the body does instead of succeeding.
    var failure: (@Sendable () throws -> String)?
    let parameters: JSONValue? = nil
    let requirements: [String] = []
    let defaultPermissionPolicy: ToolPermissionPolicy = .auto
    private(set) var receivedArguments: [String] = []

    init(name: String) { self.name = name }

    func execute(argumentsJSON: String) async throws -> String {
        receivedArguments.append(argumentsJSON)
        if let failure { return try failure() }
        return ToolEnvelope.success(tool: name, text: "ran")
    }
}

/// A temp folder holding hooks.json and the scripts it names.
private struct HookSandbox {
    let directory: URL
    let logURL: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-hooks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        logURL = directory.appendingPathComponent("stdin.log")
    }

    /// Writes an executable script that logs its stdin, then runs `body`.
    func script(_ name: String, _ body: String) throws -> String {
        let url = directory.appendingPathComponent(name)
        let text = "#!/bin/sh\ncat >> '\(logURL.path)'\necho >> '\(logURL.path)'\n\(body)\n"
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    func writeConfig(_ json: String) throws -> HookRuntime {
        let url = directory.appendingPathComponent("hooks.json")
        try json.write(to: url, atomically: true, encoding: .utf8)
        return HookRuntime(enabled: true, configURL: url)
    }

    var loggedInputs: [[String: Any]] {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

@Suite("Hook runner")
struct HookRunnerTests {
    @Test func feedsStdinAndCapturesOutput() async {
        let result = await HookCommandRunner.run(
            HookCommandHandler(command: "cat; echo oops >&2; exit 3"),
            input: Data(#"{"a":1}"#.utf8),
            workingDirectory: FileManager.default.temporaryDirectory,
            environment: ProcessInfo.processInfo.environment
        )
        #expect(result.exitCode == 3)
        #expect(result.stdout == #"{"a":1}"#)
        #expect(result.stderr == "oops\n")
        #expect(!result.timedOut)
    }

    @Test func execFormPassesArgumentsWithoutAShell() async {
        let result = await HookCommandRunner.run(
            HookCommandHandler(command: "printf", args: ["%s|", "a b", "$HOME"]),
            input: Data(),
            workingDirectory: FileManager.default.temporaryDirectory,
            environment: ProcessInfo.processInfo.environment
        )
        #expect(result.exitCode == 0)
        #expect(result.stdout == "a b|$HOME|")
    }

    @Test func timeoutStopsTheCommandAndFailsOpen() async {
        let started = Date()
        let result = await HookCommandRunner.run(
            HookCommandHandler(command: "sleep 30", timeoutSeconds: 0.5),
            input: Data(),
            workingDirectory: FileManager.default.temporaryDirectory,
            environment: ProcessInfo.processInfo.environment
        )
        #expect(result.timedOut)
        #expect(Date().timeIntervalSince(started) < 10)
        let outcome = HookHandlerOutcome.interpret(result, event: .preToolUse)
        #expect(outcome.failure == "timed out")
        #expect(PreToolUseHookResult.combine([outcome]).decision == nil)
    }

    @Test func aHookThatIgnoresStdinStillFinishes() async {
        let big = Data(repeating: UInt8(ascii: "x"), count: 2_000_000)
        let result = await HookCommandRunner.run(
            HookCommandHandler(command: "exit 0"),
            input: big,
            workingDirectory: FileManager.default.temporaryDirectory,
            environment: ProcessInfo.processInfo.environment
        )
        #expect(result.exitCode == 0)
    }
}

@Suite("Hooks through the tool check", .serialized)
@MainActor
struct HookServiceTests {
    @Test func preToolUseDenyBlocksTheTool() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let script = try sandbox.script("deny.sh", "echo 'not this one' >&2\nexit 2")
        let runtime = try sandbox.writeConfig(
            #"{"hooks": {"PreToolUse": [{"matcher": "hook_probe_deny", "hooks": [{"type": "command", "command": "\#(script)"}]}]}}"#
        )
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_deny")
            try fixture.register(tool)
            let result = try await HookService.$runtimeOverride.withValue(runtime) {
                try await ChatExecutionContext.$currentToolCallId.withValue("call_1") {
                    try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: #"{"x":1}"#)
                }
            }
            #expect(tool.receivedArguments.isEmpty)
            #expect(ToolEnvelope.isError(result))
            #expect(result.contains("not this one"))
            let input = try #require(sandbox.loggedInputs.first)
            #expect(input["hook_event_name"] as? String == "PreToolUse")
            #expect(input["tool_name"] as? String == "hook_probe_deny")
            #expect((input["tool_input"] as? [String: Any])?["x"] as? Int == 1)
            #expect(input["tool_use_id"] as? String == "call_1")
            #expect(input["origin"] as? String == "chat")
        }
    }

    @Test func rewriteContextAndPostToolUse() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let pre = try sandbox.script(
            "pre.sh",
            #"echo '{"hookSpecificOutput": {"hookEventName": "PreToolUse", "updatedInput": {"x": 2}, "additionalContext": "pre note"}}'"#
        )
        let post = try sandbox.script(
            "post.sh",
            #"echo '{"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": "post note"}}'"#
        )
        let runtime = try sandbox.writeConfig(
            """
            {"hooks": {
              "PreToolUse": [{"hooks": [{"type": "command", "command": "\(pre)"}]}],
              "PostToolUse": [{"matcher": "hook_probe_.*", "hooks": [{"type": "command", "command": "\(post)"}]}]
            }}
            """
        )
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_rewrite")
            try fixture.register(tool)
            let result = try await HookService.$runtimeOverride.withValue(runtime) {
                try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: #"{"x":1}"#)
            }
            #expect(tool.receivedArguments.count == 1)
            #expect(tool.receivedArguments.first?.contains(#""x":2"#) == true)
            let object = try #require(
                try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
            )
            #expect(object[HookService.resultContextKey] as? [String] == ["pre note", "post note"])
            let post = try #require(sandbox.loggedInputs.first { $0["hook_event_name"] as? String == "PostToolUse" })
            #expect((post["tool_input"] as? [String: Any])?["x"] as? Int == 2)
            #expect((post["tool_response"] as? [String: Any])?["ok"] as? Bool == true)
        }
    }

    @Test func crashingHookFailsOpen() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let script = try sandbox.script("crash.sh", "echo '{broken'\nexit 1")
        let runtime = try sandbox.writeConfig(
            #"{"hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": "\#(script)"}, {"type": "command", "command": "/no/such/hook"}]}]}}"#
        )
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_crash")
            try fixture.register(tool)
            let result = try await HookService.$runtimeOverride.withValue(runtime) {
                try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: "{}")
            }
            #expect(tool.receivedArguments.count == 1)
            #expect(!ToolEnvelope.isError(result))
        }
    }

    @Test func outsideSurfacesSkipHooksUnlessOptedIn() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let script = try sandbox.script("deny.sh", "exit 2")
        let nativeOnly = try sandbox.writeConfig(
            #"{"hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": "\#(script)"}]}]}}"#
        )
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_surface")
            try fixture.register(tool)
            let external = try await HookService.$runtimeOverride.withValue(nativeOnly) {
                try await ChatExecutionContext.$isExternalSurface.withValue(true) {
                    try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: "{}")
                }
            }
            #expect(!ToolEnvelope.isError(external))
            #expect(sandbox.loggedInputs.isEmpty)

            let optedIn = try sandbox.writeConfig(
                #"{"hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": "\#(script)", "surfaces": ["api"]}]}]}}"#
            )
            let blocked = try await HookService.$runtimeOverride.withValue(optedIn) {
                try await ChatExecutionContext.$isExternalSurface.withValue(true) {
                    try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: "{}")
                }
            }
            #expect(ToolEnvelope.isError(blocked))
            #expect(sandbox.loggedInputs.first?["origin"] as? String == "api")
            #expect(tool.receivedArguments.count == 1)
        }
    }

    @Test func switchOffRunsNothing() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let script = try sandbox.script("deny.sh", "exit 2")
        var runtime = try sandbox.writeConfig(
            #"{"hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": "\#(script)"}]}]}}"#
        )
        runtime.enabled = false
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_off")
            try fixture.register(tool)
            let result = try await HookService.$runtimeOverride.withValue(runtime) {
                try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: "{}")
            }
            #expect(!ToolEnvelope.isError(result))
            #expect(sandbox.loggedInputs.isEmpty)
        }
    }

    @Test func askForcesTheCardWhichAHeadlessRunDenies() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let script = try sandbox.script(
            "ask.sh",
            #"echo '{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "ask"}}'"#
        )
        let runtime = try sandbox.writeConfig(
            #"{"hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": "\#(script)"}]}]}}"#
        )
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_ask")
            try fixture.register(tool)
            await #expect(throws: (any Error).self) {
                try await HookService.$runtimeOverride.withValue(runtime) {
                    try await ChatExecutionContext.$denyUnapprovedToolPrompts.withValue(true) {
                        try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: "{}")
                    }
                }
            }
            #expect(tool.receivedArguments.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func allowSkipsTheCardAndIsAudited() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let script = try sandbox.script(
            "allow.sh",
            #"echo '{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow"}}'"#
        )
        let runtime = try sandbox.writeConfig(
            #"{"hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": "\#(script)"}]}]}}"#
        )
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_allow")
            try fixture.register(tool)
            ToolRegistry.shared.setPolicy(.ask, for: tool.name)
            let callId = "call_hook_allow_\(UUID().uuidString)"
            // An Ask policy would show a card and wait; the hook's allow
            // skips it and says so in the call's audit trail.
            let result = try await HookService.$runtimeOverride.withValue(runtime) {
                try await ChatExecutionContext.$currentToolCallId.withValue(callId) {
                    try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: "{}")
                }
            }
            #expect(!ToolEnvelope.isError(result))
            #expect(tool.receivedArguments.count == 1)
            let turn = ChatTurn(role: .assistant, content: "")
            turn.setToolResult(result, for: callId)
            #expect(turn.toolCallApprovalSkips == [callId: .hookAllow])

            // The batch path records the same reason from the approval phase.
            let batchCall = "call_hook_allow_batch_\(UUID().uuidString)"
            let reason = try await HookService.$runtimeOverride.withValue(runtime) {
                try await ChatExecutionContext.$currentToolCallId.withValue(batchCall) {
                    try await ToolRegistry.shared.resolvePermissionGate(name: tool.name, argumentsJSON: "{}")
                }
            }
            #expect(reason == .hookAllow)
        }
    }

    @Test func hookAllowReadsAsAHookOnTheCardAndInInsights() throws {
        #expect(ToolApprovalSkipReason(rawValue: "hook_allow") == .hookAllow)
        #expect(ToolApprovalSkipReason.hookAllow.displayDetail == "A PreToolUse hook allowed this call.")
        #expect(
            ToolApprovalsChipPopover.cause(for: .hookAllow, agentName: "x")
                == ToolApprovalSkipReason.hookAllow.displayDetail
        )
        let json =
            #"{"id":"\#(UUID().uuidString)","role":"assistant","content":"","toolCallApprovalSkips":{"a":"hook_allow"}}"#
        let decoded = try JSONDecoder().decode(ChatTurnData.self, from: Data(json.utf8))
        #expect(decoded.toolCallApprovalSkips == ["a": .hookAllow])
    }

    @Test func parallelBatchRunsPreToolUseInTheApprovalPhase() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let deny = try sandbox.script("deny.sh", "echo batch-no >&2\nexit 2")
        let context = try sandbox.script(
            "ctx.sh",
            #"echo '{"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": "batch note"}}'"#
        )
        let runtime = try sandbox.writeConfig(
            """
            {"hooks": {"PreToolUse": [
              {"matcher": "hook_probe_batch_deny", "hooks": [{"type": "command", "command": "\(deny)"}]},
              {"matcher": "hook_probe_batch_ok", "hooks": [{"type": "command", "command": "\(context)"}]}
            ]}}
            """
        )
        try await DynamicToolProbeFixture.run { fixture in
            let denied = HookProbeTool(name: "hook_probe_batch_deny")
            let allowed = HookProbeTool(name: "hook_probe_batch_ok")
            try fixture.register(denied)
            try fixture.register(allowed)
            try await HookService.$runtimeOverride.withValue(runtime) {
                await #expect(throws: (any Error).self) {
                    try await ToolRegistry.shared.resolvePermissionGate(name: denied.name, argumentsJSON: "{}")
                }
                try await ToolRegistry.shared.resolvePermissionGate(name: allowed.name, argumentsJSON: "{}")
                let result = try await ToolRegistry.shared.execute(
                    name: allowed.name,
                    argumentsJSON: "{}",
                    permissionGateResolved: true
                )
                #expect(result.contains("batch note"))
            }
            // The approval phase ran the hook once; execute reused its result.
            #expect(sandbox.loggedInputs.filter { $0["tool_name"] as? String == allowed.name }.count == 1)
            #expect(allowed.receivedArguments.count == 1)
        }
    }

    /// A config whose PostToolUseFailure hook echoes `additionalContext`, plus
    /// a PostToolUse hook that would show up if it fired on a failure.
    private func failureRuntime(_ sandbox: HookSandbox, note: String = "failure note") throws -> HookRuntime {
        let failed = try sandbox.script(
            "failed.sh",
            #"echo '{"hookSpecificOutput": {"hookEventName": "PostToolUseFailure", "additionalContext": "\#(note)"}}'"#
        )
        let succeeded = try sandbox.script("succeeded.sh", "exit 0")
        return try sandbox.writeConfig(
            """
            {"hooks": {
              "PostToolUseFailure": [{"matcher": "hook_probe_.*", "hooks": [{"type": "command", "command": "\(failed)"}]}],
              "PostToolUse": [{"hooks": [{"type": "command", "command": "\(succeeded)"}]}]
            }}
            """
        )
    }

    @Test func thrownErrorFiresPostToolUseFailureOnceWithClaudeCodeInput() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let runtime = try failureRuntime(sandbox)
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_throws")
            tool.failure = { throw HookProbeError() }
            try fixture.register(tool)
            let result = try await HookService.$runtimeOverride.withValue(runtime) {
                try await ChatExecutionContext.$currentToolCallId.withValue("call_f") {
                    try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: #"{"x":1}"#)
                }
            }
            #expect(ToolEnvelope.isError(result))
            let object = try #require(try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
            #expect(object[HookService.resultContextKey] as? [String] == ["failure note"])
            let inputs = sandbox.loggedInputs
            #expect(inputs.count == 1)
            let input = try #require(inputs.first)
            #expect(input["hook_event_name"] as? String == "PostToolUseFailure")
            #expect(input["tool_name"] as? String == "hook_probe_throws")
            #expect((input["tool_input"] as? [String: Any])?["x"] as? Int == 1)
            #expect(input["tool_use_id"] as? String == "call_f")
            #expect((input["error"] as? String)?.contains("probe blew up") == true)
            #expect(input["is_interrupt"] as? Bool == false)
            #expect(input["duration_ms"] is Int)
            #expect(input["origin"] as? String == "chat")
            #expect(input["cwd"] is String)
        }
    }

    @Test func aLongNoteOnAnErrorEnvelopeStaysAFailure() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let runtime = try failureRuntime(sandbox, note: String(repeating: "n", count: 5_000))
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_long")
            tool.failure = { ToolEnvelope.failure(kind: .executionError, message: "no", tool: "hook_probe_long") }
            try fixture.register(tool)
            let result = try await HookService.$runtimeOverride.withValue(runtime) {
                try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: "{}")
            }
            #expect(ToolEnvelope.isError(result))
            #expect(!ToolEnvelope.isSuccess(result))
            #expect(result.contains("nnnn"))
        }
    }

    @Test func exitTwoAndABlockOnlyAddFeedbackToTheFailure() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let two = try sandbox.script("two.sh", "echo 'look here' >&2\nexit 2")
        let block = try sandbox.script(
            "block.sh",
            #"echo '{"decision": "block", "reason": "and here", "hookSpecificOutput": {"hookEventName": "PostToolUseFailure", "updatedToolOutput": "fine"}}'"#
        )
        let runtime = try sandbox.writeConfig(
            #"{"hooks": {"PostToolUseFailure": [{"hooks": [{"type": "command", "command": "\#(two)"}, {"type": "command", "command": "\#(block)"}]}]}}"#
        )
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_feedback")
            tool.failure = { throw HookProbeError() }
            try fixture.register(tool)
            let result = try await HookService.$runtimeOverride.withValue(runtime) {
                try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: "{}")
            }
            #expect(ToolEnvelope.isError(result))
            let object = try #require(try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])
            #expect(object[HookService.resultContextKey] as? [String] == ["look here", "and here"])
        }
    }

    @Test func successRefusalsAndUnstartedCallsDoNotFirePostToolUseFailure() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let runtime = try failureRuntime(sandbox)
        let deny = try sandbox.script("deny.sh", "exit 2")
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_quiet")
            try fixture.register(tool)
            func call(_ runtime: HookRuntime) async throws -> String {
                try await HookService.$runtimeOverride.withValue(runtime) {
                    try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: "{}")
                }
            }
            func fired() -> Bool {
                sandbox.loggedInputs.contains { $0["hook_event_name"] as? String == "PostToolUseFailure" }
            }
            _ = try await call(runtime)
            #expect(!fired())
            for kind in [ToolEnvelope.Kind.rejected, .userDenied, .permissionDenied] {
                tool.failure = { ToolEnvelope.failure(kind: kind, message: "no") }
                #expect(ToolEnvelope.isError(try await call(runtime)))
            }
            tool.failure = { throw CancellationError() }
            #expect(ToolEnvelope.isError(try await call(runtime)))
            #expect(!fired())

            // Denied on the approval card, and by policy: the body never runs.
            tool.failure = { throw HookProbeError() }
            let ran = tool.receivedArguments.count
            ToolRegistry.shared.setPolicy(.deny, for: tool.name)
            await #expect(throws: (any Error).self) { try await call(runtime) }
            ToolRegistry.shared.setPolicy(.ask, for: tool.name)
            await #expect(throws: (any Error).self) {
                try await ChatExecutionContext.$denyUnapprovedToolPrompts.withValue(true) {
                    try await call(runtime)
                }
            }
            ToolRegistry.shared.setPolicy(.auto, for: tool.name)

            let denied = try sandbox.writeConfig(
                """
                {"hooks": {
                  "PreToolUse": [{"hooks": [{"type": "command", "command": "\(deny)"}]}],
                  "PostToolUseFailure": [{"hooks": [{"type": "command", "command": "\(deny)"}]}]
                }}
                """
            )
            #expect(ToolEnvelope.isError(try await call(denied)))
            #expect(tool.receivedArguments.count == ran)
            #expect(!fired())
        }
    }

    @Test func postToolUseFailureSkipsOutsideSurfacesAndFailsOpen() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let runtime = try failureRuntime(sandbox)
        let crash = try sandbox.script("crash.sh", "echo '{broken'\nexit 1")
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_open")
            tool.failure = { throw HookProbeError() }
            try fixture.register(tool)
            let external = try await HookService.$runtimeOverride.withValue(runtime) {
                try await ChatExecutionContext.$isExternalSurface.withValue(true) {
                    try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: "{}")
                }
            }
            #expect(!external.contains("failure note"))
            #expect(sandbox.loggedInputs.isEmpty)

            let crashing = try sandbox.writeConfig(
                #"{"hooks": {"PostToolUseFailure": [{"hooks": [{"type": "command", "command": "\#(crash)"}]}]}}"#
            )
            let result = try await HookService.$runtimeOverride.withValue(crashing) {
                try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: "{}")
            }
            #expect(sandbox.loggedInputs.count == 1)
            #expect(ToolEnvelope.isError(result))
            #expect(!result.contains(HookService.resultContextKey))
        }
    }

    /// The exact field set of the two tool events. The hook scripts pin the
    /// same shape (MCP-Server, tests/test_hook_osaurus_skill_tools.py).
    @Test func toolEventInputShapeIsPinned() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let runtime = try failureRuntime(sandbox)
        let common: Set<String> = [
            "hook_event_name", "cwd", "origin", "session_id", "tool_name", "tool_input", "tool_use_id",
            "duration_ms",
        ]
        let optional: Set<String> = ["model", "osaurus_agent_id"]
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_shape")
            try fixture.register(tool)
            func call() async throws {
                _ = try await HookService.$runtimeOverride.withValue(runtime) {
                    try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: "{}")
                }
            }
            try await call()
            tool.failure = { throw HookProbeError() }
            try await call()
            let inputs = sandbox.loggedInputs
            try #require(inputs.count == 2)
            #expect(Set(inputs[0].keys).subtracting(optional) == common.union(["tool_response"]))
            #expect(Set(inputs[1].keys).subtracting(optional) == common.union(["error", "is_interrupt"]))
            let response = try #require(inputs[0]["tool_response"] as? [String: Any])
            #expect(response["ok"] as? Bool == true)
            #expect((response["result"] as? [String: Any])?["text"] as? String == "ran")
            let error = try #require(inputs[1]["error"] as? String)
            #expect(error.hasPrefix(#"{"ok":false,"#))
        }
    }

    @Test func aNonZeroExitFiresOnlyPostToolUseFailure() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let runtime = try failureRuntime(sandbox)
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_exit")
            try fixture.register(tool)
            func call(_ payload: [String: any Sendable]) async throws -> String {
                let envelope = ToolEnvelope.success(tool: tool.name, result: payload)
                tool.failure = { envelope }
                return try await HookService.$runtimeOverride.withValue(runtime) {
                    try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: "{}")
                }
            }
            let failed = try await call(["exit_code": 2, "stderr": "no such thing", "stdout": "partial"])
            #expect(ToolEnvelope.isSuccess(failed))
            #expect(failed.contains("failure note"))
            #expect(sandbox.loggedInputs.count == 1)
            #expect(sandbox.loggedInputs.first?["hook_event_name"] as? String == "PostToolUseFailure")
            #expect(sandbox.loggedInputs.first?["error"] as? String == "Exit code 2\nno such thing\npartial")

            // A clean exit, and a command the person stopped, are not failures.
            _ = try await call(["exit_code": 0, "stdout": "fine"])
            _ = try await call(["exit_code": 15, "killed_by": "user"])
            let later = sandbox.loggedInputs.dropFirst().compactMap { $0["hook_event_name"] as? String }
            #expect(later == ["PostToolUse", "PostToolUse"])
        }
    }

    @Test func aSlowFailureHookIsCutOffAtItsTimeoutAndHooksOffRunsNothing() async throws {
        let sandbox = try HookSandbox()
        defer { sandbox.remove() }
        let slow = try sandbox.script("slow.sh", "sleep 30")
        let runtime = try sandbox.writeConfig(
            #"{"hooks": {"PostToolUseFailure": [{"hooks": [{"type": "command", "command": "\#(slow)", "timeout": 1}]}]}}"#
        )
        try await DynamicToolProbeFixture.run { fixture in
            let tool = HookProbeTool(name: "hook_probe_slow")
            tool.failure = { throw HookProbeError() }
            try fixture.register(tool)
            func call(_ runtime: HookRuntime) async throws -> String {
                try await HookService.$runtimeOverride.withValue(runtime) {
                    try await ToolRegistry.shared.execute(name: tool.name, argumentsJSON: "{}")
                }
            }
            var off = runtime
            off.enabled = false
            let untouched = try await call(off)
            #expect(sandbox.loggedInputs.isEmpty)

            let started = Date()
            let result = try await call(runtime)
            // 1 s timeout, then at most the kill and drain graces.
            #expect(Date().timeIntervalSince(started) < 10)
            #expect(sandbox.loggedInputs.count == 1)
            #expect(result == untouched)
        }
    }

    @Test func testProcessesNeverReadTheRealHooksFile() {
        let real = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".osaurus/config/hooks.json")
        #expect(HookService.configuration(at: real) == .empty)
        // With no override the default file sits under the test root.
        #expect(!TestProcessIsolation.isRealData(HookService.defaultConfigURL()))
    }
}
