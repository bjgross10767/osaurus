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

    // MARK: - Compaction, the phone, size

    private func carried(_ mode: HistoryHandoffMode = .full) async throws -> (ChatSession, ChatTurn, String) {
        let chat = ChatSession()
        chat.beginContinuation(of: try source(stored()).get())
        chat.carriedHistory?.mode = mode
        let first = ChatTurn(role: .user, content: "Now translate it")
        chat.turns = [first, ChatTurn(role: .assistant, content: "Done.")]
        await chat.attachCarriedHistory()
        return (chat, first, try #require(chat.carriedBlock))
    }

    @Test
    func compactedFirstMessageKeepsTheCarriedHistory() async throws {
        let (chat, first, block) = try await carried()
        chat.turns += [ChatTurn(role: .user, content: "Next"), ChatTurn(role: .assistant, content: "Ok.")]
        chat.conversationSummary = ConversationSummary(
            summaryText: "translated the report",
            coveredTurnIds: chat.turns.prefix(2).map(\.id),
            modelIdentifier: "m",
            savedTokensEstimate: 1
        )
        #expect(!chat.turns.dropFirst(2).contains { $0.id == first.id })
        let messages = chat.buildWarmupMessages(systemPrompt: "sys")
        #expect(messages[0].content == "sys")
        #expect(messages[1].content?.hasPrefix(block) == true)
        #expect(messages[1].content?.contains("translated the report") == true)
        #expect(messages.filter { $0.content?.contains("Draft the report") == true }.count == 1)
    }

    @Test
    func droppedMessagesGetTheCarriedHistoryBackOnce() {
        let block = "<earlier_conversation form=\"summary\">\nOLD\n</earlier_conversation>\n\n"
        let left = [
            ChatMessage(role: "system", content: "sys"),
            ChatMessage(role: "assistant", content: "answer"),
        ]
        let restored = CarriedHistory.restoring(block, in: left)
        #expect(restored.map(\.role) == ["system", "user", "assistant"])
        #expect(restored[1].content == block)
        #expect(CarriedHistory.restoring(block, in: restored).count == 3)
        // Never larger than a summary.
        let huge =
            "<earlier_conversation form=\"full\">\n" + String(repeating: "x", count: 90_000)
            + "\n</earlier_conversation>\n\n"
        let clipped = CarriedHistory.restoring(huge, in: left)[1].content ?? ""
        #expect(clipped.count <= CarriedHistory.restoredLimit + 2)
        #expect(CarriedHistory.block(in: clipped) != nil)
    }

    @Test
    func thePhoneKeepsTheHistoryWithAPicture() throws {
        let prefix = "<earlier_conversation form=\"full\">\nOLD\n</earlier_conversation>\n\n"
        let turn = ChatTurn(role: .user, content: "look", attachments: [.image(Data([1]))])
        turn.injectedContextPrefix = "\(prefix)[Current Time] now\n\n"
        let message = try #require(
            RemoteSessionContinuation.message(from: ChatTurnData(from: turn), supportsImages: true)
        )
        guard case .text(let text) = message.contentParts?.first else {
            Issue.record("no text part")
            return
        }
        #expect(text == prefix + "look")
    }

    @Test
    func fullHistoryTheModelCannotHoldGoesAsASummary() async throws {
        try await ChatHistoryTestStorage.run {
            var configuration = ChatConfigurationStore.load()
            configuration.contextLengthCap = 32_000
            ChatConfigurationStore.save(configuration)
            let long = String(repeating: "word ", count: 30_000)
            let chat = ChatSession()
            chat.selectedModel = "tiny-window-test-model"
            chat.carriedHistory = CarriedHistory(
                turns: [
                    HistoryTurn(id: UUID(), isUser: true, text: long),
                    HistoryTurn(id: UUID(), isUser: false, text: long),
                ],
                mode: .full
            )
            #expect(!chat.carriedHistoryFits(tokens: 1_000_000))
            #expect(chat.carriedHistoryFits(tokens: 10))
            let turn = ChatTurn(role: .user, content: "go")
            chat.turns = [turn]
            await chat.attachCarriedHistory()
            #expect(CarriedHistory.block(in: turn.injectedContextPrefix)?.contains("form=\"summary\"") == true)
        }
    }

    // MARK: - A continued chat continued again

    @Test(arguments: [HistoryHandoffMode.summary, .full])
    func theFirstOriginalSurvivesAChain(mode: HistoryHandoffMode) async throws {
        func next(after chat: ChatSession, saying text: String) async throws -> ChatSession {
            let taken = try ContinueWithAgent.source(
                for: UUID(),
                live: chat,
                stored: nil,
                isWorking: false,
                skipped: []
            ).get()
            let continued = ChatSession()
            continued.beginContinuation(of: taken)
            continued.carriedHistory?.mode = mode
            continued.turns = [ChatTurn(role: .user, content: text)]
            await continued.attachCarriedHistory()
            continued.turns.append(ChatTurn(role: .assistant, content: "reply to \(text)"))
            return continued
        }
        let a = ChatSession()
        a.turns = [ChatTurn(role: .user, content: "A-ASK"), ChatTurn(role: .assistant, content: "A-ANSWER")]
        let b = try await next(after: a, saying: "B-ASK")
        let c = try await next(after: b, saying: "C-ASK")
        let d = try await next(after: c, saying: "D-ASK")
        let block = try #require(d.carriedBlock)
        for text in ["A-ASK", "A-ANSWER", "B-ASK", "C-ASK", "reply to C-ASK"] {
            #expect(block.contains(text), "\(text)")
        }
        #expect(block.components(separatedBy: "<earlier_conversation").count == 2, "one block")
        #expect(block.components(separatedBy: "</earlier_conversation>").count == 2)
        #expect(block.components(separatedBy: "## From the conversations before that one").count == 2)
    }

    @Test
    func theInheritedPartIsCapped() {
        let block = "<earlier_conversation form=\"full\">\nintro\n\nnew\n</earlier_conversation>"
        let merged = CarriedHistory.adding("FIRST " + String(repeating: "x", count: 90_000), to: block)
        #expect(merged.count < CarriedHistory.restoredLimit + 300)
        #expect(merged.contains("FIRST "))
        #expect(CarriedHistory.body(of: block) == "new")
    }
}
