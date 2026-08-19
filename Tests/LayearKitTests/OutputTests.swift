import Foundation
import Testing

@testable import LayearKit

// MARK: - Fixtures

private let brisbane = TimeZone(identifier: "Australia/Brisbane")!  // +10:00, no DST

private func date(_ iso: String) -> Date {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: iso)!
}

private let recordedAt = date("2026-08-19T09:30:00+10:00")

private func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("layear-output-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func meta(
    id: String = "11111111-1111-1111-1111-111111111111",
    title: String? = "Standup",
    at: Date = recordedAt,
    durationS: Double = 1860,
    folder: String? = "Work"
) -> RecordingMetadata {
    RecordingMetadata(
        appleUUID: id,
        title: title,
        recordedAt: at,
        durationS: durationS,
        applePath: "/tmp/\(id).m4a",
        folder: folder
    )
}

private let fullTranscript = Transcript(
    provider: "deepgram",
    language: "en",
    segments: [
        Segment(start: 0.0, end: 4.2, text: "Morning all.", speaker: nil),
        Segment(start: 1860.0, end: 1864.0, text: "That's it, thanks.", speaker: nil),
    ],
    costUSD: 0.0
)

private let fullSummary = SummaryJSON(
    type: "meeting",
    tldr: "Shipped the parser, cut scope on the UI.",
    decisions: ["Ship Friday", "Drop the settings pane"],
    actionItems: [
        ActionItem(text: "Write the migration", owner: "Luke", due: "2026-09-01"),
        ActionItem(text: "Ping the vendor", owner: "Sam", due: nil),
        ActionItem(text: "Book the room", owner: nil, due: "2026-08-20"),
        ActionItem(text: "Tidy the backlog", owner: nil, due: nil),
    ],
    topics: ["Parser", "Scope"]
)

private func writer(_ dir: URL) -> OutputWriter {
    OutputWriter(notesDir: dir, timeZone: brisbane)
}

@discardableResult
private func writeNote(
    _ w: OutputWriter,
    meta m: RecordingMetadata = meta(),
    transcript: Transcript = fullTranscript,
    summary: SummaryJSON = fullSummary,
    llmProvider: String? = "anthropic",
    sttCostUSD: Double = 0,
    llmCostUSD: Double = 0.011,
    existingNotePath: String? = nil
) throws -> OutputWriter.Rendered {
    try w.write(
        meta: m,
        transcript: transcript,
        summary: summary,
        sttProvider: "deepgram",
        llmProvider: llmProvider,
        sttCostUSD: sttCostUSD,
        llmCostUSD: llmCostUSD,
        existingNotePath: existingNotePath
    )
}

// MARK: - Markdown golden shape

@Test func fullNoteRendersEverySection() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let rendered = try writeNote(writer(dir))
    #expect(rendered.notePath == "2026/2026-08-19 standup.md")
    #expect(rendered.sidecarPath == "2026/2026-08-19 standup.json")

    let note = try String(contentsOf: dir.appendingPathComponent(rendered.notePath), encoding: .utf8)

    let expected = """
        ---
        layear_id: 11111111-1111-1111-1111-111111111111
        title: Standup
        date: "2026-08-19T09:30:00+10:00"
        duration_s: 1860
        source: voice-memos
        folder: Work
        tags: [meeting]
        providers: {stt: deepgram, llm: anthropic}
        schema_version: "1"
        ---

        # Standup

        > Shipped the parser, cut scope on the UI.

        ## Decisions
        - Ship Friday
        - Drop the settings pane

        ## Action items
        - [ ] Write the migration — **Luke** (due 2026-09-01)
        - [ ] Ping the vendor — **Sam**
        - [ ] Book the room (due 2026-08-20)
        - [ ] Tidy the backlog

        ## Notes
        - Parser
        - Scope

        ## Transcript
        [00:00] Morning all.
        [31:00] That's it, thanks.

        """

    #expect(note == expected)
}

@Test func frontmatterOmitsFolderAndLLMWhenAbsent() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let rendered = try writeNote(writer(dir), meta: meta(folder: nil), llmProvider: nil)
    let note = try String(contentsOf: dir.appendingPathComponent(rendered.notePath), encoding: .utf8)

    #expect(!note.contains("folder:"))
    #expect(note.contains("providers: {stt: deepgram}"))
    #expect(!note.contains("llm:"))
}

@Test func emptySectionsAreOmittedEntirely() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let sparse = SummaryJSON(
        type: "memo",
        tldr: "Just a thought.",
        decisions: [],
        actionItems: [ActionItem(text: "Follow up")],
        topics: []
    )
    let rendered = try writeNote(writer(dir), summary: sparse)
    let note = try String(contentsOf: dir.appendingPathComponent(rendered.notePath), encoding: .utf8)

    #expect(!note.contains("## Decisions"))
    #expect(!note.contains("## Notes"))
    #expect(note.contains("## Action items"))
    #expect(note.contains("- [ ] Follow up\n"))
    #expect(note.contains("## Transcript"))
}

@Test func transcriptSectionAbsentWithoutSegments() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let empty = Transcript(provider: "deepgram", language: "en", segments: [], costUSD: 0)
    let rendered = try writeNote(writer(dir), transcript: empty)
    let note = try String(contentsOf: dir.appendingPathComponent(rendered.notePath), encoding: .utf8)

    #expect(!note.contains("## Transcript"))
}

@Test func timecodesSwitchToHoursAtOneHour() {
    let w = writer(URL(fileURLWithPath: "/tmp"))
    #expect(w.timecode(0) == "00:00")
    #expect(w.timecode(9.6) == "00:09")
    #expect(w.timecode(1860) == "31:00")
    #expect(w.timecode(3599) == "59:59")
    #expect(w.timecode(3600) == "1:00:00")
    #expect(w.timecode(3661) == "1:01:01")
}

// MARK: - Naming

@Test func slugCleansTitle() {
    let w = writer(URL(fileURLWithPath: "/tmp"))
    #expect(w.slug(for: meta(title: "Standup: Q3   planning!")) == "standup q3 planning")
    #expect(w.slug(for: meta(title: "  Weekly / Sync  ")) == "weekly sync")
    #expect(w.slug(for: meta(title: String(repeating: "a", count: 80))).count == 60)
    // Nothing survives cleaning -> untitled fallback.
    #expect(w.slug(for: meta(title: "!!!???")) == "voice memo 0930")
    #expect(w.slug(for: meta(title: nil)) == "voice memo 0930")
    #expect(w.slug(for: meta(title: "   ")) == "voice memo 0930")
}

@Test func untitledMemoUsesTimestampFallback() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let m = meta(title: "2026-08-19T09:30:00+10:00", folder: nil)
    let rendered = try writeNote(writer(dir), meta: m)

    #expect(rendered.notePath == "2026/2026-08-19 voice memo 0930.md")

    let note = try String(contentsOf: dir.appendingPathComponent(rendered.notePath), encoding: .utf8)
    // Contains a colon, so the YAML scalar is quoted.
    #expect(note.contains("title: \"Voice memo, 19 Aug 2026 09:30\"\n"))
    #expect(note.contains("# Voice memo, 19 Aug 2026 09:30\n"))
}

@Test func collisionAppendsSuffixButReusesPathForSameRecording() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let w = writer(dir)

    let a = meta(id: "AAAA", title: "Standup")
    let b = meta(id: "BBBB", title: "Standup")

    let first = try writeNote(w, meta: a)
    #expect(first.notePath == "2026/2026-08-19 standup.md")

    let second = try writeNote(w, meta: b)
    #expect(second.notePath == "2026/2026-08-19 standup-2.md")

    let third = try writeNote(w, meta: meta(id: "CCCC", title: "Standup"))
    #expect(third.notePath == "2026/2026-08-19 standup-3.md")

    // Re-processing A with no existingNotePath finds its own sidecar and
    // overwrites in place rather than claiming a new suffix.
    let again = try writeNote(w, meta: a)
    #expect(again.notePath == "2026/2026-08-19 standup.md")

    // ...and B still owns -2.
    let bAgain = try writeNote(w, meta: b)
    #expect(bAgain.notePath == "2026/2026-08-19 standup-2.md")
}

@Test func existingNotePathIsHonouredOnReprocess() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let w = writer(dir)

    let first = try writeNote(w, meta: meta(title: "Standup"))
    #expect(first.notePath == "2026/2026-08-19 standup.md")

    // Renamed in Voice Memos, but we already have a note for it.
    let renamed = try writeNote(
        w,
        meta: meta(title: "Standup, renamed"),
        existingNotePath: first.notePath
    )
    #expect(renamed.notePath == first.notePath)
    #expect(renamed.sidecarPath == first.sidecarPath)

    let note = try String(contentsOf: dir.appendingPathComponent(renamed.notePath), encoding: .utf8)
    #expect(note.contains("# Standup, renamed\n"))
    #expect(!FileManager.default.fileExists(
        atPath: dir.appendingPathComponent("2026/2026-08-19 standup renamed.md").path))
}

// MARK: - Sidecar

@Test func sidecarCarriesEveryField() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let rendered = try writeNote(writer(dir), sttCostUSD: 0, llmCostUSD: 0.011)
    let data = try Data(contentsOf: dir.appendingPathComponent(rendered.sidecarPath))
    let raw = String(decoding: data, as: UTF8.self)

    #expect(raw.hasSuffix("}\n"))
    #expect(raw.contains("\"speaker\" : null"))
    #expect(raw.contains("\"note_path\" : \"2026/2026-08-19 standup.md\""))

    let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    #expect(json["schema_version"] as? String == "1")
    #expect(json["layear_id"] as? String == "11111111-1111-1111-1111-111111111111")
    #expect(json["title"] as? String == "Standup")
    #expect(json["recorded_at"] as? String == "2026-08-19T09:30:00+10:00")
    #expect(json["duration_s"] as? Int == 1860)
    #expect(json["source"] as? String == "voice-memos")
    #expect(json["folder"] as? String == "Work")
    #expect(json["note_path"] as? String == "2026/2026-08-19 standup.md")
    #expect(json["generated_at"] is String)

    let costs = json["costs"] as! [String: Any]
    #expect((costs["stt_usd"] as! NSNumber).doubleValue == 0)
    #expect((costs["llm_usd"] as! NSNumber).doubleValue == 0.011)

    let transcript = json["transcript"] as! [String: Any]
    #expect(transcript["provider"] as? String == "deepgram")
    #expect(transcript["language"] as? String == "en")
    let segments = transcript["segments"] as! [[String: Any]]
    #expect(segments.count == 2)
    #expect(segments[0]["start"] as? Double == 0.0)
    #expect(segments[0]["end"] as? Double == 4.2)
    #expect(segments[0]["text"] as? String == "Morning all.")
    #expect(segments[0].keys.contains("speaker"))
    #expect(segments[0]["speaker"] is NSNull)

    let summary = json["summary"] as! [String: Any]
    #expect(summary["type"] as? String == "meeting")
    #expect(summary["tldr"] as? String == "Shipped the parser, cut scope on the UI.")
    #expect((summary["decisions"] as! [String]).count == 2)
    #expect((summary["topics"] as! [String]).count == 2)
    let actionItems = summary["action_items"] as! [[String: Any]]
    #expect(actionItems.count == 4)
    #expect(actionItems[0]["text"] as? String == "Write the migration")
    #expect(actionItems[0]["owner"] as? String == "Luke")
    #expect(actionItems[0]["due"] as? String == "2026-09-01")
    // owner/due are always present, explicitly null when absent.
    #expect(actionItems[1]["due"] is NSNull)
    #expect(actionItems[2]["owner"] is NSNull)
    #expect(actionItems[3]["owner"] is NSNull)
    #expect(actionItems[3]["due"] is NSNull)

    // generated_at parses as ISO8601.
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    #expect(f.date(from: json["generated_at"] as! String) != nil)
}

@Test func sidecarFolderIsExplicitNullWhenAbsent() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let rendered = try writeNote(writer(dir), meta: meta(folder: nil))
    let data = try Data(contentsOf: dir.appendingPathComponent(rendered.sidecarPath))
    let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]

    #expect(json.keys.contains("folder"))
    #expect(json["folder"] is NSNull)
}
