# Research: what apple-voice-memo-mcp actually gives us

Resolves #2, part of #1.

Source: [jwulff/apple-voice-memo-mcp](https://github.com/jwulff/apple-voice-memo-mcp), MIT licensed, cloned read-only at commit `f34437f` (2026-01-11) for this review. v0.1.0, TypeScript MCP server + one Swift CLI helper.

## Swift `SFSpeechRecognizer` helper

**Built:** a plain SwiftPM executable, not an Xcode project — `swift-helper/Package.swift` declares `.executableTarget(name: "VoiceMemoTranscriber", path: "Sources/VoiceMemoTranscriber")` (`swift-helper/Package.swift:9-16`). Built with `swift build` and the resulting binary is pointed to via the `VOICE_MEMO_TRANSCRIBER_PATH` env var. There is no build step wired into `package.json` or CI (`.github/workflows/*.yml` never mentions Swift) — building/shipping the helper binary is left entirely to the user. CONTRIBUTING.md only lists `swift-helper/` in the repo tree, no build instructions.

**Invoked:** as a plain child process, not XPC and not `swift run`. `TranscriptionService.runSwiftTranscriber` does `spawn(this.swiftHelperPath, [audioPath, "--language", language, "--json"])` and buffers stdout/stderr, resolving on `close` (`src/services/transcription-service.ts:48-100`). If `swiftHelperPath` is unset the service short-circuits with an "not configured" error before ever spawning (`src/services/transcription-service.ts:34-43`) — i.e. transcription is opt-in and silently unavailable by default.

**What the binary does:** `swift-helper/Sources/VoiceMemoTranscriber/main.swift` (167 lines, read in full). It:
- calls `SFSpeechRecognizer.requestAuthorization` and exits 1 if not granted (`main.swift:36-42`, `148-153`)
- builds a `SFSpeechRecognizer(locale:)`, checks `.isAvailable`, and sets `request.requiresOnDeviceRecognition = true` when `supportsOnDeviceRecognition` is true (`main.swift:44-65`)
- creates one `SFSpeechURLRecognitionRequest` over the **entire file** and awaits a single final `SFSpeechRecognitionResult` (`main.swift:60,67-78`) — there is no streaming/chunked request, no partial-result handling (`shouldReportPartialResults = false`), and no retry logic
- on success, emits either plain text or `{text, segments: [{text, start, end}]}` JSON to stdout (`main.swift:80-102`)
- errors go to stderr as plain human text, and the process exits non-zero (`main.swift:46-53, 69-78, 160-163`) — the TS side treats non-JSON stdout as a fallback plain-text transcript (`transcription-service.ts:84-90`), and non-zero exit as failure with `stderr` as the error string (`transcription-service.ts:69-74`)

**Long recordings:** not handled at all. There is no chunking, no windowing, no splitting on silence, nothing. This is a known, explicitly-acknowledged gap, not an oversight I'm inferring — `PROJECT_PLAN.md` states outright: *"Best for audio < 1 minute; longer files may need chunking"* (under "Option 2: SFSpeechRecognizer"), and then ships the naive single-request version anyway. `SFSpeechURLRecognitionRequest` on-device recognition has known duration ceilings on macOS; a real meeting recording (30–90 min) is squarely outside what this helper was built or tested against. `PROJECT_PLAN.md` also flags Apple's WWDC-2025 `SpeechAnalyzer` API (macOS 26+) as the intended fix for long-form audio but notes it "not yet released" at time of writing — i.e. the authors knew the right long-form API and didn't use it.

**Failure modes:** locale/recognizer unavailable, permission denied, no result (`error != nil` never resolved to `isFinal`, which would hang the continuation indefinitely — there's no timeout), and any decode/transcription error surfaced by `SFSpeechRecognizer` bubbling up as `error.localizedDescription`. No retry, no timeout, no partial-result salvage on failure.

## Core Data / `CloudRecordings.db` reader

**Does it copy the WAL files? No — confirmed by reading the code, and this is the single most important divergence from the layear spec.** `VoiceMemoDatabase.ensureConnection()` opens the live path directly: `new Database(this.dbPath, { readonly: true })` (`src/services/voice-memo-db.ts:22-27`), where `dbPath` comes straight from `getDatabasePath()` in `src/utils/paths.ts:30-42`, which just does `existsSync` checks on `~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/CloudRecordings.db` and returns that path unchanged. `better-sqlite3`'s readonly mode still opens the real file (and, transparently, its `-wal`/`-shm` siblings if present) in place — there is no copy-to-temp step anywhere in the codebase (confirmed by `grep`; no `tmp`/`copyFile`/`mkdtemp` anywhere in `src/`). This is fine for a query tool used interactively, but it is exactly the pattern layear's own README warns against: *"Always copy the db + `-wal` + `-shm` to a temp location and read the copy. Never open the live file read-write."* Readonly mode is a safety net but not equivalent — a long-running `layear watch` daemon holding a readonly handle on the live file while the Voice Memos process is actively writing/checkpointing the WAL is a heavier, riskier access pattern than a one-shot MCP query.

**Columns read:** only `Z_PK`, `ZPATH`, `ZCUSTOMLABEL`, `ZENCRYPTEDTITLE`, `ZDATE`, `ZDURATION` (`src/services/voice-memo-db.ts:71-77, 92-96`). It does **not** read `ZUNIQUEID` or `ZFOLDER` at all — it uses the Core Data primary key `Z_PK` as the memo identity instead (`rowToVoiceMemo`, `voice-memo-db.ts:30-43`). That's a real gap against layear's spec, which explicitly calls out `ZUNIQUEID` as the only safe identity key (titles/timestamps aren't stable, and presumably `Z_PK` can be reused/renumbered across Core Data compaction in ways `ZUNIQUEID` — a UUID — is not). Any vendored version of this reader needs `ZUNIQUEID` added before it can be used for idempotent state tracking.

**Search/list:** simple `LIKE` filtering on `ZCUSTOMLABEL`/`ZENCRYPTEDTITLE`, ordered by `ZDATE DESC`, offset/limit pagination (`voice-memo-db.ts:45-87`). Straightforward and reusable as a reference, but it's a synchronous, tiny query surface — nothing about watching the folder for new/changed rows.

**Path resolution / multi-version support:** `src/utils/paths.ts:6-13` tries three candidate directories to support pre-Sonoma layouts, which layear's README (verified against macOS 26.5.1 only) doesn't currently attempt. Worth keeping as reference even though we can't verify the older two paths ourselves.

## Full Disk Access handling

**There is no programmatic detection or prompting at all.** I searched the whole `src/` tree for TCC/AppleEvents/permission-check patterns — none exist. The only "handling" is:
1. A generic thrown error when the DB path can't be found: *"Voice Memos database not found. Ensure Voice Memos app has been opened at least once and Full Disk Access is granted."* (`voice-memo-db.ts:16-20`) — this fires identically whether the real cause is missing FDA, Voice Memos never opened, or a path-layout change; it can't distinguish.
2. README prose telling the human to go grant FDA manually via System Settings > Privacy & Security > Full Disk Access (`README.md`, "Permissions" section).

There's no attempt to detect current TCC grant state (e.g. by probing `~/Library/Application Support/com.apple.TCC/TCC.db` or catching a specific `EPERM`/`EACCES` from the `existsSync`/`Database` open and mapping it to an FDA-specific message), and no attempt to deep-link into System Settings' FDA pane. This is the weakest part of the codebase relative to what the layear ticket was hoping to imitate — there's genuinely nothing to borrow here beyond "write a good error message and point at the settings pane in prose."

## MCP tool surface

Five tools, registered in `src/server.ts:66-137`, each a thin Zod-validated wrapper returning a JSON string as MCP `text` content:

| Tool | File | Does |
|---|---|---|
| `list_voice_memos` | `src/tools/list-memos.ts` | paginated/searchable list from the DB |
| `get_voice_memo` | `src/tools/get-memo.ts` | single memo metadata by `id` (`Z_PK`) |
| `get_audio` | `src/tools/get-audio.ts` | returns file path, or base64-encodes the `.m4a` (`readFileSync` into memory — no streaming, will be a problem for large files over MCP) |
| `get_transcript` | `src/tools/get-transcript.ts` | reads the `tsrp` MPEG-4 atom out of the m4a directly (see note below) |
| `transcribe_memo` | `src/tools/transcribe.ts` | shells to the Swift helper, returns transcript JSON, explicitly notes the result is **not** written back to the original file |

**Worth imitating for `layear mcp` in v0.2?** Partially. The tool *shapes* (list/get/get-audio/get-transcript/transcribe, one Zod schema + one JSON-string handler each) are a clean, small pattern worth copying directly — it's a good MCP skeleton. But the identity model (`Z_PK` instead of `ZUNIQUEID`), the live-DB read, and the lack of any watcher/state concept mean the *implementation* underneath those tool shapes isn't reusable as-is for a daemon that has to be idempotent and resumable per layear's design rules. Also worth noting: `get_transcript` here extracts Apple's own on-device transcript (the `tsrp` atom) rather than anything layear generates — useful as a "bonus if present" source per the README's own findings, but it's a different code path from `transcribe_memo`/our STT pipeline.

One cross-check worth flagging: this project's README and `PROJECT_PLAN.md` assert Apple stores transcripts in a `tsrp` MPEG-4 atom under `moov/trak/udta/tsrp`, and `src/utils/mp4-parser.ts` implements a from-scratch atom walker to extract it. layear's own README states `ffprobe` on an iOS 26.5.2 recording showed no transcript atom and nothing text-like in the raw bytes. These aren't necessarily contradictory — `ffprobe`'s format-metadata output doesn't enumerate arbitrary custom `udta` atoms, so it can miss a `tsrp` box that a byte-level atom walker would find, and the transcript is described as generated lazily by the Voice Memos UI (so a file that was never opened in Voice Memos may simply not have one yet). But it means the "no transcript on disk" verdict in layear's README hasn't been double-checked with an atom-level parser like this one — worth a follow-up spike before fully writing off the "harvest Apple's transcript for free" path, using `src/utils/mp4-parser.ts:75-106` as the reference implementation.

## Overall code quality and verdict: **vendor selectively, don't blanket-vendor, don't rewrite from nothing**

The codebase is small (well under 1,000 lines across `src/`), has a real test suite (`tests/` mirrors `src/` 1:1, mocks `better-sqlite3` and `child_process`), has CI (lint + test), and is cleanly organized (services/tools/utils split, Zod schemas colocated with tool definitions). It's not a "weekend script" in the pejorative sense — it's a small, honestly-scoped, well-tested reference implementation. But scoped for a different job: an interactive, human-in-the-loop MCP query tool, not an unattended daemon.

Concretely, per component:

- **MPEG-4 atom parser (`src/utils/mp4-parser.ts`)** — vendor this close to verbatim. It's self-contained, well-tested, has no daemon-specific assumptions, and directly extracts Apple's own transcript when present. Cite it, attribute it in `NOTICE`, take it.
- **Swift helper (`swift-helper/`)** — read for the API sequencing (auth flow, on-device flag, JSON output shape), don't vendor as-is. It has no chunking for real meeting-length audio, which is the exact case layear exists for, and the project's own plan doc admits the gap. layear needs either: (a) a rewritten helper that windows long files into sub-minute segments and stitches results, or (b) skip `SFSpeechRecognizer` entirely for anything but short memos and lean on the BYOK cloud/whisper.cpp path for long recordings, with `SFSpeechRecognizer` as the free default for short ones only. Either way this is new code, informed by having this file open in a tab.
- **DB reader (`src/services/voice-memo-db.ts`, `src/utils/paths.ts`)** — read for structure (the multi-path fallback in `paths.ts` is useful), rewrite the core logic. It's missing the WAL-copy-to-temp step layear's spec requires, and it keys off `Z_PK` instead of `ZUNIQUEID`. These are two of layear's explicit non-negotiable design rules (read-only-on-a-copy, idempotent-by-`ZUNIQUEID`), so this component needs real changes, not a vendor-and-move-on.
- **FDA handling** — nothing to vendor. There's no detection logic to take. layear will need to write its own (probe for the specific errno on DB-copy failure, distinguish "FDA missing" from "Voice Memos never opened" from "path layout changed," and ideally shell out to open System Settings' FDA pane directly) — this is a `layear doctor` concern, not something this repo solves.
- **MCP tool surface** — imitate the *shape*, not the implementation, for `layear mcp` in v0.2. Good precedent for how small and focused each tool handler should be.

Net: apple-voice-memo-mcp earns its "highest-value borrow" billing for the atom parser and as a working reference for the Swift/`SFSpeechRecognizer` plumbing, but the two pieces layear's spec cares about most — the WAL-safe DB copy and long-recording handling — are exactly the two pieces this project doesn't solve. Budget for writing both from scratch.
