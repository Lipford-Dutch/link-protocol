# Lipford-Dutch Link v1 Protocol

Shared specification, JSON Schemas, and test vectors for opt-in cross-app integration across the Lipford-Dutch suite (Rapport, Cairn, Datum, Techat, Penciled, OnQ).

This repository has no runtime code. Each app implements Link v1 itself and tests against the files here, so every app works from the same machine-checked contract.

- **[SPEC.md](SPEC.md)**: the protocol. Covers core invariants, discovery, pairing, the connection lifecycle, previews, signed events with a pull feed, scopes, errors, and the `rapport <-> cairn` profile.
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

## Using it from an app

Copy `schemas/` and the `fixtures/` you need into the app's test suite, pinned to a commit of this repo. Then test that the app:

1. emits payloads that validate,
2. accepts every valid fixture,
3. rejects every invalid fixture, and
4. reproduces every signing vector.

See [SPEC.md §12](SPEC.md#12-conformance).

## License

[MIT](LICENSE)
