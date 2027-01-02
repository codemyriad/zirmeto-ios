@testable import ZirmetoCore
import Testing

@Suite struct DecodedPayloadTests {
    /** Make the payload without using the writer, so malformed JSON also reaches the reader. */
    private func decoded(_ text: String) throws -> ZirmetoPayload.Decoded {
        let raw = Array(text.utf8)
        let compressed = try ZirmetoPayload.gzip(raw)
        let data = ZirmetoPayload.base64url(compressed)
        let chunks = [String(data.prefix(9)), "\r\n", String(data.dropFirst(9))]
        return try ZirmetoPayload.decodeObject(chunks, rawBytes: Int64(raw.count),
                                              gzipBytes: Int64(compressed.count), sha256: ZirmetoPayload.sha(raw))
    }

    @Test func checkedWordsKeepTheOriginalTextAndSpeakerHints() throws {
        let text = #"""
        { "format":"cassini.words.v1", "language":"it", "extra":{"a":1.20},
          "items":[{"speaker":"A","startMs":5e1,"endMs":70.0,"text":"caff\u00e8 e tè","lowConfidenceSpeaker":true},
                   {"speaker":"B","startMs":40,"endMs":55,"text":"sì"}] }
        """#
        let body = try decoded(text)
        let expected = Transcript([Word("A", 50, 70, "caffè e tè", lowConfidenceSpeaker: true),
                                   Word("B", 40, 55, "sì")], language: "it")
        #expect(body.text.utf8.elementsEqual(text.utf8))
        let original = try JSON.parseObject(text)
        #expect(body.object == original)
        #expect(try Transcript.fromObject(body.object) == expected)
        #expect(try Transcript.fromJSON(text) == expected)
        let second = try decoded(#"{"format":"cassini.words.v1","items":null}"#)
        #expect(try Transcript.fromObject(second.object) == Transcript([]))
        #expect(try Transcript.fromObject(body.object) == expected)
    }

    @Test func validCompressionCannotHideInvalidJSON() throws {
        for text in [#"{"x":1,"\u0078":2}"#, #"{"items":[{"x":01}]}"#, #"{"x":"\u006Z"}"#, "[]", "{}{}"] {
            #expect(throws: ZirmetoError.self) { try decoded(text) }
        }
    }

    @Test func checkedJSONStillNeedsValidWordFields() throws {
        for item in [#"{"speaker":"A","startMs":3,"endMs":2,"text":"x"}"#,
                     #"{"speaker":"A","startMs":3,"endMs":4.5,"text":"x"}"#,
                     #"{"speaker":"","startMs":0,"endMs":2,"text":"x"}"#,
                     #"{"speaker":"B","startMs":0,"endMs":2,"text":" \t"}"#] {
            let text = #"{"format":"cassini.words.v1","items":[\#(item)]}"#
            let body = try decoded(text)
            #expect(throws: ZirmetoError.self) { try Transcript.fromObject(body.object) }
            #expect(throws: ZirmetoError.self) { try Transcript.fromJSON(text) }
        }
    }
}
