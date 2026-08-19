---
name: layear
description: Turn Apple Voice Memos into structured meeting notes on macOS. Use when the user mentions voice memos, wants meeting notes or action items from a recording they already made, or asks to transcribe Apple Voice Memos.
---

# layear

`layear` is a macOS CLI that reads the user's Apple Voice Memos library, transcribes each
recording, summarises it, and writes a markdown note plus a JSON sidecar to
`~/layear/notes`. It never records anything and never writes to Apple's files.

Transcription is on-device and free by default on macOS 26+. Summarisation needs the user
to have configured an LLM provider; without one, notes are transcript-only.

## Commands

| Command | Does |
|---|---|
| `layear sync` | Process every ready recording once, then exit |
| `layear watch` | Stay resident, process recordings as they land |
| `layear list` | Every known recording and its per-stage state |
| `layear show <id>` | One recording's JSON sidecar, verbatim |
| `layear transcribe <file>` | Transcribe any audio file; writes nothing, records nothing |
| `layear config get\|set\|unset` | Read and write configuration |
| `layear doctor` | Check permissions, providers, paths, state db |
| `layear agent [topic]` | Print built-in docs; no argument lists the topics |
| `layear version` | Print the version |

Every command above accepts `--json`, `--quiet`, `--non-interactive` and `--no-color`.
`list` also takes `--limit <n>` (default 50) and `--cursor <opaque>`.

## Exit codes

Branch on these, not on output text.

| Code | Slug | Meaning |
|---|---|---|
| 0 | `ok` | Success |
| 1 | `unexpected` | Unclassified error; a `doctor` check failed |
| 2 | `usage` | Bad argument, unknown key, unresolvable id — do not retry unchanged |
| 3 | `nothing-to-do` | No work available; not an error |
| 4 | `auth` | Key missing or rejected — do not retry unchanged |
| 5 | `provider` | Network, rate limit, 5xx, or macOS below 26 — retryable |
| 6 | `audio` | Audio or Apple db unreadable; usually Full Disk Access |
| 7 | `partial` | Some processed, some failed |

With `--json`, failures also print `{"schema_version":"1","code":…,"slug":…,"message":…,"hint":…}`
to stderr. `code` equals the exit code.

## Workflows

```
layear sync --json
```

Emits `{"schema_version":"1","command":"sync","data":{"seen":…,"ready":…,"processed":…,"failed":…}}`.
A recording is never processed on the first scan that sees it, so exit 3 on a fresh
install is normal — run it again.

```
layear list --json --limit 20
```

Newest first. `data.recordings[]` carries `layear_id`, `title`, `recorded_at`,
`duration_s`, `state` (`waiting-icloud`, `stuck`, `queued`, `transcribed`, `done`,
`failed`, `gone`), `stages`, `note_path`, `costs_usd`. Page with `data.next_cursor`, null
on the last page: `layear list --json --limit 20 --cursor <next_cursor>`.

```
layear show 8F3C21AA
```

Full id or any unique prefix. Prints the sidecar JSON verbatim: transcript segments,
summary, action items, costs.

## Configuration

```
layear config get --json                          # every key; secrets show <set>/<unset>
layear config set llm.provider anthropic
layear config set anthropic.api_key <key>         # Keychain, never a file
layear config set stt.keyterms "Acme,Kubernetes"  # fixes garbled names
```

Keys: `stt.provider`, `stt.locale`, `stt.keyterms`, `stt.deepgram.model`, `llm.provider`,
`llm.model`, `llm.ollama.host`, `output.dir`, `watch.interval`. Secrets:
`deepgram.api_key`, `anthropic.api_key`, `openai.api_key`, also settable as
`LAYEAR_DEEPGRAM_API_KEY` and friends.

## More

Run `layear agent <topic>` for `setup`, `providers`, `pipeline`, `output-format`,
`exit-codes`, `troubleshooting`. The docs are compiled into the binary, so they work
offline and always match the installed version.
