//
//  ChatMessageSeal.swift
//  osaurus
//
//  Proves that a file of the phone's queue was written by this app, and is
//  its newest. What it holds is sent to an agent as the owner's own words,
//  and anything running as the user can write into the folder. So every file
//  begins with a number and a code over its name (the chat's or the
//  message's id), that number and its content, made with a key only the app
//  can read from the Keychain. The newest number of each chat is kept there
//  too, so an old copy put back brings nothing back.
//

import CryptoKit
import Foundation
import Security
import os

enum ChatMessageSeal {
    enum Failure: Error {
        /// The Keychain can't answer now (locked). Nothing can be said about
        /// any file, so none is dropped or used.
        case keyUnavailable
        /// There is no key although files were sealed with one: the Keychain
        /// was reset, or the files come from another Mac.
        case keyMissing
        /// Not written by this app for this name, or changed since.
        case broken
        /// A copy from before the newest save.
        case outdated
    }

    private static let mark = "osaurus-message-2 "
    private static let separator = UInt8(ascii: "\n")

    /// Makes a key when there is none. Files sealed with one that is gone
    /// can't be read either way: they stay as they are, and only their own
    /// chats wait for the person.
    static func seal(_ content: Data, for name: String, number: UInt64 = 0) throws -> Data {
        let key = try storedKey() ?? newKey()
        let code = HMAC<SHA256>.authenticationCode(for: message(content, name, number), using: key)
        return Data((mark + "\(number) " + Data(code).base64EncodedString()).utf8) + [separator] + content
    }

    /// The content of a sealed file, and its number. Never makes a key.
    static func open(_ file: Data, for name: String) throws -> (content: Data, number: UInt64) {
        guard let key = try storedKey() else { throw Failure.keyMissing }
        guard file.starts(with: Data(mark.utf8)), let end = file.firstIndex(of: separator) else { throw Failure.broken }
        let head = String(decoding: file[file.startIndex ..< end].dropFirst(mark.utf8.count), as: UTF8.self)
            .split(separator: " ")
        guard head.count == 2, let number = UInt64(head[0]), let code = Data(base64Encoded: String(head[1])) else {
            throw Failure.broken
        }
        let content = Data(file[file.index(after: end)...])
        guard HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: message(content, name, number), using: key)
        else { throw Failure.broken }
        return (content, number)
    }

    private static func message(_ content: Data, _ name: String, _ number: UInt64) -> Data {
        Data("osaurus-phone-messages/2/\(name)/\(number)\n".utf8) + content
    }

    // MARK: - Key

    private static let service = OsaurusKeychainServices.chatMessages
    private static let keyAccount = "file-key"
    private static let cachedKey = OSAllocatedUnfairLock<SymmetricKey?>(initialState: nil)

    /// Read once and kept; nil when there is none. Without a prompt, as it is
    /// this app's own item. Blocks on the Keychain: not for the main actor.
    private static func storedKey() throws -> SymmetricKey? {
        if let key = cachedKey.withLock({ $0 }) { return key }
        switch Keychain.readItem(service: service, account: keyAccount) {
        case .found(let data) where data.count == 32: return keep(SymmetricKey(data: data))
        case .notFound: return nil
        // Test and proof runs: a key for this process.
        case .disabled: return keep(SymmetricKey(size: .bits256))
        case .found, .unavailable, .accessDenied, .failure: throw Failure.keyUnavailable
        }
    }

    /// Whether there may be a key that can't be read now: the Keychain is
    /// locked, or refuses this app. Blocks like `storedKey`.
    static var isKeyBlocked: Bool {
        do { _ = try storedKey() } catch { return true }
        return false
    }

    /// Never in place of another: should the Keychain have one after all, that
    /// one stays, and nothing is sealed until it can be read.
    private static func newKey() throws -> SymmetricKey {
        let key = SymmetricKey(size: .bits256)
        let outcome = Keychain.addItem(
            service: service,
            account: keyAccount,
            data: key.withUnsafeBytes { Data($0) },
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
        guard outcome.isSuccess || outcome == .disabled else { throw Failure.keyUnavailable }
        return keep(key)
    }

    private static func keep(_ key: SymmetricKey) -> SymmetricKey {
        cachedKey.withLock { cached in
            let kept = cached ?? key
            cached = kept
            return kept
        }
    }

    private static func write(_ data: Data, account: String) -> Bool {
        let outcome = Keychain.writeItem(
            service: service,
            account: account,
            data: data,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
        return outcome.isSuccess || outcome == .disabled
    }

    // MARK: - Numbers

    private static let numbersAccount = "file-numbers"
    private static let cachedNumbers = OSAllocatedUnfairLock<[String: UInt64]?>(initialState: nil)

    /// The number of the newest file with this name.
    static func newestNumber(of name: String) throws -> UInt64 { try numbers()[name] ?? 0 }

    /// The file with this number is in place. False when the Keychain didn't
    /// take it: an older copy would then pass after a relaunch.
    @discardableResult
    static func noteNumber(_ number: UInt64, of name: String) -> Bool {
        guard let known = try? numbers() else { return false }
        let all = known.merging([name: number]) { max($0, $1) }
        cachedNumbers.withLock { $0 = all }
        guard let data = try? JSONEncoder().encode(all) else { return false }
        return write(data, account: numbersAccount)
    }

    private static func numbers() throws -> [String: UInt64] {
        if let all = cachedNumbers.withLock({ $0 }) { return all }
        let all: [String: UInt64]
        switch Keychain.readItem(service: service, account: numbersAccount) {
        case .found(let data): all = (try? JSONDecoder().decode([String: UInt64].self, from: data)) ?? [:]
        case .notFound, .disabled: all = [:]
        case .unavailable, .accessDenied, .failure: throw Failure.keyUnavailable
        }
        cachedNumbers.withLock { $0 = all }
        return all
    }

    #if DEBUG
        static func _forgetKeyForTesting() {
            cachedKey.withLock { $0 = nil }
            cachedNumbers.withLock { $0 = nil }
        }
    #endif
}
