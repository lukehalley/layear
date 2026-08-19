# Diarisation options for single-mic meeting recordings

Research for [#6](https://github.com/lukehalley/layear/issues/6), part of the wayfinder map in [#1](https://github.com/lukehalley/layear/issues/1). Answers the v0.2 diarisation-approach question: realistic options for **single-mic, no-channel-separation** recordings (a Voice Memos recording of an in-person or one-mic meeting — the hard case, as opposed to a Zoom recording with per-participant tracks).

## TL;DR

- The right cloud feature is **diarisation**, not multichannel. Deepgram's own docs say so explicitly for exactly this case: with one channel and multiple people, "Multichannel will probably not provide you with enough information. However, Diarization could provide information to help you identify each person speaking." ([Deepgram: Multichannel vs. Diarization](https://developers.deepgram.com/docs/multichannel-vs-diarization))
- On an independent head-to-head benchmark (DIHARD III, published by pyannoteAI, 2026-08-18), **local pyannote beats every commercial API tested by roughly 2x**: pyannote 19.8% DER vs. Speechmatics 31.3%, Deepgram Nova 3 39.1%, AssemblyAI Universal Streaming v3 39.2%. The benchmark's own conclusion: the gap is concentrated in missed speech, not speaker confusion. This is a streaming/real-time comparison, not batch, and it's published by a commercial pyannote spinoff — not neutral, but it's the only source found with named-dataset DER numbers rather than marketing accuracy claims. ([pyannoteAI: Streaming diarization benchmark](https://www.pyannote.ai/blog/streaming-diarization-benchmark))
- **pyannote.audio the library is MIT, but the pretrained weights are gated on Hugging Face per-account** — each end user needs their own HF account, token, and gate acceptance. The newer `speaker-diarization-community-1` weights are CC-BY-4.0 (commercial use OK, attribution required); the still-used `speaker-diarization-3.1` weights carry no separate stated licence beyond the gate. Neither can be silently bundled into a shipped CLI without either (a) making every user do the HF dance themselves, or (b) using a wrapper that has already discharged the redistribution/attribution terms. ([HF: speaker-diarization-3.1](https://huggingface.co/pyannote/speaker-diarization-3.1); [HF: speaker-diarization-community-1](https://huggingface.co/pyannote/speaker-diarization-community-1))
- **FluidAudio** (Swift, Apache-2.0, CoreML/Apple Neural Engine, no PyTorch/Python at runtime) is the best-fit local option for a shipped macOS CLI — but its diarisation is a CoreML port of pyannote's `community-1` pipeline, so it inherits the same underlying CC-BY-4.0 attribution question one layer down; worth a direct licence check before relying on it. ([GitHub: FluidInference/FluidAudio](https://github.com/FluidInference/FluidAudio))
- **WhisperX** is Whisper + forced alignment + pyannote diarisation as a third pass — same pyannote licence/gating baggage, and its own README documents **no Metal/MPS acceleration on macOS**, only a CPU fallback (`--compute_type int8 --device cpu`). Not fast on Apple Silicon by design. ([GitHub: m-bain/whisperX](https://github.com/m-bain/whisperX))
- **NVIDIA NeMo (Sortformer/MSDD)** is CUDA-centric with no documented Apple Silicon path — not viable for a Mac CLI. Parakeet itself is an ASR model family with no bundled diarisation; it would still need pyannote/NeMo/FluidAudio alongside it. ([GitHub: NVIDIA/NeMo](https://github.com/NVIDIA/NeMo))
- **whisper.cpp's `-tdrz` (tinydiarize) is not diarisation** — it only marks speaker-turn boundaries, not speaker identity, so it can't label "Speaker 1 / Speaker 2." ([whisper.cpp PR #1058](https://github.com/ggml-org/whisper.cpp/pull/1058))
- **Diarisation is architecturally decoupled from STT and can be layered onto stored audio later.** WhisperX itself runs diarisation as a separate pass after transcription and merges by timestamp; pyannote, FluidAudio, and sherpa-onnx all take a raw audio file as input regardless of what produced the transcript. The only requirement for backfilling v0.2 diarisation onto the v0.1 archive is that the **original audio is still on disk** — not just the transcript text. This matches layear's existing design (audio lives in Voice Memos' own folder, read-only) and its own "every stage resumable" rule.

## 1. Provider-native cloud diarisation

### Deepgram

- **Fit for single-mic audio**: explicitly recommended over multichannel for this case (see TL;DR quote). Diarisation works "regardless of channel," i.e. it doesn't need or want separated tracks. ([Deepgram: Multichannel vs. Diarization](https://developers.deepgram.com/docs/multichannel-vs-diarization))
- **Model support**: diarisation is compatible with all Nova batch models (Nova-1/2/3, Enhanced, Base); Whisper-based Deepgram models don't support it. Supports pre-recorded audio, not just live streaming — a plain file upload gets diarisation as part of the same batch transcription call. ([Deepgram: Speaker Diarization](https://developers.deepgram.com/docs/diarization); [Deepgram: Pre-Recorded Audio](https://developers.deepgram.com/reference/speech-to-text/listen-pre-recorded))
- **Speaker count**: auto-detected, no documented maximum.
- **Cost**: Nova-3 Monolingual pre-recorded is $0.0043/min pay-as-you-go, $0.0036/min on the Growth plan. Diarisation is shown as included in the base transcription price on the current pricing page, not billed as a separate line item. ([Deepgram Pricing](https://deepgram.com/pricing))
- **Quality**: 39.1% DER on the pyannoteAI DIHARD III streaming benchmark (see TL;DR and §1.4).

### AssemblyAI

- **Docs**: diarisation runs on the `universal-3-5-pro` / `universal-2` models. Accuracy is explicitly speaker-airtime-dependent — "each speaker should have at least 30 seconds of continuous speech" for good attribution, which matters for meetings with a quiet or occasional speaker. ([AssemblyAI: Speaker Diarization](https://www.assemblyai.com/docs/speech-to-text/speaker-diarization))
- **Speaker count**: `speakers_expected` for an exact count, or `min_speakers_expected` / `max_speakers_expected` as hard bounds. If unset, `max_speakers_expected` auto-scales: 10 for 2–10 minute audio, 30 for 10+ minutes.
- **Cost**: base Universal-2 transcription is $0.15/hr, Universal-3.5 Pro is $0.21/hr. Diarisation is a **stacking add-on**, not included: +$0.02/hr (async, standard difficulty), +$0.065/hr (async, "experimental" — harder audio or higher speaker count), +$0.12/hr (streaming). ([AssemblyAI Pricing](https://www.assemblyai.com/pricing))
- **Quality**: 39.2% DER on the same DIHARD III streaming benchmark, essentially tied with Deepgram.

### Other providers checked

- **Google Cloud Speech-to-Text**: diarisation works on mono audio (the docs' own worked example uses `commercial_mono.wav`) but requires explicitly setting `min_speaker_count` and `max_speaker_count`, and **`max_speaker_count` is hard-capped at 6** — a real constraint for anything past a small meeting. Base V2 transcription is $0.016/min; no separate diarisation surcharge found on the rate card. ([Google Cloud: Multiple voices](https://docs.cloud.google.com/speech-to-text/docs/multiple-voices))
- **Azure AI Speech**: Conversation Transcription accepts an expected speaker count or `'auto'`; diarisation adds roughly 20% processing overhead to the same real-time pipeline. It's included at no extra cost with Fast Transcription; a ~$0.30/hr diarisation add-on figure for some batch STT tiers came from a Microsoft Q&A community thread rather than the canonical pricing page, so treat that specific number as unverified until checked directly against Azure's pricing page.
- **Speechmatics**: diarisation is explicitly built for "multiple speakers in the same audio recording," i.e. single-stream, with configurable sensitivity, a max-speakers setting, and a "prefer current speaker" bias. No DER number published on their own docs, but the independent DIHARD III benchmark puts it at 31.3% DER — second-best of the commercial APIs tested, still ~1.6x pyannote's error rate. ([Speechmatics docs](https://docs.speechmatics.com))
- **Gladia**: not a proprietary diarisation model — it wraps Whisper for STT and **pyannote** for diarisation under a hosted API. Speaker count is a hint, not a hard constraint. Effectively "pyannote as a service" if the licence/gating friction of running pyannote yourself is the blocker. ([Gladia docs: Speaker diarization](https://docs.gladia.io/chapters/audio-intelligence/speaker-diarization))
- **Otter.ai / Rev.ai**: no primary technical documentation with DER or methodology found. Otter is a consumer product using voice-profile matching for recurring speakers; Rev's near-perfect attribution is via human transcription ($1.50–1.99/min), not automated diarisation. Neither is a useful data point for automated-diarisation quality.

### Independent comparative benchmark

pyannoteAI published a DIHARD III streaming diarisation benchmark on 2026-08-18 comparing itself against Deepgram, AssemblyAI, and Speechmatics head-to-head: ([pyannoteAI: Streaming diarization benchmark](https://www.pyannote.ai/blog/streaming-diarization-benchmark))

| Provider | DER | False Alarm | Missed Speech | Speaker Confusion |
|---|---|---|---|---|
| pyannote API | 19.8% | 4.8% | 7.7% | 7.3% |
| Speechmatics real-time v2 | 31.3% | 6.2% | 19.7% | 5.5% |
| Deepgram Nova 3 | 39.1% | 4.6% | 25.3% | 9.3% |
| AssemblyAI Universal Streaming v3 | 39.2% | 6.9% | 20.4% | 11.8% |

Two important caveats: this is published by a commercial pyannote spinoff, so it isn't neutral, and it's a **streaming** comparison — no equivalent batch-mode DER comparison across these providers was found. No benchmark scoped specifically to "single-mic phone/laptop recording of an in-person meeting" (as opposed to DIHARD's broader far-field/broadcast/call-center mix) was found either — that's a real gap, and the numbers above should be read as directionally useful rather than a guarantee of what layear will see on actual Voice Memos audio.

## 2. Local diarisation

### pyannote.audio

- **Quality**: `speaker-diarization-3.1` — 18.8% DER on AMI (headset mic), 11.3% on VoxConverse, 12.2% on AISHELL-4. The newer `speaker-diarization-community-1` improves on this: 17.0% DER on AMI-IHM, 11.7% on AISHELL-4. ([HF: speaker-diarization-3.1](https://huggingface.co/pyannote/speaker-diarization-3.1); [HF: speaker-diarization-community-1](https://huggingface.co/pyannote/speaker-diarization-community-1))
- **Licence & gating**: the `pyannote.audio` library is MIT ([GitHub](https://github.com/pyannote/pyannote-audio)). The pretrained weights are gated on Hugging Face — downloading requires an HF account, a personal access token, and agreeing to a form (which includes agreeing to be contacted about pyannoteAI's paid cloud service). `community-1`'s weights are explicitly CC-BY-4.0 (commercial use allowed, attribution required); `3.1`'s card states no separate licence beyond the gate itself. **This gating is per-account by design** — there is no documented path to accept it once and redistribute a shared token to end users of a shipped CLI. A commercial-grade successor, `precision-2`, exists but is cloud-only via pyannoteAI's paid API, not a local/offline option.
- **Dependency weight**: requires PyTorch + torchaudio + ffmpeg (via torchcodec). No ONNX-only path — this is a heavy runtime dependency for something meant to ship as a lean CLI.
- **Speed on Apple Silicon**: no official Apple Silicon benchmark from the pyannote team itself (their own numbers are H100-based, ~31s to process an hour of audio). Third-party academic benchmarking work (SDBench) has run pyannote 3.1 via PyTorch's MPS backend on an M2 Ultra, and informal M4 optimisation work exists, but there's no clean, citable official real-time-factor number for Apple Silicon.
- **Maintenance**: actively maintained; pyannote split into an open community track (`community-1`, MIT/CC-BY) and a commercial cloud track (`precision-2`) as part of a 2026 restructuring.

### WhisperX

- **Architecture**: Whisper transcription → wav2vec2 forced alignment (word-level timestamps to ~30ms accuracy) → pyannote diarisation as a third, separate pass, merged by timestamp. Confirms diarisation is not intrinsic to Whisper — it's always a bolt-on model. ([GitHub: m-bain/whisperX](https://github.com/m-bain/whisperX))
- **Licence**: WhisperX itself is BSD-2-Clause, but since it calls pyannote's `community-1` under the hood, it inherits the same HF gating and CC-BY-4.0 attribution question as pyannote directly.
- **Apple Silicon**: no MPS/Metal acceleration. The README documents an explicit CPU fallback for macOS (`--compute_type int8 --device cpu`) — it's effectively CUDA-first with Mac support as CPU-only.
- **Maintenance**: active (23.6k GitHub stars, 558 commits), originally presented at INTERSPEECH 2023.

### NVIDIA NeMo (Sortformer / MSDD)

- Apache-2.0 licensed, but the docs list "NVIDIA GPU + CUDA (required for training; recommended for inference)" with no documented Apple Silicon path. ([GitHub: NVIDIA/NeMo](https://github.com/NVIDIA/NeMo))
- Parakeet (the ASR model family sometimes mentioned alongside NeMo) does not come bundled with diarisation — it would need NeMo's separate diarisation toolkit, pyannote, or FluidAudio run alongside it regardless.
- **Not viable for a Mac-shipped CLI** without routing to a CUDA box, which breaks layear's local-only requirement.

### FluidAudio (Swift / CoreML) — the standout local fit

- Pure Swift, Apache-2.0, no PyTorch or Python at runtime — models are compiled to CoreML and run on the Apple Neural Engine. ([GitHub: FluidInference/FluidAudio](https://github.com/FluidInference/FluidAudio))
- Its offline diarisation pipeline is explicitly described as pyannote's `community-1` pipeline (powerset segmentation + WeSpeaker + VBx) converted to CoreML — meaning the wrapper and conversion code are Apache-2.0, but the underlying weights still trace back to pyannote's CC-BY-4.0 lineage. Whether FluidAudio's CoreML redistribution already discharges the attribution requirement, or whether layear would need to add its own attribution when shipping FluidAudio's bundled `.mlmodelc` files, is worth a direct check before relying on it in a commercial-facing product.
- Benchmark cited in the README: ~190x real-time for ASR on an M4 Pro; no headline DER number is stated, though the project ships its own `diarization-benchmark` tool that reports DER/JER/RTFx.
- Active project: 2.7k stars, 671 commits, v0.12.4, reportedly used in 40+ shipping apps.
- **This is the option most consistent with layear's constraints**: no Python/PyTorch dependency, Apple Silicon-native, permissively licensed wrapper, ships as compiled models rather than requiring each user to individually accept a Hugging Face gate.

### sherpa-onnx

- Apache-2.0, ONNX Runtime-based, includes a diarisation example, native arm64 macOS builds. ([GitHub: k2-fsa/sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx))
- Lighter dependency footprint than PyTorch-based options, but no DER or Apple Silicon speed numbers were found in primary docs — worth a hands-on spike before relying on it, but a reasonable fallback/comparison point to FluidAudio.

### whisper.cpp (`-tdrz` / tinydiarize)

- **Not real diarisation.** The `-tdrz` flag only detects speaker-turn *boundaries* — it flags "the speaker changed here," not "which speaker this is." It can't produce "Speaker 1 said X, Speaker 2 said Y" labels on its own. ([whisper.cpp PR #1058](https://github.com/ggml-org/whisper.cpp/pull/1058))
- Given layear already plans to borrow whisper.cpp for local STT (per the README's "Borrowing from open source" table), this is worth knowing precisely so nobody mistakes `-tdrz` for a diarisation solution later — it would need to be paired with an actual diariser (FluidAudio, sherpa-onnx, or pyannote) to get speaker identity.

## 3. Can diarisation be layered onto stored audio later, or must it happen at STT time?

**It can be layered on later — this is the normal architecture, not a workaround.** Every diarisation approach surveyed here (pyannote, FluidAudio, sherpa-onnx, and the WhisperX pipeline that wraps pyannote) treats diarisation as a **separate pass over the raw audio**, independent of which engine produced the transcript:

- WhisperX's own pipeline runs Whisper transcription first, then alignment, then diarisation as a third stage, and merges the speaker-labelled segments with the transcript's word timestamps after the fact. ([GitHub: m-bain/whisperX](https://github.com/m-bain/whisperX))
- Cloud providers confirm the same shape from the other direction: diarisation is a flag on a *pre-recorded* transcription job (Deepgram's pre-recorded API, AssemblyAI's async endpoint), not something that only exists in a live/streaming context. ([Deepgram: Pre-Recorded Audio](https://developers.deepgram.com/reference/speech-to-text/listen-pre-recorded))
- The mechanism that ties a diarisation result back to a transcript is always **timestamp alignment** — speaker-labelled time ranges get matched against word/segment timestamps from whatever STT already ran. That merge step doesn't require re-running STT.

**Practical implication for layear's v0.2 backfill**: as long as the original audio file is still available (which it is — layear reads Voice Memos' `.m4a` files read-only and never deletes them, per the README's design rules), diarisation can be added to every previously-transcribed recording in the archive **without re-transcribing anything**. The pipeline would run a diarisation pass over the stored `.m4a`/prepped `.wav`, then align the resulting speaker segments against the transcript already sitting in layear's own sqlite/markdown output by timestamp. This is a genuine "backfill: process an entire existing archive in one pass" case (already on the v0.3 roadmap) and confirms it's cheap to defer diarisation past v0.1 without creating rework later — the only cost of waiting is not having speaker labels in the interim, not needing to redo STT.

## Recommendation for the v0.2 decision

- **If BYOK cloud is in play and cost/simplicity matter more than best-possible accuracy**: Deepgram is the more turnkey provider-native option — diarisation folded into the base per-minute price with no separate line item, versus AssemblyAI's stacking add-on. Both land in the same ballpark on the independent DIHARD III benchmark (~39% DER), so there's no clear quality winner between them from the primary sources found.
- **If local/zero-key quality is the priority**: pyannote-family models measurably outperform every commercial API tested (roughly half the DER), but the pretrained-weight licence gating is a real integration cost — it doesn't fit a "download once, works for everyone" shipped binary without either routing every user through an individual HF token flow, or standing on a wrapper (FluidAudio) that has already dealt with redistribution.
- **FluidAudio is the strongest lead for a local, Apple Silicon-native, dependency-light path** — no PyTorch, no Python, ANE acceleration, Apache-2.0 wrapper — but its licence relationship to the underlying pyannote CC-BY-4.0 weights needs a direct verification pass (not just a README read) before layear ships it, since a shipped-CLI redistribution question is exactly where a licence subtlety could bite later.
- **WhisperX and raw NeMo are effectively ruled out** for layear specifically: WhisperX for the same pyannote gating problem plus no Metal acceleration, NeMo for having no Apple Silicon path at all.
- Whatever gets picked, it does **not** need to land in v0.1 — diarisation can be added to the whole existing archive after the fact with no re-transcription cost, so this decision can be made carefully rather than under v0.1 shipping pressure.

## Sources

- [Deepgram: Multichannel vs. Diarization](https://developers.deepgram.com/docs/multichannel-vs-diarization)
- [Deepgram: Speaker Diarization](https://developers.deepgram.com/docs/diarization)
- [Deepgram: Pre-Recorded Audio](https://developers.deepgram.com/reference/speech-to-text/listen-pre-recorded)
- [Deepgram Pricing](https://deepgram.com/pricing)
- [AssemblyAI: Speaker Diarization](https://www.assemblyai.com/docs/speech-to-text/speaker-diarization)
- [AssemblyAI Pricing](https://www.assemblyai.com/pricing)
- [Google Cloud Speech-to-Text: Multiple voices](https://docs.cloud.google.com/speech-to-text/docs/multiple-voices)
- [Speechmatics docs](https://docs.speechmatics.com)
- [Gladia docs: Speaker diarization](https://docs.gladia.io/chapters/audio-intelligence/speaker-diarization)
- [pyannoteAI: Streaming diarization benchmark (DIHARD III, 2026-08-18)](https://www.pyannote.ai/blog/streaming-diarization-benchmark)
- [Hugging Face: pyannote/speaker-diarization-3.1](https://huggingface.co/pyannote/speaker-diarization-3.1)
- [Hugging Face: pyannote/speaker-diarization-community-1](https://huggingface.co/pyannote/speaker-diarization-community-1)
- [GitHub: pyannote/pyannote-audio](https://github.com/pyannote/pyannote-audio)
- [GitHub: m-bain/whisperX](https://github.com/m-bain/whisperX)
- [GitHub: NVIDIA/NeMo](https://github.com/NVIDIA/NeMo)
- [GitHub: FluidInference/FluidAudio](https://github.com/FluidInference/FluidAudio)
- [GitHub: k2-fsa/sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)
- [whisper.cpp PR #1058 — tinydiarize](https://github.com/ggml-org/whisper.cpp/pull/1058)
