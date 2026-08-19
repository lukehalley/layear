# Calendar access for meeting matching (v0.2)

Research for [#7](https://github.com/lukehalley/layear/issues/7), part of the wayfinder map ([#1](https://github.com/lukehalley/layear/issues/1)).

Question: how does a CLI/daemon read the user's calendar on current macOS to match a Voice Memos recording to the meeting it overlaps?

## TL;DR recommendation

Use **EventKit**, gated behind an explicit, interactive one-time setup step (`layear doctor` / `layear config calendar setup`), the same pattern layear already commits to for Full Disk Access on the Voice Memos database. Do not read Calendar's private SQLite database directly — it has the same fragility profile the README already documented for `CloudRecordings.db`, and it still requires a TCC grant (Full Disk Access), so it buys nothing over EventKit while being far more brittle. Treat CalDAV against iCloud as a documented fallback for headless/daemon use and for iCloud-only setups, not the default. Treat attendee **email** as best-effort — EventKit does not expose it through a supported API.

## 1. EventKit from a non-app-bundle CLI

**Can a CLI actually get calendar permission at all? Yes, but not for free — and not silently.**

Apple's current API is `EKEventStore.requestFullAccessToEvents(completion:)` (async variant `requestFullAccessToEvents() async throws -> Bool`), available macOS 14.0+ / iOS 17.0+. It requires one of these Info.plist keys on the **responsible process**:

- `NSCalendarsFullAccessUsageDescription`
- `NSCalendarsWriteOnlyAccessUsageDescription` (write-only alternative)

The OS prompts once; subsequent `EKEventStore` instances reuse the existing grant. If the app has never requested access, events must not be fetched before requesting, or `reset()` must be called on the store after the grant.
(Source: Apple Developer Documentation, `EKEventStore.requestFullAccessToEvents(completion:)` — https://developer.apple.com/documentation/eventkit/ekeventstore/requestfullaccesstoevents(completion:))

**The catch for CLI tools is TCC attribution, not the API itself.** TCC (Transparency, Consent and Control) walks up the process tree to find the "responsible process" for a permission request and checks *that* process's Info.plist / entitlements — not the binary that actually called EventKit. Concretely:

- A bare CLI binary with no bundle and no Info.plist, run directly from Terminal, gets attributed to **Terminal.app** (or iTerm2, etc.) — Terminal already carries the needed usage strings/entitlements, so the OS shows a native "Terminal would like to access your calendar" prompt the first time. Grant it in **System Settings → Privacy & Security → Calendars**, and all future Terminal-launched processes inherit it. This is well documented from real user reports (Keyboard Maestro / icalBuddy forum threads on Mojave/Ventura) and confirmed in a live macOS TCC issue thread: "when a script is run in the terminal, it works based on whether Terminal has calendar access."
- If the CLI is spawned by a **GUI app** (Claude Desktop, Codex Desktop, etc.) whose own `Info.plist` is missing `NSCalendarsUsageDescription`/`NSCalendarsFullAccessUsageDescription`, the request is **silently denied — no prompt, no entry ever appears in System Settings**. This exact failure mode is documented in two live, independent bug reports: `anthropics/claude-code#63032` ("Claude Desktop's Info.plist missing TCC usage strings, blocks all EventKit-based MCP servers") and `openai/codex#21228` ("Codex Desktop on macOS cannot trigger Calendar/Reminders TCC prompts for EventKit CLIs"). Both confirm `tccutil reset Calendar` and sandbox tweaks do **not** fix this — the fix has to be in the responsible app's Info.plist/entitlements, which a third-party CLI cannot patch.
- **launchd/cron/non-interactive daemons cannot show a TCC dialog at all.** A signed, real-world EventKit CLI (`che-ical-mcp`, Developer-ID signed + notarized, ships a `--setup` and `--cli` mode) states this directly: *"When running CheICalMCP from launchd, cron, or other non-interactive automation, macOS TCC cannot show permission dialogs."* Its fix is a one-time interactive `--setup` command that runs inside a **foreground `NSApplication`** specifically so the Calendar TCC modal can present; after that grant, the daemon works because the permission is bound to the binary's path/signing identity, not to the interactive session. It also confirms: *"ad-hoc signed binaries cannot trigger Calendar/Reminders TCC permission dialogs [on macOS 26]... release binaries are signed with a Developer ID Application certificate and notarized... required on macOS 26."*
  (Source: `psychquant/che-ical-mcp` README — https://github.com/psychquant/che-ical-mcp)
- **SSH sessions do not inherit local TCC grants** — `sshd` is a different security context, so a daemon driven remotely over SSH needs its own grant path.

**Practical routes for a CLI to obtain the grant, in order of robustness:**

1. **Own signed helper binary with an embedded Info.plist**, code-signed (Developer ID + notarized for distribution; ad-hoc signing appears sufficient for local dev but not guaranteed on current macOS). Trigger the request via a one-time interactive `layear doctor`/setup command running in the foreground (a small Swift helper can host an `NSApplication` run loop just long enough for the modal, as `che-ical-mcp` does). This is the most robust and matches layear's own `layear doctor` command, already speced to "verify ffmpeg, permissions, keys, iCloud state."
2. **Delegate the EventKit call to `osascript`/JXA.** `/usr/bin/osascript` is an Apple platform binary that already carries full EventKit entitlements, so a JXA script invoked via `osascript` triggers a native "osascript would like full access to Calendar" prompt without layear needing its own bundle ID, Info.plist, or code signing at all. This is exactly the workaround `apple-calendar-jxa-mcp` uses to "survive the hardened-runtime & TCC walls that silently break calendar access under Claude Desktop" — it explicitly calls out that official Node binaries lack the `com.apple.security.personal-information.calendars` entitlement and are hardened-runtime signed, blocking direct EventKit calls at the signature level even before TCC is checked.
   (Source: `jakobjhartmann/apple-calendar-jxa-mcp` README — https://github.com/jakobjhartmann/apple-calendar-jxa-mcp)
3. **Run directly from Terminal and rely on Terminal's grant** — works for `layear sync`/`layear transcribe` run interactively, but is not sufficient for `layear watch` running as a background daemon/LaunchAgent, which is a different responsible process than the interactive Terminal session.

`tccutil reset Calendar` (optionally scoped to a bundle id) is the standard way to force a fresh prompt while testing, and per-app resets can be flaky — the bare `tccutil reset Calendar` (no bundle id) clears all grants and is more reliable for iterating during development.

## 2. Alternatives if EventKit proves too hostile

### icalBuddy-style readers

`icalBuddy` (Ali Rantakari, last released 2013, https://github.com/ali-rantakari/icalBuddy, mirror docs at https://hasseg.org/icalBuddy/) is described by its own docs only as reading "the OS X calendar database (the same one iCal uses)," but real-world reports make clear it goes through the same permissioned path as any EventKit consumer, not a bypass: on Mojave, running it from iTerm produces a "no calendars" error until iTerm is granted Calendar access in System Settings, and other users report an explicit "Allow iTerm to access Calendars" TCC prompt the first time. So it does not sidestep TCC — it inherits whatever framework (CalendarStore pre-Yosemite, EventKit since) is current and is subject to the exact same responsible-process attribution problem described above. It is also unmaintained since 2013 (last changelog entries reference Mountain Lion/Leopard-era bugs), so schema/API drift on modern macOS is a real risk; forks exist (`icalBuddy64`, and a newer actively maintained rewrite `icalPal`) precisely because of this. Net: no permission advantage over calling EventKit ourselves, plus unmaintained-tool risk. Not recommended as a dependency; useful only as a reference implementation.

### Direct Calendar database / ICS reads

Local calendar data lives at `~/Library/Group Containers/group.com.apple.calendar/Calendar.sqlitedb` (superseding the older `~/Library/Calendars/Calendar Cache` path from pre-Yosemite macOS). This is structurally the same situation layear's README already documented for Voice Memos: an **undocumented, Apple-private, Core Data-backed SQLite schema** inside a Group Container, written by a live process, with WAL/SHM files that would need the same "copy, then read the copy" treatment layear already applies to `CloudRecordings.db`.

Critically, this path does **not** avoid the permission problem — files inside another app's Group Container require **Full Disk Access** (a TCC grant, same category as Calendar access, just a different service name) to read at all. So direct SQLite reads trade a well-documented, versioned Apple API (EventKit) for an undocumented, reverse-engineered private schema that can silently change on any macOS point release, while still needing an equivalent one-time Privacy grant. This is a strictly worse trade for the effort involved. Recommendation: don't build this path.

ICS files are relevant only for calendars the user has subscribed to via a raw `.ics` URL rather than a native CalDAV/Exchange account — Calendar.app doesn't expose a live "export local calendar as .ics" file layear could poll; ICS is more relevant as an interchange format for the CalDAV path below (iCalendar `ATTENDEE`/`ORGANIZER` properties), not as a local read mechanism.

### CalDAV against iCloud

iCloud's CalDAV endpoint is `caldav.icloud.com`, speaking standard CalDAV (RFC 4791) over HTTPS with HTTP Basic Auth using the user's Apple ID and a **16-character app-specific password** generated at appleid.apple.com (Sign-In and Security → App-Specific Passwords) — iCloud rejects a normal Apple ID password for third-party CalDAV clients. This is well-trodden: `python-caldav` and multiple reference scripts (e.g. `thinkingserious/icloud-calendar-manager`) implement list/read/write against it directly. Apple has never formally documented or officially "supported" third-party CalDAV access to iCloud, but it is a stable, widely relied-upon protocol surface (this is exactly how third-party calendar clients, `vdirsyncer`, etc. sync iCloud calendars).

This is the only option that **completely bypasses TCC** — it's a network credential, not a local OS permission, so it works identically from an interactive shell, a LaunchAgent daemon, cron, or over SSH, with no responsible-process attribution problem at all. That makes it the natural fallback for `layear watch` running headless. The costs: it only reaches calendars actually hosted in iCloud (misses purely local calendars, and any Exchange/Google/other accounts the user has added to Calendar.app but not to iCloud), it's an unofficial/reverse-engineered integration surface Apple could change without notice, and it requires the user to generate and store a credential (an app-specific password) — a small but real deviation from layear's "point it at the folder, nothing to configure" pitch, and something that has to be stored via the Keychain per layear's existing BYOK-key handling rules, never in plaintext config.

## 3. Attendee identity data (names/emails)

EventKit's `EKParticipant` (base class for the objects returned by `EKCalendarItem.attendees` and `.organizer`) exposes:

| Property | Type | Notes |
|---|---|---|
| `name` | `String?` | Display name — reliably present |
| `url` | `URL` | Represents the participant; often a `mailto:` URL in practice |
| `participantType` | `EKParticipantType` | person / room / resource / group |
| `participantRole` | `EKParticipantRole` | required / optional / chair / non-participant |
| `participantStatus` | `EKParticipantStatus` | accepted / declined / tentative / pending / etc. |
| `isCurrentUser` | `Bool` | Whether this participant is the account owner |
| `contactPredicate` | `NSPredicate` | For cross-referencing into the Contacts framework |

**There is no supported, documented email property.** Apple's own docs list no `email`/`emailAddress` field on `EKParticipant`. (Source: Apple Developer Documentation, `EKParticipant` — https://developer.apple.com/documentation/eventkit/ekparticipant)

In practice every real tool that surfaces attendee email does so by **parsing the `url` property** (a `mailto:` URL) — an unofficial technique, not an Apple-documented API. `che-ical-mcp`'s README states this outright: its `attendees[].email` field is "Email address extracted from participant URL," and flags both name and email as "read-only due to EventKit limitations." Other developers report the same workaround, and some note `url.resourceSpecifier` can return a non-email string depending on account type, i.e. this parsing is not 100% reliable. The Contacts-framework `contactPredicate` route is the "correct" documented path to a real email address, but it requires **separate Contacts permission** (another TCC grant) and only resolves attendees who are already in the user's address book — not useful for arbitrary external meeting participants.

CalDAV/ICS is arguably a **cleaner source for name+email** than EventKit here: the iCalendar spec's `ATTENDEE`/`ORGANIZER` properties carry an explicit `mailto:` URI plus a documented `CN=` (Common Name) parameter, so a CalDAV-fetched `.ics` gives structured name+email without any string-parsing hack. If attendee email enrichment becomes an important feature rather than a nice-to-have, that argues for CalDAV as more than just a daemon-permission fallback.

**Recommendation:** treat attendee **names** as reliably available via EventKit for the primary meeting-matching path. Treat attendee **email** as best-effort/bonus data from the same `url`-parsing technique everyone else uses, not a guaranteed field — and consider CalDAV specifically when structured attendee identity (name+email) becomes a product requirement, since it gets that data for free from the standard `ATTENDEE` property instead of scraping a URL.

## Summary of recommendation for v0.2

- **Default path: EventKit**, via a small signed helper (own Info.plist + `NSCalendarsFullAccessUsageDescription`, Developer ID signed + notarized for the shipped binary) or delegated through `osascript`/JXA to inherit an already-entitled Apple binary and skip our own signing infrastructure. Gate the actual permission grant behind an explicit, interactive setup step (`layear doctor` / a dedicated `layear config calendar setup`) that runs in the foreground so the OS can present the modal — mirrors the Full Disk Access step layear's README already requires for the Voice Memos DB.
- **Do not** read Calendar's private SQLite database directly. Same fragility class as `CloudRecordings.db`, but it doesn't even avoid the permission dialog (Full Disk Access is still required), so there's no upside over EventKit.
- **Treat `icalBuddy`-style tools** as reference implementations only, not a dependency — unmaintained since 2013, and it hits the identical TCC wall EventKit does.
- **CalDAV against iCloud is the right fallback for headless/daemon use** (`layear watch` under `launchd`) since it needs no local TCC grant at all, at the cost of iCloud-only coverage and requiring the user to mint and store an app-specific password.
- **Attendee email is best-effort.** No supported EventKit API for it; everyone extracts it by parsing the participant `url`. If reliable attendee identity matters, prefer CalDAV/ICS's documented `ATTENDEE`/`CN=` data over the EventKit workaround.

## Sources

- Apple Developer Documentation — [`EKEventStore.requestFullAccessToEvents(completion:)`](https://developer.apple.com/documentation/eventkit/ekeventstore/requestfullaccesstoevents(completion:))
- Apple Developer Documentation — [`EKParticipant`](https://developer.apple.com/documentation/eventkit/ekparticipant)
- Apple Developer Documentation — [Accessing Calendar using EventKit and EventKitUI](https://developer.apple.com/documentation/EventKit/accessing-calendar-using-eventkit-and-eventkitui)
- `anthropics/claude-code` issue [#63032](https://github.com/anthropics/claude-code/issues/63032) — "Claude Desktop's Info.plist missing TCC usage strings, blocks all EventKit-based MCP servers"
- `openai/codex` issue [#21228](https://github.com/openai/codex/issues/21228) — "Codex Desktop on macOS cannot trigger Calendar/Reminders TCC prompts for EventKit CLIs"
- `psychquant/che-ical-mcp` — [README](https://github.com/psychquant/che-ical-mcp) (Developer-ID signed/notarized EventKit CLI+MCP, `--setup`/`--cli` TCC flow, attendee email extraction)
- `jakobjhartmann/apple-calendar-jxa-mcp` — [README](https://github.com/jakobjhartmann/apple-calendar-jxa-mcp) (osascript/JXA workaround for hardened-runtime + TCC walls)
- `ali-rantakari/icalBuddy` — [repo](https://github.com/ali-rantakari/icalBuddy) / [hasseg.org/icalBuddy](https://hasseg.org/icalBuddy/)
- `dacay/eventkit-node` — [repo](https://github.com/dacay/eventkit-node) (Node native addon, Info.plist requirement confirmation)
- `python-caldav` — [Icloud not fully supported, issue #3](https://github.com/python-caldav/caldav/issues/3); `thinkingserious/icloud-calendar-manager` — [repo](https://github.com/thinkingserious/icloud-calendar-manager)
- Apple Support — App-Specific Passwords (appleid.apple.com, Sign-In and Security → App-Specific Passwords; https://support.apple.com/en-us/102654)
- `jwulff/apple-voice-memo-mcp` — [repo](https://github.com/jwulff/apple-voice-memo-mcp) (parallel Full Disk Access pattern for a protected group-container database, already used as reference by layear's README)
- Forum/community reports on icalBuddy + Terminal/iTerm Calendar TCC prompts (Keyboard Maestro Discourse, Obsidian Forum) — corroborating, not primary, cited for the observed prompt-attribution behavior only
