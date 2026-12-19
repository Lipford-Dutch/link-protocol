# Lipford-Dutch Link v1

**Status:** Draft 1 for the `rapport <-> cairn` pilot (Decision 2A, 2026-12-19) and `cairn <-> techat` profile (`cairn#64`, `techat#62`).
**Protocol marker:** `link/v1`.
**Machine-checked contract:** [`schemas/`](schemas/), [`fixtures/`](fixtures/), and [`fixtures/signing/standard-webhooks-vectors.json`](fixtures/signing/standard-webhooks-vectors.json). Where this text and a schema disagree, that is a bug; file it here.

Link v1 lets two independently installed Lipford-Dutch apps (Rapport, Cairn, Datum, Techat, Penciled, OnQ) opt in to talking to each other: they pair once, show previews of each other's records, and push signed events. It is a small HTTP+JSON protocol. It is not shared login, a shared database, or a sync engine.

The key words MUST, MUST NOT, SHOULD, SHOULD NOT and MAY are used as in RFC 2119.

## Contents

1. [Terms](#1-terms)
2. [Core invariants](#2-core-invariants)
3. [Transport, addresses and SSRF](#3-transport-addresses-and-ssrf)
4. [Discovery](#4-discovery)
5. [Pairing](#5-pairing)
6. [Connection lifecycle](#6-connection-lifecycle)
7. [Previews](#7-previews)
8. [Events: push and pull](#8-events-push-and-pull)
9. [Scopes](#9-scopes)
10. [Errors](#10-errors)
11. [Profile: rapport <-> cairn](#11-profile-rapport---cairn)
12. [Profile: cairn <-> techat](#12-profile-cairn---techat)
13. [Conformance](#13-conformance)
14. [Open items](#14-open-items)

## 1. Terms

| Term | Meaning |
|---|---|
| **Install** | One running copy of one app, with its own database, secrets and `instance_id`. |
| **Connection** | Two paired installs. Each side keeps its own record of it, with its own local `conn_` id. |
| **Link** | One local record tied to one remote record, e.g. a Rapport deal to a Cairn project. Stored as `(connection, remote type, remote id, canonical URL)`. `cairn:project:4` is display shorthand only; a user may have two Cairns. |
| **Preview** | A cached, plain-text summary of a remote record (title, status, progress, URL, time). |
| **Event** | Something that happened to a record, delivered in a signed envelope. |
| **Issuer** | The install whose owner minted the pairing code. |
| **Initiator** | The install whose owner pasted the issuer's address and code. |
| **Profile** | A named set of event types, scopes and payload rules for one pair of apps (§11, §12). |

"Connection" and "Link" are used on purpose: "connector" and "Integrations" already mean other things in Cairn and Techat.

## 2. Core invariants

These hold for every app and every profile.

1. **Standalone by default.** Every app is complete with no connection. Link features are invisible until the owner creates a connection: no menu items, panels, badges or empty columns.
2. **No sibling nagware.** An unconnected install never names, logos, links to or promotes a sibling app. The Connected apps screen is owner-only; its empty state says only "Connect another app by its address."
3. **Nothing shared.** No shared databases, volumes, caches, cookies or secrets. Each install keeps its own `SECRET_KEY_BASE`, session cookie name (`<app>_session_id`) and port. Connections authenticate only with the per-connection credentials of §5.
4. **Per-direction credentials.** Each side issues the credentials for its own inbound direction. An install stores tokens it issued as SHA-256 digests only, and stores tokens and signing secrets it must present or use encrypted at rest (key derived from `SECRET_KEY_BASE`). Credentials are shown on the wire once, at pairing, and never logged or returned again.
5. **Connection tokens are their own kind.** They live in their own table, are never interchangeable with personal, agent or MCP tokens, and are never forwarded to another app or agent. A connection principal can never start a coding agent (in Cairn: `Access#start?` is false for it).
6. **Origin-only HTTPS.** Peers are identified by origin (scheme, host, port), never by a URL with a path (§3).
7. **SSRF protection.** Every outbound Link request goes through the app's existing address guard (§3.3).
8. **Restores pause everything.** Restoring a backup MUST pause every connection before the app serves requests or runs jobs, so a restored copy can never post as the live install. `bin/<app> restore --keep-connections` is the only opt-out (§6.3).
9. **Minimum data.** Events and previews carry plain text only: titles, statuses, progress, URLs, times, display names. Never emails (except the explicit member list in §11.2), notes, message bodies, attachments or money, unless a profile names a field and the owner opted in.
10. **One reachable direction is enough.** An install behind NAT or on `localhost` can pair with a public one and use the pull feed instead of receiving pushes.

## 3. Transport, addresses and SSRF

### 3.1 HTTP

- All bodies are UTF-8 JSON, `Content-Type: application/json`. Requests over 1 MiB MAY be refused with `413`.
- Authenticated endpoints take `Authorization: Bearer ldlink_<base58>`. Lookup is by SHA-256 digest of the presented token.
- Every non-2xx response has the body of [`error.schema.json`](schemas/error.schema.json) (§10).
- Mutating calls that create things outside Link itself (e.g. §11.2) take `Idempotency-Key` (max 255 chars, scoped to `(connection, method, path, key)`, kept at least 24 hours). A replay with the same body returns the original response; the same key with a different body returns `409 idempotency_conflict`.
- Clients MUST NOT follow redirects on Link calls and MUST set timeouts: 3 s for previews, 10 s for everything else. Clients MUST cap response bodies they read (1 MiB).

### 3.2 Origins

| Field | Rule |
|---|---|
| `origin` | The browser-facing address users click. `https://host[:port]`, lowercase, no path, query, fragment, userinfo or trailing slash. `http://` only for `localhost`, `127.0.0.1` or `[::1]` (development). |
| `server_origin` | Optional address for server-to-server calls (Docker network, LAN, Tailscale). Origin-only. `http://` and private addresses are allowed only if the receiving install's owner turned on `allow_private` for this connection. |

Server calls go to `server_origin` when present, else `origin`. Record URLs in previews and events MUST have the owning app's `origin`. A receiver discards a preview or link whose URL has any other origin.

### 3.3 SSRF guard

Before any outbound Link request (discovery, pairing, previews, pushes, commands), the caller MUST:

1. Resolve the host, refuse loopback, private (RFC 1918, RFC 4193), link-local (including `169.254.169.254`), CGNAT/Tailscale (`100.64.0.0/10`), multicast and unspecified addresses unless `allow_private` is on for this connection (for pairing, the owner ticks it on the pairing form);
2. Pin the connection to the resolved IP (no re-resolution between check and connect, defeating DNS rebinding);
3. Disable environment proxies and redirects.

Rapport's `Rapport::Webhooks::Address`, Cairn's `Webhook::Address` and Datum's `Webhooks::Address` already do this; reuse them with a per-connection `allow_private` rather than a global override.

## 4. Discovery

`GET /.well-known/lipford-dutch.json`. Public, unauthenticated, cacheable. Schema: [`discovery.schema.json`](schemas/discovery.schema.json).

```json
{
  "protocol": "link/v1",
  "app": "cairn",
  "version": "0.5.0",
  "instance_id": "inst_01JF8Z3K4M5N6P7Q8R9S0T1V2W",
  "endpoints": { "link": "/api/link/v1", "mcp": "/mcp", "docs": "/docs/link" }
}
```

- Zero PII: no workspace, owner, user, project or record names, counts or emails. The schema refuses any other field.
- `instance_id` is optional here (it is always exchanged during pairing). It is generated once per install (`inst_` + ULID recommended), survives restores and domain changes, and is never derived from a hostname or name.
- `endpoints.link` is fixed to `/api/link/v1` in v1. `mcp` and `docs` are optional; `mcp` is an origin-relative path, `docs` a path or URL.
- An app MAY serve this document only while at least one connection exists or the owner enabled pairing; serving it always is also fine, since it reveals nothing.

## 5. Pairing

### 5.1 Flow

1. **Issuer owner** opens Connected apps → *Pair an app*, chooses the scopes to grant (§9), whether private addresses are allowed, and any profile options (e.g. which Cairn templates the peer may use). The issuer mints a code `ldpair_<16-32 base58>`, valid **10 minutes**, **one use**, stored as a SHA-256 digest, and shows it with its own origin.
2. **Initiator owner** pastes the issuer's origin and the code, and chooses the scopes it grants back.
3. The initiator validates the origin (§3.2), fetches discovery (§4) through the SSRF guard, and checks `protocol` is `link/v1`.
4. The initiator generates its inbound credentials (a token and a `whsec_` signing secret), stores them (token as digest, secret encrypted), and sends `POST /api/link/v1/pair`.
5. The issuer consumes the code **atomically** (a single conditional update: unused and unexpired), creates the connection, generates its own inbound credentials and replies `201`.
6. The initiator stores the reply and calls `GET /api/link/v1/connection` to confirm. Both sides are now `active`.

### 5.2 Request and response

`POST /api/link/v1/pair` — no bearer token. Request: [`pair-request.schema.json`](schemas/pair-request.schema.json). Response `201`: [`pair-response.schema.json`](schemas/pair-response.schema.json).

```json
{
  "protocol": "link/v1",
  "code": "ldpair_…",
  "peer": {
    "app": "rapport", "version": "0.3.0", "instance_id": "inst_…",
    "origin": "https://crm.example.com",
    "server_origin": "http://100.101.102.103:3001",
    "receives_push": true
  },
  "credentials": { "token": "ldlink_…", "signing_secret": "whsec_…" },
  "scopes": ["previews:read", "events:read", "events:write"]
}
```

The response has the same shape from the issuer's side (`peer` = the issuer, `credentials` = issued by the issuer, `scopes` = what the issuer granted) plus the issuer's `connection_id` and `created_at`.

**Who uses what:** `credentials.token` is the bearer the *other* side presents when calling the sender; `credentials.signing_secret` is the secret the *other* side signs pushed events with. So Cairn signs events to Rapport with the secret Rapport issued, and vice versa.

### 5.3 Rules

- Every failure involving the code (unknown, expired, used, wrong) returns the same `400 pairing_code_invalid`, so the endpoint is not an oracle. The issuer rate-limits the endpoint (at most 10 attempts per minute per client IP) and voids a code after 5 failed attempts against it.
- The issuer refuses (`400 invalid_request`) pairing with its own `instance_id`, or with an `instance_id` that already has a non-revoked connection; the owner disconnects first.
- The issuer refuses (`403 address_not_allowed`) a `server_origin`, or a development `origin`, that the owner did not approve with `allow_private`.
- `receives_push: false` means the side is not reachable; its peer MUST NOT push to it and it reads the pull feed instead.
- If the reply is lost after the issuer committed, the code is spent. The owner mints a new code; the orphaned connection is visible on the issuer's Connected apps screen and can be deleted there.

## 6. Connection lifecycle

### 6.1 Endpoints

| Route | Auth | Purpose |
|---|---|---|
| `GET /api/link/v1/connection` | bearer, any scope | The responder's view of this connection: [`connection.schema.json`](schemas/connection.schema.json). Works while paused so the peer can show why. |
| `DELETE /api/link/v1/connection` | bearer, any scope | Revoke. Idempotent; returns the document with `status: "revoked"`, `status_reason: "peer_revoked"`. |

### 6.2 States

| Status | Meaning | Outbound | Inbound |
|---|---|---|---|
| `active` | Normal. `status_reason` is `null`. | Allowed | Allowed |
| `paused` | `status_reason` is `restore`, `owner` or `delivery_failures`. Credentials are kept. | None: no pushes, previews or commands. Outbox keeps filling. | `423 connection_paused`, except `GET`/`DELETE /connection` |
| `revoked` | Terminal. `status_reason` is `owner` (this side disconnected) or `peer_revoked`. | None | `401 connection_revoked` (or `401 unauthorized` once the token row is gone) |

- **Disconnect** (owner, either side): mark revoked, call the peer's `DELETE /connection` (best effort, once, with retries for 24 hours), then destroy both credential sets and stop showing the peer's previews. Existing links degrade to plain URLs.
- **Forget locally** (owner): revoke on this side only, without calling the peer. This is the right action on a restored *copy* (staging), because calling `DELETE` from a copy would cut off the live install.
- **Resume** (owner, from `paused`): before going `active`, the app calls the peer's `GET /connection` and checks the peer still reports `active` (or `paused` for a reason on its side) with the same `instance_id` it paired with. Then deliveries resume from the outbox.

### 6.3 Restores

`bin/<app> restore` (Rapport), `Cairn::Restore#put_back`, `bin/datum restore`, and every equivalent MUST, in the same step that puts the data back and before the server or job workers start:

1. set every non-revoked connection to `paused` with `status_reason: "restore"` and `paused_at` = now;
2. pause ordinary outbound webhooks the same way.

`--keep-connections` skips this, for a genuine disaster recovery of the live install. The owner then resumes each connection explicitly (§6.2). Event ids are globally unique (§8.1), so if the restored install re-sends events from its outbox the peer simply ignores the ones it has seen.

## 7. Previews

`POST /api/link/v1/previews` with scope `previews:read`. Request: [`previews-request.schema.json`](schemas/previews-request.schema.json); response `200`: [`previews-response.schema.json`](schemas/previews-response.schema.json).

```json
{ "protocol": "link/v1",
  "refs": [ { "url": "https://cairn.example.com/projects/3" }, { "type": "card", "id": "88" } ] }
```

```json
{ "protocol": "link/v1", "cache_seconds": 300,
  "previews": [
    { "ref": { "url": "https://cairn.example.com/projects/3" },
      "preview": { "type": "project", "id": "3", "url": "https://cairn.example.com/projects/3",
                   "title": "Website rebuild", "status": "Active", "subtitle": "Acme Corp",
                   "progress": { "done": 12, "total": 18 }, "updated_at": "2026-12-19T14:58:00Z" } },
    { "ref": { "type": "card", "id": "88" }, "preview": null } ] }
```

Responder rules:

- 1 to 25 refs, by canonical URL or by `type` + `id`. One result per ref, in request order, echoing the ref. The preview's `type`/`id` (or `url`) match the ref.
- `preview: null` for a record that does not exist **or** that the connection may not see. The two cases are indistinguishable. A URL on another origin is `null`.
- Plain text only: no HTML, Markdown, emails, notes, money, member lists or avatars. `done` never exceeds `total`.
- `cache_seconds` SHOULD be 300.

Caller rules:

- Only fetch previews for URLs whose origin exactly equals an active connection's peer `origin`. Every other pasted URL stays an ordinary link.
- Load previews **after** the page renders (lazy, never inside the request that renders the page), with a 3 s timeout, and cache them for `cache_seconds` (default 5 minutes), batching up to 25 refs per call.
- Render every field as text. Show the age of cached data ("12 of 18 done · as of 3 min ago").
- A preview is visible to everyone who can see the local record, even if they have no account in the other app. Say so in the UI when someone creates a link.

Degradation:

| Problem | The user sees |
|---|---|
| Peer unreachable or timed out | The last cached preview, "as of 2 hours ago" |
| `preview: null` | "No longer available" |
| `401` / `423` | The cached preview; the owner also sees "Reconnect" / "Paused" on Connected apps |
| Connection revoked or absent | A plain link |

## 8. Events: push and pull

### 8.1 Envelope

Schema: [`event-envelope.schema.json`](schemas/event-envelope.schema.json). Profiles pin down `type`, `subject`, `links` and `data` (§11, §12).

```json
{
  "protocol": "link/v1",
  "id": "evt_01JF90A0000000000000000002",
  "type": "todo_list.completed",
  "occurred_at": "2026-12-28T17:30:00Z",
  "source": { "app": "cairn", "instance_id": "inst_01JF8Z3K4M5N6P7Q8R9S0T1V2W" },
  "subject": { "app": "cairn", "type": "todo_list", "id": "31",
               "url": "https://cairn.example.com/projects/3/todo_lists/31", "title": "Launch checklist" },
  "actor": { "kind": "person", "name": "Sam Rivera" },
  "links": [ { "app": "rapport", "type": "deal", "id": "42", "url": "https://crm.example.com/deals/42" } ],
  "cause": null,
  "data": { "…": "profile-specific" }
}
```

- `id`: globally unique (`evt_` + ULID recommended), never a bare database sequence, so a restored copy cannot reuse an id for a different event. Rapport's existing `evt_<id>_<hex>` delivery ids conform.
- `links`: the **receiver's** records linked to the subject, so it never guesses which deal a project belongs to. An install sends a peer events only for subjects that have at least one link to that peer, unless the profile says otherwise.
- `actor.name` is a display name, never an email. `null` when unknown.
- `cause`: the id of the event that triggered this one. A receiver ignores an event whose `cause` is an event it emitted itself (loop guard), and never emits an event in response to a Link event without setting `cause`.
- Write the event to a transactional **outbox** in the same database transaction as the change. Push and pull both read from that outbox.

### 8.2 Push: `POST /api/link/v1/events`

Sent only to a peer with `receives_push: true`, to `server_origin` or `origin`, with scope `events:write` granted by the receiver. One event per request. The body is the envelope; the headers are [Standard Webhooks 1.0](https://www.standardwebhooks.com/):

```
Authorization: Bearer ldlink_…                 (token the receiver issued)
Content-Type: application/json
webhook-id: evt_01JF90A0000000000000000002      (= envelope id, the same on every retry)
webhook-timestamp: 1798479000                   (Unix seconds, fresh on every attempt)
webhook-signature: v1,<base64 HMAC-SHA256>
```

Signature: `v1,` + base64( HMAC-SHA256( key, `{webhook-id}.{webhook-timestamp}.{raw body}` ) ), where `key` is the base64-decoded part of the receiver-issued `whsec_` secret (24-64 bytes). The header MAY carry several space-separated signatures; entries whose version is not `v1` are ignored.

Receiver, in order:

1. Find the connection by token digest; unknown → `401 unauthorized`; paused → `423`; revoked → `401 connection_revoked`.
2. Check `webhook-timestamp` is an integer within **±300 seconds** of now → else `401 timestamp_out_of_window`.
3. Recompute the signature over the **raw body bytes as received** (never re-serialized JSON) and compare in constant time against every `v1` entry → none match: `401 signature_invalid`.
4. Parse and validate the body (envelope, then profile) → `400 invalid_request`. Check `id` equals `webhook-id`.
5. If `id` was seen before, reply `200` and do nothing (idempotent). Otherwise record it, apply the loop guard, enqueue processing and reply `200`/`204` within 10 seconds. Heavy work happens after the reply.

These steps are exactly what [`fixtures/signing/standard-webhooks-vectors.json`](fixtures/signing/standard-webhooks-vectors.json) checks, including the upstream Standard Webhooks reference vector. Datum's existing Standard Webhooks mode prefixes ids with `msg_`; on Link v1 the `webhook-id` MUST be the envelope `id` unchanged.

Sender retries: after a failure, retry at **1 m, 5 m, 30 m, 2 h, 6 h, 12 h** (Datum's schedule), honoring `Retry-After` on `429` and `503`. Stop retrying on `400`, `401` and `403` and surface the error to the owner. After the last attempt the delivery is dead; the event stays in the pull feed. A sender MAY pause the connection with `delivery_failures` after 3 consecutive dead deliveries.

### 8.3 Pull: `GET /api/link/v1/events?after=<cursor>&limit=<n>`

Scope `events:read`. Response: [`events-page.schema.json`](schemas/events-page.schema.json).

- Events this connection may see, oldest first. `after` omitted: from the oldest retained event. `limit` 1-100, default 50.
- `next_cursor` is opaque and URL-safe; pass it back as `after`. It is always present when `has_more` is true; when `has_more` is false keep it and poll later (`null` only when the feed is empty).
- Events the connection may no longer see are skipped, and the cursor still advances past them.
- Retain events for at least **7 days**. A cursor older than retention returns `410 cursor_expired`; the caller then refreshes its previews and continues without `after`.
- The pull feed is both the primary path for installs with `receives_push: false` and gap recovery after downtime for everyone else. Receivers dedupe pulled and pushed events by `id`. Pulled events are authenticated by the bearer token over TLS and carry no signature.

## 9. Scopes

Scopes are granted per direction at pairing and shown on both Connected apps screens. `GET`/`DELETE /connection` need no scope.

| Scope | Lets the holder |
|---|---|
| `previews:read` | `POST /api/link/v1/previews` |
| `events:read` | `GET /api/link/v1/events` |
| `events:write` | `POST /api/link/v1/events` (push events to the grantor) |
| `projects:write` | Cairn only, `rapport <-> cairn` profile: start a project from a won deal (§11.2) |
| `items:write` | Cairn only, `cairn <-> techat` profile: create a card or to-do in a linked project via "Send to Cairn…" (§12.3) |

Unknown scopes are ignored by a receiver that does not implement them. New scopes follow `resource:read` / `resource:write`.

## 10. Errors

Body: [`error.schema.json`](schemas/error.schema.json) — `{ "error": { "code": "…", "message": "…", "retry_after": 30 } }`. Messages are sentences for a person, never stack traces.

| HTTP | `code` | When |
|---|---|---|
| 400 | `invalid_request` | Body fails its schema, `id` ≠ `webhook-id`, self-pairing, duplicate pairing |
| 400 | `protocol_unsupported` | `protocol` is not `link/v1` |
| 400 | `pairing_code_invalid` | Any pairing-code problem (§5.3) |
| 401 | `unauthorized` | Missing or unknown token |
| 401 | `connection_revoked` | Token belongs to a revoked connection |
| 401 | `signature_invalid` | No `v1` signature matches |
| 401 | `timestamp_out_of_window` | `webhook-timestamp` not an integer within ±300 s |
| 403 | `scope_missing` | Token lacks the scope for this route |
| 403 | `forbidden` | Scope present but this record or action is not allowed |
| 403 | `address_not_allowed` | Peer address needs `allow_private` |
| 404 | `not_found` | Unknown route or record (never used for previews) |
| 409 | `idempotency_conflict` | Same `Idempotency-Key`, different body, or still in flight |
| 410 | `cursor_expired` | Pull cursor older than retention |
| 423 | `connection_paused` | Connection is paused on the responder |
| 429 | `rate_limited` | Too many requests; `Retry-After` set |
| 500 | `internal_error` | Anything else |

## 11. Profile: rapport <-> cairn

The flagship pair. Schemas: [`rapport-cairn-events.schema.json`](schemas/rapport-cairn-events.schema.json), [`rapport-cairn-project-create-request.schema.json`](schemas/rapport-cairn-project-create-request.schema.json), [`rapport-cairn-project-create-response.schema.json`](schemas/rapport-cairn-project-create-response.schema.json), [`rapport-timeline-entry.schema.json`](schemas/rapport-timeline-entry.schema.json).

### 11.1 Scopes and settings

| Granted by | To | Scopes |
|---|---|---|
| Cairn | Rapport | `previews:read`, `events:read`, `events:write`, `projects:write` |
| Rapport | Cairn | `previews:read`, `events:read`, `events:write` |

Owner settings on the connection: Cairn — which templates Rapport may use; Rapport — `share_deal_value` (default **off**).

### 11.2 Start a Cairn project from a won deal

- A **Start project** button appears on a deal only when the deal is won and an active Cairn connection holds `projects:write`. The person picks a template (from those the Cairn owner allowed) and members.
- Projects are created **only** by that click. Never by CSV import, bulk API, automations or the act of winning a deal. (`trigger` is the constant `user_action`; per-pipeline auto-start is future work and will need a new trigger value.)
- Rapport sends `POST {cairn}/api/projects` with its Link token and `Idempotency-Key: rapport:deal:<deal id>:won`. Body:

```json
{ "protocol": "link/v1", "name": "Website rebuild", "template_id": "7",
  "member_emails": ["sam@example.com"],
  "external_ref": { "app": "rapport", "type": "deal", "id": "42",
                    "url": "https://crm.example.com/deals/42", "title": "Website rebuild" },
  "trigger": "user_action" }
```

- The body is closed: no description, notes, deal value or contact data.
- Cairn creates the project and clones the template (boards, lists, notes — never column automations, webhooks or memberships), adds matching **active people** by email (never agents or `client` accounts; others are listed in `skipped_member_emails`), and stores the deal as a **team-only** external link (`visible_to_clients: false`). It returns `201` (or `200` with `created: false` on replay) and emits `project.created` with the deal in `links`.
- Rapport stores the link and shows the delivery badge.

### 11.3 Links and the delivery badge

- People link a Rapport deal or company to a Cairn project or card from either app. The side that creates the link emits `link.created` (removal: `link.deleted`) so the other side mirrors it. These events have empty `data`.
- **Rapport rail:** a preview of each linked Cairn project/card, e.g. "12 of 18 done · as of 3 min ago" (§7 rules: lazy, 3 s, 5-minute cache, graceful fallback).
- **Cairn project header:** a chip from Rapport's preview of the deal (title, company as subtitle, status). Shown only to people for whom `Access#team_on?(project)` is true; **never** to the `client` role. Deal value is never part of a preview.

### 11.4 Events

| Source | `type` | Subject | `data` |
|---|---|---|---|
| cairn | `project.created` | project | `project`, `template` (or null) |
| cairn | `todo_list.completed` (last open to-do on a list completed) | todo_list | `project`, `todo_list`, `progress` (whole project) |
| cairn | `hill_chart.milestone` | project | `project`, `milestone` (`over_the_hill`: crossed 50 going downhill, position 50-99; `done`: reached 100), `position` |
| cairn | `project.archived`, `project.restored` | project | `project` |
| rapport | `deal.won` | deal | `deal`, `company` (or null), `won_at`, `value` **only if `share_deal_value`** |
| rapport | `deal.lost`, `deal.reopened` | deal | `deal`, `company` |
| rapport | `deal.stage_changed` | deal | `deal`, `from_stage`, `to_stage` |
| either | `link.created`, `link.deleted` | the linking side's record | `{}` |

Every `data` object is closed by the schema: CRM notes, activity bodies, contact emails and phone numbers cannot be added. Cairn events must link at least one Rapport deal/company; Rapport events must link at least one Cairn project/card.

Cairn never turns a Rapport event into a card in a column with agent automations, and never forwards CRM content into any agent-started work; Rapport events only refresh the cached chip.

### 11.5 Milestones on the Rapport timeline

When Rapport accepts a Cairn event (other than `link.*`), it writes one [timeline entry](schemas/rapport-timeline-entry.schema.json) per linked deal or company:

```json
{ "kind": "note", "system_entry": true, "agent_name": "Cairn",
  "subject": { "type": "Deal", "id": "42" },
  "body": "Cairn: To-do list 'Launch checklist' completed (12 of 18 done)",
  "url": "https://cairn.example.com/projects/3/todo_lists/31",
  "occurred_at": "2026-12-28T17:30:00Z",
  "link_event_id": "evt_01JF90A0000000000000000002" }
```

| Event | `body` |
|---|---|
| `project.created` | `Cairn: Project '{name}' started` (+ ` from template '{template}'`) |
| `todo_list.completed` | `Cairn: To-do list '{list}' completed ({done} of {total} done)` |
| `hill_chart.milestone` `over_the_hill` | `Cairn: {project} is over the hill` |
| `hill_chart.milestone` `done` | `Cairn: {project} is done (hill chart reached 100)` |
| `project.archived` / `project.restored` | `Cairn: Project '{name}' archived` / `restored` |

- `system_entry: true` entries do **not** update the deal's `last_activity_at`, so deal rotting detection still measures real human contact.
- `occurred_at` is the event's time; at most one entry per `(link_event_id, subject)`.

## 12. Profile: cairn <-> techat

Team chat paired with project delivery (`cairn#64`, `techat#62`). Schemas: [`cairn-techat-events.schema.json`](schemas/cairn-techat-events.schema.json), [`cairn-techat-item-create-request.schema.json`](schemas/cairn-techat-item-create-request.schema.json), [`cairn-techat-item-create-response.schema.json`](schemas/cairn-techat-item-create-response.schema.json), [`techat-room-activity-entry.schema.json`](schemas/techat-room-activity-entry.schema.json), [`cairn-techat-previews-response.schema.json`](schemas/cairn-techat-previews-response.schema.json).

### 12.1 Scopes and security invariants

| Granted by | To | Scopes |
|---|---|---|
| Cairn | Techat | `previews:read`, `events:read`, `events:write`, `items:write` |
| Techat | Cairn | `previews:read`, `events:read`, `events:write` |

Strict invariants for this profile (in addition to §2):

1. **No agent auto-start.** A Cairn app connection principal NEVER passes `Access#start?` (§2.5). Nothing coming from Techat — neither "Send to Cairn…" nor any inbound event — may start or trigger a coding agent. Cards created from chat MUST NOT trigger column agent automations.
2. **Team-only visibility (`visible_to_clients: false`).** Internal Techat room and thread links stored on a Cairn project, card or to-do MUST have `visible_to_clients: false` and MUST NEVER be exposed to Cairn's `client` role. Techat previews in Cairn are shown only to people for whom `Access#team_on?(project)` is true.
3. **Standalone by default.** Both Cairn and Techat stand alone 100% when unpaired, paused (`423`) or disconnected. Unpaired installs show no "Send to Cairn…", no room-link controls and no sibling branding. Disconnecting degrades existing backlinks to plain URLs.
4. **No secret or history leakage.** Requests, events and previews carry closed, minimal plain-text metadata only: never message history dumps, message bodies, attachments, participant emails or cross-app credentials.

### 12.2 Room <-> Project linking

- A team member links a Techat `room` to a Cairn `project` from either app (idempotent: re-linking an already linked `(room, project)` pair is a no-op).
- The side that creates or removes a link emits `link.created` or `link.deleted` with empty `data` (`{}`) so the peer mirrors it.
- Cairn stores every Techat link (`room`, `thread` or `message`) as team-only (`visible_to_clients: false`).

### 12.3 "Send to Cairn…" (create a card or to-do)

- A **Send to Cairn…** action appears on a Techat message or thread only when the room is linked to an active Cairn project and the connection holds `items:write`.
- Items are created **only** by that explicit user click (`trigger` is the constant `user_action`). Bots, slash-command automations and bulk imports MUST NOT call this endpoint.
- Techat sends `POST {cairn}/api/projects/{project_id}/items` with its Link token and `Idempotency-Key: techat:<message|thread>:<id>:cairn:<kind>` (§3.1). Request: [`cairn-techat-item-create-request.schema.json`](schemas/cairn-techat-item-create-request.schema.json).

```json
{
  "protocol": "link/v1",
  "kind": "card",
  "project_id": "3",
  "title": "Fix checkout timeout on Safari",
  "target_id": "12",
  "external_ref": {
    "app": "techat",
    "type": "message",
    "id": "msg_904",
    "url": "https://chat.example.com/rooms/14/messages/msg_904",
    "title": "Safari checkout timeout thread"
  },
  "visible_to_clients": false,
  "trigger": "user_action"
}
```

- The request body is closed (`additionalProperties: false`): no message body dump, attachments, agent-start fields (`auto_start`, `start_agent`, `agent_id`) or secrets.
- `visible_to_clients` MUST be `false`.
- Cairn verifies that `project_id` is linked to the Techat room on this connection, creates the card or to-do without running column agent automations (`Access#start?` is false), attaches `external_ref` as a team-only backlink (`visible_to_clients: false`), and returns `201` (or `200` with `created: false` on idempotent replay) matching [`cairn-techat-item-create-response.schema.json`](schemas/cairn-techat-item-create-response.schema.json).

### 12.4 Events (Cairn -> Techat room activity & links)

Schema: [`cairn-techat-events.schema.json`](schemas/cairn-techat-events.schema.json).

| Source | `type` | Subject | `data` |
|---|---|---|---|
| cairn | `todo_list.completed` (last open to-do on a list completed) | `todo_list` | `project`, `todo_list`, `progress` (whole project) |
| cairn | `card.moved` | `card` | `project`, `card`, `from_column`, `to_column` |
| cairn | `hill_chart.milestone` | `project` | `project`, `milestone` (`over_the_hill`: 50–99; `done`: 100), `position` |
| cairn | `check_in.answered` | `check_in` | `project`, `check_in` (`id`, `question`, `url`), `answered_count` (never answer bodies) |
| cairn | `project.archived` | `project` | `project` |
| either | `link.created`, `link.deleted` | the linking side's record | `{}` |

- Cairn activity events MUST link at least one Techat `room` (`links` has `app: "techat"`, `type: "room"`).
- Every `data` object is closed: check-in answer bodies, card descriptions, comments, attachments and emails cannot ride along.

When Techat accepts a Cairn activity event (other than `link.*`), it posts one quiet [room activity summary](schemas/techat-room-activity-entry.schema.json) per linked room:

```json
{
  "kind": "activity_summary",
  "system_entry": true,
  "source_app": "cairn",
  "room_id": "14",
  "body": "Cairn: Card 'Fix checkout timeout on Safari' moved from Triage to In progress",
  "url": "https://cairn.example.com/projects/3/cards/88",
  "occurred_at": "2026-12-28T17:30:00Z",
  "link_event_id": "evt_01JF90B0000000000000000003"
}
```

| Event | `body` |
|---|---|
| `todo_list.completed` | `Cairn: To-do list '{list}' completed ({done} of {total} done)` |
| `card.moved` | `Cairn: Card '{title}' moved from {from_column} to {to_column}` |
| `hill_chart.milestone` `over_the_hill` | `Cairn: {project} is over the hill` |
| `hill_chart.milestone` `done` | `Cairn: {project} is done (hill chart reached 100)` |
| `check_in.answered` | `Cairn: Check-in '{question}' answered ({answered_count} responses)` |
| `project.archived` | `Cairn: Project '{name}' archived` |

- `system_entry: true` entries do not trigger `@mention` notifications, bots or unread storms.
- At most one summary per `(link_event_id, room_id)`.

### 12.5 Bidirectional live previews

Both apps use `POST /api/link/v1/previews` (§7) with scope `previews:read`. Profile-constrained response schema: [`cairn-techat-previews-response.schema.json`](schemas/cairn-techat-previews-response.schema.json).

- **Cairn -> Techat (shown in chat):** `type` is `project`, `card` or `todo`. Includes `title`, optional `status`, `subtitle`, `progress` (`done <= total`) and `updated_at`.
- **Techat -> Cairn (shown in Cairn):** `type` is `room` or `thread` only. Includes `title`, optional `status` (e.g. `Active`, `Archived`), `subtitle` (e.g. room name or short activity label) and `updated_at`.
  - **Team-only:** Cairn renders Techat previews ONLY for users with `Access#team_on?(project)` — NEVER for `client` accounts.
  - **No message history dump:** Techat previews NEVER include message bodies, message lists, member rosters or `progress`. A ref to an unlinked room or a private room outside the connection's scope returns `preview: null` (§7).

## 13. Conformance

An implementation conforms to Link v1 for a profile when its tests:

1. Serialize each payload it sends and validate it against the schema here (copy `schemas/` and the relevant `fixtures/` into the app's test suite, pinned to a commit of this repo).
2. Accept every file in `fixtures/valid/<schema>/` it receives, and reject every file in `fixtures/invalid/<schema>/`.
3. Reproduce every `expected_signature` in the signing vectors and reach each vector's `expect` result (with the vector's `now` as the clock).
4. Pass the behavioural rules that schemas cannot express: one-use code consumption, `pairing_code_invalid` for every code failure, restore pausing, raw-body verification, dedupe by `id`, and client-role hiding.

`bash scripts/accept.sh` checks this repository's own consistency: all schemas are valid draft 2020-12, every valid fixture passes, every invalid fixture fails, and every vector verifies.

## 14. Open items

These are deliberately left for the pilot to settle; changing them is a minor revision of this document.

1. **Cairn command routes.** The project-create body is fixed here; the route is `POST /api/projects` on Cairn's normal API (per the R3 rule that commands use each app's own API). Cairn #64 also mentions `/api/suite/projects`; whichever ships, it accepts this body. Listing allowed templates for the Start project dialog uses Cairn's normal API and is not part of the Link wire contract.
2. **Secret rotation** without re-pairing. v1 receivers already accept several signatures in one header; the rotation handshake itself is future work. Re-pairing rotates everything today.
3. **Supersedes** the `X-LD-*` signature headers and `/api/suite/*` Link routes sketched in the Cairn deep dive (C3); Link v1 uses Standard Webhooks headers and `/api/link/v1/*`.
