import ArgumentParser

@main
struct Layear: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "layear",
        abstract: "Turn Apple Voice Memos into structured meeting notes",
        subcommands: [
            Sync.self,
            Watch.self,
            List.self,
            Show.self,
            TranscribeFile.self,
            ConfigCmd.self,
            Doctor.self,
            AgentCmd.self,
            Version.self,
        ]
    )
}

extension Layear {
    struct Version: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "version",
            abstract: "Print the layear version"
        )

        func run() throws {
            print("0.1.0-dev")
        }
    }
}
