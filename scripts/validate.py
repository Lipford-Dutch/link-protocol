#!/usr/bin/env python3
"""Link v1 acceptance validator.

Checks, in order:
  1. every schemas/*.schema.json is a valid draft 2020-12 schema with the
     expected $schema and $id, and every closed-looking object schema says
     whether extra properties are allowed;
  2. every payload schema has at least one valid and one invalid fixture,
     and every fixture folder belongs to a schema;
  3. every fixtures/valid/<schema>/*.json passes its schema and the
     cross-field rules JSON Schema cannot express;
  4. every fixtures/invalid/<schema>/*.json fails;
  5. every Standard Webhooks vector in fixtures/signing/ re-derives its
     expected signature and verifies (or is rejected) exactly as stated.

Needs Python 3.9+ and jsonschema>=4.18 (scripts/accept.sh provides it).
Exit status 0 only when everything passes.
"""

from __future__ import annotations

import base64
import binascii
import hashlib
import hmac
import json
import sys
from importlib import metadata
from pathlib import Path

try:
    import jsonschema
    from jsonschema import Draft202012Validator, FormatChecker
    from referencing import Registry, Resource
    from referencing.jsonschema import DRAFT202012
except ImportError:  # pragma: no cover - accept.sh installs it
    sys.exit("validate.py needs jsonschema>=4.18; run it through scripts/accept.sh")

ROOT = Path(__file__).resolve().parent.parent
SCHEMAS = ROOT / "schemas"
FIXTURES = ROOT / "fixtures"
VECTORS = FIXTURES / "signing" / "standard-webhooks-vectors.json"
ID_BASE = "https://raw.githubusercontent.com/Lipford-Dutch/link-protocol/main/schemas/"
DRAFT = "https://json-schema.org/draft/2020-12/schema"
# Schemas that only hold shared $defs and are never a payload on their own.
LIBRARY_SCHEMAS = {"common"}
TOLERANCE_SECONDS = 300

failures: list[str] = []
passes = 0


def ok() -> None:
    global passes
    passes += 1


def fail(message: str) -> None:
    failures.append(message)


def load_json(path: Path):
    with path.open(encoding="utf-8") as handle:
        return json.load(handle)


def rel(path: Path) -> str:
    return str(path.relative_to(ROOT))


# --------------------------------------------------------------- 1. schemas

def walk_schema(node, where: str):
    """Yield (location, subschema) for every dict inside a schema document."""
    if isinstance(node, dict):
        yield where, node
        for key, value in node.items():
            yield from walk_schema(value, f"{where}/{key}")
    elif isinstance(node, list):
        for index, value in enumerate(node):
            yield from walk_schema(value, f"{where}/{index}")


def load_schemas() -> dict[str, dict]:
    schemas: dict[str, dict] = {}
    for path in sorted(SCHEMAS.glob("*.schema.json")):
        name = path.name.removesuffix(".schema.json")
        try:
            schema = load_json(path)
        except json.JSONDecodeError as error:
            fail(f"{rel(path)}: not JSON: {error}")
            continue
        if schema.get("$schema") != DRAFT:
            fail(f"{rel(path)}: $schema must be {DRAFT}")
        if schema.get("$id") != ID_BASE + path.name:
            fail(f"{rel(path)}: $id must be {ID_BASE + path.name}")
        try:
            Draft202012Validator.check_schema(schema)
        except jsonschema.SchemaError as error:
            fail(f"{rel(path)}: not a valid draft 2020-12 schema: {error.message}")
            continue
        for where, sub in walk_schema(schema, "#"):
            if sub.get("type") == "object" and "properties" in sub and "additionalProperties" not in sub:
                fail(f"{rel(path)} {where}: object schema with properties must declare additionalProperties")
        schemas[name] = schema
        ok()
    if not schemas:
        fail("no schemas found")
    return schemas


def build_registry(schemas: dict[str, dict]) -> Registry:
    resources = [(schema["$id"], Resource(contents=schema, specification=DRAFT202012)) for schema in schemas.values()]
    return Registry().with_resources(resources)


# ------------------------------------------------------- 3. semantic checks

def semantic_errors(document) -> list[str]:
    """Rules the spec states that JSON Schema cannot express."""
    errors: list[str] = []

    def visit(node, where):
        if isinstance(node, dict):
            if set(node) == {"done", "total"} and all(isinstance(node[k], int) for k in node):
                if node["done"] > node["total"]:
                    errors.append(f"{where}: progress done ({node['done']}) exceeds total ({node['total']})")
            for key, value in node.items():
                visit(value, f"{where}/{key}")
        elif isinstance(node, list):
            for index, value in enumerate(node):
                visit(value, f"{where}/{index}")

    visit(document, "#")

    # A preview answers the ref it was asked about, with the same type and id.
    if isinstance(document, dict) and isinstance(document.get("previews"), list):
        for index, item in enumerate(document["previews"]):
            if not isinstance(item, dict):
                continue
            ref, preview = item.get("ref") or {}, item.get("preview")
            if isinstance(preview, dict):
                if "type" in ref and (ref.get("type"), ref.get("id")) != (preview.get("type"), preview.get("id")):
                    errors.append(f"#/previews/{index}: preview type/id does not match the ref")
                if "url" in ref and ref["url"] != preview.get("url"):
                    errors.append(f"#/previews/{index}: preview url does not match the ref url")
    return errors


# ------------------------------------------------------------- 2-4. fixtures

def check_fixtures(schemas: dict[str, dict], registry: Registry) -> None:
    validators = {
        name: Draft202012Validator(schema, registry=registry, format_checker=FormatChecker())
        for name, schema in schemas.items()
    }
    payload_schemas = sorted(set(schemas) - LIBRARY_SCHEMAS)

    for kind in ("valid", "invalid"):
        folder = FIXTURES / kind
        known = {p.name for p in folder.iterdir() if p.is_dir()} if folder.exists() else set()
        for stray in sorted(known - set(payload_schemas)):
            fail(f"fixtures/{kind}/{stray}: no schemas/{stray}.schema.json")
        for name in payload_schemas:
            files = sorted((folder / name).glob("*.json")) if (folder / name).exists() else []
            if not files:
                fail(f"fixtures/{kind}/{name}: needs at least one {kind} fixture")
                continue
            for path in files:
                try:
                    document = load_json(path)
                except json.JSONDecodeError as error:
                    fail(f"{rel(path)}: not JSON: {error}")
                    continue
                schema_errors = sorted(validators[name].iter_errors(document), key=lambda e: list(e.absolute_path))
                rule_errors = semantic_errors(document)
                if kind == "valid":
                    if schema_errors or rule_errors:
                        details = [f"{'/'.join(map(str, e.absolute_path)) or '#'}: {e.message}" for e in schema_errors[:3]] + rule_errors
                        fail(f"{rel(path)}: expected valid, got: " + "; ".join(details))
                    else:
                        ok()
                else:
                    if schema_errors or rule_errors:
                        ok()
                    else:
                        fail(f"{rel(path)}: expected invalid, but it passed {name}.schema.json")


# --------------------------------------------------------------- 5. signing

SECRET_PREFIX = "whsec_"


def secret_key(secret: str) -> bytes:
    if not secret.startswith(SECRET_PREFIX):
        raise ValueError("secret must start with whsec_")
    return base64.b64decode(secret[len(SECRET_PREFIX):], validate=True)


def sign(secret: str, message_id: str, timestamp: str, body: bytes) -> str:
    signed = message_id.encode() + b"." + timestamp.encode() + b"." + body
    mac = hmac.new(secret_key(secret), signed, hashlib.sha256).digest()
    return "v1," + base64.b64encode(mac).decode()


def verify(secret: str, headers: dict, body: bytes, now: int) -> tuple[bool, str | None]:
    """Reference receiver: returns (valid, Link v1 error code)."""
    message_id = headers.get("webhook-id", "")
    timestamp = headers.get("webhook-timestamp", "")
    signature_header = headers.get("webhook-signature", "")
    if not message_id or not signature_header:
        return False, "signature_invalid"
    if not timestamp.isdigit():
        return False, "timestamp_out_of_window"
    if abs(now - int(timestamp)) > TOLERANCE_SECONDS:
        return False, "timestamp_out_of_window"
    expected = sign(secret, message_id, timestamp, body).split(",", 1)[1].encode()
    for entry in signature_header.split(" "):
        version, _, value = entry.partition(",")
        if version == "v1" and hmac.compare_digest(value.encode(), expected):
            return True, None
    return False, "signature_invalid"


def check_vectors(schemas: dict[str, dict], registry: Registry) -> None:
    if not VECTORS.exists():
        fail(f"{rel(VECTORS)}: missing")
        return
    document = load_json(VECTORS)
    if document.get("tolerance_seconds") != TOLERANCE_SECONDS:
        fail(f"{rel(VECTORS)}: tolerance_seconds must be {TOLERANCE_SECONDS}")
    vectors = document.get("vectors") or []
    if not vectors:
        fail(f"{rel(VECTORS)}: no vectors")
    seen_valid = seen_invalid = False
    for vector in vectors:
        name = vector.get("name", "?")
        where = f"{rel(VECTORS)} [{name}]"
        try:
            secret = vector["secret"]
            headers = vector["headers"]
            body = vector["body"].encode("utf-8")
            key = secret_key(secret)
        except (KeyError, ValueError, binascii.Error) as error:
            fail(f"{where}: malformed vector: {error}")
            continue
        if not 24 <= len(key) <= 64:
            fail(f"{where}: secret decodes to {len(key)} bytes; Standard Webhooks needs 24-64")
        derived = sign(secret, headers["webhook-id"], headers["webhook-timestamp"], body)
        if derived != vector["expected_signature"]:
            fail(f"{where}: expected_signature {vector['expected_signature']} but HMAC gives {derived}")
        else:
            ok()
        valid, reason = verify(secret, headers, body, int(vector["now"]))
        expect = vector["expect"]
        if (valid, reason) != (expect["valid"], expect.get("reason")):
            fail(f"{where}: expected valid={expect['valid']} reason={expect.get('reason')}, got valid={valid} reason={reason}")
        else:
            ok()
        seen_valid |= valid
        seen_invalid |= not valid
        body_schema = vector.get("body_schema")
        if body_schema:
            validator = Draft202012Validator(schemas[body_schema], registry=registry, format_checker=FormatChecker())
            errors = list(validator.iter_errors(json.loads(body)))
            if errors:
                fail(f"{where}: body does not match {body_schema}: {errors[0].message}")
            elif json.loads(body).get("id") != headers["webhook-id"]:
                fail(f"{where}: Link events must use the envelope id as webhook-id")
            else:
                ok()
    if not (seen_valid and seen_invalid):
        fail(f"{rel(VECTORS)}: needs both accepted and rejected vectors")


def main() -> int:
    schemas = load_schemas()
    registry = build_registry(schemas)
    check_fixtures(schemas, registry)
    check_vectors(schemas, registry)
    for message in failures:
        print(f"FAIL {message}")
    status = "FAILED" if failures else "OK"
    print(f"{status}: {passes} checks passed, {len(failures)} failed "
          f"({len(schemas)} schemas, jsonschema {metadata.version('jsonschema')})")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
