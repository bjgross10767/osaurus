//
//  AttachmentsAPITests.swift
//  OsaurusCoreTests
//
//  `osaurus_attachments` on `/agents/{id}/run` and `/agents/{id}/dispatch`
//  (`RequestAttachments`): every limit and refusal, who may send them, and
//  that the files reach the chat and the model, over a real NIO server.
//  The Secure Channel side is in `SecureChannelE2ETests`.
//

import AppKit
import CoreText
import Foundation
import ImageIO
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing
import UniformTypeIdentifiers

@testable import OsaurusCore

// MARK: - Fixtures

private enum Fixture {
    static func image(_ type: UTType, width: Int = 24, height: Int = 16) throws -> Data {
        let context = try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
        )
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// A one-page PDF; without `text` the page is only a drawn square.
    static func pdf(text: String?) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 200, height: 100)
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        if let text {
            context.textPosition = CGPoint(x: 10, y: 50)
            let font = NSFont.systemFont(ofSize: 14)
            CTLineDraw(
                CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font])),
                context
            )
        } else {
            context.fill(CGRect(x: 20, y: 20, width: 40, height: 40))
        }
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    static func item(
        _ type: String,
        mime: String,
        data: Data,
        filename: String? = nil
    ) -> [String: Any] {
        var item: [String: Any] = ["type": type, "mime": mime, "data": data.base64EncodedString()]
        item["filename"] = filename
        return item
    }

    static func text(_ content: String, filename: String = "notes.md") -> [String: Any] {
        item("document", mime: "text/markdown", data: Data(content.utf8), filename: filename)
    }
}

private func refusal(_ raw: Any?) async -> RequestAttachments.Refusal? {
    do {
        _ = try await RequestAttachments.attachments(from: RequestAttachments.check(raw))
        return nil
    } catch {
        return error as? RequestAttachments.Refusal
    }
}

private func accepted(_ raw: Any?) async throws -> [OsaurusCore.Attachment] {
    try await RequestAttachments.attachments(from: RequestAttachments.check(raw))
}

// MARK: - The rules

@Suite("Request attachment rules")
struct RequestAttachmentRulesTests {
    @Test func absentNullAndEmptyMeanNoAttachments() async throws {
        #expect(try await accepted(nil).isEmpty)
        #expect(try await accepted(NSNull()).isEmpty)
        #expect(try await accepted([Any]()).isEmpty)
    }

    @Test func badShapesAre400() async throws {
        let png = try Fixture.image(.png).base64EncodedString()
        let bad: [Any] = [
            "not a list",
            ["not an object"],
            [["mime": "image/png", "data": png]],
            [["type": "image", "data": png]],
            [["type": "image", "mime": "", "data": png]],
            [["type": "image", "mime": "image/png"]],
            [["type": "image", "mime": "image/png", "data": 7]],
            [["type": "image", "mime": "image/png", "data": "%%% not base64 %%%"]],
            [["type": "image", "mime": "image/png", "data": String(png.dropLast(3)) + "\n==="]],
            [["type": "image", "mime": "image/png", "data": "data:image/png;base64,\(png)"]],
            [["type": "document", "mime": "text/plain", "data": "aGk="]],
        ]
        for raw in bad {
            let refused = await refusal(raw)
            #expect(refused?.status == .badRequest, "\(raw)")
            #expect(refused?.code == "invalid_attachment", "\(raw)")
        }
    }

    @Test func countLimitsAre413() async throws {
        let png = try Fixture.image(.png)
        let nine = await refusal((0 ..< 9).map { Fixture.text("note \($0)") })
        #expect(nine?.status == .payloadTooLarge && nine?.code == "attachment_too_large")
        #expect(try await accepted((0 ..< 8).map { Fixture.text("note \($0)") }).count == 8)

        let image = Fixture.item("image", mime: "image/png", data: png)
        let five = await refusal(Array(repeating: image, count: 5))
        #expect(five?.code == "attachment_too_large" && five?.item == 4)
        #expect(try await accepted(Array(repeating: image, count: 4)).count == 4)
    }

    /// Judged from the base64 length: the data here isn't even base64, so
    /// only a check made before decoding answers 413.
    @Test func sizeLimitsAre413BeforeDecoding() async throws {
        func filler(_ bytes: Int) -> String { String(repeating: "%", count: bytes / 3 * 4 + 4) }
        let image = await refusal([
            ["type": "image", "mime": "image/png", "data": filler(RequestAttachments.maxImageBytes)]
        ])
        #expect(image?.status == .payloadTooLarge && image?.code == "attachment_too_large")
        let document = await refusal([
            [
                "type": "document", "mime": "text/plain", "filename": "a.txt",
                "data": filler(RequestAttachments.maxDocumentBytes),
            ]
        ])
        #expect(document?.code == "attachment_too_large")

        let half = Fixture.item(
            "document",
            mime: "text/plain",
            data: Data(repeating: 0x61, count: 4 * 1024 * 1024),
            filename: "half.txt"
        )
        let total = await refusal([half, half])
        #expect(total?.code == "attachment_too_large" && total?.item == 1)
    }

    @Test func exactlyAtTheDocumentLimitPassesAndOneByteOverIsRefused() throws {
        let limit = RequestAttachments.maxDocumentBytes
        func item(_ count: Int) -> [[String: Any]] {
            [Fixture.item("document", mime: "text/plain", data: Data(repeating: 0x61, count: count), filename: "a.txt")]
        }
        #expect(try RequestAttachments.check(item(limit)).count == 1)
        #expect(throws: RequestAttachments.Refusal.self) { try RequestAttachments.check(item(limit + 1)) }
    }

    @Test func unsupportedFilesAre415() async throws {
        let png = try Fixture.image(.png)
        let zip = Data([0x50, 0x4B, 0x03, 0x04]) + Data(repeating: 0, count: 60)
        let machO = Data([0xCF, 0xFA, 0xED, 0xFE]) + Data(repeating: 0, count: 60)
        let ole = Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) + Data(repeating: 0, count: 60)
        let octet = "application/octet-stream"
        let bad: [(String, [String: Any])] = [
            ("archive", Fixture.item("document", mime: "application/zip", data: zip, filename: "a.zip")),
            ("archive named docx", Fixture.item("document", mime: octet, data: zip, filename: "a.docx")),
            ("executable", Fixture.item("document", mime: octet, data: machO, filename: "tool")),
            ("executable named txt", Fixture.item("document", mime: "text/plain", data: machO, filename: "a.txt")),
            ("old Excel", Fixture.item("document", mime: "application/vnd.ms-excel", data: ole, filename: "a.xls")),
            ("empty document", Fixture.item("document", mime: "text/plain", data: Data(), filename: "a.txt")),
            ("blank document", Fixture.text(" \n ")),
            ("empty picture", Fixture.item("image", mime: "image/png", data: Data())),
            ("damaged picture", Fixture.item("image", mime: "image/png", data: png.prefix(40))),
            (
                "damaged PDF",
                Fixture.item("document", mime: "application/pdf", data: Data("%PDF-1.7".utf8), filename: "a.pdf")
            ),
            ("TIFF", Fixture.item("image", mime: "image/tiff", data: try Fixture.image(.tiff))),
            ("video", ["type": "video", "mime": "video/mp4", "data": "aGk="]),
            ("link", ["type": "image", "mime": "image/png", "data": "https://example.com/a.png"]),
            ("url key", ["type": "image", "mime": "image/png", "url": "https://example.com/a.png"]),
        ]
        for (name, item) in bad {
            let refused = await refusal([item])
            #expect(refused?.status == .unsupportedMediaType, "\(name): \(String(describing: refused))")
            #expect(refused?.code == "unsupported_attachment", "\(name)")
            #expect(refused?.item == 0, "\(name)")
        }
    }

    @Test func bytesDecideNotTheDeclaredTypeOrName() async throws {
        let png = try Fixture.image(.png)
        let pdf = try Fixture.pdf(text: "Hello")
        let mismatched: [(String, [String: Any])] = [
            ("png as jpeg", Fixture.item("image", mime: "image/jpeg", data: png)),
            ("pdf as text", Fixture.item("document", mime: "text/plain", data: pdf, filename: "a.pdf")),
            ("pdf named txt", Fixture.item("document", mime: "application/pdf", data: pdf, filename: "a.txt")),
            (
                "text as pdf",
                Fixture.item("document", mime: "application/pdf", data: Data("hi".utf8), filename: "a.pdf")
            ),
            (
                "text named docx",
                Fixture.item("document", mime: "text/plain", data: Data("hi".utf8), filename: "a.docx")
            ),
            ("picture as document", Fixture.item("document", mime: "image/png", data: png, filename: "a.png")),
            ("pdf as picture", Fixture.item("image", mime: "application/pdf", data: pdf)),
        ]
        for (name, item) in mismatched {
            let refused = await refusal([item])
            #expect(refused?.code == "unsupported_attachment", "\(name): \(String(describing: refused))")
        }
    }

    @Test func oneBadItemRefusesTheWholeRequest() async throws {
        let good = Fixture.text("fine")
        let refused = await refusal([good, Fixture.item("image", mime: "image/png", data: Data("no".utf8)), good])
        #expect(refused?.item == 1)
        #expect(refused?.bodyJSON.contains(#""item":1"#) == true)
    }

    @Test func picturesKeepTheirBytesAndHEICBecomesJPEG() async throws {
        for (type, mime) in [(UTType.png, "image/png"), (.jpeg, "image/jpeg"), (.gif, "image/gif")] {
            let data = try Fixture.image(type)
            let attachments = try await accepted([Fixture.item("image", mime: mime, data: data)])
            #expect(attachments.map(\.kind) == [.image(data)], "\(mime)")
        }
        let heic = try Fixture.image(.heic, width: 64, height: 64)
        let converted = try await accepted([Fixture.item("image", mime: "image/heic", data: heic)])
        #expect(converted.first?.imageData?.starts(with: [0xFF, 0xD8, 0xFF]) == true)
    }

    @Test func documentsAreParsedAsTheComposerParsesThem() async throws {
        let docx = try DOCXEmitter.docxData(from: NSAttributedString(string: "Word words"), title: nil)
        let docxMIME = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        let xlsx = try XLSXEmitter.packageBytes(for: XLSXEmitterTests.singleCellWorkbook(value: .string("Cell words")))
        let xlsxMIME = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        let latin1 = Data([0x63, 0x61, 0x66, 0xE9])
        let attachments = try await accepted([
            Fixture.item(
                "document",
                mime: "application/pdf",
                data: try Fixture.pdf(text: "PDF words"),
                filename: "a.pdf"
            ),
            Fixture.item("document", mime: docxMIME, data: docx, filename: "b.docx"),
            Fixture.item(
                "document",
                mime: "application/octet-stream",
                data: Data("let x = 1".utf8),
                filename: "c.swift"
            ),
            Fixture.item("document", mime: "text/plain; charset=utf-8", data: Data("no ext".utf8), filename: "README"),
            Fixture.item("document", mime: "text/plain", data: latin1, filename: "old.txt"),
            Fixture.item("document", mime: "text/html", data: Data("<p>Web words</p>".utf8), filename: "d.html"),
            Fixture.item("document", mime: "text/csv", data: Data("a,b\n1,2".utf8), filename: "e.csv"),
            Fixture.item("document", mime: xlsxMIME, data: xlsx, filename: "f.xlsx"),
        ])
        #expect(
            attachments.map(\.filename)
                == ["a.pdf", "b.docx", "c.swift", "README", "old.txt", "d.html", "e.csv", "f.xlsx"]
        )
        let contents = attachments.map { $0.loadDocumentContent() ?? "" }
        for (content, expected) in zip(
            contents,
            ["PDF words", "Word words", "let x = 1", "no ext", "caf\u{e9}", "Web words", "1", "Cell words"]
        ) {
            #expect(content.contains(expected), "\(content)")
        }
        #expect(attachments[0].structuredDocumentMetadata?.filename == "a.pdf")
    }

    /// HTML is read as its source text, never through the rich importer,
    /// which can load what the page links to.
    @Test func anHTMLFileIsReadAsPlainText() async throws {
        let page = #"<p>Web words</p><img src="http://127.0.0.1:9/x.png">"#
        let attachments = try await accepted([
            Fixture.item("document", mime: "text/html", data: Data(page.utf8), filename: "d.html")
        ])
        #expect(attachments.map(\.filename) == ["d.html"])
        #expect(attachments[0].loadDocumentContent()?.contains(#"<img src="#) == true)
    }

    @Test func aPDFWithoutTextBecomesPagePictures() async throws {
        let attachments = try await accepted([
            Fixture.item("document", mime: "application/pdf", data: try Fixture.pdf(text: nil), filename: "scan.pdf")
        ])
        #expect(attachments.count == 1 && attachments[0].isImage)
    }

    @Test func filenamesAreLabelsNotPaths() async throws {
        for (sent, kept) in [
            ("../../etc/passwd.txt", "passwd.txt"),
            ("/Users/me/.ssh/config", "config"),
            ("C:\\Users\\me\\notes.txt", "notes.txt"),
            ("plan.txt/", "plan.txt"),
        ] {
            let attachments = try await accepted([
                Fixture.item("document", mime: "text/plain", data: Data("x".utf8), filename: sent)
            ])
            #expect(attachments.first?.filename == kept)
        }
        for bad in ["", "..", "/", "a\u{0}b.txt", "a\nb.txt", "a\u{202E}txt.exe", String(repeating: "a", count: 256)] {
            let refused = await refusal([
                Fixture.item("document", mime: "text/plain", data: Data("x".utf8), filename: bad)
            ])
            #expect(refused?.code == "invalid_attachment", "\(bad.debugDescription)")
        }
    }

    @Test func theLoggedBodyLeavesTheFilesOut() throws {
        let secret = Data(repeating: 0x41, count: 900).base64EncodedString()
        let body = try JSONSerialization.data(withJSONObject: [
            "prompt": "look",
            "osaurus_attachments": [["type": "document", "filename": "a.txt", "mime": "text/plain", "data": secret]],
        ])
        let logged = RequestAttachments.loggedBody(body)
        #expect(!logged.contains(secret))
        #expect(logged.contains("a.txt") && logged.contains("look"))
        #expect(RequestAttachments.loggedBody(Data(#"{"prompt": "x"}"#.utf8)) == #"{"prompt": "x"}"#)
    }

    @Test func bothRoutesAreAdvertised() {
        #expect(HTTPHandler.connectFeatures.contains("run_attachments"))
        #expect(HTTPHandler.connectFeatures.contains("dispatch_attachments"))
    }

    // MARK: History

    @Test func continuingAChatReplaysStoredPicturesAndDocuments() throws {
        let png = try Fixture.image(.png)
        let picture = ChatTurnData(role: .user, content: "", attachments: [.image(png)])
        let seen = try #require(RemoteSessionContinuation.message(from: picture, supportsImages: true))
        #expect(seen.imageDataFromParts == [png], "a picture-only turn isn't skipped")
        let unseen = try #require(RemoteSessionContinuation.message(from: picture, supportsImages: false))
        #expect(unseen.role == "user" && unseen.contentParts == nil)

        var document = ChatTurnData(
            role: .user,
            content: "sum up",
            attachments: [.document(filename: "a.md", content: "the facts", fileSize: 9)]
        )
        document.injectedContextPrefix = "[Memory]\nm\n[/Memory]\n\n"
        let read = try #require(RemoteSessionContinuation.message(from: document))
        #expect(read.content?.hasPrefix("[Memory]\nm\n[/Memory]\n\n<attached_document") == true)
        #expect(read.content?.contains("the facts") == true && read.content?.hasSuffix("sum up") == true)
    }

    @Test func theSavedTurnHoldsTheTypedTextAndTheFiles() throws {
        let png = try Fixture.image(.png)
        let files: [OsaurusCore.Attachment] = [
            .document(filename: "a.md", content: "the facts", fileSize: 9), .image(png),
        ]
        let messages = try #require(
            RequestAttachments.adding(
                files,
                to: [ChatMessage(role: "system", content: "s"), ChatMessage(role: "user", content: "sum up")]
            )
        )
        #expect(messages[1].content?.contains("the facts") == true)
        #expect(messages[1].imageDataFromParts == [png])
        let turns = ChatHistoryWriter.turns(from: messages)
        #expect(turns.count == 1 && turns[0].content == "sum up" && turns[0].attachments == files)
        #expect(RequestAttachments.adding(files, to: [ChatMessage(role: "assistant", content: "x")]) == nil)
        // The person's turn never leaves the process.
        let encoded = String(decoding: try JSONEncoder().encode(messages[1]), as: UTF8.self)
        #expect(!encoded.contains("sentTurn"))
    }
}

// MARK: - Over HTTP

@Suite("Attachments API", .serialized)
@MainActor
struct AttachmentsAPITests {
    /// Records what each run sent to the model.
    private actor RecordingEngine: ChatEngineProtocol {
        private(set) var requests: [[ChatMessage]] = []

        func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
            requests.append(request.messages)
            return AsyncThrowingStream { continuation in
                continuation.yield("Seen.")
                continuation.finish()
            }
        }

        func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
            try await MockChatEngine().completeChat(request: request)
        }
    }

    private struct Answer {
        let status: Int
        let body: String
        var json: [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]) ?? [:]
        }
    }

    private struct Fixtures {
        let agent: Agent
        let engine: RecordingEngine
        let allAgentsKey: String
        let scopedKey: String
        let port: Int

        @MainActor
        func send(
            _ route: String,
            _ body: [String: Any],
            token: String?,
            headers: [String: String] = [:]
        ) async throws -> Answer {
            var request = URLRequest(
                url: URL(string: "http://127.0.0.1:\(port)/agents/\(agent.id.uuidString)\(route)")!
            )
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            return Answer(
                status: (response as? HTTPURLResponse)?.statusCode ?? -1,
                body: String(decoding: data, as: UTF8.self)
            )
        }
    }

    private static let visionModel = "attachments-test/vision"
    private static let textModel = "attachments-test/text-only"

    /// An agent on `model`, a server trusting loopback (the Caddy path) with
    /// a recording engine, and scratch chat storage, for `body`.
    private static func withServer(
        model: String = visionModel,
        _ body: @MainActor @Sendable (Fixtures) async throws -> Void
    ) async throws {
        try await ChatHistoryTestStorage.run {
            _ = try SyncService.shared.open()
            let address = try AgentKey.deriveAddress(masterKey: TestKeys.alicePrivateKey, index: 9)
            let agentKey = AgentKey.derive(masterKey: TestKeys.alicePrivateKey, index: 9)
            let agent = Agent(
                name: "Attachments",
                lastUsedModel: model,
                agentIndex: 9,
                agentAddress: address,
                autonomousExec: AutonomousExecConfig(enabled: false),
                toolsEnabled: false,
                memoryEnabled: false
            )
            AgentManager.shared.add(agent)
            let previous = ModelPickerItemCache.shared._setItemsForTesting([
                ModelPickerItem(
                    id: visionModel,
                    displayName: "Vision",
                    source: .remote(providerName: "Fixture", providerId: UUID()),
                    isVLM: true
                ),
                ModelPickerItem(id: textModel, displayName: "Text", source: .local),
            ])
            let validator = APIKeyValidator(
                agentAddresses: [address],
                masterAddress: TestKeys.aliceAddress,
                effectiveWhitelist: [TestKeys.aliceAddress.lowercased(), address.lowercased()],
                revocationSnapshot: RevocationSnapshot(revokedKeys: [], counterThresholds: [:]),
                hasKeys: true
            )
            let engine = RecordingEngine()
            let lease = await HTTPServerTestLock.shared.acquire()
            let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
            var outcome: Result<Void, Error>
            var channel: Channel?
            do {
                var config = ServerConfiguration.default
                config.allowedOrigins = ["https://allowed.example"]
                let configuration = config
                let bound = try await ServerBootstrap(group: group)
                    .childChannelInitializer { channel in
                        channel.pipeline.configureHTTPServerPipeline().flatMap {
                            channel.pipeline.addHandler(
                                HTTPHandler(
                                    configuration: configuration,
                                    apiKeyValidator: validator,
                                    eventLoop: channel.eventLoop,
                                    chatEngine: engine,
                                    trustLoopback: true
                                )
                            )
                        }
                    }
                    .bind(host: "127.0.0.1", port: 0).get()
                channel = bound
                let fixtures = Fixtures(
                    agent: agent,
                    engine: engine,
                    allAgentsKey: try TokenBuilder.build(
                        privateKey: TestKeys.alicePrivateKey,
                        iss: TestKeys.aliceAddress,
                        aud: TestKeys.aliceAddress
                    ),
                    scopedKey: try TokenBuilder.build(privateKey: agentKey, iss: address, aud: address),
                    port: bound.localAddress?.port ?? 0
                )
                try await body(fixtures)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            _ = try? await channel?.close()
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                group.shutdownGracefully { _ in done.resume() }
            }
            await lease.release()
            ModelPickerItemCache.shared._setItemsForTesting(previous)
            _ = await AgentManager.shared.delete(id: agent.id)
            SyncService.shared.close()
            try outcome.get()
        }
    }

    private static func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !condition() {
            guard Date() < deadline else {
                Issue.record("timed out waiting for \(what)")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func storedChat(agentId: UUID, turns: [ChatTurnData]) -> ChatSessionData {
        let chat = ChatSessionData(
            id: UUID(),
            title: "attachments",
            createdAt: Date(),
            updatedAt: Date(),
            turns: turns,
            agentId: agentId
        )
        ChatSessionsManager.shared.save(chat)
        return chat
    }

    private static func runBody(_ text: String, _ attachments: Any, session: UUID? = nil) -> [String: Any] {
        var body: [String: Any] = [
            "messages": [["role": "user", "content": text]], "stream": true, "osaurus_attachments": attachments,
        ]
        body["osaurus_session_id"] = session?.uuidString
        return body
    }

    // MARK: Who may send them

    @Test func onlyTheOwnersKeyMaySendThem() async throws {
        try await Self.withServer { fixtures in
            let files = [Fixture.text("facts")]
            for (route, body) in [
                ("/run", Self.runBody("hi", files)),
                ("/dispatch", ["prompt": "hi", "osaurus_attachments": files]),
            ] {
                let none = try await fixtures.send(route, body, token: nil)
                #expect(none.status == 401, "\(route): \(none.body)")
                let scoped = try await fixtures.send(route, body, token: fixtures.scopedKey)
                #expect(scoped.status == 403, "\(route): \(scoped.body)")
                #expect(scoped.json["error"] as? String == "owner_only", "\(route): \(scoped.body)")
                // A listed page passes the origin check, but never attaches.
                let page = try await fixtures.send(
                    route,
                    body,
                    token: fixtures.allAgentsKey,
                    headers: ["Origin": "https://allowed.example"]
                )
                #expect(page.status == 403, "\(route): \(page.body)")
                #expect(page.json["error"] as? String == "owner_only", "\(route): \(page.body)")
            }
            #expect(await fixtures.engine.requests.isEmpty, "nothing was sent")
        }
    }

    // MARK: Refusals

    @Test func everyRefusalIsAPlainStatusOnBothRoutes_andNothingIsSent() async throws {
        try await Self.withServer { fixtures in
            let png = try Fixture.image(.png)
            let cases: [(Any, Int, String)] = [
                ("nope", 400, "invalid_attachment"),
                (Array(repeating: Fixture.text("x"), count: 9), 413, "attachment_too_large"),
                ([Fixture.item("image", mime: "image/jpeg", data: png)], 415, "unsupported_attachment"),
                (
                    [Fixture.item("document", mime: "application/pdf", data: Data("%PDF-1.4".utf8), filename: "a.pdf")],
                    415, "unsupported_attachment"
                ),
            ]
            let before = Set(BackgroundTaskManager.shared.backgroundTasks.keys)
            for (files, status, code) in cases {
                for (route, body) in [
                    ("/run", Self.runBody("hi", files)),
                    ("/dispatch", ["prompt": "hi", "osaurus_attachments": files]),
                ] {
                    let answer = try await fixtures.send(route, body, token: fixtures.allAgentsKey)
                    #expect(answer.status == status, "\(route) \(code): \(answer.body)")
                    #expect(answer.json["error"] as? String == code, "\(route): \(answer.body)")
                    #expect(answer.json["message"] is String, "\(route)")
                }
            }
            #expect(await fixtures.engine.requests.isEmpty)
            #expect(Set(BackgroundTaskManager.shared.backgroundTasks.keys) == before)
        }
    }

    @Test func aModelWithoutVisionRefusesPicturesButTakesDocuments() async throws {
        try await Self.withServer(model: Self.textModel) { fixtures in
            let picture = Fixture.item("image", mime: "image/png", data: try Fixture.image(.png))
            let refused = try await fixtures.send(
                "/run",
                Self.runBody("what is this", [picture]),
                token: fixtures.allAgentsKey
            )
            #expect(refused.status == 415, "\(refused.body)")
            #expect(refused.json["error"] as? String == "vision_not_supported", "\(refused.body)")
            #expect(await fixtures.engine.requests.isEmpty)

            let read = try await fixtures.send(
                "/run",
                Self.runBody("sum up", [Fixture.text("the facts")]),
                token: fixtures.allAgentsKey
            )
            #expect(read.status == 200 && read.body.contains("Seen."), "\(read.body)")
            let sent = try #require(await fixtures.engine.requests.first?.last)
            #expect(sent.content?.contains("the facts") == true)
        }
    }

    // MARK: Run

    @Test func aRunSavesTheFilesOnTheTurn_andTheNextRunReplaysThem() async throws {
        try await Self.withServer { fixtures in
            let old = try Fixture.image(.png)
            let new = try Fixture.image(.jpeg)
            let chat = Self.storedChat(
                agentId: fixtures.agent.id,
                turns: [
                    ChatTurnData(role: .user, content: "", attachments: [.image(old)], createdAt: Date()),
                    ChatTurnData(role: .assistant, content: "A square.", createdAt: Date(), completedAt: Date()),
                ]
            )
            let first = try await fixtures.send(
                "/run",
                Self.runBody(
                    "compare",
                    [
                        Fixture.item("image", mime: "image/jpeg", data: new),
                        Fixture.text("the facts", filename: "../secret/notes.md"),
                    ],
                    session: chat.id
                ),
                token: fixtures.allAgentsKey
            )
            #expect(first.status == 200 && first.body.contains("Seen."), "\(first.body)")

            let sent = try #require(await fixtures.engine.requests.first).filter { $0.role != "system" }
            try #require(sent.count == 3, "\(sent.map(\.role))")
            #expect(sent[0].imageDataFromParts == [old], "the stored picture-only turn is replayed")
            #expect(sent[2].imageDataFromParts == [new])
            #expect(sent[2].content?.contains("the facts") == true)

            try await Self.waitUntil("the turns are saved") {
                ChatSessionStore.load(id: chat.id)?.turns.count == 4
            }
            let turn = try #require(ChatSessionStore.load(id: chat.id)?.turns[2])
            #expect(turn.role == .user && turn.content == "compare", "only what was typed")
            #expect(turn.attachments.loadImages() == [new])
            #expect(turn.attachments.documents.map(\.filename) == ["notes.md"])
            #expect(turn.attachments.documents.first?.loadDocumentContent() == "the facts")

            let second = try await fixtures.send(
                "/run",
                [
                    "messages": [["role": "user", "content": "and now?"]], "stream": true,
                    "osaurus_session_id": chat.id.uuidString,
                ],
                token: fixtures.allAgentsKey
            )
            #expect(second.status == 200, "\(second.body)")
            let replayed = try #require(await fixtures.engine.requests.last).filter { $0.role != "system" }
            try #require(replayed.count == 5)
            #expect(replayed[2].imageDataFromParts == [new])
            #expect(replayed[2].content == sent[2].content, "the model reads the same text again")
        }
    }

    // MARK: Dispatch

    @Test func aNewDispatchCarriesTheFilesToItsChat() async throws {
        try await Self.withServer { fixtures in
            let png = try Fixture.image(.png)
            // No prompt text: a picture alone is a message, as on the Mac.
            let answer = try await fixtures.send(
                "/dispatch",
                [
                    "prompt": "",
                    "osaurus_attachments": [
                        Fixture.item("image", mime: "image/png", data: png), Fixture.text("the facts"),
                    ],
                ],
                token: fixtures.allAgentsKey
            )
            #expect(answer.status == 202, "\(answer.body)")
            let id = try #require((answer.json["id"] as? String).flatMap(UUID.init(uuidString:)))
            let session = try #require(BackgroundTaskManager.shared.backgroundTasks[id]?.chatSession)
            try await Self.waitUntil("the user turn") { session.turns.contains { $0.role == .user } }
            let turn = try #require(session.turns.first { $0.role == .user })
            #expect(turn.attachments.loadImages() == [png])
            #expect(turn.attachments.documents.first?.loadDocumentContent() == "the facts")
            BackgroundTaskManager.shared.cancelTask(id)
            BackgroundTaskManager.shared.finalizeTask(id)

            let empty = try await fixtures.send(
                "/dispatch",
                ["prompt": " ", "osaurus_attachments": [Any]()],
                token: fixtures.allAgentsKey
            )
            #expect(empty.status == 400 && empty.body.contains("invalid_request"), "\(empty.body)")
        }
    }

    @Test func aContinuedDispatchCarriesTheFilesIntoTheNamedChat() async throws {
        try await Self.withServer { fixtures in
            let png = try Fixture.image(.png)
            for prompt in ["look", ""] {
                let chat = Self.storedChat(
                    agentId: fixtures.agent.id,
                    turns: [
                        ChatTurnData(role: .user, content: "first", createdAt: Date()),
                        ChatTurnData(role: .assistant, content: "answer", createdAt: Date(), completedAt: Date()),
                    ]
                )
                let answer = try await fixtures.send(
                    "/dispatch",
                    [
                        "prompt": prompt, "osaurus_session_id": chat.id.uuidString,
                        "osaurus_attachments": [Fixture.item("image", mime: "image/png", data: png)],
                    ],
                    token: fixtures.allAgentsKey
                )
                #expect(answer.status == 202, "\(answer.body)")
                #expect(answer.json["osaurus_session_id"] as? String == chat.id.uuidString)
                let session = try #require(BackgroundTaskManager.shared.backgroundTasks[chat.id]?.chatSession)
                try await Self.waitUntil("the user turn") { session.turns.filter { $0.role == .user }.count == 2 }
                let turn = try #require(session.turns.last { $0.role == .user })
                #expect(turn.content == prompt && turn.attachments.loadImages() == [png])
                BackgroundTaskManager.shared.cancelTask(chat.id)
                BackgroundTaskManager.shared.finalizeTask(chat.id)
            }
        }
    }

    /// The chat's own model is checked when the reply starts: the task fails
    /// with the reason, the picture is never dropped.
    @Test func aDispatchedPictureToAModelWithoutVisionFailsTheTask() async throws {
        try await Self.withServer(model: Self.textModel) { fixtures in
            let answer = try await fixtures.send(
                "/dispatch",
                [
                    "prompt": "look",
                    "osaurus_attachments": [
                        Fixture.item("image", mime: "image/png", data: try Fixture.image(.png))
                    ],
                ],
                token: fixtures.allAgentsKey
            )
            #expect(answer.status == 202, "\(answer.body)")
            let id = try #require((answer.json["id"] as? String).flatMap(UUID.init(uuidString:)))
            try await Self.waitUntil("the task ends") {
                BackgroundTaskManager.shared.backgroundTasks[id]?.status.isActive != true
            }
            let status = BackgroundTaskManager.shared.backgroundTasks[id].map { "\($0.status)" } ?? "gone"
            #expect(status.contains("image"), "\(status)")
            BackgroundTaskManager.shared.finalizeTask(id)
        }
    }
}
