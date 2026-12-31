# mightygoto — Implementation Plan (v1)

Status: draft for review · Derived from: [DESIGN.md](./DESIGN.md) (v0.2, all §13
questions resolved) · Scope: free tier only, no billing

---

## 0. How to read this

The design answers *what* mightygoto is. This plan answers *in what order it
gets built, what each increment contains, and how each one is proven*.

* Every milestone is **deployable** and leaves production coherent.
* Every task has an ID (`M2-T4`), an estimate in hours, and an acceptance
  criterion that is testable by a script or a human in under 5 minutes.
* `Definition of Done` is identical for every task (§9) — it is not repeated.
* The **traceability matrix** (§10) maps every design decision and design
  section to the tasks that implement it; nothing in the design is unowned.

Assumptions (correct me before implementation starts, they change the plan):

| # | Assumption |
| --- | --- |
| A1 | New repository `github.com/golang-leipzig/mightygoto` (monorepo: server + CLI), not a subdirectory of this Hugo site repo. This repo keeps the static site `static/2026/`. |
| A2 | Go 1.24+ is available in CI and on the target; pure-Go SQLite driver (`modernc.org/sqlite`) so `CGO_ENABLED=0` still holds. |
| A3 | One developer plus agent assistance; estimates are uninterrupted focus time. |
| A4 | Hosting: one Hetzner-class VM (or equivalent) in the EU, S3-compatible bucket, Cloudflare in front. Accounts/DNS are available at M0, not discovered at launch. |
| A5 | Email provider account (Postmark or Resend) with an EU region, and the ability to set SPF/DKIM/DMARC for the sending subdomain. |
| A6 | v1 ships free-only. The `can(group, feature)` call site exists but always returns the free plan (DES-010). |
| A7 | Legal text (Impressum, privacy policy) gets a human/legal review before launch; the plan only produces the pages and the data-inventory they must reflect. |

Effort: **30 person-days** of implementation + **20 % buffer** (~36 d), plus
review/iteration time. Calendar plan in §8.

---

## 1. Repository layout

```
mightygoto/
├── go.mod                      module github.com/golang-leipzig/mightygoto
├── Makefile                    build, test, lint, cover, run, dev, release
├── README.md  AGENTS.md  CHANGELOG.md  LICENSE
├── cmd/
│   ├── mtyd/main.go            server: API + renderer + workers
│   └── mty/main.go             CLI
│       └── commands/           one file per command group
├── internal/
│   ├── config/                 file+env config, validation, --check-config
│   ├── db/                     open, migrations (embed), tx helpers
│   │   └── migrations/         0001_init.sql … (forward-only)
│   ├── model/                  types, validation, invariants
│   ├── auth/                   otp, session, token, middleware, csrf
│   ├── groups/ events/ rsvp/ feedback/ photos/ reports/ members/
│   │                           service.go (rules) + handlers.go (HTTP)
│   ├── render/                 renderer, views, ics, feed, jsonld
│   ├── mail/                   mailer interface, postmark.go, smtp.go, tmpl/
│   ├── outbox/                 durable jobs: claim, retry, workers
│   ├── storage/                s3.go (put/presign/delete), fs.go (dev)
│   ├── ratelimit/              in-process token buckets + headers
│   ├── audit/ slug/ timex/ version/
│   ├── httpapi/                router, problem+json, pagination, openapi.yaml
│   └── client/                 typed API client used by the CLI only
├── web/
│   ├── templates/              base, index, group, event, album, 404
│   └── static/                 style.css, app.js, favicon, robots.txt
├── deploy/                     mtyd.service, Caddyfile, litestream.yml, env.example
├── scripts/                    seed.go, restore-drill.sh, smoke.sh
└── testdata/                   golden HTML, ics, image fixtures
```

Rationale for the split: `internal/*` is one package per bounded concern with
a `service.go` that owns rules and a `handlers.go` that owns HTTP. Handlers
never touch SQL. Services never touch `http.ResponseWriter`.

Dependencies (deliberately few, all justified):

| Dependency | Why |
| --- | --- |
| `modernc.org/sqlite` | pure-Go SQLite, keeps `CGO_ENABLED=0` builds |
| `github.com/spf13/cobra` | CLI tree, `help --json`, shell completion |
| `github.com/yuin/goldmark` | markdown without raw HTML (`WithUnsafe` off) |
| `github.com/oklog/ulid/v2` | sortable IDs |
| `aws-sdk-go-v2/service/s3` (+`presign`) | presigned PUT and object lifecycle; writing SigV4 by hand is not worth the risk |
| `github.com/gen2brain/webp` | pure-Go WebP encode (wazero); **gated**: if it fails the binary-size/perf gate in M6, ship JPEG-only and keep the seam |

Everything else is stdlib (`net/http` method patterns, `html/template`,
`log/slog`, `crypto/*`, `image/*`).

---

## 2. Milestones at a glance

| Milestone | Theme | Days | Ships |
| --- | --- | --- | --- |
| M0 | Skeleton, config, DB, CI, deploy files | 2 | Empty but deployable service + CLI |
| M1 | Identity (OTP, sessions, tokens, `me`) | 3 | Real login, no domain features yet |
| M2 | Groups, membership, events, audit | 4 | Full organizer lifecycle via CLI |
| M3 | Static site + renderer + feeds | 5 | Public read-only site on CDN |
| M4 | Join/leave, announcements, deliverability | 3 | Members get event mail |
| M5 | RSVP, feedback, moderation reports | 4 | Engagement loop complete |
| M6 | Photos, albums, quotas | 4 | Event galleries |
| M7 | Hardening, privacy, load, launch | 5 | Production launch |
| | **Total** | **30** | |

Ordering rationale: identity before everything (every write is owned), groups
and events before rendering (renderer needs content and must not be built
against mock data), rendering before mail (the announcement links point at
real pages), RSVP before feedback (feedback is gated on a `going` RSVP),
photos last because nothing depends on them and they carry the most
operational risk.

---

## 3. M0 — Skeleton, configuration, database, CI (2 d)

**Goal:** a repository where `make test` is green, `mtyd` starts, `mty` talks
to it, and a migration runs — nothing domain-specific yet.

| ID | Task | h |
| --- | --- | --- |
| M0-T1 | Repo init: `go.mod`, `LICENSE`, `Makefile` (`build`, `test`, `test-race`, `vet`, `cover`, `run`, `dev`, `release`), `.golangci.yml` (or `staticcheck`), `.gitignore` | 2 |
| M0-T2 | `internal/config`: TOML file + env overrides, defaults, validation, `mtyd --check-config`, secret redaction in logs | 3 |
| M0-T3 | `internal/db`: open with WAL/pragmas, embedded migration runner (`schema_migrations`, forward-only, advisory lock via `BEGIN IMMEDIATE`), `0001_init.sql` with `users`, `login_codes`, `sessions`, `api_tokens`, `audit_log` | 4 |
| M0-T4 | `internal/httpapi`: router with `GET /api/v1/...` method patterns, request id, structured logging middleware, `problem+json` helper, `GET /healthz`, `GET /readyz`, internal `:9090/metrics` | 4 |
| M0-T5 | CLI skeleton: cobra root, global `--json`, `--api`, `--token`, `--dry-run`, exit-code mapping, `mty version`, `mty doctor`; `internal/client` with request/response envelope | 4 |
| M0-T6 | CI (GitHub Actions): vet, `test -race`, `govulncheck`, golden-diff step (no-op until M3), build matrix (linux amd64/arm64, darwin amd64/arm64, windows amd64), coverage upload | 3 |
| M0-T7 | `deploy/`: systemd unit, Caddyfile (api host, TLS, HSTS), `litestream.yml`, `env.example`, `scripts/smoke.sh` (healthz + CLI version) | 2 |

**Acceptance**
* `make test` and `make test-race` pass; CI green on all five targets.
* `./mtyd --config deploy/env.example --check-config` exits 0 and prints a
  redacted config.
* Starting `mtyd` on an empty DB applies `0001_init.sql`; restarting is a
  no-op; a deliberately broken migration leaves the DB unchanged.
* `mty --api http://localhost:8080 doctor` reports API reachable, token
  absent, config path in use.

**Risks:** migration runner edge cases (partial apply). Mitigation: run each
migration in a transaction; test the failure path in `0001` (a task, not a
comment).

---

## 4. M1 — Identity (3 d)

**Goal:** a human or an agent can obtain a session/token and read its own
profile. Everything else is built on this.

| ID | Task | h |
| --- | --- | --- |
| M1-T1 | `POST /auth/request-code`: normalization (trim, lowercase, IDNA), HMAC-SHA256 code hash with server secret, 10 min TTL, 5 attempts, single use, `202` always; per-email (3/h) and per-IP (20/h) limits | 5 |
| M1-T2 | `internal/mail`: `Mailer` interface, `PostmarkMailer` (HTTP API), `ConsoleMailer` (dev), `SMTPMailer` fallback; code email templates (text + html), golden previews | 4 |
| M1-T3 | `POST /auth/verify`: constant-time compare, session creation (opaque token, SHA-256 at rest, 24 h absolute), cookie `HttpOnly/Secure/SameSite=Lax`, `DELETE /auth/session`, session middleware, CSRF double-submit for cookie auth | 6 |
| M1-T4 | API tokens: `POST/GET/DELETE /me/tokens`, scopes, 8-char prefix stored plain, `last_used_at`, bearer auth middleware, scope enforcement (default-deny) | 4 |
| M1-T5 | `GET/PATCH /me`: `handle` (3–32, `[a-z0-9_-]`, reserved list: `admin`, `api`, `www`, `mty`, `me`, `new`, `login`, …), `display_name`, `timezone` (IANA validated via `time.LoadLocation`), `bio`; uniqueness errors with stable codes | 4 |
| M1-T6 | `mty login` (email → code → store token in `$XDG_CONFIG_HOME/mty/config.toml`, mode 0600; never in argv), `logout`, `whoami`, `token create/list/revoke`, `me set --tz` | 4 |
| M1-T7 | Tests: full OTP round trip with fake mailer, replay, expiry, attempt lockout, rate-limit window; SQL assertion that no plaintext code/token exists in the DB; cookie flag assertions | 5 |

**Acceptance**
* `mty login` on a clean machine produces a config file with 0600 and a
  working token; `mty whoami --json` returns the user.
* Requesting a code for an existing email and a new email returns identical
  status/body/timing shape (no enumeration).
* After 5 wrong codes the code is invalidated; the 6th attempt fails even with
  the correct code.
* A token without `groups:write` gets `403` with `code: insufficient_scope`.

**Decisions baked in:** no device flow (a `mty login` that reads the code from
email is enough for humans and agents); no passwords; no OAuth.

---

## 5. M2 — Groups, membership, events (4 d)

**Goal:** the complete organizer workflow exists and is fully audited.

| ID | Task | h |
| --- | --- | --- |
| M2-T1 | `groups` table + service: create/update/delete, slug generation (`slugify` + collision suffix), `visibility` (`public`/`unlisted`), `timezone`, `theme`, `logo` placeholder; `DELETE` = soft delete with 30-day grace | 5 |
| M2-T2 | `memberships`: join/leave (idempotent), roles `owner/organizer/member`, `listed` (default **false**), `notify`; authorization helper `can(actor, action, group)` with an explicit action table; tests for the full role/action matrix | 6 |
| M2-T3 | Invites: `POST/GET /groups/{g}/invites` (email, role, single-use token, 14 d), accept endpoint, co-organizer promotion; no invite needed for `member` | 4 |
| M2-T4 | `events`: CRUD, validation (end > start, `mode` requires venue/url, description limits), tz parsing, `draft → published → cancelled` state machine, `published_at`, cancel reason | 6 |
| M2-T5 | `slug_history` + 301 resolution middleware (`/g/old` → `/g/new`); per-group event slug uniqueness; 409 on conflicting slug with a suggested alternative | 3 |
| M2-T6 | `audit_log`: append on every mutation (actor user/agent/admin, action, target, JSON diff of changed fields), sorted reads for organizers | 4 |
| M2-T7 | Idempotency: table + middleware, `Idempotency-Key` replayed for 24 h, same key + different body = `409` | 4 |
| M2-T8 | CLI: `group create/list/show/update/delete/join/leave/members/invite`, `event create/list/show/update/publish/cancel/delete`; `--json` on all, `--dry-run` on mutations | 6 |
| M2-T9 | Tests: state machine table tests, DST boundary tests (`Europe/Berlin` spring/fall, `Australia/Lord_Howe` 30-min shift), authz matrix, slug-collision and redirect tests, audit-diff tests | 8 |

**Acceptance**
* A scripted CLI session creates a group, invites a co-organizer, creates and
  publishes an event, renames the group slug, and the old URL resolves 301.
* Every mutation in that session produced exactly one audit row with the
  acting user id and a diff of changed keys.
* Replaying a `POST` with the same `Idempotency-Key` returns the identical
  body and does not create a second row.
* A `member` (not organizer) receives `403` on `PATCH /groups/{g}` and
  `POST /events`, and the error body lists the required scope.

---

## 6. M3 — Static site, renderer, feeds (5 d)

**Goal:** `mightygoto.com` serves real, correct, cacheable HTML generated by
the same binary, with < 10 s write-to-live lag.

| ID | Task | h |
| --- | --- | --- |
| M3-T1 | Templates: `base`, `index`, `group`, `event`, `album`, `404`; CSS design tokens + four themes; no web fonts; `<time datetime>` with UTC; tiny JS for local-time display and lightbox | 8 |
| M3-T2 | Path model: `pathFor(entity)` for every public object (group, event, album, index, feeds, sitemap); used both by the renderer and the purge list — single source of truth | 4 |
| M3-T3 | Renderer: load entity graph, execute templates from embedded FS, produce `[]byte` + content type per path; `site export` reuses it verbatim | 6 |
| M3-T4 | Outbox worker: `SELECT … LIMIT n` claim with `run_after`, attempt/backoff, dead-letter at 5, one goroutine pool; enqueue helpers inside the same transaction as the mutation | 6 |
| M3-T5 | `internal/storage`: `Put/Delete/Purge` for S3 + Cloudflare cache purge (path list, coalesced per 5 s window, max 30/batch); filesystem driver for dev | 5 |
| M3-T6 | Feeds and machine surfaces: per-group and site `.ics` (UTC `DTSTART`, `VTIMEZONE` for display tz, `UID = event id @mightygoto.com`), `feed.xml`, `sitemap.xml`, `robots.txt`, JSON-LD `schema.org/Event`, `llms.txt` | 6 |
| M3-T7 | Freshness ticker: regenerate index/upcoming/group "upcoming" views every 15 min; skip unchanged bytes (hash compare) to avoid purge churn | 3 |
| M3-T8 | Tests: golden HTML per page type, golden `.ics` (byte-exact), render idempotence (second render = identical bytes), purge coalescing, dead-letter behaviour | 7 |
| M3-T9 | `scripts/seed.go` + `make dev`: generates a demo group with 4 events and a photo-free album; renders to `./out` and serves it locally | 3 |

**Acceptance**
* `make dev` produces `./out` with the full site and `python3 -m http.server`
  serves it correctly (relative links, no 404s).
* Publishing an event in staging makes the page live in < 10 s; the diff on
  the CDN is exactly the expected path set.
* `.ics` imports into Google Calendar and Apple Calendar with the right local
  times across a DST boundary.
* `mty site export --to ./out2` produces byte-identical output to the CDN
  content for the same DB state (excluding timestamps that are excluded by
  design).
* Golden files are the deployed bytes: a template change that alters output
  fails CI until the golden is reviewed.

**Known trap:** CDN purge is eventually consistent. The plan relies on
`Cache-Control` on the object (`public, max-age=0, s-maxage=3600,
stale-while-revalidate=86400`) plus explicit purge; a stale page for a few
seconds is acceptable, a *wrong* page that never updates is not — hence the
purge retry with jitter and the render-lag alert.

---

## 7. M4–M7

### M4 — Join, announcements, deliverability (3 d)

| ID | Task | h |
| --- | --- | --- |
| M4-T1 | Join/leave endpoints wired to the member list, count, and `notify`; joining with `listed=false` keeps the handle off the site | 3 |
| M4-T2 | Announcement mail on publish: fan-out into `outbox` rows, 100 per batch, 1 req/s, per-member dedupe by (event, member, kind); `List-Unsubscribe` + `List-Unsubscribe-Post` (RFC 8058) | 6 |
| M4-T3 | One-click unsubscribe without login: HMAC-signed per-membership token, landing page on the API host that calls `POST /unsubscribe` and renders a confirmation | 4 |
| M4-T4 | Changed-event mail: only on `starts_at`/`venue`/`online_url` change, throttled to 1 per event per 12 h, never on description-only edits | 3 |
| M4-T5 | Bounce/complaint webhook → `mail_suppressions`; suppression checked before every send; hard bounce marks the address undeliverable | 4 |
| M4-T6 | Bulk circuit breaker: > 500 recipients in an hour requires `--confirm-bulk`, and a second, independent cap on total sends/hour | 2 |
| M4-T7 | Tests with a fake clock: dedupe, 12 h throttle window, suppression short-circuit, unsubscribe token tampering | 4 |

**Acceptance:** a 50-member group receives exactly one announcement; a second
publish-time edit within 12 h sends none; an unsubscribed member is never
mailed again; a tampered unsubscribe token is rejected with a stable code.

### M5 — RSVP, feedback, reports (4 d)

| ID | Task | h |
| --- | --- | --- |
| M5-T1 | `PUT /events/{e}/rsvp` (`going`/`not_going`), idempotent, counts, `suggest_join` in the response; no membership side effect (DES-011) | 3 |
| M5-T2 | `GET` organizer attendee list (paginated), public count only | 2 |
| M5-T3 | Feedback: create/update/delete, gated on a `going` RSVP existing before `ends_at`, one row per (event, user), score 1–5 and/or text ≤ 2000, plain-text rendering only | 5 |
| M5-T4 | Organizer reply (one per feedback) and hide/unhide with reason; hide rate-limited (≤ 5 per group per month) and audit-logged; tombstone rendering with appeal link | 5 |
| M5-T5 | Reports: `POST /reports`, organizer queue, admin resolution, notification digest to admin emails; no silent deletion anywhere | 4 |
| M5-T6 | Admin CLI: `mty admin reports list`/`resolve`, `mty admin feedback force-remove --reason` (audited, requires `admin` scope) | 3 |
| M5-T7 | Tests: gating matrix (no RSVP / `not_going` / `going` / RSVP after event end), hide visibility on page and API, report lifecycle, tombstone bytes | 5 |

**Acceptance:** a non-RSVP user gets `403 feedback_requires_rsvp`; a hidden
feedback renders as a tombstone with the reason and appeal link; `score`
aggregates shown publicly exclude hidden rows; every hide/unhide appears in
the audit log with the acting organizer.

### M6 — Photos and albums (4 d)

| ID | Task | h |
| --- | --- | --- |
| M6-T1 | Albums: CRUD, `visibility` (`public`/`members`), per-event or per-group, slugs, render integration | 3 |
| M6-T2 | Upload flow: `POST /albums/{a}/photos` → presigned PUT (15 min, exact key, `content-length-range` ≤ 25 MB, `content-type` pinned) → `POST .../complete` verifies object exists, size and magic bytes | 5 |
| M6-T3 | Processing worker: decode JPEG/PNG/WebP (GIF → first frame), EXIF orientation, resize to 320/960/1920 (never upscale), strip all metadata, encode JPEG q82 (+ WebP if the dep passes the gate), write variants, capture dimensions for `width/height` | 7 |
| M6-T4 | Quota: 5 GB per group, usage counter maintained on write/delete, quota check before presign with `409 quota_exceeded` and current usage | 3 |
| M6-T5 | Gallery rendering: `<img srcset>` with correct `sizes`, lazy loading, lightbox JS, members-only albums use 1 h signed URLs generated at render time | 5 |
| M6-T6 | Delete flow: `status=removed`, CDN purge, object deletion job after 30 days; hard-delete sweep registered in the outbox | 3 |
| M6-T7 | Tests: fixtures for huge-but-valid (20 MP), decompression bomb (PNG zip-bomb), corrupted file, EXIF-bearing file (assert no EXIF in output via a byte scan), variant dimension snapshots | 5 |
| M6-T8 | CLI: `album create/list/show/delete`, `photo add` (parallel uploads, `--caption`), `photo list/delete` | 4 |

**Acceptance:** `mty photo add album ./fixtures/*.jpg` uploads 10 files
directly to the bucket (API request size stays < 2 KB per file), the event
page shows the gallery within 30 s, and no output image contains EXIF,
GPS, or a maker note.

### M7 — Hardening, privacy, load, launch (5 d)

| ID | Task | h |
| --- | --- | --- |
| M7-T1 | Rate limiting on all mutating routes: token buckets per token/IP, `RateLimit-*` headers, `429` + `Retry-After`, documented limits; test each limiter | 5 |
| M7-T2 | Security pass: CSP (`default-src 'self'`, no inline script except the hashed tiny ones), HSTS, `X-Content-Type-Options`, referrer policy, URL validation (scheme allowlist `https`), upload re-check, `govulncheck` clean, dependency review | 5 |
| M7-T3 | Privacy: `/privacy`, `/imprint` in the static site, data inventory table, cookie note (one cookie, no banner); `POST /me/export` (async, presigned zip), `DELETE /me` with pseudonymization, deleted-user rendering (`@deleted-<id>`), and the "what we keep and why" table | 6 |
| M7-T4 | Load test: seed 10k events / 100k RSVPs / 20k feedback; measure p95 on read endpoints (< 200 ms), publish path (< 300 ms), outbox drain under 500 events burst; fix what is slow (indexes, N+1 in renderer) | 6 |
| M7-T5 | Backup/restore drill: `scripts/restore-drill.sh` restores the latest litestream snapshot into a scratch DB, runs `go test ./internal/...` against it, prints row counts; runbook documents RTO | 4 |
| M7-T6 | Docs: `AGENTS.md` (command tree, exit codes, recipes), `openapi.yaml` + a route-coverage test that fails if a registered route is undocumented or an undocumented one responds, `mty help --json` golden test, README quickstart, `CHANGELOG.md` | 6 |
| M7-T7 | Production bring-up: DNS, TLS, bucket, CDN, DKIM/SPF/DMARC, litestream, systemd, alerts (render failures, outbox lag, 5xx, disk, bounce rate), external uptime checks, log retention (7 d) | 6 |
| M7-T8 | Launch checklist sign-off (see §11) with a recorded dry run on the real host | 2 |

**Acceptance:** the launch checklist (§11) is fully checked, the restore
drill has a recorded output, p95 targets are met on the seeded dataset, and
`mty help --json` + `openapi.yaml` match the running binary.

---

## 8. Schedule

| Week | Work | Milestone gate |
| --- | --- | --- |
| 1 | M0, M1-T1…T3 | Deployable skeleton; login in staging |
| 2 | M1-T4…T7, M2-T1…T3 | Identity done; groups + membership |
| 3 | M2-T4…T9 | Organizer workflow done |
| 4 | M3-T1…T5 | Site renders locally |
| 5 | M3-T6…T9, M4 | **Public site live (internal)**; announcements |
| 6 | M5 | RSVP + feedback + reports |
| 7 | M6 | Photos |
| 8 | M7 | Launch |

Buffer is inside the 20 %; if any milestone slips by more than a day, the
response is to cut scope in that milestone (see §12), not to compress M7.

---

## 9. Definition of Done (every task)

1. Code + tests in the same commit; `make test-race` green.
2. Behavior documented where a user or agent would look: OpenAPI (endpoints),
   `mty help` (CLI), `AGENTS.md` (agent recipes), `CHANGELOG.md` (if
   user-visible).
3. Errors carry a stable machine `code`; no bare `500` for a foreseeable
   condition.
4. No new dependency without a line in the dependency table (§1) and a size
   check (`go build` binary stays < 25 MB).
5. Golden files reviewed: a diff is never accepted by blind `-update`.
6. Logs contain ids, never emails, tokens, or request bodies.
7. If it writes: it emits an audit row and, if it changes public data, it
   enqueues the render job in the same transaction.

Coverage gates: `internal/{auth,groups,events,rsvp,feedback,photos,outbox}`
≥ 80 % lines; `internal/httpapi` ≥ 70 %; templates are covered by golden
bytes rather than line coverage.

---

## 10. Traceability matrix

| Design item | Implemented by |
| --- | --- |
| §4.1 User, handle, timezone (DES-004, DES-013) | M1-T5, M2-T1, M3-T1 |
| §4.1 Group, slug, visibility, theme | M2-T1, M2-T5, M3-T1 |
| §4.1 Membership, `listed=false` (DES-012) | M2-T2, M4-T1 |
| §4.1 Event + invariants + tz | M2-T4, M2-T9 |
| §4.1 RSVP, no membership side effect (DES-011) | M5-T1, M5-T2 |
| §4.1 Feedback, hide-only, reply, tombstone (DES-006) | M5-T3, M5-T4 |
| §4.1 Reports | M5-T5, M5-T6 |
| §4.1 Photos, EXIF strip, variants | M6-T2, M6-T3 |
| §5.1 OTP login, 24 h session (DES-003) | M1-T1, M1-T3 |
| §5.2 create group, invites | M2-T1, M2-T3 |
| §5.3 join/leave, legal unsubscribe | M2-T2, M4-T3 |
| §5.4 publish → announce, throttle | M4-T2, M4-T4 |
| §5.5 RSVP + suggest join | M5-T1 |
| §5.6 presigned uploads (DES-008) | M6-T2 |
| §5.7 feedback gating, reports | M5-T3, M5-T5 |
| §5.8 incremental render, 15 min ticker, export | M3-T2…T5, M3-T7, M3-T9 |
| §6 API conventions: ids, time, errors, paging, idempotency, ETag, scopes, rate limits (DES-007) | M0-T4, M1-T4, M2-T7, M7-T1 |
| §6.1 v1 is a public contract (DES-006/§13.6) | M7-T6 |
| §7 CLI agent rules, exit codes, `help --json`, dry-run | M0-T5, M2-T8, M7-T6 |
| §8 static pages, timezone labeling, theming, a11y | M3-T1, M3-T6 |
| §9 SQLite + litestream + migrations | M0-T3, M0-T7, M7-T5 |
| §9 object storage, presign, lifecycle | M3-T5, M6-T2, M6-T6 |
| §9 email transport, DMARC, bounces | M1-T2, M4-T2, M4-T5, M7-T7 |
| §10 threat table | M1-T1, M1-T3, M5-T3, M6-T3, M7-T1, M7-T2 |
| §10.2 GDPR: export, deletion + pseudonym (DES-014), retention | M7-T3 |
| §11 deployment, config, observability, alerts | M0-T2, M0-T4, M0-T7, M7-T7 |
| §11.5 cost model | M0-T7, M7-T7 (verify the bill in month 1) |
| §11.6 paid tier deferred (DES-010) | M2-T2 (`can()` call site only) |

---

## 11. Launch checklist (v1)

Product
- [ ] Create a group, invite a co-organizer, publish an event, RSVP, give
      feedback, upload photos — all through `mty`, on production data models.
- [ ] A second human (not the author) completes the same flow from the docs
      alone; every stumbling block becomes a doc or CLI fix.
- [ ] `mty help --json` is enough to drive the tool; `AGENTS.md` recipes run
      verbatim.
- [ ] Site is usable with JS disabled; print stylesheet shows the essentials.

Correctness
- [ ] `.ics` opens in three calendar clients; JSON-LD validates.
- [ ] DST transitions verified in at least two zones.
- [ ] Deleted account leaves no PII; feedback renders with the pseudonym.
- [ ] Old slugs 301; deleted groups 410 after grace.

Operational
- [ ] Backups: restore drill recorded, RPO ≤ 1 min, RTO ≤ 30 min.
- [ ] Alerts fire in staging for outbox lag, render failure, 5xx, bounce.
- [ ] Rate limits verified with a script; `429` bodies documented.
- [ ] Disk/litestream/log rotation bounded; runbook has "DB corrupt" and
      "provider outage" procedures.
- [ ] Secrets only in env; `--check-config` refuses to start on defaults.
- [ ] Month-1 cost measured against §11.5 and reported.

Legal
- [ ] Impressum, privacy policy (incl. processor list) reviewed.
- [ ] SPF/DKIM/DMARC aligned; `List-Unsubscribe` verified.
- [ ] Cookie statement accurate (one session cookie, no banner).

---

## 12. Scope cuts, if needed

Cut in this order (each is independent and reversible):

1. Photos (whole M6) — ship without galleries; the schema stays.
2. Organizer replies to feedback (keep hide/unhide + reports).
3. WebP variants (JPEG only) and blurhash.
4. Report queue UI-free version (admin CLI only, which is already the case).
5. Site-wide RSS/sitemap (keep per-group `.ics`).

Never cut: OTP hardening, audit log, idempotency, render goldens, backups,
privacy export/deletion.

---

## 13. Post-v1 backlog (explicitly not in this cycle)

Paid tier and billing (custom domains, private events, exports, waitlist,
webhooks, venue booking) — DES-010. Also deferred: attendee-contributed
photos, check-in, MCP server wrapper, OAuth login, i18n, full-text search,
Slack/Discord notifications, ICS subscription tokens per user.

---

## 14. Questions for the plan review

1. **Repository**: new `golang-leipzig/mightygoto` monorepo (A1), or a
   directory inside the existing site repo?

> This is a proof-of-concept, so let's do this as a subdir here; will factor it out later;

2. **Hosting/domain**: do we already control `mightygoto.com` DNS and the
   `api.`/`mail.` subdomains, and is Cloudflare the CDN?

> No, we deal with all these questions later. For the moment, we would like to have a local server, an example client and a way to demo the various flows locally.

3. **Email provider**: Postmark vs. Resend vs. plain SMTP via the VM's
   provider — this decides M1-T2's concrete implementation and the monthly
   cost line.

> For the moment, we need to mock email. We do not have a specific provider yet.

4. **Object storage**: Hetzner Storage Box + CDN, Backblaze B2 + Cloudflare,
   or a provider with an EU region and S3 API?


> Let's make it so, that we can switch between s3 and a local cache with ease and start with a local cache (on the filesystem, keeping dependencies low)

5. **Photo quota**: is 5 GB/group the right free limit, or should it be
   per-event?

> Yes, add a configurable quota for a user, e.g. 100MB to start.

6. **Buffer**: is an 8-week calendar acceptable, or should M6 (photos) be
   pushed to a v1.1 release so the core is live in ~6 weeks?

> All fine, we are working on a proof of concept.
