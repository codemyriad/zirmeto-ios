import Foundation
import Testing
@testable import ZirmetoCore

@Suite struct RecordingIdentityTests {
    private func fixture(_ name: String) throws -> URL {
        try #require(Bundle.module.url(forResource: "identity-" + name, withExtension: "opus", subdirectory: "identity"))
    }

    @Test func sharedRecordingsKeepTheSameMeeting() throws {
        let legacy = ZirmetoDocument.read(try fixture("legacy"))
        let current = ZirmetoDocument.read(try fixture("zirmeto"))
        let edited = ZirmetoDocument.read(try fixture("edited"))
        for document in [legacy, current, edited] {
            #expect(document.state == .ok)
            #expect(document.speakerLabel("spk-1") == "Sam")
            #expect(document.speakerLabel("spk-2") == "Robin")
            #expect(document.manifest?["integrity"] == legacy.manifest?["integrity"])
            let meeting = try #require(document.manifest?["meeting"]?.object)
            #expect(meeting["id"] == legacy.manifest?["meeting"]?.object?["id"])
            #expect(meeting["startedAt"] == .string("2026-11-23T14:36:00+01:00"))
            let first = document.title == "Revised schedule" ? "Buongiorno, José!" : "Ciao, José!"
            #expect(document.selected()?.transcript?.words == [
                Word("spk-1", 1000, 4000, first), Word("spk-2", 4500, 8000, "Bonjour, ça va ?")
            ])
        }
        #expect(current.manifest?["x"] == legacy.manifest?["x"])
        #expect(current.title == "Project sync")
        #expect(edited.title == "Revised schedule")
    }

    @Test func editedExportMatchesTheSharedRevision() throws {
        let audio = Array(try Data(contentsOf: fixture("zirmeto")))
        var source = ZirmetoDocument.read(audio)
        let expected = ZirmetoDocument.read(try fixture("edited"))
        var words = try #require(source.selected()?.transcript)
        words.words[0] = Word("spk-1", 1000, 4000, "Buongiorno, José!")
        var x = try #require(source.manifest?["x"]?.object)
        var details = try x.object("codemyriad.io")
        var meeting = try details.object("meeting")
        meeting["title"] = .string("Revised schedule")
        details["meeting"] = .object(meeting)
        details["revision"] = .int(5)
        x["codemyriad.io"] = .object(details)
        source.manifest?["x"] = .object(x)
        let bytes = try ZirmetoDocument.create(audio, transcript: words, title: "Revised schedule",
            processing: JSONObject(), speakerLabels: ["spk-1": "Sam", "spk-2": "Robin"], carrying: source)
        let result = ZirmetoDocument.read(bytes)
        #expect(result.state == .ok)
        #expect(result.title == expected.title)
        #expect(result.selected()?.transcript == expected.selected()?.transcript)
        #expect(result.manifest?["x"] == expected.manifest?["x"])
        #expect(result.manifest?["integrity"] == expected.manifest?["integrity"])
        #expect(!result.comments.contains { ZirmetoDocument.tagName($0).hasPrefix("ZIRMETO_") })
        #expect(result.comments.contains("CASSINI_FORMAT=" + ZirmetoDocument.format))
    }

    @Test func selectsOneWholeFamilyAndRewritesOnlyLegacy() throws {
        let source = try fixture("zirmeto")
        let current = ZirmetoDocument.read(source)
        let edited = ZirmetoDocument.read(try fixture("edited"))
        let legacy = edited.comments.filter { $0.hasPrefix(ZirmetoDocument.legacyPrefix) }
        let incomplete = current.comments.filter { !$0.hasPrefix("ZIRMETO_TX_MAIN_PAYLOAD_000=") }
        func mixed(_ tags: [String]) throws -> ZirmetoDocument {
            ZirmetoDocument.read(try rewrite(bytes(source), comments: tags))
        }
        for comments in [current.comments + legacy, legacy + current.comments] {
            #expect(try mixed(comments).title == current.title)
        }
        #expect(try mixed(incomplete + legacy).title == edited.title)
        let corrupt = current.comments.map { $0.hasPrefix("ZIRMETO_PAYLOAD_SHA256=") ? "ZIRMETO_PAYLOAD_SHA256=bad" : $0 }
        #expect(try mixed(legacy + corrupt).title == edited.title)
        let loneChunk = legacy.filter { $0.hasPrefix("CASSINI_TX_MAIN_PAYLOAD_000=") }
        let partial = try mixed(incomplete + loneChunk)
        #expect(partial.state == .ok)
        #expect(partial.selected()?.error == "chunk-missing: ZIRMETO_TX_MAIN_PAYLOAD_000")

        var input = try mixed(current.comments + legacy + ["zIrMeTo_unknown=x", "cassini_private=y", "ARTIST=Sam"])
        input.opaqueComments.append(Array("Zirmeto_private=".utf8) + [0xff])
        try withTemporaryDirectory { dir in
            let target = dir.appendingPathComponent("rewrite.opus")
            let result = try ZirmetoDocument.retitle(source, existing: input, title: edited.title, target: target)
            #expect(result.title == edited.title)
            #expect(result.selected()?.transcript == current.selected()?.transcript)
            #expect(result.manifest?["integrity"] == edited.manifest?["integrity"])
            #expect(result.comments.contains("ARTIST=Sam"))
            #expect(result.opaqueComments.isEmpty)
            let names = result.comments.map { ZirmetoDocument.tagName($0) }
            #expect(!names.contains { $0.hasPrefix("ZIRMETO_") || $0 == "CASSINI_PRIVATE" })
            #expect(names.contains("CASSINI_TX_MAIN_PAYLOAD_000"))
        }
    }

    private func rewrite(_ audio: [UInt8], comments: [String]) throws -> [UInt8] {
        let out = ArraySink()
        _ = try OggOpus.rewrite(ArraySource(audio), tags: ZirmetoDocument.tagsPacket(comments), to: out)
        return out.bytes
    }

    private func replacingManifest(_ source: ZirmetoDocument, with manifest: JSONObject, family: String) throws -> [String] {
        let prefix = family + "PAYLOAD_"
        let tags = try ZirmetoPayload.encode(prefix: prefix, mime: ZirmetoPayload.mime, text: manifest.serialized()).tags
        return source.comments.filter { !$0.hasPrefix(prefix) || $0.hasPrefix(prefix + "SCHEMA=") } + tags
    }

    @Test(arguments: ["legacy", "zirmeto"])
    func exportPreservesDisplayBody(_ name: String) throws {
        let audio = try bytes(fixture(name))
        let source = ZirmetoDocument.read(audio)
        let family = name == "legacy" ? ZirmetoDocument.legacyPrefix : ZirmetoDocument.currentPrefix
        let body = #"{"blocks":[{"text":"\#(noise(6000))"}]}"#
        let display = try ZirmetoPayload.encode(prefix: family + "TX_DISPLAY_PAYLOAD_",
            mime: "application/vnd.cassini.transcript-readable+json", text: body)
        var manifest = try #require(source.manifest)
        manifest["readableTranscripts"] = .array([.object(JSONObject([
            ("id", .string("display")), ("role", .string("display")), ("sourceTranscriptId", .string("main")),
            ("format", .string("transcript.display.v1")), ("payloadRef", .object(display.ref))
        ]))])
        let tags = try replacingManifest(source, with: manifest, family: family)
        func export(_ chunks: [String]) throws -> ZirmetoDocument {
            let input = try rewrite(audio, comments: tags + chunks)
            let existing = ZirmetoDocument.read(input)
            let words = try #require(existing.selected()?.transcript)
            return try ZirmetoDocument.read(ZirmetoDocument.create(input, transcript: words, title: "Edited",
                processing: JSONObject(), existing: existing))
        }
        let result = try export(display.tags)
        let entry = try #require(result.manifest?["readableTranscripts"]?.array?.first?.object)
        let ref = try entry.object("payloadRef")
        let prefix = ZirmetoDocument.writePrefix + "TX_DISPLAY_PAYLOAD_"
        #expect(ref["prefix"] == .string(prefix))
        var values = ZirmetoDocument.TagValues()
        for comment in result.comments where comment.hasPrefix(prefix) {
            let parts = comment.split(separator: "=", maxSplits: 1)
            _ = values.set(String(parts[0]), String(parts[1]))
        }
        for (field, suffix) in ZirmetoDocument.fields {
            #expect(values[prefix + suffix] == display.ref[field]?.text)
        }
        #expect(try ZirmetoDocument.payload(values, ref).text == body)

        let incomplete = try export(Array(display.tags.dropLast()))
        #expect(incomplete.manifest?["readableTranscripts"] == nil)
        #expect(!incomplete.comments.contains { $0.hasPrefix(prefix) })
    }

    @Test func unsupportedVariantKeepsCurrentWords() throws {
        let audio = try bytes(fixture("zirmeto"))
        let source = ZirmetoDocument.read(audio)
        var manifest = try #require(source.manifest)
        let future = try ZirmetoPayload.encode(prefix: "ZIRMETO_TX_FUTURE_PAYLOAD_", mime: "application/json", text: "{}")
        manifest["transcripts"] = .array(try manifest.array("transcripts") + [.object(JSONObject([
            ("id", .string("future")), ("format", .string("future.v2")), ("payloadRef", .object(future.ref))
        ]))])
        let tags = try replacingManifest(source, with: manifest, family: ZirmetoDocument.currentPrefix)
            .map { $0.hasPrefix("ZIRMETO_TRANSCRIPT_IDS=") ? "ZIRMETO_TRANSCRIPT_IDS=future,main" : $0 }
        let result = ZirmetoDocument.read(try rewrite(audio, comments: tags + future.tags))
        #expect(result.state == .ok)
        #expect(result.selected()?.transcript == source.selected()?.transcript)
        #expect(result.selected("future")?.error == "unsupported-transcript-format")
    }

    @Test func currentFamilyKeepsWarningsAndAudioState() throws {
        let audio = try bytes(fixture("zirmeto"))
        let source = ZirmetoDocument.read(audio)
        let words = try #require(source.selected()?.transcript)
        func replacing(_ name: String, with value: String) throws -> ZirmetoDocument {
            let tags = source.comments.map { $0.hasPrefix(name + "=") ? name + "=" + value : $0 }
            return ZirmetoDocument.read(try rewrite(audio, comments: tags))
        }
        let staleCopy = try replacing("ZIRMETO_TRANSCRIPT_DEFAULT", with: "old")
        #expect(staleCopy.state == .ok)
        #expect(staleCopy.selected()?.transcript == words)
        #expect(staleCopy.warnings.contains("tag-manifest-disagreement: ZIRMETO_TRANSCRIPT_DEFAULT"))
        #expect(try replacing("ZIRMETO_FORMAT", with: ZirmetoDocument.format + "0").state == .unknownFormat)

        let unverified = try replacing("ZIRMETO_AUDIO_OPUS_SHA256", with: String(repeating: "0", count: 64))
        #expect(unverified.state == .unverified)
        #expect(unverified.selected()?.transcript == words)
        let stale = ZirmetoDocument.read(try silence(source.comments))
        #expect(stale.state == .staleAudio)
        #expect(stale.warnings.contains("audio-digest-mismatch"))
        #expect(stale.selected()?.transcript == words)
    }
}
