import ArgumentParser
import Foundation
import LayearKit

/// `ScanSummary` is a LayearKit type and stays non-Codable; this is its wire form.
struct ScanSummaryPayload: Encodable {
    let seen: Int
    let ready: Int
    let processed: Int
    let failed: Int
}

struct Sync: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sync",
        abstract: "Process every ready Voice Memo once, then exit"
    )

    @OptionGroup var options: GlobalOptions

    func run() async throws {
        let emit = Emit(command: "sync", options: options)
        try await emit.run {
            let config = try Config.load()
            let store = try StateStore()
            let sink = Runtime.eventSink(
                json: options.json,
                quiet: options.isQuiet,
                stream: false,
                titles: Runtime.titles(store)
            )

            let deps = PipelineDeps(
                library: AppleLibrary(),
                store: store,
                stt: try ProviderFactory.stt(config: config),
                llm: try ProviderFactory.llm(config: config),
                output: OutputWriter(notesDir: config.outputDirURL),
                events: sink,
                sttLocale: config.locale,
                sttKeyterms: config.sttKeyterms
            )

            let summary = await Pipeline(deps: deps).scan()
            let payload = ScanSummaryPayload(
                seen: summary.seen,
                ready: summary.ready,
                processed: summary.processed,
                failed: summary.failed
            )

            emit.success(payload) {
                print("seen \(summary.seen), ready \(summary.ready), processed \(summary.processed), failed \(summary.failed)")
            }

            try Emit.exit(summary.exitCode)
        }
    }
}
