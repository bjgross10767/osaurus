//
//  ParityItemIds.swift
//  osaurus
//
//  Names for things on this Mac whose path the phone never learns: a folder
//  or file is known by an id made here, and looked up again on every request
//  in a list this Mac makes. The key stays in the Keychain, so an id says
//  nothing about the path and is the same after a relaunch.
//

import CryptoKit
import Foundation
import Security
import os

enum ParityItemIds {
    /// `d_` and 32 lowercase hex digits. Nil while the Keychain can't be
    /// read. Blocks on it the first time: not for the main actor.
    static func folder(path: String) -> String? {
        var path = Substring(path)
        while path.count > 1, path.hasSuffix("/") { path = path.dropLast() }
        return id("d_", kind: "folder", name: String(path))
    }

    private static func id(_ prefix: String, kind: String, name: String) -> String? {
        guard let key = key() else { return nil }
        let code = HMAC<SHA256>.authenticationCode(for: Data("osaurus-phone-ids/1/\(kind)\n\(name)".utf8), using: key)
        return prefix + code.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Key

    private static let service = OsaurusKeychainServices.chatMessages
    private static let account = "id-key"
    private static let cached = OSAllocatedUnfairLock<SymmetricKey?>(initialState: nil)

    private static func key() -> SymmetricKey? {
        if let key = cached.withLock({ $0 }) { return key }
        switch Keychain.readItem(service: service, account: account) {
        case .found(let data) where data.count == 32: return keep(SymmetricKey(data: data))
        case .notFound: break
        // Test and proof runs: a key for this process.
        case .disabled: return keep(SymmetricKey(size: .bits256))
        case .found, .unavailable, .accessDenied, .failure: return nil
        }
        let made = SymmetricKey(size: .bits256)
        let outcome = Keychain.addItem(
            service: service,
            account: account,
            data: made.withUnsafeBytes { Data($0) },
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
        if outcome.isSuccess || outcome == .disabled { return keep(made) }
        // Another request was first: its key counts.
        guard case .found(let data) = Keychain.readItem(service: service, account: account), data.count == 32 else {
            return nil
        }
        return keep(SymmetricKey(data: data))
    }

    private static func keep(_ key: SymmetricKey) -> SymmetricKey {
        cached.withLock { cached in
            let kept = cached ?? key
            cached = kept
            return kept
        }
    }

    #if DEBUG
        static func _forgetKeyForTesting() { cached.withLock { $0 = nil } }
    #endif
}

/// A folder as the phone sees it. Never its path.
struct ParityFolder: Sendable {
    let path: String

    /// Nil for the empty path, which the Mac takes for no folder.
    init?(path: String?) {
        guard let path, !path.isEmpty else { return nil }
        self.path = path
    }

    var name: String { path.split(separator: "/").last.map(String.init) ?? "/" }

    /// The last two names, or one when two would be the whole path.
    var hint: String {
        let names = path.split(separator: "/")
        return names.count > 2 ? names.suffix(2).joined(separator: "/") : name
    }

    var object: [String: Any] {
        ["folder_id": ChatMessagesAPI.orNull(ParityItemIds.folder(path: path)), "name": name, "hint": hint]
    }
}
