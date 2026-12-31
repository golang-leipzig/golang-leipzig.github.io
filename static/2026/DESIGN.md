# mightygoto — Design Document

Status: draft (v0.1) · Audience: human reviewer, then implementers
Scope: first production version (v1) · Companion documents: PLAN (follow-up), README.md (product brief)

---

## 1. Summary

mightygoto is a lightweight platform for organizing user groups and their
events. It replaces the parts of meetup.com that a community actually needs:
a group page, a member list, events (in-person, online, hybrid), RSVPs,
notifications, photos and feedback — nothing more.

The product is **API-first and agent-first**:

* the Go HTTP API is the only writer,
* the Go CLI (`mty`) is the primary client and the surface an agent drives,
* the website is a **read-only static rendering** of the same data, published
  to a CDN.

This split is the core cost and security decision: there is no server-side
session or template execution on the public web host, no user-generated HTML
is ever served as HTML, and the origin runs a single Go binary with SQLite.

```mermaid
flowchart LR
  agent[Agent / human] -->|"mty ..."| cli[mty CLI]
  cli -->|"HTTPS + bearer token"| api[api.mightygoto.com<br/>Go service]
  api --> db[(SQLite + WAL)]
  api -->|outbox| mail[Email provider]
  api -->|"render job"| gen[Renderer<br/>(same binary)]
  gen -->|PUT| obj[(Object storage<br/>+ CDN)]
  obj -->|"mightygoto.com"| web[Static read-only site]
  api -->|presigned upload| obj
```

---

## 2. Goals and non-goals

### Goals (v1)

1. A user can sign up, log in and manage a group with nothing but an email
   address.
2. A group owner can create events, publish them, and reach all members by
   email without any manual list handling.
3. Attendees can join a group, RSVP/un-RSVP, see upcoming and past events,
   browse photos and leave optional feedback.
4. The whole organizer workflow is doable by an agent through the CLI, with
   machine-readable output and deterministic exit codes.
5. The public site is static HTML on a CDN; TTFB and hosting cost are near
   zero, and the public origin has no attack surface beyond static files.
6. Operating cost for the free tier stays in the low tens of euros per month
   (§11.5), scaling roughly linearly with hosted photos, not with users.
7. EU/GDPR-clean by construction: EU hosting, minimal PII, export and
   deletion are product features, not support tickets.

### Non-goals (v1)

* Ticketing and payments for attendees, plans, billing (design leaves a
  seam; no implementation in v1).
* Direct messaging, forums, comment threads, polls.
* Mobile apps (the CLI is cross-platform; the site is responsive).
* Federated identity / OAuth logins (email OTP only; a seam for later).
* Rich page builders, arbitrary HTML/CSS, plugins.
* Real-time anything (no websockets; pages are regenerated on write).
* Recommendation feeds, search across the platform (only per-group listing
  plus a simple site-wide event index).
* Geo restrictions: events are worldwide. Nothing in the model assumes a
  country, currency or language; the *hosting* stays in one EU region.

### Explicitly deferred but designed for

Paid tier (booking integrations, custom domains, invoicing), attendee check-in,
capacity/waitlist, attendee-uploaded photos, Slack/Discord webhooks, calendars
sync beyond `.ics`, i18n, MCP server wrapper around the CLI.

---

## 3. Personas and roles

| Role | Description | Capabilities |
| --- | --- | --- |
| Visitor | Not logged in | Read public groups, events, photos, feedback |
| User | Has an account (email + display name) | Join groups, RSVP, give feedback, report content |
| Member | User joined a group | Same + receives event announcements |
| Organizer | Member with `organizer` role on a group | Create/edit events, manage members, photos, hide feedback (with audit), open reports, invite co-organizers |
| Owner | Organizer who created the group | Organizer + delete group, transfer ownership (billing: post-v1) |
| Agent | A program acting with a user's token | Whatever the token's scopes allow; every action is audited as that user |

There is no platform-admin UI in v1. Platform moderation is done through an
internal CLI subcommand (`mty admin ...`) against the same API with an
`admin` scope — no separate server, no separate login system.

---

## 4. Domain model

Canonical terms (chosen to avoid confusion with meetup.com):

> **Group** — the user group / meetup (e.g. "Leipzig Gophers").
> **Meetup** is used in the UI as a synonym for Group. In code and API it is
> always `group`.

### 4.1 Entities

**User** — identity is the email address. Everything else is optional.

* `id` (ULID), `email` (unique, normalized), `handle` (unique, required on
  first public action), `display_name`, `timezone` (IANA, the user's own
  default for creating events and rendering dates), `bio?`, `avatar?`,
  `created_at`, `deleted_at?`, `is_admin`.
* Public pages show `handle` and `display_name`; the email is never exposed,
  not to organizers either (they reach members through the platform).

**Group** — a user group.

* `id`, `slug` (unique, 3–63 chars, `[a-z0-9-]`), `name`, `tagline`,
  `description` (markdown), `timezone` (IANA), `website_url?`,
  `logo?`, `theme` (see §9), `visibility` (`public` | `unlisted`),
  `created_at`, `created_by`.
* Membership roles: `owner`, `organizer`, `member`.

**Membership**

* `group_id`, `user_id`, `role`, `joined_at`, `listed` (show me in the public
  member list, **default `false`** — membership is private, the member
  *count* is public), `notify` (`all` | `none`, default `all`), `left_at?`.

**Event**

* `id`, `group_id`, `slug`, `title`, `description` (markdown),
  `starts_at` (UTC), `ends_at?` (UTC), `timezone` (IANA, **explicit and
  stored**; defaults to the creating user's `timezone`, never silently
  inherited at render time), `mode` (`in_person` | `online` | `hybrid`),
  `venue` (free-form: name, street, city, postal code, country, geo?),
  `online_url?`, `online_note?`, `capacity?`, `status`
  (`draft` | `published` | `cancelled`), `published_at?`, `created_by`,
  `updated_at`, `cancel_reason?`.
* Invariants: `ends_at > starts_at` when present; `mode != in_person` requires
  `online_url`; `mode != online` requires `venue.name`; slugs unique per group.

**RSVP**

* `event_id`, `user_id`, `state` (`going` | `not_going`), `created_at`,
  `updated_at`. Un-RSVP is `not_going` (kept for organizer statistics, hidden
  publicly) or a row deletion — decision: keep `not_going` so organizers see
  turnover; public counters only count `going`.

**Album / Photo**

* Album: `id`, `event_id?` or `group_id`, `title`, `slug`, `visibility`
  (`public` | `members`), `created_by`.
* Photo: `id`, `album_id`, `storage_key`, `width`, `height`, `blurhash?`,
  `caption?`, `uploaded_by`, `status` (`processing` | `active` | `hidden` |
  `removed`), `created_at`.
* Only organizers upload in v1. Images are stripped of EXIF, re-encoded and
  reduced to three variants (320, 960, 1920 px wide; WebP + JPEG fallback).
* Photos may carry geotags in EXIF from the camera; stripping EXIF is also a
  privacy measure for attendees visible in pictures.

**Feedback** — the reputation signal.

* `id`, `event_id`, `user_id`, `score?` (1–5), `text?` (≤ 2000 chars, plain
  text with markdown-lite links disabled to keep it cheap to moderate),
  `created_at`, `edited_at?`, `status` (`visible` | `hidden` | `removed`),
  `hidden_reason?`, `hidden_by?`.
* One row per (event, user). Authors may edit/delete their own row always.
* Rules: at most one of `score`/`text` is required, at least one present.
  Only users with an RSVP `going` before event end may give feedback —
  this is the main anti-spam lever.
* **Organizer means are limited by design**: an organizer may *hide*
  (`status=hidden`) a feedback entry, which is recorded in the audit log and
  shown publicly as "hidden by organizer" with an appeal link. They can never
  edit or delete text, and can reply once per entry (stored separately,
  rendered under the feedback). Hiding more than N entries per month is
  rate-limited and flagged for review.

**Report** — abuse / clarification channel.

* `id`, `target_type` (`feedback` | `photo` | `event` | `user` | `group`),
  `target_id`, `reporter_id`, `reason` (`abuse` | `spam` | `inaccurate` |
  `privacy` | `other`), `note`, `status` (`open` | `accepted` | `rejected`),
  `resolution?`, `created_at`, `resolved_at?`, `resolved_by?`.
* Reports are visible to organizers of the affected group and to platform
  admins only.

**Auth entities**

* `login_code`: `email`, `code_hash`, `expires_at` (10 min), `attempts`,
  `consumed_at?`, `ip`.
* `session`: opaque token hash, `user_id`, `created_at`, `expires_at`
  (≤ 24 h), `last_seen_at`, `ip`, `user_agent`.
* `api_token`: name, `token_hash` (prefix stored plain for display),
  `scopes`, `created_at`, `last_used_at`, `revoked_at?`.

**Operational entities**

* `audit_log`: `id`, `actor_user_id?`, `actor_kind` (`user` | `agent` |
  `admin` | `system`), `action`, `target_type`, `target_id`, `diff` (JSON),
  `created_at`. Append-only.
* `outbox`: durable queue rows for email, rendering and webhooks:
  `id`, `kind`, `payload`, `run_after`, `attempts`, `last_error`,
  `completed_at?`.
* `slug_history`: `entity`, `old_slug`, `entity_id` → 301 redirects.
* (post-v1) `group_plan`: `group_id`, `plan` (`free` | `pro`),
  `valid_until?`, `features` (JSON overrides). Not part of the v1 schema;
  a future additive migration. v1 code keeps the `can(group, feature)` call
  site but reads only a constant `free` plan.

### 4.2 Relationships

```
User 1─n Membership n─1 Group 1─n Event 1─n RSVP n─1 User
                                  1─n Feedback n─1 User
                                  1─n Album 1─n Photo
Group 1─n Album
User 1─n Session / ApiToken / LoginCode
AuditLog, Outbox: cross-cutting
```

---

## 5. Key flows

### 5.1 Sign up / log in (email OTP)

Passwordless by design: no password storage, no reset flow, no credential
stuffing surface.

```mermaid
sequenceDiagram
  participant U as User/agent
  participant A as API
  participant M as Mail
  U->>A: POST /auth/request-code {email}
  A->>A: rate-limit per email+IP, create code (10 min TTL)
  A->>M: send 6-digit code (and magic link for humans)
  U->>A: POST /auth/verify {email, code, timezone} → session + token
  A->>U: Set-Cookie (24 h) ; CLI stores token in config file (0600)
```

```
user.timezone is set on first verification from the client hint
(CLI: local IANA zone; browser: Intl.DateTimeFormat().resolvedOptions()),
editable with `mty me set --tz`. It is only a *default*: every event
carries its own explicit timezone, because events may be anywhere in the
world and two users may sit in different zones.
```

* Codes: 6 digits, hashed at rest (HMAC-SHA256 with server secret), constant
  time compare, max 5 attempts, single use, invalidated by a new request.
* Rate limits: 3 codes/email/hour, 20/hour/IP, 100/hour/domain-ish bucket;
  silent success response for unknown emails in the *signup* path is not
  necessary — signup and login are the same action (account is created on
  first successful verification). Response always `202 Accepted` to avoid
  account enumeration.
* Sessions: `HttpOnly; Secure; SameSite=Lax; Path=/`, opaque 32-byte random
  token, only its SHA-256 stored. Absolute lifetime 24 h, no sliding renewal
  beyond that (re-login is one click). Logout revokes server-side.
* CLI tokens: created via `mty login` (device flow: CLI shows a code, user
  approves in a browser page) or `mty token create`. Long-lived, scoped,
  revocable, prefix-visible for identification.

### 5.2 Create a group and publish it

1. `mty group create --name "Leipzig Gophers" --slug leipzig-gophers --tz Europe/Berlin`
   → group created with the creator as `owner`.
2. Organizers co-opt via `mty group members invite <email>`; the invited user
   gets an email with a join link (single-use token, 14 days). Invite is only
   necessary for organizer roles — joining is public and self-service.
3. Publishing = creating a public group; `visibility=unlisted` groups are
   reachable by URL (and by members) but not listed on the site index.

### 5.3 Join / leave a group

* `mty group join <group>` (idempotent). Email confirmation with a
  one-click unsubscribe that works without login (signed, per-membership
  token) — required by law for marketing-ish email (DE: UWG, plus
  deliverability).
* Leaving sets `left_at`, stops notifications, removes from public list, and
  keeps RSVP/feedback rows (attributed to a user who is no longer a member).

### 5.4 Create and announce an event

1. `mty event create <group> --title ... --start "2026-02-19 19:00" --tz Europe/Berlin --mode hybrid --url https://meet.example/abc`
2. Draft → `mty event publish <event>`. Publishing enqueues:
   * render jobs for the group page, event page, index, `.ics` and RSS,
   * one announcement email per member with `notify=all`, batched through
     the outbox in chunks of 100 with a 1 req/s cap.
3. Edits after publishing: page re-render immediately; a *changed* event
   (time or venue) triggers a throttled "updated" email — at most one per
   event per 12 h, and never for description-only edits. Rationale: an agent
   iterating on a description must not spam the list.
4. Cancellation keeps the page (with a clear banner, `status=cancelled`),
   emails members, and drops it from "upcoming".

### 5.5 RSVP / un-RSVP

* `mty rsvp <event>` → `going`; `mty unrsvp <event>` → `not_going`.
* RSVP does **not** create a membership. A non-member may RSVP; the response
  carries `suggest_join: true` and the CLI prints "join `<group>` to be
  notified about new events". Announcements go to members only, so the
  conversion happens by an explicit `mty group join`, never silently.
* Un-RSVP does not affect membership, and leaving a group does not delete
  the RSVP row (attendance history stays intact).
* If `capacity` is set (post-v1), overflow goes to `waitlist`.

### 5.6 Photos

1. `mty photo add <album> ./img/*.jpg` — CLI requests presigned PUT per file,
   uploads directly to object storage (API never proxies bytes), then confirms.
2. API enqueues processing (strip EXIF, re-encode, variants, blurhash) and
   marks the photo `active` when done; page re-render includes thumbnails with
   `link` to the album viewer.
3. Deleting a photo sets `removed`, purges CDN paths and deletes objects
   after 30 days (grace for takedown disputes / abuse evidence).

### 5.7 Feedback, organizer hiding, reports

1. After the event ends, attendees (`going`) get one email with a link
   (and a CLI hint) to leave feedback.
2. Organizer sees feedback; can reply once, or hide with a reason.
3. Anyone can `mty report feedback <id> --reason abuse --note "..."`.
   A report auto-unhides nothing; it opens a queue item, notifies admins by
   email digest, and the organizer sees "reported".
4. Resolution is recorded; the audit log keeps the full history. There is no
   silent deletion anywhere: a removed feedback row renders as a tombstone.

### 5.8 Static rendering

* Every write transaction that affects public data appends a `render` outbox
  row with the **set of affected paths** (computed from the entity, not by
  globbing). The worker renders HTML with `html/template` from the DB and
  writes each page to object storage, then purges the CDN path (max 30 purges
  per batch, coalesced per 5 s window).
* A ticker regenerates the index and "upcoming" pages every 15 minutes so
  relative dates ("in 3 days") and past/upcoming splits stay correct without
  a write.
* Failures keep the previous page live and alert after 3 attempts. Render lag
  is bounded by outbox drain time (target < 10 s).
* Static output is also the export format: `mty site export --to ./out`
  produces the same bytes for self-hosting the read-only site.

---

## 6. API design

REST, JSON, `https://api.mightygoto.com/api/v1`. OpenAPI 3.1 document is
generated from the handler definitions and published (`/api/v1/openapi.json`),
and is the contract the CLI is generated against.

### 6.1 Conventions

* **IDs**: ULIDs, strings. Slugs addressable as fallback (`<group>` may be id
  or slug, similarly events).
* **Times**: RFC 3339 in UTC (`2026-02-19T18:00:00Z`) plus `timezone` field.
  Clients format for display. No naive local timestamps anywhere.
* **Money** (post-v1, paid tier): integer minor units + ISO 4217 code.
* **Pagination**: cursor, `?limit=50&cursor=...`, `{"items": [...], "next": "..."}`.
  Offset pagination is not offered.
* **Errors**: RFC 9457 `application/problem+json` with `type`, `title`,
  `status`, `detail`, and a stable machine `code`
  (e.g. `event_already_published`). Codes are part of the contract.
* **Idempotency**: `Idempotency-Key` header honored on all `POST`/`PATCH`
  for 24 h, stored in `idempotency` table with the response body.
* **Optimistic concurrency**: `If-Match`/ETag on mutable resources; the CLI
  passes `--if-match` when scripting long workflows.
* **Rate limits**: token bucket per token/IP; responses carry
  `RateLimit-Limit/Remaining/Reset`; `429` with `Retry-After`.
* **Versioning**: path version. v1 is a **public, supported contract** for
  the documented endpoints (both read and write). Additive changes only
  within v1; any breaking change (removal, type change, semantic change)
  ships as `/api/v2` and the CLI switches over, with v1 served read-only for
  at least 6 months. Changes are listed in `CHANGELOG.md`.
* **CORS**: not needed for the site (same-origin not required, site is
  static). Enabled read-only for `mightygoto.com` only, for future embeds.
* **CSRF**: cookie-authenticated mutations require `X-Mightygoto-CSRF`
  (double-submit, `SameSite=Lax` as second layer). Bearer-token requests are
  exempt.

### 6.2 Resources (v1)

```
POST   /auth/request-code            {email}
POST   /auth/verify                  {email, code} -> session
DELETE /auth/session
POST   /auth/device-code             CLI login start
POST   /auth/device-verify           browser approval

GET    /me                          whoami + memberships
PATCH  /me                          handle, display_name, bio
GET    /me/tokens
POST   /me/tokens                   {name, scopes}
DELETE /me/tokens/{id}
POST   /me/export                   async JSON export -> presigned URL
DELETE /me                          account deletion

GET    /groups                      ?q= public list
POST   /groups
GET    /groups/{group}
PATCH  /groups/{group}
DELETE /groups/{group}
GET    /groups/{group}/members      public: opted-in handles only + count
POST   /groups/{group}/join
DELETE /groups/{group}/join
GET    /groups/{group}/invites
POST   /groups/{group}/invites      {email, role}
DELETE /groups/{group}/members/{user}

GET    /groups/{group}/events       ?status=upcoming|past
POST   /groups/{group}/events
GET    /events/{event}
PATCH  /events/{event}
POST   /events/{event}/publish
POST   /events/{event}/cancel
GET    /events/{event}/rsvps        organizer only: full list
PUT    /events/{event}/rsvp         {state}
GET    /events/{event}/feedback
POST   /events/{event}/feedback
PATCH  /feedback/{feedback}
DELETE /feedback/{feedback}
POST   /feedback/{feedback}/reply   organizer
POST   /feedback/{feedback}/hide    organizer, {reason}
POST   /feedback/{feedback}/unhide

GET    /groups/{group}/albums
POST   /groups/{group}/albums
GET    /albums/{album}
PATCH  /albums/{album}
POST   /albums/{album}/photos       {filename, content_type, size} -> presigned PUT
POST   /albums/{album}/photos/{id}/complete
DELETE /photos/{photo}

POST   /reports                     {target_type, target_id, reason, note}
GET    /reports                     scope: organizer | admin
POST   /reports/{id}/resolve

GET    /calendar.ics                site-wide
GET    /groups/{group}/calendar.ics
GET    /groups/{group}/events.ics
GET    /feed.xml                    site-wide
GET    /healthz  /readyz  /metrics  (internal listener)
```

Public read endpoints (`GET` on groups/events/albums/feedback) require no
auth; they exist so agents and third parties can consume structured data
without scraping HTML. Everything else requires auth.

### 6.3 Event payload (canonical example)

```json
{
  "id": "01J8Z0W3K7Y8QK3V6T2B1C0X9A",
  "group": {"id": "01J8...", "slug": "leipzig-gophers", "name": "Leipzig Gophers"},
  "slug": "2026-02-meetup",
  "title": "Go + WASM",
  "description": "Two talks and pizza.",
  "starts_at": "2026-02-19T18:00:00Z",
  "ends_at": "2026-02-19T20:30:00Z",
  "timezone": "Europe/Berlin",
  "mode": "hybrid",
  "venue": {"name": "Basislager", "city": "Leipzig", "country": "DE"},
  "online_url": "https://meet.example/abc",
  "status": "published",
  "counts": {"going": 23},
  "urls": {
    "web": "https://mightygoto.com/leipzig-gophers/2026-02-meetup",
    "ics": "https://api.mightygoto.com/api/v1/events/01J8.../event.ics"
  }
}
```

---

## 7. CLI design (`mty`)

One static Go binary per platform (linux/amd64+arm64, darwin, windows),
`GOOS`/`CGO_ENABLED=0` builds, no runtime dependencies. `mty` is the name;
`mightygoto` is provided as an alias in docs.

### 7.1 Principles for agent use

1. **Never interactive by default.** Every prompt has a flag. If stdin is not
   a TTY, a missing required flag is an error, not a prompt.
2. **`--json` everywhere.** Structured output on stdout, logs on stderr.
   JSON shapes are the API resources plus a small envelope
   (`{"ok": true, "data": ...}` / `{"ok": false, "error": {"code":..., "message":...}}`).
3. **Stable exit codes**: `0` ok, `1` generic, `2` usage, `3` auth required,
   `4` not found, `5` conflict (ETag/state), `6` rate limited, `7` validation.
4. **Idempotent by default** on creates (`--idempotency-key` or derived hash),
   `--dry-run` on every mutating command prints the request it would send.
5. **Discoverable**: `mty help --json` emits the full command tree with flag
   schemas, so an agent can plan without reading docs; the same tree is
   published as `AGENTS.md`/`llms.txt`-style machine docs.
6. **No hidden state**: config at `$XDG_CONFIG_HOME/mty/config.toml`
   (token, api base url, default group), env overrides
   `MTY_TOKEN`, `MTY_API`, `MTY_GROUP`, `NO_COLOR`.
7. **Bounded output**: default `--limit 20` for lists, `--all` to page.

### 7.2 Command surface

```
mty login | logout | whoami | token create|list|revoke
mty me show|set                       (display name, handle, timezone, bio)
mty group create|list|show|update|delete
mty group join|leave|members|invite
mty event create|list|show|update|publish|cancel|delete
mty rsvp | unrsvp | attendees
mty feedback list|add|edit|delete|reply|hide|unhide
mty report add|list|resolve
mty album create|list|show|delete
mty photo add|list|delete
mty site export --to DIR            (render locally, read-only)
mty admin reports list|resolve      (admin scope)
mty doctor                          (config, connectivity, token validity)
mty version
```

Example agent loop:

```console
$ mty event create leipzig-gophers --title "Go + WASM" \
    --start "2026-02-19 19:00" --end "2026-02-19 21:30" --tz Europe/Berlin \
    --mode hybrid --venue "Basislager, Leipzig" --url https://meet.example/abc \
    --description-file ./announcement.md --json
{"ok":true,"data":{"id":"01J8...","status":"draft","urls":{...}}}
$ mty event publish 01J8... --json
$ mty attendees 01J8... --json | jq '.data.counts'
```

---

## 8. Web frontend

* Pure HTML + one small CSS file (system font stack, no web fonts, no JS
  framework). At most ~10 KB of vanilla JS for the photo lightbox and
  "copy link" — everything else works without JS.
* Pages: home (upcoming events across groups), group page (description,
  upcoming/past events, member *count*, opted-in member handles, albums),
  event page (details, map link, RSVP link → API/CLI instructions, feedback),
  album/photo viewer, report form (POSTs to API from the browser with a CSRF
  token; the only interactive page — it is a static page calling the API), 404.
* **Dates are rendered in the event's own timezone and labeled as such**
  (`Thu 19 Feb 2026, 19:00 CET`). A 300-byte inline script additionally
  shows the visitor's local time next to it; a `<time datetime>` element
  carries the UTC value so agents, screen readers and calendar clients do not
  need the script. No timezone information is ever guessed server-side.
* Machine surfaces: `sitemap.xml`, `robots.txt`, `feed.xml`, `.ics` per
  group/site, JSON-LD `schema.org/Event` on event pages (SEO without JS),
  `llms.txt` pointing at public API docs.
* Theming: organizer picks a theme id (`default`, `dark`, `terminal`,
  `high-contrast`) and may set three CSS custom properties (accent, accent
  text, logo). Values are validated (`#rgb`/`#rrggbb` or a named palette
  token only) and rendered into a `<style>` block with `html/template`
  escaping. No arbitrary CSS, no remote assets. Paid tier adds a logo and
  custom domain.
* Accessibility: semantic landmarks, ≥ 4.5:1 contrast in all themes, keyboard
  navigable, no motion unless prefers-reduced-motion allows it.

URLs are stable and human-readable:

```
https://mightygoto.com/leipzig-gophers
https://mightygoto.com/leipzig-gophers/2026-02-meetup
https://mightygoto.com/leipzig-gophers/photos/2026-02-meetup
```

Old slugs 301 to new ones via `slug_history`.

---

## 9. Data and storage

### 9.1 Database: SQLite (decision)

* Single writer, WAL mode, `busy_timeout=5000`, `synchronous=NORMAL`,
  `foreign_keys=ON`. One process owns the file; the API *is* the only writer.
* Rationale: the workload is read-heavy, write-light (a few hundred writes
  per day at realistic scale), single-region, one binary, no managed DB bill,
  trivial local development and testing. Postgres would add ~15–25 EUR/month
  and an ops surface for no v1 benefit.
* Portability guard: all SQL through `database/sql` with `?` placeholders and
  no SQLite-specific features beyond `RETURNING`/UPSERT (supported by both),
  so a Postgres move is a driver + migration change. Migration path and
  trigger conditions are documented in §15 (Risks).
* Backups: `litestream` sidecar replicating WAL to object storage
  continuously (RPO seconds, RTO < 5 min). Nightly `VACUUM INTO` snapshot
  kept 30 days. Restore is tested quarterly by a scripted drill.
* Size expectation: 10k events + 100k RSVPs + feedback ≈ tens of MB. Checked
  into CI as a load fixture.

### 9.2 Object storage

* S3-compatible bucket behind a CDN (see §12). Two key spaces:
  `site/` (rendered HTML, public, CDN-cached) and `media/` (photos, private
  bucket, CDN in front of signed or public-by-slug paths — decision:
  public-but-unguessable album slugs; a `visibility=members` album uses
  signed URLs with 1 h TTL, generated per gallery page render).
* Uploads never pass through the API: presigned PUT with enforced
  `content-type`, `content-length-range` (≤ 25 MB), and a server-generated
  key. Post-upload validation (magic bytes, decode, dimension limits,
  decompression-bomb guard) runs in the worker before `active`.

### 9.3 Email

* Provider with EU region and per-message API (Postmark or Resend), SMTP is
  fallback. Sender: `noreply@mightygoto.com`, with `List-Unsubscribe`
  (one-click, RFC 8058) on announcement mail.
* Transport is **transactional only**; there is no bulk marketing mailer.
  Announcements are sent as transactional notifications to members who
  explicitly joined — that framing, plus one-click unsubscribe, keeps us on
  the right side of consent rules.
* Templates: Go `html/template` + `text/template` pairs, compiled into the
  binary, previewable via `mty admin mail preview <template>`.
* Deliverability: SPF, DKIM, DMARC `p=quarantine`, subdomain separation
  (`mail.mightygoto.com`), bounce/complaint webhooks → hard bounce marks the
  address undeliverable and stops sending, complaint auto-unsubscribes.

---

## 10. Security and privacy

### 10.1 Threats and mitigations (v1)

| Threat | Mitigation |
| --- | --- |
| Account takeover via OTP guessing | 6 digits, 10 min TTL, 5 attempts, rate limits, single use, hashed at rest |
| Session theft | 24 h absolute lifetime, `HttpOnly`/`Secure`/`SameSite=Lax`, hash at rest, revocable, no token in URLs |
| Stored XSS via markdown | goldmark with `WithUnsafe` **off**; sanitized subset; rendered with `html/template`; no HTML in feedback at all |
| CSRF | SameSite + double-submit header on cookie auth |
| Scraping / enumeration | `202` on code request, no email exposure in API, rate limits, member lists show handles only |
| Spam feedback / review bombing | feedback requires `going` RSVP, one per user/event, organizer hide + report queue, per-IP signup throttle |
| Malicious uploads | presigned direct upload, content-type/size enforcement, re-encode, EXIF strip, private bucket, no SVG (or re-render to PNG) |
| SSRF via online links | URLs are stored and rendered as links only; previews fetch nothing in v1 |
| Agent-driven bulk damage | token scopes, idempotency, rate limits, audit log, `--dry-run`; destructive ops require `--force` and are audited |
| SQL injection | parameterized queries only, `sqlc`-style generated access layer |
| Dependency/supply chain | minimal deps, `go.sum` pinning, `govulncheck` in CI, reproducible builds, signed releases (cosign) |
| Backup leak | bucket encrypted at rest, litestream credentials scoped to one prefix, restore drill re-checks |

### 10.2 Privacy (GDPR)

* Data minimization: email, display name, handle, optional bio/avatar.
  No analytics cookies, no third-party JS, no tracking pixels, no ad SDKs.
  Server logs: no full IP retention beyond 7 days (hashed for abuse limit
  windows), no request bodies.
* Legal bases: contract (account, event operation), legitimate interest
  (abuse prevention, security logs), consent (optional notification of new
  events? — decision: joining a group *is* the consent, stated at join time,
  revocable via unsubscribe).
* Data subject rights as product features:
  * `mty me export` / web form → machine-readable JSON of all own data,
  * `DELETE /me` → immediate PII removal, credentials revoked, memberships
    ended; feedback becomes `user=deleted` (pseudonymous row kept, since it is
    a public signal); photos uploaded by the user remain on the event unless
    a takedown is requested (organizers own event content and are told to
    credit photographers), and avatar/bio are wiped.
  * Deletion is documented with a table of what is kept and why.
* Processors: email provider (EU region), object storage (EU region), CDN
  (Cloudflare — data processing addendum), all listed in `/privacy` with
  a Data Processing Agreement link. No data leaves the EU except CDN edge
  meta (documented; Cloudflare EU data boundary setting enabled).
* Cookies: one session cookie. No consent banner needed because no
  non-essential cookies are set; this is stated on the site.

---

## 11. Operations

### 11.1 Deployment topology

* **Origin**: one small VM (Hetzner CX22-class, 2 vCPU/4 GB) running:
  * `mtyd` — API + renderer + outbox worker + mailer worker (single Go
    binary, goroutines, no external queue),
  * `litestream` (replicating the DB),
  * Caddy (TLS termination, reverse proxy, `api.mightygoto.com` only).
* **Public site**: `mightygoto.com` is a CDN hostname pointing at the object
  bucket. It has no origin server and no dynamic code path.
* **API**: `api.mightygoto.com` → Caddy → `mtyd`. Rate limiting at the edge
  as a coarse first layer, precise limits in the app.
* Alternative considered and rejected for v1: serverless (Cloud Run /
  Lambda) — cold starts, SQLite unusable, per-request cost, two runtimes.
  A single binary on one VM is cheaper at our scale and simpler to reason
  about. It also makes "run it yourself for your community" a real option,
  which is on-brand.

### 11.2 Configuration

Single `config.toml` + env overrides (12-factor): DB path, storage endpoint
+ credentials, mail API key, base URLs, session/OTP secrets, admin emails,
rate-limit knobs. Secrets from the environment only, never in the file;
`mtyd --check-config` validates and exits.

### 11.3 Observability

* Structured `slog` JSON logs with request id, user id, route, status,
  duration. No bodies, no emails in logs (ids only).
* `/metrics` (Prometheus, internal listener): request latency histogram,
  outbox lag, render failures, mail bounces, DB size, feed sizes.
* Uptime checks: external ping on `/healthz` (API) and on the CDN URL (site),
  alerting to email + one chat webhook.
* Alerts: render failure streak, outbox lag > 5 min, mail bounce rate > 2 %,
  HTTP 5xx > 0.5 %, disk > 80 %, litestream lag > 60 s.
* Tracing: `net/http/httptrace` span via OpenTelemetry behind a build tag;
  not enabled in production until there is a real need.

### 11.4 Testing strategy

Unit tests per package; `httptest` golden tests for handlers and rendered
pages (golden files = the static export, so templates and site output cannot
drift); end-to-end CLI tests against an in-process API with a temp DB and a
fake mailer; `go test -race`; fuzz tests for the markdown/tokenizers and ICS
output; load test with 100k RSVPs to validate p95; restore drill script.

### 11.5 Cost model (monthly, steady state, free tier)

| Item | Spec | Cost |
| --- | --- | --- |
| VM | 2 vCPU / 4 GB, EU | ~4–6 EUR |
| Object storage | 50 GB photos + site | ~1–2 EUR |
| CDN / DNS | Cloudflare free | 0 |
| Email | ~5k transactional mails | 0–15 EUR |
| Backups | litestream to same bucket | included |
| Monitoring | healthchecks.io + Grafana Cloud free | 0 |
| Domain | .com | ~1 EUR |
| **Total** | | **~10–25 EUR/month** |

Scaling drivers: photo storage (linear, ~0.02 EUR/GB), outbound CDN traffic
(free on the chosen providers until very large), and VM size if write
concurrency grows. At 1 TB photos the bill is ~25–30 EUR — still covered by a
handful of paid groups. Cost is designed to be flat, not per-user, so the
free tier stays free.

### 11.6 Paid tier (post-v1, out of scope)

**Not implemented in v1.** The design keeps two cheap seams so it can be added
without refactoring: (a) a `can(group, feature)` call site in the authorization
layer, backed by a constant `free` plan in v1; (b) `group_plan` arrives as an
additive migration. No billing code, no Stripe dependency, no plan checks in
handlers, no paid features in the UI until the core is proven.

For the record, the intended split once it exists — the free tier remains the
whole product for community meetups:

Free forever: unlimited events, members, RSVPs, feedback, 5 GB photos/group,
themes, `.ics`, API access.

Pro (per group, ~10–20 EUR/month, or annual): custom domain, logo/branding
beyond tokens, higher photo quota, private events + attendee approval,
CSV/JSON attendee export, waitlist + capacity, calendar integrations,
webhooks, and the business feature the brief calls out: **venue booking for
seminars/workshops** (integrations with a venue partner, invoicing, VAT
handling via Stripe). Booking is deliberately out of v1 because it is the
only part that needs contracts with venues; the design keeps it as a
module that consumes the same `Event` entity.

When it is built, billing would be Stripe Checkout + webhook, with
`group_plan.valid_until` as the source of truth, a 7-day grace period, and
downgrades that never delete data (over-quota groups become read-only for
uploads).

---

## 12. Alternatives considered

| Decision | Chosen | Alternatives | Why |
| --- | --- | --- | --- |
| Web tier | Static render to CDN | SSR (Go templates on request) | Cost, attack surface, speed; write volume is tiny |
| Static rendering trigger | Outbox-driven incremental render | Full site rebuild; on-demand ISR | Full rebuild is O(n) and slow; on-demand ISR needs a server in the read path |
| DB | SQLite + WAL + litestream | Postgres (managed) | Cost/ops; workload is single-writer; migration path kept open |
| Auth | Email OTP | Passwords; OAuth | No password store to leak, no reset flow, no third-party dependency; OAuth can be added as an extra sign-in method |
| Notifications | Transactional email only | Also push/webhooks/chat | Lowest common denominator, no app installs; webhooks are a Pro feature |
| Identity for display | handle + display name | email-as-name | Privacy; organizers do not need emails |
| Feedback control | Hide + audit + appeal | Organizer delete/edit | Keeps the signal honest, which is the point of feedback |
| Client | Go CLI single binary | Web app for organizers | Agent-first brief; one language, cross-platform, scriptable |
| Queue | DB outbox table | Redis/NATS/SQS | One less service, transactional enqueue with the data change |

---

## 13. Risks and resolved decisions

### Risks

| Risk | Impact | Mitigation |
| --- | --- | --- |
| Email is the only credential — provider outage blocks login | High | Two providers behind a `Mailer` interface, queued retries, documented failover switch |
| Static render lag / CDN purge delays make edits look broken | Medium | Render target < 10 s, index refresh 15 min, purge retries, `Cache-Control: stale-while-revalidate` |
| SQLite single-writer becomes a bottleneck or corrupts | Medium | WAL, short transactions, single owner process, litestream, restore drills, documented Postgres migration trigger (sustained write lock waits > 50 ms p95 or need for HA) |
| Moderation load from feedback abuse | Medium | RSVP-gated feedback, rate limits, organizer hiding, report queue with admin digest |
| Photo storage cost growth | Medium | Per-group quota, WebP variants, 1920 px max, optional cold tier after 1 year |
| Timezone/DST bugs in event times | Medium | Store UTC + IANA tz, render in event tz, table-driven DST tests around transitions |
| GDPR complaint over retained pseudonymous feedback | Low–Medium | Explicit retention policy in privacy page, tombstone rendering, documented basis |
| Litestream/vendor lock-in of static output | Low | `mty site export` produces plain HTML for self-hosting |
| Agent misuse (bulk edits, accidental mass mail) | Medium | Announcement throttling, dry-run, scopes, audit, mass-mail circuit breaker (> 500 recipients/hour needs `--confirm-bulk`) |

### Resolved decisions (review round 1, 2026-01)

All eight questions from the first draft are answered. The answers are now
normative and reflected throughout this document; the plan implements them.

| # | Question | Decision |
| --- | --- | --- |
| 1 | CLI name / entity naming | `mty` confirmed (name free; nothing in `apt-cache`). Entity stays `group` in code and API; "meetup" is a UI synonym only. |
| 2 | RSVP vs. membership | **RSVP without membership.** After an RSVP the CLI/API suggests joining the group to get notified; announcements go to members only. |
| 3 | Public member lists | **Private by default** (`listed=false`). Member *count* is public; handles only for members who opt in. |
| 4 | Feedback gating | Feedback is allowed only for users with a `going` RSVP on that event. Actual attendance is **not** tracked, so the RSVP is the only gate. |
| 5 | Account deletion | **Keep a pseudonym.** Feedback and photo attribution survive deletion attached to an opaque deleted-user id; no PII remains. |
| 6 | Public API | **v1 is a public, supported contract.** Any substantial change requires a v2 (see §6.1). |
| 7 | Paid tier | **Post-v1.** Core functionality first; billing, entitlements, custom domains and venue booking are out of scope for this cycle. |
| 8 | Geography / timezones | **Worldwide events, no EU-only restriction** (hosting stays in one EU region). Event times are always stored with an explicit IANA timezone; the creating user's own timezone is only the *default*, and pages label the timezone visibly. |

## 14. Implementation plan

The milestone sketch in the previous draft has been promoted to a detailed
plan with tasks, acceptance criteria, file layout and a traceability matrix:

> **[PLAN.md](./PLAN.md)** — milestones M0–M7, ~30 person-days, no paid tier.

The design document stays the source of truth for *what* is built; the plan
owns *in which order, by whom, and how it is verified*.

---

## 15. Decision log (short form)

* **DES-001**: Static read path, API write path, separate hostnames.
* **DES-002**: SQLite + litestream as the datastore for v1.
* **DES-003**: Email OTP only; no passwords.
* **DES-004**: Email is the only required PII; handle + display name for
  public identity.
* **DES-005**: DB outbox instead of an external queue.
* **DES-006**: Organizers can hide feedback but never edit it; all
  moderation is audited and visible.
* **DES-007**: CLI is the primary client and must be fully agent-operable
  (`--json`, non-interactive, stable exit codes, `--dry-run`).
* **DES-008**: Presigned direct uploads; the API never proxies photo bytes.
* **DES-009**: One VM, one binary, one region (EU hosting; events worldwide).
* **DES-010**: The paid tier gates features, never data; downgrades are
  non-destructive. *Deferred to post-v1; v1 ships free-only with the
  entitlement call site in place.*
* **DES-011**: RSVP is independent of membership; joining is an explicit,
  separate action.
* **DES-012**: Membership is private by default; member counts are public.
* **DES-013**: Every event carries an explicit IANA timezone; the user's
  timezone is only a default and is always labeled in the UI.
* **DES-014**: Account deletion keeps a pseudonym, never PII.
