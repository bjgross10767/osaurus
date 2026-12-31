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

    var body: some View {
        if let carried = session.pendingCarriedHistory {
            HistoryHandoffRow(
                count: carried.turns.count,
                runtimeName: AgentManager.shared.agent(for: session.agentId ?? Agent.defaultId)?.displayName ?? "",
                mode: carried.mode,
                modes: CarriedHistory.modes,
                choose: { session.carriedHistory?.mode = $0 }
            )
        }
    }
}
