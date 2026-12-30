//
//  ChatRowActivityCountTests.swift
//  osaurusTests
//
//  `waiting_messages`, `running_subagents`, `activity` and `failed_at` on a
//  chat row, and the feature flags that announce them.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Chat row activity counts")
struct ChatRowActivityCountTests {

    private func counts(
        _ session: ChatSessionData,
        _ agents: ChatMetadataListing.Agents
    ) -> (waiting: Int?, subagents: Any?) {
        let row = ChatMetadataListing.row(for: session, agents: agents)
        return (row["waiting_messages"] as? Int, row["running_subagents"])
    }

    @Test func rowsCarryBothCountsAndZeroOnceTheyFinish() {
        let session = ChatSessionData()
        var agents = ChatMetadataListing.Agents()
        agents.activity.waitingMessages = [session.id: 2]
        agents.activity.runningSubagents = [session.id: 3]
        #expect(counts(session, agents).waiting == 2)
        #expect(counts(session, agents).subagents as? Int == 3)

        agents.activity = ChatMetadataListing.Activity()
        #expect(counts(session, agents).waiting == 0)
        #expect(counts(session, agents).subagents as? Int == 0)
    }

    @Test func runningSubagentsIsNullWhenTheAppCannotTell() {
        let agentId = UUID()
        var agents = ChatMetadataListing.Agents()
        agents.unreportedSubagents = [agentId]
        #expect(counts(ChatSessionData(agentId: agentId), agents).subagents is NSNull)

        let elsewhere = ChatSessionData(
            workspace: WorkspaceSessionContext(workspaceId: "w", agentAddress: "0xabc")
        )
        #expect(counts(elsewhere, ChatMetadataListing.Agents()).subagents is NSNull)

        // A number the sidebar shows is sent, so the two never disagree.
        let session = ChatSessionData(agentId: agentId)
        agents.activity.runningSubagents = [session.id: 1]
        #expect(counts(session, agents).subagents as? Int == 1)
    }

    @Test func theFeatureFlagIsListed() {
        #expect(HTTPHandler.connectFeatures.contains("chat_activity_counts"))
    }

    // MARK: - activity and failed_at

    @MainActor
    private func markedRow(
        _ chat: UUID,
        _ monitor: SessionActivityMonitor
    ) -> (activity: Any?, failedAt: Any?) {
        var agents = ChatMetadataListing.Agents()
        agents.activity.marks = .init(
            indicators: monitor.indicators,
            failedAt: monitor.failures.mapValues(\.failedAt)
        )
        let row = ChatMetadataListing.row(for: ChatSessionData(id: chat), agents: agents)
        return (row["activity"], row["failed_at"])
    }

    private let failure = ChatTurnFailure(kind: .approvalTimedOut, reason: "secret reason text")

    @Test @MainActor func activityFollowsTheSidebar() {
        let monitor = SessionActivityMonitor()
        let chat = UUID()
        #expect(markedRow(chat, monitor).activity is NSNull)
        #expect(markedRow(chat, monitor).failedAt is NSNull)

        monitor.reportSession(chat, status: .working)
        #expect(markedRow(chat, monitor).activity as? String == "working")

        monitor.reportSession(chat, status: .waitingForInput)
        #expect(markedRow(chat, monitor).activity as? String == "waiting")

        monitor.reportSession(chat, status: nil)
        monitor.recordFailure(chat, failure)
        #expect(markedRow(chat, monitor).activity as? String == "failed")
        let failedAt = ChatMetadataListing.formatDate(failure.failedAt)
        #expect(markedRow(chat, monitor).failedAt as? String == failedAt)

        // A question outranks the red X, which is still kept.
        monitor.reportAttention(waitingSessionIds: [chat])
        #expect(markedRow(chat, monitor).activity as? String == "waiting")
        #expect(markedRow(chat, monitor).failedAt as? String == failedAt)

        monitor.reportAttention(waitingSessionIds: [])
        monitor.clearFailure(chat)
        #expect(markedRow(chat, monitor).activity is NSNull)
        #expect(markedRow(chat, monitor).failedAt is NSNull)
    }

    @Test @MainActor func theRowNeverCarriesTheReason() throws {
        let monitor = SessionActivityMonitor()
        let chat = UUID()
        monitor.recordFailure(chat, failure)
        var agents = ChatMetadataListing.Agents()
        agents.activity.marks = .init(
            indicators: monitor.indicators,
            failedAt: monitor.failures.mapValues(\.failedAt)
        )
        let row = ChatMetadataListing.row(for: ChatSessionData(id: chat), agents: agents)
        let json = String(decoding: try JSONSerialization.data(withJSONObject: row), as: UTF8.self)
        #expect(json.contains("\"activity\":\"failed\""))
        #expect(!json.contains(failure.reason))
    }

    /// The right to read content decides alone: `replies` stays nil here, as
    /// while `chat_messages` is unreleased.
    @Test @MainActor func onlyContentReadersGetTheMarksAndReadingClearsNothing() {
        let monitor = SessionActivityMonitor.shared
        let chat = ChatSessionData()
        monitor.recordFailure(chat.id, failure)
        defer { monitor.clearFailure(chat.id) }
        let kept = monitor.failures

        let reader = ChatMetadataListing.row(for: chat, agents: .current(readsContent: true), replies: nil)
        #expect(reader["activity"] as? String == "failed")
        #expect(reader["failed_at"] as? String == ChatMetadataListing.formatDate(failure.failedAt))
        #expect(reader["replying"] == nil)

        let other = ChatMetadataListing.row(for: chat, agents: .current())
        #expect(other["activity"] == nil)
        #expect(other["failed_at"] == nil)

        #expect(monitor.failures == kept)
    }

    @Test @MainActor func timingOfATwoHundredRowResponse() throws {
        let sessions = (0 ..< 200).map { ChatSessionData(title: "Chat \($0)") }
        var agents = ChatMetadataListing.Agents()
        agents.activity.marks = .init(
            indicators: Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, .failed(reason: "r")) }),
            failedAt: Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, Date()) })
        )
        let clock = ContinuousClock()
        var rows = 0
        let elapsed = try clock.measure {
            let object = ChatMetadataListing.responseObject(sessions: sessions, query: .init(), agents: agents)
            _ = try JSONSerialization.data(withJSONObject: object)
            rows = (object["chats"] as? [Any])?.count ?? 0
        }
        print("chat_activity: \(rows) rows with marks built and encoded in \(elapsed)")

        agents.activity.marks = nil
        let plain = try clock.measure {
            let object = ChatMetadataListing.responseObject(sessions: sessions, query: .init(), agents: agents)
            _ = try JSONSerialization.data(withJSONObject: object)
        }
        print("chat_activity: the same without marks in \(plain)")
        #expect(rows == 200)
    }

    @Test func theActivityFlagIsAlwaysListed() {
        #expect(HTTPHandler.connectFeatures.contains("chat_activity"))
    }
}
