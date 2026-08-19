# Setup

First run, start to finish. No step prompts; every step is a command.

## 1. Full Disk Access

layear reads `~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/`,
which macOS protects. The grant belongs to the terminal app that runs layear, not to the
binary. `layear doctor` walks the process tree and names that app in the `voice-memos-dir`
hint, so run it first and read the hint rather than guessing:

```
layear doctor --json
```

System Settings → Privacy & Security → Full Disk Access → add the named app → restart it.
`doctor` exits 0 when every check passes, 1 when any fails.

## 2. Zero-key default on macOS 26+

On macOS 26 and newer, `stt.provider` defaults to `apple`: Apple's on-device
`SpeechTranscriber`. No key, no network, no cost, no TCC prompt. `layear sync` works with
no configuration at all and writes transcript-only notes.

On macOS 13–15 there is no on-device path. The transcribe stage fails with exit 5 until
Deepgram is configured. See `layear agent providers`.

## 3. Keys (optional, and only for cloud providers)

Two routes. The environment wins over the Keychain.

```
layear config set anthropic.api_key sk-ant-...    # login Keychain, service "layear"
export LAYEAR_ANTHROPIC_API_KEY=sk-ant-...        # per-process, beats the Keychain
```

Secret keys: `deepgram.api_key`, `anthropic.api_key`, `openai.api_key`. They are never
written to `config.toml`; `layear config get` prints `<set>` or `<unset>`, never the value.

An LLM is what turns a transcript into a summary. Without one, notes are transcript-only
and `sync` exits 7:

```
layear config set llm.provider anthropic
layear config set anthropic.api_key sk-ant-...
```

Already have Claude Code installed and logged in? Summaries are zero-key too — no key to
generate, store, or rotate:

```
layear config set llm.provider claude-cli
```

This runs `claude -p` headless per summary, ~6–8s per call. Set `llm.model` to pass a
specific model alias through as `--model`; leave it unset for the CLI's own default.
`layear doctor` checks `claude` resolves on `PATH`.

## 4. Run it

```
layear sync --json
```

## Where things land

| Path | Contents |
|---|---|
| `~/layear/notes/YYYY/YYYY-MM-DD <title>.md` | the note; change with `output.dir` |
| `~/layear/notes/YYYY/YYYY-MM-DD <title>.json` | the sidecar, same basename |
| `~/.config/layear/config.toml` | non-secret config; `$LAYEAR_CONFIG_DIR` overrides |
| `~/Library/Application Support/layear/state.db` | state; `$LAYEAR_STATE_DIR` overrides |
| `~/Library/Application Support/layear/artifacts/<id>/` | per-stage transcript.json, summary.json |
