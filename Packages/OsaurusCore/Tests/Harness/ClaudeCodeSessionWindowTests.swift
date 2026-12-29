//
//  ClaudeCodeSessionWindowTests.swift
//  osaurusTests
//

import Foundation
import Testing

@testable import OsaurusCore

/// Lines as Claude Code's session files have them, dated from `start`.
struct SessionLines {
    var start = Date(timeIntervalSince1970: 1_800_000_000)

    func date(_ seconds: Double) -> String {
        start.addingTimeInterval(seconds).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    func message(_ seconds: Double, type: String = "user", text: String = "x") -> String {
        #"{"type":"\#(type)","message":{"content":"\#(text)"},"timestamp":"\#(date(seconds))"}"# + "\n"
    }

    static let undated = #"{"type":"summary","summary":"x","leafUuid":"u"}"# + "\n"
}

@Suite("Claude Code session window", .serialized)
struct ClaudeCodeSessionWindowTests {
    private let line = SessionLines()

    private func window(_ contents: String...) throws -> ClaudeCodeSessionWindow? {
        let directory = try HarnessFixtures.temporaryDirectory("session-window")
        defer { try? FileManager.default.removeItem(at: directory) }
        for (index, contents) in contents.enumerated() {
            let project = directory.appendingPathComponent("projects/p\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: project.appendingPathComponent("s.jsonl"))
        }
        return ClaudeCodeSessionWindow.read(id: "s", environment: ["CLAUDE_CONFIG_DIR": directory.path])
    }

    private func seconds(_ date: Date?) -> Double? {
        date.map { ($0.timeIntervalSince(line.start) * 1000).rounded() / 1000 }
    }

    /// A message every minute from 0, each answered `replyAfter` later.
    private func turns(_ count: Int, replyAfter: Double = 1) -> [HistoryTurn] {
        (0 ..< count).flatMap { n -> [HistoryTurn] in
            let at = line.start.addingTimeInterval(Double(n) * 60)
            return [
                HistoryTurn(id: UUID(), isUser: true, text: "ask-\(n)", date: at),
                HistoryTurn(id: UUID(), isUser: false, text: "reply-\(n)", date: at.addingTimeInterval(replyAfter)),
            ]
        }
    }

    private func held(_ began: Double?, _ ended: Double?, _ turns: [HistoryTurn]) -> [String] {
        ClaudeCodeSessionWindow(
            began: began.map(line.start.addingTimeInterval),
            ended: ended.map(line.start.addingTimeInterval)
        )
        .held(turns).filter(\.isUser).map(\.text)
    }

    @Test func firstAndLastDatesCount() throws {
        let found = try window(
            SessionLines.undated + line.message(1.25) + line.message(50, type: "assistant") + line.message(75)
                // A later launch that got no message.
                + line.message(900, type: "system") + SessionLines.undated
        )
        #expect(seconds(found?.began) == 1.25)
        #expect(seconds(found?.ended) == 75)
    }

    /// Compaction appends to the file; the older lines stay.
    @Test func aCompactedSessionKeepsItsStart() throws {
        let boundary = #"{"type":"system","subtype":"compact_boundary","timestamp":"\#(line.date(40))"}"# + "\n"
        let found = try window(line.message(2) + boundary + line.message(41) + line.message(80))
        #expect(seconds(found?.began) == 2)
        #expect(seconds(found?.ended) == 80)
        #expect(held(2, 80, turns(4)) == ["ask-0", "ask-1"])
    }

    @Test func aSessionInTwoFoldersCoversBoth() throws {
        let found = try window(line.message(100) + line.message(200), line.message(10) + line.message(150))
        #expect(seconds(found?.began) == 10)
        #expect(seconds(found?.ended) == 200)
        #expect(try window(line.message(100), "{") == ClaudeCodeSessionWindow())
    }

    @Test(arguments: ["", "not json\n{\n", SessionLines.undated, #"{"type":"user","timestamp":"soon"}"#])
    func aFileWithoutDatesLeavesTheRuleAsItWas(_ contents: String) throws {
        let found = try #require(try window(contents))
        #expect(found == ClaudeCodeSessionWindow())
        #expect(found.held(turns(3)).count == 6)
    }

    @Test func noFileIsNoWindow() throws { #expect(try window() == nil) }

    @Test func aSlowLaunchStillKnowsItsOpeningMessage() {
        // Sent at 60, first line at 110: "ask-1" opened it.
        #expect(held(110, 130, turns(4)) == ["ask-1", "ask-2"])
        // At the very moment.
        #expect(held(60, 60, turns(4)) == ["ask-1"])
        #expect(held(nil, 130, turns(4)) == ["ask-0", "ask-1", "ask-2"])
        #expect(held(110, nil, turns(4)) == ["ask-1", "ask-2", "ask-3"])
        // It ran before the chat's first message, or after its last.
        #expect(held(-50, -10, turns(2)).isEmpty)
        #expect(held(500, 600, turns(2)) == ["ask-1"])
    }

    @Test func theLastReplyIsInHoweverLateItEnded() {
        let all = turns(3, replyAfter: 55)
        let window = ClaudeCodeSessionWindow(began: line.start, ended: line.start.addingTimeInterval(70))
        #expect(window.held(all).map(\.text) == ["ask-0", "reply-0", "ask-1", "reply-1"])
    }

    @Test func undatedTurnsAreNoEvidence() {
        let all = turns(3).map { turn in
            var turn = turn
            turn.date = nil
            return turn
        }
        #expect(held(70, 80, all).count == 3)
    }

    /// 60 MB, most of it in lines larger than what is read.
    @Test func aHugeFileCostsTwoBoundedReadsAndOnlyOnce() throws {
        let directory = try HarnessFixtures.temporaryDirectory("session-window")
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = directory.appendingPathComponent("projects/p", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let file = project.appendingPathComponent("s.jsonl")
        try Data(line.message(5).utf8).write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        let filler = Data(line.message(6, text: String(repeating: "f", count: 6_000_000)).utf8)
        for _ in 0 ..< 10 { try handle.write(contentsOf: filler) }
        try handle.write(contentsOf: Data(line.message(7).utf8))
        try handle.close()

        let environment = ["CLAUDE_CONFIG_DIR": directory.path]
        let before = ClaudeCodeSessionWindow.readCountForTesting
        let clock = ContinuousClock()
        let took = clock.measure {
            for _ in 0 ..< 50 {
                let found = ClaudeCodeSessionWindow.read(id: "s", environment: environment)
                #expect(seconds(found?.began) == 5)
                #expect(seconds(found?.ended) == 7)
            }
        }
        #expect(ClaudeCodeSessionWindow.readCountForTesting == before + 1)
        #expect(took < .seconds(2))

        // It grew: read again. The new last line alone is over the limit, so
        // the end is unknown rather than wrong.
        let more = try FileHandle(forWritingTo: file)
        try more.seekToEnd()
        try more.write(contentsOf: filler)
        try more.close()
        let grown = ClaudeCodeSessionWindow.read(id: "s", environment: environment)
        #expect(ClaudeCodeSessionWindow.readCountForTesting == before + 2)
        #expect(seconds(grown?.began) == 5)
        #expect(grown?.ended == nil)
    }
}
