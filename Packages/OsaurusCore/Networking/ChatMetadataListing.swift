//
//  ChatMetadataListing.swift
//  osaurus
//
//  `GET /chats`: the owner's chat list as metadata only (id, title, agent,
//  timestamps, archive and pin flags, source, project). Never message content,
//  prompts, tool output, folder paths or anything secret. Pure: the
//  handler loads the sessions and resolves agent names, this file parses
//  the query and shapes the rows.
//

import Foundation

enum ChatMetadataListing {
    static let defaultLimit = 200
    static let maxLimit = 1000

    struct Query: Equatable {
        var updatedSince: Date?
        var includeArchived = false
        var limit = ChatMetadataListing.defaultLimit
    }

    /// Parses `updated_since`, `include_archived` and `limit`. Unknown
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
        return .success(query)
    }

    struct QueryError: Error, Equatable {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    /// The response body: `{"chats": [...], "truncated": Bool}`, newest
    /// `updated_at` first. `agentName` resolves an agent id (the Default
    /// agent's id for chats with none) to its name.
    static func responseObject(
        sessions: [ChatSessionData],
        query: Query,
        agentName: (UUID) -> String?
    ) -> [String: Any] {
        let matching =
            sessions
            .filter { session in
                if session.archived && !query.includeArchived { return false }
                if let since = query.updatedSince, session.updatedAt < since { return false }
                return true
            }
            .sorted { lhs, rhs in
                lhs.updatedAt != rhs.updatedAt
                    ? lhs.updatedAt > rhs.updatedAt : lhs.id.uuidString < rhs.id.uuidString
            }
        let rows = matching.prefix(query.limit).map { row(for: $0, agentName: agentName) }
        return ["chats": rows, "truncated": matching.count > query.limit]
    }

    /// One chat's metadata. Adding a field here is an API change: keep it to
    /// metadata the sidebar already shows.
    static func row(for session: ChatSessionData, agentName: (UUID) -> String?) -> [String: Any] {
        let agentId = session.agentId ?? Agent.defaultId
        return [
            "id": session.id.uuidString,
            "title": session.title,
            "agent_id": agentId.uuidString,
            "agent_name": agentName(agentId).map { $0 as Any } ?? NSNull(),
            "created_at": formatDate(session.createdAt),
            "updated_at": formatDate(session.updatedAt),
            "archived": session.archived,
            "pinned": session.pinned,
            "source": session.source.rawValue,
            "project_id": session.projectId.map { $0.uuidString as Any } ?? NSNull(),
        ]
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
