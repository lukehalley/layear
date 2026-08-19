import Foundation
import Testing

@testable import LayearKit

// MARK: - Fixtures

private func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("layear-config-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// The code on a thrown `LayearError`, or nil if `body` did not throw one.
private func thrownCode(_ body: () throws -> Void) -> LayearKit.ExitCode? {
    do {
        try body()
        return nil
    } catch let error as LayearError {
        return error.code
    } catch {
        return nil
    }
}

// MARK: - Defaults

@Test func loadWithNoFileGivesDefaults() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let config = try Config.load(dir: dir)
    #expect(config == Config())
    #expect(config.sttProvider == "apple")
    #expect(config.sttLocale == nil)
    #expect(config.sttKeyterms.isEmpty)
    #expect(config.sttDeepgramModel == "nova-3")
    #expect(config.llmProvider == nil)
    #expect(config.llmModel == nil)
    #expect(config.llmOllamaHost == "http://127.0.0.1:11434")
    #expect(config.outputDir == "~/layear/notes")
    #expect(config.watchInterval == 60)
}

@Test func defaultsSurviveASaveAndReload() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    try Config().save(dir: dir)
    #expect(try Config.load(dir: dir) == Config())
}

// MARK: - Round trip

@Test func saveThenLoadPreservesEveryKey() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let written = Config(
        sttProvider: "deepgram",
        sttLocale: "en-AU",
        sttKeyterms: ["Vertical AI", "layear", "Deepgram"],
        sttDeepgramModel: "nova-2",
        llmProvider: "openai",
        llmModel: "gpt-4o-mini",
        llmOllamaHost: "http://192.168.1.10:11434",
        outputDir: "/tmp/notes",
        watchInterval: 12.5
    )
    try written.save(dir: dir)

    let read = try Config.load(dir: dir)
    #expect(read == written)
    for key in Config.knownKeys {
        #expect(read.value(forKey: key) == written.value(forKey: key), "key \(key)")
    }
}

@Test func saveCreatesTheConfigDirectory() throws {
    let parent = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: parent) }
    let dir = parent.appendingPathComponent("nested/config")

    try Config(outputDir: "/tmp/x").save(dir: dir)
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("config.toml").path))
    #expect(try Config.load(dir: dir).outputDir == "/tmp/x")
}

@Test func theSavedFileUsesNestedTables() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    try Config(sttLocale: "en-GB", llmProvider: "ollama").save(dir: dir)
    let toml = try String(contentsOf: dir.appendingPathComponent("config.toml"), encoding: .utf8)

    for table in ["[stt]", "[stt.deepgram]", "[llm]", "[llm.ollama]", "[output]", "[watch]"] {
        #expect(toml.contains(table), "expected \(table) in:\n\(toml)")
    }
}

// MARK: - set / value / unset

@Test func settingEveryKnownKeyRoundTripsThroughDisk() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let inputs: [String: String] = [
        "stt.provider": "deepgram",
        "stt.locale": "fr-FR",
        "stt.keyterms": "alpha,beta",
        "stt.deepgram.model": "nova-2",
        "llm.provider": "anthropic",
        "llm.model": "claude-sonnet-5",
        "llm.ollama.host": "http://localhost:9999",
        "output.dir": "/tmp/layear-notes",
        "watch.interval": "30",
    ]

    var config = Config()
    for key in Config.knownKeys {
        try config.set(key: key, value: inputs[key]!)
    }
    try config.save(dir: dir)

    let read = try Config.load(dir: dir)
    #expect(read.value(forKey: "stt.provider") == "deepgram")
    #expect(read.value(forKey: "stt.locale") == "fr-FR")
    #expect(read.value(forKey: "stt.keyterms") == "alpha,beta")
    #expect(read.value(forKey: "stt.deepgram.model") == "nova-2")
    #expect(read.value(forKey: "llm.provider") == "anthropic")
    #expect(read.value(forKey: "llm.model") == "claude-sonnet-5")
    #expect(read.value(forKey: "llm.ollama.host") == "http://localhost:9999")
    #expect(read.value(forKey: "output.dir") == "/tmp/layear-notes")
    #expect(read.value(forKey: "watch.interval") == "30")
}

@Test func keytermsSplitOnCommasAndDropBlanks() throws {
    var config = Config()
    try config.set(key: "stt.keyterms", value: " alpha , beta ,, gamma ")
    #expect(config.sttKeyterms == ["alpha", "beta", "gamma"])
    #expect(config.value(forKey: "stt.keyterms") == "alpha,beta,gamma")

    try config.set(key: "stt.keyterms", value: "")
    #expect(config.sttKeyterms.isEmpty)
    #expect(config.value(forKey: "stt.keyterms") == nil)
}

@Test func watchIntervalRejectsNonNumbers() throws {
    var config = Config()
    #expect(thrownCode { try config.set(key: "watch.interval", value: "soon") } == .usage)
    #expect(thrownCode { try config.set(key: "watch.interval", value: "0") } == .usage)
    #expect(thrownCode { try config.set(key: "watch.interval", value: "-5") } == .usage)
    #expect(config.watchInterval == 60)

    try config.set(key: "watch.interval", value: "2.5")
    #expect(config.watchInterval == 2.5)
    #expect(config.value(forKey: "watch.interval") == "2.5")
}

@Test func providerKeysRejectUnknownValues() throws {
    var config = Config()
    #expect(thrownCode { try config.set(key: "stt.provider", value: "whisper") } == .usage)
    #expect(thrownCode { try config.set(key: "llm.provider", value: "gemini") } == .usage)

    try config.set(key: "stt.provider", value: "DEEPGRAM")
    #expect(config.sttProvider == "deepgram")
}

@Test func unsetRestoresTheDefaultForEveryKey() throws {
    var config = Config(
        sttProvider: "deepgram",
        sttLocale: "en-AU",
        sttKeyterms: ["alpha"],
        sttDeepgramModel: "nova-2",
        llmProvider: "openai",
        llmModel: "gpt-4o-mini",
        llmOllamaHost: "http://elsewhere:1",
        outputDir: "/tmp/x",
        watchInterval: 5
    )
    for key in Config.knownKeys {
        try config.unset(key: key)
    }
    #expect(config == Config())
}

@Test func unknownKeysAreAUsageError() throws {
    var config = Config()
    #expect(config.value(forKey: "stt.nonsense") == nil)
    #expect(thrownCode { try config.set(key: "stt.nonsense", value: "x") } == .usage)
    #expect(thrownCode { try config.unset(key: "stt.nonsense") } == .usage)

    do {
        try config.set(key: "stt.nonsense", value: "x")
        Issue.record("expected a throw")
    } catch let error as LayearError {
        let hint = try #require(error.hint)
        for key in Config.knownKeys { #expect(hint.contains(key), "hint should list \(key)") }
    }
}

@Test func secretKeysAreRejectedByTheConfigFile() throws {
    var config = Config()
    for key in Secrets.keys {
        #expect(thrownCode { try config.set(key: key, value: "sk-test") } == .usage)
        #expect(thrownCode { try config.unset(key: key) } == .usage)
    }

    do {
        try config.set(key: "deepgram.api_key", value: "sk-test")
        Issue.record("expected a throw")
    } catch let error as LayearError {
        #expect(error.message == "secrets never go in the config file")
    }
}

// MARK: - Parsing

@Test func aMalformedFileIsAUsageError() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data("this is not = = toml\n".utf8).write(to: dir.appendingPathComponent("config.toml"))

    #expect(thrownCode { _ = try Config.load(dir: dir) } == .usage)
}

@Test func anIntegerWatchIntervalParses() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data("[watch]\ninterval = 45\n".utf8).write(to: dir.appendingPathComponent("config.toml"))

    #expect(try Config.load(dir: dir).watchInterval == 45)
}

// MARK: - Secrets

@Test func secretEnvNamesAreDerivedFromTheKey() {
    #expect(Secrets.envName(for: "deepgram.api_key") == "LAYEAR_DEEPGRAM_API_KEY")
    #expect(Secrets.envName(for: "anthropic.api_key") == "LAYEAR_ANTHROPIC_API_KEY")
    #expect(Secrets.envName(for: "openai.api_key") == "LAYEAR_OPENAI_API_KEY")
}

/// Only the environment leg is exercised — reaching the Keychain from a test
/// would prompt, and on CI would fail.
@Test func secretsReadTheEnvironmentBeforeTheKeychain() {
    let name = Secrets.envName(for: "deepgram.api_key")
    setenv(name, "sk-from-the-environment", 1)
    defer { unsetenv(name) }

    #expect(Secrets.get("deepgram.api_key") == "sk-from-the-environment")
}

// MARK: - Agent docs

@Test func bundledAgentTopicsAreReadable() throws {
    let topics = AgentDocs.topics()
    #expect(topics.contains("setup"))
    let body = try #require(AgentDocs.body(topic: "setup"))
    #expect(body.contains("# Setup"))
    #expect(AgentDocs.body(topic: "no-such-topic") == nil)
    #expect(AgentDocs.body(topic: "../Config") == nil)
}
