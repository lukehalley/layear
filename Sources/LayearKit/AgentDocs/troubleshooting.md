# Troubleshooting

Start with `layear doctor --json`. Eight checks, each with a `pass` flag and, on failure, a
`hint` that names the exact fix. The rest of this page is what those failures mean.

## Full Disk Access denied

Symptom: exit 6, "Voice Memos database not found", or a `voice-memos-dir` check that
cannot read the directory. `layear list` shows nothing at all.

macOS protects the Voice Memos container. The grant goes to the terminal app that runs
layear, not to the binary — `doctor` names the app it detected in the hint. Add it under
System Settings → Privacy & Security → Full Disk Access, then restart that app and rerun
`doctor`.

## A recording sits at `waiting-icloud`

Expected on the first scan that sees it: readiness requires the file to be unchanged
between two scans, so nothing is ever processed the first time it appears. Run `sync`
again, or leave `watch` running.

Still waiting after that means iCloud has not downloaded the audio. Open Voice Memos and
select the recording to force the download, then rerun. After 24 hours `layear list`
relabels the state `stuck`; that is the same condition, not a different one.

## Notes have a transcript but no summary

Symptom: exit 7, and the TL;DR reads "Not summarised — configure an LLM provider".

No `llm.provider` is set, or its key is missing. Configure one and rerun `sync` — the
affected recordings become eligible again automatically and are not re-transcribed:

```
layear config set llm.provider anthropic
layear config set anthropic.api_key <key>
layear sync
```

## macOS below 26

Symptom: exit 5, "on-device STT requires macOS 26".

There is no on-device path before macOS 26. Use Deepgram:

```
layear config set stt.provider deepgram
layear config set deepgram.api_key <key>
```

## ffmpeg not found

Only matters for Deepgram, which needs 16 kHz mono WAV. The default on-device provider
reads Voice Memos `.m4a` files directly and never shells out. `doctor` passes the ffmpeg
check unless `stt.provider` is `deepgram`.

```
brew install ffmpeg
```

## `layear watch` refuses to start

Exit 1, "another layear watch already holds …". One daemon per machine, by design. Stop
the other one — the message carries its pid.

## Something else

`layear list --json` gives per-recording, per-stage status. `layear show <id>` prints the
sidecar for one recording (any unique id prefix works). Failed stages retry up to 3 times,
but only for `provider` and `interrupted` errors; see `layear agent pipeline`.
