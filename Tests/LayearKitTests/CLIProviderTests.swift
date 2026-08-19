import Foundation
import Testing

@testable import LayearKit

// MARK: - Fixtures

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

/// Async counterpart of `thrownCode` for `CLIProvider.complete`, which is async.
private func thrownCodeAsync(_ body: () async throws -> Void) async -> LayearKit.ExitCode? {
    do {
        try await body()
        return nil
    } catch let error as LayearError {
        return error.code
    } catch {
        return nil
    }
}

// MARK: - parseEnvelope

@Test func parseEnvelopeReturnsTheResultField() throws {
    let json = """
    {
      "type": "result",
      "subtype": "success",
      "is_error": false,
      "num_turns": 1,
      "result": "```json\\n{\\\"tldr\\\":\\\"Ship API by Friday\\\"}\\n```"
    }
    """
    let result = try CLIProvider.parseEnvelope(Data(json.utf8))
    #expect(result == "```json\n{\"tldr\":\"Ship API by Friday\"}\n```")
}

@Test func parseEnvelopeThrowsProviderWhenResultIsMissing() throws {
    // The documented shape of an `is_error: true` envelope (e.g. hitting
    // --max-turns) — valid JSON, but no "result" key.
    let json = """
    {
      "type": "result",
      "is_error": true,
      "num_turns": 2,
      "terminal_reason": "max_turns",
      "subtype": "error_max_turns",
      "errors": ["Reached maximum number of turns (1)"]
    }
    """
    #expect(thrownCode { _ = try CLIProvider.parseEnvelope(Data(json.utf8)) } == .provider)
}

@Test func parseEnvelopeThrowsProviderOnGarbage() throws {
    let garbage = Data("not json at all, just some stdout noise".utf8)
    #expect(thrownCode { _ = try CLIProvider.parseEnvelope(garbage) } == .provider)
}

@Test func parseEnvelopeErrorMessageExcerptsLongStdout() throws {
    let longGarbage = Data(String(repeating: "x", count: 500).utf8)
    do {
        _ = try CLIProvider.parseEnvelope(longGarbage)
        Issue.record("expected a throw")
    } catch let error as LayearError {
        #expect(error.message.count < 500)
    }
}

// MARK: - Config

@Test func configAcceptsClaudeCLIAsAnLLMProvider() throws {
    var config = Config()
    try config.set(key: "llm.provider", value: "claude-cli")
    #expect(config.llmProvider == "claude-cli")
    #expect(config.value(forKey: "llm.provider") == "claude-cli")
}

@Test func configRejectsUnknownLLMProvidersAndListsClaudeCLI() throws {
    var config = Config()
    do {
        try config.set(key: "llm.provider", value: "bogus")
        Issue.record("expected a throw")
    } catch let error as LayearError {
        #expect(error.code == .usage)
        #expect(error.message.contains("claude-cli"))
    }
}

// MARK: - Missing binary

@Test func missingBinaryThrowsAuthErrorWithInstallHint() async throws {
    let provider = CLIProvider(id: "claude-cli", binary: "layear-cli-does-not-exist-xyz123", model: nil)
    let code = await thrownCodeAsync {
        _ = try await provider.complete(system: "sys", user: "hi", options: LLMOptions())
    }
    #expect(code == .auth)

    do {
        _ = try await provider.complete(system: "sys", user: "hi", options: LLMOptions())
        Issue.record("expected a throw")
    } catch let error as LayearError {
        #expect(error.code == .auth)
        let hint = try #require(error.hint)
        #expect(hint.contains("install Claude Code"))
        #expect(hint.contains("layear config set llm.provider anthropic"))
    }
}
