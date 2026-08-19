# Research: `claude -p` as a zero-key summariser (issue #22)

Part of #1. Resolves #22.

**Environment tested:** macOS 26.5.1, Claude Code `2.1.235`, `claude auth status` → `loggedIn: true`, `authMethod: claude.ai`, `subscriptionType: max`. All findings below are cross-checked against the primary docs at `code.claude.com`/`docs.claude.com` (Anthropic moved the Claude Code docs from `docs.claude.com` to `code.claude.com` in 2026; old links 301-redirect) and verified empirically against the installed CLI. Three live API calls were made (all `--model haiku`, 1–2 line inputs) — every JSON envelope shown below is copied verbatim from those runs.

---

## 1. Invocation shape

### Basic shape (confirmed working, zero API key)

```bash
claude -p "Summarise this meeting transcript." \
  --output-format json \
  --model haiku \
  --max-turns 1 \
  --tools "" \
  < transcript.txt
```

- `-p`/`--print` runs one non-interactive turn and exits. It reads stdin, so a transcript can be piped in and the result read from stdout — this is Anthropic's own documented pattern (`cat build-error.txt | claude -p '...' > output.txt`).
- **Stdin cap: 10MB.** Above that, Claude Code exits with a clear error and non-zero status (documented; not tested — layear's transcripts are meeting-length text, nowhere near this).
- `--tools ""` disables all tools (confirmed via `--help`: `""` = disable all, `"default"` = all, or a comma list). This is the right flag for a pure-text summarisation call — no Bash/Edit/Read tool loop needed.
- `--max-turns N` limits agentic turns and is **print-mode only**. It does **not** appear in `claude --help`'s flag listing on this install (grepped — absent), but it is documented in the CLI reference and works exactly as documented when passed. Treat the CLI reference, not `--help`, as authoritative for print-mode-only flags.
- `--model haiku` (or `sonnet`/`opus`/`fable`/a full model string) selects the model per-call, overriding config and `ANTHROPIC_MODEL`.
- Verified: an unknown flag fails fast before any API call — `claude -p "hi" --bogus-flag-xyz` → `error: unknown option '--bogus-flag-xyz'`, exit code `1`, no network activity. Cheap to validate a constructed command line before shipping it.

### Do NOT use `--bare`

`--bare` is Anthropic's documented "fast path for scripts," but **it explicitly does not read OAuth/keychain credentials** — the docs say verbatim: *"bare mode doesn't use your subscription login"* — and its own example tells you to `export ANTHROPIC_API_KEY` first. Since the entire point of this ticket is "no API key," layear must **not** pass `--bare`. The cost is startup overhead (see §4) and inheriting whatever hooks/`.mcp.json`/`CLAUDE.md` exist in the invoking working directory — see the operational note in §4.

### Exit codes / error shape (empirical + documented)

- Success: exit `0`.
- Invalid flag: exit `1`, message to **stderr**, no API call made.
- A failure *inside* a run (e.g. auth failure, hitting `--max-turns`) is reported with a non-zero exit code, and — per docs — "Claude Code prints the failure as the result on stdout" for plain-text mode. In JSON mode, empirically it comes back as a full JSON envelope on stdout with `is_error: true` and no `result` key. Live example (my own `--json-schema` + `--max-turns 1` test, see §3 — the schema round-trip needs 2 turns, so 1 turn is hit deliberately):

```json
{
  "is_error": true,
  "num_turns": 2,
  "terminal_reason": "max_turns",
  "subtype": "error_max_turns",
  "errors": ["Reached maximum number of turns (1)"],
  "type": "result",
  ...
}
```
  Exit code was `1`. Note the absence of a `result` field — a parser that only looks for `.result` will silently get `null`/undefined here, so layear's adapter must check `is_error` / `subtype` first.

- **Rate limits / overload / auth failures** surface through a documented `system/api_retry` stream event (in `--output-format stream-json`) with an `error` field taking one of: `authentication_failed`, `oauth_org_not_allowed`, `billing_error`, `rate_limit`, `overloaded`, `invalid_request`, `model_not_found`, `server_error`, `max_output_tokens`, `unknown`. In plain `json` mode you won't see this event, only the final envelope; if reliable rate-limit detection is needed, `stream-json` is the richer signal.

Source: [Run Claude Code programmatically](https://code.claude.com/docs/en/headless), [CLI reference](https://code.claude.com/docs/en/cli-reference).

---

## 2. Auth model — rides the subscription, zero key required

Confirmed both from docs and empirically: `claude -p` (without `--bare`) uses Claude Code's normal **authentication precedence chain**, which — with nothing else configured — falls through to **"Subscription OAuth credentials from `/login`"**, described as *"the default for Claude Pro, Max, Team, and Enterprise users."* On this machine, with no `ANTHROPIC_API_KEY` set, all three test calls billed against the Max subscription automatically (`"apiProvider":"firstParty"`, and the JSON envelope includes `total_cost_usd`/`modelUsage` cost estimates even though nothing was charged via a separate API key). This is exactly the zero-configuration story the ticket wants: **if the user has ever run `claude` and logged in once, `layear` gets summaries for free with no key entry UI.**

The full precedence order (highest to lowest) is: cloud-provider env vars → `ANTHROPIC_AUTH_TOKEN` → `ANTHROPIC_API_KEY` → `apiKeyHelper` → `CLAUDE_CODE_OAUTH_TOKEN` → Anthropic profile/federation → **subscription OAuth from `/login`**. So if a user *does* also have `ANTHROPIC_API_KEY` set in their shell for other tools, it silently takes priority over the subscription and layear would bill against that key instead — worth a debug-log line so users aren't confused about which credential paid for a summary.

### What "logged out" looks like (documented, not tested — per instructions, never logged out)

Two documented, distinct error strings, both meant to be matched literally:

- **Never logged in / no credential:** `Not logged in · Please run /login`
- **Login token expired and unrefreshable:** `Login expired · Please run /login` (internally: `Failed to authenticate: OAuth session expired and could not be refreshed`)

Both cases: `-p` mode **cannot** trigger the interactive browser login flow, so the run just fails — it does not hang or prompt. This is exactly what `layear` needs to detect: **run `claude auth status` (or `claude --print --output-format json` a trivial prompt) once at startup/first-use, and if either string appears in the result (or `claude auth status` returns `loggedIn: false`) fall back to "you need to run `claude` once and sign in" onboarding.** `claude auth status` is itself scriptable and side-effect-free (confirmed — it just prints a JSON status object, no billing, exit 0 if logged in / non-zero if not per the CLI reference).

Sources: [Authentication](https://code.claude.com/docs/en/authentication) (precedence order, `/login` default, error copy), [Errors reference](https://code.claude.com/docs/en/errors).

---

## 3. Reliability for structured output

Tested three shapes:

**(a) Plain instruction, `--output-format json`, no schema.** Prompt explicitly said *"Return ONLY the JSON object, no prose."* The model still wrapped its answer in a markdown fence inside the `result` field:

```
"result": "```json\n{\n  \"tldr\": \"Ship API by Friday; Sam writing tests\",\n  \"decisions\": [...]\n}\n```"
```

**Conclusion: `.result` is free text, not guaranteed-parseable JSON.** Any adapter built on plain `--output-format json` must strip ` ```json ... ``` ` fences (or use a permissive parser) before `json.loads`.

**(b) `--json-schema` (documented, print-mode only).** Passing a JSON Schema makes Claude Code validate/round-trip the output into a separate `structured_output` field, distinct from `result`. Tested with:
```
--json-schema '{"type":"object","properties":{"tldr":{"type":"string"},"decisions":{"type":"array","items":{"type":"string"}}},"required":["tldr","decisions"]}'
```
This is real functionality, not just an alias — `num_turns` jumped to `2` (a validation/repair pass), which is why it **failed** against `--max-turns 1` in testing (see the error envelope in §1). **If using `--json-schema`, `--max-turns` must be ≥2** (or omitted) or the call will reliably hit the turn cap and return no output. This is a genuine gotcha worth documenting for whoever implements the provider.
An invalid JSON Schema itself is rejected before any model call: `Error: --json-schema is not a valid JSON Schema` — cheap, local, no API spend.

**(c) Token/length limits.** Not stress-tested (would need long real transcripts and burn budget outside the 3-call allowance), but documented: max output tokens for Haiku is `32000` (seen in the `modelUsage` block, `"maxOutputTokens":32000`), input context window `200000` tokens. `contextWindow`/`maxOutputTokens` come back per-call in the JSON envelope's `modelUsage`, so layear could self-report or guard against truncation using live data rather than hardcoding limits.

**Recommendation for layear's `LLMProvider` (system+user string → string) integration surface:** use plain `--output-format json` + strip code fences (simple, matches the "returns a string" contract exactly), and treat `--json-schema` as a stretch goal requiring `--max-turns 2` and a switch to reading `.structured_output` instead of `.result`.

---

## 4. Latency and startup cost

All three measurements, `--model haiku`, tiny (1–2 line) inputs, on this machine:

| Call | What | `duration_api_ms` (model-side) | wall-clock total (`time`) |
|---|---|---|---|
| 1 | `"hi"`, `--max-turns 1 --tools` default | 1891 ms | **6.4s** (5.57s user + 2.79s sys) |
| 2 | 2-line transcript → JSON, `--tools ""` | 3384 ms | **7.8s** |
| 3 | Same + `--json-schema`, hit `--max-turns 1` (2 turns needed) | 3818 ms | **8.4s** |

**Takeaway: the API call itself is ~2–4s for a trivial input, but total wall time is 6–8s** — a **4–5 second fixed CLI-startup/session-init overhead** on top of the actual model latency. This is the single most important number for the decide ticket: **budget ~6-8s minimum per transcript summarised**, even for a two-line input, before the model has read a single word of the real transcript.

Cause, per the docs: without `--bare`, every `-p` invocation "loads the same context an interactive session would" — CLAUDE.md discovery, hooks, MCP config, skills — and this got directly reflected in `cache_creation_input_tokens`, which ranged from **14,187 to 52,664 tokens per call** (this is the Claude Code system prompt + tool definitions + this repo's `CLAUDE.md`, not the 1–2 line test input). That's real latency and (small, subscription-absorbed) cost overhead on every single call, structural to non-`--bare` `-p` mode.

**Operational recommendation:** invoke `claude -p` from a directory layear controls that has **no `.claude/settings.json`, no `.mcp.json`, no `CLAUDE.md`** — e.g. a dedicated empty scratch dir, not the user's cwd or home directory. Two independent reasons: (1) avoids inflating the per-call system-prompt/cache overhead further with unrelated project context; (2) security — the docs explicitly warn that `-p` mode shows **no workspace-trust dialog and no per-MCP-server approval prompt**, so hooks/MCP servers configured in whatever directory you run it from execute silently. `--tools ""` stops the *model* from invoking tools mid-run but does **not** stop hooks/MCP servers from loading at startup — those are gated by the working directory's config files, not by `--tools`.

**Long transcript via stdin:** not empirically stress-tested (kept to trivial inputs per the 3-call budget), but per docs the only hard limit is the 10MB stdin cap with a clean error above it — a full meeting transcript (tens of KB of text) is nowhere near that ceiling, so "long transcript via stdin" is fine as a pattern. Piping is also the better choice over passing the transcript as a CLI argument — the OS `ARG_MAX` limit doesn't apply to stdin.

Sources: [Run Claude Code programmatically §"Start faster with bare mode"](https://code.claude.com/docs/en/headless), [§"What runs before you trust a folder"](https://code.claude.com/docs/en/permissions#what-runs-before-you-trust-a-folder).

---

## 5. Terms-of-service posture

**Headless/print mode itself is unambiguously documented and sanctioned for scripting.** Anthropic's own docs show `claude -p` wired into npm scripts (`"lint:claude": "git diff main | claude -p ..."`), CI pipelines, GitHub Actions, GitLab CI, and build-script examples — this is not a grey-area hack, it's the intended, first-class use of the flag family. Source: [Run Claude Code programmatically](https://code.claude.com/docs/en/headless), [Legal and compliance](https://code.claude.com/docs/en/legal-and-compliance).

**The nuance is *whose* credential is doing the calling, not *whether* scripting is allowed.** From the Legal and Compliance page's "Authentication and credential use" section (quoting directly):

> "Developers building products or services that interact with Claude's capabilities, including those using the Agent SDK, should use API key authentication through Claude Console or a supported cloud provider. **Anthropic does not permit third-party developers to offer Claude.ai login or to route requests through Free, Pro, or Max plan credentials on behalf of their users.**"

Read carefully, this targets a specific shape of product: a **hosted third-party service that implements its own OAuth-to-Claude.ai flow and proxies many end-users' requests through their pooled subscription credentials on the developer's infrastructure** — effectively reselling/wrapping Claude.ai access. `layear` as specced (local CLI, `Sources/LayearKit/Contracts.swift`, no server component) is a different shape: it never touches, stores, or proxies credentials — it shells out **locally, on the user's own machine, to the user's own already-installed, already-`/login`'d `claude` binary**, exactly the pattern Anthropic's own docs demonstrate for lint/build scripts. There is no "offering Claude.ai login" and no third party sitting between the user and Anthropic.

The one real constraint that does apply, also from the docs: *"Advertised usage limits for Pro and Max plans assume ordinary, individual usage of Claude Code and the Agent SDK."* A user batch-summarising a huge backlog of long transcripts in a tight loop could plausibly read as abnormal usage and trip rate limits or a review — this is a usage-limit/fair-use caveat, not a prohibition, but worth surfacing in-product ("summarised via your Claude subscription — heavy batches may hit your plan's usage limits").

**Bottom line: local, one-user-one-subscription, no server component → consistent with documented, sanctioned use. Recommend flagging in a settings screen that summarisation runs through the user's own Claude subscription and its usage limits, but no ToS blocker for the local-CLI design as specced.** If layear ever grows a hosted/multi-tenant mode, this section needs re-litigating — that shape is the one the "on behalf of their users" language is aimed at.

---

## 6. Generalisability — same pattern for other local CLIs?

Checked against each tool's own docs (not run — per instructions, docs only for these two):

| CLI | Non-interactive flag | Output format | Auth reuses local login? | Notes |
|---|---|---|---|---|
| **Claude Code** (`claude -p`) | `-p`/`--print` | `text` / `json` / `stream-json`, `--json-schema` for structured output | **Yes** — subscription OAuth by default, confirmed empirically | See above |
| **OpenAI Codex CLI** (`codex exec`) | `codex exec` | text by default; JSON output + `--output-schema` for machine-readable JSON | **Yes** — "reuses saved CLI authentication by default" | Exit codes are documented and distinct from Claude's: `0` success, `1` general/API error, `42` input validation, `53` turn-limit exceeded. Runs fully autonomously (no approval prompts) under a configured sandbox policy. Source: [openai/codex docs/exec.md](https://github.com/openai/codex/blob/main/docs/exec.md), [ChatGPT Learn — non-interactive mode](https://developers.openai.com/codex/noninteractive) |
| **Gemini CLI** (`gemini -p`) | `-p`/`--prompt` (also auto-triggers in any non-TTY context) | `text` default, `--output-format json` returns `{response, stats, error}` | **Yes, conditionally** — "will use your existing authentication method, if an existing authentication credential is cached"; falls back to requiring `GEMINI_API_KEY` if nothing is cached | Same shape as Claude: local Google-account OAuth login is reused for headless calls with no key, exactly like Claude's subscription OAuth. Source: [google-gemini/gemini-cli docs/cli/headless.md](https://github.com/google-gemini/gemini-cli/blob/main/docs/cli/headless.md), [Gemini CLI authentication docs](https://google-gemini.github.io/gemini-cli/docs/get-started/authentication.html) |

**All three follow the identical shape**: a `-p`/`exec`-style flag, an opt-in structured/JSON output mode, and — critically — **all three reuse a cached local login by default with no API key required**, falling back to an env-var key only when no login is cached. This is a real, repeatable pattern across the three major coding-agent CLIs, not a Claude-specific quirk.

**Recommendation: build a generic `cli` LLM provider, not a Claude-only one.** The `LLMProvider` protocol (system+user strings → string) is a clean enough seam that a single adapter parameterised by `{binary, promptFlag, outputFlag, resultJSONPath}` (e.g. `claude`/`-p`/`--output-format json`/`.result`, `codex`/`exec`/`--json`/`<agent_message>`, `gemini`/`-p`/`--output-format json`/`.response`) could cover all three with per-CLI config rather than per-CLI code. Ship Claude-only first (it's the one verified end-to-end here), but don't paint the provider name/architecture into a Claude-specific corner — call the setting `llm.provider = cli` with a `cli.binary` sub-option, not `llm.provider = claude-cli`.

---

## 7. Recommended invocation shape for the decide ticket

```bash
claude -p "<task instructions + desired JSON shape, spelled out in the prompt>" \
  --system-prompt "<layear's summariser system prompt, full replacement — avoids Claude Code's default CLI-assistant persona bleeding into a JSON summary>" \
  --output-format json \
  --max-turns 1 \
  --tools "" \
  --model <configured-or-default-alias> \
  < transcript.txt
```

Then: parse stdout as JSON, check `is_error`; on `false`, take `.result`, strip a leading/trailing ` ```json ` fence if present, then `JSON.parse`. On `true`, branch on `subtype`/`errors` (and, for auth specifically, string-match `Not logged in` / `Login expired` from the docs) to decide between "retry," "surface a auth-needed prompt," and "surface a generic failure."

Run it from a scratch directory with no `.claude/`/`.mcp.json`/`CLAUDE.md` in it, not the user's transcript/output directory.
