//
//  ContinueWithAgent.swift
//  osaurus
//
//  "Continue with Another Agent…": opens a new chat with the chosen agent
//  that will carry the conversation with its first message. The original is
//  only read, and nothing goes to a model here.
//

import Foundation

@MainActor
enum ContinueWithAgent {
    /// What is taken from the original chat.
    struct Source {
        var title: String
        var agentId: UUID?
        var projectId: UUID?
        var carried: CarriedHistory
    }

    enum Failure: Error, Equatable {
        /// A reply is being written, so the history isn't settled.
        case replying
        /// Nothing to carry.
        case empty
    }

    /// The chat `id`, from `live` when a surface holds it, else as saved.
    static func source(
        for id: UUID,
        live: ChatSession?,
        stored: ChatSessionData?,
        isWorking: Bool,
        skipped: Set<UUID>
    ) -> Result<Source, Failure> {
        let data: ChatSessionData
        let turns: [ChatTurn]
        if let live, !live.turns.isEmpty {
            if live.isReplying { return .failure(.replying) }
            data = live.toSessionData()
            turns = live.turns
        } else {
            if isWorking { return .failure(.replying) }
            guard let stored else { return .failure(.empty) }
            data = stored
            turns = ChatHistoryWriter.foldingToolResults(stored.turns).map { ChatTurn(from: $0) }
        }
        let history = ChatSession.historyTurns(of: turns[...], skipped: skipped)
        guard !history.isEmpty else { return .failure(.empty) }
        let summary = data.conversationSummary.flatMap {
            ContextCompactionService.summaryIsValid($0, for: turns) ? $0 : nil
        }
        return .success(
            Source(
                title: data.title,
                agentId: data.agentId,
                projectId: data.projectId,
                carried: CarriedHistory(
                    turns: history,
                    prior: summary.map { .init(text: $0.summaryText, covered: Set($0.coveredTurnIds)) },
                    inherited: turns.lazy.compactMap { CarriedHistory.block(in: $0.injectedContextPrefix) }.first
                        .flatMap(CarriedHistory.body)
                )
            )
        )
    }

    /// Continues chat `id` with `agentId` in the window `windowState`.
    static func start(chatId id: UUID, agentId: UUID, in windowState: ChatWindowState) {
        let live =
            ChatWindowManager.shared.sessions(forSessionId: id).first
            ?? LiveChatSessionRegistry.shared.registeredSession(for: id)
        let needsStored = live?.turns.isEmpty ?? true
        let result = source(
            for: id,
            live: live,
            stored: needsStored ? ChatSessionStore.load(id: id) : nil,
            isWorking: SessionActivityMonitor.shared.status(for: id)?.isLive == true,
            skipped: HistoryHandoffStore.shared.record(id).skipped
        )
        switch result {
        case .success(let source):
            windowState.continueChat(source, with: agentId)
        case .failure(let failure):
            let scope = ThemedAlertScope.chat(windowState.windowId)
            let requestId = UUID()
            ThemedAlertCenter.shared.present(
                ThemedAlertRequest(
                    id: requestId,
                    title: L("Can't Continue This Chat Yet"),
                    message: failure == .replying
                        ? L("Wait for the reply to finish, then continue it with another agent.")
                        : L("This chat has no messages to carry over."),
                    buttons: [.cancel(L("OK"))],
                    onDismiss: { ThemedAlertCenter.shared.dismiss(scope: scope, id: requestId) }
                ),
                scope: scope
            )
        }
    }
}
