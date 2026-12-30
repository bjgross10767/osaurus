//
//  ChatMetadataListing.swift
//  osaurus
//
//  `GET /chats`: the owner's chat list as metadata only (id, title, agent,
//  model, timestamps, archive and pin flags, source, project). Never message
//  content, prompts, tool output, folder paths or anything secret. `q` finds
//  chats by title or message text. Pure: the handler loads the sessions,
//  runs the message search and gathers the agents, this file parses the
//  query and shapes the rows.
//

import Foundation

enum ChatMetadataListing {
    static let defaultLimit = 200
    static let maxLimit = 1000
    static let maxSearchLength = 200

    struct Query: Equatable {
        var updatedSince: Date?
        var includeArchived = false
        var limit = ChatMetadataListing.defaultLimit
        /// `q`, trimmed; nil when absent or blank.
        var search: String?
    }

    /// The live numbers on a row, from the same stores as the sidebar's
    /// badges.
    struct Activity {
        var waitingMessages: [UUID: Int] = [:]
        var runningSubagents: [UUID: Int] = [:]
        /// The sidebar's marks. Nil for a caller who may not read chat
        /// content, whose rows then leave out `activity` and `failed_at`.
        var marks: Marks?

        struct Marks {
            var indicators: [UUID: SessionActivityMonitor.Status] = [:]
            var failedAt: [UUID: Date] = [:]

            func fields(for chat: UUID) -> [String: Any] {
                let activity: String? =
                    switch indicators[chat] {
                    case .working: "working"
                    case .waitingForInput: "waiting"
                    case .failed: "failed"
                    case nil: nil
                    }
                return [
                    "activity": activity.map { $0 as Any } ?? NSNull(),
                    "failed_at": failedAt[chat].map { ChatMetadataListing.formatDate($0) as Any } ?? NSNull(),
                ]
            }
        }

        @MainActor
        static func current(readsContent: Bool = false) -> Activity {
            let monitor = SessionActivityMonitor.shared
            return Activity(
                waitingMessages: ChatRelayService.shared.waitingCounts,
                runningSubagents: RunningSubagentStore.shared.counts,
                marks: readsContent
                    ? Marks(indicators: monitor.indicators, failedAt: monitor.failures.mapValues(\.failedAt))
                    : nil
            )
        }
    }

    /// What rows say about agents: names, the Claude Code settings of the
    /// agents a Claude Code harness runs, and those whose subagents the app
    /// can't see. Carries the rows' live activity too.
    struct Agents {
        var names: [UUID: String] = [:]
        var claudeCode: [UUID: ClaudeCodeAgentConfig] = [:]
        /// Agents run by a harness that doesn't report its subagents.
        var unreportedSubagents: Set<UUID> = []
        var activity = Activity()

        @MainActor
        static func current(readsContent: Bool = false) -> Agents {
            let manager = AgentManager.shared
            var agents = Agents()
            agents.activity = .current(readsContent: readsContent)
            for agent in manager.agents where agents.names[agent.id] == nil {
                agents.names[agent.id] = agent.name
                guard let harness = manager.effectiveRuntime(for: agent).harnessId else { continue }
                if HarnessRuntimeStore.shared.runtime(id: harness)?.kind == .claudeCode {
                    agents.claudeCode[agent.id] = manager.effectiveClaudeCodeConfig(for: agent.id)
                } else {
                    agents.unreportedSubagents.insert(agent.id)
                }
            }
            return agents
        }
    }

    /// Parses `updated_since`, `include_archived`, `limit` and `q`. Unknown
    /// parameters are ignored. Returns a short reason for a bad value.
    static func parseQuery(_ items: [String: String]) -> Result<Query, QueryError> {
        var query = Query()
        if let raw = items["updated_since"]?.trimmingCharacters(in: .whitespaces) {
            guard let date = parseDate(raw) else {
                return .failure(QueryError("updated_since must be an ISO 8601 date-time, e.g. 2026-12-01T00:00:00Z."))
            }
            query.updatedSince = date
        }
        if let raw = items["include_archived"]?.trimmingCharacters(in: .whitespaces).lowercased() {
            switch raw {
            case "true", "1": query.includeArchived = true
            case "false", "0": query.includeArchived = false
            default: return .failure(QueryError("include_archived must be true or false."))
            }
        }
        if let raw = items["limit"]?.trimmingCharacters(in: .whitespaces) {
            guard let limit = Int(raw), (1 ... maxLimit).contains(limit) else {
                return .failure(QueryError("limit must be an integer from 1 to \(maxLimit)."))
            }
            query.limit = limit
        }
        if let raw = items["q"] {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count <= maxSearchLength else {
                return .failure(QueryError("q must be at most \(maxSearchLength) characters."))
            }
            query.search = trimmed.isEmpty ? nil : trimmed
        }
        return .success(query)
    }

    struct QueryError: Error, Equatable {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    /// The response body: `{"chats": [...], "truncated": Bool}`, newest
    /// `updated_at` first. With `q`, a chat matches when its title contains
    /// it (case-insensitive) or it is in `contentMatches`, the chats whose
    /// messages the app's full-text search found it in.
    static func responseObject(
        sessions: [ChatSessionData],
        query: Query,
        contentMatches: Set<UUID> = [],
        agents: Agents,
        replies: ChatReplies.Listing? = nil,
        extras: ChatRowExtras = .init()
    ) -> [String: Any] {
        let matching =
            sessions
            .filter { session in
                if session.archived && !query.includeArchived { return false }
                if let since = query.updatedSince, session.updatedAt < since { return false }
                if let search = query.search {
                    return contentMatches.contains(session.id)
                        || session.title.range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                }
                return true
            }
            .sorted { lhs, rhs in
                lhs.updatedAt != rhs.updatedAt
                    ? lhs.updatedAt > rhs.updatedAt : lhs.id.uuidString < rhs.id.uuidString
            }
        let rows = matching.prefix(query.limit).map {
            row(for: $0, agents: agents, replies: replies, extras: extras)
        }
        return ["chats": rows, "truncated": matching.count > query.limit]
    }

    /// One chat's metadata. Adding a field here is an API change: keep it to
    /// metadata the chat window already shows. `model` is the chat's selected
    /// model; `coder_model` and `effort` are what a Claude Code harness agent
    /// launches with now (null for other agents, and `effort` when unset).
    /// `running_subagents` is null when the app can't tell: a harness that
    /// doesn't report them, or a chat that runs on another Mac.
    /// `replying` and `reply_id` say whether a reply is being written now.
    /// They and `extras`, the phone features' fields, are left out for a
    /// caller who may not read chat content, as are `activity` and
    /// `failed_at` (`Activity.marks`), which need no release.
    static func row(
        for session: ChatSessionData,
        agents: Agents,
        replies: ChatReplies.Listing? = nil,
        extras: ChatRowExtras = .init()
    ) -> [String: Any] {
        let agentId = session.agentId ?? Agent.defaultId
        let model = session.selectedModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let claudeCode = agents.claudeCode[agentId]
        // A count the sidebar shows is always sent; only a zero can be unknown.
        let subagents = agents.activity.runningSubagents[session.id] ?? 0
        let runsElsewhere = session.workspace.map { !$0.isServedForTeammate } ?? false
        let unknown = subagents == 0 && (runsElsewhere || agents.unreportedSubagents.contains(agentId))
        let row: [String: Any] = [
            "id": session.id.uuidString,
            "title": session.title,
            "agent_id": agentId.uuidString,
            "agent_name": agents.names[agentId].map { $0 as Any } ?? NSNull(),
            "model": model.isEmpty ? NSNull() as Any : model,
            "coder_model": claudeCode.map { $0.resolvedModel as Any } ?? NSNull(),
            "effort": claudeCode?.resolvedEffort.map { $0.rawValue as Any } ?? NSNull(),
            "created_at": formatDate(session.createdAt),
            "updated_at": formatDate(session.updatedAt),
            "archived": session.archived,
            "pinned": session.pinned,
            "source": session.source.rawValue,
            "project_id": session.projectId.map { $0.uuidString as Any } ?? NSNull(),
            "waiting_messages": agents.activity.waitingMessages[session.id] ?? 0,
            "running_subagents": unknown ? NSNull() as Any : subagents,
        ]
        return row.merging(agents.activity.marks?.fields(for: session.id) ?? [:]) { row, _ in row }
            .merging(replies?.fields(for: session.id) ?? [:]) { row, _ in row }
            .merging(extras.fields(for: session)) { row, _ in row }
    }

    static func formatDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// ISO 8601 with or without fractional seconds.
    static func parseDate(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }
}
