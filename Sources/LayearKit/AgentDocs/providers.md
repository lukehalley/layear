# Providers

Two provider slots: one speech-to-text, one LLM. STT is required; the LLM is optional and
its absence downgrades notes to transcript-only.

## Speech-to-text — `stt.provider`

| Value | Key needed | Network | Notes |
|---|---|---|---|
| `apple` (default) | none | none | Apple `SpeechTranscriber`, macOS 26+ only. Reads `.m4a` directly, no ffmpeg. |
| `deepgram` | `deepgram.api_key` | yes | Nova-3 pre-recorded. Needs ffmpeg (16 kHz mono WAV). ~$0.0043/min, estimated in the sidecar. |

Quality, measured on real single-mic multi-speaker recordings on macOS 26.5:
on-device runs at roughly 69x realtime (19 minutes of audio in 17 seconds) and produces
punctuated, followable text that summarises well. Its weak spot is entities — product and
company names get flattened into common words, and fast crosstalk turns to mush. Neither
provider labels speakers in v0.1.

Fix entity garbling with keyterms. Deepgram biases towards them directly; they are passed
to every transcription request:

```
layear config set stt.keyterms "Acme,Zendesk,Kubernetes"
```

Comma-separated, stored as a list. Use Deepgram for names-heavy meetings; keep the
on-device default for everything else.

Other STT keys: `stt.locale` (BCP-47, e.g. `en-AU`; defaults to the machine locale),
`stt.deepgram.model` (default `nova-3`).

## LLM — `llm.provider`

| Value | Key needed | Default model | Notes |
|---|---|---|---|
| `anthropic` | `anthropic.api_key` | `claude-sonnet-5` | |
| `openai` | `openai.api_key` | `gpt-4o-mini` | |
| `ollama` | none | `llama3.1:8b` | Local. Host from `llm.ollama.host`, default `http://127.0.0.1:11434`. |
| `claude-cli` | none | the CLI's own default | Runs the locally installed Claude Code CLI headless (`claude -p`). Rides your existing subscription login — no key, no config beyond installing and logging into Claude Code once. |

Override the model with `llm.model` — for `claude-cli` this is passed straight through as
`--model`. Unset `llm.provider` means no summarisation at all: the summarise stage fails
with `auth`, render still writes the note, `sync` exits 7.

### `claude-cli` in detail

Each summarise call shells out to `claude -p`, one process per call, roughly **6–8s**
(mostly fixed CLI startup, not the model). It runs from a scratch directory with no
`.claude/`, `CLAUDE.md`, or `.mcp.json` — layear never leaks your own agent context into a
summarisation call, and the call never touches your `~/.claude` setup. `layear doctor`
checks that `claude` resolves on `PATH` when this provider is configured; if it's missing,
the hint is to install Claude Code or switch back to a cloud provider.

## Setting them

```
layear config set stt.provider deepgram
layear config set deepgram.api_key <key>
layear config set llm.provider ollama
layear config set llm.model llama3.1:8b
layear config get --json          # every key; secrets show as <set>/<unset>
layear config unset llm.model     # back to the provider default
```

Secret keys (`deepgram.api_key`, `anthropic.api_key`, `openai.api_key`) go to the login
Keychain, never to `config.toml`. `LAYEAR_DEEPGRAM_API_KEY`, `LAYEAR_ANTHROPIC_API_KEY`
and `LAYEAR_OPENAI_API_KEY` override the Keychain for one process.

`layear doctor` checks that whichever providers are configured actually have their keys.
