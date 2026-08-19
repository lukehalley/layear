import ArgumentParser
import Foundation
import LayearKit

/// Prints the operator documentation shipped inside the binary, so an agent
/// (or a person) can read it without network access or a checkout.
struct AgentCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent",
        abstract: "Print built-in documentation topics"
    )

    @OptionGroup var options: GlobalOptions

    @Argument(help: "A topic name; omit to list them")
    var topic: String?

    struct Topics: Encodable {
        let topics: [String]
    }

    struct Doc: Encodable {
        let topic: String
        let body: String
    }

    func run() throws {
        let emit = Emit(command: "agent", options: options)
        try emit.run {
            let topics = AgentDocs.topics()

            guard let topic else {
                emit.success(Topics(topics: topics)) {
                    if topics.isEmpty {
                        print("no topics are bundled with this build")
                    } else {
                        for name in topics { print(name) }
                    }
                }
                return
            }

            guard let body = AgentDocs.body(topic: topic) else {
                throw LayearError(
                    code: .usage,
                    message: "unknown topic \"\(topic)\"",
                    hint: topics.isEmpty
                        ? "no topics are bundled with this build"
                        : "topics: \(topics.joined(separator: ", "))"
                )
            }

            emit.success(Doc(topic: topic, body: body)) {
                emit.raw(body.hasSuffix("\n") ? body : body + "\n")
            }
        }
    }
}
