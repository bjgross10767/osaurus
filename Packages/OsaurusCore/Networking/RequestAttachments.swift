//
//  RequestAttachments.swift
//  osaurus
//
//  `osaurus_attachments` on `POST /agents/{id}/run` and
//  `POST /agents/{id}/dispatch`: pictures and documents the owner sends with
//  a message, as base64. They become the same `Attachment` values the Mac's
//  composer makes: a document goes through `DocumentParser` and travels as
//  text, a picture stays a picture.
//
//  One bad item refuses the whole request with its reason, and nothing is
//  sent. The bytes decide what an item is; the declared MIME type and the
//  filename only have to agree with them. A filename is a label: it is cut
//  to its last path component and never names a file on disk.
//

import Foundation
import ImageIO
import NIOHTTP1

enum RequestAttachments {
    static let field = "osaurus_attachments"

    // MARK: - Limits (decoded bytes)

    static let maxItems = 8
    static let maxImages = 4
    static let maxImageBytes = 3 * 1024 * 1024
    static let maxDocumentBytes = 5 * 1024 * 1024
    static let maxTotalBytes = 7 * 1024 * 1024
    static let maxFilenameBytes = 255

    // MARK: - Refusals

    /// Why the request's attachments can't be taken. `item` is the index of
    /// the first one at fault, nil when it is the list as a whole.
    struct Refusal: Error, Equatable, Sendable {
        let status: HTTPResponseStatus
        let code: String
        let message: String
        var item: Int?

        static func invalid(_ message: String, item: Int? = nil) -> Refusal {
            Refusal(status: .badRequest, code: "invalid_attachment", message: message, item: item)
        }

        static func tooLarge(_ message: String, item: Int? = nil) -> Refusal {
            Refusal(status: .payloadTooLarge, code: "attachment_too_large", message: message, item: item)
        }

        static func unsupported(_ message: String, item: Int? = nil) -> Refusal {
            Refusal(status: .unsupportedMediaType, code: "unsupported_attachment", message: message, item: item)
        }

        /// Only the all-agents key, from this Mac or through the Secure
        /// Channel, may attach files.
        static let ownerOnly = Refusal(
            status: .forbidden,
            code: "owner_only",
            message: "Only this Mac's all-agents key, sent from this Mac or through the Secure Channel "
                + "and never from a browser, can send osaurus_attachments."
        )

        static func noVision(model: String) -> Refusal {
            Refusal(
                status: .unsupportedMediaType,
                code: "vision_not_supported",
                message: "The model \(model) can't read pictures. Choose a model with vision or remove the pictures."
            )
        }

        var bodyJSON: String {
            var body: [String: Any] = ["error": code, "message": message]
            if let item { body["item"] = item }
            return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        }
    }

    // MARK: - Checking

    /// An item whose shape, size and bytes passed, not yet parsed.
    enum CheckedItem: Equatable, Sendable {
        case image(Data, ImageFormat)
        case document(filename: String, fileExtension: String, Data)
    }

    /// Checks the raw field (`nil`, `null` and `[]` mean no attachments).
    /// Sizes are judged from the base64 length first, so an oversized item is
    /// refused without being decoded.
    static func check(_ raw: Any?) throws -> [CheckedItem] {
        guard let raw, !(raw is NSNull) else { return [] }
        guard let list = raw as? [Any] else {
            throw Refusal.invalid("osaurus_attachments must be a list.")
        }
        guard list.count <= maxItems else {
            throw Refusal.tooLarge("At most \(maxItems) attachments can be sent with a message.")
        }

        var staged: [Staged] = []
        var images = 0
        var total = 0
        for (index, element) in list.enumerated() {
            let item = try stage(element, index: index)
            if item.isImage { images += 1 }
            guard images <= maxImages else {
                throw Refusal.tooLarge("At most \(maxImages) pictures can be sent with a message.", item: index)
            }
            total += item.decodedCount
            guard total <= maxTotalBytes else {
                throw Refusal.tooLarge("The attachments are over \(megabytes(maxTotalBytes)) together.", item: index)
            }
            staged.append(item)
        }
        return try staged.enumerated().map { try inspect($1, index: $0) }
    }

    /// An item whose shape and declared size passed; `base64` is undecoded.
    private struct Staged {
        let isImage: Bool
        let mime: String
        let filename: String
        let base64: String
        let decodedCount: Int
    }

    private static func stage(_ element: Any, index: Int) throws -> Staged {
        guard let item = element as? [String: Any] else {
            throw Refusal.invalid("Each attachment must be an object.", item: index)
        }
        guard let type = item["type"] as? String else {
            throw Refusal.invalid("An attachment needs a type, \"image\" or \"document\".", item: index)
        }
        guard type == "image" || type == "document" else {
            throw Refusal.unsupported("An attachment's type must be \"image\" or \"document\".", item: index)
        }
        let remote = Refusal.unsupported("Attachments are sent as base64 data, never as a link.", item: index)
        if item["url"] != nil || item["image_url"] != nil { throw remote }
        guard let declared = item["mime"] as? String, case let mime = normalizedMIME(declared), !mime.isEmpty else {
            throw Refusal.invalid("An attachment needs its mime type.", item: index)
        }
        guard let base64 = item["data"] as? String else {
            throw Refusal.invalid("An attachment needs its data as base64.", item: index)
        }
        let start = base64.prefix(8).lowercased()
        if start.hasPrefix("http://") || start.hasPrefix("https://") { throw remote }
        if start.hasPrefix("data:") {
            throw Refusal.invalid("data must be plain base64, without a data: prefix.", item: index)
        }
        let isImage = type == "image"
        var filename = ""
        if !isImage || !(item["filename"] == nil || item["filename"] is NSNull) {
            filename = try safeFilename(item["filename"], index: index)
        }
        guard !base64.isEmpty else { throw Refusal.unsupported("The file is empty.", item: index) }
        let count = decodedCount(ofBase64: base64)
        let limit = isImage ? maxImageBytes : maxDocumentBytes
        guard count <= limit else {
            throw Refusal.tooLarge(
                "\(isImage ? "A picture" : "A document") can be at most \(megabytes(limit)).",
                item: index
            )
        }
        return Staged(isImage: isImage, mime: mime, filename: filename, base64: base64, decodedCount: count)
    }

    private static func inspect(_ item: Staged, index: Int) throws -> CheckedItem {
        guard let data = Data(base64Encoded: item.base64) else {
            throw Refusal.invalid("data isn't valid base64 (standard alphabet, padded, no line breaks).", item: index)
        }
        guard !data.isEmpty else { throw Refusal.unsupported("The file is empty.", item: index) }
        let mismatch = Refusal.unsupported("The file's contents don't match its mime type or name.", item: index)

        if item.isImage {
            guard let format = ImageFormat(sniffing: data) else {
                throw Refusal.unsupported("A picture must be PNG, JPEG, GIF, WebP or HEIC.", item: index)
            }
            guard format.mimeTypes.contains(item.mime) else { throw mismatch }
            return .image(data, format)
        }

        let declaredExtension = fileExtension(of: item.filename)
        guard let format = DocumentFormat(sniffing: data, fileExtension: declaredExtension) else {
            throw Refusal.unsupported("This kind of file can't be attached.", item: index)
        }
        guard format.accepts(mime: item.mime), format.accepts(fileExtension: declaredExtension) else {
            throw mismatch
        }
        // A text file is read as plain text whatever its name says: an
        // `.html`, `.rtfd` or similar extension would send it through the
        // rich importer (WebKit for HTML), which can load what a page links to.
        let richImported = RichDocumentAdapter.supportedExtensions.contains(declaredExtension)
        let ext =
            declaredExtension.isEmpty || (format == .text && richImported)
            ? format.defaultExtension : declaredExtension
        return .document(filename: item.filename, fileExtension: ext, data)
    }

    // MARK: - Attachments

    /// The checked items as the attachments of a user turn, in order. Runs
    /// off the cooperative pool: parsing a document blocks.
    static func attachments(from items: [CheckedItem]) async throws -> [Attachment] {
        guard !items.isEmpty else { return [] }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    with: Result {
                        try items.enumerated().flatMap { index, item in
                            switch item {
                            case .image(let data, let format):
                                return [try image(data, format: format, index: index)]
                            case .document(let filename, let ext, let data):
                                return try document(data, filename: filename, fileExtension: ext, index: index)
                            }
                        }
                    }
                )
            }
        }
    }

    /// The picture's own bytes when every model path takes the format, as a
    /// JPEG within the wire budget for HEIC, which none does.
    private static func image(_ data: Data, format: ImageFormat, index: Int) throws -> Attachment {
        let unreadable = Refusal.unsupported("The picture can't be read.", item: index)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetCount(source) > 0,
            CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
            CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 64,
                ] as CFDictionary
            ) != nil
        else { throw unreadable }
        guard format == .heic else { return .image(data) }
        guard let jpeg = RemoteImagePayloadPolicy.downsizedJPEGData(from: data) else { throw unreadable }
        return .image(jpeg)
    }

    /// The document as the composer attaches it. `DocumentParser` reads
    /// files, so the bytes sit in a private temporary folder, under a name of
    /// our own, for as long as it reads them. A PDF with no text becomes page
    /// pictures, as it does in the composer.
    private static func document(
        _ data: Data,
        filename: String,
        fileExtension: String,
        index: Int
    ) throws -> [Attachment] {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-attachment-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(
                at: folder,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let file = folder.appendingPathComponent(fileExtension.isEmpty ? "document" : "document.\(fileExtension)")
            try data.write(to: file)
            DocumentAdaptersBootstrap.registerBuiltIns()
            return try DocumentParser.parseAll(url: file).map { renamed($0, to: filename) }
        } catch DocumentParser.ParseError.fileTooLarge {
            throw Refusal.tooLarge("The document is too large to read.", item: index)
        } catch DocumentParser.ParseError.emptyContent {
            throw Refusal.unsupported("The document has no text.", item: index)
        } catch {
            throw Refusal.unsupported("The document can't be read (damaged, locked or unsupported).", item: index)
        }
    }

    /// `attachment` under the name the owner's device gave the file.
    private static func renamed(_ attachment: Attachment, to filename: String) -> Attachment {
        guard case .document(_, let content, let fileSize) = attachment.kind else { return attachment }
        let metadata = attachment.structuredDocumentMetadata.map {
            StructuredDocumentAttachmentMetadata(
                formatId: $0.formatId,
                representationFormatId: $0.representationFormatId,
                filename: filename,
                fileSize: $0.fileSize,
                createdAt: $0.createdAt,
                fileExtension: $0.fileExtension,
                documentKind: $0.documentKind,
                structureSummary: $0.structureSummary,
                inspectionStatus: $0.inspectionStatus,
                maximumSeverity: $0.maximumSeverity,
                hasActiveContent: $0.hasActiveContent
            )
        }
        return Attachment(
            id: attachment.id,
            kind: .document(filename: filename, content: content, fileSize: fileSize),
            structuredDocumentMetadata: metadata,
            isTruncated: attachment.isTruncated
        )
    }

    // MARK: - The run's user message

    /// `messages` with the attachments on the last user message, written for
    /// the model as the Mac's own chat writes them. The turn as the person
    /// sent it rides along (`ChatMessage.sentTurn`), so a chat saves the
    /// typed text and the files, not the expanded text. Nil when there is no
    /// user message to carry them.
    static func adding(_ attachments: [Attachment], to messages: [ChatMessage]) -> [ChatMessage]? {
        guard let index = messages.lastIndex(where: { $0.role == "user" }) else { return nil }
        let original = messages[index]
        let typed = original.content ?? ""
        let text = ChatSession.buildUserMessageText(content: typed, attachments: attachments)
        let images = attachments.loadImages()
        let media = (original.contentParts ?? []).filter {
            if case .text = $0 { return false }
            return true
        }
        var message: ChatMessage
        if images.isEmpty, media.isEmpty {
            message = ChatMessage(role: "user", content: text)
        } else {
            let rendered = ChatMessage(role: "user", text: text, imageData: images)
            message = ChatMessage(
                role: "user",
                content: rendered.content,
                contentParts: (rendered.contentParts ?? []) + media
            )
        }
        message.sentTurn = ChatMessage.SentTurn(
            text: typed,
            attachments: original.imageDataFromParts.map(Attachment.image) + attachments
        )
        var out = messages
        out[index] = message
        return out
    }

    // MARK: - Request log

    /// The request body as the activity log keeps it: the files' base64 is
    /// left out.
    static func loggedBody(_ data: Data) -> String {
        guard var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let raw = json[field] else {
            return String(decoding: data, as: UTF8.self)
        }
        if let items = raw as? [Any] {
            json[field] = items.map { element -> Any in
                guard let item = element as? [String: Any] else { return "[omitted]" }
                return item.mapValues { value -> Any in
                    guard let text = value as? String else { return "[omitted]" }
                    return text.utf8.count > 256 ? "[\(text.utf8.count) characters]" : text
                }
            }
        } else if !(raw is NSNull) {
            json[field] = "[omitted]"
        }
        return (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "[omitted]"
    }

    // MARK: - Pieces

    /// The last path component of what the client called the file. Refused
    /// when nothing usable is left, when it is too long, or when it carries
    /// control characters or text-direction overrides.
    static func safeFilename(_ raw: Any?, index: Int? = nil) throws -> String {
        guard let raw = raw as? String else {
            throw Refusal.invalid("A document needs a filename.", item: index)
        }
        let name =
            raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard !name.isEmpty, name != ".", name != ".." else {
            throw Refusal.invalid("The filename isn't usable.", item: index)
        }
        guard name.utf8.count <= maxFilenameBytes else {
            throw Refusal.invalid("The filename is over \(maxFilenameBytes) bytes.", item: index)
        }
        let forbidden = raw.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return true
            default: return (0x202A ... 0x202E).contains(scalar.value) || (0x2066 ... 0x2069).contains(scalar.value)
            }
        }
        guard !forbidden else {
            throw Refusal.invalid("The filename has control characters.", item: index)
        }
        return name
    }

    /// The filename's extension, lowercased; empty unless it is short and
    /// plain letters and digits (it names the temporary file).
    static func fileExtension(of filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        let plain = ext.utf8.allSatisfy { (0x61 ... 0x7A).contains($0) || (0x30 ... 0x39).contains($0) }
        return plain && ext.utf8.count <= 16 ? ext : ""
    }

    static func decodedCount(ofBase64 text: String) -> Int {
        let padding = text.utf8.suffix(2).filter { $0 == UInt8(ascii: "=") }.count
        return max(0, (text.utf8.count + 3) / 4 * 3 - padding)
    }

    private static func normalizedMIME(_ raw: String) -> String {
        (raw.split(separator: ";", omittingEmptySubsequences: false).first ?? "")
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
    }

    private static func megabytes(_ bytes: Int) -> String { "\(bytes / (1024 * 1024)) MB" }

    // MARK: - Formats

    enum ImageFormat: Equatable, Sendable {
        case png, jpeg, gif, webp, heic

        init?(sniffing data: Data) {
            switch HarnessTurnDriver.sniffedMIME(data) {
            case "image/png": self = .png
            case "image/jpeg": self = .jpeg
            case "image/gif": self = .gif
            case "image/webp": self = .webp
            default:
                guard Self.isHEIC(data) else { return nil }
                self = .heic
            }
        }

        var mimeTypes: Set<String> {
            switch self {
            case .png: return ["image/png"]
            case .jpeg: return ["image/jpeg", "image/jpg"]
            case .gif: return ["image/gif"]
            case .webp: return ["image/webp"]
            case .heic: return ["image/heic", "image/heif"]
            }
        }

        /// An ISO media file whose major or compatible brands name HEIC.
        private static func isHEIC(_ data: Data) -> Bool {
            let bytes = [UInt8](data.prefix(64))
            guard bytes.count >= 16, bytes[4 ..< 8].elementsEqual("ftyp".utf8) else { return false }
            let declared = bytes[0 ..< 4].reduce(0) { $0 << 8 | Int($1) }
            let end = min(bytes.count, max(declared, 12))
            let brands = stride(from: 8, through: end - 4, by: 4).filter { $0 != 12 }
                .map { String(decoding: bytes[$0 ..< $0 + 4], as: UTF8.self) }
            return brands.contains { ["heic", "heix", "heim", "heis", "hevc", "hevx"].contains($0) }
        }
    }

    /// The document kinds `DocumentParser` reads, told apart by their bytes.
    enum DocumentFormat: Equatable, Sendable {
        case pdf, docx, xlsx, pptx, doc, rtf, text

        init?(sniffing data: Data, fileExtension: String) {
            func contains(_ marker: Data) -> Bool { data.range(of: marker) != nil }
            if data.starts(with: "%PDF-".utf8) {
                self = .pdf
            } else if data.starts(with: "{\\rtf".utf8) {
                self = .rtf
            } else if data.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
                // Office files are zips; any other archive is refused.
                guard contains(Data("[Content_Types].xml".utf8)) else { return nil }
                if contains(Data("word/document".utf8)) {
                    self = .docx
                } else if contains(Data("xl/workbook".utf8)) {
                    self = .xlsx
                } else if contains(Data("ppt/presentation".utf8)) {
                    self = .pptx
                } else {
                    return nil
                }
            } else if data.starts(with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) {
                guard contains(Data("WordDocument".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })) else {
                    return nil
                }
                self = .doc
            } else if Self.isText(data, fileExtension: fileExtension) {
                self = .text
            } else {
                return nil
            }
        }

        /// Text as the composer sniffs it; a known text extension may also
        /// be in an older 8-bit encoding, as long as nothing in it is binary.
        private static func isText(_ data: Data, fileExtension: String) -> Bool {
            let limit = DocumentParser.sniffPrefixByteLimit
            let encoding = DocumentParser.sniffTextEncoding(
                prefix: Data(data.prefix(limit)),
                truncatedToPrefix: data.count > limit
            )
            if encoding == .utf16LittleEndian || encoding == .utf16BigEndian { return true }
            guard !data.contains(0) else { return false }
            if encoding == .utf8 { return true }
            guard DocumentParser.isPlainTextExtension(fileExtension) else { return false }
            return data.allSatisfy { $0 >= 0x20 || (0x09 ... 0x0D).contains($0) || $0 == 0x1B }
        }

        var defaultExtension: String {
            switch self {
            case .pdf: return "pdf"
            case .docx: return "docx"
            case .xlsx: return "xlsx"
            case .pptx: return "pptx"
            case .doc: return "doc"
            case .rtf: return "rtf"
            case .text: return "txt"
            }
        }

        /// Whether a file of this kind may carry `fileExtension` (empty: the
        /// name has none, so the bytes alone decide).
        func accepts(fileExtension ext: String) -> Bool {
            if ext.isEmpty { return true }
            switch self {
            case .pdf, .docx, .xlsx, .doc, .rtf: return ext == defaultExtension
            case .pptx: return ext == "pptx" || ext == "potx"
            case .text:
                let binary = ["pdf", "docx", "xlsx", "pptx", "potx", "doc", "rtf", "rtfd"]
                return !binary.contains(ext) && !DocumentParser.isImageFile(url: URL(fileURLWithPath: "/name.\(ext)"))
            }
        }

        /// Whether `mime` can name this kind. `application/octet-stream` says
        /// nothing, so it passes; for text, so does an `application/` type
        /// that names no known binary format.
        func accepts(mime: String) -> Bool {
            if mime == "application/octet-stream" { return true }
            return Self.named(by: mime) == self
        }

        private static func named(by mime: String) -> DocumentFormat? {
            switch mime {
            case "application/pdf", "application/x-pdf": return .pdf
            case "application/msword": return .doc
            case "application/rtf", "application/x-rtf", "text/rtf", "text/richtext": return .rtf
            default: break
            }
            if mime.hasPrefix("application/vnd.openxmlformats-officedocument.") {
                if mime.contains(".wordprocessingml.") { return .docx }
                if mime.contains(".spreadsheetml.") { return .xlsx }
                if mime.contains(".presentationml.") { return .pptx }
                return nil
            }
            if mime.hasPrefix("text/") { return .text }
            guard mime.hasPrefix("application/") else { return nil }
            let binary = [
                "zip", "compressed", "tar", "rar", "archive", "msdownload", "executable", "mach-binary", "elf",
                "ms-excel", "ms-powerpoint", "diskimage",
            ]
            return binary.contains(where: mime.contains) ? nil : .text
        }
    }
}
