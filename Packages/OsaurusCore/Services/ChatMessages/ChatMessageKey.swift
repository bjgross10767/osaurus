//
//  ChatMessageKey.swift
//  osaurus
//
//  Which access key a message from the phone came with, never the key
//  itself. A message can wait for hours; one whose key was revoked or ended
//  meanwhile must not run (a lost phone).
//

import Foundation

/// The key a reply's message came with no longer lets it run.
struct ChatMessageKeyEnded: LocalizedError {
    var errorDescription: String? {
        L("Not sent: the access key this message from your phone came with was revoked or has expired.")
    }
}

struct ChatMessageKey: Codable, Equatable, Sendable {
    let nonce: String
    let issuer: String
    let counter: UInt64
    let expiresAt: Date?

    enum State: Sendable {
        case active, revoked, expired
        /// The Mac's list of keys can't be read now.
        case unknown
    }

    var state: State {
        if RevocationStore.shared.isRevoked(address: issuer, nonce: nonce, cnt: counter) { return .revoked }
        if let expiresAt, expiresAt <= Date() { return .expired }
        switch APIKeyManager.shared.knows(nonce: nonce) {
        case true?: return .active
        // Deleted without a trace, or all of them were.
        case false?: return .revoked
        case nil: return .unknown
        }
    }

    /// Why the message can't run any more; nil while it can, or while that
    /// can't be told.
    var refusal: ChatMessageRecord.Reason? {
        switch state {
        case .revoked: return .keyRevoked
        case .expired: return .keyExpired
        case .active, .unknown: return nil
        }
    }
}

extension ChatMessageKey {
    /// Of a key the validator has accepted.
    init?(ofKey key: String) {
        guard let payload = AccessKeyPayload(ofKey: key) else { return nil }
        self.init(
            nonce: payload.nonce,
            issuer: payload.iss,
            counter: payload.cnt,
            expiresAt: payload.exp.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        )
    }
}
