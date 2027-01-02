@testable import ZirmetoCore
import Testing

@Suite struct JSONNumberTests {
    @Test func numberSpellingsSurviveAnObjectRoundTrip() throws {
        for token in ["0", "7", "20", "10000", "9007199254740991", "18446744073709551616",
                      "-0", "-2", "0.00", "-8.17", "12e3", "2.0E-08", "1e+400", String(repeating: "9", count: 300)] {
            let text = #"{"n":\#(token)}"#
            let object = try JSON.parseObject(text)
            #expect(object.serialized() == text)
        }
    }

    @Test func malformedNumbersAndEscapesAreStillRejected() throws {
        for token in ["00", "04", "00.7", "-01", "-", "+7", ".2", "3.", "4e", "1e-", "4e+ 1", "7_000",
                      "0x1", "8x", "0E3f", "NaN", "Infinity", "０", "١", "1２", "1\u{00a0}", "1\u{0}"] {
            let error = #expect(throws: ZirmetoError.self) { try JSON.parseObject(#"{"n":\#(token)}"#) }
            #expect(error?.message == "Invalid JSON token")
        }
        for text in [#"{"x":"\u+123"}"#, #"{"x":"\u001g"}"#, #"{"x":"\u000"}"#] {
            let error = #expect(throws: ZirmetoError.self) { try JSON.parseObject(text) }
            #expect(error?.message == "Invalid JSON escape")
        }
        let object = try JSON.parseObject(#"{"\u006B":"\u00e9\uD83D\uDe00","n":100}"#)
        #expect(object["k"]?.string == "é😀")
        let error = #expect(throws: ZirmetoError.self) { try JSON.parseObject(#"{"x":0,"\u0078":1}"#) }
        #expect(error?.message == "Duplicate JSON key")
    }

    @Test func aTimestampIsCheckedSeparatelyFromItsNumberSyntax() throws {
        func transcript(_ end: String) throws -> Transcript {
            try Transcript.fromJSON(#"{"format":"cassini.words.v1","items":[{"speaker":"s","text":"a","startMs":0,"endMs":\#(end)}]}"#)
        }
        for value in ["1234", "1234.0", "1.234e3"] {
            #expect(try transcript(value).words[0].endMs == 1234)
        }
        for value in ["-1", "0.1", "1e400", "9007199254740992"] {
            let error = #expect(throws: ZirmetoError.self) { try transcript(value) }
            #expect(error?.message == "Invalid number endMs")
        }
    }
}
