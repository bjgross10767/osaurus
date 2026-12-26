// Copyright © 2026 osaurus.

import Foundation
import Testing

@testable import OsaurusCore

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
}
