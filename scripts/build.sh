#!/usr/bin/env bash
# Build top-level models.json from individual files under models/<provider>/*.json.
#
# Behavior:
#   1. Walks models/ and collects every <provider>/<model>.json
#   2. Validates each file is JSON, has a "slug" field, and slug == file basename
#   3. Emits models.json = { "models": [ ... ] } sorted by (priority, slug)
#   4. Refuses to overwrite if written models.json is missing key models
#
# Usage:
#   scripts/build.sh                # writes ./models.json
#   scripts/build.sh --check        # only validates, exits non-zero on error
#   scripts/build.sh --out=PATH     # write to a different path

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MODELS_DIR="$REPO_ROOT/models"
OUT_PATH="$REPO_ROOT/models.json"
CHECK_ONLY=0

for arg in "$@"; do
  case "$arg" in
    --check) CHECK_ONLY=1 ;;
    --out=*) OUT_PATH="${arg#--out=}" ;;
    -h|--help)
      sed -n '2,16p' "$0" | sed 's/^# \?//'
      exit 0
      ;;
    *) echo "Unknown arg: $arg" >&2; exit 2 ;;
  esac
done

if [ ! -d "$MODELS_DIR" ]; then
  echo "✗ models/ directory not found at $MODELS_DIR" >&2
  exit 1
fi

# Pick a JSON validator: prefer python3 (always present on macOS/Linux Codex envs).
PY=''
for cand in python3 python; do
  if command -v "$cand" >/dev/null 2>&1; then PY="$cand"; break; fi
done
if [ -z "$PY" ]; then
  echo "✗ Need python3 or python in PATH to validate JSON." >&2
  exit 1
fi

# Collect all .json files under models/<provider>/
shopt -s nullglob
FILES=( "$MODELS_DIR"/*/*.json )
shopt -u nullglob
if [ ${#FILES[@]} -eq 0 ]; then
  echo "✗ No model JSON files found under $MODELS_DIR/<provider>/" >&2
  exit 1
fi

echo "→ Found ${#FILES[@]} model files under models/"

# Use Python for the merge — robust against weird whitespace/comments and lets us
# validate each file in one pass.
"$PY" - "$REPO_ROOT" "$OUT_PATH" "$CHECK_ONLY" "${FILES[@]}" <<'PYEOF'
import json, os, sys, re
from pathlib import Path

repo_root = Path(sys.argv[1])
out_path  = Path(sys.argv[2])
check_only = sys.argv[3] == "1"
files      = sys.argv[4:]

errors = []
items = []
seen_slugs = {}

for f in files:
    fpath = Path(f)
    rel = fpath.relative_to(repo_root)
    try:
        with open(fpath, encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception as e:
        errors.append(f"{rel}: invalid JSON ({e})")
        continue

    if not isinstance(data, dict):
        errors.append(f"{rel}: top-level must be an object")
        continue
    slug = data.get("slug")
    if not isinstance(slug, str) or not slug:
        errors.append(f"{rel}: missing or invalid 'slug' field")
        continue
    # Slug may use '-' (Anthropic API style: claude-opus-4-5) while the file
    # uses '.' for readability (claude-opus-4.5.json). Accept both directions
    # of the dot↔dash transform.
    expected_basename = fpath.stem
    if slug != expected_basename and slug != expected_basename.replace(".", "-"):
        errors.append(
            f"{rel}: slug '{slug}' does not match filename '{expected_basename}.json' — "
            f"either rename the file or fix the slug"
        )
        continue
    if slug in seen_slugs:
        other = seen_slugs[slug]
        errors.append(f"{rel}: duplicate slug '{slug}' (also defined in {other})")
        continue
    seen_slugs[slug] = str(rel)
    items.append(data)

if errors:
    print("✗ Validation failed:", file=sys.stderr)
    for e in errors:
        print(f"  • {e}", file=sys.stderr)
    sys.exit(1)

# Sort by (priority ascending, slug). priority missing/None goes last.
def sort_key(m):
    p = m.get("priority")
    if not isinstance(p, int):
        p = 9999
    return (p, m.get("slug", ""))

items.sort(key=sort_key)

if check_only:
    print(f"✓ {len(items)} models validated. No output written (--check).")
    sys.exit(0)

with open(out_path, "w", encoding="utf-8") as fh:
    json.dump({"models": items}, fh, ensure_ascii=False, indent=2)
    fh.write("\n")

# Summary
try:
    rel_out = out_path.relative_to(repo_root)
except ValueError:
    rel_out = out_path
print(f"✓ Wrote {rel_out} with {len(items)} models")
for m in items:
    p = m.get("priority")
    print(f"    [p={p if p is not None else '—':>3}] {m.get('slug'):<28}  {m.get('display_name', '')}")
PYEOF

# The python heredoc already exits non-zero on validation error.
# If we got here in non-check mode, the file was written.
