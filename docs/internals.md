# layear internals

How the thing actually works, what was verified on a real machine, and what is still
missing. The user-facing docs are the [README](../README.md) and `layear agent <topic>`.

---

## Verified technical findings

Checked on macOS **26.5.1** against a real library of 117 recordings, not assumed.

**Recordings live here:**

```
~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/
```

Contents are `.m4a` audio, `.waveform` sidecar files, and a Core Data SQLite database
`CloudRecordings.db` (plus `-wal` / `-shm`).

**Metadata lives in `ZCLOUDRECORDING`.** Useful columns: `ZDATE`, `ZDURATION`,
`ZCUSTOMLABEL` (the title, stored as an ISO timestamp when untitled), `ZPATH`,
`ZUNIQUEID`, `ZFOLDER`, `ZENCRYPTEDTITLE`.

**Apple's transcripts are not sitting on disk waiting to be read.** This kills the "just
harvest Apple's transcript for free" shortcut. Checked three places:

- **The database:** no column matching `*transcri*` anywhere in the schema.
  `ZVERSIONEDAUDIOFUTURE` and `ZMTAUDIOFUTURE` are NULL on every row. `ZAUDIOFUTURE` is
  populated on 58 rows but is **exactly 64 bytes** — a binary header plus a UUID. A
  pointer, not text.
- **The audio file:** [apple-voice-memo-mcp](https://github.com/jwulff/apple-voice-memo-mcp)
  states transcripts are "stored by Apple in the audio file", so this was tested directly.
  `ffprobe` on a recording made on iOS 26.5.2 returns only `title`, `voice_memo_uuid`,
  `creation_time`, and `encoder`. No transcript atom, and nothing text-like in the raw
  bytes.
- **The rest of the container:** a full sweep of the group container and every
  `com.apple.VoiceMemos*` container found only `.m4a`, `.waveform`, 3 `.plist`, and the
  database. Zero transcript files.

Transcripts appear to be generated lazily by the Voice Memos UI and are not reliably
persisted anywhere we can read. **Treat Apple transcripts as a bonus if present, never as
the pipeline.** So layear runs its own speech-to-text. That is a feature, not a
workaround: we control quality, language, and provider rather than inheriting whatever
Apple shipped.

**Other gotchas:**

- iCloud sync means files land **minutes to hours late**, and can land out of order. The
  watcher must be tolerant of this and must never assume "newest file = newest meeting."
- Files can appear before their audio is fully downloaded from iCloud. Check for the
  `.icloud` placeholder and for a stable file size before processing.
- `CloudRecordings.db` is in WAL mode and is written by a running Voice Memos process.
  **Always copy the db + `-wal` + `-shm` to a temp location and read the copy.** Never
  open the live file read-write.
- Untitled memos have a timestamp as their label, so titles are not a usable identity key.
  Use `ZUNIQUEID`.

### The speech bakeoff

Run on macOS 26.5.1 against three real recordings — in-person, single-mic, multi-speaker,
accented, heavy crosstalk:

- **`SpeechTranscriber` (the `SpeechAnalyzer` API, macOS 26+):** 62 s of audio in 3.0 s,
  19 min in 16.6 s (~69x realtime), 10 min in 13.7 s. No API key, no network, **no TCC
  prompt at all**, `en_AU` native. Output is punctuated, followable, and usable as
  summarisation input directly. Weaknesses: entity garbling (product and company names
  flattened into common words), mush during fast crosstalk, no speaker labels — which is
  what Deepgram keyterms, and later diarisation, fix.
- **`SFSpeechRecognizer` (the intended macOS 13–15 fallback): SIGABRT** on
  `requestAuthorization` from a bare CLI binary even with the usage description embedded
  via `__info_plist`, with nothing in the TCC log. Consequence: **v0.1 has no on-device
  path below macOS 26.** Pre-26 machines must configure Deepgram.
- **`AVAudioFile` reads Voice Memos `.m4a` directly**, so ffmpeg is unnecessary on the
  default path. It is needed only to produce the 16 kHz mono WAV Deepgram wants.

---

## Architecture

v0.1 is a single Swift 6 binary: an executable target (`layear`, ArgumentParser) over a
library target (`LayearKit`) that holds everything real. `sync` and `watch` differ only in
how often they call `Pipeline.scan()`.

```
Voice Memos group container          Apple's files, read-only, always via a temp copy
      │
      ▼
  AppleLibrary ──────────────────►  StateStore (GRDB/sqlite, ours)
      │                              recording + stage_run + transcript_fts
      ▼
  readiness gate  ── .icloud placeholder? size/mtime stable across two scans?
      │              decoded duration within 10% of Apple's?
      ▼
  transcribe ──► AudioPrep (ffmpeg → 16 kHz mono WAV, cloud providers only)
      │          apple.speechtranscriber (on-device) | deepgram.nova-3
      ▼          artifacts/<id>/transcript.json
  summarise ──► anthropic | openai | ollama
      │          artifacts/<id>/summary.json
      ▼
  render ─────► OutputWriter → ~/layear/notes/<year>/<date> <slug>.md + .json
```

**Design rules, all enforced in code:**

- **Never write to Apple's database or its folder.** `AppleLibrary` copies the db plus its
  `-wal`/`-shm` to a temp directory, opens the copy read-only, and deletes it. Our state
  lives in our own sqlite.
- **Idempotent by recording id.** A succeeded stage is never rerun, so repeated `sync`
  cannot duplicate a note or re-bill an API call. `ZUNIQUEID` is the identity everywhere.
- **Every stage resumable.** Stage results are artifacts on disk; a failed summarise never
  re-triggers transcription.
- **Local-only is a genuine path.** On-device STT plus Ollama makes zero network calls.

### State store

`~/Library/Application Support/layear/state.db`, GRDB with a migration:

- `recording` — `apple_uuid` (unique), title, `recorded_at`, `duration_s`, `apple_path`,
  `folder`, `file_size`, `file_mtime`, `first_seen_at`, `ready_at`, `tombstoned_at`.
- `stage_run` — one row per attempt: `recording_id`, `stage`, `status`, `attempt`,
  `provider`, `input_hash`, `started_at`, `finished_at`, `cost_usd`, `pid`, `error_code`,
  `error_message`, `artifact_path`. Unique on `(recording_id, stage, attempt)`.
- `transcript_fts` — an fts5 index over transcript text. Populated on every successful
  transcription; **no command exposes it yet** (search is v0.2).
- `meta` — key/value.

Stages are `transcribe`, `summarise`, `render`. Retries are capped at 3 attempts and only
apply to `provider` and `interrupted` failures; everything else is terminal on the first
attempt.

### Readiness

The predicate that makes iCloud lag survivable: file present, no `.<name>.icloud`
placeholder, size and mtime identical to the previous scan, and decoded duration within
10% of the duration Voice Memos recorded. Because stability is measured *across scans*, a
newly seen recording is never processed on the first scan that sees it.

### Config and secrets

- `~/.config/layear/config.toml` (`$LAYEAR_CONFIG_DIR`), nested tables matching the dotted
  key names: `stt.provider`, `stt.locale`, `stt.keyterms`, `stt.deepgram.model`,
  `llm.provider`, `llm.model`, `llm.ollama.host`, `output.dir`, `watch.interval`.
- Secrets never touch the file. `layear config set <x>.api_key` routes to the login
  Keychain (service `layear`, account = the key name). Resolution order is
  `LAYEAR_*` env var first, then Keychain.
- Config is human-editable and lives under `~/.config`; state is not and lives under
  `~/Library/Application Support`. The split is deliberate.

### Output contract

Markdown note plus JSON sidecar, same basename, `schema_version` `"1"`. The sidecar is the
source of truth and the markdown is a rendering of it. Full key-by-key schema:
`layear agent output-format`.

### Agent surface

`layear agent <topic>` prints markdown compiled into the binary as an SPM resource
(`Sources/LayearKit/AgentDocs/`), so the docs work offline and cannot drift from the
installed version. Topics: `setup`, `providers`, `pipeline`, `output-format`,
`exit-codes`, `troubleshooting`. `layear.skill.md` in the repo root is the drop-in skill
file and points at those topics rather than duplicating them.

---

## Distribution

Homebrew tap plus GitHub Releases; no notarisation required for a formula that ships a
prebuilt binary from its own tap, since `brew install` sets no quarantine attribute. The
binary is still code-signed in CI so its TCC identity stays stable across updates —
otherwise a Full Disk Access grant would be lost on every upgrade.

Release pipeline, on tag `v*`: `swift build -c release` for arm64 and x86_64, `lipo` into
a universal binary, strip, `codesign` with the embedded Info.plist section intact,
checksum, publish the release, then bump the tap formula.

**No phone-home, ever.** layear never checks for updates on its own. `brew upgrade` is the
update channel. The only network calls it makes are to providers the user configured.

---

## Roadmap

**v0.1 — the pipeline** (shipped)

- [x] Watch the Voice Memos folder, detect new recordings, handle iCloud lag
- [x] Our own sqlite state store, idempotent by `ZUNIQUEID`
- [x] Audio prep via ffmpeg for cloud STT; the on-device path needs no ffmpeg
- [x] STT: on-device `SpeechTranscriber` as the zero-key default, Deepgram as the cloud
      upgrade
- [x] LLM summary: TL;DR, decisions, action items, topics
- [x] Markdown out with YAML frontmatter, plus a JSON sidecar
- [x] `--json`, `--quiet`, `--non-interactive`, `--no-color`, semantic exit codes
- [x] `layear doctor`, `layear agent`, `layear.skill.md`
- [ ] `--dry-run` (specced, not implemented)
- [ ] LLM cost accounting — providers do not report token usage back, so `llm_usd` is
      always 0
- [ ] On-device STT below macOS 26 (blocked on the `SFSpeechRecognizer` SIGABRT above)

**v0.2 — parity basics**

- [ ] Speaker diarisation (the hard one: single mic, no channel separation)
- [ ] Calendar matching — attach a recording to the meeting it overlaps
- [ ] Full-text search across every note (the fts5 index is already populated)
- [ ] Custom summary templates per meeting type
- [ ] Obsidian, Notion, and Apple Notes export targets
- [ ] `layear mcp` — the same JSON shapes over MCP, calling LayearKit directly

**v0.3 — beyond parity**

- [ ] Ask questions across your whole archive, not one meeting
- [ ] Action items out to Reminders, Linear, or Things
- [ ] Auto-detect meeting vs personal memo and summarise differently
- [ ] Speaker identification that persists across recordings

**Deliberately not doing**

- Joining calls as a bot
- A hosted cloud tier where we hold your audio
- Recording. Voice Memos already does that better than we would.

---

## Prior art

The mature open-source projects in this space are all recorder-first:

| Project | Stars | License | Recorder-first? | Ingests existing audio? |
|---|---|---|---|---|
| [anarlog](https://github.com/fastrepl/anarlog) (ex-Hyprnote) | ~9.1k | MIT | Yes | Side feature |
| [Meetily](https://github.com/Zackriya-Solutions/meeting-minutes) | ~29.5k | MIT | Yes | Side feature |
| OpenWhispr | — | MIT | Yes | Side feature |

The projects that do target Voice Memos specifically are one-person weekend scripts:

| Project | Stars | License | Last push | Note |
|---|---|---|---|---|
| [voice-memo-sync](https://github.com/ying-wen/voice-memo-sync) | ~11 | MIT | 2026-03 | Closest prior art. Shell scripts packaged as an agent skill. Pushes to Apple Notes/Reminders. Not aiming at paid-app parity. |
| [apple-voice-memo-mcp](https://github.com/jwulff/apple-voice-memo-mcp) | ~6 | MIT | 2026-01 | Read-only MCP server over Voice Memos. A component, not a competitor. |
| [transcribe_apple_voice_memos](https://github.com/Thimm/transcribe_apple_voice_memos) | ~10 | **none** | 2024-01 | Automator + whisper.cpp + ollama. See the licensing note below. |

## Borrowing from open source

Licence compatibility was checked before anything was read for ideas:

| Source | Licence | Safe to copy? | What to take |
|---|---|---|---|
| [whisper.cpp](https://github.com/ggml-org/whisper.cpp) | MIT | Yes | Local STT, Metal acceleration on Apple Silicon |
| [anarlog](https://github.com/fastrepl/anarlog) | MIT | Yes | Local-first sqlite schema, summarisation prompts, provider abstraction |
| [Meetily](https://github.com/Zackriya-Solutions/meeting-minutes) | MIT | Yes | Transcript chunking, summary pipeline structure |
| [voice-memo-sync](https://github.com/ying-wen/voice-memo-sync) | MIT | Yes | Voice Memos folder handling, Apple Notes export |
| [apple-voice-memo-mcp](https://github.com/jwulff/apple-voice-memo-mcp) | MIT | Yes | Core Data reader, Full Disk Access handling, MCP tool surface |
| MacParakeet | **GPL-3.0** | **No** | Copyleft. Copying code forces this whole project GPL. Read for ideas, write our own. |
| [transcribe_apple_voice_memos](https://github.com/Thimm/transcribe_apple_voice_memos) | **none** | **No** | No licence file means all rights reserved. Read for approach only. |

Attribution goes in `NOTICE` for anything vendored. Nothing is vendored today: v0.1 uses
Apple's own frameworks for STT, and the only third-party dependencies are
swift-argument-parser, GRDB, and TOMLKit.
