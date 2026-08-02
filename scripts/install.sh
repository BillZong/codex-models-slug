#!/usr/bin/env bash
# Codex Multi-Provider Setup — install/manage models from the repo's models.json
#
# Behavior modeled after the DeepSeek setup script (https://cdn.deepseek.com/api-docs/codex-deepseek-setup.sh):
#   • Menu-driven: pick a model, restore, or list
#   • First install: backup config.toml, write models.json, patch config.toml
#   • Switch model later: only touch the top-level `model` field
#   • Restore: revert to the pre-install state
#
# Differences vs the DeepSeek script:
#   • Reads every model from the repo's models.json — no hardcoded list
#   • Each model has a `provider` field; we register `[model_providers.<id>]` per install
#   • For Anthropic-family models, wire_api defaults to "anthropic" (Anthropic SDK);
#     everything else defaults to "responses" (OpenAI-compatible)
#   • You can also add a brand-new custom provider (base_url + api key)
#
# Usage:
#   bash scripts/install.sh
#   bash <(curl -fsSL https://raw.githubusercontent.com/<owner>/<repo>/main/scripts/install.sh)

set -o pipefail

# Whole script is wrapped in { }: bash reads the entire file before executing,
# which avoids curl exiting with (23) write errors when the user hits Ctrl+C
# in the bash <(curl ...) scenario.
{

trap 'printf "\n已取消。\n"; exit 130' INT

SCRIPT_VERSION="0.1.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MODELS_JSON="$REPO_ROOT/models.json"

# All providers we know how to wire up. Each entry:
#   <id>|<default base url>|<wire_api: responses|anthropic>|<env var for key (optional)>
# When env var is set, we use it as `env_key` in the [model_providers.<id>] block,
# so the api key never lands in the TOML file.
PROVIDER_PRESETS=(
  "deepseek|https://api.deepseek.com/|responses|DEEPSEEK_API_KEY"
  "kimi|https://platform.kimi.ai/v1|responses|"
  "minimax|https://api.minimaxi.com/v1|responses|"
  "anthropic|https://api.anthropic.com|anthropic|ANTHROPIC_API_KEY"
  "openai|https://api.openai.com/v1|responses|OPENAI_API_KEY"
  "google|https://generativelanguage.googleapis.com/v1beta|responses|GOOGLE_API_KEY"
)

# ---------------------------------------------------------------- output helpers

if [ -t 1 ]; then
  C_RST=$'\033[0m'; C_B=$'\033[1m'; C_RED=$'\033[31m'
  C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_DIM=$'\033[2m'
else
  C_RST=''; C_B=''; C_RED=''; C_GRN=''; C_YEL=''; C_DIM=''
fi

info() { printf '%s\n' "$*"; }
ok()   { printf '%s✓%s %s\n' "$C_GRN" "$C_RST" "$*"; }
warn() { printf '%s!%s %s\n' "$C_YEL" "$C_RST" "$*"; }
die()  { printf '\n%s✗ %s%s\n' "$C_RED" "$*" "$C_RST" >&2; exit 1; }
head1(){ printf '\n%s%s%s\n' "$C_B" "$*" "$C_RST"; }

# Read user input. When stdin is a pipe, read stdin first; otherwise (or as a
# fallback when stdin was exhausted) read /dev/tty so curl|bash still works.
# If /dev/tty is also unavailable (e.g. running in a CI / non-interactive
# sandbox), just leave the answer empty — the caller will treat that as
# "invalid input" and exit gracefully rather than crashing.
read_tty() {
  local __var="$1" __prompt="$2" __ans='' __got=1
  if [ ! -t 0 ]; then
    printf '%s' "$__prompt"
    if IFS= read -r __ans; then __got=0; fi
  fi
  if [ "$__got" -ne 0 ] && { exec 3</dev/tty; } 2>/dev/null; then
    printf '%s' "$__prompt" >&3 2>/dev/null
    IFS= read -r __ans <&3 2>/dev/null || __ans=''
    exec 3<&-
  fi
  eval "$__var=\$__ans"
}

# ---------------------------------------------------------------- paths

CODEX_HOME_DIR="${CODEX_HOME:-$HOME/.codex}"
CONFIG_PATH="$CODEX_HOME_DIR/config.toml"
MODELS_PATH="$CODEX_HOME_DIR/models.json"
BACKUP_DIR="$CODEX_HOME_DIR/backup-codex-models"
BACKUP_CONFIG="$BACKUP_DIR/config.toml"
MANIFEST="$BACKUP_DIR/manifest.txt"
BACKUP_MODELS="$BACKUP_DIR/models.json"

# Catalog value (used in model_catalog_json). ~ is fine on macOS; with custom
# CODEX_HOME an absolute path is safer.
if [ -n "${CODEX_HOME:-}" ]; then
  CATALOG_VALUE="$MODELS_PATH"
else
  CATALOG_VALUE="~/.codex/models.json"
fi

# ---------------------------------------------------------------- arg check

if [ $# -gt 0 ]; then
  die "本脚本不接受命令行参数。
直接运行后按菜单选择即可。
  bash $0"
fi

# Locate a Python interpreter for JSON/TOML validation.
PY=''
for cand in python3 python; do
  if command -v "$cand" >/dev/null 2>&1; then PY="$cand"; break; fi
done
[ -n "$PY" ] || warn "未找到 python3，跳过 JSON/TOML 严格校验（仅做基础检查）"

# ---------------------------------------------------------------- models.json loader

# parse_provider_id <model>  → echoes the provider id
# Convention used in this repo: provider id = the directory name under models/
# (deepseek, kimi, anthropic, openai, google, minimax). For models that don't
# have a per-provider directory, fall back to guessing from the slug prefix.
parse_provider_id() {
  local m="$1"
  case "$m" in
    deepseek-*) printf 'deepseek' ;;
    kimi-*)     printf 'kimi' ;;
    MiniMax-*)  printf 'minimax' ;;
    claude-*)   printf 'anthropic' ;;
    gpt-*)      printf 'openai' ;;
    gemini-*)   printf 'google' ;;
    *)          printf '' ;;
  esac
}

# Look up the default base_url + wire_api for a provider id.
provider_preset() {
  local pid="$1" entry
  for entry in "${PROVIDER_PRESETS[@]}"; do
    if [ "${entry%%|*}" = "$pid" ]; then
      printf '%s' "$entry"
      return 0
    fi
  done
  return 1
}

# Build a compact summary string for a model. Echoes a single line like:
#   "ctx=1.0M  modalities=text+img  default_reasoning=high  visibility=list"
#   (fields the menu uses to render the row)
model_summary() {
  local slug="$1"
  "$PY" - "$MODELS_JSON" "$slug" <<'PYEOF' 2>/dev/null
import json, sys
path, slug = sys.argv[1], sys.argv[2]
def fmt_ctx(n):
    if not isinstance(n, int): return "—"
    if n >= 1_000_000: return f"{n/1_000_000:.1f}M"
    if n >= 1_000:     return f"{n/1_000:.0f}K"
    return str(n)
def fmt_mods(arr):
    if not arr: return "—"
    out = []
    for m in arr:
        m = m.lower()
        if m in ("text", "txt"):           out.append("text")
        elif m in ("image", "img"):        out.append("img")
        elif m in ("video", "vid"):        out.append("vid")
        elif m in ("audio", "aud"):        out.append("aud")
        else:                              out.append(m)
    return "+".join(out)
try:
    with open(path, encoding="utf-8") as f:
        d = json.load(f)
except Exception:
    print("\t".join(["—"]*4)); sys.exit(0)
for m in d.get("models", []):
    if m.get("slug") == slug:
        print("\t".join([
            fmt_ctx(m.get("context_window")),
            fmt_mods(m.get("input_modalities") or []),
            m.get("default_reasoning_level") or "—",
            m.get("visibility", "list"),
        ]))
        break
PYEOF
}

# Return a short description (single line, max ~90 chars).
model_description() {
  local slug="$1"
  "$PY" - "$MODELS_JSON" "$slug" <<'PYEOF' 2>/dev/null
import json, sys, textwrap
path, slug = sys.argv[1], sys.argv[2]
try:
    with open(path, encoding="utf-8") as f:
        d = json.load(f)
except Exception:
    sys.exit(0)
for m in d.get("models", []):
    if m.get("slug") == slug:
        dsc = m.get("description", "") or ""
        # Collapse whitespace, then wrap & take first line
        dsc = " ".join(dsc.split())
        if not dsc:
            print(""); sys.exit(0)
        wrapped = textwrap.wrap(dsc, width=90)
        print(wrapped[0] if wrapped else "")
        break
PYEOF
}

# List all model slugs in models.json, one per line, sorted by (priority, slug).
list_slugs() {
  "$PY" - "$MODELS_JSON" <<'PYEOF' 2>/dev/null
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    d = json.load(f)
for m in sorted(d.get("models", []), key=lambda x: (x.get("priority") if isinstance(x.get("priority"), int) else 9999, x.get("slug",""))):
    print(m.get("slug",""))
PYEOF
}

# Look up the provider directory for a given slug (e.g. "claude-opus-4-8" -> "anthropic").
slug_to_provider() {
  local slug="$1"
  case "$slug" in
    deepseek-*) printf 'deepseek' ;;
    kimi-*)     printf 'kimi' ;;
    MiniMax-*)  printf 'minimax' ;;
    claude-*)   printf 'anthropic' ;;
    gpt-*)      printf 'openai' ;;
    gemini-*)   printf 'google' ;;
    *)          printf '' ;;
  esac
}

# Read the slug list into SLUGS array (POSIX-portable; no mapfile).
SLUGS=()
while IFS= read -r s; do
  [ -n "$s" ] && SLUGS+=( "$s" )
done < <(list_slugs)
if [ ${#SLUGS[@]} -eq 0 ]; then
  # Will be reported later if MODELS_JSON is also missing.
  :
fi

# Slug we last installed (so the menu can preselect it).
LAST_SLUG=''
if [ -f "$MANIFEST" ]; then
  LAST_SLUG="$(grep -E '^model_slug=' "$MANIFEST" 2>/dev/null | head -1 | cut -d= -f2-)"
fi

# ---------------------------------------------------------------- detect client

detect_client() {
  command -v codex >/dev/null 2>&1 && return 0
  [ -d "/Applications/ChatGPT.app" ] && return 0
  [ -d "$HOME/Applications/ChatGPT.app" ] && return 0
  return 1
}

# ---------------------------------------------------------------- menu

head1 "Codex Multi-Provider Setup  v$SCRIPT_VERSION"
info "${C_DIM}Codex 目录: $CODEX_HOME_DIR${C_RST}"
info "${C_DIM}模型目录: $MODELS_JSON${C_RST}"

detect_client || die "未检测到 Codex CLI 或 ChatGPT 桌面客户端。
请先安装其中之一并运行一次，然后再执行本脚本：
  • Codex CLI:        npm install -g @openai/codex
  • ChatGPT 桌面客户端: https://chatgpt.com/download"

[ -f "$MODELS_JSON" ] || die "未找到 $MODELS_JSON。
请先在仓库根目录执行：bash scripts/build.sh"

[ -d "$CODEX_HOME_DIR" ] || die "Codex 配置目录不存在：$CODEX_HOME_DIR
客户端已安装但尚未运行过。请先运行一次 Codex / ChatGPT，
或设置 CODEX_HOME 环境变量后重试。"

# Build a numbered menu of all models, grouped by provider, with rich
# metadata per row. The user can toggle between "list only" (default) and
# "show all (including experimental)" with `L`.
if [ ${#SLUGS[@]} -eq 0 ]; then
  die "$MODELS_JSON 中没有可用模型，请先 bash scripts/build.sh 生成"
fi

# Snapshot of all model records as tab-separated lines, used to render the
# menu multiple times when the user toggles `L`. We compute it once and keep
# it as a simple "<slug>\t<ctx>\t<mods>\t<def_reason>\t<visibility>\t<desc>"
# array, one entry per model in the same order as SLUGS.
META=()
for s in "${SLUGS[@]}"; do
  ctx=''; mods=''; reason=''; vis=''; desc=''
  IFS=$'\t' read -r ctx mods reason vis < <(model_summary "$s" || true)
  desc="$(model_description "$s" || true)"
  META+=( "$ctx"$'\t'"$mods"$'\t'"$reason"$'\t'"$vis"$'\t'"$desc" )
done

# Decide which slugs are visible in the picker for a given visibility filter.
# VISIBLE_SLUGS / VISIBLE_META are rebuilt by render_menu.
SHOW_ALL=0   # 0 = list only, 1 = include experimental
RERENDER=1   # when toggled, the caller loops back to render the menu again

render_menu() {
  local idx n ctx mods reason vis desc provider cur_provider
  local list_n=0 exp_n=0
  VISIBLE_SLUGS=()
  VISIBLE_META=()
  idx=0
  for s in "${SLUGS[@]}"; do
    meta="${META[$idx]}"
    ctx="${meta%%$'\t'*}";     meta="${meta#*$'\t'}"
    mods="${meta%%$'\t'*}";    meta="${meta#*$'\t'}"
    reason="${meta%%$'\t'*}";  meta="${meta#*$'\t'}"
    vis="${meta%%$'\t'*}";     meta="${meta#*$'\t'}"
    desc="$meta"
    if [ "$SHOW_ALL" -eq 0 ] && [ "$vis" != "list" ]; then
      idx=$((idx+1)); continue
    fi
    VISIBLE_SLUGS+=( "$s" )
    VISIBLE_META+=( "$ctx"$'\t'"$mods"$'\t'"$reason"$'\t'"$vis"$'\t'"$desc" )
    if [ "$vis" = "experimental" ]; then
      exp_n=$((exp_n+1))
    else
      list_n=$((list_n+1))
    fi
    idx=$((idx+1))
  done

  info ""
  head1 "请选择要使用的模型"
  if [ "$SHOW_ALL" -eq 0 ] && [ "$exp_n" -gt 0 ]; then
    info "${C_DIM}  当前显示 list 模式的 ${#VISIBLE_SLUGS[@]} 个 model。"
    info "${C_DIM}  还有 $exp_n 个 experimental 未显示（按 L 切换）${C_RST}"
  elif [ "$SHOW_ALL" -eq 1 ]; then
    info "${C_DIM}  当前显示全部 ${#VISIBLE_SLUGS[@]} 个 model（list=$list_n, experimental=$exp_n）"
    info "${C_DIM}  按 L 切回仅 list 模式${C_RST}"
  fi
  info "${C_DIM}  字段: # | slug | ctx | modalities | def-reason | display name"
  info "${C_DIM}  第二行是描述。experimental 标签表示 Codex picker 不会显示，但本脚本可直接选用。${C_RST}"
  info ""

  # Render rows grouped by provider.
  idx=0
  n=0
  cur_provider=''
  for s in "${VISIBLE_SLUGS[@]}"; do
    meta="${VISIBLE_META[$idx]}"
    ctx="${meta%%$'\t'*}";     meta="${meta#*$'\t'}"
    mods="${meta%%$'\t'*}";    meta="${meta#*$'\t'}"
    reason="${meta%%$'\t'*}";  meta="${meta#*$'\t'}"
    vis="${meta%%$'\t'*}";     meta="${meta#*$'\t'}"
    desc="$meta"

    n=$((n+1))
    provider="$(slug_to_provider "$s")"
    if [ "$provider" != "$cur_provider" ]; then
      info "${C_DIM}── ${provider:-unknown} ──${C_RST}"
      cur_provider="$provider"
    fi

    # Marker: ● = currently active, ▼ = experimental
    if [ "$s" = "$LAST_SLUG" ]; then
      marker="${C_GRN}●${C_RST}"
    elif [ "$vis" = "experimental" ]; then
      marker="${C_DIM}▽${C_RST}"
    else
      marker=" "
    fi

    if [ "$vis" = "experimental" ]; then
      # dim the whole row (except the marker) for experimental
      printf "  %s%2d${C_RST}  %s %s%-22s${C_RST}  %s%-5s${C_RST}  %s%-13s${C_RST}  %s%-6s${C_RST}\n" \
        "$C_B" "$n" "$marker" "$C_DIM" "$s" "$C_DIM" "$ctx" "$C_DIM" "$mods" "$C_DIM" "$reason"
    else
      printf "  %s%2d${C_RST}  %s %-22s  %-5s  %-13s  %-6s\n" \
        "$C_B" "$n" "$marker" "$s" "$ctx" "$mods" "$reason"
    fi

    if [ -n "$desc" ]; then
      printf "        %s%s${C_RST}\n" "$C_DIM" "$desc"
    fi
    idx=$((idx+1))
  done

  info ""
  info "  ${C_B}A${C_RST}.  添加自定义 provider（base_url + api key + 已有 model）"
  if [ -d "$BACKUP_DIR" ]; then
    info "  ${C_B}R${C_RST}.  恢复默认 Codex 配置（删除本脚本写入的所有内容）"
  fi
  if [ "$SHOW_ALL" -eq 0 ] && [ "$exp_n" -gt 0 ]; then
    info "  ${C_B}L${C_RST}.  切换显示模式（也显示 experimental 隐藏项）"
  elif [ "$SHOW_ALL" -eq 1 ]; then
    info "  ${C_B}L${C_RST}.  切回仅 list 模式"
  fi
  info "  ${C_B}?${C_RST}.  输入编号直接选"
  info ""
}

CHOICE=''
ATTEMPT=0
while :; do
  render_menu
  read_tty CHOICE "输入编号 / A / R / L: "
  case "$CHOICE" in
    R|r) DO_RESTORE=1; break ;;
    A|a) DO_CUSTOM=1; break ;;
    L|l)
      if [ "$SHOW_ALL" -eq 0 ]; then SHOW_ALL=1; else SHOW_ALL=0; fi
      continue  # re-render the menu
      ;;
    '?'|h|help)
      info "  编号 = 选择对应 model"
      info "  A   = 临时添加自定义 provider（base_url + api key）"
      info "  R   = 还原到安装前的 config.toml"
      info "  L   = 切换 list-only ↔ 全部显示"
      info "  ?   = 显示这个帮助"
      continue
      ;;
    *)
      if [ -n "$CHOICE" ] && [ "$CHOICE" -ge 1 ] 2>/dev/null && [ "$CHOICE" -le "${#VISIBLE_SLUGS[@]}" ]; then
        SELECTED_SLUG="${VISIBLE_SLUGS[$((CHOICE-1))]}"
        break
      fi
      ;;
  esac
  ATTEMPT=$((ATTEMPT+1))
  [ "$ATTEMPT" -ge 3 ] && die "无效选择，已退出（未修改任何文件）。"
  warn "无效输入，请输入 1-${#VISIBLE_SLUGS[@]}、A、R、L 或 ?（输入 ? 看帮助）。"
done

# ---------------------------------------------------------------- restore

if [ "${DO_RESTORE:-0}" -eq 1 ]; then
  head1 "恢复默认 Codex 配置"
  [ -d "$BACKUP_DIR" ] || die "未找到备份目录：$BACKUP_DIR
没有可还原的内容——可能尚未安装过，或已经还原过了。"

  local_had_config=1
  if [ -f "$MANIFEST" ]; then
    grep -q '^original_config_existed=0$' "$MANIFEST" 2>/dev/null && local_had_config=0
  fi

  info ""
  info "将执行以下操作："
  n=1
  if [ "$local_had_config" -eq 1 ]; then
    [ -f "$BACKUP_CONFIG" ] || die "备份已损坏：缺少 $BACKUP_CONFIG"
    info "  $n. 删除当前 $CONFIG_PATH"; n=$((n+1))
    info "     ${C_YEL}（安装之后对该文件做的所有修改都会丢失）${C_RST}"
    info "  $n. 用备份恢复 config.toml"; n=$((n+1))
  else
    info "  $n. 删除 $CONFIG_PATH"; n=$((n+1))
  fi
  info "  $n. 删除 $MODELS_PATH"; n=$((n+1))
  info "  $n. 删除备份目录 $BACKUP_DIR"
  info ""

  ans=''
  read_tty ans "确认还原? 输入 y 继续，其它任意键取消: "
  case "$ans" in
    y|Y|yes|YES) ;;
    *) info "已取消，未做任何修改。"; exit 0 ;;
  esac

  rm -f "$MODELS_PATH"
  if [ "$local_had_config" -eq 1 ]; then
    cp "$BACKUP_CONFIG" "$CONFIG_PATH" || die "恢复 config.toml 失败"
    ok "config.toml 已恢复"
  else
    rm -f "$CONFIG_PATH"
    ok "config.toml 已删除（安装前不存在）"
  fi
  ok "models.json 已删除"
  rm -rf "$BACKUP_DIR"
  ok "备份目录已清理"
  info ""
  ok "还原完成，Codex 配置已回到安装前的状态。"
  exit 0
fi

# ---------------------------------------------------------------- fast path: already installed, just switch

# If a backup already exists from this script and the catalog is the same, we
# can take the fast path: only flip the top-level `model` field. This mirrors
# the deepseek script's behavior so the user can switch models without losing
# any other config they added.
if [ -d "$BACKUP_DIR" ] && [ -f "$MODELS_PATH" ]; then
  # Confirm models.json was written by us (contains at least one of our slugs).
  has_known_slug=0
  for s in "${SLUGS[@]}"; do
    if grep -q "\"$s\"" "$MODELS_PATH" 2>/dev/null; then
      has_known_slug=1
      break
    fi
  done
  if [ "$has_known_slug" -eq 1 ]; then
    head1 "切换默认模型 → $SELECTED_SLUG"
    info "${C_DIM}检测到本脚本的备份与 models.json 已就绪，仅更新 config.toml 的 model 字段。${C_RST}"

    if [ -f "$CONFIG_PATH" ]; then
      # Replace the `model = "..."` line in the top section.
      "$PY" - "$CONFIG_PATH" "$SELECTED_SLUG" <<'PYEOF'
import re, sys
path, new_model = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as f:
    text = f.read()
# Replace an existing top-level model = "..." line.
new_text, n = re.subn(r'^model\s*=\s*"[^"]*"', f'model = "{new_model}"', text, count=1, flags=re.M)
if n == 0:
    # No model line — insert at top of file.
    if text and not text.startswith("\n"):
        new_text = f'model = "{new_model}"\n\n' + text
    else:
        new_text = f'model = "{new_model}"\n' + text
with open(path, "w", encoding="utf-8") as f:
    f.write(new_text)
PYEOF
      ok "config.toml 已更新：model = \"$SELECTED_SLUG\""
    else
      # No config.toml yet — create a minimal one.
      printf 'model = "%s"\n' "$SELECTED_SLUG" > "$CONFIG_PATH"
      ok "已创建 config.toml：model = \"$SELECTED_SLUG\""
    fi

    # Update the manifest so restore knows what to undo.
    sed -i.bak "s/^model_slug=.*/model_slug=$SELECTED_SLUG/" "$MANIFEST" 2>/dev/null || true
    rm -f "$MANIFEST.bak"
    info ""
    info "如何确认已生效："
    info "  • Codex CLI：启动信息中显示 model: $SELECTED_SLUG"
    info ""
    info "${C_DIM}再次运行本脚本可切换模型或恢复默认配置。${C_RST}"
    exit 0
  fi
fi

# If models.json exists but was not written by us, refuse to clobber it.
if [ -f "$MODELS_PATH" ] && [ ! -d "$BACKUP_DIR" ]; then
  die "检测到已存在：
  $MODELS_PATH

该文件不是本脚本写入的（没有找到本脚本的备份目录 ${BACKUP_DIR}）。
为避免覆盖你自己的配置，请先备份该文件，然后重新运行：
  mv $MODELS_PATH ${MODELS_PATH}.manual.bak
  bash $0"
fi

# ---------------------------------------------------------------- first install: build provider block

PROVIDER_ID="$(parse_provider_id "$SELECTED_SLUG")"
if [ -z "$PROVIDER_ID" ]; then
  warn "未识别模型 $SELECTED_SLUG 属于哪个 provider，需要手动输入。"
  read_tty PROVIDER_ID "provider id（小写英文/数字，将作为 [model_providers.<id>] 的名字）: "
fi

PRESET="$(provider_preset "$PROVIDER_ID" || true)"
if [ -n "$PRESET" ]; then
  BASE_URL="$(printf '%s' "$PRESET" | cut -d'|' -f2)"
  WIRE_API="$(printf '%s' "$PRESET" | cut -d'|' -f3)"
  ENV_KEY_NAME="$(printf '%s' "$PRESET" | cut -d'|' -f4)"
else
  BASE_URL=''
  WIRE_API='responses'
  ENV_KEY_NAME=''
fi

head1 "首次安装（目标模型：${SELECTED_SLUG}）"

info ""
info "将创建以下 provider 配置："
info "  provider_id  = $PROVIDER_ID"
info "  wire_api     = $WIRE_API"
if [ -n "$BASE_URL" ]; then
  info "  base_url     = $BASE_URL"
else
  read_tty BASE_URL "base_url（例如 https://api.example.com/v1）: "
fi

# Resolve API key.
API_KEY=''
if [ -n "$ENV_KEY_NAME" ] && [ -n "${!ENV_KEY_NAME:-}" ]; then
  API_KEY="${!ENV_KEY_NAME}"
  ok "检测到环境变量 ${ENV_KEY_NAME}，将使用它（api key 不写入 config.toml）。"
  USE_ENV_KEY=1
else
  USE_ENV_KEY=0
  info ""
  if [ -n "$ENV_KEY_NAME" ]; then
    info "${C_DIM}推荐：设置 ${ENV_KEY_NAME} 环境变量后重跑，api key 不会落到 config.toml。${C_RST}"
  fi
  KEY_ATTEMPT=0
  while [ -z "$API_KEY" ]; do
    read_tty API_KEY "请输入 ${PROVIDER_ID} 的 API key（直接回车可改为环境变量模式）: "
    if [ -z "$API_KEY" ]; then
      if [ -n "$ENV_KEY_NAME" ]; then
        USE_ENV_KEY=1
        info "  → 切换为环境变量模式：设置 ${ENV_KEY_NAME}=<key> 后再次运行"
        break
      else
        warn "必须提供 API key（或先 export 一个环境变量再运行）。"
        KEY_ATTEMPT=$((KEY_ATTEMPT+1))
        [ "$KEY_ATTEMPT" -ge 3 ] && die "未能获得 API key，已退出（未修改任何文件）。"
      fi
    fi
  done
  if [ -n "$API_KEY" ]; then
    case "$API_KEY" in *'"'*) die "API key 不能包含双引号。" ;; esac
  fi
fi

# ---------------------------------------------------------------- backup

mkdir -p "$BACKUP_DIR" || die "无法创建备份目录：$BACKUP_DIR"

ORIG_EXISTED=1
if [ -f "$CONFIG_PATH" ]; then
  cp "$CONFIG_PATH" "$BACKUP_CONFIG" || die "备份 config.toml 失败"
  ok "已备份 config.toml → $BACKUP_CONFIG"
else
  ORIG_EXISTED=0
  warn "未找到 config.toml，将创建新文件"
fi
# Also back up any pre-existing models.json (in -- first install branch this
# branch is unreachable; we already died above. Kept for clarity.)
[ -f "$MODELS_PATH" ] && [ ! -f "$BACKUP_MODELS" ] && cp "$MODELS_PATH" "$BACKUP_MODELS"

# ---------------------------------------------------------------- read original file

NLINES=0
LINES=()
if [ "$ORIG_EXISTED" -eq 1 ]; then
  while IFS= read -r __l || [ -n "$__l" ]; do
    LINES[$NLINES]="$__l"
    NLINES=$((NLINES+1))
  done < "$CONFIG_PATH"
fi

# ---------------------------------------------------------------- TOML scanner (character-level state machine)
# Tracks bracket depth and multi-line strings so we can identify real section headers.

_depth=0
_mlstate=''

_scan_line() {
  local line="$1"
  local n=${#line} i=0 c c3 instr=''
  while [ "$i" -lt "$n" ]; do
    c="${line:$i:1}"
    if [ -n "$_mlstate" ]; then
      c3="${line:$i:3}"
      if [ "$_mlstate" = basic ] && [ "$c3" = '"""' ]; then
        _mlstate=''; i=$((i+3)); continue
      fi
      if [ "$_mlstate" = literal ] && [ "$c3" = "'''" ]; then
        _mlstate=''; i=$((i+3)); continue
      fi
      if [ "$_mlstate" = basic ] && [ "$c" = '\' ]; then i=$((i+2)); continue; fi
      i=$((i+1)); continue
    fi
    if [ -n "$instr" ]; then
      if [ "$instr" = basic ]; then
        if [ "$c" = '\' ]; then i=$((i+2)); continue; fi
        [ "$c" = '"' ] && instr=''
      else
        [ "$c" = "'" ] && instr=''
      fi
      i=$((i+1)); continue
    fi
    c3="${line:$i:3}"
    if [ "$c3" = '"""' ]; then _mlstate=basic; i=$((i+3)); continue; fi
    if [ "$c3" = "'''" ]; then _mlstate=literal; i=$((i+3)); continue; fi
    case "$c" in
      '#') return 0 ;;
      '"') instr=basic ;;
      "'") instr=literal ;;
      '[') _depth=$((_depth+1)) ;;
      ']') [ "$_depth" -gt 0 ] && _depth=$((_depth-1)) ;;
    esac
    i=$((i+1))
  done
  return 0
}

_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

_key_of() {
  local l k
  l=$(_trim "$1")
  case "$l" in
    '#'*|'') printf ''; return ;;
    *=*) ;;
    *) printf ''; return ;;
  esac
  k=$(_trim "${l%%=*}")
  k="${k#\"}"; k="${k%\"}"
  k="${k#\'}"; k="${k%\'}"
  printf '%s' "$k"
}

_val_of() {
  local l="$1"
  case "$l" in
    *=*) printf '%s' "$(_trim "${l#*=}")" ;;
    *) printf '' ;;
  esac
}

_in_list() {
  local needle="$1"; shift
  local x
  for x in $*; do
    [ "$x" = "$needle" ] && return 0
  done
  return 1
}

# ---------------------------------------------------------------- keys to manage

TARGET_KEYS="model model_provider preferred_auth_method forced_login_method model_reasoning_effort model_catalog_json"

# Keys that would mask the model config — remove.
DEL_A="profile oss_provider openai_base_url"

# Keys that conflict with what models.json declares — remove with a note.
DEL_B="model_context_window model_auto_compact_token_limit model_auto_compact_token_limit_scope base_instructions model_instructions_file compact_prompt experimental_compact_prompt_file service_tier model_verbosity model_reasoning_summary plan_mode_reasoning_effort experimental_use_unified_exec_tool"

# Keys we leave alone but warn about.
WARN_KEYS="review_model experimental_thread_config_endpoint experimental_thread_store_endpoint experimental_thread_store"

target_value_for() {
  case "$1" in
    model)                  printf '%s' "\"$SELECTED_SLUG\"" ;;
    model_provider)         printf '%s' "\"$PROVIDER_ID\"" ;;
    preferred_auth_method)  printf '%s' '"apikey"' ;;
    forced_login_method)    printf '%s' '"api"' ;;
    model_reasoning_effort) printf '%s' '"high"' ;;
    model_catalog_json)     printf '%s' "\"$CATALOG_VALUE\"" ;;
  esac
}

# ---------------------------------------------------------------- walk the original file

OUT=()
NOUT=0
INS_AT=0
REPORT=()
NREPORT=0
SEEN=' '

out_add() { OUT[$NOUT]="$1"; NOUT=$((NOUT+1)); }
rep_add() { REPORT[$NREPORT]="$1"; NREPORT=$((NREPORT+1)); }

IDX=0
consume_block() {
  while [ "$IDX" -lt "$NLINES" ]; do
    _scan_line "${LINES[$IDX]-}"
    IDX=$((IDX+1))
    if [ -z "$_mlstate" ] && [ "$_depth" -eq 0 ]; then break; fi
  done
}

truncate_val() {
  local v="$1"
  if [ "${#v}" -gt 58 ]; then printf '%s…' "${v:0:58}"; else printf '%s' "$v"; fi
}

_depth=0
_mlstate=''
CUR_SECTION=''
SKIP_SECTION=0

while [ "$IDX" -lt "$NLINES" ]; do
  line="${LINES[$IDX]-}"
  trimmed=$(_trim "$line")

  is_header=0
  if [ -z "$_mlstate" ] && [ "$_depth" -eq 0 ]; then
    case "$trimmed" in '['*) is_header=1 ;; esac
  fi

  if [ "$is_header" -eq 1 ]; then
    hdr="$trimmed"
    hdr="${hdr#[}"; hdr="${hdr#[}"
    hdr="${hdr%%]*}"
    hdr=$(_trim "$hdr")
    hdr=$(printf '%s' "$hdr" | tr -d '"'"'")
    CUR_SECTION="$hdr"
    SKIP_SECTION=0

    case "$hdr" in
      "model_providers.$PROVIDER_ID"|"model_providers.$PROVIDER_ID".*)
        SKIP_SECTION=1
        rep_add "删除旧的 [$hdr]（将以新配置重写）"
        ;;
      profiles|profiles.*)
        SKIP_SECTION=1
        rep_add "删除 [$hdr]  ← profile 会遮蔽 model / model_provider 等设置"
        ;;
      auto_review)
        rep_add "保留 [$hdr]  ${C_DIM}(提示: auto_review 若指向旧模型可能需要手动更新)${C_RST}"
        ;;
    esac

    _scan_line "$line"
    IDX=$((IDX+1))
    [ "$SKIP_SECTION" -eq 0 ] && out_add "$line"
    continue
  fi

  if [ -n "$CUR_SECTION" ]; then
    if [ "$SKIP_SECTION" -eq 1 ]; then
      _scan_line "$line"; IDX=$((IDX+1)); continue
    fi
    k=$(_key_of "$line")
    if [ "$k" = "wire_api" ]; then
      v=$(_val_of "$trimmed")
      case "$v" in
        '"chat"'*|"'chat'"*)
          indent="${line%%[![:space:]]*}"
          out_add "${indent}wire_api = \"$WIRE_API\""
          rep_add "修正 [$CUR_SECTION] 的 wire_api: \"chat\" → \"$WIRE_API\""
          _scan_line "$line"; IDX=$((IDX+1)); continue
          ;;
      esac
    fi
    out_add "$line"
    _scan_line "$line"
    IDX=$((IDX+1))
    continue
  fi

  # Leading area (top-level keys).
  k=$(_key_of "$line")

  if [ -n "$k" ] && _in_list "$k" "$TARGET_KEYS"; then
    oldv=$(_val_of "$trimmed")
    newv=$(target_value_for "$k")
    consume_block
    out_add "$k = $newv"
    INS_AT=$NOUT
    SEEN="$SEEN$k "
    if [ "$oldv" != "$newv" ]; then
      rep_add "改写 $k: $(truncate_val "$oldv") → $newv"
    fi
    continue
  fi

  if [ -n "$k" ] && _in_list "$k" "$DEL_A"; then
    oldv=$(_val_of "$trimmed")
    consume_block
    case "$k" in
      profile) why="profile 会遮蔽 model/model_provider/model_catalog_json" ;;
      oss_provider) why="备用 provider 选择器会把请求重定向" ;;
      openai_base_url) why="全局 base_url 覆盖会劫持请求" ;;
      *) why="与目标配置冲突" ;;
    esac
    rep_add "删除 $k = $(truncate_val "$oldv")  ← $why"
    continue
  fi

  if [ -n "$k" ] && _in_list "$k" "$DEL_B"; then
    oldv=$(_val_of "$trimmed")
    consume_block
    case "$k" in
      model_context_window) why="覆盖 models.json 的 context_window" ;;
      model_auto_compact_token_limit|model_auto_compact_token_limit_scope) why="覆盖自动压缩时机" ;;
      base_instructions|model_instructions_file) why="覆盖 models.json 里的 base_instructions" ;;
      compact_prompt|experimental_compact_prompt_file) why="覆盖上下文压缩提示词" ;;
      service_tier) why="残留值会作为参数发给 API，可能 400" ;;
      model_verbosity) why="残留值可能超出模型支持范围" ;;
      model_reasoning_summary) why="与 models.json 声明的 default_reasoning_summary 冲突" ;;
      plan_mode_reasoning_effort) why="可能不在 supported_reasoning_levels 中" ;;
      experimental_use_unified_exec_tool) why="与 shell_type 冲突" ;;
      *) why="与 models.json 声明矛盾" ;;
    esac
    rep_add "删除 $k = $(truncate_val "$oldv")  ← $why"
    continue
  fi

  if [ -n "$k" ] && _in_list "$k" "$WARN_KEYS"; then
    rep_add "保留 $k  ${C_DIM}(提示: 可能被远程配置覆盖)${C_RST}"
  fi

  out_add "$line"
  [ -n "$k" ] && INS_AT=$NOUT
  _scan_line "$line"
  IDX=$((IDX+1))
done

MISSING=''
for k in $TARGET_KEYS; do
  case "$SEEN" in
    *" $k "*) ;;
    *) MISSING="$MISSING$k " ;;
  esac
done

# ---------------------------------------------------------------- write back

TMP_CONFIG="$CONFIG_PATH.codex-models-tmp.$$"
: > "$TMP_CONFIG" || die "无法写入临时文件：$TMP_CONFIG"

i=0
while [ "$i" -lt "$NOUT" ]; do
  if [ "$i" -eq "$INS_AT" ] && [ -n "$MISSING" ]; then
    for k in $MISSING; do
      printf '%s = %s\n' "$k" "$(target_value_for "$k")" >> "$TMP_CONFIG"
    done
    MISSING=''
    case "$(_trim "${OUT[$i]}")" in
      '['*) printf '\n' >> "$TMP_CONFIG" ;;
    esac
  fi
  printf '%s\n' "${OUT[$i]}" >> "$TMP_CONFIG"
  i=$((i+1))
done
if [ -n "$MISSING" ]; then
  for k in $MISSING; do
    printf '%s = %s\n' "$k" "$(target_value_for "$k")" >> "$TMP_CONFIG"
  done
fi

{
  printf '\n[model_providers.%s]\n' "$PROVIDER_ID"
  printf 'name = "%s"\n' "$PROVIDER_ID"
  printf 'base_url = "%s"\n' "$BASE_URL"
  printf 'wire_api = "%s"\n' "$WIRE_API"
  if [ "$USE_ENV_KEY" -eq 1 ] && [ -n "$ENV_KEY_NAME" ]; then
    printf 'env_key = "%s"\n' "$ENV_KEY_NAME"
  else
    printf 'experimental_bearer_token = "%s"\n' "$API_KEY"
  fi
} >> "$TMP_CONFIG"

# ---------------------------------------------------------------- atomic replace

# Atomic write: replace the user config with the rebuilt one.
mv "$TMP_CONFIG" "$CONFIG_PATH" || die "写入 config.toml 失败"

# Copy the repo's models.json to ~/.codex/models.json.
cp "$MODELS_JSON" "$MODELS_PATH" || die "写入 models.json 失败"

# ---------------------------------------------------------------- manifest

{
  printf 'script_version=%s\n' "$SCRIPT_VERSION"
  printf 'installed_at=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
  printf 'original_config_existed=%s\n' "$ORIG_EXISTED"
  printf 'model_slug=%s\n' "$SELECTED_SLUG"
  printf 'provider_id=%s\n' "$PROVIDER_ID"
  printf 'base_url=%s\n' "$BASE_URL"
  printf 'wire_api=%s\n' "$WIRE_API"
  printf 'used_env_key=%s\n' "$USE_ENV_KEY"
  printf 'catalog_value=%s\n' "$CATALOG_VALUE"
  printf 'codex_home=%s\n' "$CODEX_HOME_DIR"
  printf -- '--- 对 config.toml 的改动 ---\n'
  i=0
  while [ "$i" -lt "$NREPORT" ]; do
    printf '%s\n' "${REPORT[$i]}"
    i=$((i+1))
  done
} > "$MANIFEST" 2>/dev/null

# ---------------------------------------------------------------- report

ok "已写入 ${MODELS_PATH}（含 ${#SLUGS[@]} 个模型，当前选用 $SELECTED_SLUG）"
ok "已更新 $CONFIG_PATH"

if [ "$NREPORT" -gt 0 ]; then
  head1 "对原有配置的改动（共 $NREPORT 项）"
  i=0
  while [ "$i" -lt "$NREPORT" ]; do
    printf '  • %s\n' "${REPORT[$i]}"
    i=$((i+1))
  done
fi

head1 "已写入的配置"
cat <<EOF
  model                  = "$SELECTED_SLUG"
  model_provider         = "$PROVIDER_ID"
  preferred_auth_method  = "apikey"
  forced_login_method    = "api"
  model_reasoning_effort = "high"
  model_catalog_json     = "$CATALOG_VALUE"

  [model_providers.$PROVIDER_ID]
  base_url  = "$BASE_URL"
  wire_api  = "$WIRE_API"
EOF

head1 "校验"
if [ -n "$PY" ]; then
  if "$PY" - "$MODELS_PATH" <<'PYEOF' 2>/dev/null
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    json.load(f)
PYEOF
  then ok "models.json 是合法 JSON"
  else warn "models.json JSON 校验失败"; fi

  if "$PY" - "$CONFIG_PATH" <<'PYEOF' 2>/dev/null
import sys
try:
    import tomllib
except ImportError:
    sys.exit(3)
with open(sys.argv[1], 'rb') as f:
    c = tomllib.load(f)
assert c.get('model'), 'model missing'
assert c.get('model_provider'), 'model_provider missing'
assert c.get('model_catalog_json'), 'model_catalog_json missing'
assert sys.argv[1] and 'model_providers' in c
PYEOF
  then ok "config.toml 可解析，无重复 key"
  else warn "TOML 校验失败或需 Python 3.11+"; fi
fi

info ""
ok "安装完成。"
info ""
info "如何确认已生效："
info "  • Codex CLI：启动信息中显示 model: $SELECTED_SLUG"
info ""
info "${C_DIM}若日志出现 \"fallback model metadata\" 或 \"Unknown model\"，"
info "说明 models.json 未被加载，请重新安装。${C_RST}"
head1 "如何切换 / 还原"
info "原配置已备份到 $BACKUP_DIR"
info "再次运行本脚本即可："
info ""
info "  ${C_B}bash $0${C_RST}"
info ""
info "  选编号切换模型；选 R 恢复到安装前的配置。"
info ""

exit 0
}
