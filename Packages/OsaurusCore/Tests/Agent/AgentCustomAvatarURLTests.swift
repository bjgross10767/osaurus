//
//  AgentCustomAvatarURLTests.swift
//  OsaurusCoreTests
//
//  `customAvatarURL` is read from SwiftUI body getters on every render. Its
//  filename component must be appended as a non-directory so URL
//  construction never probes the filesystem; only the cached existence check
//  may touch disk. The stored name is reduced to its last component, and the
//  file sent off this Mac must be an image inside the avatars folder.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Agent custom avatar URL")
struct AgentCustomAvatarURLTests {

    @Test("Resolves an existing avatar as a file URL and drops it once removed")
    func resolvesExistingAvatarAsFileURL() async throws {
        try await StoragePathsTestLock.shared.run {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent(
                "osaurus-avatar-url-\(UUID().uuidString)",
                isDirectory: true
            )
            let previousRoot = OsaurusPaths.overrideRoot
            OsaurusPaths.overrideRoot = root
            AvatarExistenceCache.shared.invalidateAll()
            defer {
                OsaurusPaths.overrideRoot = previousRoot
                AvatarExistenceCache.shared.invalidateAll()
                try? fm.removeItem(at: root)
            }

            let avatars = OsaurusPaths.agents().appendingPathComponent("avatars", isDirectory: true)
            try fm.createDirectory(at: avatars, withIntermediateDirectories: true)
            let filename = "\(UUID().uuidString).png"
            let file = avatars.appendingPathComponent(filename, isDirectory: false)
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: file)

            let agent = Agent(name: "Avatar", customAvatarFilename: filename)

            let url = try #require(agent.customAvatarURL)
            #expect(url.lastPathComponent == filename)
            #expect(!url.hasDirectoryPath)
            #expect(!url.absoluteString.hasSuffix("/"))

            try fm.removeItem(at: file)
            AvatarExistenceCache.shared.invalidateAll()
            #expect(agent.customAvatarURL == nil)
        }
    }

    /// Runs `body` with the avatars folder under a fresh temporary root.
    private func withAvatarsFolder(_ body: @Sendable (URL, URL) throws -> Void) async throws {
        try await StoragePathsTestLock.shared.run {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent(
                "osaurus-avatar-safety-\(UUID().uuidString)",
                isDirectory: true
            )
            let previousRoot = OsaurusPaths.overrideRoot
            OsaurusPaths.overrideRoot = root
            AvatarExistenceCache.shared.invalidateAll()
            defer {
                OsaurusPaths.overrideRoot = previousRoot
                AvatarExistenceCache.shared.invalidateAll()
                try? fm.removeItem(at: root)
            }
            let avatars = OsaurusPaths.agents().appendingPathComponent("avatars", isDirectory: true)
            try fm.createDirectory(at: avatars, withIntermediateDirectories: true)
            try body(root, avatars)
        }
    }

    @Test("A stored filename never reaches outside the avatars folder")
    func traversalNamesStayInTheAvatarsFolder() async throws {
        try await withAvatarsFolder { root, avatars in
            // A file outside the folder the name tries to climb to.
            let secret = root.appendingPathComponent("secret.png", isDirectory: false)
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: secret)
            let climbing = "../../secret.png"
            #expect(Agent(name: "Climb", customAvatarFilename: climbing).customAvatarURL == nil)
            #expect(Agent(name: "Absolute", customAvatarFilename: secret.path).customAvatarURL == nil)
            #expect(Agent(name: "Dots", customAvatarFilename: "..").customAvatarURL == nil)
            #expect(Agent.avatarFileName("../../secret.png") == "secret.png")
            #expect(Agent.avatarFileName("../") == nil)
            #expect(Agent.avatarFileName("/") == nil)

            // Once a file of that last component exists inside the folder,
            // that one is used, never the outside file.
            let inside = avatars.appendingPathComponent("secret.png", isDirectory: false)
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: inside)
            AvatarExistenceCache.shared.invalidateAll()
            let url = try #require(Agent(name: "Climb", customAvatarFilename: climbing).customAvatarURL)
            #expect(url.deletingLastPathComponent().standardizedFileURL == avatars.standardizedFileURL)
        }
    }

    @Test("Only an image inside the folder, 5 MB at most, is served")
    func servableAvatarChecksTypeSizeAndSymlinks() async throws {
        try await withAvatarsFolder { root, avatars in
            let fm = FileManager.default
            let png = avatars.appendingPathComponent("ok.png", isDirectory: false)
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: png)
            let served = try #require(Agent(name: "Ok", customAvatarFilename: "ok.png").servableCustomAvatar())
            #expect(served.contentType == "image/png")
            #expect(served.url.lastPathComponent == "ok.png")

            for (name, type) in [("a.jpg", "image/jpeg"), ("b.webp", "image/webp"), ("c.heic", "image/heic")] {
                try Data([1]).write(to: avatars.appendingPathComponent(name, isDirectory: false))
                #expect(Agent(name: name, customAvatarFilename: name).servableCustomAvatar()?.contentType == type)
            }

            // Not an image type.
            try Data("<script>".utf8).write(to: avatars.appendingPathComponent("page.html", isDirectory: false))
            #expect(Agent(name: "Html", customAvatarFilename: "page.html").customAvatarURL != nil)
            #expect(Agent(name: "Html", customAvatarFilename: "page.html").servableCustomAvatar() == nil)

            // Too large.
            let big = avatars.appendingPathComponent("big.png", isDirectory: false)
            try Data(count: Agent.maxServedAvatarBytes + 1).write(to: big)
            #expect(Agent(name: "Big", customAvatarFilename: "big.png").servableCustomAvatar() == nil)

            // A symlink in the folder that points outside it.
            let outside = root.appendingPathComponent("outside.png", isDirectory: false)
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: outside)
            try fm.createSymbolicLink(
                at: avatars.appendingPathComponent("link.png", isDirectory: false),
                withDestinationURL: outside
            )
            AvatarExistenceCache.shared.invalidateAll()
            #expect(Agent(name: "Link", customAvatarFilename: "link.png").servableCustomAvatar() == nil)

            // A directory named like an image.
            try fm.createDirectory(
                at: avatars.appendingPathComponent("dir.png", isDirectory: true),
                withIntermediateDirectories: true
            )
            #expect(Agent(name: "Dir", customAvatarFilename: "dir.png").servableCustomAvatar() == nil)
        }
    }

    @Test("Returns nil when no custom avatar is configured")
    func nilWithoutFilename() {
        #expect(Agent(name: "NoAvatar").customAvatarURL == nil)
        #expect(Agent(name: "Empty", customAvatarFilename: "").customAvatarURL == nil)
    }
}
