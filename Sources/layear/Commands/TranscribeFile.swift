import ArgumentParser
import AVFoundation
import Foundation
import LayearKit

/// One-off transcription of any audio file.
///
/// Deliberately bypasses the state db and the notes directory: nothing is
/// recorded, nothing is written, so this is safe to point at a file that has
/// nothing to do with Voice Memos.
struct TranscribeFile: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "transcribe",
        abstract: "Transcribe one audio file and print the result"
    )

    @OptionGroup var options: GlobalOptions

    @Argument(help: "Path to an audio file")
    var file: String

    func run() async throws {
        let emit = Emit(command: "transcribe", options: options)
        try await emit.run {
            let config = try Config.load()
            let url = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)

            guard FileManager.default.fileExists(atPath: url.path) else {
                throw LayearError(
                    code: .usage,
                    message: "no file at \(url.path)",
                    hint: "layear transcribe <path-to-audio>"
                )
            }

            guard let stt = try ProviderFactory.stt(config: config) else {
                throw AppleSpeechProvider.unavailableError
            }

            let prepared = try AudioPrep.prepare(url, as: stt.preferredInput)
            defer { prepared.cleanup() }

            let request = TranscriptionRequest(
                audioURL: prepared.url,
                locale: config.locale,
                keyterms: config.sttKeyterms,
                durationHint: Self.duration(of: url)
            )
            let transcript = try await stt.transcribe(request)

            emit.success(transcript) {
                for segment in transcript.segments {
                    print("[\(Runtime.timecode(segment.start))] \(segment.text)")
                }
            }
        }
    }

    /// Best effort — the hint only feeds Deepgram's cost estimate, and a file
    /// AVFoundation cannot open will fail in the provider anyway.
    private static func duration(of url: URL) -> TimeInterval {
        guard let file = try? AVAudioFile(forReading: url) else { return 0 }
        let rate = file.processingFormat.sampleRate
        guard rate > 0 else { return 0 }
        return Double(file.length) / rate
    }
}
