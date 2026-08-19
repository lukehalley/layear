import ArgumentParser
import Foundation
import LayearKit

/// Flags every subcommand accepts.
///
/// v0.1 never prompts and never colours its output, so `--non-interactive` and
/// `--no-color` are accepted and recorded but only `--json` / `--quiet` change
/// what is printed. They exist now so scripts written against v0.1 keep working.
struct GlobalOptions: ParsableArguments {
    @Flag(name: .customLong("json"), help: "Emit one JSON envelope instead of human output")
    var json = false

    @Flag(name: .customLong("quiet"), help: "Suppress progress output")
    var quiet = false

    @Flag(name: .customLong("non-interactive"), help: "Never prompt; implies --quiet")
    var nonInteractive = false

    @Flag(name: .customLong("no-color"), help: "Disable coloured output")
    var noColor = false

    init() {}

    var isQuiet: Bool { quiet || nonInteractive }
}

/// Assembling the pieces a scan runs on. Shared by `sync` and `watch`, which
/// differ only in how often they call `Pipeline.scan()`.
enum Runtime {
    static func makeDeps(config: Config, events: @escaping EventSink) throws -> PipelineDeps {
        PipelineDeps(
            library: AppleLibrary(),
            store: try StateStore(),
            stt: try ProviderFactory.stt(config: config),
            llm: try ProviderFactory.llm(config: config),
            output: OutputWriter(notesDir: config.outputDirURL),
            events: events
        )
    }

    /// A uuid → display title map, so the human event lines can name a
    /// recording rather than print a bare uuid. Captured by value because the
    /// event sink is `@Sendable` and `StateStore` is not.
    static func titles(_ store: StateStore) -> [String: String] {
        let rows = (try? store.allRecordings()) ?? []
        var map: [String: String] = [:]
        for row in rows {
            if let title = row.meta.title, !title.isEmpty { map[row.meta.appleUUID] = title }
        }
        return map
    }

    static func shortID(_ id: String) -> String { String(id.prefix(8)) }

    /// The event sink a pipeline run uses.
    ///
    /// `--json` on `sync` drops events entirely: that command's contract is one
    /// envelope on stdout. `watch` has no envelope, so `--json` there means the
    /// NDJSON event stream. Human mode is one terse line per interesting event.
    static func eventSink(json: Bool, quiet: Bool, stream: Bool, titles: [String: String]) -> EventSink {
        if json {
            guard stream else { return { _ in } }
            return { event in print(event.jsonLine()) }
        }
        guard !quiet else {
            // Errors still surface: a silent failure is the one thing --quiet
            // must not buy you.
            return { event in
                guard event.event == "error" else { return }
                Emit.stderr("layear: \(event.message ?? "unknown error")")
                if let hint = event.hint { Emit.stderr("  hint: \(hint)") }
            }
        }
        return { event in
            let name = event.id.map { titles[$0] ?? shortID($0) } ?? ""
            switch event.event {
            case "recording_seen":
                print("seen \(event.title ?? name)")
            case "stage_finished":
                let stage = event.stage ?? "stage"
                if event.status == "succeeded" {
                    print("✓ \(pastTense(stage)) \(name)")
                } else {
                    print("✗ \(stage) failed \(name)")
                }
            case "note_written":
                print("  → \(event.path ?? "")")
            case "error":
                Emit.stderr("layear: \(event.message ?? "unknown error")")
                if let hint = event.hint { Emit.stderr("  hint: \(hint)") }
            default:
                break
            }
        }
    }

    private static func pastTense(_ stage: String) -> String {
        switch stage {
        case "transcribe": "transcribed"
        case "summarise": "summarised"
        case "render": "wrote note for"
        default: stage
        }
    }

    /// `m:ss`, or `h:mm:ss` past an hour.
    static func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    /// `mm:ss` timecode for transcript segment prefixes.
    static func timecode(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }

    static func localDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    static func iso8601(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }
}
