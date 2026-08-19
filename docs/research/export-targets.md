# Research: export and action-item target APIs

Resolves [#8](https://github.com/lukehalley/layear/issues/8), part of [#1](https://github.com/lukehalley/layear/issues/1).

Question: what do the note-export targets (v0.2 — Obsidian, Apple Notes, Notion) and the
action-item targets (v0.3 — Apple Reminders, Linear, Things) require, from primary sources?

---

## 1. Obsidian — vault-file conventions

Obsidian has no write API. It is a renderer over a folder of plain markdown files (a "vault").
Any conventions come from what Obsidian's own features expect to find in those files, not from
a protocol layear must implement.

- **Frontmatter is YAML**, delimited by `---` at the top of the file, one property per line,
  `key: value` (colon **then space**). Property order doesn't matter; property names must be
  unique. ([Obsidian Help: Properties](https://obsidian.md/help/Editing+and+formatting/Properties))
- **Default properties Obsidian recognises**: `tags`, `aliases`, `cssclasses`. As of Obsidian 1.9
  these **must be plural and must be lists** (not singular `tag:`/`alias:`), e.g.:
  ```yaml
  tags:
    - meeting
    - project-x
  aliases:
    - "Q3 Planning Sync"
  ```
  ([Obsidian Help: Properties](https://obsidian.md/help/Editing+and+formatting/Properties))
- **Property types**: text, list, number (literal only, no expressions), checkbox, date
  (`YYYY-MM-DD`), date & time (`YYYY-MM-DDTHH:MM:SS`). A `date` property automatically becomes an
  internal link to that day's daily note **if the Daily Notes plugin is enabled** — worth setting
  a `date:` property on every generated meeting note for that reason.
  ([Obsidian Help: Properties](https://obsidian.md/help/Editing+and+formatting/Properties))
- **Wikilinks inside frontmatter values must be quoted**: `related: "[[Project X]]"` — otherwise
  the YAML parser chokes on the brackets.
  ([Obsidian Help: Properties](https://obsidian.md/help/Editing+and+formatting/Properties))
- **Daily Notes**: the core Daily Notes plugin (and the community Periodic Notes plugin, which
  extends it) names files by date using Moment.js tokens, default `YYYY-MM-DD.md`. Other notes
  link to a day via a wikilink matching that filename, e.g. `[[2026-08-19]]`. If layear wants a
  generated meeting note to show up "attached to" the day it happened, either (a) name/link to
  match the user's actual Daily Notes date format (configurable, so read it from
  `.obsidian/daily-notes.json` if present, don't assume `YYYY-MM-DD`), or (b) simply set a `date:`
  frontmatter property, which Daily Notes/Periodic Notes-aware graph views will still pick up.
  ([Obsidian Forum: Daily Notes naming conventions](https://forum.obsidian.md/t/daily-notes-naming-conventions-iso8601/55267))
- **Wikilinks `[[Note Name]]` vs standard markdown links**: Obsidian supports both, but
  `[[Note Name]]` (optionally `[[Note Name|display text]]`) is idiomatic — it resolves by note
  title regardless of folder location and shows up in Obsidian's backlink/graph view, which plain
  `[text](path.md)` links do not participate in as richly. For linking a generated note to a
  person or project note, prefer wikilinks, e.g. `Attendees: [[Jane Doe]], [[Project X]]`.
- **No markdown rendering inside property values** — hashtags typed into a text property don't
  become tags; only the dedicated `tags` list property does.
  ([Obsidian Help: Properties](https://obsidian.md/help/Editing+and+formatting/Properties))
- **Practical shape for layear's generated note**: YAML frontmatter with `date`, `tags`
  (e.g. `[meeting]`), `aliases` (the meeting title), then a body using standard headings
  (`## Summary`, `## Action Items`), with attendee/project references as `[[wikilinks]]` and
  action items as GFM checkboxes `- [ ] task` (Obsidian renders these natively; no plugin
  needed).

## 2. Apple Notes — realistic write paths

There is **no public Apple Notes API** for third parties — no REST endpoint, no EventKit-style
framework (EventKit covers Calendar and Reminders only, not Notes), no CloudKit access. Sync is
Apple-internal. The realistic write paths are automation surfaces:

### AppleScript (primary path)

Notes.app ships an AppleScript dictionary. Core syntax:

```applescript
tell application "Notes"
    tell account "iCloud"
        make new note at folder "Meeting Notes" with properties {name:"Q3 Sync", body:myHtml}
    end tell
end tell
```

- A note's `body` property **is HTML**, not markdown or plain text — "the value of the body
  property of a note is text written using HTML."
  ([macOSXAutomation: The Notes Application](https://www.macosxautomation.com/applescript/notes/04.html))
- Supported formatting is a **subset** of HTML: basic tags (headings, bold/italic, `<ul>/<ol>`
  lists, links, inline images from URLs) render, but Notes strips CSS3 styling including Grid and
  Flex, and **table formatting is unreliable when set via the `make new note` body property** —
  reported as effectively broken/lost on creation, even though tables paste in fine manually.
  ([Apple Community thread on tables via AppleScript](https://discussions.apple.com/thread/255410097),
  [macOSXAutomation: The Notes Application](https://www.macosxautomation.com/applescript/notes/04.html))
- **No native checklist creation via the body property** — Notes' checklist UI element isn't
  exposed as an HTML tag AppleScript can set; only plain `<ul>`/`<ol>` lists are reliable.
- No attachment support via this API (images must be `<img src="https://...">` URLs pulled at
  render time, not embedded files).
- Once a note is styled, **pasting plain formatted text into it later can blow away the
  styling** — a fragility to design around if layear ever appends to an existing note rather than
  creating new ones each time.
  ([macOSXAutomation: The Notes Application](https://www.macosxautomation.com/applescript/notes/04.html))

### JXA (JavaScript for Automation)

JXA exposes essentially the same automation surface as AppleScript, callable via
`osascript -l JavaScript`, giving access to real JS control flow/string handling in exchange for
worse documentation and edge cases. Community consensus: "Apple's Notes is fairly broken
concerning its scripting functionality" regardless of which language drives it — the ceiling is
the same HTML-subset body property either way, so JXA buys ergonomics, not new capability.
([bru6.de: Notes | JXA](https://bru6.de/jxa/automating-applications/notes/),
[Keyboard Maestro Forum: Comparing JXA and AppleScript](https://forum.keyboardmaestro.com/t/comparing-javascript-for-automation-jxa-and-applescript/19559))

### Shortcuts CLI (`shortcuts run`)

macOS ships a `shortcuts` CLI since Monterey that can invoke a pre-built Shortcuts.app workflow
headlessly:

```
shortcuts run "Add Meeting Note" -i /path/to/note.txt
shortcuts run "Add Meeting Note" -i /path/to/note.txt -o /path/to/result.txt
```

- `-i`/`--input-path` feeds the shortcut a file (text, image, etc.); `-o`/`--output-path` writes
  its result to a file; exit code `0`/`1` signals success/failure.
  ([Apple Support: Run shortcuts from the command line](https://support.apple.com/guide/shortcuts-mac/run-shortcuts-from-the-command-line-apd455c82f02/mac))
- **Practical limits**: this only works if the *user* has pre-built a Shortcut containing an
  "Add Note"/"Append to Note" action inside Shortcuts.app — layear can't ship a working
  integration standalone, it would have to ship a `.shortcut` file for the user to import once.
  Any shortcut that shows an alert or requests input **blocks the CLI process waiting on a UI
  interaction** — the shortcut must be built to take all its input via `-i`/parameters, never
  prompt.
  ([Apple Support: Run shortcuts from the command line](https://support.apple.com/guide/shortcuts-mac/run-shortcuts-from-the-command-line-apd455c82f02/mac))
- Net effect: Shortcuts is a **fallback/no-code path for end users who don't want AppleScript
  running**, not layear's primary integration — AppleScript direct-driven from the Swift/CLI
  layer is simpler to ship and doesn't need a one-time manual import step.

### Prior art

[voice-memo-sync](https://github.com/ying-wen/voice-memo-sync) (cited in this repo's README as
the closest prior art) advertises Apple Notes export ("Auto-create structured notes with
#tags") but its public README doesn't show the underlying script; for Reminders it shells out to
a separate third-party CLI (`steipete/tap/remindctl`) rather than driving AppleScript/EventKit
itself, which is a signal that a wrapped CLI tool is a viable escape hatch if layear's own
AppleScript/EventKit code proves fragile — but is an added runtime dependency, not something to
copy wholesale.

**Conclusion**: AppleScript body-as-HTML, driven directly (via `osascript` or NSAppleScript from
Swift), is the realistic v0.2 write path — accept the HTML-subset ceiling (headings, bold/italic,
lists, links; no reliable tables, no native checklists, no attachments) and keep the exported note
simple by design.

## 3. Notion — API auth, write shape, rate limits (BYOK)

Primary source: [developers.notion.com](https://developers.notion.com). Current API version at
time of writing: `2026-03-11`, sent as a required `Notion-Version` header on every request,
against base URL `https://api.notion.com`.
([Notion Docs: Versioning](https://developers.notion.com/reference/versioning))

### Auth model

An **internal integration ("internal connection")** is the right model for a BYOK local tool —
no OAuth flow, a single static token scoped to one workspace, created by the user themselves.

- Create at `app.notion.com/developers/connections` (workspace owner only): pick the **Notion
  API** capability, choose the workspace, generate the token from the Configuration tab. Notion
  shows the token exactly once.
  ([Notion Docs: Create a Notion integration](https://developers.notion.com/docs/create-a-notion-integration),
  [Notion Docs: Authorization](https://developers.notion.com/docs/authorization))
- Token is sent as `Authorization: Bearer {TOKEN}`. New tokens (since Sept 2024) use an `ntn_`
  prefix; older `secret_`-prefixed tokens still work. Notion explicitly warns not to hardcode a
  prefix check since the format may change again.
  ([Notion Docs: Best practices for handling API keys](https://developers.notion.com/docs/best-practices-for-handling-api-keys))
- **Capabilities are chosen at creation** and edited later: content (no access / read / update /
  insert), comments (read / insert), user info (none / without email / with email). For layear's
  write path, **Insert content** + **Update content** is the practical minimum (add Read content
  only if layear needs to detect/dedupe existing pages).
  ([Notion Docs: Capabilities](https://developers.notion.com/reference/capabilities))

### Sharing requirement (the step users will forget)

An internal integration can see **nothing** in the workspace until pages/databases are explicitly
shared with it — this is the step layear's setup docs must call out or first syncs will 404/403.

1. Install the connection workspace-wide (Settings → Connections).
2. On the target page or database, open the **`•••`** menu → **Add connections** → select the
   integration by name.
3. To revoke: same menu → hover the connection → **Disconnect**.

([Notion Help: Add and manage connections with the API](https://www.notion.com/help/add-and-manage-connections-with-the-api))

### Page/database write shape

- **Create a page**: `POST /v1/pages`. Body needs `parent` (`page_id`, `database_id`, or the
  newer `data_source_id` — see versioning note below), `properties` (only `title` needed under a
  plain page parent; must match the database's property schema under a database parent), optional
  `children` (block objects for the page body), `icon`, `cover`. Requires **Insert content** on
  the target parent (403 otherwise).
  ([Notion Docs: Create a page](https://developers.notion.com/reference/post-page))
- **Relevant block types** for meeting notes: `paragraph`, `heading_1/2/3`,
  `bulleted_list_item`, **`to_do`** (has a `checked` boolean — the natural fit for exported action
  items), `code` (has a `language` field), `quote`. Each carries a `rich_text` array.
  ([Notion Docs: Block object](https://developers.notion.com/reference/block))
- **Append to an existing page**: `PATCH /v1/blocks/{block_id}/children`, body `children` plus an
  optional `position` (`{"type":"end"}` default, `"start"`, or `after_block`). Useful if layear
  re-runs the summarizer and wants to append a "Revised Summary" section rather than duplicate the
  page — note this only *appends*, there's no bulk "replace all children" call; editing existing
  blocks means separate `PATCH /v1/blocks/{id}` calls per block.
  ([Notion Docs: Append block children](https://developers.notion.com/reference/patch-block-children))
- **Exporting into a database**: same `POST /v1/pages` with `parent.database_id` (or
  `data_source_id`) — `properties` must conform to that database's existing schema, so layear
  either requires the user to pre-create a matching database (Title/Date/Attendees/Status) or
  reads the schema first via `GET /v1/databases/{id}` to map fields.
- **Limits**: max **100 block objects** per `children` array per call (both create-page and
  append-children); max **1000 block elements** and **500KB** total payload; rich-text fields
  capped at 2000 characters; multi-select/relations capped at 100 items; two levels of nested
  block children per single append call. Long transcripts/notes need chunked, paginated appends.
  ([Notion Docs: Request limits](https://developers.notion.com/reference/request-limits))

### Rate limits

- **~3 requests/second average per connection**, with some burst allowance; **plus** a separate
  per-workspace limit shared across all connections, scaled by the workspace's plan.
- Over the limit: HTTP **429** (rate limited) or **529** (overloaded), with a **`Retry-After`**
  header (seconds). Guidance: honor `Retry-After`, exponential backoff with jitter on further
  retries, cap retries (~5-6), and queue requests client-side — directly relevant to layear
  batching a backfill export of many notes at once.
  ([Notion Docs: Request limits](https://developers.notion.com/reference/request-limits))

### Versioning note worth flagging for implementation time

The `2025-09-03` API version introduced a breaking "data sources" model: a database can now
contain multiple data sources, and the docs are migrating `database_id` parents/queries toward
`data_source_id`. The `2026-03-11` version further replaced the append-children `after` parameter
with `position`, renamed `archived` to `in_trash`, and reportedly added/renamed a
`transcription`/`meeting_notes` block type — worth checking
[the block reference](https://developers.notion.com/reference/block) again at implementation time
in case Notion now has a native meeting-notes block shape better suited to layear's output than
generic paragraph/heading blocks.
([Notion Docs: 2025-09-03 upgrade FAQ](https://developers.notion.com/docs/upgrade-faqs-2025-09-03),
[Notion Docs: Changelog](https://developers.notion.com/page/changelog))

---

## 4. Action-item targets (v0.3)

### Apple Reminders

Two viable paths, with a real friction point for a bare CLI binary.

**EventKit (native framework)** — the "correct" API: `EKEventStore`, request access via the
modern async `requestFullAccessToReminders()` (older callback form
`requestAccess(to: .reminder, completion:)` still exists), then build an `EKReminder`
(`title`, `notes`, `dueDateComponents`, `priority`, `calendar` = the target list) and `save()`.
([Apple Developer: EventKit](https://developer.apple.com/documentation/eventkit),
[createwithswift.com: Creating reminder lists with EventKit](https://www.createwithswift.com/creating-reminder-lists-with-eventkit-from-your-app/))

- Requires the `NSRemindersFullAccessUsageDescription` Info.plist key describing why access is
  needed (fallback `NSRemindersUsageDescription` for iOS <17 targets — not relevant to a macOS
  CLI).
  ([Apple Developer: NSRemindersFullAccessUsageDescription](https://developer.apple.com/documentation/bundleresources/information-property-list/nsremindersfullaccessusagedescription))
- **The friction**: a plain command-line executable has no `Info.plist` embedded by default, and
  macOS's TCC (privacy) system needs that usage-description string to show the permission prompt
  at all — without it, the process is denied silently or crashes. The known workaround is to
  **embed an `Info.plist` into the CLI binary itself** (e.g. via linker flags,
  `-Wl,-sectcreate,__TEXT,__info_plist,Info.plist` in Swift/Xcode build settings) declaring
  `NSRemindersFullAccessUsageDescription` (and the Calendar equivalent if needed) with its own
  bundle identifier, so macOS attributes the permission request to the CLI tool itself rather than
  a parent shell. This pattern is documented in the wild for exactly this problem (e.g. the
  `event` CLI vendors its own Info.plist this way so multiple MCP/terminal clients can share one
  grant).
  ([GitHub: FradSer/mcp-server-apple-events](https://github.com/FradSer/mcp-server-apple-events),
  search result referencing the vendored-Info.plist pattern)
- Once granted, the TCC prompt is a one-time grant per bundle identifier, visible/revocable under
  System Settings → Privacy & Security → Reminders.

**AppleScript (simpler, avoids the entitlement dance)** — Reminders.app exposes a dictionary:

```applescript
tell application "Reminders"
    tell list "Work"
        make new reminder with properties {name:"Follow up with Jane", due date:date "2026-08-25 5:00 PM", body:"From: Q3 sync"}
    end tell
end tell
```

This still requires **Automation permission** (System Settings → Privacy & Security →
Automation), granted the first time the script runs, but sidesteps the CLI-bundle
Info.plist-embedding workaround entirely — likely the lower-friction v0.3 default, with EventKit
as a later "native" upgrade if AppleScript proves too slow for bulk creation.
([GitHub Gist: n8henrie, AppleScript with Reminders.app](https://gist.github.com/n8henrie/c3a5bf270b8200e33591))

### Linear (GraphQL API)

- **Auth**: a **personal API key**, created in Settings → Account → Security & Access, is the
  right BYOK model — a static, user-scoped, non-expiring credential (vs. OAuth2 for
  Linear-distributed public apps). Sent as `Authorization: <API_KEY>` — **no `Bearer` prefix**.
  ([Linear Developers: GraphQL API getting started](https://linear.app/developers/graphql))
- **Creating an issue** — the `issueCreate` mutation. Required: `teamId`. Common optional fields:
  `title`, `description` (markdown), `assigneeId`, `priority`, `dueDate`, `labelIds`.
  ```graphql
  mutation {
    issueCreate(input: {
      title: "Follow up with Jane"
      description: "From: Q3 sync meeting note"
      teamId: "9cfb482a-81e3-4154-b5b9-2c805e70a02d"
    }) {
      success
      issue { id title }
    }
  }
  ```
  ([Linear Developers: GraphQL API getting started](https://linear.app/developers/graphql))
- **Rate limits**: API-key auth gets **5,000 requests/hour**, tied to the authenticated user (all
  API keys for the same user share one quota — creating multiple keys does not multiply the
  limit). OAuth apps get the same 5,000/hour per user. Unauthenticated requests are capped at
  600/hour per IP. Linear additionally enforces a **complexity/points budget** — 3,000,000
  points/hour for API-key auth, 2,000,000 for OAuth apps — where each returned property costs 0.1
  point, each object costs 1 point, and paginated connections multiply by the page size (default
  50 if unspecified); a single query is capped at 10,000 points regardless of remaining quota.
  Over the limit: HTTP 400 with a GraphQL error object carrying `"RATELIMITED"` in `extensions`,
  plus response headers reporting remaining quota/reset time. Some individual mutations may carry
  their own tighter limits on top of the global one.
  ([Linear Developers: Rate limiting](https://linear.app/developers/rate-limiting))

### Things (Cultured Code)

Things has **no cloud/REST API** — confirmed no server-side write path exists; only two local
automation surfaces:

**URL scheme** (`things:///add?...`), documented at
[culturedcode.com/things/support/articles/2803573](https://culturedcode.com/things/support/articles/2803573/),
current scheme version 2:

- `add` command params relevant to action items: `title`, `notes` (≤10,000 chars unencoded),
  `when` (`today`/`tomorrow`/`evening`/`anytime`/`someday`/an explicit date or date-time string),
  `deadline` (date string), `tags` (comma-separated — **must already exist in Things**, the URL
  scheme doesn't create new tags), `checklist-items` (newline-separated, max 100), `list`/
  `list-id` (target project or area).
- Opening a `things:///add?...` URL **launches/foregrounds Things.app** to execute the command —
  it is not a silent background write; the app visibly activates. A `x-things-id` is returned via
  callback URL if the caller registers a callback scheme.
- Rate limit stated on the same page: **a max of 250 items within a 10 second period**.
- A separate **JSON-based `add-json` command** exists (with an official Swift helper library,
  [ThingsJSONCoder](https://github.com/culturedcode/ThingsJSONCoder)) for constructing whole
  projects/multiple to-dos from structured data in one URL call — more relevant if layear ever
  wants to push an entire meeting's action-item list as one batch rather than one URL per item.

**AppleScript** (avoids foregrounding the app):

```applescript
tell application "Things3"
    make new to do with properties {name:"Follow up with Jane", notes:"From: Q3 sync", tag names:"meeting"}
end tell
```

Supports `name`, `notes` (including embedded line breaks), `due date`, `tag names`, and
placement via `at beginning of` a target list/project/area. Full reference:
[Things AppleScript Guide (PDF)](https://culturedcode.com/things/download/Things3AppleScriptGuide.pdf)
and [Things AppleScript Commands](https://culturedcode.com/things/support/articles/4562654/).
AppleScript is the better v0.3 default for layear specifically because it does **not** require
switching focus to Things.app the way the URL scheme does — better fit for a background
sync/export flow.

Both paths require Things.app to be installed (Mac or iOS/iPadOS only — confirmed no official
web or cloud write surface exists anywhere in Cultured Code's own documentation).

---

## Summary for the v0.2 / v0.3 decision

| Target | Write path | Auth | Notable ceiling |
|---|---|---|---|
| Obsidian | Plain file write to vault folder | None (filesystem) | No API; honour frontmatter conventions (`tags`/`aliases` as plural lists) and daily-note date format |
| Apple Notes | AppleScript, `body` = HTML subset | Automation permission (TCC) | No tables, no native checklists, no attachments |
| Notion | REST API, internal integration token | Static token, BYOK, page must be explicitly shared with it | 100 blocks/request, ~3 req/s, watch the 2025-09-03+ data-source migration |
| Apple Reminders | AppleScript (simple) or EventKit (native, needs bundled Info.plist for a bare CLI) | Automation permission or TCC + usage-description | AppleScript is the lower-friction default |
| Linear | GraphQL `issueCreate` | Personal API key, no `Bearer` prefix | 5,000 req/hour + complexity-points budget |
| Things | AppleScript (background) or URL scheme (foregrounds app) | None (local automation) | No cloud API at all; 250 items/10s on URL scheme |

All six targets are reachable without any centralized service — consistent with layear's
local-first, BYOK design. The common pattern worth adopting: every export target needs its own
thin adapter behind a stable internal "exported note" / "action item" interface, since the write
mechanisms (filesystem, HTML-via-AppleScript, REST+JSON, GraphQL, URL scheme) share almost
nothing syntactically.
