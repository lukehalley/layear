# Glossary

Terms as this codebase uses them.

**Recording** — one Voice Memos item, identified by Apple's `ZUNIQUEID`, which layear
surfaces as `layear_id`.

**Ready** — the predicate that says a recording can be processed: the audio file exists
with no `.icloud` placeholder, its size and mtime are unchanged since the previous scan,
and its decoded duration is within 10% of the duration Apple recorded. Stability is
measured across two scans, so a newly seen recording is never ready on the first one.

**Stage** — one step of the pipeline: `transcribe`, `summarise`, or `render`.

**Stage Run** — one attempt at a stage for one recording, with its own status, provider,
cost, error, and artifact path. Retries add runs; they never overwrite one.

**Artifact** — the output a stage writes to disk: `transcript.json` and `summary.json`
under `~/Library/Application Support/layear/artifacts/<id>/`, and the note itself for the
render stage.

**Note** — the human-readable markdown file with YAML frontmatter, written to
`output.dir`.

**Sidecar** — the JSON file beside the note, same basename. The machine contract and the
source of truth; the note is a rendering of it.

**Tombstone** — the mark on a recording that has disappeared from Apple's database. Its
row and notes stay; it is skipped by every later scan.

**Provider** — a pluggable backend. An **STT provider** turns audio into a transcript
(`apple`, `deepgram`); an **LLM provider** turns a transcript into a summary (`anthropic`,
`openai`, `ollama`).

**Backfill** — processing an existing archive rather than new arrivals. Not a separate
command: the first sync sees everything and works oldest-first.

**Keyterms** — domain words passed to the STT provider to bias recognition, configured as
`stt.keyterms`. What stops company and product names being flattened into common words.
