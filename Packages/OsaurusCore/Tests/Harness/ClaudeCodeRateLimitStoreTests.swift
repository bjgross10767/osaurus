//
//  ClaudeCodeRateLimitStoreTests.swift
//  osaurusTests
//
//  The persisted Claude Code rate-limit file: replace per (runtime, type),
//  survive a corrupt file, owner-only mode, and the codec hand-off.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Claude Code rate limit store")
struct ClaudeCodeRateLimitStoreTests {

    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("rl-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("claude-code-rate-limits.json")
    }

    private func store(_ url: URL) -> ClaudeCodeRateLimitStore {
        ClaudeCodeRateLimitStore(fileURL: { url }, coalesceDelay: .milliseconds(10))
    }

    private func entry(
        _ runtimeId: UUID,
        _ type: String,
        status: String = "allowed",
        utilization: Double? = 0.1,
        configDir: String? = nil
    ) -> ClaudeCodeRateLimitEntry {
        ClaudeCodeRateLimitEntry(
            runtimeId: runtimeId,
            runtimeName: "Claude Code",
            configDir: configDir,
            rateLimitType: type,
            status: status,
            utilization: utilization,
            resetsAt: Date(timeIntervalSince1970: 1_785_355_200)
        )
    }

    private func read(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func replacesSameRuntimeAndTypeKeepsOthers() async throws {
        let url = tempFile()
        let s = store(url)
        let a = UUID()
        let b = UUID()
        await s.record(entry(a, "five_hour", utilization: 0.1))
        await s.record(entry(a, "seven_day", utilization: 0.2))
        await s.record(entry(b, "five_hour", utilization: 0.3))
        await s.record(entry(a, "five_hour", status: "allowed_warning", utilization: 0.9))
        await s.flush()

        let root = try read(url)
        #expect(root["version"] as? Int == 1)
        let limits = try #require(root["limits"] as? [[String: Any]])
        #expect(limits.count == 3)
        let aFive = try #require(
            limits.first {
                $0["runtime_id"] as? String == a.uuidString && $0["rate_limit_type"] as? String == "five_hour"
            }
        )
        #expect(aFive["status"] as? String == "allowed_warning")
        #expect(aFive["utilization"] as? Double == 0.9)
        #expect(aFive["resets_at"] as? String == "2026-07-29T20:00:00Z")
        #expect(aFive["updated_at"] is String)
        #expect(aFive["config_dir"] is NSNull)
        #expect(
            limits.contains {
                $0["runtime_id"] as? String == a.uuidString && $0["rate_limit_type"] as? String == "seven_day"
            }
        )
        #expect(limits.contains { $0["runtime_id"] as? String == b.uuidString })
    }

    @Test func anOmittedUtilizationIsKeptOnlyWithinItsWindow() {
        let id = UUID()
        let reset = Date(timeIntervalSince1970: 10_000)
        func event(_ utilization: Double?, resets: Date?, at seconds: TimeInterval) -> ClaudeCodeRateLimitEntry {
            ClaudeCodeRateLimitEntry(
                runtimeId: id,
                runtimeName: "Claude Code",
                configDir: nil,
                rateLimitType: "five_hour",
                status: "allowed",
                utilization: utilization,
                resetsAt: resets,
                updatedAt: Date(timeIntervalSince1970: seconds)
            )
        }
        let stored = event(0.4, resets: reset, at: 100)
        for resets in [reset, nil] {
            let kept = event(nil, resets: resets, at: 200).fillingGaps(from: stored)
            #expect(kept.utilization == 0.4)
            #expect(kept.resetsAt == reset)
            #expect(kept.updatedAt == Date(timeIntervalSince1970: 200))
            #expect(kept.utilizationUpdatedAt == Date(timeIntervalSince1970: 100))
            // Its age stays that of the report through further gaps.
            let again = event(nil, resets: nil, at: 300).fillingGaps(from: kept)
            #expect(again.utilizationUpdatedAt == Date(timeIntervalSince1970: 100))
        }
        let next = reset.addingTimeInterval(18_000)
        #expect(event(nil, resets: next, at: 200).fillingGaps(from: stored).utilization == nil)
        #expect(event(nil, resets: nil, at: 10_001).fillingGaps(from: stored).utilization == nil)
        #expect(event(0.5, resets: reset, at: 200).fillingGaps(from: stored).utilization == 0.5)
    }

    @Test func theStoreKeepsAnOmittedUtilization() async throws {
        let url = tempFile()
        let s = store(url)
        let a = UUID()
        var first = entry(a, "five_hour", utilization: 0.4)
        var second = entry(a, "five_hour", utilization: nil)
        first.resetsAt = Date().addingTimeInterval(3600)
        second.resetsAt = first.resetsAt
        await s.record(first)
        await s.record(second)
        await s.flush()
        let limits = try #require(try read(url)["limits"] as? [[String: Any]])
        #expect(limits.count == 1)
        #expect(limits.first?["utilization"] as? Double == 0.4)
        #expect(limits.first?["utilization_updated_at"] is String)
    }

    @Test func fileModeIsOwnerOnly() async throws {
        let url = tempFile()
        let s = store(url)
        await s.record(entry(UUID(), "five_hour"))
        await s.flush()
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attrs[.posixPermissions] as? Int) == 0o600)
    }

    @Test func corruptFileIsReplacedNotFatal() async throws {
        let url = tempFile()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{not json".utf8).write(to: url)
        let s = store(url)
        await s.record(entry(UUID(), "seven_day"))
        await s.flush()
        let limits = try #require(try read(url)["limits"] as? [[String: Any]])
        #expect(limits.count == 1)
    }

    @Test func existingRowsSurviveANewStore() async throws {
        let url = tempFile()
        let a = UUID()
        let first = store(url)
        await first.record(entry(a, "five_hour"))
        await first.flush()
        let second = store(url)
        await second.record(entry(a, "seven_day"))
        await second.flush()
        let limits = try #require(try read(url)["limits"] as? [[String: Any]])
        #expect(limits.count == 2)
    }

    @Test func entryTakesOnlyClaudeConfigDirFromRuntimeEnvironment() {
        let runtime = HarnessRuntime(
            name: "Work",
            kind: .claudeCode,
            environment: ["CLAUDE_CONFIG_DIR": "/Users/me/.claude-work", "SECRET": "x"]
        )
        let e = ClaudeCodeRateLimitEntry(
            runtime: runtime,
            rateLimitType: nil,
            status: "allowed",
            utilization: nil,
            resetsAt: nil
        )
        #expect(e.configDir == "/Users/me/.claude-work")
        #expect(e.rateLimitType == "unknown")
        #expect(e.runtimeName == "Work")
    }

    @Test func codecRecordsEveryWindowButNotesOnlyTheReportedOne() async throws {
        let url = tempFile()
        let s = store(url)
        let codec = ClaudeCodeHarnessCodec(runtime: .builtInClaudeCode, rateLimitStore: s)
        let decoded = codec.decode(
            line: Data(
                #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"seven_day","unifiedWindows":{"seven_day":{"utilization":0.49,"status":"allowed"},"five_hour":{"utilization":0.9,"status":"allowed_warning"}}}}"#
                    .utf8
            )
        )
        #expect(decoded.events.isEmpty)
        var usage: [String: Double] = [:]
        for _ in 0 ..< 100 where usage.count < 2 {
            try await Task.sleep(for: .milliseconds(20))
            let limits = (try? read(url))?["limits"] as? [[String: Any]] ?? []
            for row in limits { usage[row["rate_limit_type"] as? String ?? ""] = row["utilization"] as? Double }
        }
        #expect(usage == ["seven_day": 0.49, "five_hour": 0.9])
    }

    @Test func codecRecordsRateLimitFrames() async throws {
        let url = tempFile()
        let s = store(url)
        let runtime = HarnessRuntime.builtInClaudeCode
        let codec = ClaudeCodeHarnessCodec(runtime: runtime, rateLimitStore: s)
        _ = codec.decode(
            line: Data(
                #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1785355200,"utilization":0.4,"rateLimitType":"five_hour"}}"#
                    .utf8
            )
        )
        for _ in 0 ..< 100 where !FileManager.default.fileExists(atPath: url.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let limits = try #require(try read(url)["limits"] as? [[String: Any]])
        #expect(limits.count == 1)
        #expect(limits[0]["rate_limit_type"] as? String == "five_hour")
        #expect(limits[0]["runtime_id"] as? String == runtime.id.uuidString)
    }
}
