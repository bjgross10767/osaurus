//
//  HarnessSubagentCountTests.swift
//  osaurusTests
//
//  The number of subagents a Claude Code chat is running: background agent
//  tasks and foreground Agent calls, never shell commands.
//

import Foundation
import Testing
import os

@testable import OsaurusCore

private enum SubagentFrames {
    static func tasks(_ entries: String...) -> String {
        #"{"type":"system","subtype":"background_tasks_changed","tasks":["# + entries.joined(separator: ",")
            + "]}"
    }

    static func task(_ id: String, _ type: String = "local_agent") -> String {
        #"{"task_id":""# + id + #"","task_type":""# + type + #"","description":"x"}"#
    }

    static func started(_ taskId: String, call: String, type: String = "local_agent") -> String {
        #"{"type":"system","subtype":"task_started","task_id":""# + taskId + #"","tool_use_id":""# + call
            + #"","task_type":""# + type + #""}"#
    }

    static func call(_ id: String, name: String = "Agent", parent: String? = nil) -> String {
        #"{"type":"stream_event","parent_tool_use_id":"# + (parent.map { "\"\($0)\"" } ?? "null")
            + #","event":{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":""# + id
            + #"","name":""# + name + #""}}}"#
    }

    static func result(of id: String) -> String {
        #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":""# + id
            + #"","content":"done"}]}}"#
    }

    static let turnEnd = #"{"type":"result","subtype":"success","is_error":false,"usage":{"output_tokens":1}}"#
}

@Suite("Claude Code subagent count")
struct ClaudeCodeSubagentCountTests {
    private typealias F = SubagentFrames

    private func feed(_ codec: ClaudeCodeHarnessCodec, _ lines: String...) -> Int? {
        _ = HarnessFixtures.decodeAll(codec, lines)
        return codec.runningSubagentCount
    }

    private func codec() -> ClaudeCodeHarnessCodec { ClaudeCodeHarnessCodec(runtimeName: "Claude Code") }

    @Test func foregroundCallsCountFromStartToResult() {
        let codec = codec()
        #expect(codec.runningSubagentCount == 0)
        #expect(feed(codec, F.call("c1")) == 1)
        #expect(feed(codec, F.call("c2", name: "Task")) == 2)
        #expect(feed(codec, F.result(of: "c1")) == 1)
        #expect(feed(codec, F.result(of: "c2")) == 0)
    }

    @Test func otherToolsAndASubagentsOwnCallsDoNotCount() {
        let codec = codec()
        #expect(feed(codec, F.call("b1", name: "Bash"), F.call("t1", name: "TaskCreate")) == 0)
        #expect(feed(codec, F.call("n1", parent: "c1")) == 0)
    }

    @Test func backgroundAgentsCountAndShellsAndAmbientTasksDoNot() {
        let codec = codec()
        let ambient = #"{"task_id":"w","task_type":"local_agent","ambient":true}"#
        let count = feed(
            codec,
            F.tasks(F.task("a1"), F.task("a2", "remote_agent"), F.task("sh", "local_bash"), ambient)
        )
        #expect(count == 2)
        #expect(feed(codec, F.tasks(F.task("sh", "local_bash"))) == 0)
    }

    /// The order Claude Code 2.1.356 writes: a background agent is in the set
    /// before `task_started` names its call, and the call's result comes last.
    @Test func foregroundAndBackgroundTogetherCountOnceEach() {
        let codec = codec()
        #expect(feed(codec, F.call("bg"), F.call("fg")) == 2)
        #expect(feed(codec, F.tasks(F.task("a1"))) == 2)
        #expect(feed(codec, F.started("a1", call: "bg")) == 2)
        #expect(feed(codec, F.started("a2", call: "fg")) == 2)
        #expect(feed(codec, F.result(of: "bg")) == 2)
        #expect(feed(codec, F.result(of: "fg")) == 1)
        #expect(feed(codec, F.turnEnd) == 1)
        #expect(feed(codec, F.tasks()) == 0)
    }

    @Test func aTurnEndOrStopForgetsForegroundCallsOnly() {
        let codec = codec()
        #expect(feed(codec, F.call("fg"), F.tasks(F.task("a1")), F.started("a1", call: "bg")) == 2)
        _ = codec.interruptRecords()
        #expect(codec.runningSubagentCount == 1)
        #expect(feed(codec, F.call("fg2")) == 2)
        #expect(feed(codec, F.turnEnd) == 1)
    }

    @MainActor
    @Test func aLateReportNeverOverwritesANewerOne() {
        let store = RunningSubagentStore()
        let chat = UUID()
        HarnessActivityRelay.applySubagents(chatId: chat, count: 0, sequence: 2, store: store)
        HarnessActivityRelay.applySubagents(chatId: chat, count: 3, sequence: 1, store: store)
        #expect(store.count(for: chat) == 0)
    }
}

/// A real `HarnessSession` against a fake `claude`.
@Suite("Claude Code subagent count session", .serialized)
struct ClaudeCodeSubagentCountSessionTests {

    private final class Sink: Sendable {
        private let reports = OSAllocatedUnfairLock<[Int]>(initialState: [])
        var values: [Int] { reports.withLock { $0 } }
        func record(_ count: Int) { reports.withLock { $0.append(count) } }
    }

    /// `bgagents`: two background agents and a shell, then the turn's result;
    /// the agents end when `$FAKE_RELEASE` exists. `fgagent`: an Agent call
    /// that only Stop ends.
    private static var script: String {
        let tasks = SubagentFrames.tasks(
            SubagentFrames.task("a1"),
            SubagentFrames.task("a2"),
            SubagentFrames.task("sh", "local_bash")
        )
        return """
            #!/bin/sh
            main=$$
            while IFS= read -r line; do
              case "$line" in
                *bgagents*)
                  printf '%s\\n' '\(tasks)' '\(SubagentFrames.turnEnd)'
                  (
                    while [ ! -f "$FAKE_RELEASE" ]; do kill -0 "$main" 2>/dev/null || exit 0; sleep 0.05; done
                    printf '%s\\n' '\(SubagentFrames.tasks(SubagentFrames.task("sh", "local_bash")))'
                  ) & ;;
                *fgagent*)
                  printf '%s\\n' '\(SubagentFrames.call("c1"))' ;;
                *'"subtype":"interrupt"'*)
                  printf '%s\\n' '\(SubagentFrames.turnEnd)' ;;
              esac
            done
            """
    }

    private struct Fixture {
        let directory: URL
        let release: URL
        let context: HarnessLaunchContext
        let chatId = UUID()

        init() throws {
            directory = try HarnessFixtures.temporaryDirectory("harness-agents")
            let executable = try HarnessFixtures.writeExecutable(
                ClaudeCodeSubagentCountSessionTests.script,
                named: "claude",
                in: directory
            )
            release = directory.appendingPathComponent("release")
            let runtime = HarnessRuntime(
                name: "Fake Claude",
                kind: .claudeCode,
                executable: executable.path,
                environment: ["FAKE_RELEASE": release.path]
            )
            context = HarnessFixtures.context(
                runtime: runtime,
                chatId: chatId,
                workingDirectory: directory,
                sessionMode: .forceNew
            )
        }
    }

    private func session(_ fixture: Fixture, _ sink: Sink) -> HarnessSession {
        HarnessSession(
            chatId: fixture.chatId,
            activitySink: { _, _ in },
            subagentSink: { _, count in sink.record(count) }
        )
    }

    private func eventually(_ condition: @Sendable () -> Bool) async -> Bool {
        for _ in 0 ..< 200 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return false
    }

    @Test func backgroundAgentsCountAfterTheReplyUntilTheyFinish() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let sink = Sink()
        let session = session(fixture, sink)
        defer { Task { await session.close(grace: 1) } }

        _ = try await HarnessFixtures.collect(
            session.send(HarnessUserMessage(text: "bgagents"), context: fixture.context)
        )
        #expect(sink.values == [2])
        FileManager.default.createFile(atPath: fixture.release.path, contents: Data())
        #expect(await eventually { sink.values == [2, 0] })
    }

    @Test func theProcessEndingClearsTheCount() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let sink = Sink()
        let session = session(fixture, sink)

        _ = try await HarnessFixtures.collect(
            session.send(HarnessUserMessage(text: "bgagents"), context: fixture.context)
        )
        await session.close(grace: 1)
        #expect(sink.values == [2, 0])
    }

    @Test func stoppingTheReplyClearsItsForegroundAgent() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let sink = Sink()
        let session = session(fixture, sink)
        defer { Task { await session.close(grace: 1) } }

        let stream = try await session.send(HarnessUserMessage(text: "fgagent"), context: fixture.context)
        let reply = Task { try await HarnessFixtures.collect(stream) }
        #expect(await eventually { sink.values == [1] })
        await session.interrupt()
        #expect(sink.values == [1, 0])
        _ = try await reply.value
    }
}
