# macOS CLI distribution, signing, and Full Disk Access

Research for [#5](https://github.com/lukehalley/layear/issues/5), part of the wayfinder map in #1.

Question: what does "public from day one" require for a macOS CLI that reads
`~/Library/Group Containers/group.com.apple.VoiceMemos.shared/`?

## 1. Does a Homebrew-installed CLI need codesigning/notarisation?

**No, not in the way a downloaded `.app` does.**

Notarisation is an Apple review process for software distributed *outside* the
App Store, gated by Gatekeeper. Gatekeeper's notarisation check only fires on
files carrying the `com.apple.quarantine` extended attribute (see §4). Homebrew
formulae (CLI tools, as opposed to casks/GUI apps) are explicitly exempted in
practice:

> "For formulae (which are usually CLI executables), notarisation does not
> apply." — Homebrew maintainer, [Homebrew/discussions#4582](https://github.com/orgs/Homebrew/discussions/4582)

The same thread explains *why* pre-signing/notarising a brew formula binary is
largely pointless: Homebrew rewrites install paths (`install_name_tool`-style
relocation) during `brew install`, which invalidates any signature computed
before that point. On Apple Silicon, Homebrew ad-hoc-signs binaries
automatically at install time (`codesign --sign -` equivalent) purely so the
kernel will execute them at all — ad-hoc signing has no identity/notarisation
value and only works on the machine that performed it.

Homebrew **casks** (packaged `.app` bundles) are held to a much higher bar:
casks without proper Developer ID signing + notarisation are being deprecated
from the official `homebrew-cask` tap (removal target ~September 2026 per the
same discussion and the Workbrew write-up, ["What Homebrew 5.0.0 means for
your Mac fleet"](https://workbrew.com/blog/homebrew-5-0-0)).

**Implication for layear:** if v1 ships as a Homebrew formula (built from
source or from a plain tarball of prebuilt binaries), it does not need an
Apple Developer ID or notarisation to be installable — `brew install` bypasses
Gatekeeper's quarantine check entirely (see §4). A Developer ID account only
becomes necessary if layear is *also* distributed as a directly-downloaded
`.app`/installer, or later grows a GUI (`.app`) component, or a cask.

## 2. Full Disk Access for a terminal-spawned process

This is the part that actually constrains `layear doctor` and onboarding.

### Who gets the grant

Full Disk Access (FDA) is a TCC (Transparency, Consent, and Control) privacy
category. TCC decisions are keyed on **code identity** (bundle ID + signing
identifier for a bundled `.app`), not simply "whichever binary called the
API." Apple DTS's own summary of the rules
([developer.apple.com/forums/thread/107546](https://developer.apple.com/forums/thread/107546),
Quinn "The Eskimo!") states it plainly: FDA is fundamentally an **app-bundle**
permission. A raw, unbundled command-line executable added directly to the FDA
list in System Settings is unreliable — Apple's own docs describe cases where
even an explicitly-whitelisted CLI tool path is still denied.

In practice, for a CLI launched from an interactive shell, the mechanism that
actually works is **inheritance through the terminal emulator**:

> "When you grant Full Disk Access (FDA) to Terminal, any command-line tool
> you run inside Terminal ... inherits these permissions. Without Terminal
> having FDA, those child processes will hit the 'Operation not permitted'
> wall regardless of their own permissions." — summarised from Apple developer
> forum threads on FDA inheritance

Michael Tsai's/Jeff Johnson's deep-dive (lapcatsoftware.com,
["Every unsandboxed app has Full Disk Access if Terminal
does"](https://lapcatsoftware.com/articles/FullDiskAccess.html)) documents the
underlying mechanism directly: a child process spawned by an unsandboxed
parent that holds FDA runs with the *parent's* TCC context. This is exactly
why the standard guidance for CLI tools that touch protected directories is
**"grant FDA to your terminal app (Terminal.app, iTerm2, etc.), not to the
binary."** The caveat: this inheritance breaks for **sandboxed** parent apps
(e.g. apps from the Mac App Store), which cannot pass FDA down this way.

### What real tools that need this actually tell users

- **[apple-voice-memo-mcp](https://github.com/jwulff/apple-voice-memo-mcp)** —
  the MIT-licensed tool already reading the exact same
  `group.com.apple.VoiceMemos.shared` container layear targets — instructs
  users: *"Go to System Settings > Privacy & Security > Full Disk Access. Add
  your terminal app or Claude Desktop."* i.e. grant FDA to the process that
  will spawn the tool (Terminal/iTerm, or in their case an MCP host app),
  never to the tool binary itself. It also notes Voice Memos must have been
  opened at least once (to create the database) and, separately, that Speech
  Recognition permission is prompted for at first use of transcription
  (macOS handles that consent dialog itself, unlike FDA which has no runtime
  prompt).
- **[imessage-exporter](https://github.com/ReagentX/imessage-exporter)** (Rust
  CLI reading `~/Library/Messages/chat.db`, the closest actively-maintained
  analogue for "CLI reads a protected per-user SQLite/Library store") tells
  users to add their terminal app to Full Disk Access in System Settings, and
  offers a `--copy-method` flag so the *initial copy* of the protected file
  can be done by a process that already has FDA (e.g. Terminal), after which
  the tool operates on an unprotected temp copy — avoiding the need for every
  invocation context (editors, IDE-embedded terminals, cron, launchd agents)
  to individually hold FDA.

### Practical consequences for `layear doctor`

1. There is **no programmatic FDA grant** — it is always a manual System
   Settings step (Privacy & Security → Full Disk Access → add app). No CLI
   API exists to request or silently obtain it.
2. `layear doctor` cannot detect *which* app needs the grant on the user's
   behalf; it can only detect the symptom (`EPERM`/"Operation not permitted"
   reading the group container) and print actionable guidance: *"Grant Full
   Disk Access to [Terminal.app / iTerm2 / whatever `ps` says the parent
   terminal is], not to the layear binary."* Introspecting `$TERM_PROGRAM` or
   walking the parent-process chain (`ppid`) to name the actual terminal app
   in the error message would materially improve on tools that just say
   "your terminal."
3. **launchd-run daemons** (relevant to `layear watch` running unattended, or
   a future login item) do **not** inherit FDA from a terminal at all —
   each distinct binary/bundle invoked by launchd needs its own separate FDA
   grant, keyed to *its* code identity. If `layear watch` is meant to run
   as a background daemon rather than always inside an interactive terminal
   session, plan for the daemon binary itself to require a separate,
   explicit FDA grant (which likely does require the binary to be a proper
   signed bundle with a stable identity, since ad-hoc-signed binaries can
   have their code identity/hash change across rebuilds and invalidate the
   grant).
4. Consider following imessage-exporter's pattern: default to copying
   `CloudRecordings.db` (+ `-wal`/`-shm`) and reading recordings from a
   snapshot, which the README's design rules already require anyway ("Always
   copy the db... Never open the live file read-write") — this means the
   *only* operation that strictly needs FDA is the initial copy/read of files
   under the group container, which can be isolated and diagnosed in one
   place.

## 3. Homebrew tap + GitHub Releases mechanics

**Formula vs bottle vs cask**, per Homebrew's own model:

- A **formula** describes how to *build* software (source recipe: fetch,
  `configure`/`make`/`cargo build`, install). `brew install` for a formula
  with no matching precompiled bottle available builds from source on the
  user's machine.
- A **bottle** is a precompiled binary artifact (Homebrew's own packaging,
  historically a `tar.gz`, now distributed as OCI images through GitHub
  Packages/ghcr.io for the core tap) attached to a formula so `brew install`
  can skip building from source when a bottle matching the user's macOS
  version + architecture exists.
- A **cask** describes installing a prebuilt `.app`/binary downloaded from a
  vendor's own URL — this is the closer analogue to "we build binaries
  ourselves and hand out a formula that just fetches and drops them in
  place," which is the common pattern for small open-source CLIs distributed
  via a **custom tap** (`brew tap you/tap`) rather than the official
  `homebrew-core`.

For a project not in `homebrew-core`, the standard path (per Homebrew's own
["Best way to distribute a project via
Homebrew"](https://github.com/orgs/Homebrew/discussions/6784) discussion) is:
run your own tap repo (`github.com/<you>/homebrew-<name>`) containing a
formula, and either (a) let the tap build from source per-install (no bottle
infra needed, simplest, slower installs), or (b) build your own bottles and
have the tap's CI publish them, or (c) build release binaries via GitHub
Releases and have the formula just `curl` + place them (functionally a
formula acting like a cask).

**GoReleaser** is the common automation for (c)/self-built binaries: it
cross-compiles a matrix of `GOOS`/`GOARCH` targets, uploads them as GitHub
Release assets, and can auto-generate and push an updated Homebrew formula
into a tap repo on every release (clone tap → write formula → commit → push,
optionally via PR). Per GoReleaser's own docs
([goreleaser.com/customization/publish/homebrew_formulas](https://goreleaser.com/customization/publish/homebrew_formulas/)),
this "Homebrew Formulas" integration is **deprecated in favour of generating
Homebrew Casks** for precompiled binaries — GoReleaser's maintainers now
consider a formula that just installs a prebuilt binary a misuse of the
formula/cask distinction (formulae are meant to *build*; casks are meant to
*install prebuilt artifacts*, matching Homebrew's own model above).
GoReleaser's docs explicitly do **not** handle macOS code signing or
notarisation — that remains a separate step (e.g. `gon`/`quill` or a manual
`codesign`/`notarytool` step in CI) only relevant if targeting a `.app`/cask,
not a plain CLI formula. Note layear is spec'd as Rust or similar CLI (see
README); GoReleaser also supports non-Go builds via arbitrary build hooks, so
the tap-automation pattern applies regardless of runtime — the "per runtime"
distinction only matters for how the binary matrix is cross-compiled, not for
the Homebrew publishing step itself.

**Recommendation implied by the sources:** for a CLI (not a GUI app), the
lowest-friction, most standards-aligned setup is a formula-based tap (option
a or b above) — skip signing/notarisation and cask machinery entirely, since
§1 confirms formulae are exempt. Only reach for casks/signing if layear grows
a `.app` (e.g. the menu-bar app mentioned as a v2 idea in README.md).

## 4. Gatekeeper / quarantine behaviour per install path

Gatekeeper's signature/notarisation check is triggered **only** by the
`com.apple.quarantine` extended attribute on a file — it is not a check
against every executable unconditionally
([HackTricks macOS Gatekeeper reference](https://hacktricks.wiki/en/macos-hardening/macos-security-and-privilege-escalation/macos-security-protections/macos-gatekeeper.html);
corroborated by the Homebrew/cask issue thread below).

| Install path | Quarantine bit set? | Gatekeeper check fires? |
|---|---|---|
| `brew install` (formula, incl. via a tap) | No — Homebrew's `curl`-based downloader does not set `com.apple.quarantine` | No |
| Direct browser download (Safari/Chrome downloading a `.pkg`/`.dmg`/`.zip`) | Yes — browsers explicitly tag downloads via the LaunchServices quarantine API | Yes — full Gatekeeper/notarisation check on first launch |
| `curl`/`wget` from a terminal | No — command-line downloaders are a documented exception; Apple does not quarantine files fetched this way | No |
| `git clone` + local build | No | No |

Source: [Homebrew/homebrew-cask#22388](https://github.com/Homebrew/homebrew-cask/issues/22388)
and the HackTricks Gatekeeper writeup both confirm curl/wget/scp do not set
the quarantine xattr, and that this is why "no Homebrew user is covered by
Gatekeeper" for anything Homebrew's own downloader fetches — including cask
artifacts, which is part of why Homebrew has been separately tightening its
own signing/notarisation *requirements* for casks (§1) rather than relying on
Gatekeeper to catch unsigned cask payloads.

**Implication for layear:** whichever install path is offered — Homebrew tap
formula, or a `curl | sh` / direct binary download from a GitHub Release —
neither will trigger Gatekeeper's notarisation gate, because neither sets the
quarantine attribute. This means notarisation is not a hard requirement for
*any* planned distribution channel, but it also means Gatekeeper provides
**no safety net** for a supply-chain-compromised release artifact on either
path; that risk has to be managed via checksums/release provenance
(GoReleaser can emit checksums + optionally sign with `cosign`/GPG) rather
than relying on Apple's system-level check.

## Summary / decision inputs for layear

1. **No Developer ID / notarisation needed for v1.** Ship as a Homebrew
   formula (own tap) and/or a plain downloadable binary from GitHub Releases.
   Revisit only if a `.app` or cask ships later.
2. **FDA is a manual, per-terminal-app grant**, not something layear can
   request programmatically. `layear doctor` should detect the permission
   error, identify the actual parent terminal process, and print the exact
   System Settings path — following the same guidance apple-voice-memo-mcp
   and imessage-exporter already give their users.
3. **`layear watch` running as a background daemon (launchd) needs its own,
   separate FDA grant** independent of any terminal grant — worth flagging
   explicitly in onboarding/doctor output if a daemon mode ships.
4. **Tap + GitHub Releases is the standard, low-effort distribution path**;
   GoReleaser (or an equivalent per-runtime release pipeline) can automate
   cross-compilation, release asset upload, and tap-formula updates, but its
   own maintainers steer prebuilt-binary distribution toward casks, which
   layear should avoid needing by staying a formula.
5. **Neither Homebrew nor `curl`/direct-binary distribution trips
   Gatekeeper**, so notarisation buys no enforcement benefit on the planned
   channels — checksum/provenance verification is the meaningful control to
   invest in instead.

## Sources

- [Homebrew/discussions#4582 — "Notarisation in macOS Sonoma"](https://github.com/orgs/Homebrew/discussions/4582)
- [Workbrew — "What Homebrew 5.0.0 means for your Mac fleet"](https://workbrew.com/blog/homebrew-5-0-0)
- [Homebrew/discussions#6784 — "Best way to distribute an open source project via Homebrew"](https://github.com/orgs/Homebrew/discussions/6784)
- [Apple Developer Forums thread 107546 — "The Rules for Full Disk Access" (Quinn "The Eskimo!", Apple DTS)](https://developer.apple.com/forums/thread/107546)
- [Apple Developer Forums thread 756510 — "How to grant command line tools full disk access"](https://developer.apple.com/forums/thread/756510)
- [lapcatsoftware.com — "Every unsandboxed app has Full Disk Access if Terminal does"](https://lapcatsoftware.com/articles/FullDiskAccess.html)
- [jwulff/apple-voice-memo-mcp — README](https://github.com/jwulff/apple-voice-memo-mcp)
- [ReagentX/imessage-exporter — README](https://github.com/ReagentX/imessage-exporter/blob/develop/imessage-exporter/README.md)
- [GoReleaser — "Homebrew Formulas (deprecated)"](https://goreleaser.com/customization/publish/homebrew_formulas/)
- [Homebrew/homebrew-cask#22388 — "Add quarantine attribute to downloads"](https://github.com/Homebrew/homebrew-cask/issues/22388)
- [HackTricks — macOS Gatekeeper / Quarantine / XProtect](https://hacktricks.wiki/en/macos-hardening/macos-security-and-privilege-escalation/macos-security-protections/macos-gatekeeper.html)
