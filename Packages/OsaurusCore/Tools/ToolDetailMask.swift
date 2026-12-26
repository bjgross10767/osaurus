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
//  `ToolDetailMask.load(agentId:)` gives the mask for an agent's texts, or nil
//  while one of its secrets can't be read: then show no text at all. `cut`
//  masks and shortens, `mask` only masks. Neither belongs on the main thread.
//
//  Texts come from anywhere, so the time grows with their length only: the
//  regular expressions find where a secret begins and match a bounded number
//  of characters; how far a secret goes is read by hand, once.
//
//  A net with holes: a secret with no known format, name or value goes
//  through, and so does one that was encoded, split up or colored.
//

import Foundation
import os

struct ToolDetailMask: Sendable {
    let secrets: [String: String]
    /// Every way a value can be written, longest first.
    private let variants: [(key: String, value: String)]
    /// Values worth looking for when only their beginning or end is there.
    private let cuttable: [(key: String, value: [UInt8])]

    /// Knows no secret by its value.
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
                let once = Self.jsonEscaped(form)
                // JSON in JSON, as in the arguments of a call that posts some.
                for text in once.reduce(into: once, { $0.formUnion(Self.jsonEscaped($1)) }) {
                    variants.insert([key, text])
                }
            }
        }
        self.variants = variants.map { ($0[0], $0[1]) }.sorted { ($0.1.utf8.count, $1.0) > ($1.1.utf8.count, $0.0) }
        cuttable = self.variants.map { ($0.key, Array($0.value.utf8)) }
    }

    /// How far behind a cut the text is still masked.
    static let margin = 16 * 1024

    /// `text` masked, then cut to `limit` UTF-8 bytes; never the other way
    /// round, which could leave part of a secret that nothing recognizes.
    func cut(_ text: String, to limit: Int) -> (text: String, truncated: Bool) {
        let head = ChatsAPI.cappedText(text, to: limit + Self.margin)
        guard head.truncated else {
            let cut = ChatsAPI.cappedText(mask(text), to: limit)
            return (cut.text, cut.truncated)
        }
        // Masking can shorten the text so much that its end stays: without
        // the word that was cut there.
        var end = head.text.utf8.endIndex
        let earliest = head.text.utf8.index(end, offsetBy: -Self.margin / 2)
        var index = end
        while index > earliest {
            index = head.text.utf8.index(before: index)
            if [0x20, 0x09, 0x0A, 0x0D].contains(head.text.utf8[index]) {
                end = index
                break
            }
        }
        return (ChatsAPI.cappedText(mask(String(head.text[..<end])), to: limit).text, true)
    }

    #if DEBUG
        /// Told of every `mask`, and whether it runs on the main thread.
        static let onMaskForTesting = OSAllocatedUnfairLock<(@Sendable (Bool) -> Void)?>(initialState: nil)
    #endif

    func mask(_ text: String) -> String {
        #if DEBUG
            Self.onMaskForTesting.withLock { $0 }?(Thread.isMainThread)
        #endif
        guard !text.isEmpty else { return text }
        let known = maskValues(text)
        // Masking adds none of the hints.
        let bytes = Array(known.utf8)
        var units = Array(known.utf16)
        for rule in Self.rules where rule.isPossible(in: bytes) { rule.apply(to: &units) }
        return String(decoding: units, as: UTF16.self)
    }

    /// Only the secrets, for a text whose formats were masked before.
    func maskValues(_ text: String) -> String {
        guard !text.isEmpty, !variants.isEmpty else { return text }
        var result = text
        // Masking adds none of the values.
        let bytes = Array(text.utf8)
        for (key, value) in variants where Self.mayContain(bytes, value) {
            result = result.replacingOccurrences(of: value, with: "[REDACTED:\(key)]")
        }
        return maskPieces(result)
    }

    /// Many times quicker than `String.contains`. Beyond ASCII the same text
    /// can have other bytes.
    private static func mayContain(_ bytes: [UInt8], _ value: String) -> Bool {
        value.utf8.contains { $0 >= 0x80 }
            || bytes.withUnsafeBytes { all in
                all.baseAddress.map { memmem($0, all.count, value, value.utf8.count) != nil } ?? false
            }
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

    // MARK: - Rules

    private typealias Units = [UInt16]

    /// Some ASCII characters.
    private struct Characters: Sendable {
        private var has = [Bool](repeating: false, count: 128)

        init(_ text: String) { for unit in text.utf16 { has[Int(unit)] = true } }

        static let digits = "0123456789"
        static let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
        static let word = Characters(letters + digits + "_-")

        func contains(_ unit: UInt16) -> Bool { unit < 128 && has[Int(unit)] }

        /// The first index from `index` on that has another character.
        func end(in text: Units, from index: Int) -> Int {
            var index = index
            while index < text.count, contains(text[index]) { index += 1 }
            return index
        }
    }

    private struct Rule: Sendable {
        let kind: String
        /// One of these is in every text it matches. Empty: always tried.
        var hints: [String] = []
        /// The secrets in a text, in order and apart.
        let find: @Sendable (Units) -> [Range<Int>]

        func isPossible(in bytes: [UInt8]) -> Bool {
            hints.isEmpty
                || hints.contains { ToolDetailMask.mayContain(bytes, $0) }
        }

        func apply(to text: inout Units) {
            let found = find(text)
            guard !found.isEmpty else { return }
            let marker = Array("[REDACTED:\(kind)]".utf16)
            var (result, done) = (Units(), 0)
            result.reserveCapacity(text.count)
            for range in found {
                result += text[done ..< range.lowerBound]
                result += marker
                done = range.upperBound
            }
            text = result + text[done...]
        }
    }

    /// A regular expression. Nothing in it repeats without a bound.
    private struct Pattern: @unchecked Sendable {
        private let regex: NSRegularExpression

        init(_ pattern: String) {
            // swift-format-ignore: NeverUseForceTry
            regex = try! NSRegularExpression(pattern: pattern)
        }

        /// The ranges of each match: all of it, then its groups.
        func matches(in text: Units) -> [[Range<Int>?]] {
            let source = text.withUnsafeBufferPointer { all in
                all.baseAddress.map { NSString(characters: $0, length: all.count) } ?? ""
            }
            return regex.matches(in: source as String, range: NSRange(location: 0, length: text.count)).map { match in
                (0 ..< match.numberOfRanges).map { Range(match.range(at: $0)) }
            }
        }
    }

    /// A key begins a word, also right after an escaped line break, a
    /// percent escape or a terminal color.
    private static let start =
        #"(?:(?<![A-Za-z0-9])|(?<=\\[nrtbf])|(?<=%[0-9A-Fa-f]{2})|(?<=\[[0-9;]{0,8}m))"#

    /// Every key begins with `prefix` and goes on with `body`. At the end of
    /// the text any length counts: the rest may have been cut off.
    private static func key(
        _ kind: String,
        _ hints: [String],
        _ prefix: String,
        _ body: String,
        atLeast length: Int,
        accepts: @escaping @Sendable (ArraySlice<UInt16>) -> Bool = { _ in true }
    ) -> Rule {
        let (pattern, body) = (Pattern(start + prefix), Characters(Characters.letters + Characters.digits + body))
        return Rule(kind: kind, hints: hints) { text in
            var (found, done) = ([Range<Int>](), 0)
            for match in pattern.matches(in: text) {
                guard let head = match[0], head.lowerBound >= done else { continue }
                // At most `length` characters are read again.
                let end = body.end(in: text, from: head.upperBound)
                guard end - head.upperBound >= length || end == text.count else { continue }
                // Also when it isn't accepted: then no later part of it is.
                done = end
                if accepts(text[head.upperBound ..< end]) { found.append(head.lowerBound ..< end) }
            }
            return found
        }
    }

    /// The first group of `pattern`, or all it matches.
    private static func whole(_ kind: String, _ hints: [String], _ pattern: String) -> Rule {
        let pattern = Pattern(pattern)
        return Rule(kind: kind, hints: hints) { text in
            pattern.matches(in: text).compactMap { match in match.dropFirst().compactMap { $0 }.first ?? match[0] }
        }
    }

    /// What follows `head`, as long as it is one of `body`.
    private static func after(
        _ kind: String,
        _ hints: [String],
        _ head: String,
        _ body: Characters,
        atLeast length: Int
    ) -> Rule {
        let pattern = Pattern(head)
        return Rule(kind: kind, hints: hints) { text in
            var done = 0
            return pattern.matches(in: text).compactMap { match in
                guard let start = match[0]?.upperBound, start >= done else { return nil }
                done = body.end(in: text, from: start)
                return done - start >= length ? start ..< done : nil
            }
        }
    }

    // MARK: - Private keys

    private static let keyBegin = Pattern(#"-----BEGIN [A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----"#)
    private static let keyEnd = Pattern(#"-----END [A-Z0-9 ]{0,40}PRIVATE KEY(?: BLOCK)?-----"#)
    /// Without one of its two ends, a key is what looks like its body.
    private static let keyBody = Characters(Characters.letters + Characters.digits + "+/=-:,. \t\r\n\\")
    /// A line that is nothing but Base64, as long as in a key file: what an
    /// edit shows of the middle of a key.
    private static let keyLine = Pattern(#"(?m)^[+\-]? {0,6}(?:\d{1,6}\t)?([A-Za-z0-9+/]{60,76}={0,2})$"#)

    private static let privateKey = Rule(kind: "private_key", hints: ["PRIVATE KEY"]) { text in
        let begins = keyBegin.matches(in: text).compactMap { $0[0] }
        let ends = keyEnd.matches(in: text).compactMap { $0[0] }
        var (found, done, nextBegin, nextEnd) = ([Range<Int>](), 0, 0, 0)
        while true {
            while nextBegin < begins.count, begins[nextBegin].lowerBound < done { nextBegin += 1 }
            while nextEnd < ends.count, ends[nextEnd].lowerBound < done { nextEnd += 1 }
            let end = nextEnd < ends.count ? ends[nextEnd] : nil
            if nextBegin < begins.count, begins[nextBegin].lowerBound < end?.lowerBound ?? .max {
                let begin = begins[nextBegin]
                done = end?.upperBound ?? keyBody.end(in: text, from: begin.upperBound)
                found.append(begin.lowerBound ..< done)
            } else if let end {
                var start = end.lowerBound
                while start > done, keyBody.contains(text[start - 1]) { start -= 1 }
                found.append(start ..< end.upperBound)
                done = end.upperBound
            } else {
                return found
            }
        }
    }

    private static let privateKeyLine = Rule(kind: "private_key") { text in
        keyLine.matches(in: text).compactMap { $0[1] }.filter { line in
            // Checksums are hex: one case only.
            text[line].contains { (0x41 ... 0x5A).contains($0) } && text[line].contains { (0x61 ... 0x7A).contains($0) }
        }
    }

    // MARK: - Formats

    /// `eyJ...` and one to four more parts, dots between them; the first part
    /// alone when the text ends there.
    private static let jwtStart = Pattern("\(start)eyJ")
    private static let jwt = Rule(kind: "jwt", hints: ["eyJ"]) { text in
        let dot = UInt16(ascii: ".")
        var (found, done, partEnd) = ([Range<Int>](), 0, 0)
        for match in jwtStart.matches(in: text) {
            guard let head = match[0], head.lowerBound >= done else { continue }
            // One long run can hold many beginnings, all with the same end.
            if head.upperBound > partEnd { partEnd = Characters.word.end(in: text, from: head.upperBound) }
            guard partEnd - head.upperBound >= 4 else { continue }
            var (end, parts) = (partEnd, 0)
            while parts < 4, end < text.count, text[end] == dot {
                let next = Characters.word.end(in: text, from: end + 1)
                guard next > end + 1 else { break }
                (end, parts) = (next, parts + 1)
            }
            if end < text.count, text[end] == dot, parts > 0 || end + 1 == text.count { end += 1 }
            guard parts > 0 || end == text.count else { continue }
            found.append(head.lowerBound ..< end)
            done = end
        }
        return found
    }

    private static let authorization: Rule = {
        let head = Pattern(
            #"(?i)\b(?:x-api-key|x-goog-api-key|api-key|authorization)\\{0,3}["']?\s{0,8}[:=]\s{0,8}\\{0,3}["']?"#
                + #"(?:(?:bearer|basic|token)\s{1,8})?"#
        )
        return Rule(kind: "token") { text in
            var done = 0
            return head.matches(in: text).compactMap { match in
                guard let start = match[0]?.upperBound, start >= done else { return nil }
                var end = start
                while end < text.count, !isSpace(text[end]), !#""'\,;}"#.utf16.contains(text[end]) { end += 1 }
                done = end
                guard end - start >= 6, !"$[(<{".utf16.contains(text[start]) else { return nil }
                let value = String(decoding: text[start ..< end], as: UTF16.self)
                return ["bearer", "basic"].contains(value.lowercased()) ? nil : start ..< end
            }
        }
    }()

    @Sendable private static func hasMoreThanSmallLetters(_ body: ArraySlice<UInt16>) -> Bool {
        body.contains { (0x30 ... 0x39).contains($0) || (0x41 ... 0x5A).contains($0) }
    }

    private static let rules: [Rule] = [
        privateKey, privateKeyLine,
        key("osaurus", ["osk-"], "osk-", "._-", atLeast: 8),
        key("osaurus", ["osh_"], "osh_", "_=-", atLeast: 8),
        key("anthropic", ["sk-ant-"], "sk-ant-", "_-", atLeast: 8),
        // Package names begin like this too; a key has more than small letters.
        key(
            "openai",
            ["sk-"],
            "sk-(?!ant-)(?:proj-|svcacct-|admin-|or-v1-)?",
            "_-",
            atLeast: 20,
            accepts: hasMoreThanSmallLetters
        ),
        key("github", ["ghp_", "gho_", "ghu_", "ghs_", "ghr_"], "gh[pousr]_", "", atLeast: 8),
        key("github", ["github_pat_"], "github_pat_", "_", atLeast: 8),
        key("gitlab", ["glpat-"], "glpat-", "_-", atLeast: 8),
        key("slack", ["xox"], "xox[abeprs]-", "-", atLeast: 8),
        key("slack", ["xapp-"], "xapp-", "-", atLeast: 8),
        after(
            "slack",
            ["hooks.slack.com"],
            #"hooks\.slack\.com/services/"#,
            Characters(Characters.letters + Characters.digits + "/"),
            atLeast: 1
        ),
        key("aws", ["AKIA", "ASIA"], "A[KS]IA", "", atLeast: 8),
        key("google", ["AIza"], "AIza", "_-", atLeast: 20),
        key("google", ["ya29."], #"ya29\."#, "._-", atLeast: 8),
        key("google", ["GOCSPX-"], "GOCSPX-", "_-", atLeast: 8),
        after(
            "google",
            ["private_key_id"],
            #"private_key_id\\{0,3}"\s{0,8}:\s{0,8}\\{0,3}""#,
            Characters("0123456789abcdef"),
            atLeast: 8
        ),
        key(
            "stripe",
            ["k_live_", "k_test_", "whsec_"],
            "(?:(?:sk|rk|pk)_(?:live|test)_|whsec_)",
            "",
            atLeast: 8
        ),
        jwt,
        after(
            "azure",
            ["ccount"],
            "(?i)AccountKey=",
            Characters(Characters.letters + Characters.digits + "+/="),
            atLeast: 8
        ),
        key("vault", ["hvs."], #"hvs\."#, "_-", atLeast: 16),
        key("digitalocean", ["do", "_v1_"], "do[opr]_v1_", "", atLeast: 16),
        key("shopify", ["shp"], "shp(?:at|ca|pa|ss)_", "", atLeast: 16),
        key("square", ["sq0"], "sq0(?:atp|csp)-", "_-", atLeast: 16),
        key("linear", ["lin_api_"], "lin_api_", "", atLeast: 16),
        key("notion", ["ntn_"], "ntn_", "", atLeast: 16),
        key("groq", ["gsk_"], "gsk_", "", atLeast: 16),
        key("replicate", ["r8_"], "r8_", "", atLeast: 16),
        key("tailscale", ["tskey-"], "tskey-", "-", atLeast: 16),
        key("age", ["AGE-SECRET-KEY-"], "AGE-SECRET-KEY-", "", atLeast: 16),
        // Packages have such names too.
        key("pypi", ["pypi-"], "pypi-", "_-", atLeast: 16, accepts: hasMoreThanSmallLetters),
        key("xai", ["xai-"], "xai-", "", atLeast: 16, accepts: hasMoreThanSmallLetters),
        whole("databricks", ["dapi"], "\(start)dapi[0-9a-f]{32}"),
        after(
            "discord",
            ["/api/webhooks/"],
            #"/api/webhooks/\d{5,25}/"#,
            Characters.word,
            atLeast: 16
        ),
        after(
            "azure",
            ["sig="],
            "[?&;]sig=",
            Characters(Characters.letters + Characters.digits + "%+/="),
            atLeast: 16
        ),
        whole("twilio", ["AC", "SK"], "\(start)(?:AC|SK)[0-9a-fA-F]{32}"),
        key("sendgrid", ["SG."], #"SG\."#, "._-", atLeast: 20),
        key("npm", ["npm_"], "npm_", "", atLeast: 20),
        key("huggingface", ["hf_"], "hf_", "", atLeast: 20),
        whole("discord", ["."], #"\#(start)[MN][A-Za-z\d]{23,40}\.[\w\-]{6}\.[\w\-]{8,80}"#),
        key("telegram", [":AA"], #"\d{8,10}:AA"#, "_-", atLeast: 8),
        // The password in `https://name:password@host`, or cut before the `@`.
        whole(
            "password",
            ["://"],
            #"://[^/\s:@"'\\]{0,256}:(?!\[REDACTED)(?:([^/\s@"'\\]{1,512})@|(?!\d{1,5}\z)([^/\s@"'\\]{1,512})\z)"#
        ),
        after(
            "token",
            ["earer", "EARER"],
            #"(?i)\bbearer\s{1,8}(?=[A-Za-z0-9._~+/=-]{16})"#,
            Characters(Characters.letters + Characters.digits + "._~+/=-"),
            atLeast: 16
        ),
        authorization,
        assignment,
        flag,
    ]
}

// MARK: - Values with a name

/// `API_KEY=...`, `"client_secret": "..."`, `spring.datasource.password=...`,
/// `password: ...`, `--token ...`: a name says that its value is a secret.
/// Where a value ends is a guess outside quotes, and rather too late than too
/// early.
extension ToolDetailMask {
    /// A name with one of these always means a secret; one of `weak` only
    /// when the value looks like one: code is full of tokens and keys.
    private static let strong =
        #"passw(?:or)?ds?|passphrase|secret(?!ar)|credentials?|(?<=[_.\-])pass(?![a-z])|(?:(?<![a-z])(?!(?-i:PWD))|(?<=_))pwd(?![a-z])"#
    private static let weak =
        #"token(?!i[sz])|(?:api|private|access|auth|signing|encryption|account|master)[_\- ]?key"#
    /// As in an `.env` file.
    private static let upper =
        #"(?-i:TOKEN|APIKEY|(?<!PRIMARY)(?<!FOREIGN)(?<!UNIQUE)_KEY(?![A-Z]{2})|"#
        + #"(?<![A-Za-z0-9_])(?<!PRIMARY )(?<!FOREIGN )(?<!UNIQUE )KEY(?![A-Z]{2})(?=[A-Z0-9_]{0,40}\s?=))"#
    private static let types =
        #"(?:&?(?:'static )?str|(?:ns)?string|secretstr|optional\[str\]|char ?\*|any)[?!]?"#

    /// Its groups: a strong name, an upper case one, a weak one, the quote
    /// behind the name, what stands between name and value.
    private static let name = Pattern(
        #"(?i)(?:(\#(strong))|(\#(upper))|(\#(weak)))[A-Za-z0-9_.\-]{0,40}(\\{0,3}["'`]\]?)?"#
            + #"([ \t]{0,8}(?::[ \t]{0,4}\#(types)[ \t]{0,4}=|=>|:=|:(?!:)|={1,3})[ \t]{0,8})"#
    )

    private static let assignment = Rule(kind: "secret") { text in
        var (found, done, ends) = ([Range<Int>](), 0, Value.Ends())
        for match in name.matches(in: text) {
            guard let head = match[0], head.lowerBound >= done, let separator = match[5] else { continue }
            var begin = head.lowerBound
            while begin > max(done, head.lowerBound - 64), isNamePart(text[begin - 1]) { begin -= 1 }
            let name = String(decoding: text[begin ..< (match[4] ?? separator).lowerBound], as: UTF16.self)
            let isUpper = !name.contains(where: \.isLowercase)
            var value = Value(isStrong: match[1] != nil || (isUpper && match[2] != nil))
            value.isQuotedName = match[4] != nil
            value.isEnvironment = isUpper && separator.count == 1
            value.beginsLine = !value.isQuotedName && beginsLine(begin, in: text)
            value.isCount = isCount(name)
            value.isKey = match[3].map { text[$0].count > 5 } ?? false
            guard let range = value.range(in: text, from: head.upperBound, ends: &ends) else { continue }
            found.append(range)
            done = range.upperBound
        }
        return found
    }

    private static let flagName = Pattern(
        #"(?i)--[a-z\-]{0,20}(?:password|passwd|passphrase|token|secret|api-key)(?:=|[ \t]{1,4})(?!--)"#
    )
    private static let flag = Rule(kind: "secret", hints: ["--"]) { text in
        var (done, ends) = (0, Value.Ends())
        return flagName.matches(in: text).compactMap { match in
            guard let start = match[0]?.upperBound, start >= done else { return nil }
            guard let range = Value(isStrong: true).range(in: text, from: start, ends: &ends) else { return nil }
            done = range.upperBound
            return range
        }
    }

    private static func isSpace(_ unit: UInt16) -> Bool { unit == 0x20 || (0x09 ... 0x0D).contains(unit) }
    private static func isLineEnd(_ unit: UInt16) -> Bool { unit == 0x0A || unit == 0x0D }
    private static func isQuote(_ unit: UInt16) -> Bool { unit == 0x22 || unit == 0x27 || unit == 0x60 }
    private static func isNamePart(_ unit: UInt16) -> Bool {
        Characters.word.contains(unit) || unit == UInt16(ascii: ".")
    }

    /// Whether the name at `index` is the first word of its line, or of a
    /// text in quotes. A diff's sign, line numbers and `export` don't count.
    private static func beginsLine(_ index: Int, in text: Units) -> Bool {
        let from = max(0, index - 64)
        var before = text[from ..< index]
        if let line = before.lastIndex(where: { isLineEnd($0) || isQuote($0) }) {
            before = before[(line + 1)...]
        } else if from > 0 {
            return false
        }
        return linePrefix.matches(in: Units(before)).first?[0]?.count == before.count
    }
    private static let linePrefix = Pattern(
        #"\A(?:[^\n]{0,60}\\[nr])?(?:[\w./\-]{0,60}:)?(?:\d{1,6}[:\-\t])?[+\-]?\s{0,40}(?:\d{1,6}\t)?(?:- )?(?:(?:export|set|ENV|ARG|let|var|const) )?\z"#
    )

    /// `max_tokens`, `TOKEN_LIMIT`, `maxTokens`: a number behind it is just that.
    private static func isCount(_ name: String) -> Bool { !countWord.matches(in: Units(name.utf16)).isEmpty }
    private static let countWord = Pattern(
        "(?:(?<![A-Za-z])|(?<=[a-z])(?=[A-Z]))(?i:tokens|limit|count|max|min|size|length|len|ttl|expiry|expires|"
            + "expiration|timeout|budget|usage|total|age|seconds|days|rounds|attempts)(?![a-z])"
    )

    /// The value behind a name.
    private struct Value {
        var isStrong: Bool
        /// `"name": value`, as in JSON.
        var isQuotedName = false
        /// `NAME=value`.
        var isEnvironment = false
        var beginsLine = false
        var isCount = false
        /// `api_key`, not only `token`.
        var isKey = false

        /// Where values without quotes ended, for each way to read them: when
        /// one isn't masked, the names in it are looked at too, and most of
        /// their values end there as well.
        struct Ends {
            private var known: [[Bool]: Range<Int>] = [:]

            mutating func end(from start: Int, as way: [Bool], read: () -> Int) -> Int {
                if let known = known[way], known.contains(start) { return known.upperBound }
                let end = read()
                known[way] = start ..< end
                return end
            }
        }

        func range(in text: Units, from start: Int, ends: inout Ends) -> Range<Int>? {
            guard start < text.count else { return nil }
            var first = start
            while first < text.count, first - start < 3, text[first] == 0x5C { first += 1 }
            if first < text.count, isQuote(text[first]) {
                let end = quotedEnd(in: text, from: first + 1, slashes: first - start)
                return check(first + 1 ..< end, in: text, isQuoted: true)
            }
            let end = ends.end(from: start, as: [isStrong, isQuotedName, isEnvironment, beginsLine]) {
                var end = bareEnd(in: text, from: start)
                while end > start, isSpace(text[end - 1]) { end -= 1 }
                return end
            }
            return check(start ..< end, in: text, isQuoted: false)
        }

        /// The end of a text in quotes that began with `slashes` backslashes
        /// before its quote: with one, the text around it is itself in quotes.
        private func quotedEnd(in text: Units, from start: Int, slashes: Int) -> Int {
            let quote = text[start - 1]
            var (index, run, line) = (start, 0, Int?.none)
            while index < text.count {
                let unit = text[index]
                if unit == 0x5C {
                    run += 1
                } else {
                    if unit == quote, run % (2 * slashes + 2) != 2 * slashes + 1 {
                        let next = index + 1
                        // `''` in the text is one quote in YAML and SQL.
                        let isDoubled = slashes == 0 && index > start && next < text.count && text[next] == quote
                        if isDoubled {
                            index += 1
                        } else if line == nil || next == text.count || isSpace(text[next])
                            || ",;)}]".utf16.contains(text[next])
                        {
                            return index - min(run, slashes)
                        } else {
                            return line ?? index
                        }
                    } else if isLineEnd(unit) {
                        line = line ?? index
                    }
                    run = 0
                }
                if let line, index - line > 2048 { return line }
                index += 1
            }
            return line ?? text.count
        }

        /// The end of a value without quotes: a space, or the end of the line
        /// where the line is `name: value` or `name = value`.
        private func bareEnd(in text: Units, from start: Int) -> Int {
            let isLine = beginsLine && isStrong && !isEnvironment
            var (index, run) = (start, 0)
            while index < text.count {
                let unit = text[index]
                let next = index + 1 < text.count ? text[index + 1] : 0x20
                let nextIsWord = Characters.word.contains(next) || next >= 128
                if isLineEnd(unit) || (isSpace(unit) && !isLine) { return index }
                if isQuote(unit), !nextIsWord { return index - (run % 2) }
                if unit == 0x5C {
                    // An escaped line break or tab ends it as a real one does.
                    if run % 2 == 0, "nrt".utf16.contains(next) { return index }
                    run += 1
                } else {
                    run = 0
                    if isQuotedName, ",}]".utf16.contains(unit) { return index }
                    if !beginsLine, endsHere(unit, next: next, at: index, in: text) { return index }
                }
                index += 1
            }
            return index
        }

        /// In the middle of a line `,`, `;`, `&`, `|` and `)` belong to the
        /// value unless what follows looks like the next thing.
        private func endsHere(_ unit: UInt16, next: UInt16, at index: Int, in text: Units) -> Bool {
            switch unit {
            case UInt16(ascii: ")"): return !Characters.word.contains(next)
            case UInt16(ascii: ","), UInt16(ascii: ";"), UInt16(ascii: "&"), UInt16(ascii: "|"):
                if isSpace(next) || next == unit || isQuote(next) || next == 0x5C { return true }
                // `&user=`, `;Server=`.
                var end = index + 1
                while end < min(text.count, index + 40), isNamePart(text[end]) || text[end] == 0x20 { end += 1 }
                return end > index + 1 && end < text.count && text[end] == UInt16(ascii: "=")
            default: return false
            }
        }

        private static let marker = Array("[REDACTED:".utf16)

        private static func isMarker(at index: Int, in text: Units) -> Bool {
            text[index...].starts(with: marker)
        }

        private func check(_ range: Range<Int>, in text: Units, isQuoted: Bool) -> Range<Int>? {
            guard range.count >= 4 else { return nil }
            if Self.isMarker(at: range.lowerBound, in: text) {
                // Masked already, unless more is stuck to it.
                // A name can have a space.
                let rest = text[range.lowerBound ..< min(text.count, range.lowerBound + 200)]
                guard let close = rest.firstIndex(of: UInt16(ascii: "]")) else { return nil }
                let next = close + 1
                guard next < text.count, Characters.word.contains(text[next]) else { return nil }
                return next < range.upperBound ? range : nil
            }
            let value = text[range]
            if isCount, value.allSatisfy({ (0x30 ... 0x39).contains($0) || "_.,;kKmM".utf16.contains($0) }) {
                return nil
            }
            // What matters is at the beginning; a value can be very long.
            let head = Units(value.prefix(200))
            if head[0] == UInt16(ascii: "$"), value.count <= 200, !variable.matches(in: head).isEmpty { return nil }
            if isQuoted { return range }
            let beginsWithBracket = Self.brackets[head[0]] != nil
            if beginsWithBracket || !isEnvironment, !type.matches(in: head).isEmpty || isCode(head) { return nil }
            if isStrong { return range }
            let hasDigit = head.contains { (0x30 ... 0x39).contains($0) }
            return value.count >= 8 && (hasDigit || value.count > head.count) || value.count >= 16 && isKey
                ? range : nil
        }

        private static let brackets: [UInt16: UInt16] = [0x28: 0x29, 0x5B: 0x5D, 0x7B: 0x7D, 0x3C: 0x3E]

        /// A list, a placeholder, a call or an index. Passwords have brackets
        /// too: behind a strong name, only when they close, and without a
        /// digit before them.
        private func isCode(_ head: Units) -> Bool {
            if let close = Self.brackets[head[0]] {
                return !isStrong || head.last { !",;".utf16.contains($0) } == close
            }
            guard let call = call.matches(in: head).first?[0] else { return false }
            guard isStrong else { return true }
            return !head[call].contains { (0x30 ... 0x39).contains($0) }
                && head[call.upperBound...].contains(Self.brackets[head[call.upperBound - 1]] ?? 0)
        }
    }

    /// A variable or a command, nothing else.
    private static let variable = Pattern(#"\A\$(?:[A-Za-z_][A-Za-z0-9_]{0,199}|\{[^}]{0,197}\}|\(.{0,198})\z"#)
    /// A type, nothing or a member.
    private static let type = Pattern(
        #"(?i)\A(?:(?:string|str|nsstring|secretstr|char|varchar|text|null|none|nil|undefined|true|false|bool|boolean|int|"#
            + #"integer|number|float|any|object)[?!]?[ \t]{0,8}(?:[,;)=|}/#&\]>\[]|\z)|(?:self|this)\.)"#
    )
    private static let call = Pattern(#"(?i)\A(?:(?:await|try|new) )?[a-z_][a-z0-9_.?!]{0,80}[(\[]"#)
}

extension UInt16 {
    fileprivate init(ascii scalar: Unicode.Scalar) { self = UInt16(scalar.value) }
}
