#!/usr/bin/env bash
# Regenerate the model table & detail sections in README.md from the files
# under models/<provider>/*.json.
#
# Marks (must already exist in README.md):
#   <!-- BEGIN: MODELS_TABLE  -->  ...  <!-- END: MODELS_TABLE  -->
#   <!-- BEGIN: MODELS_DETAIL -->  ...  <!-- END: MODELS_DETAIL -->
#
# Anything outside the markers is left untouched, so the rest of the README
# can be edited by hand.
#
# Usage:
#   scripts/update-readme.sh                 # updates README.md in repo root
#   scripts/update-readme.sh --check         # exit 1 if README is out of date
#   scripts/update-readme.sh --stdout        # print the new README, don't write

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MODELS_DIR="$REPO_ROOT/models"
README="$REPO_ROOT/README.md"
CHECK_ONLY=0
WRITE_STDOUT=0

for arg in "$@"; do
  case "$arg" in
    --check)   CHECK_ONLY=1 ;;
    --stdout)  WRITE_STDOUT=1 ;;
    -h|--help)
      sed -n '2,16p' "$0" | sed 's/^# \?//'
      exit 0
      ;;
    *) echo "Unknown arg: $arg" >&2; exit 2 ;;
  esac
done

PY=''
for cand in python3 python; do
  if command -v "$cand" >/dev/null 2>&1; then PY="$cand"; break; fi
done
[ -n "$PY" ] || { echo "✗ Need python3 or python in PATH." >&2; exit 1; }

# Run the generator.
"$PY" - "$REPO_ROOT" "$MODELS_DIR" "$README" "$CHECK_ONLY" "$WRITE_STDOUT" <<'PYEOF'
import json, os, re, sys
from pathlib import Path

repo_root      = Path(sys.argv[1])
models_dir     = Path(sys.argv[2])
readme_path    = Path(sys.argv[3])
check_only     = sys.argv[4] == "1"
write_stdout   = sys.argv[5] == "1"

# -------- 1. collect models --------

# We read TWO sources:
#   - models/<provider>/*.json  : canonical, source of truth for fields like
#     slug/display_name/description/...  This is what contributors edit.
#   - models.json                : the assembled catalog (with any build-time
#     transforms applied, e.g. visibility bumped to "experimental" for high
#     priority in core mode).  This is what we render in README.
#
# The merge: for each (provider, slug) in the catalog, copy the source-file
# fields and overlay the catalog's visibility (so it reflects the actual
# transformed value rather than the source-of-truth value).

# Step 1: index the source files by slug.
errors = []
source_by_slug = {}  # slug -> (provider, data, relpath)
for fpath in sorted(models_dir.glob("*/*.json")):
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
        errors.append(f"{rel}: missing slug")
        continue
    expected = fpath.stem
    if slug != expected and slug != expected.replace(".", "-"):
        errors.append(f"{rel}: slug '{slug}' does not match filename '{expected}.json'")
        continue
    provider = fpath.parent.name
    source_by_slug[slug] = (provider, data, rel)

if errors:
    print("✗ Model files invalid:", file=sys.stderr)
    for e in errors:
        print(f"  • {e}", file=sys.stderr)
    sys.exit(1)

# Step 2: load the catalog and merge.
catalog_path = repo_root / "models.json"
if not catalog_path.exists():
    print(f"✗ {catalog_path.relative_to(repo_root)} not found. Run: bash scripts/build.sh",
          file=sys.stderr)
    sys.exit(1)
with open(catalog_path, encoding="utf-8") as fh:
    catalog = json.load(fh)

items = []
seen_slugs = set()
for m in catalog.get("models", []):
    slug = m.get("slug")
    if slug in seen_slugs:
        continue
    seen_slugs.add(slug)
    src = source_by_slug.get(slug)
    if not src:
        # Source file was deleted between build & update — skip rather than fail
        continue
    provider, src_data, _rel = src
    # Use the source-of-truth data (most fields) but overlay the catalog's
    # visibility, which is the post-build value.
    merged = dict(src_data)
    merged["visibility"] = m.get("visibility", merged.get("visibility", "list"))
    items.append((provider, slug, merged))

# Sort by (priority asc, slug).
def sort_key(t):
    p = t[2].get("priority")
    if not isinstance(p, int):
        p = 9999
    return (p, t[1])

items.sort(key=sort_key)

# -------- 2. generate the table --------

def fmt_int(n):
    if not isinstance(n, int):
        return str(n)
    return f"{n:,}"

table_lines = [
    "| # | Slug | Display Name | Provider | Context | Reasoning | Priority |",
    "| --- | --- | --- | --- | --- | --- | --- | --- |",
]
for i, (provider, slug, m) in enumerate(items, 1):
    ctx = fmt_int(m.get("context_window", "—"))
    levels = ", ".join(r.get("effort", "?") for r in (m.get("supported_reasoning_levels") or [])) or "—"
    priority = m.get("priority", "—")
    table_lines.append(
        f"| {i} | [`{slug}`](models/{provider}/{m.get('_filename', slug)}.json) | "
        f"{m.get('display_name', '—')} | `{provider}` | {ctx} | {levels} | {priority} |"
    )

# We need the actual file basenames (which may differ from slug due to . vs -).
# Rebuild the list with the basename carried in.
table_lines = []
table_lines.append("| # | Slug | Display Name | Provider | Context | Reasoning | Priority | Picker |")
table_lines.append("| --- | --- | --- | --- | --- | --- | --- | --- |")
for i, (provider, slug, m) in enumerate(items, 1):
    # Find the actual file under this provider dir to grab the basename.
    candidates = list((repo_root / "models" / provider).glob("*.json"))
    fname = None
    for c in candidates:
        try:
            with open(c, encoding="utf-8") as fh:
                d = json.load(fh)
            if d.get("slug") == slug:
                fname = c.name
                break
        except Exception:
            continue
    if fname is None:
        fname = f"{slug}.json"
    ctx = fmt_int(m.get("context_window", "—"))
    levels = ", ".join(r.get("effort", "?") for r in (m.get("supported_reasoning_levels") or [])) or "—"
    priority = m.get("priority", "—")
    visibility = m.get("visibility", "list")
    picker = {
        "list": "✅ list",
        "experimental": "👁 exp",
        "hidden": "🚫 hidden",
    }.get(visibility, visibility)
    table_lines.append(
        f"| {i} | [`{slug}`](models/{provider}/{fname}) | "
        f"{m.get('display_name', '—')} | `{provider}` | {ctx} | {levels} | {priority} | {picker} |"
    )

table_block = "\n".join(table_lines) + "\n"

# -------- 3. generate the per-model detail --------

detail_blocks = []
current_provider = None
for provider, slug, m in items:
    if provider != current_provider:
        # Anchor target for the provider.
        anchor = provider
        detail_blocks.append(f"\n#### `{provider}` provider\n")
        detail_blocks.append(f"All models under this provider share the same `[model_providers.{provider}]` block (base_url / wire_api). When you switch to a model from this provider via `scripts/install.sh`, that block is created/updated automatically.\n")
        current_provider = provider

    display = m.get("display_name", slug)
    desc = m.get("description", "")
    priority = m.get("priority", "—")
    fname = None
    for c in (repo_root / "models" / provider).glob("*.json"):
        try:
            with open(c, encoding="utf-8") as fh:
                d = json.load(fh)
            if d.get("slug") == slug:
                fname = c.name
                break
        except Exception:
            continue
    if fname is None:
        fname = f"{slug}.json"
    file_url = f"models/{provider}/{fname}"

    # Field table
    fields = []
    if desc:
        fields.append(("Description", desc))
    fields.append(("Slug", f"`{slug}`"))
    fields.append(("Display name", display))
    fields.append(("Provider", f"`{provider}`"))
    fields.append(("Priority", str(priority)))
    if isinstance(m.get("context_window"), int):
        fields.append(("Context window", f"{fmt_int(m['context_window'])} tokens"))
    if isinstance(m.get("max_context_window"), int):
        fields.append(("Max context", f"{fmt_int(m['max_context_window'])} tokens"))
    if isinstance(m.get("effective_context_window_percent"), int):
        fields.append(("Effective context %", f"{m['effective_context_window_percent']}%"))
    if m.get("input_modalities"):
        fields.append(("Input modalities", ", ".join(f"`{x}`" for x in m["input_modalities"])))
    if isinstance(m.get("default_reasoning_level"), str):
        fields.append(("Default reasoning", f"`{m['default_reasoning_level']}`"))
    if m.get("supported_reasoning_levels"):
        rows = m["supported_reasoning_levels"]
        lvl = ", ".join(f"`{r.get('effort','?')}`" for r in rows)
        fields.append(("Reasoning levels", lvl))
    if m.get("shell_type"):
        fields.append(("Shell type", f"`{m['shell_type']}`"))
    if m.get("minimal_client_version"):
        fields.append(("Min Codex client", m["minimal_client_version"]))
    if m.get("supports_parallel_tool_calls") is not None:
        fields.append(("Parallel tool calls", "yes" if m["supports_parallel_tool_calls"] else "no"))
    if m.get("supports_image_detail_original") is not None:
        fields.append(("Image detail original", "yes" if m["supports_image_detail_original"] else "no"))
    if m.get("support_verbosity") is not None:
        fields.append(("Verbosity control", "yes" if m["support_verbosity"] else "no"))

    detail_blocks.append(f"\n##### `{slug}`\n")
    detail_blocks.append(f"**{display}** · priority {priority} · [JSON file]({file_url})\n")
    detail_blocks.append("\n| Field | Value |\n| --- | --- |")
    for k, v in fields:
        # Escape pipes in value so markdown table stays valid.
        v_esc = str(v).replace("|", "\\|").replace("\n", " ")
        detail_blocks.append(f"| {k} | {v_esc} |")
    detail_blocks.append("")  # blank line after the table

detail_block = "\n".join(detail_blocks).rstrip() + "\n"

# -------- 4. splice into README.md --------

if not readme_path.exists():
    print(f"✗ README not found at {readme_path}. Create it first with the BEGIN/END markers.", file=sys.stderr)
    sys.exit(1)

text = readme_path.read_text(encoding="utf-8")

def replace_section(text, begin_marker, end_marker, new_content):
    pat = re.compile(
        re.escape(begin_marker) + r".*?" + re.escape(end_marker),
        re.DOTALL,
    )
    # Check markers exist *before* attempting a replacement. `re.sub` is happy
    # to do a literal no-op when the new content happens to equal what's
    # already in the file (e.g. README is already up to date), so we can't
    # use `new == text` as a "markers missing" signal.
    if pat.search(text) is None:
        return text, False
    repl = f"{begin_marker}\n\n{new_content}\n{end_marker}"
    new = pat.sub(repl, text, count=1)
    return new, True

table_marker_begin = "<!-- BEGIN: MODELS_TABLE -->"
table_marker_end   = "<!-- END: MODELS_TABLE -->"
detail_marker_begin = "<!-- BEGIN: MODELS_DETAIL -->"
detail_marker_end   = "<!-- END: MODELS_DETAIL -->"

text, ok_table  = replace_section(text, table_marker_begin,  table_marker_end,  table_block.rstrip())
text, ok_detail = replace_section(text, detail_marker_begin, detail_marker_end, detail_block.rstrip())

if not ok_table:
    print(f"✗ Markers not found in README.md:\n    {table_marker_begin} ... {table_marker_end}", file=sys.stderr)
    sys.exit(1)
if not ok_detail:
    print(f"✗ Markers not found in README.md:\n    {detail_marker_begin} ... {detail_marker_end}", file=sys.stderr)
    sys.exit(1)

if check_only:
    # Compare against current file.
    current = readme_path.read_text(encoding="utf-8")
    if current == text:
        print(f"✓ README.md is up to date ({len(items)} models).")
        sys.exit(0)
    else:
        print(f"✗ README.md is out of date. Run: bash scripts/update-readme.sh", file=sys.stderr)
        sys.exit(1)

if write_stdout:
    sys.stdout.write(text)
else:
    readme_path.write_text(text, encoding="utf-8")
    print(f"✓ Updated {readme_path.relative_to(repo_root)} with {len(items)} models "
          f"({len(set(p for p,_,_ in items))} providers).")
PYEOF
