# Pipeline

`layear sync` runs one scan and exits. `layear watch` runs the same scan on a loop: on
every write to the Voice Memos directory (2 s debounce) and at least every
`watch.interval` seconds. One `watch` per machine, enforced by a lock file; a second one
exits 1.

## One scan

1. **Scan.** Copy Apple's `CloudRecordings.db` (plus `-wal`/`-shm`) to a temp dir, read
   the copy read-only, delete it. Apple's files are never opened for writing. Recordings
   are upserted by `ZUNIQUEID`, which is the `layear_id` everywhere else. A recording that
   has disappeared from Apple's db is tombstoned and skipped from then on.
2. **Readiness.** A recording is processed only once every one of these holds:
   - the audio file exists and has no `.<name>.m4a.icloud` placeholder beside it;
   - its size and mtime are identical to what the previous scan recorded;
   - its decoded duration is within 10% of the duration Voice Memos stored.
   The second condition means a newly seen recording is **never** processed on the first
   scan that sees it — stability is measured across scans. `watch` picks it up on the next
   trigger; `sync` needs a second run.
3. **Transcribe.** Prepares audio if the provider needs it (Deepgram: ffmpeg to 16 kHz
   mono WAV; apple: the `.m4a` as-is), transcribes, writes
   `artifacts/<id>/transcript.json`, and indexes the text for search.
4. **Summarise.** Sends the transcript to the LLM, writes `artifacts/<id>/summary.json`.
   Transcripts under 20 words short-circuit without a call. Over 100k characters they are
   split into 30-minute windows with 2-minute overlap, summarised separately, then merged.
   Output that is not valid JSON gets exactly one repair round-trip.
5. **Render.** Writes the markdown note and the JSON sidecar. Runs even when summarise
   failed terminally, in which case the note is transcript-only.

Events for every step stream as NDJSON from `layear watch --json`:
`scan_started`, `recording_seen`, `recording_ready`, `stage_started`, `stage_finished`,
`note_written`, `error`, `scan_finished`.

## Idempotency

Stage results are recorded per recording per stage. A stage that succeeded is never run
again, so re-running `sync` any number of times re-bills nothing. Render is the one
exception: it reruns when the summary is newer than the note, and rewrites in place at the
existing path rather than creating a second file.

## Retries

3 attempts per stage. Only `provider` and `interrupted` failures are retried — a network
blip, a 429, a 5xx, a killed process. Anything else (`auth`, `audio`, `usage`,
`unexpected`) is terminal on the first attempt, because retrying cannot fix it. One
special case: recordings whose summarise failed with `auth` become eligible again as soon
as an LLM provider is configured.

## Backfill

There is no separate backfill command. The first `sync` on a machine sees the whole
archive, and work is ordered oldest-first (`recorded_at ASC`), so a large library
processes in chronological order. Transcribing hundreds of recordings takes a while; on
the default on-device provider it costs nothing.
