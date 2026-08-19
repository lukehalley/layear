import Foundation
import Speech
import AVFoundation

struct Fail: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

@available(macOS 26, *)
func transcribeNew(url: URL, locale: Locale) async throws -> String {
    let supported = await SpeechTranscriber.supportedLocales
    FileHandle.standardError.write("supported: \(supported.map(\.identifier).sorted().joined(separator: ","))\n".data(using: .utf8)!)
    guard let match = supported.first(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) })
            ?? supported.first(where: { $0.language.languageCode == locale.language.languageCode }) else {
        throw Fail("no supported locale for \(locale.identifier)")
    }
    let transcriber = SpeechTranscriber(locale: match,
                                        transcriptionOptions: [],
                                        reportingOptions: [],
                                        attributeOptions: [])
    if let req = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
        FileHandle.standardError.write("downloading speech assets…\n".data(using: .utf8)!)
        try await req.downloadAndInstall()
    }
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    let file = try AVAudioFile(forReading: url)

    let collector = Task<String, Error> {
        var out = ""
        for try await result in transcriber.results where result.isFinal {
            out += String(result.text.characters)
            out += " "
        }
        return out
    }
    if let last = try await analyzer.analyzeSequence(from: file) {
        try await analyzer.finalizeAndFinish(through: last)
    } else {
        await analyzer.cancelAndFinishNow()
    }
    return try await collector.value
}

func transcribeOld(url: URL, locale: Locale) async throws -> String {
    let status = await withCheckedContinuation { c in
        SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
    }
    guard status == .authorized else { throw Fail("speech auth status \(status.rawValue) (need 3=authorized)") }
    guard let rec = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer() else {
        throw Fail("no recognizer for \(locale.identifier)")
    }
    FileHandle.standardError.write("onDevice supported: \(rec.supportsOnDeviceRecognition)\n".data(using: .utf8)!)
    let req = SFSpeechURLRecognitionRequest(url: url)
    req.requiresOnDeviceRecognition = true
    req.shouldReportPartialResults = false
    req.addsPunctuation = true
    return try await withCheckedThrowingContinuation { c in
        var resumed = false
        rec.recognitionTask(with: req) { result, error in
            if resumed { return }
            if let error {
                resumed = true
                c.resume(throwing: error)
            } else if let result, result.isFinal {
                resumed = true
                c.resume(returning: result.bestTranscription.formattedString)
            }
        }
    }
}

@main
struct Bakeoff {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 3, ["new", "old"].contains(args[1]) else {
            print("usage: bakeoff new|old <audio-file> [locale]")
            exit(2)
        }
        let engine = args[1]
        let url = URL(fileURLWithPath: args[2])
        let locale = Locale(identifier: args.count > 3 ? args[3] : "en-AU")
        let start = Date()
        do {
            let text: String
            if engine == "new" {
                guard #available(macOS 26, *) else { throw Fail("SpeechAnalyzer needs macOS 26+") }
                text = try await transcribeNew(url: url, locale: locale)
            } else {
                text = try await transcribeOld(url: url, locale: locale)
            }
            let secs = Date().timeIntervalSince(start)
            let outPath = args[2] + ".\(engine).txt"
            try text.write(toFile: outPath, atomically: true, encoding: .utf8)
            print(#"{"engine":"\#(engine)","secs":\#(String(format: "%.1f", secs)),"chars":\#(text.count),"out":"\#(outPath)"}"#)
        } catch {
            let secs = Date().timeIntervalSince(start)
            print(#"{"engine":"\#(engine)","secs":\#(String(format: "%.1f", secs)),"error":"\#(String(describing: error).replacingOccurrences(of: "\"", with: "'"))"}"#)
            exit(1)
        }
        exit(0)
    }
}
