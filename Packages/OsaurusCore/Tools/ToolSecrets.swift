//
//  ToolSecrets.swift
//  osaurus
//
//  The secret values an agent's tools can print, and whether all of them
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
        let values = ChatsAPI.secretValues(of: agentId, in: store)
        return ToolSecrets(values: values, isComplete: isComplete(values, agentId: agentId, store: store))
    }

    static func load(agentId: UUID) async -> ToolSecrets {
        let store = CredentialStore.current
        return await Task.detached(priority: .userInitiated) { read(agentId: agentId, store: store) }.value
    }

    private static func isComplete(_ values: [String: String], agentId: UUID, store: CredentialStore) -> Bool {
        guard store.isIndexKnown else { return false }
        for record in CredentialResolver.effectiveRecords(agentId: agentId, store: store)
        where record.exposeToSandbox && record.kind == .secret && values[record.key] == nil {
            guard !CredentialResolver.isReservedEnvVar(record.key) else { continue }
            // One that can be read by now was missed all the same.
            if store.availability(record.key, scope: record.scope) != .absent { return false }
        }
        guard CredentialResolver.readsLegacy(store) else { return true }
        let legacy = AgentSecretsKeychain.legacyEntries()
        return legacy.isDefinitive
            && legacy.entries.allSatisfy { entry in
                entry.agentId != agentId || values[entry.key] != nil
                    || CredentialResolver.isReservedEnvVar(entry.key)
                    || store.isDeleted(entry.key, scope: .agent(agentId))
                    || store.hasImportedLegacy(AgentSecretsKeychain.legacyId(agentId: agentId, key: entry.key))
                    || CredentialResolver.effectiveRecord(entry.key, agentId: agentId, store: store)?.kind == .variable
            }
    }
}

extension ToolDetailMask {
    /// For the texts of an agent's tools; nil while one of its secrets can't
    /// be read. Then leave the texts out.
    static func load(agentId: UUID) async -> ToolDetailMask? {
        ToolDetailMask(await ToolSecrets.load(agentId: agentId))
    }

    init?(_ secrets: ToolSecrets) {
        guard secrets.isComplete else { return nil }
        self.init(secrets: secrets.values)
    }
}
