#!/usr/bin/env bash
# Link v1 acceptance gate. Worker, reviewer and CI all run exactly this.
#   bash scripts/accept.sh
# Validates every schema, every valid and invalid fixture, and every
# Standard Webhooks signing vector. Needs python3 (3.9+); provides
# jsonschema itself (already installed, else via uv, else a local venv).
# Works with macOS bash 3.2.
set -euo pipefail

cd "$(dirname "$0")/.."
PYTHON="${PYTHON:-python3}"
REQUIREMENTS="scripts/requirements.txt"

echo "==> JSON syntax"
"$PYTHON" - <<'PY'
import json, pathlib, sys
bad = 0
files = sorted(p for p in pathlib.Path(".").rglob("*.json") if not any(part.startswith(".") for part in p.parts))
for path in files:
    try:
        json.loads(path.read_text(encoding="utf-8"))
    except Exception as error:  # noqa: BLE001
        print(f"FAIL {path}: {error}")
        bad += 1
print(f"{len(files) - bad}/{len(files)} JSON files parse")
sys.exit(1 if bad else 0)
PY

has_jsonschema() {
  "$PYTHON" - <<'PY' 2>/dev/null
import sys
from importlib import metadata
import referencing  # noqa: F401  (jsonschema >= 4.18)
major, minor = (int(x) for x in metadata.version("jsonschema").split(".")[:2])
sys.exit(0 if (major, minor) >= (4, 18) else 1)
PY
}

echo "==> Schemas, fixtures and signing vectors"
if has_jsonschema; then
  "$PYTHON" scripts/validate.py
elif command -v uv >/dev/null 2>&1; then
  uv run --quiet --no-project --with-requirements "$REQUIREMENTS" python scripts/validate.py
else
  VENV=".venv-accept"
  if [ ! -x "$VENV/bin/python" ]; then
    "$PYTHON" -m venv "$VENV"
    "$VENV/bin/python" -m pip install --quiet --disable-pip-version-check -r "$REQUIREMENTS"
  fi
  "$VENV/bin/python" scripts/validate.py
fi
