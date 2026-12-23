//
//  DispatchSessionContinuationTests.swift
//  OsaurusCoreTests
//
//  `POST /agents/{id}/dispatch` with `osaurus_session_id`: the owner's
//  message goes into the named chat as its next user turn, under that chat's
//  id, in the chat's own folder; every other case is refused with its
//  reason, never run as a new chat and never accepted as a task that does
//  not start. The HTTP-level owner gate is in `SecureChannelE2ETests`.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct DispatchSessionContinuationTests {
    private func waitUntil(
        _ what: String,
        timeout: TimeInterval = 20,
        _ condition: () throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try !condition() {
            if Date() > deadline {
                Issue.record("timed out waiting for \(what)")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// A Mac chat: the person asked, the agent answered.
    private func macChat(agentId: UUID, folder: URL? = nil, hostDevice: String? = nil) -> ChatSessionData {
        ChatSessionData(
            id: UUID(),
            title: "MCP Server",
            createdAt: Date(),
            updatedAt: Date(),
            turns: [
                ChatTurnData(role: .user, content: "first", createdAt: Date()),
                ChatTurnData(role: .assistant, content: "answer", createdAt: Date(), completedAt: Date()),
            ],
            agentId: agentId,
            source: .chat,
            folderPath: folder?.path,
            hostDevice: hostDevice
        )
    }

    private func temporaryFolder(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "osaurus-dc-\(label)-\(UUID().uuidString.prefix(8))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func samePath(_ a: URL?, _ b: URL) -> Bool {
        a?.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// A session ready to answer from a mock engine, as a Mac window holds it.
    private func liveCopy(of chat: ChatSessionData, reply: [String]) -> ChatSession {
        let live = ChatSession()
        live.load(from: chat)
        live.toolsDisabledForTestingOverride = true
        live.forceChatEngineRouteForTests = true
        live.selectedModel = "dispatch-continue-test"
        live.chatEngineFactory = { _ in MockChatEngine(deltas: reply) }
        return live
    }

    /// A registered task driving `sessionId`, as a running dispatch is.
    private func activeTask(for sessionId: UUID, in manager: BackgroundTaskManager) -> BackgroundTaskState {
        let context = ExecutionContext(agentId: UUID())
        let state = BackgroundTaskState(
            id: sessionId,
            taskTitle: "running",
            agentId: context.agentId,
            chatSession: context.chatSession,
            executionContext: context,
            showToast: false
        )
        manager.registerTaskForTesting(state)
        return state
    }

    // MARK: - Accepted

    @Test
    func anOwnerContinuesTheNamedChatUnderItsOwnId() async throws {
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            let agent = Agent(name: "Dispatch continue test", autonomousExec: AutonomousExecConfig(enabled: false))
            AgentManager.shared.add(agent)
            let store = SyncConversationStore.shared
            let chat = macChat(agentId: agent.id)
            try store.saveSession(chat)
            let live = liveCopy(of: chat, reply: ["All ", "green."])
            LiveChatSessionRegistry.shared.register(live, id: chat.id)
            defer {
                LiveChatSessionRegistry.shared.unregister(id: chat.id)
                BackgroundTaskManager.shared.finalizeTask(chat.id)
                SyncService.shared.close()
                Task { _ = await AgentManager.shared.delete(id: agent.id) }
            }

            #expect(
                DispatchSessionContinuation.refusal(
                    sessionId: chat.id,
                    agentId: agent.id,
                    prompt: "status",
                    callerOwnsThisMac: true
                ) == nil
            )
            let request = DispatchSessionContinuation.request(
                prompt: "status",
                agentId: agent.id,
                sessionId: chat.id,
                externalSurface: false
            )
            let handle = try #require(await BackgroundTaskManager.shared.dispatchChat(request))
            #expect(handle.id == chat.id, "the task id is the chat's id")

            try await waitUntil("the reply is stored") {
                let turns = store.loadSession(id: chat.id)?.turns ?? []
                return turns.count == 4 && turns.last?.role == .assistant && turns.last?.content == "All green."
            }
            let stored = try #require(store.loadSession(id: chat.id))
            #expect(stored.turns.map(\.role) == [.user, .assistant, .user, .assistant])
            #expect(stored.turns.filter { $0.role == .user }.count == 2, "exactly one new user turn")
            #expect(stored.turns[2].content == "status")
        }
    }

    /// M1: the live chat's folder is the one it keeps, not the agent's
    /// working folder, and it is not marked a dispatch folder (which would
    /// lift the sandbox rule for an interactive pick).
    @Test
    func aLiveChatKeepsItsOwnFolderAndItIsNotMarkedADispatchFolder() async throws {
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            let chatFolder = try temporaryFolder("chat")
            let agentFolder = try temporaryFolder("agent")
            let agent = Agent(name: "Folder keep test", autonomousExec: AutonomousExecConfig(enabled: false))
            AgentManager.shared.add(agent)
            AgentManager.shared.updateWorkingFolder(for: agent.id, bookmark: nil, path: agentFolder.path)
            let store = SyncConversationStore.shared
            let chat = macChat(agentId: agent.id, folder: chatFolder)
            try store.saveSession(chat)
            let live = liveCopy(of: chat, reply: ["Done."])
            _ = await live.folderState.contextWaitingForRestore()
            #expect(samePath(live.folderState.rootPath, chatFolder))
            LiveChatSessionRegistry.shared.register(live, id: chat.id)
            defer {
                LiveChatSessionRegistry.shared.unregister(id: chat.id)
                BackgroundTaskManager.shared.finalizeTask(chat.id)
                live.folderState.clearFolder(reason: .sessionReset)
                SyncService.shared.close()
                try? FileManager.default.removeItem(at: chatFolder)
                try? FileManager.default.removeItem(at: agentFolder)
                Task { _ = await AgentManager.shared.delete(id: agent.id) }
            }

            let request = DispatchSessionContinuation.request(
                prompt: "status",
                agentId: agent.id,
                sessionId: chat.id,
                externalSurface: false
            )
            _ = try #require(await BackgroundTaskManager.shared.dispatchChat(request))
            try await waitUntil("the reply is stored") {
                store.loadSession(id: chat.id)?.turns.last?.content == "Done."
            }
            #expect(samePath(live.folderState.rootPath, chatFolder), "the agent's folder must not replace the chat's")
            #expect(!live.folderContextFromDispatchBookmark)
        }
    }

    /// No live copy: the dispatcher hydrates the stored chat, which ends on
    /// the agent's answer, and sends the message into it. A harness (coder)
    /// agent's chat keeps its stored folder, the harness process's cwd,
    /// over the agent's working folder. The runtime is gone, so the turn
    /// fails at once without launching anything.
    @Test
    func aStoredHarnessChatIsHydratedAndKeepsItsStoredFolder() async throws {
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            let chatFolder = try temporaryFolder("harness-chat")
            let agentFolder = try temporaryFolder("harness-agent")
            var agent = Agent(name: "Harness continue test", autonomousExec: AutonomousExecConfig(enabled: false))
            agent.runtime = .harness(UUID())
            AgentManager.shared.add(agent)
            AgentManager.shared.updateWorkingFolder(for: agent.id, bookmark: nil, path: agentFolder.path)
            #expect(AgentManager.shared.effectiveHarness(for: agent.id) != nil)
            let store = SyncConversationStore.shared
            let chat = macChat(agentId: agent.id, folder: chatFolder)
            try store.saveSession(chat)
            let manager = BackgroundTaskManager.makeForTesting()
            defer {
                manager.finalizeTask(chat.id)
                SyncService.shared.close()
                try? FileManager.default.removeItem(at: chatFolder)
                try? FileManager.default.removeItem(at: agentFolder)
                Task { _ = await AgentManager.shared.delete(id: agent.id) }
            }
            #expect(DispatchSessionContinuation.liveSession(chat.id, manager: manager) == nil)
            #expect(
                DispatchSessionContinuation.refusal(
                    sessionId: chat.id,
                    agentId: agent.id,
                    prompt: "status",
                    callerOwnsThisMac: true,
                    manager: manager
                ) == nil
            )

            let request = DispatchSessionContinuation.request(
                prompt: "status",
                agentId: agent.id,
                sessionId: chat.id,
                externalSurface: false
            )
            #expect(request.showToast, "a chat not open on the Mac still notifies")
            let handle = try #require(await manager.dispatchChat(request))
            #expect(handle.id == chat.id)
            let session = try #require(manager.backgroundTasks[chat.id]?.chatSession)
            _ = await session.folderState.contextWaitingForRestore()
            #expect(samePath(session.folderState.rootPath, chatFolder), "the stored folder is the chat's cwd")
            #expect(!session.folderContextFromDispatchBookmark)

            try await waitUntil("the message is stored as the next user turn") {
                let turns = store.loadSession(id: chat.id)?.turns ?? []
                return turns.count >= 3 && turns[2].role == .user && turns[2].content == "status"
            }
            let stored = try #require(store.loadSession(id: chat.id))
            #expect(stored.turns.prefix(2).map(\.content) == ["first", "answer"], "hydrated from disk")
            try await waitUntil("the task ends") { manager.backgroundTasks[chat.id]?.status.isActive != true }
        }
    }

    // MARK: - Refused

    @Test
    func aCallerWhoIsNotTheOwnerIsRefused() async throws {
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            defer { SyncService.shared.close() }
            let agentId = UUID()
            let chat = macChat(agentId: agentId)
            try SyncConversationStore.shared.saveSession(chat)
            let refusal = DispatchSessionContinuation.refusal(
                sessionId: chat.id,
                agentId: agentId,
                prompt: "status",
                callerOwnsThisMac: false
            )
            #expect(refusal == .ownerOnly)
            #expect(refusal?.status == .forbidden)
            #expect(refusal?.code == "owner_only")
        }
    }

    @Test
    func anotherAgentsChatIsRefusedAndNothingIsStarted() async throws {
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            let owner = Agent(name: "Chat owner", autonomousExec: AutonomousExecConfig(enabled: false))
            let other = Agent(name: "Other agent", autonomousExec: AutonomousExecConfig(enabled: false))
            AgentManager.shared.add(owner)
            AgentManager.shared.add(other)
            defer {
                SyncService.shared.close()
                Task {
                    _ = await AgentManager.shared.delete(id: owner.id)
                    _ = await AgentManager.shared.delete(id: other.id)
                }
            }
            let chat = macChat(agentId: owner.id)
            try SyncConversationStore.shared.saveSession(chat)

            let refusal = DispatchSessionContinuation.refusal(
                sessionId: chat.id,
                agentId: other.id,
                prompt: "status",
                callerOwnsThisMac: true
            )
            #expect(refusal == .agentMismatch)
            #expect(refusal?.status == .conflict)
            #expect(refusal?.code == "session_agent_mismatch")
            // The dispatcher refuses it too: no new chat in its place.
            let request = DispatchSessionContinuation.request(
                prompt: "status",
                agentId: other.id,
                sessionId: chat.id,
                externalSurface: false
            )
            #expect(await BackgroundTaskManager.shared.dispatchChat(request) == nil)
            #expect(SyncConversationStore.shared.loadSession(id: chat.id)?.turns.count == 2)
        }
    }

    @Test
    func anUnknownChatAndAPhoneBusyChatAreRefused() async throws {
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            defer { SyncService.shared.close() }
            let agentId = UUID()
            #expect(
                DispatchSessionContinuation.refusal(
                    sessionId: UUID(),
                    agentId: agentId,
                    prompt: "status",
                    callerOwnsThisMac: true
                )
                    == .sessionNotFound
            )
            let chat = macChat(agentId: agentId)
            try SyncConversationStore.shared.saveSession(chat)
            RemoteSessionContinuation.beginPhoneRun(chat.id)
            defer { RemoteSessionContinuation.endPhoneRun(chat.id) }
            let refusal = DispatchSessionContinuation.refusal(
                sessionId: chat.id,
                agentId: agentId,
                prompt: "status",
                callerOwnsThisMac: true
            )
            #expect(refusal == .busy)
            #expect(refusal?.status == .conflict)
            #expect(refusal?.code == "session_busy")

            // M3: the dispatcher checks again, so a phone run that started
            // after the HTTP check still keeps the message out.
            let manager = BackgroundTaskManager.makeForTesting()
            let continued = DispatchSessionContinuation.request(
                prompt: "status",
                agentId: agentId,
                sessionId: chat.id,
                externalSurface: false
            )
            #expect(manager.lookupReattachableSession(for: continued) == nil)
        }
    }

    /// A dispatch already running in the chat refuses a second message,
    /// and `/run` refuses to continue that chat (M3).
    @Test
    func aChatADispatchIsReplyingInIsRefusedHereAndByRun() async throws {
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            defer { SyncService.shared.close() }
            let agentId = UUID()
            let chat = macChat(agentId: agentId)
            try SyncConversationStore.shared.saveSession(chat)
            let manager = BackgroundTaskManager.makeForTesting()
            #expect(!RemoteSessionContinuation.isDispatchReplying(chat.id, manager: manager))
            let state = activeTask(for: chat.id, in: manager)
            defer { manager.finalizeTask(state.id) }

            let refusal = DispatchSessionContinuation.refusal(
                sessionId: chat.id,
                agentId: agentId,
                prompt: "status",
                callerOwnsThisMac: true,
                manager: manager
            )
            #expect(refusal == .busy)
            #expect(refusal?.code == "session_busy")
            #expect(RemoteSessionContinuation.isDispatchReplying(chat.id, manager: manager))
            #expect(DispatchSessionContinuation.streamErrorMessage(.busy).hasPrefix("session_busy:"))
            // M4: a dispatcher nil for this chat is reported as busy, its
            // real reason.
            #expect(
                DispatchSessionContinuation.refusalAfterDispatchFailed(
                    sessionId: chat.id,
                    agentId: agentId,
                    prompt: "status",
                    manager: manager
                ) == .busy
            )
        }
    }

    /// M4: a nil the check can't explain is the dispatcher's own failure,
    /// 500 `dispatch_failed`, never `session_busy`.
    @Test
    func anUnexplainedDispatcherRefusalIsDispatchFailedNotBusy() async throws {
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            defer { SyncService.shared.close() }
            let agentId = UUID()
            let chat = macChat(agentId: agentId)
            try SyncConversationStore.shared.saveSession(chat)
            let manager = BackgroundTaskManager.makeForTesting()
            let refusal = DispatchSessionContinuation.refusalAfterDispatchFailed(
                sessionId: chat.id,
                agentId: agentId,
                prompt: "status",
                manager: manager
            )
            #expect(refusal == .dispatchFailed)
            #expect(refusal.status == .internalServerError)
            #expect(refusal.code == "dispatch_failed")
        }
    }

    /// M4: `dispatchChat` rejects a built-in agent on every surface but the
    /// in-app chat, loopback included, so the check names that reason.
    @Test
    func aBuiltInAgentIsRefusedWithItsOwnCode() async throws {
        for id in [Agent.defaultId, Agent.architectId] {
            let refusal = DispatchSessionContinuation.refusal(
                sessionId: UUID(),
                agentId: id,
                prompt: "status",
                callerOwnsThisMac: true
            )
            #expect(refusal == .builtInAgent)
            #expect(refusal?.status == .forbidden)
            #expect(refusal?.code == "built_in_agent_not_exposable")
        }
    }

    /// M2: the early returns of `ChatSession.send` that start no reply.
    @Test
    func messagesTheChatWouldNotAnswerAreRefusedUpFront() {
        let claude = HarnessSelection.resolved(HarnessRuntime(name: "Claude Code", kind: .claudeCode))
        let pi = HarnessSelection.resolved(HarnessRuntime(name: "Pi", kind: .piRPC))
        func check(
            _ prompt: String,
            harness: HarnessSelection? = nil,
            host: String? = nil,
            busy: Bool = false,
            onboarding: Bool = false
        ) -> DispatchSessionContinuation.Refusal? {
            DispatchSessionContinuation.sendRefusal(
                prompt: prompt,
                harness: harness,
                hostDeviceElsewhere: host,
                localModelBusy: busy,
                onboarding: onboarding
            )
        }
        for command in ["/fast", " /FAST on ", "/fast off"] {
            let refusal = check(command, harness: claude)
            #expect(refusal == .localCommand("/fast"), "\(command)")
            #expect(refusal?.status == .badRequest)
            #expect(refusal?.code == "invalid_request")
            #expect(refusal?.message.contains("Mac") == true)
        }
        #expect(check("/fast", harness: pi) == nil, "only a Claude Code chat handles /fast")
        #expect(check("/fast", harness: nil) == nil)
        #expect(check("/faster", harness: claude) == nil)
        #expect(check("status", harness: claude) == nil)

        let elsewhere = check("status", host: "other-mac")
        #expect(elsewhere == .hostedElsewhere)
        #expect(elsewhere?.status == .conflict)
        #expect(elsewhere?.code == "session_hosted_elsewhere")
        // `send` hands `/fast` to the hosting Mac too.
        #expect(check("/fast", harness: claude, host: "other-mac") == .hostedElsewhere)

        let busy = check("status", busy: true)
        #expect(busy == .localModelBusy)
        #expect(busy?.code == "session_busy")
        #expect(check("status", onboarding: true)?.code == "session_busy")
        #expect(check("status") == nil)
    }

    /// M2: a synced chat hosted on another Mac is refused by the check, and
    /// a dispatch that skips it fails its task at once instead of hanging.
    @Test
    func aChatHostedOnAnotherMacIsRefusedAndNeverHangs() async throws {
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            let agent = Agent(name: "Hosted elsewhere test", autonomousExec: AutonomousExecConfig(enabled: false))
            AgentManager.shared.add(agent)
            let chat = macChat(agentId: agent.id, hostDevice: "device-of-another-mac")
            try SyncConversationStore.shared.saveSession(chat)
            let manager = BackgroundTaskManager.makeForTesting()
            defer {
                manager.finalizeTask(chat.id)
                SyncService.shared.close()
                Task { _ = await AgentManager.shared.delete(id: agent.id) }
            }

            #expect(
                DispatchSessionContinuation.refusal(
                    sessionId: chat.id,
                    agentId: agent.id,
                    prompt: "status",
                    callerOwnsThisMac: true,
                    manager: manager
                ) == .hostedElsewhere
            )
            let request = DispatchSessionContinuation.request(
                prompt: "status",
                agentId: agent.id,
                sessionId: chat.id,
                externalSurface: false
            )
            let handle = try #require(await manager.dispatchChat(request))
            try await waitUntil("the task fails with the reason", timeout: 5) {
                if case .failed(let summary) = manager.backgroundTasks[handle.id]?.status {
                    return summary == DispatchSessionContinuation.Refusal.hostedElsewhere.message
                }
                return false
            }
            #expect(SyncConversationStore.shared.loadSession(id: chat.id)?.turns.count == 2, "nothing sent")
        }
    }

    // MARK: - Request shape

    @Test
    func withoutTheFieldTheDispatchIsUnchanged() async throws {
        // Absent or null: no continuation, the dispatch runs as before
        // (`session_id` keeps mapping to the external session key).
        #expect(DispatchSessionContinuation.requestedSessionId(in: ["prompt": "hi", "session_id": "abc"]) == nil)
        #expect(
            DispatchSessionContinuation.requestedSessionId(in: ["prompt": "hi", "osaurus_session_id": NSNull()]) == nil
        )
        #expect(
            DispatchSessionContinuation.requestedSessionId(in: ["osaurus_session_id": "not-a-uuid"])
                == .failure(.invalidSessionId)
        )
        let id = UUID()
        #expect(
            DispatchSessionContinuation.requestedSessionId(in: ["osaurus_session_id": id.uuidString.lowercased()])
                == .success(id)
        )

        // A plain continuation (no user turn) still needs the chat to end on
        // the turn to answer: the new flag is what lets the prompt be it.
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            defer { SyncService.shared.close() }
            let agentId = UUID()
            let chat = macChat(agentId: agentId)
            try SyncConversationStore.shared.saveSession(chat)
            let manager = BackgroundTaskManager.makeForTesting()
            let plain = DispatchRequest(
                prompt: "status",
                agentId: agentId,
                showToast: false,
                continueSessionId: chat.id
            )
            #expect(manager.lookupReattachableSession(for: plain) == nil)
            let continued = DispatchSessionContinuation.request(
                prompt: "status",
                agentId: agentId,
                sessionId: chat.id,
                externalSurface: false
            )
            #expect(manager.lookupReattachableSession(for: continued)?.data.id == chat.id)
        }
    }
}
