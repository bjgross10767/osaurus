//
//  ChatMessageSeal.swift
//  osaurus
//
//  Proves that a file of the phone's queue was written by this app. What it
//  holds is sent to an agent as the owner's own words, and anything running
//  as the user can write into the folder. So every file begins with a code
//  over its name (the chat's or the message's id) and its content, made with
//  a key only the app can read from the Keychain.
//

import CryptoKit
import Foundation
import Security
import os

enum ChatMessageSeal {
    enum Failure: Error {
        /// The Keychain can't give the key now. Nothing can be said about
        /// any file, so none is dropped or used.
        case keyUnavailable
        /// Not written by this app for this name, or changed since.
        case broken
    }

    private static let mark = "osaurus-message-1 "
    private static let separator = UInt8(ascii: "\n")

    static func seal(_ content: Data, for name: String) throws -> Data {
        let code = HMAC<SHA256>.authenticationCode(for: message(content, name), using: try key())
        return Data((mark + Data(code).base64EncodedString()).utf8) + [separator] + content
    }

    /// The content of a sealed file.
    static func open(_ file: Data, for name: String) throws -> Data {
        let key = try key()
        guard file.starts(with: Data(mark.utf8)), let end = file.firstIndex(of: separator),
            let code = Data(base64Encoded: file[file.startIndex ..< end].dropFirst(mark.utf8.count))
        else { throw Failure.broken }
        let content = Data(file[file.index(after: end)...])
        guard HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: message(content, name), using: key)
        else { throw Failure.broken }
        return content
    }

    private static func message(_ content: Data, _ name: String) -> Data {
        Data("osaurus-phone-messages/1/\(name)\n".utf8) + content
    }

    // MARK: - Key

    private static let account = "file-key"
    private static let cached = OSAllocatedUnfairLock<SymmetricKey?>(initialState: nil)

    /// Read once and kept. The first call makes it; without a prompt, as it
    /// is this app's own item. Blocks on the Keychain: not for the main actor.
    private static func key() throws -> SymmetricKey {
        if let key = cached.withLock({ $0 }) { return key }
        let service = OsaurusKeychainServices.chatMessages
        let key: SymmetricKey
        switch Keychain.readItem(service: service, account: account) {
        case .found(let data) where data.count == 32:
            key = SymmetricKey(data: data)
        case .notFound:
            key = SymmetricKey(size: .bits256)
            let saved = Keychain.writeItem(
                service: service,
                account: account,
                data: key.withUnsafeBytes { Data($0) },
                accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            )
            guard saved.isSuccess else { throw Failure.keyUnavailable }
        case .disabled:
            // Test and proof runs: a key for this process.
            key = SymmetricKey(size: .bits256)
        case .found, .unavailable, .accessDenied, .failure:
            throw Failure.keyUnavailable
        }
        return cached.withLock { cached in
            cached = cached ?? key
            return cached ?? key
        }
    }

    #if DEBUG
        static func _forgetKeyForTesting() { cached.withLock { $0 = nil } }
    #endif
}
