//
//  AttachmentBlobHashTests.swift
//  OsaurusCoreTests
//
//  `AttachmentBlobStore` reads, checks and deletes only content hashes:
//  a reference that came from elsewhere (a synced chat) cannot name a file
//  outside the blob folder.
//

import Foundation
import Testing

@testable import OsaurusCore

struct AttachmentBlobHashTests {
    @Test func acceptsOnlyLowercaseSHA256Hex() {
        #expect(AttachmentBlobStore.isValidHash(AttachmentBlobStore.contentHash(string: "x")))
        #expect(AttachmentBlobStore.isValidHash(String(repeating: "0", count: 64)))
        for bad in [
            "", "abc", String(repeating: "a", count: 63), String(repeating: "a", count: 65),
            String(repeating: "A", count: 64), String(repeating: "g", count: 64),
            "../" + String(repeating: "a", count: 61), "../../../etc/passwd",
            String(repeating: "a", count: 63) + "/",
        ] {
            #expect(!AttachmentBlobStore.isValidHash(bad), "\(bad)")
        }
    }

    @Test func refusesAPathOutsideTheBlobFolder() throws {
        let escape = "../escape-\(UUID().uuidString)"
        let outside = AttachmentBlobStore.blobsDir().appendingPathComponent(escape).standardizedFileURL
        try FileManager.default.createDirectory(
            at: outside.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("outside".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }

        #expect(!AttachmentBlobStore.exists(escape))
        #expect(throws: AttachmentBlobError.self) { try AttachmentBlobStore.read(escape) }
        AttachmentBlobStore.delete(escape)
        #expect(FileManager.default.fileExists(atPath: outside.path), "a malformed hash deleted a file")
    }
}
