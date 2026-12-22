//
//  HarnessContextUsageTests.swift
//  osaurusTests
//
//  Claude Code context usage: parsing the stream's `usage` and `modelUsage`
//  (line shapes recorded from CLI `--output-format stream-json`), the
//  per-chat store, and which composer chip a chat shows.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Claude Code context usage parsing")
struct ClaudeCodeContextUsageParsingTests {

    private func contextReadings(_ lines: [String]) -> [HarnessContextUsage] {
        var decoder = ClaudeCodeStreamDecoder()
        var readings: [HarnessContextUsage] = []
        for line in lines {
            for event in decoder.decode(line: Data(line.utf8)) {
                if case .contextUsage(let usage) = event { readings.append(usage) }
            }
        }
        return readings
    }

    private static let initLine =
        #"{"type":"system","subtype":"init","session_id":"s1","model":"claude-haiku-5-5","tools":[]}"#

    private static func assistant(
        id: String,
        model: String = "claude-haiku-5-5",
        input: Int,
        cacheRead: Int,
        cacheCreation: Int,
        parent: String? = nil
    ) -> String {
        let parentJSON = parent.map { "\"\($0)\"" } ?? "null"
        return """
            {"type":"assistant","parent_tool_use_id":\(parentJSON),"message":{"id":"\(id)","model":"\(model)",\
            "role":"assistant","content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":\(input),\
            "cache_read_input_tokens":\(cacheRead),"cache_creation_input_tokens":\(cacheCreation),"output_tokens":4}}}
            """
    }

    private static func result(modelUsage: String? = nil) -> String {
        let usage = modelUsage.map { #","modelUsage":"# + $0 } ?? ""
        return """
            {"type":"result","subtype":"success","is_error":false,"duration_ms":900,"duration_api_ms":800,\
            "usage":{"input_tokens":4,"cache_creation_input_tokens":80686,"cache_read_input_tokens":0,"output_tokens":8}\(usage)}
            """
    }

    /// Recorded from a real `claude -p` turn: one call, cold cache.
    @Test func normalTurnReportsLastCallAndReportedWindow() {
        let readings = contextReadings([
            Self.initLine,
            Self.assistant(id: "msg_1", input: 2, cacheRead: 0, cacheCreation: 40343),
            Self.result(
                modelUsage:
                    #"{"claude-haiku-5-5":{"inputTokens":2,"outputTokens":4,"cacheReadInputTokens":0,"cacheCreationInputTokens":40343,"contextWindow":1000000,"maxOutputTokens":128000}}"#
            ),
        ])
        #expect(readings.count == 2)
        // Mid-turn: the window is a guess until `result` reports it.
        #expect(readings[0].usedTokens == 40345)
        #expect(readings[0].windowIsEstimated)
        let final = readings[1]
        #expect(final.usedTokens == 40345)
        #expect(final.inputTokens == 2)
        #expect(final.cacheCreationTokens == 40343)
        #expect(final.contextWindow == 1_000_000)
        #expect(final.windowIsEstimated == false)
        #expect(final.model == "claude-haiku-5-5")
    }

    /// Context is input + cache read + cache write of the LAST call, not the
    /// turn's summed `result.usage`.
    @Test func cacheReadsCountAndLatestCallWins() {
        let readings = contextReadings([
            Self.initLine,
            Self.assistant(id: "msg_1", input: 2, cacheRead: 190_925, cacheCreation: 1894),
            Self.assistant(id: "msg_2", input: 2, cacheRead: 192_819, cacheCreation: 264),
            Self.result(),
        ])
        #expect(readings.last?.usedTokens == 2 + 192_819 + 264)
        #expect(readings.last?.cacheReadTokens == 192_819)
    }

    @Test func repeatedMessageIdIsReportedOnce() {
        let line = Self.assistant(id: "msg_1", input: 1, cacheRead: 10, cacheCreation: 0)
        let readings = contextReadings([Self.initLine, line, line])
        #expect(readings.count == 1)
    }

    /// A subagent has its own context window; its calls must not move the
    /// chat's number.
    @Test func subagentCallsAreIgnored() {
        let readings = contextReadings([
            Self.initLine,
            Self.assistant(id: "msg_1", input: 1, cacheRead: 5000, cacheCreation: 0),
            Self.assistant(id: "msg_sub", input: 1, cacheRead: 90000, cacheCreation: 0, parent: "toolu_9"),
            Self.result(),
        ])
        #expect(readings.allSatisfy { $0.usedTokens == 5001 })
    }

    /// Compaction drops the context; taking the newest call shows the drop.
    @Test func compactionDropIsReflected() {
        let readings = contextReadings([
            Self.initLine,
            Self.assistant(id: "msg_1", input: 2, cacheRead: 366_000, cacheCreation: 900),
            #"{"type":"system","subtype":"compact_boundary","session_id":"s1","compact_metadata":{"trigger":"auto","pre_tokens":366902}}"#,
            Self.assistant(id: "msg_2", input: 3, cacheRead: 0, cacheCreation: 59_414),
            Self.result(),
        ])
        #expect(readings.first?.usedTokens == 366_902)
        #expect(readings.last?.usedTokens == 59_417)
    }

    @Test func compactionBoundaryWithPostTokensReportsCompactedSize() {
        let readings = contextReadings([
            Self.initLine,
            Self.assistant(id: "msg_1", input: 2, cacheRead: 366_000, cacheCreation: 900),
            #"{"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"manual","pre_tokens":366902,"post_tokens":59414}}"#,
        ])
        #expect(readings.last?.usedTokens == 59414)
        #expect(readings.last?.cacheReadTokens == 0)
    }

    @Test func missingFieldsYieldNoReading() {
        let readings = contextReadings([
            Self.initLine,
            #"{"type":"assistant","message":{"id":"m","role":"assistant","content":[]}}"#,
            #"{"type":"assistant","message":{"id":"m2","usage":{"output_tokens":12}}}"#,
            #"{"type":"assistant","message":"not an object"}"#,
            #"{"type":"result","subtype":"success","is_error":false}"#,
        ])
        #expect(readings.isEmpty)
    }

    @Test func partialUsageCountsWhatIsThere() {
        let readings = contextReadings([
            #"{"type":"assistant","message":{"id":"m","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1200}}}"#
        ])
        #expect(readings.first?.usedTokens == 1200)
        #expect(readings.first?.contextWindow == 200_000)
        #expect(readings.first?.windowIsEstimated == true)
    }

    @Test func unknownModelHasNoWindow() {
        let readings = contextReadings([
            #"{"type":"system","subtype":"init","model":"my-gateway-alias"}"#,
            Self.assistant(id: "m", model: "my-gateway-alias", input: 10, cacheRead: 0, cacheCreation: 0),
            Self.result(),
        ])
        #expect(readings.last?.contextWindow == nil)
        #expect(readings.last?.usageRatio == nil)
        #expect(readings.last?.windowIsEstimated == false)
    }

    @Test func unknownModelTakesWindowFromModelUsage() {
        let readings = contextReadings([
            #"{"type":"system","subtype":"init","model":"my-gateway-alias"}"#,
            Self.assistant(id: "m", model: "my-gateway-alias", input: 10, cacheRead: 0, cacheCreation: 0),
            Self.result(modelUsage: #"{"my-gateway-alias":{"contextWindow":300000}}"#),
        ])
        #expect(readings.last?.contextWindow == 300_000)
        #expect(readings.last?.windowIsEstimated == false)
    }

    /// `modelUsage` also lists subagent models; the main model's window wins.
    @Test func modelUsagePicksTheMainModel() {
        let window = ClaudeCodeStreamDecoder.contextWindow(
            modelUsage: [
                "claude-haiku-4-5": ["contextWindow": 200_000],
                "claude-opus-5-5": ["contextWindow": 1_000_000],
            ],
            preferring: ["claude-opus-5-5", nil]
        )
        #expect(window == 1_000_000)
        let suffixed = ClaudeCodeStreamDecoder.contextWindow(
            modelUsage: ["claude-opus-4-6[1m]": ["contextWindow": 1_000_000], "claude-haiku-4-5": [:]],
            preferring: ["claude-opus-4-6"]
        )
        #expect(suffixed == 1_000_000)
        #expect(ClaudeCodeStreamDecoder.contextWindow(modelUsage: nil, preferring: ["x"]) == nil)
    }

    @Test func estimatedWindowsFollowTheModelTable() {
        let table: [(String?, Int?)] = [
            ("claude-opus-4-6", 200_000),
            ("claude-opus-4-6[1m]", 1_000_000),
            ("claude-opus-4-7", 1_000_000),
            ("claude-opus-5-5", 1_000_000),
            ("claude-sonnet-4-5-20250929", 200_000),
            ("claude-sonnet-5", 1_000_000),
            ("claude-haiku-4-5", 200_000),
            ("claude-haiku-5-5", 1_000_000),
            ("claude-fable-5-2", 1_000_000),
            ("opus", 1_000_000),
            ("gpt-5", nil),
            ("", nil),
            (nil, nil),
        ]
        for (model, expected) in table {
            #expect(HarnessContextUsage.estimatedContextWindow(model: model) == expected, "\(model ?? "nil")")
        }
    }

    @Test func codecForwardsContextUsage() {
        let codec = ClaudeCodeHarnessCodec(runtimeName: "Claude Code")
        _ = codec.decode(line: Data(Self.initLine.utf8))
        let (events, _) = codec.decode(
            line: Data(Self.assistant(id: "m", input: 1, cacheRead: 2, cacheCreation: 3).utf8)
        )
        #expect(events.contains { if case .contextUsage(let usage) = $0 { usage.usedTokens == 6 } else { false } })
    }

    @Test func nearLimitUsesTheNativeThreshold() {
        var usage = HarnessContextUsage(usedTokens: 849, contextWindow: 1000)
        #expect(usage.isNearLimit == false)
        usage.usedTokens = 850
        #expect(usage.isNearLimit)
        #expect(HarnessContextUsage.nearLimitThreshold == 0.85)
    }
}

@Suite("Harness context usage store", .serialized)
@MainActor
struct HarnessContextUsageStoreTests {

    private func withStore(_ body: (HarnessContextUsageStore, URL) throws -> Void) rethrows {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("harness-context-usage-\(UUID().uuidString)", isDirectory: true)
        let previous = HarnessContextUsageStore.overrideDirectory
        HarnessContextUsageStore.overrideDirectory = directory
        defer {
            HarnessContextUsageStore.overrideDirectory = previous
            try? FileManager.default.removeItem(at: directory)
        }
        let store = HarnessContextUsageStore()
        try body(store, directory)
    }

    @Test func readingSurvivesARelaunch() {
        withStore { store, _ in
            let chat = UUID()
            let usage = HarnessContextUsage(
                usedTokens: 42_000,
                inputTokens: 2,
                cacheReadTokens: 41_000,
                cacheCreationTokens: 998,
                contextWindow: 1_000_000,
                model: "claude-opus-5-5"
            )
            let at = Date(timeIntervalSince1970: 1_800_000_000)
            store.update(chatId: chat, reading: usage, at: at)

            let relaunched = HarnessContextUsageStore()
            #expect(relaunched.record(chatId: chat)?.usage == usage)
            #expect(relaunched.record(chatId: chat)?.updatedAt == at)
        }
    }

    @Test func midTurnReadingsWaitForFlush() {
        withStore { store, _ in
            let chat = UUID()
            store.update(chatId: chat, reading: HarnessContextUsage(usedTokens: 10), persist: false)
            #expect(HarnessContextUsageStore().record(chatId: chat) == nil)
            store.flush()
            #expect(HarnessContextUsageStore().record(chatId: chat)?.usage.usedTokens == 10)
        }
    }

    @Test func deletedChatsAreDropped() {
        withStore { store, _ in
            let kept = UUID()
            let gone = UUID()
            store.update(chatId: kept, reading: HarnessContextUsage(usedTokens: 1))
            store.update(chatId: gone, reading: HarnessContextUsage(usedTokens: 2))
            store.remove(chatIds: [gone])
            let relaunched = HarnessContextUsageStore()
            #expect(relaunched.record(chatId: gone) == nil)
            #expect(relaunched.record(chatId: kept)?.usage.usedTokens == 1)
        }
    }

    /// After a relaunch the first call's window is only a guess until its
    /// `result`; the window Claude Code reported before is kept.
    @Test func reportedWindowOutlivesALaterGuess() {
        withStore { store, _ in
            let chat = UUID()
            store.update(
                chatId: chat,
                reading: HarnessContextUsage(usedTokens: 1000, contextWindow: 200_000, model: "claude-opus-4-6")
            )
            store.update(
                chatId: chat,
                reading: HarnessContextUsage(
                    usedTokens: 2000,
                    contextWindow: 200_000,
                    windowIsEstimated: true,
                    model: "claude-opus-4-6"
                )
            )
            #expect(store.record(chatId: chat)?.usage.usedTokens == 2000)
            #expect(store.record(chatId: chat)?.usage.windowIsEstimated == false)

            // A different model's guess is not overridden.
            store.update(
                chatId: chat,
                reading: HarnessContextUsage(
                    usedTokens: 3000,
                    contextWindow: 1_000_000,
                    windowIsEstimated: true,
                    model: "claude-opus-5-5"
                )
            )
            #expect(store.record(chatId: chat)?.usage.contextWindow == 1_000_000)
            #expect(store.record(chatId: chat)?.usage.windowIsEstimated == true)
        }
    }

    @Test func unreadableFileLoadsEmpty() throws {
        try withStore { store, directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("not json".utf8).write(to: HarnessContextUsageStore.fileURL())
            #expect(store.records.isEmpty)
            #expect(store.record(chatId: UUID()) == nil)
        }
    }
}

@Suite("Composer context chip rule")
struct ComposerContextChipRuleTests {
    private let report = HarnessContextUsageRecord(
        usage: HarnessContextUsage(usedTokens: 5000, contextWindow: 200_000),
        updatedAt: Date()
    )

    @Test func nativeChatsKeepTheirChip() {
        #expect(
            ComposerContextChipRule.source(
                isRemoteAgentRun: false,
                isHarnessAgent: false,
                harnessKind: nil,
                harnessReport: nil,
                nativeTokens: 120
            ) == .native
        )
        #expect(
            ComposerContextChipRule.source(
                isRemoteAgentRun: false,
                isHarnessAgent: false,
                harnessKind: nil,
                harnessReport: nil,
                nativeTokens: 0
            ) == .hidden
        )
        // A stale Claude Code reading never replaces the native estimate.
        #expect(
            ComposerContextChipRule.source(
                isRemoteAgentRun: false,
                isHarnessAgent: false,
                harnessKind: nil,
                harnessReport: report,
                nativeTokens: 120
            ) == .native
        )
    }

    @Test func claudeCodeChatsShowTheReportedNumber() {
        #expect(
            ComposerContextChipRule.source(
                isRemoteAgentRun: false,
                isHarnessAgent: true,
                harnessKind: .claudeCode,
                harnessReport: report,
                nativeTokens: 999
            ) == .harnessReport
        )
        // No reading yet (a new chat): no chip rather than a wrong estimate.
        #expect(
            ComposerContextChipRule.source(
                isRemoteAgentRun: false,
                isHarnessAgent: true,
                harnessKind: .claudeCode,
                harnessReport: nil,
                nativeTokens: 999
            ) == .hidden
        )
    }

    @Test func otherHarnessesAndRemoteAgentsShowNone() {
        #expect(
            ComposerContextChipRule.source(
                isRemoteAgentRun: false,
                isHarnessAgent: true,
                harnessKind: .piRPC,
                harnessReport: report,
                nativeTokens: 999
            ) == .hidden
        )
        #expect(
            ComposerContextChipRule.source(
                isRemoteAgentRun: false,
                isHarnessAgent: true,
                harnessKind: nil,
                harnessReport: report,
                nativeTokens: 999
            ) == .hidden
        )
        #expect(
            ComposerContextChipRule.source(
                isRemoteAgentRun: true,
                isHarnessAgent: false,
                harnessKind: nil,
                harnessReport: report,
                nativeTokens: 999
            ) == .hidden
        )
    }

    @Test func breakdownSumsToTheReportedTotal() {
        let usage = HarnessContextUsage(
            usedTokens: 1000,
            inputTokens: 10,
            cacheReadTokens: 900,
            cacheCreationTokens: 90
        )
        let breakdown = ComposerContextChipRule.breakdown(for: usage)
        #expect(breakdown.total == 1000)
        #expect(breakdown.messages.map(\.id) == ["cacheRead", "cacheWrite", "input"])

        let compacted = ComposerContextChipRule.breakdown(for: HarnessContextUsage(usedTokens: 59414))
        #expect(compacted.total == 59414)
        #expect(compacted.messages.map(\.id) == ["context"])
    }
}
