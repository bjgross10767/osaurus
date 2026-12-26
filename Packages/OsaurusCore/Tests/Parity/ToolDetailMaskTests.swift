// Copyright © 2026 osaurus.

import Foundation
import Testing
import os

@testable import OsaurusCore

/// Every masking while `body` runs: true for one on the main thread.
enum Masks {
    @MainActor
    static func during(_ body: @MainActor () async throws -> Void) async rethrows -> [Bool] {
        let seen = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        ToolDetailMask.onMaskForTesting.withLock { $0 = { onMain in seen.withLock { $0.append(onMain) } } }
        defer { ToolDetailMask.onMaskForTesting.withLock { $0 = nil } }
        try await body()
        return seen.withLock { $0 }
    }
}

@Suite("Parity mask of stored values")
struct ToolDetailMaskTests {
    /// As JSON writers spell it, and as JSON inside JSON does.
    @Test func findsAValueWrittenInJSON() throws {
        let value = "a/b\"c\\d\ne<\u{e9}"
        let mask = ToolDetailMask(secrets: ["K": value])
        let foundation = String(decoding: try JSONSerialization.data(withJSONObject: [value]), as: UTF8.self)
        let python = #"["a/b\"c\\d\ne<\u00e9"]"#
        let go = #"["a/b\"c\\d\ne\u003c\#u{e9}"]"#
        for json in [foundation, python, go] {
            #expect(mask.mask(json) == #"["[REDACTED:K]"]"#, "\(json)")
            let twice = String(decoding: try JSONSerialization.data(withJSONObject: [json]), as: UTF8.self)
            #expect(mask.mask(twice) == #"["[\"[REDACTED:K]\"]"]"#, "\(twice)")
        }
        #expect(mask.mask("x \(value) \\") == "x [REDACTED:K] \\")
    }

    @Test func findsAValueByLineOrCutOff() {
        let mask = ToolDetailMask(secrets: ["K": "first-line-of-a-secret\nsecond-line-of-a-secret", "S": "short"])
        #expect(mask.mask("12: second-line-of-a-secret") == "12: [REDACTED:K]")
        #expect(mask.mask("the first-line-of") == "the [REDACTED:K]")
        #expect(mask.mask("of-a-secret, it said") == "[REDACTED:K], it said")
        #expect(mask.mask("a short secret stays") == "a short secret stays")
        #expect(ToolDetailMask.none.mask("text") == "text")
    }

    @Test func aLongerValueWinsHoweverItIsWritten() {
        let mask = ToolDetailMask(secrets: ["SHORT": "secretAB", "LONG": "secretAB/\"tail"])
        #expect(mask.mask(#"{"k":"secretAB\/\"tail"}"#) == #"{"k":"[REDACTED:LONG]"}"#)
    }

    /// Wherever the cap falls, as it is and in JSON.
    @Test func aCutNeverLeavesPartOfASecret() {
        let mask = ToolDetailMask(secrets: ["K": "first/line-of-a-secret\nsecond\"line-of-a-secret"])
        let written = [
            "first/line-of-a-secret\nsecond\"line-of-a-secret", #"first/line-of-a-secret\nsecond\"line-of-a-secret"#,
        ]
        for (secret, before) in written.flatMap({ secret in (0 ... 60).map { (secret, $0) } }) {
            let cut = mask.cut(String(repeating: "x", count: before) + secret + " tail", to: 48)
            #expect(cut.text.utf8.count <= 48 && cut.truncated == (before + 12 + 5 > 48), "\(before): \(cut)")
            #expect(!cut.text.contains("first") && !cut.text.contains("secret"), "\(before): \(cut.text)")
        }
        // What is masked before it makes room for what was cut far behind it.
        let many = String(repeating: written[0] + " ", count: ((1 << 14) + ToolDetailMask.margin) / 47)
        for more in 0 ..< 60 {
            let cut = mask.cut(String(repeating: "x", count: more) + many + written[1] + written[1], to: 1 << 14)
            #expect(cut.truncated && !cut.text.contains("line-of"), "\(more)")
        }
    }
}
