//
//  ToolDetailMask.swift
//  osaurus
//
//  Masks secrets in what a tool was given and gave back, before it is saved
//  or sent to the owner's phone: the agent's own secrets by value
//  (`SecretScrubber`), then keys of well-known formats and values assigned to
//  names like `API_KEY`. `PrivacyRulePresets` has the formats too, but finds
//  only whole keys; here one that was cut, or stands in escaped JSON, counts
//  as well.
//
//  A net with holes: a secret with no known format, name or value goes
//  through, and so does one that was encoded, split up or colored.
//

import Foundation

struct ToolDetailMask: Sendable {
    private let secrets: [String: String]
    /// Other ways a value can be written, longest first.
    private let variants: [(key: String, value: String)]
    /// Values worth looking for when only their beginning or end is there.
    private let cuttable: [(key: String, value: [UInt8])]

    static let none = ToolDetailMask(secrets: [:])

    /// The shortest piece of a value that is recognized.
    static let minimumPiece = SecretScrubber.minimumValueLength

    init(secrets: [String: String]) {
        self.secrets = secrets
        var variants: Set<[String]> = []
        for (key, value) in secrets where value.count >= SecretScrubber.minimumValueLength {
            var forms = [value]
            // `cat` and `grep` show a value of several lines line by line.
            let lines = value.split(whereSeparator: \.isNewline).map(String.init)
            if lines.count > 1 { forms += lines.filter { $0.count >= 16 } }
            for form in forms {
                let escaped = Self.jsonEscaped(form)
                for text in [form, escaped, escaped.replacingOccurrences(of: "/", with: "\\/")] where text != value {
                    variants.insert([key, text])
                }
            }
        }
        self.variants = variants.map { ($0[0], $0[1]) }.sorted { $0.1.count > $1.1.count }
        cuttable = secrets.filter { $0.value.utf8.count > Self.minimumPiece }.map { ($0.key, Array($0.value.utf8)) }
            .sorted { $0.1.count > $1.1.count }
    }

    func hasSameSecrets(as other: [String: String]) -> Bool { secrets == other }

    /// `text` masked, then cut to `limit` UTF-8 bytes; never the other way
    /// round, which could leave part of a secret that nothing recognizes.
    func cut(_ text: String, to limit: Int) -> (text: String, truncated: Bool) {
        // What is far behind the cut needs no masking.
        let head = ChatsAPI.cappedText(text, to: limit * 4)
        let cut = ChatsAPI.cappedText(mask(head.text), to: limit)
        return (cut.text, cut.truncated || head.truncated)
    }

    func mask(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = Self.maskPrivateKeys(maskValues(text))
        // Masking adds none of the hints.
        let bytes = Array(result.utf8)
        for rule in Self.rules where rule.isPossible(in: bytes) { result = rule.apply(to: result) }
        return result
    }

    /// Only the secrets, for a text whose formats were masked before.
    func maskValues(_ text: String) -> String {
        var result = SecretScrubber.scrub(text, secrets: secrets)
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

    private static func jsonEscaped(_ text: String) -> String {
        let options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .withoutEscapingSlashes]
        guard let data = try? JSONSerialization.data(withJSONObject: text, options: options) else { return text }
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    // MARK: - Private keys

    private static let keyBegin = regex(#"-----BEGIN [A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----"#)
    private static let keyEnd = regex(#"-----END [A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----"#)
    /// A line that is nothing but Base64, as long as in a key file: what an
    /// edit shows of the middle of a key.
    private static let keyLine = regex(#"(?m)^[+\-]? {0,6}(?:\d{1,6}\t)?([A-Za-z0-9+/]{60,76}={0,2})$"#)
    /// Without one of its two ends, a key is what looks like its body.
    private static let keyBody = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=-:,. \t\r\n\\".utf16
    )

    private static func maskPrivateKeys(_ text: String) -> String {
        var result = text
        if text.contains("PRIVATE KEY") {
            let source = text as NSString
            let ends = keyEnd.matches(in: text, range: NSRange(location: 0, length: source.length)).map(\.range)
            var ranges: [NSRange] = []
            var covered = 0
            for begin in keyBegin.matches(in: text, range: NSRange(location: 0, length: source.length)).map(\.range)
            where begin.location >= covered {
                var stop: Int
                if let end = ends.first(where: { $0.location >= begin.upperBound }) {
                    stop = end.upperBound
                } else {
                    stop = begin.upperBound
                    while stop < source.length, keyBody.contains(source.character(at: stop)) { stop += 1 }
                }
                ranges.append(NSRange(location: begin.location, length: stop - begin.location))
                covered = stop
            }
            for end in ends where !ranges.contains(where: { $0.contains(end.location) }) {
                var start = end.location
                // Not into what is masked already.
                let before = ranges.map(\.upperBound).filter { $0 <= start }.max() ?? 0
                while start > before, keyBody.contains(source.character(at: start - 1)) { start -= 1 }
                ranges.append(NSRange(location: start, length: end.upperBound - start))
            }
            let masked = NSMutableString(string: text)
            for range in ranges.sorted(by: { $0.location > $1.location }) {
                masked.replaceCharacters(in: range, with: "[REDACTED:private_key]")
            }
            result = masked as String
        }
        return Rule(kind: "private_key", regex: keyLine, hints: []) { line in
            // Checksums are hex: one case only.
            line.contains(where: \.isUppercase) && line.contains(where: \.isLowercase)
        }.apply(to: result)
    }

    // MARK: - Formats

    private struct Rule: @unchecked Sendable {
        let kind: String
        /// Its groups are the secret, or all of it when it has none.
        let regex: NSRegularExpression
        /// One of these is in every text it matches. Empty: always tried.
        let hints: [String]
        var accepts: (@Sendable (String) -> Bool)?

        func isPossible(in bytes: [UInt8]) -> Bool {
            hints.isEmpty
                || bytes.withUnsafeBytes { all in
                    guard let start = all.baseAddress else { return false }
                    return hints.contains { memmem(start, all.count, $0, $0.utf8.count) != nil }
                }
        }

        func apply(to text: String) -> String {
            let source = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: source.length))
            guard !matches.isEmpty else { return text }
            let result = NSMutableString(string: text)
            for match in matches.reversed() {
                let groups = (1 ..< max(match.numberOfRanges, 1)).map(match.range(at:))
                let range = groups.first { $0.location != NSNotFound } ?? match.range
                if let accepts, !accepts(source.substring(with: range)) { continue }
                result.replaceCharacters(in: range, with: "[REDACTED:\(kind)]")
            }
            return result as String
        }
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // swift-format-ignore: NeverUseForceTry
        try! NSRegularExpression(pattern: pattern)
    }

    /// A key begins a word, also right after an escaped line break, a
    /// percent escape or a terminal color.
    private static let start =
        #"(?:(?<![A-Za-z0-9])|(?<=\\[nrtbf])|(?<=%[0-9A-Fa-f]{2})|(?<=\[[0-9;]{0,8}m))"#

    /// The value after `=` or `:`, in quotes (escaped ones too) or not. Not a
    /// variable, a call or something masked already.
    private static let quoted = #"\\?"(?!\$|\[REDACTED)([^"\\\r\n]{4,})|\\?'(?!\$|\[REDACTED)([^'\\\r\n]{4,})"#
    private static let bare = #"([^\s"'\\$(<\[{][^\s"'\\;&|,)]{3,})"#

    private static let rules: [Rule] = {
        /// Every key begins with one of `prefixes`, plain text. At the end
        /// of the text any length counts: the rest may have been cut off.
        func key(_ kind: String, _ prefixes: [String], _ prefix: String, _ body: String, atLeast length: Int) -> Rule {
            let pattern = "\(start)\(prefix)(?:\(body){\(length),}|\(body)*\\z)"
            return Rule(kind: kind, regex: regex(pattern), hints: prefixes)
        }
        func rule(_ kind: String, _ hints: [String], _ pattern: String) -> Rule {
            Rule(kind: kind, regex: regex(pattern), hints: hints)
        }
        let word = "[A-Za-z0-9_-]"
        return [
            key("osaurus", ["osk-"], "osk-", "[A-Za-z0-9._-]", atLeast: 8),
            key("osaurus", ["osh_"], "osh_", "[A-Za-z0-9_=-]", atLeast: 8),
            key("anthropic", ["sk-ant-"], "sk-ant-", word, atLeast: 8),
            key("openai", ["sk-"], "sk-(?!ant-)(?:proj-|svcacct-|admin-|or-v1-)?", word, atLeast: 20),
            key("github", ["ghp_", "gho_", "ghu_", "ghs_", "ghr_"], "gh[pousr]_", "[A-Za-z0-9]", atLeast: 8),
            key("github", ["github_pat_"], "github_pat_", "[A-Za-z0-9_]", atLeast: 8),
            key("gitlab", ["glpat-"], "glpat-", word, atLeast: 8),
            key("slack", ["xox"], "xox[abeprs]-", "[A-Za-z0-9-]", atLeast: 8),
            key("slack", ["xapp-"], "xapp-", "[A-Za-z0-9-]", atLeast: 8),
            rule("slack", ["hooks.slack.com"], #"hooks\.slack\.com/services/([A-Za-z0-9/]+)"#),
            key("aws", ["AKIA", "ASIA"], "A[KS]IA", "[0-9A-Z]", atLeast: 8),
            key("google", ["AIza"], "AIza", word, atLeast: 20),
            key("google", ["ya29."], #"ya29\."#, "[A-Za-z0-9._-]", atLeast: 8),
            key("google", ["GOCSPX-"], "GOCSPX-", word, atLeast: 8),
            rule("google", ["private_key_id"], #"private_key_id\\?"\s*:\s*\\?"([0-9a-f]{8,})"#),
            key(
                "stripe",
                ["k_live_", "k_test_", "whsec_"],
                "(?:(?:sk|rk|pk)_(?:live|test)_|whsec_)",
                "[A-Za-z0-9]",
                atLeast: 8
            ),
            rule("jwt", ["eyJ"], #"\#(start)eyJ[A-Za-z0-9_-]{4,}(?:(?:\.[A-Za-z0-9_-]+){1,4}\.?|\.?\z)"#),
            rule("azure", ["ccount"], #"(?i)AccountKey=([A-Za-z0-9+/]{8,}={0,2})"#),
            rule("twilio", ["AC", "SK"], #"\#(start)(?:AC|SK)[0-9a-fA-F]{32}"#),
            key("sendgrid", ["SG."], #"SG\."#, "[A-Za-z0-9._-]", atLeast: 20),
            key("npm", ["npm_"], "npm_", "[A-Za-z0-9]", atLeast: 20),
            key("huggingface", ["hf_"], "hf_", "[A-Za-z0-9]", atLeast: 20),
            rule("discord", ["."], #"\#(start)[MN][A-Za-z\d]{23,}\.[\w\-]{6}\.[\w\-]{8,}"#),
            rule("telegram", [":AA"], #"\#(start)\d{8,10}:AA[A-Za-z0-9_\-]{8,}"#),
            // The password in `https://name:password@host`.
            rule("password", ["://"], #"://[^/\s:@"'\\]{0,256}:(?!\[REDACTED)([^/\s@"'\\]{1,512})@"#),
            rule("token", ["earer"], #"(?i)\bbearer\s+([A-Za-z0-9._~+/=-]{16,})"#),
            rule(
                "token",
                [],
                #"(?i)\b(?:x-api-key|x-goog-api-key|api-key|authorization)\\?["']?\s*[:=]\s*\\?["']?"#
                    + #"(?:(?:bearer|basic|token)\s+)?(?!(?:bearer|basic|token)\b)([^\s"'\\,;}\[$(<{][^\s"'\\,;}]{5,})"#
            ),
            // `API_KEY=...`, as in an `.env` file.
            rule(
                "secret",
                ["="],
                #"(?:PASSWORD|PASSWD|PASSPHRASE|SECRET|TOKEN|CREDENTIALS?|\bKEY|_KEY|APIKEY|_PASS|_PWD)"#
                    + #"[A-Z0-9_]{0,40}\s?=\s?(?:\#(quoted)|\#(bare))"#
            ),
            // `"client_secret": "..."`, `password = '...'`.
            rule(
                "secret",
                [],
                #"(?i)(?:password|passwd|passphrase|secret|token|api[_-]?key|private[_-]?key|access[_-]?key)"#
                    + #"[A-Za-z0-9_-]{0,40}\\?["']?\s{0,8}[:=]\s{0,8}(?:\#(quoted))"#
            ),
            rule(
                "secret",
                [],
                #"(?i)(?<![A-Za-z0-9])(?:api[_\- ]?key|api[_\- ]?secret|secret[_\- ]?key|secret[_\- ]?access[_\- ]?key|"#
                    + #"(?:access|auth|refresh|id)[_\- ]?token|client[_\- ]?secret)\s{0,8}[:=]\s{0,8}"#
                    + #"([A-Za-z0-9_\-.+/=]{16,})"#
            ),
            rule(
                "secret",
                [],
                #"(?i)(?:--(?:password|passwd|passphrase|token|secret|api-key)(?:=|\s{1,4})|\bpassw(?:or)?d:\s{0,4})"#
                    + #"(?!string\b|str\b|null\b|none\b|nil\b|true\b|false\b|--)(?:\#(quoted)|\#(bare))"#
            ),
        ]
    }()
}
