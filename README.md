# layear

Turn Apple Voice Memos into structured meeting notes. Local-first, bring your own key,
agent-friendly CLI.

Every AI meeting-notes app is **recorder-first**: it wants to be running *during* the
meeting, capturing system audio. That works right up until the meeting is in person, or on
a phone call, or you were walking, or you forgot to launch the app. Voice Memos is already
on every iPhone, Mac, and Watch, and it syncs through iCloud without being asked — it is
the one recorder that is genuinely always there.

**layear treats Voice Memos as the input, not as a competitor.** Point it at the library,
and every recording that lands becomes a transcript, a summary, action items, and a
searchable markdown file. Nothing to remember to launch. Nothing to install on your phone.

> **Status: v0.1, pre-release.** The pipeline works end to end. The zero-key path needs
> macOS 26+; below that you need a Deepgram key. Summaries are zero-key too, via a
> logged-in Claude Code CLI — `layear config set llm.provider claude-cli`. No release is
> tagged yet.

## Install

```
brew install lukehalley/tap/layear
```

Coming with the first release. Today, build from source — Swift 6 toolchain, macOS 13+:

```
swift build -c release && .build/release/layear doctor
```

## Quickstart

```
layear doctor    # names the app that needs Full Disk Access, checks providers and paths
layear sync      # process every ready recording, then exit
open ~/layear/notes
```

A recording is never processed on the first scan that sees it — layear waits for the file
to stop changing, so iCloud can finish downloading. Run `sync` again, or leave
`layear watch` running.

## What you get

Two files per recording, same basename: a note and a JSON sidecar.

```markdown
---
layear_id: 8F3C21AA-0B44-4E7D-9C10-6D2E5A1B7F90
title: Site walkthrough
date: 2026-08-18T10:02:00+10:00
duration_s: 412
source: voice-memos
tags: [meeting]
providers: {stt: apple.speechtranscriber, llm: anthropic}
schema_version: "1"
---

# Site walkthrough

> Walked the ground floor. The east wall needs re-rendering before painting, which pushes
> the finish date out by about a week.

## Decisions
- Re-render the east wall first, then paint.

## Action items
- [ ] Get a quote for the render work — **Sam** (due 2026-08-22)
- [ ] Move the paint delivery back a week

## Notes
- Ground floor is otherwise ready.

## Transcript
[00:00] Right, we're standing in the front room.
[00:14] The render on this wall has come away in a couple of places.
```

The sidecar carries the same content as JSON with a stable `schema_version`. Full schema:
`layear agent output-format`.

## Bring your own key

No accounts, no subscription, no middleman.

**Speech-to-text:** Apple on-device (`SpeechTranscriber`, the default — no key, no
network, roughly 69x realtime) · Deepgram

**Summarisation:** Anthropic · OpenAI · local Ollama · your logged-in Claude Code CLI (no
key, rides your existing subscription)

Keys go to the macOS Keychain via `layear config set`, or come from `LAYEAR_*` environment
variables. They are never written to a config file. With no LLM configured you still get
transcript-only notes.

## For agents

Driving layear from a script or an agent is a first-class use, not an afterthought.

- Every command takes `--json`, `--quiet`, `--non-interactive`, `--no-color`. `list`
  paginates with `--limit` and an opaque `--cursor`.
- One-shot commands emit a single JSON object; `watch --json` emits NDJSON events. Errors
  go to stderr as JSON with a `code`, a `message`, and a `hint` naming the fix.
- Semantic exit codes: `0` ok, `1` unexpected, `2` usage, `3` nothing to do, `4` auth,
  `5` provider, `6` audio, `7` partial.
- `layear agent <topic>` prints documentation compiled into the binary — `setup`,
  `providers`, `pipeline`, `output-format`, `exit-codes`, `troubleshooting`. No network, no
  checkout, never out of sync with the installed version.
- [`layear.skill.md`](layear.skill.md) drops straight into an agent's skill directory.
- An MCP server (`layear mcp`) is v0.2.

## Privacy

Your audio never leaves your machine unless you configure a cloud provider. On macOS 26+
the default path — on-device speech plus local Ollama — makes no network calls at all.
layear never phones home: no telemetry, no update checks, no analytics. Apple's own files
are read from a temp copy and never written to.

## More

[docs/internals.md](docs/internals.md) — architecture, verified findings on Apple's
library, state schema, roadmap. [CONTEXT.md](CONTEXT.md) — glossary.

MIT. See [LICENSE](LICENSE).
