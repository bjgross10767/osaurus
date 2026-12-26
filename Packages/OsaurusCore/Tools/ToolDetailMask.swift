//
//  ToolDetailMask.swift
//  osaurus
//
//  Masks the agent's stored secrets in what a tool was given and gave back,
//  and in an export, before it goes to the owner's phone. `SecretScrubber`
//  looks for a value as it is; here one that stands in JSON, was cut off, or
//  is shown line by line counts as well.
//
//  A net with holes: a secret that isn't stored goes through, and so does one
//  that was encoded, split up or colored.
//

import Foundation

struct ToolDetailMask: Sendable {
    /// Every way a value can be written, longest first.
    private let variants: [(key: String, value: String)]
    /// Values worth looking for when only their beginning or end is there.
    private let cuttable: [(key: String, value: [UInt8])]

    static let none = ToolDetailMask(secrets: [:])

    /// The shortest piece of a value that is recognized.
    static let minimumPiece = SecretScrubber.minimumValueLength

    init(secrets: [String: String]) {
        var variants: Set<[String]> = []
        for (key, value) in secrets where value.count >= SecretScrubber.minimumValueLength {
            var forms = [value]
            // `cat` and `grep` show a value of several lines line by line.
            let lines = value.split(whereSeparator: \.isNewline).map(String.init)
            if lines.count > 1 { forms += lines.filter { $0.count >= 16 } }
            for form in forms {
                let once = Self.jsonEscaped(form)
                // JSON in JSON, as in the arguments of a call that posts some.
                for text in once.reduce(into: once, { $0.formUnion(Self.jsonEscaped($1)) }) {
                    variants.insert([key, text])
                }
            }
        }
        self.variants = variants.map { ($0[0], $0[1]) }.sorted { ($0.1.utf8.count, $1.0) > ($1.1.utf8.count, $0.0) }
        cuttable = secrets.filter { $0.value.utf8.count > Self.minimumPiece }.map { ($0.key, Array($0.value.utf8)) }
            .sorted { $0.1.count > $1.1.count }
    }

    func mask(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        for (key, value) in variants where result.contains(value) {
            result = result.replacingOccurrences(of: value, with: "[REDACTED:\(key)]")
        }
        return maskPieces(result)
    }

    /// A value the text ends in the middle of, or begins in the middle of.
    private func maskPieces(_ text: String) -> String {
        guard !cuttable.isEmpty else { return text }
        var bytes = Array(text.utf8)
        var changed = false
        for (key, value) in cuttable {
            let marker = Array("[REDACTED:\(key)]".utf8)
            let longest = min(value.count - 1, bytes.count)
            guard longest >= Self.minimumPiece else { continue }
            let lengths = stride(from: longest, through: Self.minimumPiece, by: -1)
            if let length = lengths.first(where: { bytes.suffix($0).elementsEqual(value.prefix($0)) }) {
                bytes.replaceSubrange((bytes.count - length)..., with: marker)
                changed = true
            } else if let length = lengths.first(where: { bytes.prefix($0).elementsEqual(value.suffix($0)) }) {
                bytes.replaceSubrange(..<length, with: marker)
                changed = true
            }
        }
        return changed ? String(decoding: bytes, as: UTF8.self) : text
    }

    /// `text` and how it reads inside a JSON string. Writers differ on `/`
    /// (Foundation), `<>&` (Go) and what is beyond ASCII (Python).
    private static func jsonEscaped(_ text: String) -> Set<String> {
        let options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .withoutEscapingSlashes]
        guard let data = try? JSONSerialization.data(withJSONObject: text, options: options) else { return [text] }
        var forms: Set = [String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())]
        func unicode(_ scalar: Unicode.Scalar) -> String {
            String(scalar).utf16.map { String(format: "\\u%04x", $0) }.joined()
        }
        forms.formUnion(forms.map { $0.replacingOccurrences(of: "/", with: "\\/") })
        for differs: (Unicode.Scalar) -> Bool in [{ "<>&".unicodeScalars.contains($0) }, { !$0.isASCII }] {
            forms.formUnion(forms.map { $0.unicodeScalars.map { differs($0) ? unicode($0) : String($0) }.joined() })
        }
        return forms.union([text])
    }
}
