import Foundation

/// Gets a recording into the shape a provider wants before handing it over.
public enum AudioPrep {
    private static let missingFFmpegHint = "install ffmpeg: brew install ffmpeg"

    /// `.original` passes the file straight through and the returned cleanup is a no-op.
    /// `.wav16kMono` transcodes to a temporary 16 kHz mono WAV; the cleanup deletes it.
    ///
    /// The caller owns the cleanup and should run it once the audio has been consumed.
    public static func prepare(_ url: URL, as input: AudioInput) throws -> (url: URL, cleanup: @Sendable () -> Void) {
        switch input {
        case .original:
            return (url, {})
        case .wav16kMono:
            let output = FileManager.default.temporaryDirectory
                .appendingPathComponent("layear-\(UUID().uuidString).wav")
            do {
                try convert(url, to: output)
            } catch {
                try? FileManager.default.removeItem(at: output)
                throw error
            }
            return (output, { try? FileManager.default.removeItem(at: output) })
        }
    }

    private static func convert(_ input: URL, to output: URL) throws {
        let arguments = ["ffmpeg", "-i", input.path, "-ar", "16000", "-ac", "1", "-y", output.path]

        let process = Process()
        // /usr/bin/env resolves ffmpeg on PATH, so a Homebrew or MacPorts install both work
        // without hard-coding a prefix.
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments

        let errPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw LayearError(
                code: .audio,
                message: "could not run ffmpeg: \(error.localizedDescription)",
                hint: missingFFmpegHint
            )
        }

        // Read to EOF before waiting so ffmpeg cannot block on a full pipe.
        let stderrData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            // /usr/bin/env exits 127 when the command is not on PATH.
            let detail = process.terminationStatus == 127
                ? "ffmpeg was not found on PATH"
                : "ffmpeg exited \(process.terminationStatus): \(tail(stderrData))"
            throw LayearError(
                code: .audio,
                message: "could not convert \(input.lastPathComponent) to 16 kHz mono WAV — \(detail)",
                hint: missingFFmpegHint
            )
        }

        guard FileManager.default.fileExists(atPath: output.path) else {
            throw LayearError(
                code: .audio,
                message: "ffmpeg reported success but wrote no output for \(input.lastPathComponent)",
                hint: missingFFmpegHint
            )
        }
    }

    /// The last few lines of ffmpeg's stderr — where its actual complaint lives.
    private static func tail(_ data: Data, lines: Int = 3, limit: Int = 400) -> String {
        let text = String(decoding: data, as: UTF8.self)
        let kept = text.split(separator: "\n", omittingEmptySubsequences: true).suffix(lines).joined(separator: " ")
        let trimmed = kept.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "no stderr output" }
        return trimmed.count <= limit ? trimmed : String(trimmed.prefix(limit)) + "…"
    }
}
