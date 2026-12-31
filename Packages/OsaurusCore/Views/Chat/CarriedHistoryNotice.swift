//
//  CarriedHistoryNotice.swift
//  osaurus
//
//  The line above the composer of a chat that continues another one: what
//  its first message will carry, with the model-switch prompt's choice of
//  summary or full history. Gone once that message is sent.
//

import SwiftUI

struct CarriedHistoryNotice: View {
    @ObservedObject var session: ChatSession
    /// The size of the full history, once written.
    @State private var fullTokens = 0

    var body: some View {
        if let carried = session.pendingCarriedHistory {
            let tooLarge = carried.mode == .full && !session.carriedHistoryFits(tokens: fullTokens)
            HistoryHandoffRow(
                count: carried.turns.count,
                runtimeName: AgentManager.shared.agent(for: session.agentId ?? Agent.defaultId)?.displayName ?? "",
                mode: tooLarge ? .summary : carried.mode,
                modes: CarriedHistory.modes,
                note: tooLarge
                    ? L("Full History doesn't fit this model's context. Sending a summary instead.") : nil,
                choose: { session.carriedHistory?.mode = $0 }
            )
            .task(id: session.sessionId) {
                let turns = carried.turns
                let inherited = carried.inherited
                fullTokens = await Task.detached {
                    ContextBudgetManager.estimateTokens(
                        for: HistoryHandoffBuilder.full(turns).map { CarriedHistory.adding(inherited, to: $0) }
                    )
                }.value
            }
        }
    }
}
