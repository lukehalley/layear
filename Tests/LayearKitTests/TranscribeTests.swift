import Foundation
import Testing
@testable import LayearKit

// MARK: - Fixtures

/// A minimal but realistic Deepgram `/v1/listen` body with `utterances=true`.
private let deepgramFixture = """
{
  "metadata": {
    "request_id": "0e6ff1a4-6a5b-4c1e-9a2f-1b7c9d3e5f00",
    "model_info": { "name": "nova-3", "version": "2024-01-09.0" },
    "duration": 12.4,
    "channels": 1
  },
  "results": {
    "channels": [
      {
        "detected_language": "en-AU",
        "alternatives": [
          { "transcript": "Right, let's start. Ship the parser on Friday.", "confidence": 0.987 }
        ]
      }
    ],
    "utterances": [
      {
        "start": 0.32,
        "end": 2.115,
        "confidence": 0.991,
        "channel": 0,
        "transcript": "Right, let's start.",
        "id": "3d1a0f10-1111-4b3a-8f01-aaaaaaaaaaaa"
      },
      {
        "start": 2.4,
        "end": 5.875,
        "confidence": 0.964,
        "channel": 0,
        "transcript": "Ship the parser on Friday.",
        "id": "3d1a0f10-2222-4b3a-8f01-bbbbbbbbbbbb"
      }
    ]
  }
}
"""

private enum FFmpeg {
    /// Whether `ffmpeg` resolves on PATH, resolved once per test run.
    static let isAvailable: Bool = {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-version"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }()

    /// Writes a one-second 440 Hz sine WAV and returns its URL.
    static func makeSineWAV() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("layear-test-sine-\(UUID().uuidString).wav")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "ffmpeg", "-f", "lavfi", "-i", "sine=frequency=440:duration=1",
            "-ar", "44100", "-ac", "2", "-y", url.path,
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return url
    }
}

// MARK: - Deepgram parsing

@Test func deepgramParseMapsUtterancesToSegments() throws {
    let data = Data(deepgramFixture.utf8)
    let transcript = try DeepgramProvider.parse(data: data, durationHint: 12.4)

    #expect(transcript.provider == "deepgram.nova-3")
    #expect(transcript.language == "en-AU")
    #expect(transcript.segments.count == 2)

    #expect(transcript.segments[0].start == 0.32)
    #expect(transcript.segments[0].end == 2.115)
    #expect(transcript.segments[0].text == "Right, let's start.")
    #expect(transcript.segments[1].start == 2.4)
    #expect(transcript.segments[1].end == 5.875)
    #expect(transcript.segments[1].text == "Ship the parser on Friday.")

    // We never request diarize=true, so no segment carries a speaker label.
    #expect(transcript.segments.allSatisfy { $0.speaker == nil })

    #expect(transcript.plainText == "Right, let's start. Ship the parser on Friday.")
}

@Test func deepgramParseComputesCostFromDurationHint() throws {
    let data = Data(deepgramFixture.utf8)
    let transcript = try DeepgramProvider.parse(data: data, durationHint: 12.4)

    let expected = (12.4 / 60.0) * DeepgramProvider.usdPerMinute
    #expect(abs(transcript.costUSD - expected) < 1e-12)

    let free = try DeepgramProvider.parse(data: data, durationHint: 0)
    #expect(free.costUSD == 0)

    let hour = try DeepgramProvider.parse(data: data, durationHint: 3600)
    #expect(abs(hour.costUSD - 60 * DeepgramProvider.usdPerMinute) < 1e-12)
}

@Test func deepgramParseDefaultsLanguageWhenUndetected() throws {
    let json = #"{"results":{"channels":[{}],"utterances":[{"start":0,"end":1,"transcript":"hi"}]}}"#
    let transcript = try DeepgramProvider.parse(data: Data(json.utf8), durationHint: 60)
    #expect(transcript.language == "en")
    #expect(transcript.segments.count == 1)
}

@Test func deepgramParseRejectsResponseWithoutUtterances() {
    let json = #"{"results":{"channels":[{"detected_language":"en"}]}}"#
    #expect(throws: LayearError.self) {
        try DeepgramProvider.parse(data: Data(json.utf8), durationHint: 60)
    }

    do {
        _ = try DeepgramProvider.parse(data: Data(json.utf8), durationHint: 60)
        Issue.record("expected a LayearError")
    } catch let error as LayearError {
        #expect(error.code == .provider)
        #expect(error.hint != nil)
    } catch {
        Issue.record("expected a LayearError, got \(error)")
    }
}

@Test func deepgramParseRejectsGarbage() {
    do {
        _ = try DeepgramProvider.parse(data: Data("not json".utf8), durationHint: 1)
        Issue.record("expected a LayearError")
    } catch let error as LayearError {
        #expect(error.code == .provider)
    } catch {
        Issue.record("expected a LayearError, got \(error)")
    }
}

// MARK: - Deepgram error mapping

@Test func deepgramMapsSuccessStatusesToNil() {
    #expect(DeepgramProvider.mapStatus(200, body: Data()) == nil)
    #expect(DeepgramProvider.mapStatus(201, body: Data()) == nil)
}

@Test func deepgramMapsAuthFailuresToAuthExitCode() throws {
    for status in [401, 403] {
        let error = try #require(DeepgramProvider.mapStatus(status, body: Data()))
        #expect(error.code == .auth)
        #expect(error.hint == "layear config set deepgram.api_key <key>")
    }
}

@Test func deepgramMapsRateLimitAndServerErrorsToProvider() throws {
    for status in [429, 500, 502, 503] {
        let error = try #require(DeepgramProvider.mapStatus(status, body: Data()))
        #expect(error.code == .provider)
        #expect(error.hint != nil)
    }
}

@Test func deepgramMapsOtherClientErrorsToProviderWithBodyExcerpt() throws {
    let body = Data(#"{"err_code":"Bad Request","err_msg":"failed to process audio"}"#.utf8)
    let error = try #require(DeepgramProvider.mapStatus(400, body: body))
    #expect(error.code == .provider)
    #expect(error.message.contains("HTTP 400"))
    #expect(error.message.contains("failed to process audio"))
}

@Test func deepgramExcerptIsSingleLineAndCapped() {
    let long = Data(String(repeating: "a\nb", count: 500).utf8)
    let excerpt = DeepgramProvider.excerpt(long, limit: 40)
    #expect(!excerpt.contains("\n"))
    #expect(excerpt.count <= 41)  // 40 chars plus the ellipsis
    #expect(DeepgramProvider.excerpt(Data()) == "<empty response body>")
}

// MARK: - Deepgram request shape

@Test func deepgramRequestCarriesKeytermsAndHeaders() throws {
    let request = try DeepgramProvider.makeRequest(
        apiKey: "sk-test",
        model: "nova-3",
        keyterms: ["Layear", "SpeechAnalyzer"]
    )
    let url = try #require(request.url)
    let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
    let items = try #require(components.queryItems)

    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Token sk-test")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "audio/wav")
    #expect(components.host == "api.deepgram.com")
    #expect(components.path == "/v1/listen")
    #expect(items.contains(URLQueryItem(name: "model", value: "nova-3")))
    #expect(items.contains(URLQueryItem(name: "smart_format", value: "true")))
    #expect(items.contains(URLQueryItem(name: "punctuate", value: "true")))
    #expect(items.contains(URLQueryItem(name: "utterances", value: "true")))
    #expect(items.filter { $0.name == "keyterm" }.count == 2)
    #expect(items.contains(URLQueryItem(name: "keyterm", value: "Layear")))
}

@Test func deepgramProviderMetadata() {
    let provider = DeepgramProvider(apiKey: "sk-test")
    #expect(provider.id == "deepgram.nova-3")
    #expect(provider.isLocal == false)
    if case .wav16kMono = provider.preferredInput {} else { Issue.record("expected .wav16kMono") }
}

// MARK: - AudioPrep

@Test func audioPrepOriginalPassesThroughWithNoOpCleanup() throws {
    let url = URL(fileURLWithPath: "/tmp/layear-does-not-need-to-exist.m4a")
    let prepared = try AudioPrep.prepare(url, as: .original)
    #expect(prepared.url == url)
    prepared.cleanup()  // must not throw, must not touch the original
}

@Test(
    .enabled(if: FFmpeg.isAvailable, "ffmpeg is not on PATH — skipping the wav16kMono conversion test")
)
func audioPrepConvertsToSixteenKilohertzMonoWAVAndCleansUp() throws {
    let input = try FFmpeg.makeSineWAV()
    defer { try? FileManager.default.removeItem(at: input) }
    #expect(FileManager.default.fileExists(atPath: input.path))

    let prepared = try AudioPrep.prepare(input, as: .wav16kMono)
    #expect(prepared.url != input)
    #expect(prepared.url.pathExtension == "wav")
    #expect(FileManager.default.fileExists(atPath: prepared.url.path))

    let size = try FileManager.default.attributesOfItem(atPath: prepared.url.path)[.size] as? Int ?? 0
    #expect(size > 0)

    prepared.cleanup()
    #expect(!FileManager.default.fileExists(atPath: prepared.url.path))
}

@Test(
    .enabled(if: FFmpeg.isAvailable, "ffmpeg is not on PATH — skipping the ffmpeg failure-path test")
)
func audioPrepReportsAudioErrorWhenFFmpegFails() {
    let missing = FileManager.default.temporaryDirectory
        .appendingPathComponent("layear-absent-\(UUID().uuidString).m4a")
    do {
        _ = try AudioPrep.prepare(missing, as: .wav16kMono)
        Issue.record("expected a LayearError")
    } catch let error as LayearError {
        #expect(error.code == .audio)
        #expect(error.hint == "install ffmpeg: brew install ffmpeg")
    } catch {
        Issue.record("expected a LayearError, got \(error)")
    }
}

// MARK: - AppleSpeechProvider

@Test func appleSpeechFactoryMatchesRuntimeAvailability() {
    let provider = AppleSpeechProvider.make()
    if #available(macOS 26, *) {
        let provider = try? #require(provider)
        #expect(provider?.id == "apple.speechtranscriber")
        #expect(provider?.isLocal == true)
        if case .original = provider?.preferredInput { } else { Issue.record("expected .original") }
    } else {
        // Below macOS 26 the factory declines, and the caller raises this at selection time.
        #expect(provider == nil)
        let error = AppleSpeechProvider.unavailableError
        #expect(error.code == .provider)
        #expect(error.message == "on-device STT requires macOS 26")
        #expect(error.hint == "configure Deepgram: layear config set deepgram.api_key <key>")
    }
}

@Test func appleSpeechUnavailableErrorIsActionable() {
    let error = AppleSpeechProvider.unavailableError
    #expect(error.code == .provider)
    #expect(error.message == "on-device STT requires macOS 26")
    #expect(error.hint == "configure Deepgram: layear config set deepgram.api_key <key>")
}
