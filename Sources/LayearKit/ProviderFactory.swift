import Foundation

/// Turns a `Config` into the concrete providers the pipeline runs on.
public enum ProviderFactory {
    /// - Returns: `nil` when `stt.provider` is `apple` on a macOS older than 26.
    ///   The caller hands that `nil` to `PipelineDeps.stt`, which fails the
    ///   transcribe stage with `AppleSpeechProvider.unavailableError` against
    ///   the recording it belongs to, rather than aborting the whole scan.
    public static func stt(config: Config) throws -> (any TranscriptionProvider)? {
        switch config.sttProvider {
        case "apple":
            return AppleSpeechProvider.make()
        case "deepgram":
            guard let key = Secrets.get("deepgram.api_key") else {
                throw LayearError(
                    code: .auth,
                    message: "no Deepgram API key configured",
                    hint: "layear config set deepgram.api_key <key>"
                )
            }
            return DeepgramProvider(apiKey: key, model: config.sttDeepgramModel)
        default:
            throw LayearError(
                code: .usage,
                message: "unknown stt provider \"\(config.sttProvider)\"",
                hint: "layear config set stt.provider apple|deepgram"
            )
        }
    }

    /// - Returns: `nil` when no LLM is configured. Summarise then fails with
    ///   `auth` per recording and render still writes a transcript-only note.
    public static func llm(config: Config) throws -> (any LLMProvider)? {
        guard let provider = config.llmProvider, !provider.isEmpty else { return nil }

        switch provider {
        case "anthropic":
            let key = try apiKey("anthropic.api_key", provider: provider)
            if let model = config.llmModel { return AnthropicProvider(apiKey: key, model: model) }
            return AnthropicProvider(apiKey: key)
        case "openai":
            let key = try apiKey("openai.api_key", provider: provider)
            if let model = config.llmModel { return OpenAIProvider(apiKey: key, model: model) }
            return OpenAIProvider(apiKey: key)
        case "ollama":
            guard let host = URL(string: config.llmOllamaHost) else {
                throw LayearError(
                    code: .usage,
                    message: "llm.ollama.host is not a valid URL: \"\(config.llmOllamaHost)\"",
                    hint: "layear config set llm.ollama.host http://127.0.0.1:11434"
                )
            }
            if let model = config.llmModel { return OllamaProvider(host: host, model: model) }
            return OllamaProvider(host: host)
        case "claude-cli":
            return CLIProvider.claude(model: config.llmModel)
        default:
            throw LayearError(
                code: .usage,
                message: "unknown llm provider \"\(provider)\"",
                hint: "layear config set llm.provider anthropic|openai|ollama|claude-cli"
            )
        }
    }

    /// The secret key an LLM provider needs, or `nil` when it needs none.
    public static func secretKey(forLLM provider: String) -> String? {
        switch provider {
        case "anthropic": "anthropic.api_key"
        case "openai": "openai.api_key"
        default: nil
        }
    }

    /// The secret key an STT provider needs, or `nil` when it needs none.
    public static func secretKey(forSTT provider: String) -> String? {
        provider == "deepgram" ? "deepgram.api_key" : nil
    }

    private static func apiKey(_ key: String, provider: String) throws -> String {
        guard let value = Secrets.get(key) else {
            throw LayearError(
                code: .auth,
                message: "no API key configured for the \(provider) LLM provider",
                hint: "layear config set \(key) <key>"
            )
        }
        return value
    }
}
