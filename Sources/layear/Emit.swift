import ArgumentParser
import Foundation
import LayearKit

/// The one place a command writes to stdout or stderr.
///
/// `--json` puts a command under a single-envelope contract: exactly one
/// object on stdout, `{"schema_version":"1","command":…,"data":…}` on success
/// or `{"schema_version":"1","code":…,"slug":…,"message":…,"hint":…}` on
/// stderr on failure. Human mode is whatever the command's renderer prints.
struct Emit {
    let command: String
    let json: Bool
    let quiet: Bool

    init(command: String, options: GlobalOptions) {
        self.command = command
        self.json = options.json
        self.quiet = options.isQuiet
    }

    // MARK: - Success

    private struct Envelope<T: Encodable>: Encodable {
        let schemaVersion = "1"
        let command: String
        let data: T

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case command
            case data
        }
    }

    /// - Parameter human: rendered when not in `--json` mode. `--quiet`
    ///   suppresses progress, not the result the command was asked for, so a
    ///   quiet run still prints this.
    func success(_ data: some Encodable, human: () -> Void) {
        guard json else {
            human()
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let bytes = try? encoder.encode(Envelope(command: command, data: data)),
              let line = String(data: bytes, encoding: .utf8)
        else {
            Self.stderr("layear: could not encode the \(command) result")
            return
        }
        print(line)
    }

    /// Prints on stdout regardless of `--quiet` — the command's whole point is
    /// this text (`show`, `agent <topic>`, `transcribe`).
    func raw(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    // MARK: - Failure

    private struct ErrorEnvelope: Encodable {
        let schemaVersion = "1"
        let code: Int32
        let slug: String
        let message: String
        let hint: String?

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case code
            case slug
            case message
            case hint
        }
    }

    /// Prints the error, then hands back the process exit code to throw.
    /// Errors always go to stderr, in both modes and regardless of `--quiet`.
    func failure(_ error: LayearError) -> ArgumentParser.ExitCode {
        if json {
            let envelope = ErrorEnvelope(
                code: error.code.rawValue,
                slug: error.code.slug,
                message: error.message,
                hint: error.hint
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            if let bytes = try? encoder.encode(envelope), let line = String(data: bytes, encoding: .utf8) {
                Self.stderr(line)
            } else {
                Self.stderr("layear: \(error.message)")
            }
        } else {
            Self.stderr("layear: \(error.message)")
            if let hint = error.hint { Self.stderr("  hint: \(hint)") }
        }
        return ArgumentParser.ExitCode(rawValue: error.code.rawValue)
    }

    static func stderr(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    /// Wraps a command body so every escaping error is a `LayearError` that has
    /// already been printed, and the process exits on its semantic code.
    func run(_ body: () throws -> Void) throws {
        do {
            try body()
        } catch let error as ArgumentParser.ExitCode {
            throw error
        } catch let error as LayearError {
            throw failure(error)
        } catch {
            throw failure(LayearError(code: .unexpected, message: "\(error)"))
        }
    }

    func run(_ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch let error as ArgumentParser.ExitCode {
            throw error
        } catch let error as LayearError {
            throw failure(error)
        } catch {
            throw failure(LayearError(code: .unexpected, message: "\(error)"))
        }
    }

    /// Exits with a LayearKit code without printing anything more (the command
    /// already reported what happened).
    static func exit(_ code: LayearKit.ExitCode) throws {
        guard code != .ok else { return }
        throw ArgumentParser.ExitCode(rawValue: code.rawValue)
    }
}
