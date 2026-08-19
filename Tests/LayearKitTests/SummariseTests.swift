import Foundation
import Testing
@testable import LayearKit

// MARK: - Test fixtures

/// Thread-safe call log shared by every `FakeLLM` instance (a struct can't
/// hold its own mutable state across `complete` calls, so the recording
/// lives in this reference type instead).
private final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(system: String, user: String)] = []

    func record(system: String, user: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        let index = calls.count
        calls.append((system, user))
        return index
    }

    var all: [(system: String, user: String)] {
        lock.lock(); defer { lock.unlock() }
        return calls
    }

    var count: Int { all.count }
}

/// Scripted `LLMProvider`. Each call to `complete` returns the next entry in
/// `responses`, in order. Calling it more times than there are responses is
/// a test bug — it fatals loudly rather than returning a placeholder, which
/// is exactly what makes it useful for proving "the provider was never
/// called" (pass `responses: []`).
private struct FakeLLM: LLMProvider {
    let id = "fake"
    let responses: [String]
    private let log = CallLog()

    func complete(system: String, user: String, options: LLMOptions) async throws -> String {
        let index = log.record(system: system, user: user)
        guard index < responses.count else {
            fatalError("FakeLLM.complete called \(index + 1) times but only \(responses.count) responses were scripted")
        }
        return responses[index]
    }

    var callCount: Int { log.count }
    var calls: [(system: String, user: String)] { log.all }
}

private func meta(title: String? = "Standup", durationS: Double = 300) -> RecordingMetadata {
    RecordingMetadata(
        appleUUID: "test-uuid",
        title: title,
        recordedAt: Date(timeIntervalSince1970: 0),
        durationS: durationS,
        applePath: "/tmp/test.m4a",
        folder: nil
    )
}

private func transcript(text: String, provider: String = "test") -> Transcript {
    Transcript(provider: provider, language: "en", segments: [Segment(start: 0, end: 1, text: text)], costUSD: 0)
}

private let validSummaryJSONText = """
{"type":"meeting","tldr":"Team synced on launch date.","decisions":["Ship Friday"],"action_items":[{"text":"Update changelog","owner":"Sam","due":null}],"topics":["launch","changelog"]}
"""

// MARK: - Short-circuit paths

@Test func emptyTranscriptSkipsProviderAndReturnsFixedSummary() async throws {
    let fake = FakeLLM(responses: [])
    let summariser = Summariser(provider: fake)
    let result = try await summariser.summarise(meta: meta(), transcript: transcript(text: ""))

    #expect(result == SummaryJSON(type: "memo", tldr: "No speech detected.", decisions: [], actionItems: [], topics: []))
    #expect(fake.callCount == 0)
}

@Test func shortTranscriptSkipsProviderAndReturnsFixedSummary() async throws {
    let fake = FakeLLM(responses: [])
    let summariser = Summariser(provider: fake)
    let shortText = "This is only a handful of words, nowhere near twenty."
    #expect(shortText.split(whereSeparator: { $0.isWhitespace }).count < 20)

    let result = try await summariser.summarise(meta: meta(), transcript: transcript(text: shortText))

    #expect(result == SummaryJSON(type: "memo", tldr: "Too short to summarise.", decisions: [], actionItems: [], topics: []))
    #expect(fake.callCount == 0)
}

// MARK: - Repair round-trip

@Test func repairRoundTripSucceedsOnSecondAttempt() async throws {
    let fake = FakeLLM(responses: ["not json at all", validSummaryJSONText])
    let summariser = Summariser(provider: fake)
    let longText = Array(repeating: "word", count: 30).joined(separator: " ")

    let result = try await summariser.summarise(meta: meta(), transcript: transcript(text: longText))

    #expect(result.type == "meeting")
    #expect(result.tldr == "Team synced on launch date.")
    #expect(fake.callCount == 2)
    #expect(fake.calls[1].system == "Return ONLY a valid JSON object matching the required schema. Fix this output:")
    #expect(fake.calls[1].user == "not json at all")
}

@Test func repairRoundTripThrowsProviderErrorOnSecondFailure() async throws {
    let fake = FakeLLM(responses: ["garbage one", "garbage two"])
    let summariser = Summariser(provider: fake)
    let longText = Array(repeating: "word", count: 30).joined(separator: " ")

    do {
        _ = try await summariser.summarise(meta: meta(), transcript: transcript(text: longText))
        Issue.record("expected summarise to throw")
    } catch let error as LayearError {
        #expect(error.code == .provider)
        #expect(error.hint?.contains("layear config set llm.model") == true)
    }
    #expect(fake.callCount == 2)
}

// MARK: - Fence stripping

@Test func markdownFencedJSONParses() async throws {
    let fenced = "Sure, here you go:\n```json\n\(validSummaryJSONText)\n```\nHope that helps!"
    let fake = FakeLLM(responses: [fenced])
    let summariser = Summariser(provider: fake)
    let longText = Array(repeating: "word", count: 30).joined(separator: " ")

    let result = try await summariser.summarise(meta: meta(), transcript: transcript(text: longText))

    #expect(result.type == "meeting")
    #expect(fake.callCount == 1)
}

@Test func unrecognisedTypeCoercesToOther() {
    let raw = """
    {"type":"unknown-kind","tldr":"x","decisions":[],"action_items":[],"topics":[]}
    """
    let decoded = Summariser.decodeSummary(raw)
    #expect(decoded?.type == "other")
}

// MARK: - Chunk splitter

private func syntheticNinetyMinuteSegments(segmentEvery: Double = 30, totalMinutes: Double = 90, fillerCharsPerSegment: Int = 600) -> [Segment] {
    let totalSeconds = totalMinutes * 60
    let filler = String(repeating: "lorem ipsum dolor sit amet consectetur adipiscing elit ", count: fillerCharsPerSegment / 56 + 1)
    var segments: [Segment] = []
    var t: Double = 0
    while t < totalSeconds {
        segments.append(Segment(start: t, end: t + segmentEvery, text: filler))
        t += segmentEvery
    }
    return segments
}

@Test func chunkSplitterProducesExpectedWindowCountWithOverlap() {
    let segments = syntheticNinetyMinuteSegments()
    let windows = Summariser.chunkWindows(segments: segments)

    // 90 minutes = 5400s, windowed at 1800s boundaries -> 3 windows.
    #expect(windows.count == 3)

    // Every window after the first must share at least one segment (by
    // start time) with the tail of the previous window's base slice.
    for i in 1..<windows.count {
        let prevStarts = Set(windows[i - 1].map(\.start))
        let overlapCount = windows[i].filter { prevStarts.contains($0.start) }.count
        #expect(overlapCount > 0)
    }
}

@Test func chunkSplitterHandlesEmptySegments() {
    #expect(Summariser.chunkWindows(segments: []).isEmpty)
}

@Test func chunkedSummariseCallsProviderPerWindowPlusOneMergeAndMergeSeesAllParts() async throws {
    let segments = syntheticNinetyMinuteSegments()
    let windows = Summariser.chunkWindows(segments: segments)
    let longTranscript = Transcript(provider: "test", language: "en", segments: segments, costUSD: 0)
    #expect(longTranscript.plainText.count > 100_000)

    var responses: [String] = []
    for i in 0..<windows.count {
        responses.append("""
        {"type":"meeting","tldr":"Summary of part \(i + 1)","decisions":[],"action_items":[],"topics":["part\(i + 1)"]}
        """)
    }
    responses.append(validSummaryJSONText) // merge response

    let fake = FakeLLM(responses: responses)
    let summariser = Summariser(provider: fake)

    let result = try await summariser.summarise(meta: meta(), transcript: longTranscript)

    #expect(result.type == "meeting")
    #expect(fake.callCount == windows.count + 1)

    // Verify each window's prompt was tagged with its part number.
    for i in 0..<windows.count {
        #expect(fake.calls[i].user.contains("(part \(i + 1) of \(windows.count))"))
    }

    // Verify the merge call (the last one) received all parts.
    let mergeCall = fake.calls.last!
    #expect(mergeCall.system == Prompt.merge)
    for i in 0..<windows.count {
        #expect(mergeCall.user.contains("Summary of part \(i + 1)"))
    }
}

// MARK: - Provider response parsing

@Test func anthropicProviderParsesTextBlocks() throws {
    let json = """
    {
      "id": "msg_1",
      "type": "message",
      "role": "assistant",
      "content": [
        {"type": "text", "text": "hello "},
        {"type": "text", "text": "world"}
      ],
      "model": "claude-sonnet-5",
      "stop_reason": "end_turn"
    }
    """
    let text = try AnthropicProvider.parse(data: Data(json.utf8))
    #expect(text == "hello world")
}

@Test func openAIProviderParsesFirstChoiceMessage() throws {
    let json = """
    {
      "id": "chatcmpl-1",
      "object": "chat.completion",
      "choices": [
        {"index": 0, "message": {"role": "assistant", "content": "the summary"}, "finish_reason": "stop"}
      ]
    }
    """
    let text = try OpenAIProvider.parse(data: Data(json.utf8))
    #expect(text == "the summary")
}

@Test func ollamaProviderParsesMessageContent() throws {
    let json = """
    {
      "model": "llama3.1:8b",
      "created_at": "2026-08-19T00:00:00Z",
      "message": {"role": "assistant", "content": "{\\"type\\":\\"memo\\"}"},
      "done": true
    }
    """
    let text = try OllamaProvider.parse(data: Data(json.utf8))
    #expect(text == "{\"type\":\"memo\"}")
}

@Test func anthropicProviderParseThrowsOnMalformedBody() {
    #expect(throws: LayearError.self) {
        _ = try AnthropicProvider.parse(data: Data("not json".utf8))
    }
}
