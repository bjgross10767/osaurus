//
//  ClaudeCodeStreamDecoderTests.swift
//  osaurusTests
//
//  Decoder coverage against the real `claude --output-format stream-json`
//  wire shapes (captured from CLI 2.1.212). Token-free — no subprocess.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Claude Code stream decoder")
struct ClaudeCodeStreamDecoderTests {

    private func decode(_ lines: [String]) -> [ClaudeCodeStreamEvent] {
        var decoder = ClaudeCodeStreamDecoder()
        var events: [ClaudeCodeStreamEvent] = []
        for line in lines {
            events.append(contentsOf: decoder.decode(line: Data(line.utf8)))
        }
        return events
    }

    @Test func textDeltasBecomeVisibleText() {
        let events = decode([
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"h"}}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ello"}}}"#,
        ])
        #expect(events == [.text("h"), .text("ello")])
    }

    /// The `assistant` frame repeats the whole message the deltas already
    /// carried. Emitting both would double every answer in the chat.
    @Test func assembledAssistantMessageIsDropped() {
        let events = decode([
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hello"}}}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"hello"}]}}"#,
        ])
        #expect(events == [.text("hello")])
    }

    @Test func thinkingDeltasBecomeReasoningNotText() {
        let events = decode([
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"weighing it"}}}"#
        ])
        #expect(events == [.reasoning("weighing it")])
    }

    /// `signature_delta` carries a base64 thinking signature. Treating every
    /// `content_block_delta` as prose would dump that blob into the chat.
    @Test func signatureDeltaIsDropped() {
        let events = decode([
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"EuACCokBCBAYAipA"}}}"#
        ])
        #expect(events.isEmpty)
    }

    /// `input_json_delta` carries raw tool arguments, which the sanitized
    /// trace contract says never leave the CLI.
    @Test func toolArgumentDeltasAreDropped() {
        let events = decode([
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"/etc"}}}"#
        ])
        #expect(events.isEmpty)
    }

    @Test func toolUseStartEmitsStartedTrace() {
        let events = decode([
            #"{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_01","name":"Read","input":{}}}}"#
        ])
        guard case .toolTrace(let trace)? = events.first else {
            Issue.record("expected a tool trace, got \(events)")
            return
        }
        #expect(trace.phase == "started")
        #expect(trace.name == "Read")
        #expect(trace.callId == "toolu_01")
        #expect(trace.isError == false)
        #expect(trace.endRun == false)
    }

    /// `tool_result` carries only `tool_use_id`, so the decoder has to
    /// remember the name from the matching `tool_use` start.
    @Test func toolResultResolvesNameFromEarlierStart() {
        let events = decode([
            #"{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_01","name":"Bash","input":{}}}}"#,
            #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","is_error":true,"tool_use_id":"toolu_01","content":"denied"}]}}"#,
        ])
        #expect(events.count == 3)
        #expect(events[1] == .toolResult(.init(callId: "toolu_01", isError: true, output: "denied")))
        guard case .toolTrace(let trace)? = events.last else {
            Issue.record("expected a tool trace, got \(events)")
            return
        }
        #expect(trace.phase == "completed")
        #expect(trace.name == "Bash")
        #expect(trace.callId == "toolu_01")
        #expect(trace.isError)
    }

    /// Captured from CLI 2.1.308 under `--permission-mode dontAsk`.
    @Test func permissionDenialBecomesADeniedEvent() {
        let denial =
            "Permission to use Write has been denied because Claude Code is running in don't ask mode. IMPORTANT: You *may* attempt to accomplish this action using other tools."
        let events = decode([
            #"{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_02","name":"Write","input":{}}}}"#,
            #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","is_error":true,"tool_use_id":"toolu_02","content":"\#(denial)"}]}}"#,
        ])
        #expect(events.count == 3)
        #expect(events.last == .toolDenied(callId: "toolu_02", name: "Write"))
    }

    @Test func olderDenialWordingAndTextBlockContentAreRecognized() {
        let events = decode([
            #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","is_error":true,"tool_use_id":"toolu_03","content":[{"type":"text","text":"Claude requested permissions to use Bash, but you haven't granted it yet."}]}]}}"#
        ])
        #expect(events.count == 2 && events.last == .toolDenied(callId: "toolu_03", name: ""))
    }

    /// Only a failed result is a denial; a successful one quoting the same
    /// words (a `grep` over a log, say) stays a normal completion.
    @Test func denialWordingInASuccessfulResultIsNotADenial() {
        let events = decode([
            #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","is_error":false,"tool_use_id":"toolu_04","content":"Permission to use Write has been denied"}]}}"#
        ])
        guard case .toolTrace(let trace)? = events.last else {
            Issue.record("expected a tool trace, got \(events)")
            return
        }
        #expect(!trace.isError)
    }

    @Test func resultFrameEmitsStatsAndEndsTheRun() {
        let events = decode([
            #"{"type":"result","subtype":"success","is_error":false,"duration_ms":2000,"stop_reason":"end_turn","usage":{"output_tokens":40}}"#
        ])
        #expect(events.count == 2)

        guard case .toolTrace(let trace) = events[0] else {
            Issue.record("expected a terminal tool trace, got \(events[0])")
            return
        }
        #expect(trace.endRun)

        guard case .stats(let tokens, let tps, let stop, _) = events[1] else {
            Issue.record("expected stats, got \(events[1])")
            return
        }
        #expect(tokens == 40)
        // 40 tokens over 2000 ms.
        #expect(abs(tps - 20.0) < 0.001)
        #expect(stop == "end_turn")
    }

    /// The terminal `result` frame doesn't always repeat `stop_reason`, so the
    /// decoder keeps the one `message_delta` reported.
    @Test func stopReasonFallsBackToMessageDelta() {
        let events = decode([
            #"{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"max_tokens"},"usage":{"output_tokens":9}}}"#,
            #"{"type":"result","subtype":"success","is_error":false,"duration_ms":1000,"usage":{"output_tokens":9}}"#,
        ])
        guard case .stats(_, _, let stop, _) = events.last else {
            Issue.record("expected stats, got \(String(describing: events.last))")
            return
        }
        #expect(stop == "max_tokens")
    }

    @Test func statsPreferAPIGenerationDuration() {
        let events = decode([
            #"{"type":"result","subtype":"success","is_error":false,"duration_ms":10000,"duration_api_ms":2000,"usage":{"output_tokens":40}}"#
        ])
        guard case .stats(let tokens, let tps, _, _)? = events.last else {
            Issue.record("expected stats, got \(String(describing: events.last))")
            return
        }
        #expect(tokens == 40)
        #expect(abs(tps - 20.0) < 0.001)
    }

    @Test func statsSumPromptTokensWithCacheReads() {
        let events = decode([
            #"{"type":"result","subtype":"success","is_error":false,"duration_ms":1000,"usage":{"input_tokens":12,"cache_creation_input_tokens":300,"cache_read_input_tokens":4000,"output_tokens":9}}"#,
            #"{"type":"result","subtype":"success","is_error":false,"duration_ms":1000,"usage":{"output_tokens":9}}"#,
        ])
        let prompts = events.compactMap { event -> Int?? in
            guard case .stats(_, _, _, let prompt) = event else { return nil }
            return prompt
        }
        #expect(prompts == [4312, nil])
    }

    @Test func errorResultSurfacesFailure() {
        let events = decode([
            #"{"type":"result","subtype":"error_during_execution","is_error":true,"duration_ms":10,"result":"upstream exploded","usage":{"output_tokens":0}}"#
        ])
        #expect(events.contains { if case .failure("upstream exploded") = $0 { return true } else { return false } })
    }

    @Test func rateLimitEventIsSurfaced() {
        let events = decode([
            #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","resetsAt":1785355200,"utilization":0.82}}"#
        ])
        guard case .rateLimit(let status, let utilization, let resetsAt, let type)? = events.first else {
            Issue.record("expected a rate limit event, got \(events)")
            return
        }
        #expect(status == "allowed_warning")
        #expect(abs((utilization ?? -1) - 0.82) < 0.001)
        #expect(resetsAt == Date(timeIntervalSince1970: 1_785_355_200))
        #expect(type == nil)
    }

    /// The shape CLI 2.1.356 sends: usage per window, none at the top level.
    @Test func rateLimitEventReadsEachUnifiedWindow() {
        let events = decode([
            #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1798207200,"rateLimitType":"seven_day","unifiedWindows":{"seven_day":{"utilization":0.49,"resetsAt":1798207200,"status":"allowed"},"five_hour":{"utilization":0.9,"resetsAt":1798128000,"status":"allowed_warning"},"odd":7},"usageScopes":{"others":{"x":{"utilization":0.16}}}}}"#
        ])
        #expect(
            events == [
                .rateLimit(
                    status: "allowed",
                    utilization: 0.49,
                    resetsAt: Date(timeIntervalSince1970: 1_798_207_200),
                    rateLimitType: "seven_day"
                ),
                .rateLimitWindow(
                    status: "allowed_warning",
                    utilization: 0.9,
                    resetsAt: Date(timeIntervalSince1970: 1_798_128_000),
                    rateLimitType: "five_hour"
                ),
            ]
        )
    }

    @Test func rateLimitEventCarriesWindowType() {
        let events = decode([
            #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1785355200,"rateLimitType":"five_hour"},"uuid":"u","session_id":"s"}"#,
            #"{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","utilization":1,"rateLimitType":"seven_day"}}"#,
        ])
        guard events.count == 2,
            case .rateLimit("allowed", let u1, let r1, "five_hour") = events[0],
            case .rateLimit("rejected", let u2, let r2, "seven_day") = events[1]
        else {
            Issue.record("unexpected events \(events)")
            return
        }
        #expect(u1 == nil)
        #expect(r1 == Date(timeIntervalSince1970: 1_785_355_200))
        #expect(u2 == 1)
        #expect(r2 == nil)
    }

    @Test func initFrameCapturesSessionId() {
        var decoder = ClaudeCodeStreamDecoder()
        _ = decoder.decode(
            line: Data(#"{"type":"system","subtype":"init","session_id":"abc-123","tools":[]}"#.utf8)
        )
        #expect(decoder.sessionId == "abc-123")
    }

    /// A frame from a newer CLI must not fail the user's turn.
    @Test func unknownAndMalformedLinesAreIgnored() {
        let events = decode([
            "",
            "not json at all",
            #"{"type":"some_future_frame","payload":{"a":1}}"#,
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ok"}}}"#,
        ])
        #expect(events == [.text("ok")])
    }

    /// The wire is NDJSON, so a JSON string containing a literal `\n` escape
    /// must not be mistaken for a frame boundary.
    @Test func escapedNewlinesInsideTextSurvive() {
        let events = decode([
            #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"line1\nline2"}}}"#
        ])
        #expect(events == [.text("line1\nline2")])
    }

    // MARK: - Whose turn a result ends

    /// Recorded from CLI 2.1.356, cut to the fields read here.
    @Test func resultSaysWhichMessagesItAnsweredAndWhatStartedTheTurn() {
        typealias End = ClaudeCodeStreamDecoder.TurnEnd
        let cases: [(String, End, selfStarted: Bool)] = [
            // A reply to a sent message.
            (
                #"{"type":"result","subtype":"success","is_error":false,"num_turns":2,"result":"STARTED","user_message_uuid":"m1","user_message_uuids":["m1"]}"#,
                End(origin: nil, messageIds: ["m1"], isEmpty: false), false
            ),
            // A finished shell task's turn that took a sent message in.
            (
                #"{"type":"result","subtype":"success","is_error":false,"num_turns":2,"result":"FOLLOWUP\n\nPINEAPPLE","origin":{"kind":"task-notification","producer":"session-task","runId":"0my1pvkza-d6d13349"},"user_message_uuid":"m2","user_message_uuids":["m2"]}"#,
                End(origin: "task-notification", messageIds: ["m2"], isEmpty: false), true
            ),
            // The first of two completions answered together.
            (
                #"{"type":"result","subtype":"success","is_error":false,"num_turns":0,"result":"","origin":{"kind":"task-notification","producer":"session-task","runId":"0my1pvkv8-3c7c6db5"}}"#,
                End(origin: "task-notification", messageIds: [], isEmpty: true), true
            ),
            // A finished subagent's report.
            (
                #"{"type":"result","subtype":"success","is_error":false,"num_turns":1,"result":"DONE","origin":{"kind":"peer","from":"a7f57e7bd2854bf43","senderTaskId":"a7f57e7bd2854bf43","handback":true}}"#,
                End(origin: "peer", messageIds: [], isEmpty: false), true
            ),
            // Before 2.1.259 only the single field.
            (
                #"{"type":"result","subtype":"success","is_error":false,"user_message_uuid":"m1"}"#,
                End(origin: nil, messageIds: ["m1"], isEmpty: false), false
            ),
        ]
        for (line, expected, selfStarted) in cases {
            var decoder = ClaudeCodeStreamDecoder()
            _ = decoder.decode(line: Data(line.utf8))
            #expect(decoder.lastTurnEnd == expected)
            #expect(decoder.lastTurnEnd?.isSelfStarted == selfStarted)
        }
    }

    @Test func aTurnRunsFromInitToResultAndSubagentFramesDontCount() {
        var decoder = ClaudeCodeStreamDecoder()
        func decode(_ line: String) { _ = decoder.decode(line: Data(line.utf8)) }
        decode(#"{"type":"system","subtype":"init","session_id":"s"}"#)
        #expect(decoder.isTurnRunning)
        decode(#"{"type":"result","subtype":"success","is_error":false}"#)
        #expect(!decoder.isTurnRunning)
        decode(
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t"}]},"parent_tool_use_id":"toolu_1"}"#)
        decode(#"{"type":"stream_event","event":{"type":"message_start"},"parent_tool_use_id":"toolu_1"}"#)
        #expect(!decoder.isTurnRunning)
        decode(#"{"type":"stream_event","event":{"type":"message_start"},"parent_tool_use_id":null}"#)
        #expect(decoder.isTurnRunning)
    }

    @Test func anInterruptReceiptListsWhatWillStillRun() {
        var decoder = ClaudeCodeStreamDecoder()
        let receipt =
            #"{"type":"control_response","response":{"subtype":"success","request_id":"i1","response":{"still_queued":["m2"],"cancelled":["m1"]}}}"#
        #expect(decoder.decode(line: Data(receipt.utf8)) == [.interruptReceipt(stillQueued: ["m2"])])
        // Before 2.1.205 the answer is empty.
        let old = #"{"type":"control_response","response":{"subtype":"success","request_id":"i1"}}"#
        #expect(decoder.decode(line: Data(old.utf8)).isEmpty)
    }
}
