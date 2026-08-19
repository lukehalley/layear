# Runtime candidates for the layear CLI daemon

Resolves [#4](https://github.com/lukehalley/layear/issues/4), part of the wayfinder map in [#1](https://github.com/lukehalley/layear/issues/1).

**Question:** which runtime — Zig, Rust, Go, Swift, or TypeScript/Bun — best fits a fast, efficient, single-binary macOS CLI daemon for layear, given the standing constraint that "fast and efficient" is a requirement, not a preference.

**layear's actual OS-integration surface** (from the README): sqlite state store, spawning `ffmpeg` and a Swift `SFSpeechRecognizer` helper as subprocesses, HTTPS clients for Deepgram/OpenAI/Anthropic/etc, FSEvents-based folder watching tolerant of iCloud lag, macOS Keychain for BYOK secrets, `--json`/NDJSON CLI output with semantic exit codes, and a long-running `watch` daemon. This is a wide surface — bindings maturity matters as much as raw speed.

---

## Zig

**Startup / binary size:** Vercel's [fx](https://github.com/vercel-labs/fx) — cited as the reference point for this decision — is a Zig CLI/agent harness that cold-starts in ~10µs and runs in single-digit MB of memory, with no runtime to install. That is the strongest startup/size story of any candidate here, and it's a real shipped project, not a benchmark toy. [Vercel Labs: fx](https://github.com/vercel-labs/fx), [Vercel Dev on X](https://x.com/vercel_dev/status/2089828083415355806).

**Daemon ergonomics:** Zig has no GC and no hidden control flow, which is good for a predictable long-running watcher, but the standard library's async/event-loop story is still being reworked heading into 2026 ("Writergate", the I/O system overhaul) — this is exactly the kind of primitive a `watch` daemon leans on. [Zig 0.16.0 release notes](https://ziglang.org/download/0.16.0/release-notes.html), [Zig in 2026: Colorless Async I/O and the Road to 1.0](https://blog.bokvi.com/blog/zig-in-2026/).

**Ecosystem, checked against layear's actual needs:**
- **sqlite:** no official binding. Community wrappers exist — [zig-sqlite](https://github.com/vrischmann/zig-sqlite), [zqlite.zig](https://github.com/karlseguin/zqlite.zig), [zigqlite](https://github.com/jkoop/zigqlite) — all single-maintainer, all track a specific Zig compiler version, none has reached a 1.0 API. Usable, but "bet a weekend project's data layer on a hobby wrapper" is a real cost.
- **ffmpeg / Swift helper subprocess:** fine — `std.process.Child` is a thin, direct wrapper and this is Zig's comfort zone.
- **HTTP client:** `std.http.Client` is in the standard library, but it currently has open TLS-handshake bugs against real-world HTTPS servers (Cloudflare, GNU Savannah) and a reported case of blocking forever on larger payloads — all filed against 0.14.x. That's a direct risk to the STT/LLM provider calls this project depends on. [ziglang/zig#21747](https://github.com/ziglang/zig/issues/21747), [ziglang/zig#22650](https://github.com/ziglang/zig/issues/22650), [ziglang/zig#25015](https://github.com/ziglang/zig/issues/25015).
- **FSEvents / Keychain:** no binding exists for either. Both are Objective-C/Cocoa frameworks, so you'd go through [zig-objc](https://github.com/mitchellh/zig-objc) (a solid, maintained Objective-C runtime bridge — Mitchell Hashimoto uses it in Ghostty) or hand-roll C interop, then write the FSEvents/Security.framework bindings yourself. Doable, but it's bespoke systems work, not `import` and go.
- **CLI parsing with `--json`:** [zig-clap](https://github.com/Hejsil/zig-clap) is mature enough (short/long flags, repeated options, generated help) for this.

**macOS codesign/notarize story:** no Zig-specific tooling found; you'd drive the same `codesign` / `notarytool` / `stapler` sequence by hand as any other native-binary language, with none of the IDE integration Swift gets for free. Zig's C ABI interop does make cross-compiling *to* macOS from Linux CI notably easy, which is a genuine plus for CI-built releases.

**Language stability (the honest cost):** Zig is pre-1.0 and its own team says so plainly — no 1.0 date exists, breaking changes land every release (0.14→0.15→0.16 each broke code), and the guidance for real projects is to pin the compiler version per project. [Zig in 2026 roadmap](https://sesamedisk.com/zig-in-2026/), [Zig's Long Wait For 1.0](https://www.webanditnews.com/2026/05/29/zigs-long-wait-for-1-0-andrew-kelley-demands-perfection-over-speed-2/).

**Fair verdict on Zig specifically:** fx.sh proves the startup/size thesis is real — but fx's own OS-integration surface is minimal (it's a terminal agent harness, mostly stdin/stdout/subprocess). layear's surface is much wider: sqlite, TLS-heavy HTTP, FSEvents, Keychain. Every one of those either has an immature single-maintainer binding or no binding at all, on a compiler that still breaks projects release to release. For a solo weekend v0.1, that's a lot of yak-shaving before line one of the actual product ships. Zig is the right call for something shaped like fx; layear is shaped differently.

---

## Rust

**Startup / binary size:** near-instant cold start (sub-ms to low-single-digit ms typical for a native binary with no VM); release binaries with LTO + strip typically land in the low single-digit MB for a CLI this size. No GC pauses to worry about in a long-running watcher.

**Daemon ergonomics:** excellent. `tokio` (or a plain OS-thread loop, no async needed at this scale) handles the long-running watch process cleanly; the ownership model makes "never write to Apple's live db" and "always work on a copy" easy to enforce at compile time.

**Ecosystem, checked against layear's needs — this is Rust's strongest showing:**
- **sqlite:** [rusqlite](https://crates.io/crates/rusqlite), mature, widely used, wraps the real SQLite C library (WAL mode, etc. all just work).
- **ffmpeg / Swift helper subprocess:** `std::process::Command`, trivial.
- **HTTP client:** [reqwest](https://docs.rs/reqwest) is the de facto standard, battle-tested against real-world TLS; `ureq` is a smaller sync alternative if binary size matters more than ergonomics.
- **FSEvents:** [notify](https://docs.rs/notify/) is explicitly modeled after Go's fsnotify and Chokidar, has a native macOS FSEvents backend, and documents the exact iCloud-adjacent gotcha layear needs to know about (falls back to polling when watching paths you don't own). [notify docs](https://docs.rs/notify/).
- **Keychain:** [security-framework](https://crates.io/crates/security-framework) is a direct, actively maintained binding to Apple's Security.framework, covering Keychain read/write natively — not a shell-out.
- **CLI parsing with `--json`:** [clap](https://docs.rs/clap) is the standard, derive-macro based, trivially supports a `--json` flag and structured output.

**macOS codesign/notarize:** no first-class IDE story (nothing like Xcode's automatic signing), but [apple-codesign](https://crates.io/crates/apple-codesign) is a from-scratch Rust reimplementation of Apple's codesigning and Notary API that can sign and notarize *from Linux CI*, no Mac or Apple Transporter required — a real advantage for automated release pipelines. Most real projects still hand-roll a shell script calling `codesign`/`notarytool`/`stapler` in sequence. [Signing Rust Binaries Shouldn't Require Shell Scripts](https://d34dl0ck.me/cargo-codesign/index.html).

**Solo velocity:** high once past the initial borrow-checker learning curve — every library layear needs (sqlite, notify, reqwest, security-framework, clap) is mature, documented, and has been used in exactly this "native macOS CLI tool" shape by other projects for years.

---

## Go

**Startup / binary size:** hello-world binary is ~1.6 MB; startup measured around 0.4–2 ms depending on Go version and machine — effectively instant for CLI purposes. [Go 1.7 binary size](https://go.dev/blog/go1.7-binary-size), [startup-time benchmark project](https://github.com/bdrung/startup-time).

**Daemon ergonomics:** goroutines make a watch-and-process daemon trivial to write and reason about; GC pauses are a non-issue at this workload size.

**Ecosystem, checked against layear's needs:**
- **sqlite:** two real options with a real tradeoff. [mattn/go-sqlite3](https://github.com/mattn/go-sqlite3) (cgo, wraps the real C library, most widely used) vs. [modernc.org/sqlite](https://pkg.go.dev/modernc.org/sqlite) (pure Go, no cgo — which matters because cgo complicates cross-compilation and can complicate codesigning of the final binary). For a single-target macOS build this is a wash; modernc is the safer default if cross-compiling from Linux CI later.
- **ffmpeg / Swift helper subprocess:** `os/exec`, trivial, in the standard library.
- **HTTP client:** `net/http` in the standard library is mature and sufficient — no third-party dependency needed for STT/LLM provider calls.
- **FSEvents:** [fsnotify/fsevents](https://github.com/fsnotify/fsevents) exists and wraps the real FSEvents API, but the project's own README flags it as **not well maintained or well tested**. The mainstream [fsnotify/fsnotify](https://github.com/fsnotify/fsnotify) uses kqueue on macOS instead of FSEvents by default, which is a real behavioral difference (kqueue needs open file descriptors per watched path, doesn't naturally handle "give me events for a whole directory tree the way FSEvents does") — worth flagging since layear's iCloud-lag handling depends on directory-tree semantics.
- **Keychain:** several options — [keybase/go-keychain](https://github.com/keybase/go-keychain) (cgo-based, direct Security.framework binding), [zalando/go-keyring](https://github.com/zalando/go-keyring) (shells out to the `security` CLI), [lstoll/keychain](https://pkg.go.dev/github.com/lstoll/keychain) (pure Go via purego, no cgo). Coverage exists, but it's fragmented across cgo/no-cgo/shell-out approaches rather than one obvious default.
- **CLI parsing with `--json`:** [cobra](https://github.com/spf13/cobra) is the standard, used by `gh`, `kubectl`, `docker` — directly comparable prior art for an agent-friendly CLI with `--json`.

**macOS codesign/notarize:** same as Rust — no special tooling, drive `codesign`/`notarytool` by hand, but a single static binary with (if modernc is chosen) no cgo dependency makes the artifact simple to sign. Extensive prior art for Go + GitHub Actions + notarization pipelines. [Build, notarize, and sign Golang binaries with GitHub Actions](https://www.kencochrane.com/2020/08/01/build-and-sign-golang-binaries-for-macos-with-github-actions/).

**Solo velocity:** very high — the language is deliberately small, the standard library covers HTTP and process-spawning without third-party deps, and `cobra` + `os/exec` + `net/http` + a sqlite driver is a well-worn combination. The one real gap is FSEvents specifically (as opposed to generic file-watching), which is the least-maintained piece of the stack for exactly the primitive layear's watcher needs most.

---

## Swift

**Startup / binary size:** a stripped, size-optimized (`-Osize`, whole-module optimization, `-dead_strip`) Swift command-line tool can be tens of KB to a few MB; one developer reported 260 lines of Swift compiling to a 50 KB tool. Startup for a compiled native binary is on the order of single-digit ms, comparable to Go.

**Daemon ergonomics:** `DispatchSourceFileSystemObject` and `DispatchSource` timers/signals give a native, well-documented event loop for a long-running watcher — this is what Dispatch (GCD) exists for. [Apple: DispatchSourceFileSystemObject](https://developer.apple.com/documentation/dispatch/dispatchsourcefilesystemobject).

**Ecosystem, checked against layear's needs — and the decisive point: Swift is not optional here.** The README already commits to a Swift helper subprocess for `SFSpeechRecognizer` (apple-voice-memo-mcp, the highest-value borrow, is Swift). Every other candidate means **two toolchains, two build/sign/notarize pipelines, and a subprocess/IPC boundary between the CLI and the helper it already needs.** Writing the CLI in Swift too collapses that to one toolchain and lets the daemon call `SFSpeechRecognizer` in-process instead of shelling out.
- **sqlite:** [GRDB.swift](https://github.com/groue/GRDB.swift) is a mature, actively maintained toolkit built specifically for this — includes native JSON column support, which maps directly onto layear's JSON-sidecar output.
- **ffmpeg / (no longer a separate) Swift helper:** `Process` (Foundation), trivial, and the SFSpeechRecognizer path needs no subprocess boundary at all if the CLI itself is Swift.
- **HTTP client:** `URLSession` with async/await, first-party, TLS handled by the OS — no dependency risk of the kind Zig's `std.http.Client` currently has.
- **FSEvents / Keychain:** both are native Apple frameworks called directly from Swift/Foundation with no binding layer required — `DispatchSourceFileSystemObject` for the watcher, `Security.framework` (`SecItemAdd`/`SecItemCopyMatching`) for Keychain. This is the one candidate where "ecosystem for FSEvents and Keychain" isn't really a research question — it's the platform's own API.
- **CLI parsing with `--json`:** [swift-argument-parser](https://github.com/apple/swift-argument-parser) is Apple's own library, type-safe, and the standard choice for exactly this ("agent-friendly CLI with flags and structured output") shape of tool.

**macOS codesign/notarize:** the only candidate with a genuinely first-class story — `swift build`/Xcode-adjacent tooling on the same machine that ships the OS-level `codesign` and `notarytool`, no third-party reimplementation needed, no cross-compiling-from-Linux workaround to reach for. [Build a notarized package with a Swift Package Manager executable](https://scriptingosx.com/2023/08/build-a-notarized-package-with-a-swift-package-manager-executable/).

**Solo velocity:** the constraint that most sharpens this — layear is macOS-only, reads a macOS-only Core Data database, and already needs a Swift helper. Choosing Swift for the whole daemon isn't "picking Apple's language for platform purity," it's removing a toolchain and an IPC boundary that every other candidate would force. The tradeoff is slower compile times than Go and a smaller general-purpose ecosystem outside Apple's own frameworks (no equivalent of crates.io's breadth) — but layear's actual dependency list (sqlite, HTTP, FSEvents, Keychain, CLI parsing, process spawning) is fully covered by first-party or Apple-maintained libraries.

---

## TypeScript / Bun

**Startup / binary size:** `bun build --compile` produces a genuinely standalone native executable (bytecode-compiled, no separate runtime install) with fast startup — but a bare hello-world compiled binary is already **~57 MB** on `bun-darwin-arm64`, because the entire Bun runtime (including unused APIs) gets bundled in. [oven-sh/bun#14546](https://github.com/oven-sh/bun/issues/14546), [Bun: Single-file executable docs](https://bun.com/docs/bundler/executables). That's 10–50x every other candidate's binary size, which cuts directly against the ticket's "fast and efficient is a requirement, not a preference" constraint — this is the one place a candidate concretely fails a stated requirement rather than just scoring lower on it.

**Daemon ergonomics:** fine — it's a real event loop (libuv-derived), well suited to a long-running watch process.

**Ecosystem, checked against layear's needs:**
- **sqlite:** `bun:sqlite` is built into the runtime, no dependency, and benchmarked at 3–6x faster than `better-sqlite3` for reads — genuinely excellent.
- **ffmpeg / Swift helper subprocess:** `Bun.spawn`, easy, first-party.
- **HTTP client:** `fetch` built in, first-party, no dependency needed for provider calls.
- **FSEvents / file watching:** Node's `fs.watch` works but isn't real FSEvents; the actual FSEvents binding (`fsevents` npm package) is a native addon (prebuilt `.node` binary), and native addons are exactly the thing that doesn't cleanly fold into a `bun build --compile` single-file executable — this is a real friction point for the one piece of layear that most needs true FSEvents semantics (tolerating iCloud lag on a directory tree).
- **Keychain:** `keytar` (the historical standard) is deprecated with no official successor from the original maintainer; live options are a community fork ([@github/keytar](https://www.npmjs.com/package/@github/keytar)) or shelling out to the `security` CLI directly (simple, dependency-free, but a subprocess call per secret access) — same native-addon-in-a-compiled-binary problem as fsevents applies to any binding-based keytar fork.
- **CLI parsing with `--json`:** `commander` or `yargs`, mature, trivial to add `--json`.

**macOS codesign/notarize:** Bun has explicit, current first-party docs for this exact scenario — codesigning a compiled single-file executable, including the `--entitlements` flag needed for JIT support — as of Bun ≥1.2.4. [Bun: Codesign a single-file JavaScript executable on macOS](https://bun.com/docs/guides/runtime/codesign-macos-executable). This is better-documented than Zig's or Go's story.

**Solo velocity:** the fastest realistic path to a working v0.1 for anyone already fluent in TypeScript — biggest ecosystem, least new syntax to learn, `bun:sqlite`/`fetch`/`Bun.spawn` cover most of the surface with zero dependencies. The two real costs are the binary size (directly conflicts with the stated requirement) and the native-addon problem for FSEvents/Keychain specifically colliding with the "single compiled binary" goal.

---

## Ranking

1. **Swift** — wins on the strength of a fact specific to this project, not a general language preference: layear already needs a Swift helper for `SFSpeechRecognizer`, and every other candidate turns that into a second toolchain plus a subprocess/IPC boundary. Swift alone collapses it to one binary, one build pipeline, and native (not bound, not shelled-out) access to FSEvents, Keychain, and sqlite (via GRDB). Codesigning/notarizing is the most first-class of any candidate here. The cost is a smaller general-purpose package ecosystem than Rust or Go, but layear's actual dependency list is fully covered.

2. **Rust** — the best pure engineering fit if the Swift-helper argument didn't exist: mature, real bindings for every single thing on layear's list (rusqlite, notify with FSEvents, reqwest, security-framework, clap), tiny binaries, near-zero startup, and `apple-codesign` even solves CI-signing from Linux. Loses to Swift only because it adds a second toolchain around a component (the Swift helper) the project already committed to.

3. **Go** — the fastest solo-dev path among the non-Swift options: standard library covers HTTP and process spawning with zero dependencies, `cobra` is proven CLI-parsing prior art (`gh`, `kubectl`), binaries are small and start instantly. Marked down one slot because the maintained FSEvents binding (`fsnotify/fsevents`) explicitly flags itself as not well maintained, and Keychain access is fragmented across three different approaches with no obvious default.

4. **TypeScript/Bun** — genuinely the fastest way to a working v0.1 for a JS-fluent solo builder, with excellent first-party sqlite/fetch/spawn/codesign support. Ranked below Go and Rust because the ~57 MB compiled binary directly conflicts with the ticket's stated "fast and efficient is a requirement" constraint, and native-addon-based bindings (real FSEvents, keytar-style Keychain access) sit awkwardly inside a single-file compiled executable — the two places layear needs the deepest OS integration.

5. **Zig** — the fair look this candidate deserves: fx.sh is real proof that Zig delivers on startup time and binary size better than anything else on this list, and that's exactly why it's the reference point in this ticket. But fx's own surface (mostly stdin/stdout/subprocess) is much narrower than layear's (sqlite + TLS-heavy HTTP + FSEvents + Keychain), and on that wider surface Zig currently has: no official sqlite binding (single-maintainer wrappers only), open TLS bugs in the standard HTTP client, no FSEvents or Keychain binding at all (would need hand-rolled Objective-C interop via zig-objc), and a pre-1.0 compiler that breaks projects release to release by the core team's own admission. For a solo weekend v0.1, that's binding and stability risk stacked on every integration point layear needs most. Worth revisiting once Zig reaches 1.0 and its macOS/Cocoa interop story matures — the performance thesis is sound, the ecosystem isn't there yet for this specific shape of project.

---

## Sources

- Vercel Labs, [fx](https://github.com/vercel-labs/fx) and [announcement thread](https://x.com/vercel_dev/status/2089828083415355806)
- [zig-sqlite](https://github.com/vrischmann/zig-sqlite), [zqlite.zig](https://github.com/karlseguin/zqlite.zig), [zigqlite](https://github.com/jkoop/zigqlite)
- ziglang/zig issues: [#21747](https://github.com/ziglang/zig/issues/21747), [#22650](https://github.com/ziglang/zig/issues/22650), [#25015](https://github.com/ziglang/zig/issues/25015)
- [zig-clap](https://github.com/Hejsil/zig-clap), [zig-objc](https://github.com/mitchellh/zig-objc)
- [Zig 0.16.0 release notes](https://ziglang.org/download/0.16.0/release-notes.html); [Zig in 2026: Colorless Async I/O and the Road to 1.0](https://blog.bokvi.com/blog/zig-in-2026/); [Zig's Long Wait For 1.0](https://www.webanditnews.com/2026/05/29/zigs-long-wait-for-1-0-andrew-kelley-demands-perfection-over-speed-2/)
- [rusqlite](https://crates.io/crates/rusqlite), [notify](https://docs.rs/notify/), [reqwest](https://docs.rs/reqwest), [security-framework](https://crates.io/crates/security-framework), [clap](https://docs.rs/clap), [apple-codesign](https://crates.io/crates/apple-codesign)
- [Go 1.7 binary size](https://go.dev/blog/go1.7-binary-size), [startup-time benchmark project](https://github.com/bdrung/startup-time)
- [mattn/go-sqlite3](https://github.com/mattn/go-sqlite3), [modernc.org/sqlite](https://pkg.go.dev/modernc.org/sqlite), [fsnotify/fsevents](https://github.com/fsnotify/fsevents), [fsnotify/fsnotify](https://github.com/fsnotify/fsnotify), [keybase/go-keychain](https://github.com/keybase/go-keychain), [zalando/go-keyring](https://github.com/zalando/go-keyring), [lstoll/keychain](https://pkg.go.dev/github.com/lstoll/keychain), [cobra](https://github.com/spf13/cobra)
- [GRDB.swift](https://github.com/groue/GRDB.swift), [swift-argument-parser](https://github.com/apple/swift-argument-parser), [Apple: DispatchSourceFileSystemObject](https://developer.apple.com/documentation/dispatch/dispatchsourcefilesystemobject), [Build a notarized package with a Swift Package Manager executable](https://scriptingosx.com/2023/08/build-a-notarized-package-with-a-swift-package-manager-executable/)
- [Bun: Single-file executable docs](https://bun.com/docs/bundler/executables), [oven-sh/bun#14546](https://github.com/oven-sh/bun/issues/14546), [Bun: Codesign a single-file JavaScript executable on macOS](https://bun.com/docs/guides/runtime/codesign-macos-executable), [@github/keytar](https://www.npmjs.com/package/@github/keytar)
- [layear README.md](../../README.md) — product context and the STT/architecture constraints this research is scoped against
- [layear issue #1](https://github.com/lukehalley/layear/issues/1) (wayfinder map), [issue #4](https://github.com/lukehalley/layear/issues/4) (this ticket)
