//
//  HarnessClarifyBridgeTests.swift
//  osaurusTests
//
//  `clarify` on a harness: only a token that names it reaches it, other
//  agents only while a person can answer, the question waits on the chat's
//  card (and, for agents other than the Architect, on the attention
//  channels), and every way the card closes tells the model what to do next.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct HarnessClarifyBridgeTests {
    private let chatId = UUID()

    private func architectGrant(chatId: UUID?) -> HarnessGrant {
        HarnessGrant(
            agentId: Agent.architectId, chatId: chatId, allowsConfigWrites: false,
            allowedToolNames: HarnessGrantStore.architectToolNames, expiresAt: nil)
    }

    private func withQueue<T>(_ queue: PromptQueue?, _ body: () async throws -> T) async rethrows -> T {
        let previous = HarnessClarifyBridge.queue
        let previousAnswers = HarnessClarifyBridge.answerOverride
        HarnessClarifyBridge.queue = { [chatId] in $0 == chatId ? queue : nil }
        HarnessClarifyBridge.answerOverride = nil
        defer {
            HarnessClarifyBridge.queue = previous
            HarnessClarifyBridge.answerOverride = previousAnswers
        }
        return try await body()
    }

    private func agentGrant(chatId: UUID?) -> HarnessGrant {
        HarnessGrant(
            agentId: UUID(),
            chatId: chatId,
            allowsConfigWrites: false,
            allowedToolNames: ["clarify", "osaurus_inspect"],
            expiresAt: nil
        )
    }

    /// Runs `body` with a person present (or not) in `chatId`, a fresh
    /// attention center, and a monitor that watches it.
    private func withPerson<T>(
        present: Bool,
        _ body: (AttentionCenter, SessionActivityMonitor) async throws -> T
    ) async rethrows -> T {
        let previousPresence = HarnessBridgeCall.personCanAnswer
        let previousAttention = HarnessClarifyBridge.attention
        let center = AttentionCenter()
        HarnessBridgeCall.personCanAnswer = { [chatId] in present && $0 == chatId }
        HarnessClarifyBridge.attention = { center }
        defer {
            HarnessBridgeCall.personCanAnswer = previousPresence
            HarnessClarifyBridge.attention = previousAttention
        }
        return try await body(center, SessionActivityMonitor(attention: center))
    }

    private func clarifyState(_ queue: PromptQueue) async throws -> ClarifyPromptState {
        for _ in 0 ..< 200 {
            if case .clarify(let state) = queue.current { return state }
            await Task.yield()
        }
        throw CancellationError()
    }

    private func object(_ envelope: String) throws -> [String: JSONValue] {
        try #require(JSONValue.parse(envelope)?.objectValue, "\(envelope)")
    }

    @Test func onlyATokenThatNamesClarifyMayCallIt() {
        #expect(architectGrant(chatId: chatId).permitsTool("clarify"))
        let deferred = HarnessGrant(agentId: UUID(), allowsConfigWrites: false, allowedToolNames: nil, expiresAt: nil)
        #expect(!deferred.permitsTool("clarify"))
        let listed = HarnessGrant(
            agentId: UUID(), allowsConfigWrites: false, allowedToolNames: ["status"], expiresAt: nil)
        #expect(!listed.permitsTool("clarify"))
        #expect(HarnessToolSurface.filtered(["clarify", "status"]).contains("clarify"))
        #expect(ClaudeCodeConfiguration.architectToolPatterns.contains("clarify"))
        #expect(agentGrant(chatId: chatId).permitsTool("clarify"))
    }

    @Test func anyAgentMayAskOnlyWhileAPersonCanAnswer() async {
        await withPerson(present: true) { _, _ in
            #expect(HarnessClarifyBridge.canAsk(grant: agentGrant(chatId: chatId)))
            #expect(!HarnessClarifyBridge.canAsk(grant: agentGrant(chatId: nil)))
            #expect(!HarnessClarifyBridge.canAsk(grant: agentGrant(chatId: UUID())))
        }
        await withPerson(present: false) { _, _ in
            #expect(!HarnessClarifyBridge.canAsk(grant: agentGrant(chatId: chatId)))
            // The Architect's rule is unchanged: its card reports a missing window.
            #expect(HarnessClarifyBridge.canAsk(grant: architectGrant(chatId: chatId)))
            #expect(HarnessClarifyBridge.canAsk(grant: architectGrant(chatId: nil)))
            // Listing does not wait for a person: the process keeps its list.
            #expect(HarnessClarifyBridge.canList(grant: agentGrant(chatId: chatId)))
            #expect(!HarnessClarifyBridge.canList(grant: agentGrant(chatId: nil)))
            #expect(HarnessClarifyBridge.canList(grant: architectGrant(chatId: nil)))
        }
    }

    @Test func aChatWithNobodyToAnswerRefusesWithoutACard() async throws {
        let queue = PromptQueue()
        try await withQueue(queue) {
            try await withPerson(present: false) { center, _ in
                let result = try object(
                    try await HTTPHandler.executeBridgeCall(
                        toolName: "clarify",
                        argumentsJSON: #"{"question":"Q?"}"#,
                        grant: agentGrant(chatId: chatId),
                        attended: nil,
                        toolCallId: nil
                    )
                )
                #expect(result["ok"]?.boolValue == false)
                #expect(result["message"]?.stringValue == HarnessClarifyBridge.nobodyToAskMessage)
                #expect(queue.current == nil)
                #expect(center.pending.isEmpty)
            }
        }
    }

    @Test func anAgentsQuestionMarksTheChatWaitingUntilAnswered() async throws {
        let queue = PromptQueue()
        try await withQueue(queue) {
            try await withPerson(present: true) { center, monitor in
                let call = Task {
                    try await HTTPHandler.executeBridgeCall(
                        toolName: "clarify",
                        argumentsJSON: #"{"question":"Which folder?","options":["Inbox","Archive"]}"#,
                        grant: agentGrant(chatId: chatId),
                        attended: nil,
                        toolCallId: "toolu_a"
                    )
                }
                let state = try await clarifyState(queue)
                let item = try #require(center.pending.first)
                #expect(item.kind == .clarification)
                #expect(item.sessionId == chatId)
                #expect(item.body == "Which folder?")
                #expect(item.replyOptions == ["Inbox", "Archive"])
                #expect(monitor.status(for: chatId) == .waitingForInput)
                state.submit("Archive")
                queue.advance()
                let result = try object(try await call.value)
                #expect(result["result"]?.objectValue?["answer"]?.stringValue == "Archive")
                #expect(center.pending.isEmpty)
                #expect(monitor.status(for: chatId) == nil)
            }
        }
    }

    @Test func aReplyFromANotificationAnswersTheCall() async throws {
        let queue = PromptQueue()
        try await withQueue(queue) {
            try await withPerson(present: true) { center, monitor in
                let call = Task {
                    await HarnessClarifyBridge.executeForAgent(
                        grant: agentGrant(chatId: chatId),
                        argumentsJSON: #"{"question":"Which folder?"}"#
                    )
                }
                _ = try await clarifyState(queue)
                let item = try #require(center.pending.first)
                #expect(
                    center.resolve(
                        id: item.id,
                        with: AttentionResolution(outcome: .replied, surface: .desktop, replyText: " Inbox ")
                    )
                )
                let result = try object(await call.value)
                #expect(result["result"]?.objectValue?["answer"]?.stringValue == "Inbox")
                #expect(queue.current == nil)
                #expect(monitor.status(for: chatId) == nil)
            }
        }
    }

    @Test func stopAndExpiryClearTheWaitingState() async throws {
        let queue = PromptQueue()
        try await withQueue(queue) {
            try await withPerson(present: true) { center, monitor in
                let call = Task {
                    await HarnessClarifyBridge.executeForAgent(
                        grant: agentGrant(chatId: chatId),
                        argumentsJSON: #"{"question":"Q?"}"#
                    )
                }
                _ = try await clarifyState(queue)
                #expect(monitor.status(for: chatId) == .waitingForInput)
                call.cancel()
                let stopped = try object(await call.value)
                #expect(stopped["message"]?.stringValue?.contains("stopped this turn") == true)
                for _ in 0 ..< 200 where queue.current != nil || !center.pending.isEmpty { await Task.yield() }
                #expect(queue.current == nil)
                #expect(center.pending.isEmpty)
                #expect(monitor.status(for: chatId) == nil)

                let expired = try object(
                    await HarnessClarifyBridge.execute(
                        chatId: chatId,
                        argumentsJSON: #"{"question":"Q?"}"#,
                        window: 0.05,
                        askingAgentId: UUID()
                    )
                )
                #expect(expired["message"]?.stringValue?.contains("Nobody answered") == true)
                #expect(center.pending.isEmpty)
                #expect(monitor.status(for: chatId) == nil)
            }
        }
    }

    @Test func theArchitectsQuestionStaysOnTheCardOnly() async throws {
        let queue = PromptQueue()
        try await withQueue(queue) {
            try await withPerson(present: true) { center, _ in
                let call = Task {
                    try await HTTPHandler.executeBridgeCall(
                        toolName: "clarify",
                        argumentsJSON: #"{"question":"Q?"}"#,
                        grant: architectGrant(chatId: chatId),
                        attended: nil,
                        toolCallId: nil
                    )
                }
                let state = try await clarifyState(queue)
                #expect(center.pending.isEmpty)
                state.submit("Yes")
                queue.advance()
                _ = try await call.value
            }
        }
    }

    @Test func agentsAreToldToOfferRankedChoicesAndAskOnlyThere() {
        let text = HarnessClarifyBridge.agentToolDescription
        #expect(text.contains("2 to 4"))
        #expect(text.contains("recommended option first"))
        #expect(text.contains("do not also"))
        #expect(HarnessClarifyBridge.description != text)
        for scalar in Array(text.unicodeScalars) + Array(HarnessClarifyBridge.nobodyToAskMessage.unicodeScalars) {
            #expect(scalar != "\u{2014}" && scalar != "\u{2013}")
        }
    }

    @Test func theAnswerOnTheCardIsTheCallsResult() async throws {
        let queue = PromptQueue()
        try await withQueue(queue) {
            let call = Task {
                try await HTTPHandler.executeBridgeCall(
                    toolName: "clarify",
                    argumentsJSON: #"{"question":"Which folder?","options":["Inbox","Archive"]}"#,
                    grant: architectGrant(chatId: chatId), attended: nil, toolCallId: "toolu_q")
            }
            let state = try await clarifyState(queue)
            #expect(state.question == "Which folder?")
            #expect(state.options == ["Inbox", "Archive"])
            let expiresAt = try #require(state.expiresAt)
            #expect(expiresAt.timeIntervalSinceNow > 13 * 60)
            #expect(expiresAt.timeIntervalSinceNow < TimeInterval(ClaudeCodeConfiguration.mcpToolTimeoutMilliseconds) / 1000)
            state.submit("Archive")
            queue.advance()
            let result = try object(try await call.value)
            #expect(result["ok"]?.boolValue == true)
            #expect(result["result"]?.objectValue?["answer"]?.stringValue == "Archive")
        }
    }

    @Test func closingTheCardTellsTheModelToAskInAReply() async throws {
        let queue = PromptQueue()
        try await withQueue(queue) {
            let call = Task {
                await HarnessClarifyBridge.execute(chatId: chatId, argumentsJSON: #"{"question":"Which folder?"}"#)
            }
            let state = try await clarifyState(queue)
            queue.dismiss([ObjectIdentifier(state)])
            let result = try object(await call.value)
            #expect(result["ok"]?.boolValue == false)
            #expect(result["message"]?.stringValue?.contains("short plain reply") == true)
            #expect(queue.current == nil)
        }
    }

    @Test func noWindowAndExpiryFailWithoutWaiting() async throws {
        try await withQueue(nil) {
            let result = try object(await HarnessClarifyBridge.execute(chatId: chatId, argumentsJSON: #"{"question":"Q?"}"#))
            #expect(result["ok"]?.boolValue == false)
            #expect(result["message"]?.stringValue?.contains("No window shows this chat") == true)
        }
        let queue = PromptQueue()
        try await withQueue(queue) {
            let result = try object(
                await HarnessClarifyBridge.execute(chatId: chatId, argumentsJSON: #"{"question":"Q?"}"#, window: 0.05))
            #expect(result["ok"]?.boolValue == false)
            #expect(result["message"]?.stringValue?.contains("Nobody answered") == true)
            #expect(queue.current == nil)
        }
    }

    @Test func stopClosesTheCard() async throws {
        let queue = PromptQueue()
        try await withQueue(queue) {
            let call = Task {
                await HarnessClarifyBridge.execute(chatId: chatId, argumentsJSON: #"{"question":"Q?"}"#)
            }
            _ = try await clarifyState(queue)
            call.cancel()
            _ = await call.value
            for _ in 0 ..< 200 where queue.current != nil { await Task.yield() }
            #expect(queue.current == nil)
        }
    }

    @Test func badArgumentsFailLikeTheBuiltInTool() async throws {
        try await withQueue(PromptQueue()) {
            let result = try object(await HarnessClarifyBridge.execute(chatId: chatId, argumentsJSON: #"{"question":"  "}"#))
            #expect(result["ok"]?.boolValue == false)
            #expect(result["kind"]?.stringValue == "invalid_args")
        }
    }

    @Test func otherAgentsDontReachTheCardWithoutAPerson() async throws {
        let queue = PromptQueue()
        try await withQueue(queue) {
            let other = HarnessGrant(
                agentId: UUID(),
                chatId: chatId,
                allowsConfigWrites: false,
                allowedToolNames: HarnessGrantStore.architectToolNames,
                expiresAt: nil
            )
            let previous = HarnessBridgeCall.personCanAnswer
            HarnessBridgeCall.personCanAnswer = { _ in false }
            defer { HarnessBridgeCall.personCanAnswer = previous }
            _ = try? await HTTPHandler.executeBridgeCall(
                toolName: "clarify",
                argumentsJSON: #"{"question":"Q?"}"#,
                grant: other,
                attended: nil,
                toolCallId: nil
            )
            #expect(queue.current == nil)
        }
    }

    @Test func theEvalSeamAnswersInPlaceOfThePerson() async throws {
        try await withQueue(nil) {
            HarnessClarifyBridge.answerOverride = { [chatId] asked, _ in asked == chatId ? "Inbox" : nil }
            let result = try object(await HarnessClarifyBridge.execute(chatId: chatId, argumentsJSON: #"{"question":"Q?"}"#))
            #expect(result["result"]?.objectValue?["answer"]?.stringValue == "Inbox")
        }
    }

    @Test func theEvalSeamAnswersAnyAgentsTurn() async throws {
        try await withQueue(nil) {
            try await withPerson(present: true) { center, _ in
                HarnessClarifyBridge.answerOverride = { [chatId] asked, _ in asked == chatId ? "Archive" : nil }
                let result = try object(
                    try await HTTPHandler.executeBridgeCall(
                        toolName: "clarify",
                        argumentsJSON: #"{"question":"Q?"}"#,
                        grant: agentGrant(chatId: chatId),
                        attended: nil,
                        toolCallId: nil
                    )
                )
                #expect(result["result"]?.objectValue?["answer"]?.stringValue == "Archive")
                #expect(center.pending.isEmpty)
            }
        }
    }
}
