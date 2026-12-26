// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

/// Every route in `ParityFeatures.all`, under each of its names.
enum ParityCalls {
    static var all: [(method: String, path: String)] {
        ParityFeatures.all.flatMap(\.routes).flatMap { route in
            ["", "/v1", "/api"].map { prefix in
                let segments = route.segments.map { $0.hasPrefix("{") ? UUID().uuidString : $0 }
                return (route.method.rawValue, prefix + "/" + segments.joined(separator: "/"))
            }
        }
    }
}

/// Only the owner's all-agents key on this Mac (or in the Secure Channel, see
/// `SecureChannelE2ETests`) gets past the gate. A route is covered here by
/// being in the table.
@Suite("Parity credentials", .serialized)
struct ParityCredentialTests {
    private typealias Routes = ChatsAPIRouteTests

    /// Plain: what the credential alone is refused with, nil when it isn't.
    private struct Credential {
        let name: String
        let headers: [String: String]
        let refusal: (status: Int, text: String)?
    }

    private static let keyRequired = (status: 403, text: "owner_key_required")
    private static let noKey = (status: 401, text: "authentication_error")
    private static let upgrade = (status: 426, text: "secure_channel_required")

    @MainActor
    @Test(arguments: [true, false])
    func onlyTheOwnersKeyPasses(trustLoopback: Bool) async throws {
        let agent = try AgentKey.deriveAddress(masterKey: TestKeys.alicePrivateKey, index: 3)
        let agentKey = AgentKey.derive(masterKey: TestKeys.alicePrivateKey, index: 3)
        let validator = APIKeyValidator(
            agentAddresses: [agent],
            masterAddress: TestKeys.aliceAddress,
            effectiveWhitelist: [TestKeys.aliceAddress.lowercased(), agent.lowercased()],
            revocationSnapshot: RevocationSnapshot(revokedKeys: [], counterThresholds: [:]),
            hasKeys: true
        )
        func bearer(_ token: String) -> [String: String] { ["Authorization": "Bearer \(token)"] }
        func scoped(_ nonce: String) throws -> [String: String] {
            bearer(try TokenBuilder.build(privateKey: agentKey, iss: agent, aud: agent, nonce: nonce))
        }
        let workspaceNonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        WorkspaceAgentAccessHost.shared.nonceIndex.insert(workspaceNonce)
        defer { WorkspaceAgentAccessHost.shared.nonceIndex.remove(workspaceNonce) }
        let harness = HarnessGrantStore.shared.mint(agentId: UUID(), allowsConfigWrites: true)
        defer { HarnessGrantStore.shared.revoke(harness) }
        let store = makeChatsRouteCLIAccessStore()
        let scopeDenied = (status: 403, text: "agent_scope_denied")
        // With loopback trust off (Expose to Network) a keyed caller is remote.
        let credentials = [
            Credential(name: "owner", headers: try Routes.ownerKey(), refusal: trustLoopback ? nil : Self.upgrade),
            Credential(name: "none", headers: [:], refusal: Self.noKey),
            Credential(name: "bad key", headers: bearer("osk-v1.bogus"), refusal: Self.noKey),
            Credential(name: "agent key", headers: try scoped(UUID().uuidString), refusal: scopeDenied),
            Credential(name: "workspace key", headers: try scoped(workspaceNonce), refusal: scopeDenied),
            Credential(name: "harness", headers: bearer(harness), refusal: (403, "harness_token_scope")),
            Credential(
                name: "cli",
                headers: [CLIAccessStore.headerName: store.mint(label: "parity")],
                refusal: Self.keyRequired
            ),
            Credential(
                name: "app",
                headers: [LocalAPIKeyPolicy.appTokenHeaderName: LocalAPIKeyPolicy.appSessionToken],
                refusal: trustLoopback ? Self.keyRequired : Self.noKey
            ),
        ]
        try await ChatHistoryTestStorage.run {
            try ConversationStores.current.open()
            let server = try await startChatsRouteTestServer(
                validator: validator,
                trustLoopback: trustLoopback,
                cliAccessStore: store,
                allowedOrigins: ["https://listed.example"]
            )
            let result: Result<Void, any Error>
            do { result = .success(try await Self.check(credentials, on: server)) } catch { result = .failure(error) }
            await server.shutdown()
            try result.get()
        }
    }

    private static func check(_ credentials: [Credential], on server: ChatsRouteTestServer) async throws {
        for (method, path) in ParityCalls.all {
            for credential in credentials {
                let label = "\(credential.name), \(method) \(path)"
                func send(_ more: [String: String] = [:]) async throws -> Routes.Response {
                    let headers = credential.headers.merging(more) { _, new in new }
                    return try await Routes.send(server, method, path, headers: headers)
                }
                let plain = try await send()
                if let refusal = credential.refusal {
                    #expect(plain.status == refusal.status, "\(label): \(plain.status) \(plain.text)")
                    #expect(plain.text.contains(refusal.text), "\(label): \(plain.text)")
                } else {
                    #expect(![401, 403, 405, 426].contains(plain.status), "\(label): \(plain.status) \(plain.text)")
                }
                let page = try await send(["Origin": "https://evil.example"])
                #expect(page.status == 403 && page.text.contains("browser_origin_refused"), "\(label): \(page.text)")
                let listed = try await send(["Origin": "https://listed.example"])
                #expect([401, 403, 426].contains(listed.status), "listed origin, \(label): \(listed.status)")
                let relayed = try await send([HTTPHandler.relayOriginHeaderName: "1"])
                #expect([401, 403, 426].contains(relayed.status), "relay, \(label): \(relayed.status)")
                if credential.name == "owner" { #expect(relayed.status == 426, "relay, \(label)") }
            }
        }
    }
}
