import Foundation

/// Runs a local AI CLI in headless mode as an `LLMProvider`. Generic over the
/// binary + argument shape so future presets (codex, gemini) are data, not
/// code — only `CLIProvider.claude` exists today.
public struct CLIProvider: LLMProvider {
    public let id: String
    let binary: String
    let model: String?
    let timeout: TimeInterval

    /// `binary` is injectable so tests can point at a nonexistent name
    /// without touching `PATH` or shelling out to a real CLI.
    init(id: String, binary: String, model: String?, timeout: TimeInterval = 120) {
        self.id = id
        self.binary = binary
        self.model = model
        self.timeout = timeout
    }

    /// Claude Code, run headless (`claude -p`). Rides the user's existing
    /// subscription login — no API key.
    public static func claude(model: String?) -> CLIProvider {
        CLIProvider(id: "claude-cli", binary: "claude", model: model)
    }

    public func complete(system: String, user: String, options: LLMOptions) async throws -> String {
        let scratchDir = try Self.makeScratchDir()
        defer { try? FileManager.default.removeItem(at: scratchDir) }

        // Resolved via `/usr/bin/env <binary>` rather than a manual PATH walk
        // — it's the standard way to invoke a PATH-resolved binary from
        // Process, and a missing binary fails fast with a clean exit 127
        // instead of a Process.run() throw.
        var arguments = [binary, "-p", "--system-prompt", system, "--output-format", "json", "--max-turns", "1", "--tools", ""]
        if let model, !model.isEmpty { arguments += ["--model", model] }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        // A fresh, empty cwd: the CLI silently loads .claude/, CLAUDE.md, and
        // .mcp.json from the invoking working directory, and layear must
        // never leak the user's agent context into a summarisation call.
        process.currentDirectoryURL = scratchDir

        let outcome = try await Self.run(process, stdin: user, timeout: timeout)

        if outcome.status == 127 || Self.looksLikeMissingBinary(outcome.stderr) {
            throw LayearError(
                code: .auth,
                message: "\(binary) CLI not found on PATH",
                hint: "install Claude Code, or configure a cloud provider: layear config set llm.provider anthropic"
            )
        }

        if outcome.timedOut {
            throw LayearError(code: .provider, message: "\(binary) CLI timed out after \(Int(timeout))s")
        }

        if outcome.status != 0 {
            let stderrText = String(decoding: outcome.stderr, as: UTF8.self)
            if Self.looksLikeAuthFailure(stderrText) {
                throw LayearError(
                    code: .auth,
                    message: "\(binary) CLI is not logged in",
                    hint: "run `\(binary) /login`, or configure a cloud provider: layear config set llm.provider anthropic"
                )
            }
            throw LayearError(code: .provider, message: "\(binary) CLI exited \(outcome.status): \(Self.excerpt(outcome.stderr))")
        }

        return try Self.parseEnvelope(outcome.stdout)
    }

    // MARK: - Envelope

    struct Envelope: Decodable {
        let result: String?
        enum CodingKeys: String, CodingKey { case result }
    }

    /// Extracted for testing envelope parsing without a subprocess round-trip.
    static func parseEnvelope(_ data: Data) throws -> String {
        let decoded: Envelope
        do {
            decoded = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw LayearError(code: .provider, message: "claude CLI: could not parse response as JSON: \(excerpt(data))")
        }
        guard let result = decoded.result else {
            throw LayearError(code: .provider, message: "claude CLI: response envelope has no \"result\" field: \(excerpt(data))")
        }
        return result
    }

    // MARK: - Process plumbing

    private struct ProcessOutcome {
        let stdout: Data
        let stderr: Data
        let status: Int32
        let timedOut: Bool
    }

    private static func run(_ process: Process, stdin: String, timeout: TimeInterval) async throws -> ProcessOutcome {
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw LayearError(code: .provider, message: "could not launch the CLI: \(error.localizedDescription)")
        }

        if let data = stdin.data(using: .utf8) {
            stdinPipe.fileHandleForWriting.write(data)
        }
        try? stdinPipe.fileHandleForWriting.close()

        let timedOutFlag = TimeoutFlag()
        let watchdog = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            if process.isRunning {
                timedOutFlag.set()
                process.terminate()
            }
        }

        // Read both pipes concurrently, off the caller's task, so a chatty
        // stderr can't fill its buffer and deadlock the process while we're
        // still draining stdout (or vice versa).
        async let stdoutData = Task.detached { stdoutPipe.fileHandleForReading.readDataToEndOfFile() }.value
        async let stderrData = Task.detached { stderrPipe.fileHandleForReading.readDataToEndOfFile() }.value
        let outData = await stdoutData
        let errData = await stderrData

        process.waitUntilExit()
        watchdog.cancel()

        return ProcessOutcome(stdout: outData, stderr: errData, status: process.terminationStatus, timedOut: timedOutFlag.isSet)
    }

    private final class TimeoutFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    private static func makeScratchDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("layear-cli-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw LayearError(code: .provider, message: "could not create a scratch directory for the CLI provider: \(error.localizedDescription)")
        }
        return dir
    }

    private static func looksLikeMissingBinary(_ stderr: Data) -> Bool {
        String(decoding: stderr, as: UTF8.self).contains("No such file or directory")
    }

    // Simple substring match against Claude Code's documented logged-out
    // error copy ("Not logged in · Please run /login", "Login expired ·
    // Please run /login") — good enough to route the common case to a
    // distinct auth hint without over-fitting to exact wording that may
    // drift between CLI releases.
    private static func looksLikeAuthFailure(_ stderr: String) -> Bool {
        let lowered = stderr.lowercased()
        return lowered.contains("login") || lowered.contains("authenticat")
    }

    private static func excerpt(_ data: Data) -> String {
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > 200 ? String(text.prefix(200)) + "…" : text
    }
}
