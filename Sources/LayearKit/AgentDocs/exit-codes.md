# Exit codes

Branch on the exit code. Never string-match the output. With `--json`, a failing command
also writes `{"schema_version":"1","code":…,"slug":…,"message":…,"hint":…}` to stderr, and
`code` always equals the process exit code.

| Code | Slug | When you see it | What to do |
|---|---|---|---|
| 0 | `ok` | The command did what it was asked. `sync` processed at least one recording with no failures. | Nothing. |
| 1 | `unexpected` | An error with no better classification: a corrupt state db, an unwritable artifact, `doctor` reporting at least one failed check. | Run `layear doctor` and read the failing check's hint. |
| 2 | `usage` | Bad flag, unknown config key, unknown `agent` topic, unresolvable or ambiguous id, invalid `--cursor`. Nothing was attempted. | Fix the arguments. The `hint` names the valid form. Do not retry unchanged. |
| 3 | `nothing-to-do` | No work was available. `sync` found nothing ready; `show` was asked for a recording with no note yet. | Not an error. For `sync`, wait for iCloud or the next scan — a recording is never ready on the first scan that sees it. |
| 4 | `auth` | A key is missing or was rejected: no LLM configured at all, no Deepgram key, HTTP 401/403 from a provider. | `layear config set <provider>.api_key <key>`, or set the matching `LAYEAR_*` env var. Do not retry unchanged. |
| 5 | `provider` | The provider failed for a reason retrying may fix: network error, HTTP 429, 5xx, unparseable model output. Also on-device STT on macOS below 26. | Retry later. If it is the macOS version, configure Deepgram instead. |
| 6 | `audio` | The audio or Apple's database could not be read: missing `CloudRecordings.db` (usually no Full Disk Access), ffmpeg missing or failing, an undecodable file. | `layear doctor`. |
| 7 | `partial` | Some recordings were processed and some failed in the same scan. Most commonly: transcription succeeded, no LLM is configured, so notes are transcript-only. | Read `layear list --json` for per-stage status, fix the failing ones, run `sync` again. Already-processed recordings are not redone. |

When a `sync` produces only failures, the exit code is the most frequent failure code
among them, ties broken towards `provider`. When it produces any successes alongside
failures, it is always 7.
