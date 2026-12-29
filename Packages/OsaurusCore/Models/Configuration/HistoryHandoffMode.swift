//
//  HistoryHandoffMode.swift
//  osaurus
//
//  What a harness gets of a chat it has not seen, when the chat moves to it.
//

import Foundation

public enum HistoryHandoffMode: String, Codable, CaseIterable, Sendable {
    /// Recent exchanges nearly in full, older ones condensed.
    case summary
    /// The transcript text, up to a size cap.
    case full
    /// Nothing.
    case fresh

    /// Settings > Chat > When Switching Models, for a switch with no choice
    /// of its own.
    @MainActor static var configured: HistoryHandoffMode { ChatConfigurationStore.load().historyHandoff }

    /// The English label; views localize it.
    var title: String {
        switch self {
        case .summary: return "Summary"
        case .full: return "Full History"
        case .fresh: return "Start Fresh"
        }
    }
}
