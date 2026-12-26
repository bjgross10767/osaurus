// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

/// Made up keys, put together here so that no scanner takes them for real.
enum FakeKeys {
    static let github = "ghp_" + "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8"
    static let anthropic = "sk-ant-" + "api03-abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJ"
    static let aws = "AKIA" + "Q3EGRWXYZ7ABCD2K"
    static let body = (0 ..< 6).map { "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7VJTUt9Us8cK\($0)" }
    static let pem =
        (["-----BEGIN " + "PRIVATE KEY-----"] + body + ["-----END " + "PRIVATE KEY-----"]).joined(separator: "\n")
}

@Suite("Parity tool mask")
struct ParityToolMaskTests {
    private let plain = ToolDetailMask.none
    private let own = ToolDetailMask(secrets: ["DB": "correct-horse/battery\"9"])

    @Test func findsWhatTheAppsOwnPresetsFind() {
        // Not a secret by itself: network and wallet addresses, ids.
        for preset in PrivacyRulePresets.global where preset.kind == .secret {
            let masked = plain.mask("before \(preset.sample) after")
            #expect(masked.contains("[REDACTED:"), "\(preset.id): \(masked)")
            // Behind the first line of a private key, words look like its body.
            let isWhole = masked.hasSuffix(" after") || preset.id == "pemPrivateKey"
            #expect(masked.hasPrefix("before ") && isWhole, "\(preset.id): \(masked)")
            #expect(plain.mask(masked) == masked, "\(preset.id) is masked once")
        }
    }

    @Test(arguments: [
        #"curl -H "Authorization: Bearer $K" x"#, #"{\"a\":\"line\\n$K\\n\"}"#, "\u{1b}[31m$K\u{1b}[0m", "a%3D$K",
        "+const k = '$K'", "https://x.example/?k=$K&b=1", "$K",
    ])
    func findsAKeyWhereverItStands(_ frame: String) {
        for key in [FakeKeys.github, FakeKeys.anthropic, FakeKeys.aws] {
            let masked = plain.mask(frame.replacingOccurrences(of: "$K", with: key))
            #expect(!masked.contains(key.suffix(8)) && masked.contains("[REDACTED:"), "\(masked)")
        }
    }

    @Test(arguments: [
        "DB_PASSWORD=hunter2hunter", "export API_TOKEN='two words here'", #"{"password":"hunter2hunter"}"#,
        #"\"client_secret\": \"hunter2hunter\""#, "password: hunter2hunter", "tool --password hunter2hunter",
        "postgres://me:hunter2hunter@db/x", "aws_secret_access_key = hunter2hunter/hunter2hunter",
    ])
    func findsWhatANameGivesAway(_ text: String) {
        let masked = plain.mask(text)
        #expect(!masked.contains("hunter2") && !masked.contains("words"), "\(masked)")
        #expect(plain.mask(masked) == masked)
    }

    @Test func leavesOrdinaryTextAlone() {
        for text in [
            "let token = makeToken()", "API_KEY=$(cat key)", "TOKEN=$OTHER_TOKEN",
            "task-list-with-a-very-long-kebab-name",
            "http://127.0.0.1:1337/chats/a@b", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            "commit 2f21663bdeadbeef2f21663bdeadbeef2f21663b", "the bearer of good news", "\u{1F9A5} text\r\n\ttabs",
        ] {
            #expect(plain.mask(text) == text)
        }
    }

    @Test func findsAValueHoweverItIsWritten() throws {
        let value = "correct-horse/battery\"9"
        let json = String(decoding: try JSONSerialization.data(withJSONObject: ["k": value]), as: UTF8.self)
        for text in ["a \(value) b", json, #"{"k":"correct-horse/battery\"9"}"#] {
            let masked = own.mask(text)
            #expect(masked.contains("[REDACTED:DB]") && !masked.contains("horse"), "\(masked)")
        }
        let lines = ToolDetailMask(secrets: ["K": "first-line-of-a-secret\nsecond-line-of-a-secret"])
        #expect(lines.mask("12: second-line-of-a-secret") == "12: [REDACTED:K]")
    }

    /// Whoever cut it: a cap here, or the tool before.
    @Test func findsAKeyThatWasCut() {
        for key in [FakeKeys.github, FakeKeys.anthropic, FakeKeys.aws] {
            for length in 9 ..< key.count {
                let masked = plain.mask("x " + key.prefix(length))
                #expect(masked.hasPrefix("x [REDACTED:"), "\(length): \(masked)")
            }
        }
        let value = "correct-horse/battery\"9"
        for length in ToolDetailMask.minimumPiece ..< value.count {
            #expect(own.mask("x " + value.prefix(length)) == "x [REDACTED:DB]", "\(length)")
            #expect(own.mask(value.suffix(length) + " x") == "[REDACTED:DB] x", "\(length)")
        }
    }

    @Test func aCapNeverLeavesPartOfASecret() {
        for secret in [FakeKeys.github, "correct-horse/battery\"9"] {
            for before in 0 ... 60 {
                let text = String(repeating: "x", count: before) + " " + secret + " tail"
                let cut = own.cut(text, to: 48)
                #expect(cut.text.utf8.count <= 48)
                #expect(!cut.text.contains(secret.prefix(5)), "\(before): \(cut.text)")
            }
        }
    }

    @Test func masksWholePrivateKeysAndTheirPieces() {
        let lines = FakeKeys.pem.components(separatedBy: "\n")
        let escaped = FakeKeys.pem.replacingOccurrences(of: "\n", with: "\\n")
        let texts = [
            FakeKeys.pem, #"{"private_key":"\#(escaped)"}"#, lines.dropLast(2).joined(separator: "\n"),
            lines.dropFirst(2).joined(separator: "\n"), lines[2 ... 4].map { "+\($0)" }.joined(separator: "\n"),
            lines[2 ... 4].map { "     3\t\($0)" }.joined(separator: "\n"),
        ]
        for text in texts {
            let masked = plain.mask("start (\n\(text)\n) end")
            #expect(!masked.contains("MIIEvQ"), "\(masked)")
            #expect(masked.hasPrefix("start (") && masked.hasSuffix(") end"), "\(masked)")
        }
        let two = plain.mask("\(FakeKeys.pem)\nbetween!\n\(FakeKeys.pem)\n" + lines.suffix(2).joined(separator: "\n"))
        #expect(two.contains("between!") && !two.contains("MIIEvQ"))
    }

    /// Long runs without a break are where patterns get slow.
    @Test func isQuickOnLongText() {
        let clock = ContinuousClock()
        for unit in ["a", "a-", "eyJ", "://", "KEY_", "password", "sk-", "0", "=", "\\n", "M9"] {
            let text = String(repeating: unit, count: 256 * 1024 / unit.count)
            let time = clock.measure { _ = own.mask(text) }
            #expect(time < .seconds(5), "\(unit): \(time)")
        }
    }
}
