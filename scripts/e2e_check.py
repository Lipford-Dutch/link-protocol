#!/usr/bin/env python3
"""Checks one JSON document captured by scripts/e2e-rapport-cairn.sh.

    python scripts/e2e_check.py <schema> <file> [<schema> ...]

<schema> is a name under schemas/ without .schema.json, e.g. "discovery".
With several schemas the document must pass every one (an event against
"event-envelope" and then "rapport-cairn-events"). The schema name
"events-page+rapport-cairn-events" checks a pull-feed page and then each
event in it against the profile.

Uses the same schema loading, $ref registry and cross-field rules as
scripts/validate.py. Prints nothing and exits 0 when the document passes;
prints every problem and exits 1 otherwise.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import validate  # noqa: E402  (same directory)
from jsonschema import Draft202012Validator, FormatChecker  # noqa: E402


def problems(schema_name: str, document, schemas, registry) -> list[str]:
    if schema_name not in schemas:
        return [f"no schema named {schema_name}"]
    validator = Draft202012Validator(schemas[schema_name], registry=registry, format_checker=FormatChecker())
    found = [
        f"{schema_name} {'/'.join(str(p) for p in error.absolute_path) or '#'}: {error.message}"
        for error in validator.iter_errors(document)
    ]
    found += [f"{schema_name} {message}" for message in validate.semantic_errors(document)]
    return found


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    *schema_names, path = argv
    schemas = validate.load_schemas()
    if validate.failures:
        print("\n".join(validate.failures))
        return 1
    registry = validate.build_registry(schemas)
    try:
        document = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        print(f"{path}: not JSON: {error}")
        return 1

    found: list[str] = []
    for name in schema_names:
        if name == "events-page+rapport-cairn-events":
            found += problems("events-page", document, schemas, registry)
            for index, event in enumerate(document.get("events", []) if isinstance(document, dict) else []):
                found += [f"events/{index}: {p}" for p in problems("rapport-cairn-events", event, schemas, registry)]
        else:
            found += problems(name, document, schemas, registry)
    for message in found:
        print(f"{path}: {message}")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
