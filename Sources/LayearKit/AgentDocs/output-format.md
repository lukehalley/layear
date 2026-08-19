# Output format

Two files per recording, same directory, same basename: a markdown note for humans and a
JSON sidecar for machines. The sidecar is the source of truth — the markdown renders
exactly what it carries, never the other way round. Parse the sidecar, not the markdown.

Path: `<output.dir>/<YYYY>/<YYYY-MM-DD> <slug>.md` and `… .json`, slug from the title or
`voice memo HHMM` when untitled. Take the path from `layear list --json` (`note_path`)
rather than reconstructing it.

## The note

Empty sections are omitted entirely, `folder` is omitted when the recording is not in one,
and `llm` is omitted from `providers` when nothing summarised it.

```
---
layear_id: 8F3C21AA-0B44-4E7D-9C10-6D2E5A1B7F90
title: Weekly sync
date: 2026-08-18T10:02:00+10:00
duration_s: 1284
source: voice-memos
folder: Work
tags: [meeting]
providers: {stt: apple.speechtranscriber, llm: anthropic}
schema_version: "1"
---

# Weekly sync

> One-paragraph TL;DR, rendered as a blockquote.

## Decisions
- One line per decision.

## Action items
- [ ] Send the revised estimate — **Priya** (due 2026-08-22)

## Notes
- One line per topic.

## Transcript
[00:00] First utterance.
[00:07] Second utterance.
```

## The sidecar

Stable machine contract, `schema_version` `"1"`. Every key below is always present;
optional values are explicit `null`, never missing. Keys are sorted, output is pretty
printed.

```json
{
  "schema_version": "1",
  "layear_id": "8F3C21AA-0B44-4E7D-9C10-6D2E5A1B7F90",
  "title": "Weekly sync",
  "recorded_at": "2026-08-18T10:02:00+10:00",
  "duration_s": 1284,
  "source": "voice-memos",
  "folder": "Work",
  "transcript": {
    "provider": "apple.speechtranscriber",
    "language": "en-AU",
    "segments": [
      { "start": 0.0, "end": 6.8, "text": "First utterance.", "speaker": null }
    ]
  },
  "summary": {
    "type": "meeting",
    "tldr": "One paragraph.",
    "decisions": ["One line per decision."],
    "action_items": [
      { "text": "Send the revised estimate", "owner": "Priya", "due": "2026-08-22" }
    ],
    "topics": ["One line per topic."]
  },
  "costs": { "stt_usd": 0, "llm_usd": 0 },
  "generated_at": "2026-08-18T10:31:44+10:00",
  "note_path": "2026/2026-08-18 weekly sync.md"
}
```

- `layear_id` — Apple's `ZUNIQUEID`. Stable across runs, safe as a primary key.
- `duration_s` — integer seconds. `segments[].start`/`end` are float seconds.
- `speaker` — always `null` in v0.1; diarisation is not implemented.
- `summary.type` — `meeting`, `memo`, or `other`. Anything else is coerced to `other`.
- `action_items[].owner` / `.due` — `null` when the summariser did not identify one;
  `due` is free text, not a validated date.
- `costs.stt_usd` — 0 for on-device, an estimate from published per-minute rates for
  Deepgram. `costs.llm_usd` is 0 in v0.1: providers do not report token usage back.
- `note_path` — relative to `output.dir`.

`layear show <id>` prints this file verbatim, so `--json` changes nothing there.
