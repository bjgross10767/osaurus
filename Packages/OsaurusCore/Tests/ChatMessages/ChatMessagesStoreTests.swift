// Copyright © 2026 osaurus.

import Foundation
import Security
import SwiftUI
import Testing

@testable import OsaurusCore

/// What the queue does with files it can't trust or read.
@MainActor
@Suite("ChatMessages files", .serialized)
struct ChatMessagesStoreTests {
    private func file(_ chat: UUID) -> URL {
        ChatMessageStore.folder.appendingPathComponent("\(chat.uuidString).json")
    }

    private func record(_ chat: UUID, _ text: String) -> ChatMessageRecord {
        let client = UUID()
        return ChatMessageRecord(
            clientId: client,
            id: ChatMessageRecord.messageId(chatId: chat, clientId: client),
            sequence: 1,
            digest: "",
            text: text,
            createdAt: Date()
        )
    }

    /// Relaunches and gives a message that would be sent the time to go.
    private func relaunch(_ chat: PhoneChat) async throws {
        chat.replies.endAll()
        await chat.relaunch()
        try await Task.sleep(for: .milliseconds(400))
    }

    @Test("a message written by anything but this app is never sent")
    func forged() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try FileManager.default.createDirectory(at: ChatMessageStore.folder, withIntermediateDirectories: true)
            try JSONEncoder().encode([record(chat.id, "forged")]).write(to: file(chat.id))
            try await relaunch(chat)
            #expect(chat.sent.isEmpty)
            // Nor is it an empty queue, and it stays where it is.
            #expect(await chat.list().code == "storage_failed")
            #expect(ChatMessageQueue.shared.unreadable(in: chat.id) == .forGood)
            #expect(try await chat.post(UUID(), "not over it").code == "storage_failed")
            #expect(FileManager.default.fileExists(atPath: file(chat.id).path) && setAside().isEmpty)
            // Until the person at the Mac says so; then the queue works on.
            await ChatMessageQueue.shared.setUnreadableAside(in: chat.id)
            #expect(ChatMessageQueue.shared.unreadable(in: chat.id) == nil && setAside().count == 1)
            try await chat.post(UUID(), "real")
            try await chat.settled()
            #expect(chat.sent == ["real"])
        }
    }

    @Test("a changed message, or one moved to another chat, is never sent")
    func tampered() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await chat.busy()
            try await chat.post(UUID(), "pay Alice")
            let genuine = try Data(contentsOf: file(chat.id))
            let other = PhoneChat()
            try genuine.write(to: file(other.id))
            let changed = String(decoding: genuine, as: UTF8.self).replacingOccurrences(of: "Alice", with: "Mallo")
            #expect(Data(changed.utf8) != genuine)
            try Data(changed.utf8).write(to: file(chat.id))
            other.replies.endAll()
            chat.replies.endAll()
            chat.session.stop()
            try await relaunch(chat)
            #expect(chat.sent == ["typed on the Mac"])
            #expect(other.sent.isEmpty)
        }
    }

    private func setAside() -> [String] {
        let folder = ChatMessageStore.folder.appendingPathComponent("set-aside")
        return (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    @Test("while the key can't be read nothing is sent, moved or taken in, and all of it goes on later")
    func keyUnavailable() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await LockableKeychain.run { backend in
                let client = UUID()
                try await chat.busy()
                #expect(try await chat.post(client, "waits").status == 202)
                backend.isLocked = true
                ChatMessageSeal._forgetKeyForTesting()
                try await relaunch(chat)
                #expect(chat.sent == ["typed on the Mac"])
                #expect(FileManager.default.fileExists(atPath: file(chat.id).path) && setAside().isEmpty)
                #expect(try await chat.post(UUID(), "no").code == "storage_failed")
                #expect(await chat.delete(client).code == "storage_failed")
                backend.isLocked = false
                HostTurnDelivery.nudge()
                try await waitUntil { chat.status(client) != nil }
                try await chat.settled()
                #expect(chat.sent == ["typed on the Mac", "waits"])
            }
        }
    }

    @Test("with their key gone the messages stay and are told of, and other chats go on with a new key")
    func keyMissing() async throws {
        try await PhoneChat.run {
            let (chat, other) = (PhoneChat(), PhoneChat())
            try await LockableKeychain.run { backend in
                let client = UUID()
                try await chat.busy()
                try await chat.post(client, "keep me")
                let items = backend.all()
                #expect(!items.isEmpty)
                backend.replaceAll([:])
                ChatMessageSeal._forgetKeyForTesting()
                try await relaunch(chat)
                #expect(chat.sent == ["typed on the Mac"])
                #expect(FileManager.default.fileExists(atPath: file(chat.id).path) && setAside().isEmpty)
                #expect(ChatMessageQueue.shared.unreadable(in: chat.id) == .forGood)
                #expect(await chat.list().code == "storage_failed")
                // Reading made no key.
                #expect(backend.all().isEmpty)
                let kept = try Data(contentsOf: file(chat.id))
                other.replies.endAll()
                #expect(try await other.post(UUID(), "from now on").status == 202)
                try await other.settled()
                #expect(other.sent == ["from now on"] && !backend.all().isEmpty)
                #expect(try await chat.post(UUID(), "not over them").code == "storage_failed")
                await ChatMessageQueue.shared._reloadForTesting()
                #expect(try Data(contentsOf: file(chat.id)) == kept)
                #expect(ChatMessageQueue.shared.unreadable(in: chat.id) == .forGood)
                #expect(ChatMessageQueue.shared.unreadable(in: other.id) == nil)

                // The Keychain comes back: nothing was lost.
                backend.replaceAll(items)
                ChatMessageSeal._forgetKeyForTesting()
                HostTurnDelivery.nudge()
                try await waitUntil { chat.status(client) != nil }
                try await chat.settled()
                #expect(chat.sent == ["typed on the Mac", "keep me"])

                // Gone for good, and set aside by the person: a new key. The
                // last save first: it would go through with a new key, and
                // leave nothing unreadable.
                ChatMessageStore.shared.flushSync(timeout: 5)
                backend.replaceAll([:])
                ChatMessageSeal._forgetKeyForTesting()
                try await relaunch(chat)
                #expect(ChatMessageQueue.shared.unreadable(in: chat.id) == .forGood)
                await ChatMessageQueue.shared.setUnreadableAside(in: chat.id)
                #expect(try await chat.post(UUID(), "anew").status == 202)
                #expect(!backend.all().isEmpty && setAside().count == 1)
                try await chat.settled()
            }
        }
    }

    @Test("a key the Keychain has after all is never replaced by a new one")
    func keyHidden() async throws {
        try await PhoneChat.run {
            let (chat, other) = (PhoneChat(), PhoneChat())
            try await LockableKeychain.run { backend in
                try await chat.busy()
                try await chat.post(UUID(), "keep me")
                let items = backend.all()
                backend.isHidden = true
                ChatMessageSeal._forgetKeyForTesting()
                try await relaunch(chat)
                #expect(try await other.post(UUID(), "not yet").code == "storage_failed")
                #expect(backend.all() == items)
                backend.isHidden = false
                HostTurnDelivery.nudge()
                try await waitUntil { chat.sent == ["typed on the Mac", "keep me"] }
                try await chat.settled()
            }
        }
    }

    @Test("Settings lists every chat whose messages can't be read, also one not on this Mac, until set aside")
    func shownInSettings() async throws {
        try await PhoneChat.run {
            @MainActor func height() -> CGFloat {
                NSHostingView(rootView: UnreadablePhoneMessages()).fittingSize.height
            }
            #expect(height() == 0)
            try FileManager.default.createDirectory(at: ChatMessageStore.folder, withIntermediateDirectories: true)
            let gone = UUID()
            try Data("damaged".utf8).write(to: file(gone))
            await ChatMessageQueue.shared._reloadForTesting()
            #expect(ChatMessageQueue.shared.unreadableChats == [gone])
            #expect(height() > 0)
            await ChatMessageQueue.shared.setUnreadableAside(in: gone)
            #expect(height() == 0 && setAside().count == 1)
        }
    }

    @Test("Settings says so when macOS refuses the key, also with nothing saved", arguments: [false, true])
    func keyDenied(phoneTried: Bool) async throws {
        try await PhoneChat.run {
            @MainActor func height() -> CGFloat {
                NSHostingView(rootView: UnreadablePhoneMessages()).fittingSize.height
            }
            let chat = PhoneChat()
            try await LockableKeychain.run { backend in
                backend.deny()
                #expect(height() == 0)
                if phoneTried {
                    let answer = try await chat.post(UUID(), "no")
                    #expect(answer.code == "storage_failed")
                } else {
                    await ChatMessageQueue.shared.checkKey()
                }
                #expect(ChatMessageQueue.shared.unreadableChats.isEmpty && height() > 0)
                backend.isLocked = false
                await ChatMessageQueue.shared.checkKey()
                #expect(height() == 0)
            }
        }
    }

    @Test("a queue set aside says since when, on every route and after a relaunch, and never what it held")
    func toldOfWhatWasSetAside() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            let (lost, sent) = (UUID(), UUID())
            chat.replies.endAll()
            try await chat.post(sent, "in the chat")
            try await chat.settled()
            try await chat.busy()
            try await chat.post(lost, "zebra")
            #expect(await chat.list().object["set_aside_at"] is NSNull)
            // Damaged, with the text still in it.
            try (Data("x".utf8) + Data(contentsOf: file(chat.id))).write(to: file(chat.id))
            chat.replies.endAll()
            try await chat.idle()
            await chat.relaunch()
            #expect(await chat.list().code == "storage_failed")

            let listener = EventListener()
            let token = try #require(ChatEventHub.shared.reserve(chat.id))
            let stored = try #require(ChatSessionsManager.shared.session(for: chat.id))
            await ChatEventWatcher.shared.follow(stored, token: token, receiver: listener, lastEventId: nil)
            // File names have whole milliseconds.
            let before = Date(timeIntervalSinceNow: -0.01)
            await ChatMessageQueue.shared.setUnreadableAside(in: chat.id)
            await ChatEventHub.shared.drain()
            ChatEventHub.shared.leave(chat.id, token: token)
            let events = listener.take()
            #expect(events.first?.name == "state" && events.first?.data["set_aside_at"] is NSNull)
            let event = try #require(events.first { $0.name == "queue_set_aside" })
            let time = try #require(event.data["set_aside_at"] as? String)
            #expect(event.data.count == 1)
            #expect(time >= ChatMetadataListing.formatDate(before) && time <= ChatMetadataListing.formatDate(Date()))

            for relaunched in [false, true] {
                if relaunched { await chat.relaunch() }
                let list = await chat.list()
                #expect(list.status == 200 && list.object["set_aside_at"] as? String == time)
                #expect((list.object["messages"] as? [Any])?.isEmpty == true)
                #expect(!String(decoding: list.body, as: UTF8.self).contains("zebra"))
                let token = try #require(ChatEventHub.shared.reserve(chat.id))
                await ChatEventWatcher.shared.follow(stored, token: token, receiver: listener, lastEventId: nil)
                await ChatEventHub.shared.drain()
                ChatEventHub.shared.leave(chat.id, token: token)
                #expect(listener.take().first?.data["set_aside_at"] as? String == time)
            }
            // Not known, which a deleted one would be.
            #expect(await chat.delete(lost).code == "message_not_found")

            // Sent again: the lost one is new, the other is in the chat.
            for (client, text) in [(sent, "in the chat"), (lost, "zebra")] {
                #expect(try await chat.post(client, text).status == 202)
                try await chat.settled()
                #expect(chat.status(client) == .done)
            }
            #expect(chat.sent == ["in the chat", "typed on the Mac", "zebra"])
            #expect(await chat.list().object["set_aside_at"] as? String == time)
        }
    }

    @Test("a chat missing from this Mac still tells of messages it can't read or that were set aside")
    func missingChat() async throws {
        try await PhoneChat.run {
            try FileManager.default.createDirectory(at: ChatMessageStore.folder, withIntermediateDirectories: true)
            let gone = UUID()
            func list() async -> PhoneChat.Answer { PhoneChat.Answer(await ChatMessagesAPI.list(gone)) }
            #expect(await list().status == 404)
            try Data("damaged".utf8).write(to: file(gone))
            await ChatMessageQueue.shared._reloadForTesting()
            #expect(await list().code == "storage_failed")
            await ChatMessageQueue.shared.setUnreadableAside(in: gone)
            #expect(await list().object["set_aside_at"] is String)

            // Deleted by the person, it is gone, and the file is kept.
            ChatMessageQueue.shared.chatDeleted(gone)
            #expect(await list().status == 404)
            await ChatMessageQueue.shared._reloadForTesting()
            #expect(await list().status == 404 && setAside().count == 1)
        }
    }

    @Test("an old copy put back doesn't bring a deleted message back")
    func oldCopy() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await LockableKeychain.run { _ in
                let client = UUID()
                try await chat.busy()
                try await chat.post(client, "taken back")
                let copy = try Data(contentsOf: file(chat.id))
                #expect(await chat.delete(client).status == 200)
                try copy.write(to: file(chat.id))
                ChatMessageSeal._forgetKeyForTesting()
                try await relaunch(chat)
                #expect(chat.sent == ["typed on the Mac"])
                #expect(ChatMessageQueue.shared.unreadable(in: chat.id) == .forGood)
            }
        }
    }

    @Test("files set aside don't end the cleanup of attachments nobody owns")
    func orphans() async throws {
        try await PhoneChat.run {
            let manager = FileManager.default
            let folder = ChatMessageStore.folder.appendingPathComponent("set-aside")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let then = Date(timeIntervalSinceNow: -1000)
            try Data().write(
                to: folder.appendingPathComponent("\(Int64(then.timeIntervalSince1970 * 1000))-x.json.aside")
            )
            let files = [-2000.0, -10].map { age -> URL in
                let file = ChatMessageStore.folder.appendingPathComponent("\(UUID().uuidString).files")
                manager.createFile(
                    atPath: file.path,
                    contents: Data(),
                    attributes: [.modificationDate: Date(timeIntervalSinceNow: age)]
                )
                return file
            }
            _ = await ChatMessageStore.shared.load()
            // The older one may belong to the file set aside.
            #expect(files.map { manager.fileExists(atPath: $0.path) } == [true, false])
        }
    }

    @Test("switched off, files on disk are neither read, sent nor changed")
    func switchedOff() async throws {
        try await PhoneChat.run {
            let chat = PhoneChat()
            try await ChatMessageStore.shared.save([record(chat.id, "waits")], chat: chat.id)
            let before = try Data(contentsOf: file(chat.id))
            chat.replies.endAll()
            try await ChatMessagesAPI.withAvailability(false) {
                await chat.relaunch()
                HostTurnDelivery.nudge()
                try await Task.sleep(for: .milliseconds(400))
                #expect(chat.sent.isEmpty && ChatMessageQueue.shared.currentMessages(in: chat.id).isEmpty)
                #expect(try Data(contentsOf: file(chat.id)) == before)
                ChatMessageQueue.shared.chatDeleted(chat.id)
                ChatMessageStore.shared.flushSync(timeout: 5)
                #expect(try Data(contentsOf: file(chat.id)) == before)
            }
            // Switched on again they are sent.
            await chat.relaunch()
            try await waitUntil { chat.sent == ["waits"] }
            try await chat.settled()
        }
    }

    @Test("with encryption on only encrypted files count; the text is never on disk in the clear")
    func encrypted() async throws {
        try await PhoneChat.run {
            try StorageEncryptionPolicy.shared.setDesiredMode(.encrypted)
            defer { StorageEncryptionPolicy.shared.invalidateCache() }
            let chat = PhoneChat()
            let client = UUID()
            try await chat.busy()
            try await chat.post(client, "secret plan")
            let sealed = EncryptedFileStore.encryptedURL(for: file(chat.id))
            let bytes = try Data(contentsOf: sealed)
            #expect(!FileManager.default.fileExists(atPath: file(chat.id).path))
            #expect(bytes.range(of: Data("secret plan".utf8)) == nil)
            // A plaintext twin would be read first by the shared reader.
            try JSONEncoder().encode([record(chat.id, "forged")]).write(to: file(chat.id))
            try await relaunch(chat)
            try await chat.settled()
            #expect(chat.sent == ["typed on the Mac", "secret plan"])
            // Only a copy: the messages themselves were never set aside.
            #expect(setAside().count == 1)
            await chat.relaunch()
            #expect(await chat.list().object["set_aside_at"] is NSNull)
        }
    }

    @Test("the storage conversion covers the queue's files")
    func registered() {
        let folder = ChatMessageStore.folder.standardizedFileURL.path
        #expect(StorageDatabaseCatalog.policyAwareDirectories().contains { $0.url.standardizedFileURL.path == folder })
        #expect(StorageDatabaseCatalog.encryptedFileRoots().contains { $0.standardizedFileURL.path == folder })
        #expect(OsaurusKeychainServices.all.contains(OsaurusKeychainServices.chatMessages))
    }
}
