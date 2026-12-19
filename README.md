# Lipford-Dutch Link v1 Protocol

Shared specification, JSON Schemas, and test vectors for opt-in cross-app integration across the Lipford-Dutch suite (Rapport, Cairn, Datum, Techat, Penciled, OnQ).

This repository has no runtime code. Each app implements Link v1 itself and tests against the files here, so every app works from the same machine-checked contract.

- **[SPEC.md](SPEC.md)**: the protocol. Covers core invariants, discovery, pairing, the connection lifecycle, previews, signed events with a pull feed, scopes, errors, and the `rapport <-> cairn` and `cairn <-> techat` profiles.
- **[schemas/](schemas/)**: JSON Schema draft 2020-12, one file per request, response, and event family. `common.schema.json` holds the shared definitions.
- **[fixtures/](fixtures/)**: `valid/<schema>/` payloads that must pass and `invalid/<schema>/` payloads that must fail. Each file name says what the fixture tests.
- **[fixtures/signing/standard-webhooks-vectors.json](fixtures/signing/standard-webhooks-vectors.json)**: Standard Webhooks v1 HMAC vectors. They include the upstream reference vector, the replay-window edges, tampering, secret rotation, and raw-body cases.

## Endpoints at a glance

| Route | Purpose |
|---|---|
| `GET /.well-known/lipford-dutch.json` | Public discovery with zero PII |
| `POST /api/link/v1/pair` | Exchanges a one-use, 10-minute pairing code for per-direction credentials |
| `GET`, `DELETE /api/link/v1/connection` | Checks or revokes the connection |
| `POST /api/link/v1/previews` | Batch preview lookup (up to 25) |
| `POST /api/link/v1/events` | Receives one Standard Webhooks-signed event |
| `GET /api/link/v1/events?after=` | Pull feed for gap recovery or NAT-bound installs |

## Checking the repository

```sh
bash scripts/accept.sh
```

The script checks that every schema is valid draft 2020-12 and every valid fixture passes its schema. It also checks that every invalid fixture fails, and it recomputes and verifies every signing vector. It needs `python3` (3.9 or later). It uses an installed `jsonschema` if there is one. Otherwise it gets `jsonschema` through `uv` or, failing that, a local `.venv-accept`. CI runs the same script.

## Live two-app smoke test

```sh
CAIRN_DIR=../cairn RAPPORT_DIR=../rapport bash scripts/e2e-rapport-cairn.sh
```

`scripts/e2e-rapport-cairn.sh` boots a real Cairn and a real Rapport from those checkouts. They run on two free `127.0.0.1` ports, and each gets its own temporary data folder, SQLite databases and `SECRET_KEY_BASE`. The script then works through the `rapport <-> cairn` profile using each app's own screens and routes:

- discovery, with no PII
- pairing with a one-use `ldpair_` code, with `allow_private` on for loopback
- `GET /connection` on both sides
- a won deal that starts a Cairn project, including an idempotent replay
- previews both ways, with the deal chip hidden from Cairn's client role
- a completed to-do list, pushed as a signed event and written on the deal's timeline
- pause (`423`) and resume on each side
- disconnect, after which both sides show revoked

The script validates every Link v1 document it sees against `schemas/` with `scripts/e2e_check.py`. It acts as each peer using credentials read from that app's own store. At exit it stops both servers and deletes the temporary folder. Set `E2E_KEEP=1` to keep the folder. Cairn runs the way its own `scripts/accept.sh` runs it (`RAILS_ENV=test`, `CAIRN_TEST_JOBS=async`). Rapport runs in `development`, because its test environment never runs background jobs.

The test needs both checkouts with their gems installed, plus `curl` and `python3`. It is not part of `scripts/accept.sh`, which stays self-contained.

## Using it from an app

Copy `schemas/` and the `fixtures/` you need into the app's test suite, pinned to a commit of this repo. Then test that the app:

1. emits payloads that validate,
2. accepts every valid fixture,
3. rejects every invalid fixture, and
4. reproduces every signing vector.

See [SPEC.md §13](SPEC.md#13-conformance).

## License

[MIT](LICENSE)
