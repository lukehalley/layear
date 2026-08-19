import ArgumentParser
import Foundation
import LayearKit

struct Watch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "watch",
        abstract: "Stay resident and process new Voice Memos as they land"
    )

    @OptionGroup var options: GlobalOptions

    func run() async throws {
        let emit = Emit(command: "watch", options: options)
        try await emit.run {
            let config = try Config.load()
            let store = try StateStore()
            let sink = Runtime.eventSink(
                json: options.json,
                quiet: options.isQuiet,
                stream: true,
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

            let library = AppleLibrary()
            let daemon = WatchDaemon(
                pipeline: Pipeline(deps: deps),
                recordingsDir: library.recordingsDir,
                interval: config.watchInterval
            )
            try await daemon.run()
        }
    }
}
