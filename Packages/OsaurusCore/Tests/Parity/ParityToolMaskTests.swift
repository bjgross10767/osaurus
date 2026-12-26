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
        // Up to the real end of the value.
        #"PASSWORD="abcd\"hunter2-rest-of-secret""#, "PASSWORD=p@ss,hunter2-longtail", "DB_PASSWORD=abcd&hunter2-rest",
        "DB_PASSWORD=abcd&amp;hunter2-rest;hunter2", #"{"password":"abc\"def-hunter2"}"#,
        #"{\"password\":\"abc\\\"def-hunter2\",\"user\":\"bob\"}"#, "password: 'it''s hunter2'",
        "password: \"abcd\nhunter2\"\nnext", #"PASSWORD=ab\"cd-hunter2"#, "PASSWORD=[REDACTED:DB]hunter2",
        "Server=db;Password=ab,hunter2;Uid=bob", "postgres://me:hunter2",
        // Small letters, dots, YAML and `.properties`.
        "password=hunter2hunter", "db_password=hunter2hunter", "db_password: hunter2hunter",
        "spring.datasource.password=hunter2;hunter2", "token: hunter2hunter1234", "secret_key_base: some hunter2",
        "+  password: some hunter2", "12:db_password = some hunter2", #"{"password":12345678,"a":"b"}"#,
        "ACCESS_TOKEN: hunter2", #"password: str = "hunter2hunter""#,
        // Brackets that are no code.
        "password: Xy7(kQ2]hunter2", "password: Tr0ub4dor[3]hunter2", "db.password=Ab9(hunter2", "password: (hunter2",
        #"os.environ["TOKEN"] = "hunter2""#,
    ])
    func findsWhatANameGivesAway(_ text: String) {
        let masked = plain.mask(text)
        #expect(!masked.contains("hunter2") && !masked.contains("words") && !masked.contains("1234"), "\(masked)")
        #expect(masked.contains("[REDACTED:"))
        #expect(plain.mask(masked) == masked)
    }

    @Test func leavesOrdinaryTextAlone() {
        for text in [
            "let token = makeToken()", "API_KEY=$(cat key)", "TOKEN=$OTHER_TOKEN",
            "task-list-with-a-very-long-kebab-name",
            "http://127.0.0.1:1337/chats/a@b", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            #""max_tokens": "4096""#, #"let tokenizer = "cl100k_base""#, "const TOKEN_LIMIT = 100000", "tokens: 4096",
            "PRIMARY KEY = users_pk", "sk-learn-is-a-long-package-name", "pip install sk-learn", "monkey: banana",
            "password = getPassword(user)", "password = config[name]", "PASSWORD=<your-password>", "password: [a, b],",
            "pip install pypi-server", "func login(password: String, user: User)", "password: str = None",
            "password = self.password",
            "KEYBOARD=qwerty", "PWD=/Users/bob/dev", "secretary: bob smith", "http://localhost:8080",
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

    /// Also as it stands in JSON, and with a name that has a space.
    @Test func findsAnEscapedValueThatWasCut() {
        let mask = ToolDetailMask(secrets: ["K (shared)": #"ab"cd"efghijkl"#])
        #expect(mask.mask(#"{"a":"ab\"cd\"efg"#) == #"{"a":"[REDACTED:K (shared)]"#)
        let named = mask.mask(#"PASSWORD=ab"cd"efghijkl"#)
        #expect(named == "PASSWORD=[REDACTED:K (shared)]" && mask.mask(named) == named)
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

    @Test func findsMoreVendorsKeys() {
        let body = "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6"
        for prefix in [
            "hvs.", "dop_v1_", "pypi-", "shpat_", "sq0atp-", "lin_api_", "ntn_", "xai-", "gsk_", "r8_", "tskey-auth-",
            "AGE-SECRET-KEY-1", "https://discord.com/api/webhooks/123456789012/", "https://x.example/c?sv=1&sig=",
            "https://user:x@y/ ghp_",
        ] {
            let masked = plain.mask("a \(prefix)\(body) b")
            #expect(!masked.contains(body.prefix(6)) && masked.hasSuffix("] b"), "\(masked)")
        }
        #expect(plain.mask("dapi" + String(repeating: "0a", count: 16)) == "[REDACTED:databricks]")
    }

    /// What follows a value stays readable.
    @Test func aMaskedValueEndsWhereTheNextThingBegins() {
        for (text, expected) in [
            ("https://x/?token=abcdef123456&user=bob", "https://x/?token=$&user=bob"),
            ("Server=db;Password=abcdef;Uid=bob", "Server=db;Password=$;Uid=bob"),
            ("f(password=abcdefgh, user=bob)", "f(password=$, user=bob)"),
            ("export API_TOKEN=abc123 && ./run --fast", "export API_TOKEN=$ && ./run --fast"),
            (#"{"a":"DB_PASSWORD=hunt\nUSER=bob"}"#, #"{"a":"DB_PASSWORD=$\nUSER=bob"}"#),
            (#"{"password":12345678,"user":"bob"}"#, #"{"password":$,"user":"bob"}"#),
        ] {
            #expect(plain.mask(text) == expected.replacingOccurrences(of: "$", with: "[REDACTED:secret]"))
        }
    }

    /// A pattern that gave up on a run would miss what follows.
    @Test func aLongRunHidesNothingBehindIt() {
        for unit in ["sk-", "-eyJ", "password=\"\\\"", "KEY_", "osk-a", "a"] {
            let run = String(repeating: unit, count: 512 * 1024 / unit.utf8.count)
            #expect(
                plain.mask("\(run)\n\(FakeKeys.github) DB_PASSWORD=hunter2").contains("hunter2") == false,
                "\(unit)"
            )
            #expect(!plain.mask("\(run)\n\(FakeKeys.github)").contains(FakeKeys.github.suffix(9)), "\(unit)")
        }
    }

    /// Masking shortens a text: what was cut behind the cap can then be seen,
    /// and half of this one looks like nothing.
    @Test func aSecretCutBehindTheCapStaysOut() {
        let secret = "AC" + String(repeating: "0123456789abcdef", count: 2)
        let (begin, end) = ("-----BEGIN " + "PRIVATE KEY-----\n", "\n-----END " + "PRIVATE KEY-----\n")
        for shown in [6, 20, 33] {
            let length = 1024 + ToolDetailMask.margin - shown - begin.utf8.count - end.utf8.count
            let text = begin + String(repeating: "A", count: length) + end + secret + " and more"
            let cut = plain.cut(text, to: 1024)
            #expect(cut.truncated && cut.text == "[REDACTED:private_key]", "\(cut.text)")
        }
    }

    /// Text from anywhere must not hold up a reply: each pattern gets long
    /// runs of its own beginning, with and without an end that fits nothing.
    @Test func isQuickOnHostileText() {
        let clock = ContinuousClock()
        for unit in Self.hostile {
            for end in [" !", ""] {
                let text = String(repeating: unit, count: 256 * 1024 / unit.utf8.count) + end
                var time = clock.measure { _ = own.mask(text) }
                // Another process had the Mac: once more.
                if time > Self.quick { time = min(time, clock.measure { _ = own.mask(text) }) }
                #expect(time < Self.quick, "\(unit)\(end): \(time)")
            }
        }
    }

    /// Unoptimized and on a busy Mac; the JWT pattern took minutes.
    private static let quick = Duration.seconds(10)
    private static let hostile = [
        "a", "a-", "A", "0", "=", "+", " ", "\\", "\\n", "\\\"", "\"", "'", "x\n", "%41", "[0;1m", "eyJ", "-eyJ",
        "_eyJ",
        "-eyJaaaa.", "://", "://a:", "://a:b", "KEY_", "TOKEN=\\\"", "token.", "token=a,", "token: ", "secret-secret_",
        "password", "password=", "password='x\n", "password=\"a\\\"", "password=a;b ", "password: string = ", "api_key",
        "--password ", "--token",
        "--token=", "--password=a(", "token_limit=", "token_limit=1,", "max_tokens=1&", "password=[REDACTED:",
        "password=[REDACTED:a]", "token=[", "password=<", "secret=a(", "password: string,", "password=$a", "sk-",
        "-sk-", "sk-proj-", "-osk-", "-osh_", "-sk-ant-", "-ghp_", "github_pat_",
        "-glpat-", "-xoxb-", "xapp-", "hooks.slack.com/services/", "-AKIA", "-AIza", "ya29.", "-GOCSPX-",
        "private_key_id\"   ", "sk_live_", "whsec_", "AccountKey=", "-AC0", "SG.", "npm_", "-hf_", "\\nM9",
        "12345678:AA", "Bearer ", "bearer", "authorization: ", "api-key:", "-----BEGIN ",
        "-----BEGIN PRIVATE KEY-----!", "-----END PRIVATE KEY-----!", "correct-horse/battery",
    ]
}
