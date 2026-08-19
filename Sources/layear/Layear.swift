import ArgumentParser

@main
struct Layear: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "layear",
        abstract: "Turn Apple Voice Memos into structured meeting notes",
        subcommands: [Version.self]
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
