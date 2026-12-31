// Copyright © 2026 osaurus.

import Foundation

/// How far an agent is trusted to start work on other agents. An agent may
/// start or message one at its own level or below; a higher one needs the
/// owner's Allow for each message (`AgentStartPolicy`).
public enum AgentTrustLevel: String, Codable, CaseIterable, Sendable, Comparable {
    case restricted
    case standard
    case full

    private var rank: Int {
        switch self {
        case .restricted: return 0
        case .standard: return 1
        case .full: return 2
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }

    var displayName: String {
        switch self {
        case .restricted: return L("Restricted")
        case .standard: return L("Standard")
        case .full: return L("Full")
        }
    }
}

/// What a chat's running turn was started with, when that is less than its
/// agent's own level.
struct AgentTurnTrust: Codable, Equatable, Sendable {
    /// The lowest level in the chain of agents that led to the turn.
    var level: AgentTrustLevel
    /// A reply nobody approved is in the chat: Osaurus's tools ask, and
    /// Claude Code runs without its shell and file changes.
    var isLimited = false

    static let full = AgentTurnTrust(level: .full)
}

/// One change of an agent's level, kept as a record.
struct AgentTrustChange: Codable, Equatable, Sendable {
    let agentId: UUID
    let from: AgentTrustLevel
    let to: AgentTrustLevel
    let at: Date
}

/// Everything `AgentTrustStore` keeps on disk.
struct AgentTrustRecord: Codable, Equatable, Sendable {
    var levels: [UUID: AgentTrustLevel] = [:]
    var changes: [AgentTrustChange] = []
    /// Chats a lower agent has reached since a person last typed in them.
    var chats: [UUID: AgentTurnTrust] = [:]
    /// The lowest level behind each automation an agent made or changed.
    var automations: [UUID: AgentTrustLevel] = [:]
    /// The agents that made or changed each automation, whatever their level.
    var makers: [UUID: [UUID]] = [:]
    /// The record before this one was lost, so whatever has no entry is
    /// unknown rather than clean (`AgentTrustStore`).
    var isRecovered = false
}

extension AgentTrustRecord {
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            levels: try values.decode([UUID: AgentTrustLevel].self, forKey: .levels),
            changes: try values.decode([AgentTrustChange].self, forKey: .changes),
            chats: try values.decode([UUID: AgentTurnTrust].self, forKey: .chats),
            automations: try values.decode([UUID: AgentTrustLevel].self, forKey: .automations),
            makers: try values.decodeIfPresent([UUID: [UUID]].self, forKey: .makers) ?? [:],
            isRecovered: try values.decodeIfPresent(Bool.self, forKey: .isRecovered) ?? false
        )
    }
}
