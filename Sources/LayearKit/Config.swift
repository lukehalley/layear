import Foundation
import TOMLKit

#if canImport(Security)
import Security
#endif

/// Everything the CLI needs that is not a secret.
///
/// The on-disk form is `config.toml` in `LayearPaths.configDir`, with nested
/// tables matching the dotted key names the `config` subcommand speaks
/// (`stt.provider` lives at `[stt] provider`). A missing file is not an error:
/// it means "all defaults".
public struct Config: Sendable, Equatable {
    public var sttProvider: String
    public var sttLocale: String?
    public var sttKeyterms: [String]
    public var sttDeepgramModel: String
    public var llmProvider: String?
    public var llmModel: String?
    public var llmOllamaHost: String
    public var outputDir: String
    public var watchInterval: Double

    public init(
        sttProvider: String = "apple",
        sttLocale: String? = nil,
        sttKeyterms: [String] = [],
        sttDeepgramModel: String = "nova-3",
        llmProvider: String? = nil,
        llmModel: String? = nil,
        llmOllamaHost: String = "http://127.0.0.1:11434",
        outputDir: String = "~/layear/notes",
        watchInterval: Double = 60
    ) {
        self.sttProvider = sttProvider
        self.sttLocale = sttLocale
        self.sttKeyterms = sttKeyterms
        self.sttDeepgramModel = sttDeepgramModel
        self.llmProvider = llmProvider
        self.llmModel = llmModel
        self.llmOllamaHost = llmOllamaHost
        self.outputDir = outputDir
        self.watchInterval = watchInterval
    }

    public static let fileName = "config.toml"

    /// `outputDir` with `~` expanded, ready to hand to `OutputWriter`.
    public var outputDirURL: URL {
        URL(fileURLWithPath: (outputDir as NSString).expandingTildeInPath)
    }

    /// The locale for transcription: the configured one, or the machine's.
    public var locale: Locale {
        guard let sttLocale, !sttLocale.isEmpty else { return .current }
        return Locale(identifier: sttLocale)
    }

    // MARK: - Keys

    public static let knownKeys: [String] = [
        "stt.provider",
        "stt.locale",
        "stt.keyterms",
        "stt.deepgram.model",
        "llm.provider",
        "llm.model",
        "llm.ollama.host",
        "output.dir",
        "watch.interval",
    ]

    static let sttProviders = ["apple", "deepgram"]
    static let llmProviders = ["anthropic", "openai", "ollama", "claude-cli"]

    public func value(forKey key: String) -> String? {
        switch key {
        case "stt.provider": return sttProvider
        case "stt.locale": return sttLocale
        case "stt.keyterms": return sttKeyterms.isEmpty ? nil : sttKeyterms.joined(separator: ",")
        case "stt.deepgram.model": return sttDeepgramModel
        case "llm.provider": return llmProvider
        case "llm.model": return llmModel
        case "llm.ollama.host": return llmOllamaHost
        case "output.dir": return outputDir
        case "watch.interval": return Self.formatNumber(watchInterval)
        default: return nil
        }
    }

    /// - Note: rejects secret keys outright. `layear config set
    ///   deepgram.api_key <key>` still works — the command routes secret keys
    ///   to the Keychain before it ever reaches here.
    public mutating func set(key: String, value: String) throws {
        if Secrets.keys.contains(key) {
            throw LayearError(
                code: .usage,
                message: "secrets never go in the config file",
                hint: "layear config set \(key) <value> routes to the Keychain automatically"
            )
        }
        switch key {
        case "stt.provider":
            sttProvider = try Self.oneOf(value, Self.sttProviders, key: key)
        case "stt.locale":
            sttLocale = value.isEmpty ? nil : value
        case "stt.keyterms":
            sttKeyterms = Self.splitKeyterms(value)
        case "stt.deepgram.model":
            sttDeepgramModel = try Self.nonEmpty(value, key: key)
        case "llm.provider":
            llmProvider = try Self.oneOf(value, Self.llmProviders, key: key)
        case "llm.model":
            llmModel = value.isEmpty ? nil : value
        case "llm.ollama.host":
            llmOllamaHost = try Self.nonEmpty(value, key: key)
        case "output.dir":
            outputDir = try Self.nonEmpty(value, key: key)
        case "watch.interval":
            guard let seconds = Double(value.trimmingCharacters(in: .whitespaces)), seconds > 0, seconds.isFinite else {
                throw LayearError(
                    code: .usage,
                    message: "watch.interval must be a positive number of seconds, got \"\(value)\"",
                    hint: "layear config set watch.interval 60"
                )
            }
            watchInterval = seconds
        default:
            throw Self.unknownKey(key)
        }
    }

    /// Restores the default for `key`.
    public mutating func unset(key: String) throws {
        if Secrets.keys.contains(key) {
            throw LayearError(
                code: .usage,
                message: "secrets never go in the config file",
                hint: "layear config unset \(key) removes it from the Keychain automatically"
            )
        }
        let defaults = Config()
        switch key {
        case "stt.provider": sttProvider = defaults.sttProvider
        case "stt.locale": sttLocale = defaults.sttLocale
        case "stt.keyterms": sttKeyterms = defaults.sttKeyterms
        case "stt.deepgram.model": sttDeepgramModel = defaults.sttDeepgramModel
        case "llm.provider": llmProvider = defaults.llmProvider
        case "llm.model": llmModel = defaults.llmModel
        case "llm.ollama.host": llmOllamaHost = defaults.llmOllamaHost
        case "output.dir": outputDir = defaults.outputDir
        case "watch.interval": watchInterval = defaults.watchInterval
        default: throw Self.unknownKey(key)
        }
    }

    public static func unknownKey(_ key: String) -> LayearError {
        LayearError(
            code: .usage,
            message: "unknown config key \"\(key)\"",
            hint: "known keys: \((knownKeys + Secrets.keys).joined(separator: ", "))"
        )
    }

    private static func oneOf(_ value: String, _ allowed: [String], key: String) throws -> String {
        let cleaned = value.trimmingCharacters(in: .whitespaces).lowercased()
        guard allowed.contains(cleaned) else {
            throw LayearError(
                code: .usage,
                message: "\(key) must be one of \(allowed.joined(separator: ", ")), got \"\(value)\"",
                hint: "layear config set \(key) \(allowed[0])"
            )
        }
        return cleaned
    }

    private static func nonEmpty(_ value: String, key: String) throws -> String {
        let cleaned = value.trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else {
            throw LayearError(code: .usage, message: "\(key) cannot be empty", hint: "layear config unset \(key) restores the default")
        }
        return cleaned
    }

    static func splitKeyterms(_ value: String) -> [String] {
        value
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    static func formatNumber(_ value: Double) -> String {
        guard value.isFinite else { return String(value) }
        if value == value.rounded(), abs(value) < 1e15 { return String(Int(value)) }
        return String(value)
    }

    // MARK: - Load / save

    public static func load(dir: URL = LayearPaths.configDir) throws -> Config {
        let url = dir.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else { return Config() }

        let table: TOMLTable
        do {
            table = try TOMLTable(string: String(decoding: data, as: UTF8.self))
        } catch {
            throw LayearError(
                code: .usage,
                message: "could not parse \(url.path): \(error)",
                hint: "fix the TOML by hand, or delete the file to start from defaults"
            )
        }

        var config = Config()
        let stt = table["stt"]?.table
        if let provider = stt?["provider"]?.string { config.sttProvider = provider }
        if let locale = stt?["locale"]?.string, !locale.isEmpty { config.sttLocale = locale }
        if let keyterms = stt?["keyterms"]?.array { config.sttKeyterms = keyterms.compactMap(\.string) }
        if let model = stt?["deepgram"]?.table?["model"]?.string { config.sttDeepgramModel = model }

        let llm = table["llm"]?.table
        if let provider = llm?["provider"]?.string, !provider.isEmpty { config.llmProvider = provider }
        if let model = llm?["model"]?.string, !model.isEmpty { config.llmModel = model }
        if let host = llm?["ollama"]?.table?["host"]?.string { config.llmOllamaHost = host }

        if let dirValue = table["output"]?.table?["dir"]?.string { config.outputDir = dirValue }

        if let interval = table["watch"]?.table?["interval"] {
            if let seconds = interval.double { config.watchInterval = seconds }
            else if let seconds = interval.int { config.watchInterval = Double(seconds) }
        }

        return config
    }

    public func save(dir: URL = LayearPaths.configDir) throws {
        let root = TOMLTable()

        let stt = TOMLTable()
        stt["provider"] = sttProvider
        if let sttLocale { stt["locale"] = sttLocale }
        stt["keyterms"] = sttKeyterms
        let deepgram = TOMLTable()
        deepgram["model"] = sttDeepgramModel
        stt["deepgram"] = deepgram
        root["stt"] = stt

        let llm = TOMLTable()
        if let llmProvider { llm["provider"] = llmProvider }
        if let llmModel { llm["model"] = llmModel }
        let ollama = TOMLTable()
        ollama["host"] = llmOllamaHost
        llm["ollama"] = ollama
        root["llm"] = llm

        let output = TOMLTable()
        output["dir"] = outputDir
        root["output"] = output

        let watch = TOMLTable()
        watch["interval"] = watchInterval
        root["watch"] = watch

        let url = dir.appendingPathComponent(Self.fileName)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data((root.convert() + "\n").utf8).write(to: url, options: .atomic)
        } catch {
            throw LayearError(
                code: .unexpected,
                message: "could not write \(url.path): \(error.localizedDescription)",
                hint: "check the directory is writable"
            )
        }
    }
}

/// API keys and other credentials. Never written to `config.toml`.
///
/// Resolution order is environment first, then Keychain, so a CI run or a
/// one-off `LAYEAR_DEEPGRAM_API_KEY=… layear sync` beats whatever is stored.
public enum Secrets {
    public static let keys = ["deepgram.api_key", "anthropic.api_key", "openai.api_key"]

    public static let service = "layear"

    /// `deepgram.api_key` → `LAYEAR_DEEPGRAM_API_KEY`.
    public static func envName(for key: String) -> String {
        "LAYEAR_" + key.replacingOccurrences(of: ".", with: "_").uppercased()
    }

    public static func get(_ key: String) -> String? {
        if let value = ProcessInfo.processInfo.environment[envName(for: key)], !value.isEmpty {
            return value
        }
        return keychainGet(key)
    }

    public static func set(_ key: String, value: String) throws {
        #if canImport(Security)
        let data = Data(value.utf8)
        var query = baseQuery(key)
        query[kSecValueData as String] = data

        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecSuccess { return }
        guard status == errSecDuplicateItem else { throw keychainError(status, key: key, verb: "store") }

        let update = SecItemUpdate(baseQuery(key) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard update == errSecSuccess else { throw keychainError(update, key: key, verb: "update") }
        #else
        throw LayearError(code: .unexpected, message: "the Keychain is only available on macOS")
        #endif
    }

    public static func remove(_ key: String) throws {
        #if canImport(Security)
        let status = SecItemDelete(baseQuery(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw keychainError(status, key: key, verb: "remove")
        }
        #endif
    }

    // MARK: - Keychain

    #if canImport(Security)
    private static func baseQuery(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
    }

    private static func keychainGet(_ key: String) -> String? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty
        else { return nil }
        return value
    }

    private static func keychainError(_ status: OSStatus, key: String, verb: String) -> LayearError {
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
        return LayearError(
            code: .unexpected,
            message: "could not \(verb) \(key) in the Keychain: \(detail)",
            hint: "unlock the login keychain, or set \(envName(for: key)) in the environment instead"
        )
    }
    #else
    private static func keychainGet(_ key: String) -> String? { nil }
    #endif
}

/// The `layear agent <topic>` documents, shipped as a bundle resource.
///
/// Lives here rather than in the CLI target because SwiftPM's generated
/// `Bundle.module` is internal to the target that owns the resources.
public enum AgentDocs {
    private static var directory: URL? {
        Bundle.module.url(forResource: "AgentDocs", withExtension: nil)
    }

    public static func topics() -> [String] {
        guard let directory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return [] }
        return names
            .filter { $0.hasSuffix(".md") }
            .map { String($0.dropLast(3)) }
            .sorted()
    }

    public static func body(topic: String) -> String? {
        guard !topic.contains("/"), let directory else { return nil }
        let url = directory.appendingPathComponent("\(topic).md")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
