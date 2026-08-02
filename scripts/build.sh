#!/usr/bin/env bash
# Build top-level models.json from individual files under models/<provider>/*.json.
#
# Behavior:
#   1. Walks models/ and collects every <provider>/<model>.json
#   2. Validates each file is JSON, has a "slug" field, slug matches filename
#      (with a tolerance for Anthropic's dot↔dash convention: claude-opus-4.5.json
#      ↔ slug claude-opus-4-5), and no duplicate slugs
#   3. Emits models.json = { "models": [ ... ] } sorted by (priority, slug)
#   4. Applies a visibility transform before writing (--visibility flag)
#
# Visibility modes (controls which models show up in Codex's /model picker):
#   core   (default) — priority ≤ 2 stays "list"; priority ≥ 3 becomes
#                       "experimental" (still usable via `model = "<slug>"` in
#                       config.toml, but hidden from the picker)
#   full           — every model keeps whatever visibility its JSON declares
#   preserve       — alias for "full"
#
# Per-file opt-out: add `"_visibility_pinned": true` to a model file to keep
# its declared visibility even in core mode.
#
# Usage:
#   scripts/build.sh                       # core, writes ./models.json
#   scripts/build.sh --visibility=full     # keep all "list"
#   scripts/build.sh --threshold=3         # core but with a different cutoff
#   scripts/build.sh --check               # only validate, don't write
#   scripts/build.sh --out=PATH            # write to a different path

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MODELS_DIR="$REPO_ROOT/models"
OUT_PATH="$REPO_ROOT/models.json"
CHECK_ONLY=0
VISIBILITY_MODE="core"
LIST_THRESHOLD=2   # priority ≤ this stays "list" in core mode

usage() {
  sed -n '2,28p' "$0" | sed 's/^# \?//'
}

for arg in "$@"; do
  case "$arg" in
    --check)               CHECK_ONLY=1 ;;
    --out=*)               OUT_PATH="${arg#--out=}" ;;
    --visibility=core)     VISIBILITY_MODE="core" ;;
    --visibility=full)     VISIBILITY_MODE="full" ;;
    --visibility=preserve) VISIBILITY_MODE="full" ;;
    --threshold=*)
      LIST_THRESHOLD="${arg#--threshold=}"
      if ! [[ "$LIST_THRESHOLD" =~ ^[0-9]+$ ]]; then
        echo "✗ --threshold must be a non-negative integer" >&2
        exit 2
      fi
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $arg" >&2; usage; exit 2 ;;
  esac
done

if [ ! -d "$MODELS_DIR" ]; then
  echo "✗ models/ directory not found at $MODELS_DIR" >&2
  exit 1
fi

PY=''
for cand in python3 python; do
  if command -v "$cand" >/dev/null 2>&1; then PY="$cand"; break; fi
done
if [ -z "$PY" ]; then
  echo "✗ Need python3 or python in PATH to validate JSON." >&2
  exit 1
fi

shopt -s nullglob
FILES=( "$MODELS_DIR"/*/*.json )
shopt -u nullglob
if [ ${#FILES[@]} -eq 0 ]; then
  echo "✗ No model JSON files found under $MODELS_DIR/<provider>/" >&2
  exit 1
fi

echo "→ Found ${#FILES[@]} model files under models/"

"$PY" - "$REPO_ROOT" "$OUT_PATH" "$CHECK_ONLY" \
       "$VISIBILITY_MODE" "$LIST_THRESHOLD" "${FILES[@]}" <<'PYEOF'
import json, os, sys
from pathlib import Path

repo_root      = Path(sys.argv[1])
out_path       = Path(sys.argv[2])
check_only     = sys.argv[3] == "1"
visibility_mode = sys.argv[4]
list_threshold  = int(sys.argv[5])
files           = sys.argv[6:]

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

# Sort by (priority ascending, slug). Missing/non-int priority goes last.
def sort_key(m):
    p = m.get("priority")
    if not isinstance(p, int):
        p = 9999
    return (p, m.get("slug", ""))

items.sort(key=sort_key)

# --- Visibility transform ---
# In core mode, anything with priority > threshold gets bumped to "experimental"
# unless the JSON already declares it as something else (e.g. "hidden").
# We also honor a "manual" opt-out: if the JSON has a "_visibility_pinned": true
# field, leave the entry alone regardless of mode.
list_count = 0
experimental_count = 0
hidden_count = 0
for m in items:
    pinned = m.pop("_visibility_pinned", False)
    if pinned or visibility_mode == "full":
        pass  # leave as-is
    else:
        # core mode: re-derive visibility from priority
        priority = m.get("priority")
        if isinstance(priority, int) and priority > list_threshold:
            m["visibility"] = "experimental"

    v = m.get("visibility", "list")
    if v == "list":          list_count += 1
    elif v == "experimental": experimental_count += 1
    elif v == "hidden":       hidden_count += 1

if check_only:
    print(f"✓ {len(items)} models validated ({list_count} list, "
          f"{experimental_count} experimental, {hidden_count} hidden). "
          f"No output written (--check).")
    sys.exit(0)

with open(out_path, "w", encoding="utf-8") as fh:
    json.dump({"models": items}, fh, ensure_ascii=False, indent=2)
    fh.write("\n")

# Summary
try:
    rel_out = out_path.relative_to(repo_root)
except ValueError:
    rel_out = out_path
print(f"✓ Wrote {rel_out} with {len(items)} models "
      f"({list_count} list / {experimental_count} experimental / {hidden_count} hidden)")
print(f"  visibility mode: {visibility_mode}" + (f" (list threshold = priority ≤ {list_threshold})" if visibility_mode == "core" else ""))
print()
for m in items:
    p = m.get("priority")
    v = m.get("visibility", "list")
    v_marker = {"list": "list        ", "experimental": "experimental", "hidden": "hidden      "}.get(v, v)
    print(f"    [p={p if p is not None else '—':>3}] [{v_marker}] {m.get('slug'):<28}  {m.get('display_name', '')}")
PYEOF
