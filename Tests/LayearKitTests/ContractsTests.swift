import Foundation
import Testing
@testable import LayearKit

@Test func exitCodePartialIsSeven() {
    #expect(ExitCode.partial.rawValue == 7)
}

@Test func transcriptRoundTripsWithNilSpeakerAsExplicitNull() throws {
    let segment = Segment(start: 0.0, end: 1.5, text: "hello world", speaker: nil)
    let transcript = Transcript(provider: "test", language: "en", segments: [segment], costUSD: 0.0)

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(transcript)
    let json = String(decoding: data, as: UTF8.self)

    #expect(json.contains("\"speaker\":null"))

    let decoder = JSONDecoder()
    let decoded = try decoder.decode(Transcript.self, from: data)
    #expect(decoded == transcript)
    #expect(decoded.segments.first?.speaker == nil)
}
