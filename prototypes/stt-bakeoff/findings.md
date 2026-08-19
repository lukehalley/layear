# STT bakeoff: on-device Apple speech vs cloud

Resolves [#9](https://github.com/lukehalley/layear/issues/9), part of the wayfinder map in [#1](https://github.com/lukehalley/layear/issues/1).

Run 2026-08-19 on macOS 26.5.1 (Apple Silicon) against three real Voice Memos recordings — in-person, single-mic, multi-speaker conversations with Australian/Irish accents, distance from mic, and heavy crosstalk. The hardest realistic input layear will see. Transcripts are **not** committed (private audio); the harness (`bakeoff.swift`) reproduces the run on any machine.

## SpeechTranscriber (SpeechAnalyzer API, macOS 26+)

| Input | Audio length | Wall time | Speed |
|---|---|---|---|
| short memo | 62 s | 3.0 s | ~21× realtime |
| meeting | 19 min | 16.6 s | ~69× realtime |
| meeting (trimmed) | 10 min | 13.7 s | ~44× realtime |

- Zero cost, zero network, zero API key, and — notably — **zero permission prompt**: SpeechAnalyzer required no TCC authorization from a bare CLI binary.
- `en_AU` natively supported (30 locales listed at runtime); assets auto-downloaded on first use in seconds.
- Quality: coherent, punctuated, sentence-cased; the conversation is followable end to end and entirely usable as LLM summarisation input.
- Systematic weaknesses: **entity garbling** (product names rendered as common words — e.g. "Xero" → "zero"/"0", which is genuinely ambiguous in a bookkeeping conversation), garbled fragments during fast crosstalk, and no speaker separation (expected; diarisation is a v0.2 stage per #6).

## SFSpeechRecognizer (the macOS 13–15 fallback)

**Aborts (SIGABRT) when `requestAuthorization` is called from a bare CLI binary**, even with `NSSpeechRecognitionUsageDescription` embedded via the `__info_plist` linker section, and leaves nothing in the TCC log. The embedded-plist trick that satisfies other TCC services is not sufficient for Speech authorization in this shape. Consequence for layear: the pre-macOS-26 on-device path needs its own spike at implementation time (bundle-shaped helper or documented BYOK-only guidance for older Macs). Tracked in #11's resolution.

## Deepgram (cloud reference)

Not run — no API key was available in the environment. The comparison column can be added by re-running `bakeoff` once a key exists; the verdict below does not depend on it.

## Verdict

**On-device is a credible zero-key default on macOS 26+, not a degraded path.** Speed is effectively free (69× realtime), quality is fully sufficient for summarisation, and the failure modes (entity names, crosstalk) are exactly the ones cloud BYOK with keyterm prompting fixes — which keeps the honest pitch simple: works out of the box; add a Deepgram key for names-heavy meeting accuracy and (v0.2) diarisation.

Bonus finding: `AVAudioFile` consumed Voice Memos `.m4a` files directly — **ffmpeg is not needed on the default path**, only for cloud provider audio prep. Adopted in #11.
