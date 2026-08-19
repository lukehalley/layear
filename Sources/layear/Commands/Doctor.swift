import ArgumentParser
import Foundation
import LayearKit
import SQLite3

/// Everything that has to be true before `layear sync` can work, checked in
/// the order an operator hits them.
struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check the machine can actually run layear"
    )

    @OptionGroup var options: GlobalOptions

    struct Check: Encodable {
        let name: String
        let pass: Bool
        let detail: String
        let hint: String?

        enum CodingKeys: String, CodingKey { case name, pass, detail, hint }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(name, forKey: .name)
            try c.encode(pass, forKey: .pass)
            try c.encode(detail, forKey: .detail)
            try c.encodeIfPresent(hint, forKey: .hint)
        }
    }

    struct Payload: Encodable {
        let checks: [Check]
        let pass: Bool
    }

    func run() throws {
        let emit = Emit(command: "doctor", options: options)
        try emit.run {
            let config = (try? Config.load()) ?? Config()
            var checks: [Check] = []

            checks.append(Self.macOSCheck(config: config))
            checks.append(Self.recordingsDirCheck())
            checks.append(Self.libraryCheck())
            checks.append(Self.ffmpegCheck(config: config))
            checks.append(contentsOf: Self.secretsChecks(config: config))
            if let claudeCLICheck = Self.claudeCLICheck(config: config) { checks.append(claudeCLICheck) }
            checks.append(Self.outputDirCheck(config: config))
            checks.append(Self.stateDBCheck())
            checks.append(Self.pendingCheck())

            let pass = checks.allSatisfy(\.pass)
            emit.success(Payload(checks: checks, pass: pass)) {
                for check in checks {
                    print("\(check.pass ? "ok  " : "FAIL") \(check.name): \(check.detail)")
                    if let hint = check.hint, !check.pass { print("     hint: \(hint)") }
                }
            }

            if !pass { throw ArgumentParser.ExitCode(rawValue: 1) }
        }
    }

    // MARK: - 1. macOS version

    static func macOSCheck(config: Config) -> Check {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let text = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        let supported = version.majorVersion >= 26

        if supported {
            return Check(name: "macos-version", pass: true, detail: "macOS \(text) supports on-device STT", hint: nil)
        }
        guard config.sttProvider == "apple" else {
            return Check(
                name: "macos-version",
                pass: true,
                detail: "macOS \(text) has no on-device STT, but stt.provider is \(config.sttProvider)",
                hint: nil
            )
        }
        return Check(
            name: "macos-version",
            pass: false,
            detail: "macOS \(text) is below 26, so on-device STT is unavailable",
            hint: "layear config set stt.provider deepgram && layear config set deepgram.api_key <key>"
        )
    }

    // MARK: - 2. Voice Memos directory

    static func recordingsDirCheck() -> Check {
        let dir = AppleLibrary().recordingsDir
        do {
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            return Check(
                name: "voice-memos-dir",
                pass: true,
                detail: "\(dir.path) is readable (\(names.count) entries)",
                hint: nil
            )
        } catch {
            return Check(
                name: "voice-memos-dir",
                pass: false,
                detail: "could not read \(dir.path): \(error.localizedDescription)",
                hint: "grant Full Disk Access to \(hostApp()) (System Settings → Privacy & Security → Full Disk Access)"
            )
        }
    }

    /// The app the operator has to tick in Full Disk Access is not this binary
    /// — it is whatever GUI app owns the shell that ran it. Walk the parent
    /// chain until something lives inside an `.app` bundle.
    static func hostApp() -> String {
        var pid = ProcessInfo.processInfo.processIdentifier
        for _ in 0..<16 {
            guard let info = processInfo(pid: pid) else { break }
            if let range = info.executable.range(of: ".app/Contents/MacOS/") {
                let bundlePath = String(info.executable[info.executable.startIndex..<range.lowerBound]) + ".app"
                return (bundlePath as NSString).lastPathComponent
            }
            guard info.parent > 1 else { break }
            pid = info.parent
        }
        return "your terminal app"
    }

    private static func processInfo(pid: Int32) -> (parent: Int32, executable: String)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-p", String(pid), "-o", "ppid=,comm="]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let line = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }

        // "  1234 /Applications/Ghostty.app/Contents/MacOS/ghostty"
        var remainder = Substring(line)
        while remainder.first == " " { remainder = remainder.dropFirst() }
        guard let space = remainder.firstIndex(of: " "), let parent = Int32(remainder[remainder.startIndex..<space])
        else { return nil }
        let executable = remainder[space...].trimmingCharacters(in: .whitespaces)
        return (parent, executable)
    }

    // MARK: - 3. Voice Memos database

    static func libraryCheck() -> Check {
        do {
            let recordings = try AppleLibrary().fetchRecordings()
            return Check(
                name: "voice-memos-db",
                pass: true,
                detail: "CloudRecordings.db parsed — \(recordings.count) recordings",
                hint: nil
            )
        } catch let error as LayearError {
            return Check(name: "voice-memos-db", pass: false, detail: error.message, hint: error.hint)
        } catch {
            return Check(
                name: "voice-memos-db",
                pass: false,
                detail: "could not read CloudRecordings.db: \(error.localizedDescription)",
                hint: "grant Full Disk Access to \(hostApp()) (System Settings → Privacy & Security → Full Disk Access)"
            )
        }
    }

    // MARK: - 4. ffmpeg

    static func ffmpegCheck(config: Config) -> Check {
        let path = which("ffmpeg")
        if let path {
            return Check(name: "ffmpeg", pass: true, detail: "\(path) — required only for cloud STT", hint: nil)
        }
        if config.sttProvider == "deepgram" {
            return Check(
                name: "ffmpeg",
                pass: false,
                detail: "not found on PATH, and stt.provider is deepgram (which needs 16 kHz mono WAV)",
                hint: "install ffmpeg: brew install ffmpeg"
            )
        }
        return Check(
            name: "ffmpeg",
            pass: true,
            detail: "not found — needed only for Deepgram",
            hint: nil
        )
    }

    static func which(_ tool: String) -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        for directory in path.split(separator: ":") where !directory.isEmpty {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(tool)
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate.path }
        }
        return nil
    }

    // MARK: - 5. Provider secrets

    static func secretsChecks(config: Config) -> [Check] {
        var checks: [Check] = []

        if let key = ProviderFactory.secretKey(forSTT: config.sttProvider) {
            checks.append(secretCheck(key, name: "stt-credentials", provider: config.sttProvider))
        }
        if let provider = config.llmProvider, !provider.isEmpty {
            if let key = ProviderFactory.secretKey(forLLM: provider) {
                checks.append(secretCheck(key, name: "llm-credentials", provider: provider))
            } else {
                checks.append(Check(
                    name: "llm-credentials",
                    pass: true,
                    detail: "\(provider) needs no API key",
                    hint: nil
                ))
            }
        }
        return checks
    }

    private static func secretCheck(_ key: String, name: String, provider: String) -> Check {
        guard Secrets.get(key) != nil else {
            return Check(
                name: name,
                pass: false,
                detail: "no \(key) found in \(Secrets.envName(for: key)) or the Keychain, and \(provider) needs one",
                hint: "layear config set \(key) <key>"
            )
        }
        return Check(name: name, pass: true, detail: "\(key) is set for \(provider)", hint: nil)
    }

    // MARK: - 5b. claude CLI (only when llm.provider is claude-cli)

    static func claudeCLICheck(config: Config) -> Check? {
        guard config.llmProvider == "claude-cli" else { return nil }
        if let path = which("claude") {
            return Check(name: "claude-cli", pass: true, detail: "\(path) is on PATH", hint: nil)
        }
        return Check(
            name: "claude-cli",
            pass: false,
            detail: "claude not found on PATH, and llm.provider is claude-cli",
            hint: "install Claude Code, or: layear config set llm.provider anthropic"
        )
    }

    // MARK: - 6. Output directory

    static func outputDirCheck(config: Config) -> Check {
        let dir = config.outputDirURL
        let probe = dir.appendingPathComponent(".layear-doctor-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("ok".utf8).write(to: probe, options: .atomic)
            try FileManager.default.removeItem(at: probe)
            return Check(name: "output-dir", pass: true, detail: "\(dir.path) is writable", hint: nil)
        } catch {
            try? FileManager.default.removeItem(at: probe)
            return Check(
                name: "output-dir",
                pass: false,
                detail: "could not write to \(dir.path): \(error.localizedDescription)",
                hint: "layear config set output.dir <path>"
            )
        }
    }

    // MARK: - 7. State database

    static func stateDBCheck() -> Check {
        do {
            _ = try StateStore()
        } catch let error as LayearError {
            return Check(name: "state-db", pass: false, detail: error.message, hint: error.hint ?? "check \(LayearPaths.stateDir.path) is writable")
        } catch {
            return Check(
                name: "state-db",
                pass: false,
                detail: "could not open \(LayearPaths.stateDBURL.path): \(error.localizedDescription)",
                hint: "check \(LayearPaths.stateDir.path) is writable"
            )
        }

        let result = integrityCheck(LayearPaths.stateDBURL)
        guard result == "ok" else {
            return Check(
                name: "state-db",
                pass: false,
                detail: "PRAGMA integrity_check returned \"\(result)\"",
                hint: "move \(LayearPaths.stateDBURL.path) aside and rerun layear sync to rebuild it"
            )
        }
        return Check(name: "state-db", pass: true, detail: "\(LayearPaths.stateDBURL.path) opens and passes integrity_check", hint: nil)
    }

    /// Read-only, straight through SQLite: the store deliberately exposes no
    /// escape hatch to the raw connection, and this must not migrate anything.
    private static func integrityCheck(_ url: URL) -> String {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else {
            if handle != nil { sqlite3_close(handle) }
            return "could not open the database"
        }
        defer { sqlite3_close(handle) }

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA integrity_check", -1, &statement, nil) == SQLITE_OK, let statement
        else { return "could not run integrity_check" }
        defer { sqlite3_finalize(statement) }

        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else {
            return "integrity_check returned no rows"
        }
        return String(cString: text)
    }

    // MARK: - 8. Pending iCloud downloads

    static func pendingCheck() -> Check {
        guard let store = try? StateStore(), let rows = try? store.allRecordings() else {
            return Check(name: "pending-icloud", pass: true, detail: "no state db to read yet", hint: nil)
        }
        let pending = rows.filter { $0.readyAt == nil && $0.tombstonedAt == nil }
        return Check(
            name: "pending-icloud",
            pass: true,
            detail: pending.isEmpty
                ? "no recordings waiting on iCloud"
                : "\(pending.count) recording(s) seen but not yet downloaded from iCloud",
            hint: nil
        )
    }
}
