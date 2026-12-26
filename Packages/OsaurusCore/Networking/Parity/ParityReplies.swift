//
//  ParityReplies.swift
//  osaurus
//
//  What the phone's features answer alike: a question back before something
//  with consequences, and a request that is sent again.
//

import CryptoKit
import Foundation

extension ChatsAPI.Reply {
    /// `409 confirmation_required`: the person has to agree first. `details`
    /// go into `error`, beside its `message`.
    static func confirmationRequired(_ message: String, _ details: [String: Any] = [:]) -> ChatsAPI.Reply {
        let error: [String: Any] = ["code": "confirmation_required", "message": message, "type": "conflict_error"]
        return .json(["error": error.merging(details) { own, _ in own }], status: .conflict)
    }
}

/// What makes two requests the same one.
enum RequestDigest {
    /// Each part counts with its length, so parts never run into each other;
    /// nil differs from empty.
    static func of(_ parts: [Data?]) -> String {
        var hash = SHA256()
        for part in parts {
            withUnsafeBytes(of: Int64(part?.count ?? -1).littleEndian) { hash.update(bufferPointer: $0) }
            if let part { hash.update(data: part) }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// The first answers to requests the phone may send again, until the app
/// quits. Answers are JSON objects; `duplicate` is set here.
actor ResendAnswers {
    private struct Entry {
        let token = UUID()
        let digest: String
        let answer: Task<ChatsAPI.Reply, Never>
        var finishedAt: Date?
    }

    private let lifetime: TimeInterval
    private var entries: [UUID: Entry] = [:]

    init(lifetime: TimeInterval = .infinity) { self.lifetime = lifetime }

    /// Does the work once per `id`. The same request again gets the first
    /// one's answer, waiting for it when need be. Only a success is kept:
    /// after a refusal the work is done again. Nil when `id` belongs to a
    /// different request, so what the request is about (its chat) goes into
    /// `digest`.
    func answer(
        _ id: UUID,
        digest: String,
        now: Date = Date(),
        work: @escaping @Sendable () async -> ChatsAPI.Reply
    ) async -> ChatsAPI.Reply? {
        entries = entries.filter { now.timeIntervalSince($0.value.finishedAt ?? now) <= lifetime }
        while let first = entries[id] {
            guard first.digest == digest else { return nil }
            let reply = await first.answer.value
            if reply.status.code < 300 { return Self.marked(reply, duplicate: true) }
            if entries[id]?.token == first.token { entries[id] = nil }
        }
        let entry = Entry(digest: digest, answer: Task.detached { await work() })
        entries[id] = entry
        let reply = await entry.answer.value
        guard reply.status.code < 300 else {
            if entries[id]?.token == entry.token { entries[id] = nil }
            return reply
        }
        entries[id]?.finishedAt = Date()
        return Self.marked(reply, duplicate: false)
    }

    private static func marked(_ reply: ChatsAPI.Reply, duplicate: Bool) -> ChatsAPI.Reply {
        guard var object = (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any] else { return reply }
        object["duplicate"] = duplicate
        return .json(object, status: reply.status)
    }
}
