//
//  ToolSecrets.swift
//  osaurus
//
//  The stored secrets an agent's tools can print, and whether all of them
//  could be read. The Keychain gives none while the Mac is locked, which is
//  when the owner uses the phone: "none found" is not "there are none", and a
//  text can only be masked by value with all of them.
//

import Foundation

struct ToolSecrets: Equatable, Sendable {
    var values: [String: String] = [:]
    /// False while one can't be read. Then no text of a tool may be kept or
    /// shown.
    var isComplete = true

    /// Reads the Keychain: not on the main thread.
    static func read(agentId: UUID, store: CredentialStore) -> ToolSecrets {
        let stored = CredentialResolver.storedSecrets(agentId: agentId, store: store)
        return ToolSecrets(values: stored.values, isComplete: stored.isComplete)
    }

    static func load(agentId: UUID) async -> ToolSecrets {
        let store = CredentialStore.current
        return await Task.detached(priority: .userInitiated) { read(agentId: agentId, store: store) }.value
    }
}

extension ToolDetailMask {
    /// For the texts of an agent's tools; nil while one of its secrets can't
    /// be read. Then leave the texts out, or answer `secrets_unreadable`.
    static func load(agentId: UUID) async -> ToolDetailMask? {
        ToolDetailMask(await ToolSecrets.load(agentId: agentId))
    }

    init?(_ secrets: ToolSecrets) {
        guard secrets.isComplete else { return nil }
        self.init(secrets: secrets.values)
    }
}
