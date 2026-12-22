//
//  HookOutcomeTests.swift
//  osaurusTests
//
//  Exit-code and JSON-decision handling, and how several hooks combine,
//  following the Claude Code hooks reference.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Hook outcomes")
struct HookOutcomeTests {
    private func read(
        _ exitCode: Int32?,
        stdout: String = "",
        stderr: String = "",
        event: HookEventName = .preToolUse
    ) -> HookHandlerOutcome {
        HookHandlerOutcome.interpret(
            HookProcessResult(exitCode: exitCode, stdout: stdout, stderr: stderr),
            event: event
        )
    }

    @Test func exitZeroWithNothingIsNoDecision() {
        let outcome = read(0)
        #expect(outcome.failure == nil)
        #expect(PreToolUseHookResult.combine([outcome]).decision == nil)
    }

    @Test func exitTwoBlocksWithStderr() {
        let result = PreToolUseHookResult.combine([read(2, stderr: "no rm\n")])
        #expect(result.decision == .deny)
        #expect(result.reason == "no rm")
    }

    @Test func exitTwoStaysBlockedEvenWhenJSONAllows() {
        let json = #"{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow"}}"#
        let result = PreToolUseHookResult.combine([read(2, stdout: json, stderr: "blocked")])
        #expect(result.decision == .deny)
        #expect(result.reason == "blocked")
    }

    @Test func otherExitCodesFailOpen() {
        let outcome = read(1, stderr: "something broke")
        #expect(outcome.failure != nil)
        #expect(PreToolUseHookResult.combine([outcome]).decision == nil)
        #expect(
            HookHandlerOutcome.interpret(HookProcessResult(exitCode: nil, timedOut: true), event: .preToolUse)
                .failure == "timed out"
        )
        #expect(
            HookHandlerOutcome.interpret(HookProcessResult(exitCode: nil, launchError: "nope"), event: .stop)
                .failure != nil
        )
    }

    @Test func garbageJSONFailsOpen() {
        let outcome = read(0, stdout: "{not json}")
        #expect(outcome.failure != nil)
        #expect(PreToolUseHookResult.combine([outcome]).decision == nil)
        // A known field of the wrong type fails validation.
        let typed = read(0, stdout: #"{"decision": 5}"#, event: .stop)
        #expect(typed.failure != nil)
        #expect(StopHookResult.combine([typed]).continuation == nil)
    }

    @Test func validJSONDecidesWhateverTheExitCode() {
        let json =
            #"{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "db writes"}}"#
        let result = PreToolUseHookResult.combine([read(1, stdout: json)])
        #expect(result.decision == .deny)
        #expect(result.reason == "db writes")
    }

    @Test func preToolUsePrecedenceAndRewrite() {
        let allow =
            #"{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow", "updatedInput": {"path": "b"}}}"#
        let ask = #"{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "ask"}}"#
        let context = #"{"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": "prod"}}"#
        let allowOnly = PreToolUseHookResult.combine([read(0, stdout: allow), read(0, stdout: context)])
        #expect(allowOnly.decision == .allow)
        #expect(allowOnly.updatedInputJSON == #"{"path":"b"}"#)
        #expect(allowOnly.additionalContext == ["prod"])
        #expect(PreToolUseHookResult.combine([read(0, stdout: allow), read(0, stdout: ask)]).decision == .ask)
        let denied = PreToolUseHookResult.combine([read(0, stdout: allow), read(2, stderr: "x")])
        #expect(denied.decision == .deny)
        #expect(denied.updatedInputJSON == nil)
        // Deprecated top-level block reads as deny.
        #expect(
            PreToolUseHookResult.combine([read(0, stdout: #"{"decision": "block", "reason": "r"}"#)]).decision
                == .deny
        )
    }

    @Test func outputForAnotherEventIsIgnored() {
        let json = #"{"hookSpecificOutput": {"hookEventName": "PostToolUse", "permissionDecision": "deny"}}"#
        #expect(PreToolUseHookResult.combine([read(0, stdout: json)]).decision == nil)
    }

    @Test func userPromptSubmitBlocksAndAddsContext() {
        let plain = read(0, stdout: "branch: main", event: .userPromptSubmit)
        let context = PromptHookResult.combine([plain], canBlock: true)
        #expect(!context.blocked)
        #expect(context.additionalContext == ["branch: main"])

        let blocked = PromptHookResult.combine(
            [plain, read(0, stdout: #"{"decision": "block", "reason": "no secrets"}"#, event: .userPromptSubmit)],
            canBlock: true
        )
        #expect(blocked.blocked)
        #expect(blocked.blockReason == "no secrets")
        #expect(blocked.additionalContext.isEmpty)

        let exitTwo = PromptHookResult.combine([read(2, stderr: "nope", event: .userPromptSubmit)], canBlock: true)
        #expect(exitTwo.blocked && exitTwo.blockReason == "nope")
    }

    @Test func sessionStartNeverBlocks() {
        let result = PromptHookResult.combine(
            [read(2, stderr: "x", event: .sessionStart), read(0, stdout: "ctx", event: .sessionStart)],
            canBlock: false
        )
        #expect(!result.blocked)
        #expect(result.additionalContext == ["ctx"])
    }

    @Test func stopBlockContinuesAndContinueFalseWins() {
        let block = read(0, stdout: #"{"decision": "block", "reason": "tests fail"}"#, event: .stop)
        #expect(StopHookResult.combine([block]).continuation == "tests fail")
        #expect(StopHookResult.combine([read(2, stderr: "keep going", event: .stop)]).continuation == "keep going")
        let stop = read(0, stdout: #"{"continue": false, "stopReason": "done"}"#, event: .stop)
        #expect(StopHookResult.combine([block, stop]).continuation == nil)
        // Plain stdout on Stop is not context.
        #expect(StopHookResult.combine([read(0, stdout: "hello", event: .stop)]).continuation == nil)
    }

    @Test func stopExitTwoFromAMissingScriptDoesNotBlock() {
        let outcome = read(2, stderr: "/bin/sh: /nope.sh: No such file or directory", event: .stop)
        #expect(outcome.failure != nil)
        #expect(StopHookResult.combine([outcome]).continuation == nil)
    }

    @Test func postToolUseFeedbackAndReplacement() {
        let json =
            #"{"decision": "block", "reason": "lint failed", "hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": "see log", "updatedToolOutput": "[redacted]"}}"#
        let result = PostToolUseHookResult.combine([read(0, stdout: json, event: .postToolUse)])
        #expect(result.feedback == ["lint failed"])
        #expect(result.additionalContext == ["see log"])
        #expect(result.updatedToolOutput == "[redacted]")
    }

    @Test func contextAttachesToEnvelopeOrText() throws {
        let envelope = ToolEnvelope.success(tool: "t", text: "ok")
        let attached = HookService.attach(["note"], to: envelope)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(attached.utf8)) as? [String: Any]
        )
        #expect(object[HookService.resultContextKey] as? [String] == ["note"])
        #expect(object["ok"] as? Bool == true)
        #expect(HookService.attach(["note"], to: "plain") == "plain\n\n[hook context]\nnote")
        #expect(HookService.attach([], to: "plain") == "plain")
    }
}
