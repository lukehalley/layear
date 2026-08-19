# layear

Turn Apple Voice Memos into structured meeting notes. Local-first, bring your own key, agent-friendly CLI.

> **Status: pre-alpha.** This README is the spec. Nothing is built yet.

---

## The idea

Every AI meeting-notes app on the market is **recorder-first**. Granola, Fathom, Otter, Fireflies, and the open-source clones all want to be running *during* the meeting, capturing system audio. That works right up until the meeting is in person, or on a phone call, or you were walking, or you simply forgot to launch the app.

Apple Voice Memos is already on every iPhone, every Mac, and every Watch. It syncs through iCloud without being asked. It is the one recorder that is genuinely always there.

**layear treats Voice Memos as the input, not as a competitor.** Point it at the folder, and every recording that lands becomes a transcript, a summary, action items, and a searchable markdown file. Nothing to remember to launch. Nothing to install on your phone.

---

## Why this is a real gap

The mature open-source projects in this space are all recorder-first too:

| Project | Stars | License | Recorder-first? | Ingests existing audio? |
|---|---|---|---|---|
| [anarlog](https://github.com/fastrepl/anarlog) (ex-Hyprnote) | ~9.1k | MIT | Yes | Side feature |
| [Meetily](https://github.com/Zackriya-Solutions/meeting-minutes) | ~29.5k | MIT | Yes | Side feature |
| OpenWhispr | — | MIT | Yes | Side feature |

And the projects that *do* target Voice Memos specifically are one-person weekend scripts:

| Project | Stars | License | Last push | Note |
|---|---|---|---|---|
| [voice-memo-sync](https://github.com/ying-wen/voice-memo-sync) | ~11 | MIT | 2026-03 | Closest prior art. Shell scripts packaged as an agent skill. Pushes to Apple Notes/Reminders. Not aiming at paid-app parity. |
| [apple-voice-memo-mcp](https://github.com/jwulff/apple-voice-memo-mcp) | ~6 | MIT | 2026-01 | Read-only MCP server over Voice Memos. A **component, not a competitor** — it is the access layer we need, already built. |
| [transcribe_apple_voice_memos](https://github.com/Thimm/transcribe_apple_voice_memos) | ~10 | **none** | 2024-01 | Automator + whisper.cpp + ollama. See licensing note below. |

All three are stale, and none is trying to be a product. Nobody has built the Voice-Memos-native version with paid-app polish. That's the whole thesis.

---

## Verified technical findings

These were checked on macOS **26.5.1** against a real library of 117 recordings, not assumed.

**Recordings live here:**

```
~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/
```

Contents are `.m4a` audio, `.waveform` sidecar files, and a Core Data SQLite database `CloudRecordings.db` (plus `-wal` / `-shm`).

**Metadata lives in `ZCLOUDRECORDING`.** Useful columns: `ZDATE`, `ZDURATION`, `ZCUSTOMLABEL` (the title, stored as an ISO timestamp when untitled), `ZPATH`, `ZUNIQUEID`, `ZFOLDER`, `ZENCRYPTEDTITLE`.

**⚠️ Apple's transcripts are not sitting on disk waiting to be read.** This kills the "just harvest Apple's transcript for free" shortcut. Checked three places:

- **The database:** no column matching `*transcri*` anywhere in the schema. `ZVERSIONEDAUDIOFUTURE` and `ZMTAUDIOFUTURE` are NULL on every row. `ZAUDIOFUTURE` is populated on 58 rows but is **exactly 64 bytes** — a binary header plus a UUID. A pointer, not text.
- **The audio file:** [apple-voice-memo-mcp](https://github.com/jwulff/apple-voice-memo-mcp) states transcripts are "stored by Apple in the audio file", so this was tested directly. `ffprobe` on a recording made on iOS 26.5.2 returns only `title`, `voice_memo_uuid`, `creation_time`, and `encoder`. No transcript atom, and nothing text-like in the raw bytes.
- **The rest of the container:** a full sweep of the group container and every `com.apple.VoiceMemos*` container found only `.m4a`, `.waveform`, 3 `.plist`, and the database. Zero transcript files.

Transcripts appear to be generated lazily by the Voice Memos UI and are not reliably persisted anywhere we can read. **Treat Apple transcripts as a bonus if present, never as the pipeline.**

**So layear runs its own speech-to-text.** That is a feature, not a workaround: we control quality, diarisation, and language rather than inheriting whatever Apple shipped.

**The free local option worth taking:** `SFSpeechRecognizer`, Apple's on-device speech framework, can be driven directly from a small Swift helper. No API key, no network, no per-minute cost. apple-voice-memo-mcp already does exactly this and is MIT licensed. That should be the zero-config default, with cloud providers as the quality upgrade.

**Other gotchas:**

- iCloud sync means files land **minutes to hours late**, and can land out of order. The watcher must be tolerant of this and must never assume "newest file = newest meeting."
- Files can appear before their audio is fully downloaded from iCloud. Check for the `.icloud` placeholder and for a stable file size before processing.
- `CloudRecordings.db` is in WAL mode and is written by a running Voice Memos process. **Always copy the db + `-wal` + `-shm` to a temp location and read the copy.** Never open the live file read-write.
- Untitled memos have a timestamp as their label, so titles are not a usable identity key. Use `ZUNIQUEID`.

---

## Architecture

v1 is a **CLI daemon**. No GUI. Prove the pipeline, ship something usable in a weekend, add a menu-bar app later once the core is boring and correct.

```
Voice Memos folder
      │
      ▼
  watcher ──► state store (sqlite, ours — never Apple's)
      │        tracks: seen, queued, transcribed, summarised, failed
      ▼
  audio prep (ffmpeg: m4a ──► 16kHz mono wav)
      │
      ▼
  STT provider  ◄── free: SFSpeechRecognizer (on-device, no key)
      │              BYOK: Deepgram | OpenAI | Groq | whisper.cpp | Parakeet
      │
      ▼
  LLM summariser ◄── BYOK: Anthropic | OpenAI | local Ollama
      │
      ▼
  output: markdown + JSON sidecar ──► ~/layear/notes/  (or Obsidian, Notion, Apple Notes)
```

**Design rules:**

- **Never write to Apple's database or its folder.** Read-only, always, on a copy. Our state lives in our own sqlite.
- **Idempotent by recording ID.** Re-running must never duplicate a note or re-bill an API call.
- **Every stage resumable.** Transcription is the expensive step; if summarisation fails, don't re-transcribe.
- **Local-only must be a genuine path,** not a degraded one. whisper.cpp + Ollama with zero network calls has to work properly.

---

## Agent-friendly CLI

This is a first-class requirement, not a nice-to-have. The design follows the principles in [Speakeasy's agent-friendly CLI guide](https://www.speakeasy.com/blog/engineering-agent-friendly-cli/). An agent driving layear should never have to parse human prose or get stuck on a prompt.

### Every command supports

| Flag | Behaviour |
|---|---|
| `--json` | Machine-readable output. Stable schema, versioned. Never mixed with log noise. |
| `--quiet` | No spinners, no progress bars, no informational chatter. |
| `--non-interactive` | Never prompt. Use defaults or fail fast with an actionable error. Implies `--quiet`. |
| `--dry-run` | Report exactly what would happen, change nothing, spend nothing. |
| `--no-color` | Also auto-detected when stdout is not a TTY. |

When stdout is not a TTY, layear assumes an automated context and reduces chattiness automatically.

### Semantic exit codes

Agents should determine outcomes from the exit code, not by string-matching output.

| Code | Meaning |
|---|---|
| `0` | Success |
| `1` | Unexpected error |
| `2` | Usage error — bad flag or argument |
| `3` | Nothing to do — no new recordings |
| `4` | Auth error — missing or rejected API key |
| `5` | Provider error — network, rate limit, quota |
| `6` | Audio error — file unreadable, still syncing, decode failed |
| `7` | Partial success — some items processed, some failed |

### Command surface

```
layear sync                 # process everything new, then exit
layear watch                # daemon: process on arrival
layear list                 # recordings and their pipeline state
layear show <id>            # transcript + notes for one recording
layear transcribe <file>    # one-off, any audio file, bypasses the watcher
layear config get|set       # providers, keys, output paths
layear doctor               # verify ffmpeg, permissions, keys, iCloud state
layear agent                # machine-readable docs tree (see below)
```

### Structured output rules

- `--json` emits a **single JSON object** for one-shot commands, and **NDJSON** (one object per line) for streaming commands like `watch`. Never a partially-written array.
- Every object carries a `schema_version`. Breaking changes bump it.
- Errors go to stderr as JSON too, with a stable `code` field matching the exit code table, a human `message`, and a `hint` naming the exact command that fixes it.
- Lists paginate with `--limit` and an opaque `--cursor`. Never silently truncate.
- IDs are stable across runs and are safe to use as primary keys.

### Progressive disclosure for agents

`layear agent` exposes the documentation tree offline so an agent can traverse it without a web fetch:

```
layear agent                       # list available topics
layear agent setup                 # focused: first-run configuration
layear agent providers             # focused: BYOK provider setup
layear agent troubleshooting       # focused: common failures and fixes
```

Small, focused topics beat one comprehensive dump. Each returns markdown, or JSON with `--json`.

### Also ships

- A `layear.skill.md` in the repo root, ready to drop into an agent's skill directory.
- An **MCP server** (`layear mcp`) so agents can query notes and trigger syncs without shelling out at all.

---

## Feature parity roadmap

The target is "everything the paid apps do, running on your own machine, on your own keys."

**v0.1 — the pipeline**

- [ ] Watch the Voice Memos folder, detect new recordings, handle iCloud lag
- [ ] Our own sqlite state store, idempotent by `ZUNIQUEID`
- [ ] ffmpeg audio prep
- [ ] STT: `SFSpeechRecognizer` as the zero-key default, Deepgram as the cloud upgrade
- [ ] LLM summary: TL;DR, decisions, action items
- [ ] Markdown out with YAML frontmatter, plus a JSON sidecar
- [ ] `--json`, `--quiet`, `--non-interactive`, semantic exit codes

**v0.2 — parity basics**

- [ ] Speaker diarisation (the hard one: single mic, no channel separation)
- [ ] Calendar matching — attach a recording to the meeting it overlaps
- [ ] Full-text search across every note
- [ ] Custom summary templates per meeting type
- [ ] Obsidian, Notion, and Apple Notes export targets

**v0.3 — beyond parity**

- [ ] Ask questions across your whole archive, not one meeting
- [ ] Action items out to Reminders, Linear, or Things
- [ ] Auto-detect meeting vs personal memo and summarise differently
- [ ] Speaker identification that persists across recordings
- [ ] Backfill: process an entire existing archive in one pass

**Deliberately not doing**

- Joining calls as a bot
- A hosted cloud tier where we hold your audio
- Recording. Voice Memos already does that better than we would.

---

## Borrowing from open source

Moving fast means taking what already works. **Licence compatibility matters and has been verified:**

| Source | Licence | Safe to copy? | What to take |
|---|---|---|---|
| [whisper.cpp](https://github.com/ggml-org/whisper.cpp) | MIT | ✅ | Local STT, Metal acceleration on Apple Silicon |
| [anarlog](https://github.com/fastrepl/anarlog) | MIT | ✅ | Local-first sqlite schema, summarisation prompts, provider abstraction |
| [Meetily](https://github.com/Zackriya-Solutions/meeting-minutes) | MIT | ✅ | Transcript chunking, summary pipeline structure |
| [voice-memo-sync](https://github.com/ying-wen/voice-memo-sync) | MIT | ✅ | Voice Memos folder handling, Apple Notes export |
| [apple-voice-memo-mcp](https://github.com/jwulff/apple-voice-memo-mcp) | MIT | ✅ | **Highest-value borrow.** Swift helper for `SFSpeechRecognizer`, Core Data reader, Full Disk Access handling, MCP tool surface |
| MacParakeet | **GPL-3.0** | ⚠️ **No** | Copyleft. Copying code forces this whole project GPL. Read for ideas, write our own. |
| [transcribe_apple_voice_memos](https://github.com/Thimm/transcribe_apple_voice_memos) | **none** | ⚠️ **No** | No licence file means all rights reserved. Read for approach only. |

Attribution goes in `NOTICE` for anything we vendor.

---

## Bring your own key

No accounts, no subscription, no middleman. Configure providers directly.

**Speech-to-text:** SFSpeechRecognizer (on-device, no key, the default) · Deepgram · OpenAI Whisper API · Groq · AssemblyAI · local whisper.cpp · local Parakeet

**Summarisation:** Anthropic · OpenAI · local Ollama

Keys are read from the environment or macOS Keychain, never written to config files in plaintext.

---

## Requirements

- macOS 13+ (developed against macOS 26)
- ffmpeg
- Voice Memos with iCloud sync enabled
- An API key for at least one provider, or a local model for the fully offline path

---

## Licence

MIT. See [LICENSE](LICENSE).

---

layear.ai
