//
//  ChatRowActivityCountTests.swift
//  osaurusTests
//
//  `waiting_messages` and `running_subagents` on a chat row, and the
//  feature flag that announces them.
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
}
