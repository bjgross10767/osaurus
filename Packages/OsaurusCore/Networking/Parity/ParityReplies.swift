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

/// The first answers to requests the phone may send again, for `lifetime`
/// or until the app quits. Answers are JSON objects; `duplicate` is set here.
actor ResendAnswers {
    /// Whose request it is: another key's request with the same id is
    /// another one, and never gets this one's answer.
    struct Request: Hashable {
        let keyNonce: String
        let id: UUID
    }

    private struct Entry {
        let token = UUID()
        let chat: UUID?
        let digest: String
        let answer: Task<ChatsAPI.Reply, Never>
        var finishedAt: Date?
        var bytes = 0
    }

    private let lifetime: TimeInterval
    private let maxAnswers: Int
    private let maxBytes: Int
    private var entries: [Request: Entry] = [:]

    init(lifetime: TimeInterval, maxAnswers: Int, maxBytes: Int) {
        (self.lifetime, self.maxAnswers, self.maxBytes) = (lifetime, maxAnswers, maxBytes)
    }

    /// Does the work once per `request`. The same request again gets the
    /// first one's answer, waiting for it when need be. Only a success is
    /// kept: after a refusal the work is done again. Nil when the id belongs
    /// to a request about another chat or with another `digest`. When full it
    /// refuses with `429`: forgetting an answer early could do work twice.
    func answer(
        _ request: Request,
        chat: UUID?,
        digest: String,
        now: Date = Date(),
        work: @escaping @Sendable () async -> ChatsAPI.Reply
    ) async -> ChatsAPI.Reply? {
        entries = entries.filter { now.timeIntervalSince($0.value.finishedAt ?? now) <= lifetime }
        while let first = entries[request] {
            guard first.digest == digest, first.chat == chat else { return nil }
            let reply = await first.answer.value
            if reply.status.code < 300 { return Self.marked(reply, duplicate: true) }
            if entries[request]?.token == first.token { entries[request] = nil }
        }
        guard entries.count < maxAnswers, entries.values.reduce(0, { $0 + $1.bytes }) < maxBytes else {
            return ChatMessagesAPI.Refusal(
                status: .tooManyRequests,
                code: "too_many_requests",
                message: "Too many of these requests in a short time. Nothing was done. Try again later."
            ).reply
        }
        let entry = Entry(chat: chat, digest: digest, answer: Task.detached { await work() })
        entries[request] = entry
        let reply = await entry.answer.value
        guard entries[request]?.token == entry.token else { return reply }
        guard reply.status.code < 300 else {
            entries[request] = nil
            return reply
        }
        entries[request]?.finishedAt = Date()
        entries[request]?.bytes = reply.body.count
        return Self.marked(reply, duplicate: false)
    }

    private static func marked(_ reply: ChatsAPI.Reply, duplicate: Bool) -> ChatsAPI.Reply {
        guard var object = (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any] else { return reply }
        object["duplicate"] = duplicate
        return .json(object, status: reply.status)
    }
}
