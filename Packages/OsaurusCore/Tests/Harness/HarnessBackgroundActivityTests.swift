//
//  HarnessBackgroundActivityTests.swift
//  osaurusTests
//
//  A harness chat keeps its running ring while the process still works
//  after its turn: Claude Code's `background_tasks_changed` set, and a turn
//  it starts itself to handle a finished background task.
//

import Foundation
import Testing
import os

@testable import OsaurusCore

@Suite("Harness background activity")
struct HarnessBackgroundActivityTests {

    private static func tasksFrame(_ entries: String) -> String {
        #"{"type":"system","subtype":"background_tasks_changed","tasks":["# + entries
            + #"],"uuid":"u","session_id":"s"}"#
    }

    // MARK: - Stream signal

    @Test func backgroundTasksFrameCarriesTheLiveSetWithoutAmbientTasks() {
        var decoder = ClaudeCodeStreamDecoder()
        let line = Self.tasksFrame(
            #"{"task_id":"b1","task_type":"local_bash","description":"pytest -q"},"#
                + #"{"task_id":"s1","task_type":"local_agent","subagent_type":"general-purpose","description":"x"},"#
                + #"{"task_id":"w1","task_type":"local_bash","description":"watch","ambient":true}"#
        )
        #expect(decoder.decode(line: Data(line.utf8)) == [.backgroundTasks(["b1", "s1"])])
        #expect(decoder.decode(line: Data(Self.tasksFrame("").utf8)) == [.backgroundTasks([])])
    }

    @Test func aFrameWithoutTasksAndOtherSystemFramesAreIgnored() {
        var decoder = ClaudeCodeStreamDecoder()
        let lines = [
            #"{"type":"system","subtype":"background_tasks_changed"}"#,
            #"{"type":"system","subtype":"task_started","task_id":"b1","description":"pytest"}"#,
            #"{"type":"system","subtype":"task_progress","task_id":"b1","description":"pytest"}"#,
        ]
        for line in lines {
            #expect(decoder.decode(line: Data(line.utf8)).isEmpty)
        }
    }

    /// Claude Code answers a finished background task in a turn of its own;
    /// an ambient task, or a resumed process closing an earlier process's
    /// task, starts none.
    @Test func taskNotificationAnnouncesAFollowUpTurn() {
        var decoder = ClaudeCodeStreamDecoder()
        let done =
            #"{"type":"system","subtype":"task_notification","task_id":"b1","status":"completed","output_file":"f","summary":"ok"}"#
        let ambient =
            #"{"type":"system","subtype":"task_notification","task_id":"w1","status":"stopped","output_file":"f","summary":"","ambient":true}"#
        let resumed =
            #"{"type":"system","subtype":"task_notification","task_id":"b0","status":"stopped","reason":"unfinished_at_resume","output_file":"f","summary":""}"#
        #expect(decoder.decode(line: Data(done.utf8)) == [.backgroundTaskEnded])
        #expect(decoder.decode(line: Data(ambient.utf8)).isEmpty)
        #expect(decoder.decode(line: Data(resumed.utf8)).isEmpty)
    }

    @Test func codecOwesAFollowUpUntilTheNextResult() {
        let codec = ClaudeCodeHarnessCodec(runtimeName: "Claude Code")
        _ = HarnessFixtures.decodeAll(
            codec,
            [
                #"{"type":"system","subtype":"task_notification","task_id":"b1","status":"failed","output_file":"f","summary":"x"}"#
            ]
        )
        #expect(codec.awaitsBackgroundFollowUp)
        let ended = HarnessFixtures.decodeAll(
            codec,
            [#"{"type":"result","subtype":"success","is_error":false,"usage":{"output_tokens":3}}"#]
        )
        #expect(ended.events.last == .turnCompleted)
        #expect(!codec.awaitsBackgroundFollowUp)
    }

    @Test func codecKeepsTheLatestSetAndShowsNothingInTheChat() {
        let codec = ClaudeCodeHarnessCodec(runtimeName: "Claude Code")
        #expect(codec.liveBackgroundTaskIds.isEmpty)

        let started = HarnessFixtures.decodeAll(
            codec,
            [Self.tasksFrame(#"{"task_id":"b1","task_type":"local_bash","description":"pytest"}"#)]
        )
        #expect(started.events.isEmpty)
        #expect(started.replies.isEmpty)
        #expect(codec.liveBackgroundTaskIds == ["b1"])

        _ = HarnessFixtures.decodeAll(codec, [Self.tasksFrame("")])
        #expect(codec.liveBackgroundTaskIds.isEmpty)
    }

    // MARK: - Activity state

    @Test func liveTasksAreActiveUntilTheSetEmpties() {
        var activity = HarnessBackgroundActivity()
        #expect(!activity.isActive)
        activity.noteCodec(liveTasks: ["b1"], awaitsFollowUp: false, duringTurn: false)
        #expect(activity.isActive)
        // Tasks count during a turn too, so the ring holds once it ends.
        activity.noteCodec(liveTasks: ["b1"], awaitsFollowUp: false, duringTurn: true)
        #expect(activity.isActive)
        activity.noteCodec(liveTasks: [], awaitsFollowUp: false, duringTurn: false)
        #expect(!activity.isActive)
    }

    /// The task leaves the live set before the turn answering it streams
    /// anything; the ring must not blink off in between.
    @Test func anOwedFollowUpHoldsOutsideATurnOnly() {
        var activity = HarnessBackgroundActivity()
        activity.noteCodec(liveTasks: [], awaitsFollowUp: true, duringTurn: false)
        #expect(activity.isActive)
        activity.noteCodec(liveTasks: [], awaitsFollowUp: true, duringTurn: true)
        #expect(!activity.isActive)
    }

    @Test func outputOutsideATurnIsAnUnpromptedTurnUntilItEnds() {
        var activity = HarnessBackgroundActivity()
        activity.note(.notice("rate limit", isError: false), duringTurn: false)
        #expect(!activity.isActive)

        activity.note(.text("The tests passed."), duringTurn: false)
        #expect(activity.isActive)
        activity.note(.stats(outputTokens: 4, tokensPerSecond: 1, stopReason: nil), duringTurn: false)
        #expect(activity.isActive)
        activity.note(.turnCompleted, duringTurn: false)
        #expect(!activity.isActive)

        activity.note(.toolStarted(callId: "c", name: "Bash"), duringTurn: false)
        activity.note(.turnFailed(.exited(runtime: "Claude Code", code: 1, stderrTail: "")), duringTurn: false)
        #expect(!activity.isActive)
    }

    @Test func aTurnOsaurusSentClosesAnUnpromptedOne() {
        var activity = HarnessBackgroundActivity()
        activity.note(.reasoning("hm"), duringTurn: false)
        activity.note(.text("hello"), duringTurn: true)
        #expect(!activity.isActive)
    }

    @Test func resetForgetsEverything() {
        var activity = HarnessBackgroundActivity()
        activity.noteCodec(liveTasks: ["b1"], awaitsFollowUp: true, duringTurn: false)
        activity.note(.text("x"), duringTurn: false)
        activity.reset()
        #expect(activity == HarnessBackgroundActivity())
    }
}

/// Drives a real `HarnessSession` against a fake `claude` that reports
/// background tasks the way Claude Code's stream-json output does.
@Suite("Harness background activity session", .serialized)
struct HarnessBackgroundActivitySessionTests {

    /// Collects what the session hands its activity sink, in order.
    private final class Sink: Sendable {
        private let reports = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        var values: [Bool] { reports.withLock { $0 } }
        func record(_ active: Bool) { reports.withLock { $0.append(active) } }
    }

    /// `bgwork`: one background task (plus an ambient one) reported before
    /// the turn's result. Then, each step waiting for its file: the task ends
    /// (`$FAKE_RELEASE`), the CLI's follow-up turn streams text
    /// (`$FAKE_RELEASE_TURN`) and ends (`$FAKE_RELEASE_DONE`). `ambient`:
    /// only an ambient task. Anything else: a plain result.
    static let fakeClaudeScript = #"""
        #!/bin/sh
        result() {
          printf '{"type":"result","subtype":"success","is_error":false,"usage":{"output_tokens":1}}\n'
        }
        main=$$
        # Polls for a file; gives up once the main loop has exited.
        wait_for() {
          while [ ! -f "$1" ]; do kill -0 "$main" 2>/dev/null || exit 0; sleep 0.05; done
        }
        tasks() {
          printf '{"type":"system","subtype":"background_tasks_changed","tasks":[%s]}\n' "$1"
        }
        while IFS= read -r line; do
          case "$line" in
            *bgwork*)
              tasks '{"task_id":"b1","task_type":"local_bash","description":"pytest"},{"task_id":"w1","task_type":"local_bash","description":"watch","ambient":true}'
              result
              (
                wait_for "$FAKE_RELEASE"
                printf '{"type":"system","subtype":"task_notification","task_id":"b1","status":"completed","output_file":"f","summary":"ok"}\n'
                tasks ''
                wait_for "$FAKE_RELEASE_TURN"
                printf '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"tests passed"}}}\n'
                wait_for "$FAKE_RELEASE_DONE"
                result
              ) & ;;
            *ambient*)
              tasks '{"task_id":"w1","task_type":"local_bash","description":"watch","ambient":true}'
              result ;;
            *'"type":"user"'*)
              result ;;
          esac
        done
        """#

    private struct Fixture {
        let directory: URL
        let runtime: HarnessRuntime
        let release: URL
        let releaseTurn: URL
        let releaseDone: URL

        init() throws {
            directory = try HarnessFixtures.temporaryDirectory("harness-bg")
            let script = try HarnessFixtures.writeExecutable(
                HarnessBackgroundActivitySessionTests.fakeClaudeScript,
                named: "claude",
                in: directory
            )
            release = directory.appendingPathComponent("release")
            releaseTurn = directory.appendingPathComponent("release-turn")
            releaseDone = directory.appendingPathComponent("release-done")
            runtime = HarnessRuntime(
                name: "Fake Claude",
                kind: .claudeCode,
                executable: script.path,
                environment: [
                    "FAKE_RELEASE": release.path,
                    "FAKE_RELEASE_TURN": releaseTurn.path,
                    "FAKE_RELEASE_DONE": releaseDone.path,
                ]
            )
        }

        func context(chatId: UUID) -> HarnessLaunchContext {
            HarnessFixtures.context(
                runtime: runtime,
                chatId: chatId,
                workingDirectory: directory,
                sessionMode: .forceNew
            )
        }

        func touch(_ url: URL) {
            FileManager.default.createFile(atPath: url.path, contents: Data())
        }
    }

    private func send(_ text: String, on session: HarnessSession, context: HarnessLaunchContext) async throws {
        _ = try await HarnessFixtures.collect(session.send(HarnessUserMessage(text: text), context: context))
    }

    private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0 ..< 200 {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return false
    }

    @Test func backgroundTaskKeepsTheChatRunningUntilItAndItsFollowUpEnd() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let sink = Sink()
        let chatId = UUID()
        let session = HarnessSession(chatId: chatId) { id, active in
            if id == chatId { sink.record(active) }
        }
        defer { Task { await session.close(grace: 1) } }

        try await send("bgwork", on: session, context: fixture.context(chatId: chatId))
        // The turn is over; the background task is not.
        #expect(await session.isBusy == false)
        #expect(await session.hasBackgroundActivity)
        #expect(sink.values == [true])

        // Stop with no turn open leaves background work alone.
        await session.interrupt()
        #expect(await session.hasBackgroundActivity)

        // The task ends; the turn answering it hasn't streamed yet.
        fixture.touch(fixture.release)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await session.hasBackgroundActivity)

        // Claude Code answers it in a turn of its own: still running.
        fixture.touch(fixture.releaseTurn)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await session.hasBackgroundActivity)

        fixture.touch(fixture.releaseDone)
        #expect(await eventually { await session.hasBackgroundActivity == false })
        // Every line is handled in order, so a blink in between would show
        // here as an extra false and true.
        #expect(sink.values == [true, false])
    }

    @Test func ambientTasksNeverShowTheRing() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let sink = Sink()
        let chatId = UUID()
        let session = HarnessSession(chatId: chatId) { _, active in sink.record(active) }

        try await send("ambient", on: session, context: fixture.context(chatId: chatId))
        #expect(await session.hasBackgroundActivity == false)
        await session.close(grace: 1)
        #expect(sink.values.isEmpty)
    }

    @Test func theProcessEndingStopsTheRing() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let sink = Sink()
        let chatId = UUID()
        let session = HarnessSession(chatId: chatId) { _, active in sink.record(active) }

        try await send("bgwork", on: session, context: fixture.context(chatId: chatId))
        #expect(sink.values == [true])
        await session.close(grace: 1)
        #expect(await session.hasBackgroundActivity == false)
        #expect(sink.values == [true, false])
    }
}

/// Turns Claude Code starts by itself, against a fake `claude` whose frames
/// each test writes.
@Suite("Harness own turns", .serialized)
struct HarnessOwnTurnSessionTests {
    private func open(_ text: String, on session: HarnessSession, _ claude: ScriptedClaude) async throws
        -> Task<[HarnessEvent], Error>
    {
        let stream = try await session.send(
            HarnessUserMessage(text: text), context: claude.context(chatId: session.chatId))
        return Task { try await HarnessFixtures.collect(stream) }
    }

    /// Recorded on a resumed process: it closes an old task just before the
    /// person's message, and that empty result came first.
    @Test func aTaskResultBeforeTheAnswerDoesNotEndThePersonsTurn() async throws {
        let claude = try ScriptedClaude()
        defer { claude.remove() }
        let session = HarnessSession(chatId: UUID()) { _, _ in }
        let reply = try await open("Say PINEAPPLE.", on: session, claude)
        let id = try await claude.message()
        try claude.emit(
            #"{"type":"system","subtype":"task_notification","task_id":"b0","status":"stopped","reason":"unfinished_at_resume","output_file":"","summary":"x"}"#,
            ScriptedClaude.initFrame,
            ScriptedClaude.result(origin: #"{"kind":"task-notification"}"#, turns: 0),
            ScriptedClaude.initFrame,
            ScriptedClaude.text("PINEAPPLE"),
            ScriptedClaude.result([id])
        )
        #expect(try await reply.value.visibleText == "PINEAPPLE")
        await session.close(grace: 1)
    }
}
