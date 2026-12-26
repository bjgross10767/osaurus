// Copyright © 2026 osaurus.

import Foundation
import NIOHTTP1
import Testing

@testable import OsaurusCore

/// Every route in `ParityFeatures.all`, under each of its names, and the new
/// top-level paths of the API that have no feature yet (`withStandIns`).
enum ParityCalls {
    /// Runs `body` with every feature available, the unreleased ones too.
    @MainActor
    static func withStandIns(_ body: @MainActor () async throws -> Void) async rethrows {
        let wanted: [(HTTPMethod, String)] = [(.POST, "/chats"), (.GET, "/projects"), (.GET, "/folders")]
        let real = ParityFeatures.all
        let missing = wanted.filter { method, path in
            !real.flatMap(\.routes).contains { $0.method == method && $0.path == path }
        }
        let standIn = ParityFeature(
            flag: "stand_in",
            needsMessageQueue: false,
            routes: missing.map { method, path in ParityRoute(method, path) { _ in .json([:]) } }
        )
        try await withParityTable(real + [standIn]) {
            try await ChatMessagesAPI.withAvailability(true) { try await body() }
        }
    }

    static var all: [(method: String, path: String)] {
        ParityFeatures.all.flatMap(\.routes).flatMap { route in
            ["", "/v1", "/api"].map { prefix in
                let segments = route.segments.map { $0.hasPrefix("{") ? UUID().uuidString : $0 }
                return (route.method.rawValue, prefix + "/" + segments.joined(separator: "/"))
            }
        }
    }
}

extension ParityCalls {
    /// The route itself answered: not a gate, and not as an unknown path.
    static func gotThrough(_ status: Int, _ text: String) -> Bool {
        ![401, 403, 405, 426].contains(status) && !text.contains("Unknown chats route") && text != "Not Found"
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
        let revokedNonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let validator = APIKeyValidator(
            agentAddresses: [agent],
            masterAddress: TestKeys.aliceAddress,
            effectiveWhitelist: [TestKeys.aliceAddress.lowercased(), agent.lowercased()],
            revocationSnapshot: RevocationSnapshot(
                revokedKeys: ["\(TestKeys.aliceAddress.lowercased()):\(revokedNonce)"],
                counterThresholds: [:]
            ),
            hasKeys: true
        )
        func owner(nonce: String = UUID().uuidString, exp: Int = 3600) throws -> [String: String] {
            let end = Int(Date().timeIntervalSince1970) + exp
            let (key, address) = (TestKeys.alicePrivateKey, TestKeys.aliceAddress)
            return bearer(try TokenBuilder.build(privateKey: key, iss: address, aud: address, nonce: nonce, exp: end))
        }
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
            Credential(name: "expired", headers: try owner(exp: -60), refusal: Self.noKey),
            Credential(name: "revoked", headers: try owner(nonce: revokedNonce), refusal: Self.noKey),
            Credential(name: "someone else's", headers: bearer(try Self.strangersKey()), refusal: Self.noKey),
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
            do {
                try await ParityCalls.withStandIns { try await Self.check(credentials, on: server) }
                result = .success(())
            } catch { result = .failure(error) }
            await server.shutdown()
            try result.get()
        }
    }

    @MainActor
    @Test("a key of the owner's that is not on this Mac's list, or is marked revoked there, gets nowhere")
    func unlistedKey() async throws {
        try await ChatMessagesRouteTests().withListedKey { server, _, listed, info in
            func check(_ headers: [String: String], passes: Bool, _ who: String) async throws {
                for (method, path) in ParityCalls.all {
                    let answer = try await Routes.send(server, method, path, headers: headers)
                    let refused = answer.status == 403 && answer.text.contains("key_not_accepted")
                    let through = ParityCalls.gotThrough(answer.status, answer.text)
                    #expect(passes ? through : refused, "\(who), \(method) \(path): \(answer.status) \(answer.text)")
                }
            }
            try await ParityCalls.withStandIns {
                try await check(listed, passes: true, "listed")
                try await check(try Routes.ownerKey(), passes: false, "made on another Mac")
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let list = try encoder.encode([info.withRevoked()])
                Keychain.write(service: OsaurusKeychainServices.accessKeys, account: "key-metadata", data: list)
                APIKeyManager.shared.reload()
                try await check(listed, passes: false, "marked revoked")
            }
        }
    }

    @MainActor
    @Test("while the key list can't be read nobody gets through, and the answer says to try again")
    func unreadableKeyList() async throws {
        try await PhoneChat.run {
            try await LockableKeychain.run { keychain in
                keychain.isLocked = true
                APIKeyManager.shared.reload()
                defer {
                    Keychain._setBackendForTesting(nil)
                    APIKeyManager.shared.reload()
                }
                let server = try await startChatsRouteTestServer(validator: .forAlice(), trustLoopback: true)
                let result: Result<Void, any Error>
                do {
                    try await ParityCalls.withStandIns {
                        for (method, path) in ParityCalls.all {
                            let answer = try await Routes.send(server, method, path, headers: try Routes.ownerKey())
                            let refused = answer.status == 503 && answer.text.contains("key_list_unreadable")
                            #expect(refused, "\(method) \(path): \(answer.status) \(answer.text)")
                        }
                        // Readable again: the next request finds out itself.
                        keychain.isLocked = false
                        let now = try await Routes.send(server, "GET", "/projects", headers: try Routes.ownerKey())
                        #expect(now.status == 403 && now.text.contains("key_not_accepted"), "\(now.text)")
                    }
                    result = .success(())
                } catch { result = .failure(error) }
                await server.shutdown()
                try result.get()
            }
        }
    }

    @MainActor
    @Test func oddSpellingsOfAPathReachNothing() async throws {
        let server = try await startChatsRouteTestServer(validator: .forAlice(), trustLoopback: true)
        defer { Task { await server.shutdown() } }
        let owner = try Routes.ownerKey()
        let chat = UUID().uuidString
        for path in ["//projects", "/projects/", "/Projects", "/%70rojects", "/projects/x", "/chats/\(chat)/project/"] {
            for method in ["GET", "PUT", "POST", "DELETE"] {
                let mine = try await Routes.send(server, method, path, headers: owner)
                #expect(mine.status == 404, "\(method) \(path): \(mine.status) \(mine.text)")
                #expect(!mine.text.contains("chat_not_found") && !mine.text.contains("\"projects\""), "\(mine.text)")
                let nobody = try await Routes.send(server, method, path, headers: [:])
                #expect([401, 404].contains(nobody.status), "\(method) \(path): \(nobody.status)")
            }
        }
    }

    private static func strangersKey() throws -> String {
        let (key, address) = (TestKeys.bobPrivateKey, TestKeys.bobAddress)
        return try TokenBuilder.build(privateKey: key, iss: address, aud: address)
    }

    @MainActor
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
                    #expect(ParityCalls.gotThrough(plain.status, plain.text), "\(label): \(plain.status) \(plain.text)")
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
