import ArgumentParser
import Foundation
import LayearKit

/// Prints a recording's JSON sidecar verbatim.
///
/// The sidecar is already the machine-readable form, so `--json` changes
/// nothing here: there is no second rendering to choose between.
struct Show: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Print one recording's JSON sidecar"
    )

    @OptionGroup var options: GlobalOptions

    @Argument(help: "A layear id, or any unique prefix of one")
    var id: String

    func run() throws {
        let emit = Emit(command: "show", options: options)
        try emit.run {
            let config = try Config.load()
            let store = try StateStore()
            let recording = try Self.resolve(id: id, store: store)

            guard let render = try store.currentRun(recordingID: recording.id, stage: .render),
                  render.status == .succeeded,
                  let notePath = render.artifactPath
            else {
                throw LayearError(
                    code: .nothingToDo,
                    message: "not processed yet",
                    hint: "layear sync"
                )
            }

            let sidecarPath = (notePath as NSString).deletingPathExtension + ".json"
            let url = config.outputDirURL.appendingPathComponent(sidecarPath)
            guard let data = try? Data(contentsOf: url) else {
                throw LayearError(
                    code: .nothingToDo,
                    message: "no sidecar at \(url.path)",
                    hint: "layear sync rewrites it"
                )
            }

            var text = String(decoding: data, as: UTF8.self)
            if !text.hasSuffix("\n") { text += "\n" }
            emit.raw(text)
        }
    }

    static func resolve(id: String, store: StateStore) throws -> RecordingRow {
        let needle = id.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else {
            throw LayearError(code: .usage, message: "no id given", hint: "layear list shows the ids")
        }

        if let exact = try store.recording(appleUUID: needle) { return exact }

        let matches = try store.allRecordings().filter {
            $0.meta.appleUUID.lowercased().hasPrefix(needle.lowercased())
        }
        switch matches.count {
        case 1:
            return matches[0]
        case 0:
            throw LayearError(
                code: .usage,
                message: "no recording matches \"\(needle)\"",
                hint: "layear list shows the ids"
            )
        default:
            let sample = matches.prefix(5).map { Runtime.shortID($0.meta.appleUUID) }.joined(separator: ", ")
            throw LayearError(
                code: .usage,
                message: "\"\(needle)\" matches \(matches.count) recordings (\(sample))",
                hint: "use more of the id"
            )
        }
    }
}
