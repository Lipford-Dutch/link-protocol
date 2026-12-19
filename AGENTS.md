# AGENTS.md

Zero-runtime-code specification, JSON Schema, and test-vector repository for Lipford-Dutch Link v1.

See `../dotfiles/projects.POLICY.md` for shared project rules.

## Status

Link v1 Draft 1 covers the `rapport <-> cairn` pilot (Decision 2A). No app has shipped it yet. Tracking issues: Lipford-Dutch/rapport#86, cairn#64, datum#75, onq#47.

## Layout

- `SPEC.md`: the authoritative protocol text. Its §13 lists the open items.
- `schemas/*.schema.json`: draft 2020-12 schemas. Each `$id` is `https://raw.githubusercontent.com/Lipford-Dutch/link-protocol/main/schemas/<file>`. Shared definitions live in `common.schema.json`.
- `fixtures/valid/<schema>/`, `fixtures/invalid/<schema>/`: every payload schema needs at least one of each. Name each file after what it tests.
- `fixtures/signing/standard-webhooks-vectors.json`: signing vectors. Never edit an `expected_signature` by hand to make a vector pass.
- `scripts/accept.sh`: the only gate. Workers, reviewers and CI all run it.

## Rules

- Keep the repository free of application code. The only code is the validator in `scripts/`.
- A change to the wire contract updates `SPEC.md`, the schema, and the fixtures in the same commit.
- Every object schema with `properties` declares `additionalProperties`. The validator enforces this.
- Fixtures use example.com origins and published test secrets only.
