import ArgumentParser
import Foundation
import LayearKit

/// `layear config get|set|unset`.
///
/// Secret keys and plain keys share one namespace on purpose: an operator
/// should not have to know which of them lives in the Keychain and which in
/// `config.toml`. The routing happens here.
struct ConfigCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Read and write layear's configuration",
        subcommands: [Get.self, SetValue.self, Unset.self],
        defaultSubcommand: Get.self
    )

    static func isSecret(_ key: String) -> Bool { Secrets.keys.contains(key) }

    static func validate(key: String) throws {
        guard Config.knownKeys.contains(key) || isSecret(key) else {
            throw Config.unknownKey(key)
        }
    }

    /// A secret is never echoed — only whether one is present.
    static func secretDisplay(_ key: String) -> String {
        Secrets.get(key) == nil ? "<unset>" : "<set>"
    }

    // MARK: - get

    struct Get: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "get",
            abstract: "Print one config value, or every one"
        )

        @OptionGroup var options: GlobalOptions

        @Argument(help: "A config key; omit to print them all")
        var key: String?

        struct Entry: Encodable {
            let key: String
            let value: String?

            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(key, forKey: .key)
                try c.encode(value, forKey: .value)
            }

            enum CodingKeys: String, CodingKey { case key, value }
        }

        struct Listing: Encodable {
            let values: [Entry]
        }

        func run() throws {
            let emit = Emit(command: "config get", options: options)
            try emit.run {
                let config = try Config.load()

                guard let key else {
                    let entries =
                        Config.knownKeys.map { Entry(key: $0, value: config.value(forKey: $0)) }
                        + Secrets.keys.map { Entry(key: $0, value: ConfigCmd.secretDisplay($0)) }
                    emit.success(Listing(values: entries)) {
                        let width = entries.map(\.key.count).max() ?? 0
                        for entry in entries {
                            let padded = entry.key.padding(toLength: width, withPad: " ", startingAt: 0)
                            print("\(padded)  \(entry.value ?? "<unset>")")
                        }
                    }
                    return
                }

                try ConfigCmd.validate(key: key)
                let value = ConfigCmd.isSecret(key) ? ConfigCmd.secretDisplay(key) : config.value(forKey: key)
                emit.success(Entry(key: key, value: value)) {
                    print(value ?? "<unset>")
                }
            }
        }
    }

    // MARK: - set

    /// Named `SetValue` so the subcommand does not shadow `Swift.Set` inside
    /// this file; `commandName` keeps the CLI spelling as `set`.
    struct SetValue: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "set",
            abstract: "Set one config value"
        )

        @OptionGroup var options: GlobalOptions

        @Argument(help: "A config key")
        var key: String

        @Argument(help: "The value to store")
        var value: String

        func run() throws {
            let emit = Emit(command: "config set", options: options)
            try emit.run {
                try ConfigCmd.validate(key: key)

                if ConfigCmd.isSecret(key) {
                    guard !value.isEmpty else {
                        throw LayearError(
                            code: .usage,
                            message: "\(key) cannot be empty",
                            hint: "layear config unset \(key) removes it"
                        )
                    }
                    try Secrets.set(key, value: value)
                    emit.success(Get.Entry(key: key, value: "<set>")) { print("set \(key) (Keychain)") }
                    return
                }

                var config = try Config.load()
                try config.set(key: key, value: value)
                try config.save()
                emit.success(Get.Entry(key: key, value: config.value(forKey: key))) {
                    print("set \(key) = \(config.value(forKey: key) ?? "<unset>")")
                }
            }
        }
    }

    // MARK: - unset

    struct Unset: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "unset",
            abstract: "Restore one config value to its default"
        )

        @OptionGroup var options: GlobalOptions

        @Argument(help: "A config key")
        var key: String

        func run() throws {
            let emit = Emit(command: "config unset", options: options)
            try emit.run {
                try ConfigCmd.validate(key: key)

                if ConfigCmd.isSecret(key) {
                    try Secrets.remove(key)
                    emit.success(Get.Entry(key: key, value: "<unset>")) { print("unset \(key) (Keychain)") }
                    return
                }

                var config = try Config.load()
                try config.unset(key: key)
                try config.save()
                emit.success(Get.Entry(key: key, value: config.value(forKey: key))) {
                    print("unset \(key)")
                }
            }
        }
    }
}
