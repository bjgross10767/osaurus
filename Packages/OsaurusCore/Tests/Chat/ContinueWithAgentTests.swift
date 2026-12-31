//
//  ContinueWithAgentTests.swift
//  osaurusTests
//
//  "Continue with Another Agent…": who is offered, what is carried, how it
//  reaches a native and a Claude Code agent, and that the original is left
//  as it was.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct ContinueWithAgentTests {

    private func stored() -> ChatSessionData {
        ChatSessionData(
            title: "Quarterly report",
            turns: [
                ChatTurnData(role: .user, content: "Draft the report"),
                ChatTurnData(role: .assistant, content: "Here is the draft."),
                ChatTurnData(role: .user, content: "Shorten it"),
                ChatTurnData(role: .assistant, content: "Shortened."),
            ],
            agentId: UUID(),
            folderPath: "/tmp/private-folder",
            projectId: UUID()
        )
    }

    private func source(_ data: ChatSessionData?, isWorking: Bool = false) -> Result<
        ContinueWithAgent.Source, ContinueWithAgent.Failure
    > {
        ContinueWithAgent.source(
            for: data?.id ?? UUID(),
            live: nil,
            stored: data,
            isWorking: isWorking,
            skipped: []
        )
    }

    @Test
    func offersEveryAgentButHiddenOnesTheArchitectAndTheCurrentOne() {
        let mine = Agent(name: "Writer")
        let other = Agent(name: "Coder")
        let architect = Agent(id: Agent.architectId, name: "Architect", isBuiltIn: true)
        let hidden = Agent(id: Agent.configuratorId, name: "Configurator", isBuiltIn: true)
        let main = Agent(id: Agent.defaultId, name: "Osaurus", isBuiltIn: true)
        let all = [main, mine, other, architect, hidden]
        #expect(CarriedHistory.agents(all, excluding: mine.id).map(\.id) == [main.id, other.id])
        #expect(CarriedHistory.agents(all, excluding: nil).map(\.id) == [mine.id, other.id])
    }

    @Test
    func carriesTheHistoryAndLeavesTheOriginalAlone() throws {
        let data = stored()
        let before = try JSONEncoder().encode(data)
        let taken = try source(data).get()
        #expect(taken.title == "Quarterly report")
        #expect(taken.projectId == data.projectId)
        #expect(taken.carried.mode == .summary)
        #expect(taken.carried.turns.map(\.text) == data.turns.map(\.content))
        let after = try JSONEncoder().encode(data)
        #expect(
            try JSONSerialization.jsonObject(with: before) as? NSDictionary
                == JSONSerialization.jsonObject(with: after) as? NSDictionary
        )
    }

    @Test
    func blockedWhileReplyingAndWhenEmpty() {
        #expect(throws: ContinueWithAgent.Failure.replying) { try source(stored(), isWorking: true).get() }
        #expect(throws: ContinueWithAgent.Failure.empty) { try source(ChatSessionData()).get() }
    }

    @Test
    func theNewChatHasNothingToSendUntilTheFirstMessage() throws {
        let data = stored()
        let chat = ChatSession()
        chat.beginContinuation(of: try source(data).get())
        #expect(chat.title == CarriedHistory.title(continuing: "Quarterly report"))
        #expect(chat.projectId == data.projectId)
        #expect(chat.turns.isEmpty)
        #expect(chat.sessionId == nil)
        #expect(!chat.isStreaming)
        #expect(!chat.folderState.hasSelection, "the original's folder is not handed over")
        #expect(chat.pendingCarriedHistory != nil)
    }

    @Test
    func nativeAgentReadsTheBlockInFrontOfTheFirstMessage() async throws {
        let chat = ChatSession()
        chat.beginContinuation(of: try source(stored()).get())
        chat.carriedHistory?.mode = .full
        let turn = ChatTurn(role: .user, content: "Now translate it")
        chat.turns = [turn]
        await chat.attachCarriedHistory()

        let block = try #require(CarriedHistory.block(in: turn.injectedContextPrefix))
        #expect(block.contains("Draft the report") && block.contains("Shortened."))
        #expect(turn.content == "Now translate it", "what the user wrote is unchanged")
        #expect(chat.pendingCarriedHistory == nil, "sent once")

        let message = ChatSession.userMessage(
            ChatMessage(role: "user", content: turn.content),
            frozenPrefix: turn.injectedContextPrefix,
            sessionState: nil
        )
        #expect(message.content == block + "Now translate it")
    }

    @Test
    func aPictureDoesNotDropTheCarriedHistory() {
        let prefix = "<earlier_conversation form=\"full\">\nx\n</earlier_conversation>\n\n"
        let message = ChatSession.userMessage(
            ChatMessage(role: "user", text: "look", imageData: [Data([1])]),
            frozenPrefix: prefix,
            sessionState: nil
        )
        #expect(message.contentParts?.count == 3)
        #expect(CarriedHistory.block(in: "[Current Time] now\n\n" + prefix) == nil)
    }
}
