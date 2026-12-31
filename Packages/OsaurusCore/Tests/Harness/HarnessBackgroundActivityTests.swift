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

    // MARK: - A chat's limit

    @Test("a lifted limit waits for background work, a new one never does")
    func limitAndBackgroundWork() async throws {
        let claude = try ScriptedClaude()
        defer { claude.remove() }
        let session = HarnessSession(
            chatId: UUID(),
            unansweredGrace: 0.5,
            activitySink: { _, _ in },
            ownTurnSink: { _ in },
            subagentSink: { _, _ in }
        )
        var full = claude.context(chatId: session.chatId)
        full.claudeCode = ClaudeCodeAgentConfig(allowWrites: true, allowShell: true, allowOsaurusConfigWrites: true)
        var limited = full
        limited.claudeCode = full.claudeCode.limited
        limited.isLimited = true

        func turn(_ context: HarnessLaunchContext, message n: Int, process: Int, _ extra: String...) async throws {
            let stream = try await session.send(HarnessUserMessage(text: "m"), context: context)
            let id = try await claude.message(n, process: process)
            for line in extra { try claude.emit(line, process: process) }
            try claude.emit(
                ScriptedClaude.initFrame,
                ScriptedClaude.text("ok"),
                ScriptedClaude.result([id]),
                process: process
            )
            _ = try await HarnessFixtures.collect(stream)
        }
        let working = Self.tasksFrame(#"{"task_id":"s1","task_type":"local_agent","description":"x"}"#)

        // Lifted while a subagent runs: the same process takes the message.
        try await turn(limited, message: 1, process: 1, working)
        #expect(await session.hasBackgroundActivity)
        #expect(await session.isStillLimited(for: full))
        try await turn(full, message: 2, process: 1)
        // The work ended: now it gets the agent's own options.
        try claude.emit(Self.tasksFrame(""))
        for _ in 0 ..< 200 where await session.hasBackgroundActivity { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!(await session.isStillLimited(for: full)))
        try await turn(full, message: 1, process: 2, working)
        #expect(claude.arguments(process: 2).contains("Bash"))
        // A limited message never goes to a process that may do more.
        #expect(await session.hasBackgroundActivity)
        try await turn(limited, message: 1, process: 3)
        let tools = claude.arguments(process: 3).components(separatedBy: "--disallowedTools").first ?? ""
        let names = Set(tools.components(separatedBy: CharacterSet.letters.inverted))
        #expect(names.isDisjoint(with: ["Bash", "Edit", "Write", "NotebookEdit"]))
        await session.close(grace: 1)

        // More Osaurus tools than the full launch has is not less.
        #expect(limited.fingerprint.isLimitedForm(of: full.fingerprint))
        limited.osaurusToolNames = ["config_write"]
        #expect(!limited.fingerprint.isLimitedForm(of: full.fingerprint))
        full.osaurusToolNames = ["config_write", "file_read"]
        #expect(limited.fingerprint.isLimitedForm(of: full.fingerprint))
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
    private typealias Frame = ScriptedClaude

    /// Turns the session offered to a chat.
    private final class Offers: Sendable {
        private let turns = OSAllocatedUnfairLock<[HarnessOwnTurn]>(initialState: [])
        var all: [HarnessOwnTurn] { turns.withLock { $0 } }
        func add(_ turn: HarnessOwnTurn) { turns.withLock { $0.append(turn) } }
    }

    private struct Bench {
        let claude: ScriptedClaude
        let session: HarnessSession
        let offers = Offers()

        init(grace: TimeInterval = 30, silentGrace: TimeInterval = 300, exitDelay: Double = 0) throws {
            claude = try ScriptedClaude(exitDelay: exitDelay)
            session = HarnessSession(
                chatId: UUID(),
                unansweredGrace: grace,
                silentGrace: silentGrace,
                activitySink: { _, _ in },
                ownTurnSink: { [offers] in offers.add($0) }
            )
        }

        func open(_ text: String, systemPrompt: String? = nil) async throws -> Task<[HarnessEvent], Error> {
            let context = claude.context(chatId: session.chatId, systemPrompt: systemPrompt)
            let stream = try await session.send(HarnessUserMessage(text: text), context: context)
            return Task { try await HarnessFixtures.collect(stream) }
        }

        /// One finished exchange, so the process is up and idle.
        func start() async throws {
            let reply = try await open("go")
            try claude.emit(Frame.initFrame, Frame.result([try await claude.message()]))
            _ = try await reply.value
        }

        func close() async {
            await session.close(grace: 1)
            claude.remove()
        }
    }

    private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0 ..< 200 {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return false
    }

    // MARK: - One message at a time

    /// "Send now" while the process is still being replaced: the stopped
    /// message is never written, and the new one is alone.
    @Test func aMessageStoppedDuringTheLaunchNeverRuns() async throws {
        let bench = try Bench(exitDelay: 1)
        try await bench.start()
        let stopped = Task { try await bench.open("STOPPED", systemPrompt: "changed") }
        try await Task.sleep(for: .milliseconds(300))
        stopped.cancel()
        let reply = try await bench.open("NEW", systemPrompt: "changed")
        let id = try await bench.claude.message(process: 2)
        try bench.claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([id]), process: 2)
        #expect(try await reply.value.visibleText == "ok")
        await #expect(throws: CancellationError.self) { _ = try await stopped.value }
        try await Task.sleep(for: .milliseconds(300))
        let written = "\(bench.claude.received(process: 2))"
        #expect(written.contains("NEW") && !written.contains("STOPPED"))
        #expect(bench.claude.received(process: 3).isEmpty)
        await bench.close()
    }

    /// The run that was stopped lets go of its reply a moment later.
    @Test func aMessageRightAfterAStopWaitsForTheStoppedOne() async throws {
        let bench = try Bench()
        try await bench.start()
        let context = bench.claude.context(chatId: bench.session.chatId)
        var stream: AsyncThrowingStream<HarnessEvent, Error>? =
            try await bench.session.send(HarnessUserMessage(text: "one"), context: context)
        let first = try await bench.claude.message(2)
        let next = Task { try await bench.open("two") }
        try await Task.sleep(for: .milliseconds(200))
        #expect(stream != nil)
        stream = nil
        #expect(
            await eventually {
                bench.claude.received().contains { $0["type"] as? String == "control_request" }
            }
        )
        try bench.claude.emit(Frame.initFrame, Frame.result([first], error: "aborted"))
        let reply = try await next.value
        let second = try await bench.claude.message(3)
        try bench.claude.emit(Frame.initFrame, Frame.text("ok"), Frame.result([second]))
        #expect(try await reply.value.visibleText == "ok")
        await bench.close()
    }

    // MARK: - The person's turn ends on its own result

    /// Recorded on a resumed process: it closes an old task just before the
    /// person's message, and that empty result came first.
    @Test func aTaskResultBeforeTheAnswerDoesNotEndThePersonsTurn() async throws {
        let bench = try Bench()
        let reply = try await bench.open("Say PINEAPPLE.")
        let id = try await bench.claude.message()
        try bench.claude.emit(
            #"{"type":"system","subtype":"task_notification","task_id":"b0","status":"stopped","reason":"unfinished_at_resume","output_file":"","summary":"x"}"#,
            Frame.initFrame,
            Frame.result(origin: #"{"kind":"task-notification"}"#, turns: 0),
            Frame.initFrame,
            Frame.text("PINEAPPLE"),
            Frame.result([id])
        )
        #expect(try await reply.value.visibleText == "PINEAPPLE")
        await bench.close()
    }

    /// Also when that turn did run, failed, or answered a subagent, whose
    /// report has another origin.
    @Test(arguments: [ScriptedClaude.taskOrigin, ScriptedClaude.subagentOrigin], [nil, "API Error"])
    func anotherTurnsResultDoesNotEndOrFailThePersonsTurn(origin: String, error: String?) async throws {
        let bench = try Bench()
        let reply = try await bench.open("hello")
        let id = try await bench.claude.message()
        try bench.claude.emit(
            Frame.initFrame,
            Frame.text("tasks done. "),
            Frame.result(origin: origin, error: error),
            Frame.initFrame,
            Frame.text("hi"),
            Frame.result([id])
        )
        let events = try await reply.value
        #expect(events.visibleText == "tasks done. hi")
        #expect(events.filter { if case .stats = $0 { return true } else { return false } }.count == 1)
        #expect(bench.offers.all.isEmpty)
        await bench.close()
    }

    /// Commands, blocked prompts and errors: a result with no origin ends
    /// the turn, whether or not it lists the message.
    @Test func aResultWithoutAnOriginEndsTheTurn() async throws {
        let bench = try Bench()
        let first = try await bench.open("/cost")
        _ = try await bench.claude.message()
        try bench.claude.emit(Frame.result(turns: 0))
        #expect(try await first.value.visibleText.isEmpty)

        let second = try await bench.open("hello")
        let id = try await bench.claude.message(2)
        try bench.claude.emit(Frame.result([id], error: "API Error"))
        await #expect(throws: HarnessError.self) { _ = try await second.value }
        await bench.close()
    }

    /// Recorded (CLI 2.1.356): the task ended as the person sent, so the CLI
    /// took the message into its own turn. That result has the task's
    /// origin and lists the message.
    @Test func aMessageTakenIntoAnOwnTurnEndsOnThatResult() async throws {
        let bench = try Bench()
        try await bench.start()
        try bench.claude.emit(Frame.taskEnded)
        let reply = try await bench.open("Also say the word PINEAPPLE.")
        let id = try await bench.claude.message(2)
        try bench.claude.emit(
            Frame.initFrame,
            Frame.text("FOLLOWUP PINEAPPLE"),
            Frame.result([id], origin: Frame.taskOrigin, turns: 2)
        )
        #expect(try await reply.value.visibleText == "FOLLOWUP PINEAPPLE")
        await bench.close()
    }

    /// A stopped turn's result that arrives late names only that message.
    @Test func aLateResultForAnEarlierMessageDoesNotEndTheNextTurn() async throws {
        let codec = ClaudeCodeHarnessCodec(runtimeName: "Claude Code")
        let first = HarnessFixtures.json(try codec.beginTurn(HarnessUserMessage(text: "a"))[0])["uuid"] as? String
        let second = HarnessFixtures.json(try codec.beginTurn(HarnessUserMessage(text: "b"))[0])["uuid"] as? String
        let a = try #require(first)
        let b = try #require(second)
        #expect(a != b)
        let late = HarnessFixtures.decodeAll(codec, [Frame.result([a], error: "aborted")]).events
        #expect(late == [.ownTurnEnded(error: nil, isEmpty: false)])
        #expect(HarnessFixtures.decodeAll(codec, [Frame.result([b])]).events.last == .turnCompleted)
    }

    // MARK: - A message that never gets a result

    /// A hook dropped the message while the CLI's own turn ran.
    @Test func aMessageWithoutAResultSettlesAndSaysSo() async throws {
        let bench = try Bench(grace: 0.3)
        let reply = try await bench.open("blocked")
        _ = try await bench.claude.message()
        try bench.claude.emit(Frame.initFrame, Frame.result(origin: Frame.taskOrigin, turns: 0))
        await #expect(throws: HarnessError.messageNotTaken(runtime: "Fake Claude")) { _ = try await reply.value }
        #expect(await bench.session.isBusy == false)
        // It may be sent again, so it is taken out of the CLI's queue.
        #expect(
            await eventually {
                (bench.claude.received().last?["request"] as? [String: Any])?["cancel_queued"] != nil
            }
        )
        await bench.close()
    }

    /// The process is up but never reads or answers the message.
    @Test func aSilentProcessFailsTheMessageAndIsReplaced() async throws {
        let bench = try Bench(silentGrace: 0.5)
        let reply = try await bench.open("hello")
        await #expect(throws: HarnessError.messageNotTaken(runtime: "Fake Claude")) { _ = try await reply.value }
        let second = try await bench.open("hello again")
        let id = try await bench.claude.message(process: 2)
        try bench.claude.emit(Frame.initFrame, Frame.text("hi"), Frame.result([id]), process: 2)
        #expect(try await second.value.visibleText == "hi")
        await bench.close()
    }

    // MARK: - Messages wait for the reply under way

    /// Another copy of the chat can send while a reply runs. Each message
    /// waits, and they go in the order they came.
    @Test func sendsDuringAReplyWaitAndGoInOrder() async throws {
        let bench = try Bench()
        let first = try await bench.open("one")
        let one = try await bench.claude.message()
        let second = Task { try await bench.open("two").value }
        try await Task.sleep(nanoseconds: 150_000_000)
        let third = Task { try await bench.open("three").value }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(bench.claude.messageIds() == [one])

        try bench.claude.emit(Frame.initFrame, Frame.text("1"), Frame.result([one]))
        #expect(try await first.value.visibleText == "1")
        let two = try await bench.claude.message(2)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(bench.claude.messageIds() == [one, two])
        try bench.claude.emit(Frame.initFrame, Frame.text("2"), Frame.result([two]))
        #expect(try await second.value.visibleText == "2")
        let three = try await bench.claude.message(3)
        try bench.claude.emit(Frame.initFrame, Frame.text("3"), Frame.result([three]))
        #expect(try await third.value.visibleText == "3")
        await bench.close()
    }

    /// Stop on a waiting message ends that message only.
    @Test func aStoppedWaitingMessageNeverRuns() async throws {
        let bench = try Bench()
        let first = try await bench.open("one")
        let one = try await bench.claude.message()
        let stopped = Task { try await bench.open("two").value }
        try await Task.sleep(nanoseconds: 150_000_000)
        let third = Task { try await bench.open("three").value }
        try await Task.sleep(nanoseconds: 150_000_000)
        stopped.cancel()
        await #expect(throws: CancellationError.self) { _ = try await stopped.value }

        try bench.claude.emit(Frame.initFrame, Frame.text("1"), Frame.result([one]))
        #expect(try await first.value.visibleText == "1")
        let three = try await bench.claude.message(2)
        try bench.claude.emit(Frame.initFrame, Frame.text("3"), Frame.result([three]))
        #expect(try await third.value.visibleText == "3")
        #expect(bench.claude.messageIds() == [one, three])
        await bench.close()
    }

    @Test func aWaitingMessageSurvivesTheProcess() async throws {
        let bench = try Bench()
        let first = try await bench.open("one")
        let one = try await bench.claude.message()
        // It may still be written to the process that is quitting. That has to
        // come back as "never got it", which the chat answers by sending again.
        let second = Task {
            while true {
                do {
                    return try await bench.open("two").value.visibleText
                } catch let error as HarnessError where error.canResend {
                    continue
                }
            }
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        try bench.claude.emit(
            Frame.initFrame,
            Frame.text("1"),
            Frame.result([one]).replacingOccurrences(of: one, with: "x")
        )
        try bench.claude.emit(Frame.exit)
        _ = try? await first.value
        let two = try await bench.claude.message(process: 2)
        try bench.claude.emit(Frame.initFrame, Frame.text("2"), Frame.result([two]), process: 2)
        #expect(try await second.value == "2")
        await bench.close()
    }

    /// Output of a turn of its own is no sign that the CLI has the message.
    @Test func aMessageCountsAsTakenOnceTheCLINamesIt() async throws {
        let bench = try Bench()
        let reply = try await bench.open("hello")
        let id = try await bench.claude.message()
        try bench.claude.emit(
            Frame.initFrame,
            Frame.text("task. "),
            Frame.result(origin: Frame.taskOrigin),
            Frame.initFrame,
            Frame.text("answer"),
            Frame.result([id])
        )
        let events = try await reply.value
        #expect(events.filter { $0 == .messageTaken }.count == 1)
        let taken = try #require(events.firstIndex(of: .messageTaken))
        #expect(taken > (events.lastIndex(of: .text("answer")) ?? .max))
        await bench.close()
    }

    /// Versions that send the origin but don't say they took the message in:
    /// the reply is there, and the turn settles without a word.
    @Test func anOlderCLIThatTookTheMessageInSettles() async throws {
        let bench = try Bench(grace: 0.3)
        let reply = try await bench.open("hello")
        _ = try await bench.claude.message()
        try bench.claude.emit(Frame.oldInitFrame, Frame.text("both answers"), Frame.result(origin: Frame.taskOrigin))
        let events = try await reply.value
        #expect(events.visibleText == "both answers")
        #expect(events.first == .messageTaken)
        await bench.close()
    }

    /// The bound only counts while nothing runs: a slow answer isn't cut off.
    @Test func aTurnThatBeganIsNeverCutOff() async throws {
        let bench = try Bench(grace: 0.3)
        let reply = try await bench.open("hello")
        let id = try await bench.claude.message()
        try bench.claude.emit(Frame.initFrame, Frame.result(origin: Frame.taskOrigin, turns: 0), Frame.initFrame)
        try await Task.sleep(nanoseconds: 900_000_000)
        #expect(await bench.session.isBusy)
        try bench.claude.emit(Frame.text("slow answer"), Frame.result([id]))
        #expect(try await reply.value.visibleText == "slow answer")
        await bench.close()
    }

    // MARK: - Stop

    /// Recorded (CLI 2.1.356): Stop before the turn began drops the message
    /// and gives a receipt, never a result.
    @Test func stopBeforeTheTurnBeginsSettlesOnTheReceipt() async throws {
        let bench = try Bench()
        let reply = try await bench.open("hello")
        let id = try await bench.claude.message()
        await bench.session.interrupt()
        #expect(await eventually { bench.claude.received().contains { $0["type"] as? String == "control_request" } })
        let request = bench.claude.received().last?["request"] as? [String: Any]
        #expect(request?["cancel_queued"] as? Bool == true)
        let started = Date()
        try bench.claude.emit(
            #"{"type":"control_response","response":{"subtype":"success","request_id":"i","response":{"still_queued":[],"cancelled":[""#
                + id + #""]}}}"#
        )
        #expect(try await !reply.value.contains(.messageTaken))
        #expect(Date().timeIntervalSince(started) < HarnessSession.interruptGrace / 2)
        #expect(await bench.session.hasLiveProcess)
        await bench.close()
    }

    @Test func stopWhileTheMessageWaitsBehindAnOwnTurnSettles() async throws {
        let bench = try Bench()
        let reply = try await bench.open("hello")
        _ = try await bench.claude.message()
        try bench.claude.emit(Frame.initFrame, Frame.text("working on the task"))
        #expect(await eventually { await bench.session.isBusy })
        await bench.session.interrupt()
        try bench.claude.emit(Frame.result(origin: Frame.taskOrigin, turns: 3, error: "aborted"))
        _ = try await reply.value
        #expect(await bench.session.isBusy == false)
        #expect(bench.offers.all.isEmpty)
        await bench.close()
    }

    // MARK: - Turns the CLI starts itself

    @Test func anOwnTurnIsOfferedOnceAndKeepsEveryEventUntilClaimed() async throws {
        let bench = try Bench()
        try await bench.start()
        try bench.claude.emit(
            Frame.taskEnded,
            Frame.initFrame,
            Frame.text("The tests "),
            Frame.text("passed."),
            Frame.result(origin: Frame.taskOrigin)
        )
        #expect(await eventually { await bench.session.isBusy == false && !bench.offers.all.isEmpty })
        #expect(bench.offers.all.count == 1)

        // Claimed only after it ended.
        let turn = try #require(bench.offers.all.first)
        #expect(turn.chatId == bench.session.chatId)
        #expect(await bench.session.isUnclaimed(turn.id))
        let stream = try #require(await bench.session.claim(turn.id))
        #expect(try await HarnessFixtures.collect(stream).visibleText == "The tests passed.")
        #expect(await bench.session.claim(turn.id) == nil)
        await bench.close()
    }

    /// Recorded (CLI 2.1.356): two tasks end together. The first completion
    /// gets an empty result, the second the turn that answers both.
    @Test func completionsAnsweredTogetherAreOneTurn() async throws {
        let bench = try Bench()
        try await bench.start()
        try bench.claude.emit(
            Frame.taskEnded,
            Frame.taskEnded,
            Frame.initFrame,
            Frame.result(origin: Frame.taskOrigin, turns: 0)
        )
        #expect(await eventually { await bench.session.isBusy == false })
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(bench.offers.all.isEmpty)
        try bench.claude.emit(Frame.initFrame, Frame.text("DONE"), Frame.result(origin: Frame.taskOrigin))
        #expect(await eventually { bench.offers.all.count == 1 })
        let stream = try #require(await bench.session.claim(bench.offers.all[0].id))
        #expect(try await HarnessFixtures.collect(stream).visibleText == "DONE")
        await bench.close()
    }

    /// A background subagent's tool results arrive between turns.
    @Test func aSubagentsFramesBetweenTurnsAreNotATurn() async throws {
        let bench = try Bench()
        try await bench.start()
        try bench.claude.emit(
            #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"a"}]},"parent_tool_use_id":"toolu_1"}"#,
            Frame.initFrame,
            Frame.text("The agent is done."),
            Frame.result(origin: Frame.subagentOrigin)
        )
        #expect(await eventually { !bench.offers.all.isEmpty })
        let stream = try #require(await bench.session.claim(bench.offers.all[0].id))
        let events = try await HarnessFixtures.collect(stream)
        #expect(events.first == .text("The agent is done."))
        #expect(bench.offers.all.count == 1)
        await bench.close()
    }

    @Test func anOwnTurnThatFailsWithoutOutputStillShows() async throws {
        let bench = try Bench()
        try await bench.start()
        try bench.claude.emit(Frame.initFrame, Frame.result(origin: Frame.taskOrigin, error: "API Error: 500"))
        #expect(await eventually { !bench.offers.all.isEmpty })
        let stream = try #require(await bench.session.claim(bench.offers.all[0].id))
        await #expect(throws: HarnessError.self) { _ = try await HarnessFixtures.collect(stream) }
        await bench.close()
    }

    /// Recorded (CLI 2.1.356): the person sends while such a turn runs and no
    /// chat shows it yet. The message is taken into it, so its whole output is
    /// the reply, and nothing is offered twice.
    @Test func aMessageSentDuringAnUnclaimedOwnTurnGetsItsOutput() async throws {
        let bench = try Bench()
        try await bench.start()
        try bench.claude.emit(Frame.taskEnded, Frame.initFrame, Frame.text("FOLLOWUP "))
        #expect(await eventually { !bench.offers.all.isEmpty })
        let reply = try await bench.open("Also say the word PINEAPPLE.")
        let id = try await bench.claude.message(2)
        #expect(await bench.session.isUnclaimed(bench.offers.all[0].id) == false)
        try bench.claude.emit(Frame.text("PINEAPPLE"), Frame.result([id], origin: Frame.taskOrigin, turns: 2))
        #expect(try await reply.value.visibleText == "FOLLOWUP PINEAPPLE")
        #expect(bench.offers.all.count == 1)
        await bench.close()
    }

    // MARK: - Relaunch

    /// Another copy of the chat closed the session: neither the unconfirmed
    /// message nor the one waiting behind it may end as if it was answered.
    @Test(arguments: [true, false])
    func closingTheSessionGivesUnansweredMessagesBack(started: Bool) async throws {
        let bench = try Bench()
        // Not started: the CLI has not said it confirms messages.
        if started { try await bench.start() }
        let session = bench.session
        let context = bench.claude.context(chatId: session.chatId, systemPrompt: nil)
        let first = try await bench.open("one")
        let second = Task {
            try await HarnessFixtures.collect(session.send(HarnessUserMessage(text: "two"), context: context))
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        await session.close(grace: 1)
        for sent in [first, second] {
            await #expect {
                _ = try await sent.value
            } throws: { ($0 as? HarnessError)?.canResend == true }
        }
        #expect(await !session.hasLiveProcess)
    }

    @Test func settingsChangesDoNotCutOffAnOwnTurn() async throws {
        let bench = try Bench()
        try await bench.start()
        let pid = await bench.session.processId
        // Begun, with nothing to show yet.
        try bench.claude.emit(Frame.taskEnded, Frame.initFrame)
        #expect(await eventually { await bench.session.isBusy })
        #expect(await bench.session.endProcessIfIdle() == false)
        try bench.claude.emit(Frame.text("still "))
        #expect(await eventually { !bench.offers.all.isEmpty })
        #expect(await bench.session.endProcessIfIdle() == false)
        #expect(await bench.session.processId == pid)

        // A message that needs a relaunch waits for the turn's end.
        let session = bench.session
        let context = bench.claude.context(chatId: session.chatId, systemPrompt: "changed")
        let sent = Task {
            try await HarnessFixtures.collect(session.send(HarnessUserMessage(text: "next"), context: context))
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await session.processId == pid)
        try bench.claude.emit(Frame.text("here"), Frame.result(origin: Frame.taskOrigin))
        let id = try await bench.claude.message(process: 2)
        try bench.claude.emit(Frame.initFrame, Frame.text("answer"), Frame.result([id]), process: 2)
        #expect(try await sent.value.visibleText == "answer")

        let stream = try #require(await session.claim(bench.offers.all[0].id))
        #expect(try await HarnessFixtures.collect(stream).visibleText == "still here")
        await bench.close()
    }

    @Test func closingIdleSessionsSparesAnOwnTurn() async throws {
        let claude = try ScriptedClaude()
        let manager = HarnessSessionManager()
        let session = await manager.session(for: UUID())
        let stream = try await session.send(
            HarnessUserMessage(text: "go"),
            context: claude.context(chatId: session.chatId)
        )
        try claude.emit(Frame.initFrame, Frame.result([try await claude.message()]), Frame.initFrame)
        _ = try await HarnessFixtures.collect(stream)
        #expect(await eventually { await session.isBusy })
        await manager.closeIdleSessions(runtimeId: claude.runtime.id)
        #expect(await session.hasLiveProcess)
        try claude.emit(Frame.result(origin: Frame.taskOrigin, turns: 0))
        #expect(await eventually { await session.isBusy == false })
        await manager.closeIdleSessions(runtimeId: claude.runtime.id)
        #expect(await session.hasLiveProcess == false)
        claude.remove()
    }
}
