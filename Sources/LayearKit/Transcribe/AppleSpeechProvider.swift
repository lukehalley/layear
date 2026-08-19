import AVFoundation
import CoreMedia
import Foundation
import Speech

/// On-device speech-to-text backed by `SpeechAnalyzer` / `SpeechTranscriber`.
///
/// The Speech analysis API only exists from macOS 26, so every call into it sits behind an
/// availability guard. The type itself stays available at the package's deployment target so
/// `make()` can be called unconditionally during provider selection and answer "no" cleanly.
public struct AppleSpeechProvider: TranscriptionProvider {
    public let id = "apple.speechtranscriber"
    public let isLocal = true
    public let preferredInput: AudioInput = .original

    public init() {}

    /// The error to surface when on-device STT was asked for but the OS cannot provide it.
    ///
    /// Provider selection raises this instead of returning a provider that would fail later,
    /// so the operator gets the remedy (Deepgram) at the point they chose the local path.
    public static var unavailableError: LayearError {
        LayearError(
            code: .provider,
            message: "on-device STT requires macOS 26",
            hint: "configure Deepgram: layear config set deepgram.api_key <key>"
        )
    }

    /// Returns `nil` below macOS 26. Callers turn that `nil` into `unavailableError`.
    public static func make() -> (any TranscriptionProvider)? {
        if #available(macOS 26, *) { return AppleSpeechProvider() }
        return nil
    }

    public func transcribe(_ req: TranscriptionRequest) async throws -> Transcript {
        guard #available(macOS 26, *) else { throw Self.unavailableError }
        return try await Self.analyse(req, providerID: id)
    }

    // MARK: - macOS 26 implementation

    @available(macOS 26, *)
    private static func analyse(_ req: TranscriptionRequest, providerID: String) async throws -> Transcript {
        let locale = try await matchedLocale(for: req.locale)
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )

        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        } catch {
            throw LayearError(
                code: .provider,
                message: "could not install the on-device speech model for \(locale.identifier(.bcp47)): \(error.localizedDescription)",
                hint: "check disk space and network, then retry; or use Deepgram: layear config set deepgram.api_key <key>"
            )
        }

        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: req.audioURL)
        } catch {
            throw LayearError(
                code: .audio,
                message: "could not read audio at \(req.audioURL.path): \(error.localizedDescription)",
                hint: "confirm the file exists and is a decodable audio format"
            )
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let results = transcriber.results
        let collector = Task { try await collectSegments(from: results) }

        do {
            if let last = try await analyzer.analyzeSequence(from: file) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            collector.cancel()
            throw LayearError(
                code: .provider,
                message: "on-device transcription failed: \(error.localizedDescription)",
                hint: "retry, or fall back to Deepgram: layear config set deepgram.api_key <key>"
            )
        }

        let segments: [Segment]
        do {
            segments = try await collector.value
        } catch {
            throw LayearError(
                code: .provider,
                message: "on-device transcription produced no usable results: \(error.localizedDescription)",
                hint: "retry, or fall back to Deepgram: layear config set deepgram.api_key <key>"
            )
        }

        return Transcript(
            provider: providerID,
            language: locale.identifier(.bcp47),
            segments: segments,
            costUSD: 0
        )
    }

    /// Prefer an exact BCP-47 match, then any model for the same language.
    @available(macOS 26, *)
    private static func matchedLocale(for requested: Locale) async throws -> Locale {
        let supported = await SpeechTranscriber.supportedLocales
        let wanted = requested.identifier(.bcp47)
        let match = supported.first { $0.identifier(.bcp47) == wanted }
            ?? supported.first { $0.language.languageCode == requested.language.languageCode }
        guard let match else {
            throw LayearError(
                code: .provider,
                message: "no on-device speech model supports locale \(wanted)",
                hint: "pick a supported locale, or use Deepgram: layear config set deepgram.api_key <key>"
            )
        }
        return match
    }

    @available(macOS 26, *)
    private static func collectSegments<S: AsyncSequence & Sendable>(
        from results: S
    ) async throws -> [Segment] where S.Element == SpeechTranscriber.Result {
        var segments: [Segment] = []
        var cursor = 0.0
        for try await result in results where result.isFinal {
            let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let span = bounds(of: result.range, cursor: &cursor)
            segments.append(Segment(start: span.start, end: span.end, text: text, speaker: nil))
        }
        return segments
    }

    /// Convert a result's `CMTimeRange` to seconds.
    ///
    /// A result whose range is missing or non-numeric collapses onto the running cursor rather
    /// than throwing, so a single attribute gap cannot lose a whole transcript or reorder it.
    @available(macOS 26, *)
    private static func bounds(of range: CMTimeRange, cursor: inout Double) -> (start: Double, end: Double) {
        guard range.start.isNumeric, range.duration.isNumeric else { return (cursor, cursor) }
        let start = max(CMTimeGetSeconds(range.start), 0)
        let end = start + max(CMTimeGetSeconds(range.duration), 0)
        guard start.isFinite, end.isFinite else { return (cursor, cursor) }
        cursor = max(cursor, end)
        return (start, end)
    }
}
