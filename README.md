# codex-models-slug

A community-maintained catalog of model slugs for **Codex CLI** and the **ChatGPT desktop app**. Drop the repo's `models.json` into `~/.codex/models.json` and Codex will let you pick from a much wider range of providers than the default built-in list — DeepSeek, Kimi, Anthropic (Claude Opus / Sonnet / Fable), OpenAI (GPT-5.5 / 5.6 family), Google (Gemini 3.x), and more.

This repo follows the same model-config schema that the official **DeepSeek setup script** ([codex-deepseek-setup.sh](https://cdn.deepseek.com/api-docs/codex-deepseek-setup.sh)) uses, so anything you see in there will work here.

---

## Quick start

```bash
# 1. Clone
git clone https://github.com/<your-org>/codex-models-slug.git
cd codex-models-slug

# 2. Build the catalog (assembles models.json from models/<provider>/*.json)
bash scripts/build.sh

# 3. Install — pick a model, the script writes models.json and patches
#    ~/.codex/config.toml (with a backup you can restore from)
bash scripts/install.sh
```

The menu lists every model in the catalog with priority, context window, and a one-line description. Pick a number and the script does the rest — backing up `config.toml`, writing the provider block, and pointing `model_catalog_json` at the new catalog.

To switch models later, just run `bash scripts/install.sh` again — it takes the fast path and only flips the top-level `model` field. To revert, pick `R` from the menu.

> Set the relevant env var (`DEEPSEEK_API_KEY`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GOOGLE_API_KEY`, `KIMI_API_KEY`, …) **before** running the installer if you'd rather the key not be written to `config.toml`. The installer prefers env-based config when the variable is set.

---

## Repository layout

```
codex-models-slug/
├── README.md                 # this file (model list auto-generated)
├── models.json               # assembled catalog, dropped into ~/.codex/models.json
├── models/                   # one file per model, organized by provider
│   ├── deepseek/             # deepseek-v4-flash.json, deepseek-v4-pro.json
│   ├── minimax/              # MiniMax-M3.json
│   ├── kimi/                 # kimi-k3.json
│   ├── anthropic/            # claude-opus-4.5/4.6/4.7/4.8/5/fable-5 + sonnet-4.5/4.6
│   ├── openai/               # gpt-5.5, gpt-5.5-instant, gpt-5.6-sol/terra/luna
│   └── google/               # gemini-3.1-pro, gemini-3.5/3.6-flash
└── scripts/
    ├── build.sh              # assemble models.json from models/**/*.json
    ├── install.sh            # menu-driven installer (first install / switch / restore)
    └── update-readme.sh      # regenerate this file's model table from the JSON files
```

Each `models/<provider>/<file>.json` is the **single source of truth** for that model — its display name, description, context window, reasoning levels, input modalities, etc. `scripts/build.sh` simply concatenates them into `models.json`.

---

## Adding a new model

1. Drop a new file in the right provider directory. The filename should match the slug (or use `.` for version separators, e.g. `claude-opus-4.5.json` ↔ slug `claude-opus-4-5`).

   ```bash
   cp models/anthropic/claude-opus-4.8.json models/anthropic/claude-opus-5.json
   # edit display_name, description, priority, etc.
   ```

2. Minimum required fields:

   ```json
   {
     "slug": "claude-opus-5",
     "display_name": "Claude Opus 5",
     "description": "One-line description with pricing & key features.",
     "context_window": 1000000,
     "max_context_window": 1000000,
     "effective_context_window_percent": 95,
     "input_modalities": ["text", "image"],
     "supports_parallel_tool_calls": true,
     "minimal_client_version": "0.144.0",
     "supported_in_api": true,
     "priority": 3
   }
   ```

   See any existing file under `models/` for the full set of recognized fields (`supported_reasoning_levels`, `truncation_policy`, `shell_type`, `visibility`, etc.). Codex ignores unknown fields, so it's safe to include them — but stick to the schema when in doubt.

3. Re-run the build & docs scripts:

   ```bash
   bash scripts/build.sh           # → models.json
   bash scripts/update-readme.sh   # → README.md "Supported Models" section
   ```

4. If your model belongs to a **provider that isn't already supported** by `scripts/install.sh`, add a preset line near the top of `install.sh`:

   ```bash
   "yourid|https://api.example.com/v1|responses|YOUR_API_KEY"
   ```

   The fields are `<id>|<base_url>|<wire_api: responses|anthropic>|<env_var_for_key>`.

5. Run `bash scripts/install.sh` to deploy the new model to your local Codex config.

---

## How it works under the hood

`scripts/install.sh` is modeled on the [official DeepSeek setup script](https://cdn.deepseek.com/api-docs/codex-deepseek-setup.sh) but generalized:

- **Menu**: lists every model in `models.json` (sorted by `priority` then `slug`) with context window, default reasoning level, and a marker for the currently-active model.
- **First install**: backs up `~/.codex/config.toml` to `~/.codex/backup-codex-models/`, then rewrites `config.toml`:
  - Sets top-level `model`, `model_provider`, `preferred_auth_method = "apikey"`, `forced_login_method = "api"`, `model_reasoning_effort = "high"`, `model_catalog_json = "~/.codex/models.json"`.
  - Adds a `[model_providers.<id>]` block with `name`, `base_url`, `wire_api` (`responses` for OpenAI-compatible APIs, `anthropic` for Anthropic's native API), and either `experimental_bearer_token = "..."` (if you typed one in) or `env_key = "YOUR_API_KEY"` (if you set the env var).
  - Removes fields that would conflict with the catalog (`profile`, `oss_provider`, `openai_base_url`, `model_context_window`, `base_instructions`, etc.) and explains each removal in the manifest.
  - Drops a `manifest.txt` next to the backup so the restore step knows what to undo.
  - Validates `models.json` (JSON parse) and `config.toml` (Python `tomllib`) before declaring success.
- **Switch later**: detects the existing backup + catalog, takes a fast path that only rewrites the top-level `model = "..."` line. Provider blocks, env vars, and your other config stay untouched.
- **Restore (`R` from the menu)**: deletes the catalog, restores `config.toml` from the backup (or removes it if there was no pre-existing one), and clears the backup directory.

The character-level TOML state machine (`_scan_line`, `_key_of`, `_val_of`) is the same one the DeepSeek script uses — it correctly tracks bracket depth and triple-quoted multi-line strings so multi-line `model_messages.instructions_template = """..."""` blocks don't get misread.

---

## Maintenance

| Task | Command |
| --- | --- |
| Rebuild the catalog from individual model files | `bash scripts/build.sh` |
| Validate the catalog without writing | `bash scripts/build.sh --check` |
| Regenerate the "Supported Models" section of this README | `bash scripts/update-readme.sh` |
| Check whether the README is up to date | `bash scripts/update-readme.sh --check` |
| Install / switch / restore on this machine | `bash scripts/install.sh` |

`scripts/build.sh` and `scripts/update-readme.sh` are both safe to run in CI — they fail loudly on duplicate slugs, missing fields, JSON parse errors, or a slug that doesn't match its filename.

---

## Supported Models

> The table and per-model detail blocks below are **auto-generated** by `scripts/update-readme.sh`. Hand-edit the surrounding prose; let the script own the data.
>
> **Picker column legend** — `✅ list` = shown in Codex's `/model` picker; `👁 exp` = `experimental`, hidden from the picker but usable via `model = "<slug>"` in `config.toml`; `🚫 hidden` = not exposed to the picker or the install script.
>
> **Visibility transform** — by default `scripts/build.sh` runs in `core` mode and bumps every model with `priority > 2` to `experimental` (so the picker stays at 12 entries, not 20). Pass `--visibility=full` to keep everything as `list`, or add `"_visibility_pinned": true` to a model file to opt out of the transform for that specific entry.

<!-- BEGIN: MODELS_TABLE -->

| # | Slug | Display Name | Provider | Context | Reasoning | Priority | Picker |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | [`deepseek-v4-flash`](models/deepseek/deepseek-v4-flash.json) | DeepSeek-V4-Flash | `deepseek` | 1,048,576 | low, high, max | 1 | ✅ list |
| 2 | [`gemini-3.5-flash`](models/google/gemini-3.5-flash.json) | Gemini 3.5 Flash | `google` | 1,000,000 | low, medium, high | 1 | ✅ list |
| 3 | [`gemini-3.6-flash`](models/google/gemini-3.6-flash.json) | Gemini 3.6 Flash | `google` | 1,000,000 | low, medium, high | 1 | ✅ list |
| 4 | [`gpt-5.5-instant`](models/openai/gpt-5.5-instant.json) | GPT-5.5 Instant | `openai` | 400,000 | low, medium, high | 1 | ✅ list |
| 5 | [`gpt-5.6-luna`](models/openai/gpt-5.6-luna.json) | GPT-5.6 Luna | `openai` | 128,000 | low, medium, high | 1 | ✅ list |
| 6 | [`kimi-k3`](models/kimi/kimi-k3.json) | Kimi K3 | `kimi` | 1,048,576 | low, high, max | 1 | ✅ list |
| 7 | [`claude-sonnet-4-5`](models/anthropic/claude-sonnet-4.5.json) | Claude Sonnet 4.5 | `anthropic` | 200,000 | low, medium, high | 2 | ✅ list |
| 8 | [`claude-sonnet-4-6`](models/anthropic/claude-sonnet-4.6.json) | Claude Sonnet 4.6 | `anthropic` | 1,000,000 | low, medium, high | 2 | ✅ list |
| 9 | [`deepseek-v4-pro`](models/deepseek/deepseek-v4-pro.json) | DeepSeek-V4-Pro | `deepseek` | 1,048,576 | low, high, max | 2 | ✅ list |
| 10 | [`gemini-3.1-pro`](models/google/gemini-3.1-pro.json) | Gemini 3.1 Pro | `google` | 2,000,000 | low, medium, high | 2 | ✅ list |
| 11 | [`gpt-5.5`](models/openai/gpt-5.5.json) | GPT-5.5 | `openai` | 922,000 | low, medium, high | 2 | ✅ list |
| 12 | [`gpt-5.6-terra`](models/openai/gpt-5.6-terra.json) | GPT-5.6 Terra | `openai` | 400,000 | low, medium, high | 2 | ✅ list |
| 13 | [`MiniMax-M3`](models/minimax/MiniMax-M3.json) | MiniMax-M3 | `minimax` | 1,000,000 | — | 3 | 👁 exp |
| 14 | [`claude-opus-4-5`](models/anthropic/claude-opus-4.5.json) | Claude Opus 4.5 | `anthropic` | 500,000 | low, medium, high | 3 | 👁 exp |
| 15 | [`claude-opus-4-6`](models/anthropic/claude-opus-4.6.json) | Claude Opus 4.6 | `anthropic` | 1,000,000 | low, medium, high | 3 | 👁 exp |
| 16 | [`claude-opus-4-7`](models/anthropic/claude-opus-4.7.json) | Claude Opus 4.7 | `anthropic` | 1,000,000 | low, medium, high | 3 | 👁 exp |
| 17 | [`claude-opus-4-8`](models/anthropic/claude-opus-4.8.json) | Claude Opus 4.8 | `anthropic` | 1,000,000 | low, medium, high | 3 | 👁 exp |
| 18 | [`claude-opus-5`](models/anthropic/claude-opus-5.json) | Claude Opus 5 | `anthropic` | 1,000,000 | low, medium, high | 3 | 👁 exp |
| 19 | [`claude-fable-5`](models/anthropic/claude-fable-5.json) | Claude Fable 5 | `anthropic` | 1,000,000 | low, medium, high | 4 | 👁 exp |
| 20 | [`gpt-5.6-sol`](models/openai/gpt-5.6-sol.json) | GPT-5.6 Sol | `openai` | 400,000 | low, medium, high, max | 4 | 👁 exp |
<!-- END: MODELS_TABLE -->

### Per-model details

<!-- BEGIN: MODELS_DETAIL -->


#### `deepseek` provider

All models under this provider share the same `[model_providers.deepseek]` block (base_url / wire_api). When you switch to a model from this provider via `scripts/install.sh`, that block is created/updated automatically.


##### `deepseek-v4-flash`

**DeepSeek-V4-Flash** · priority 1 · [JSON file](models/deepseek/deepseek-v4-flash.json)


| Field | Value |
| --- | --- |
| Description | Latest frontier agentic coding model. Fast, cost-effective MoE (49B active / 1.6T total) tuned for high-throughput Codex usage. |
| Slug | `deepseek-v4-flash` |
| Display name | DeepSeek-V4-Flash |
| Provider | `deepseek` |
| Priority | 1 |
| Context window | 1,048,576 tokens |
| Max context | 1,048,576 tokens |
| Effective context % | 95% |
| Input modalities | `text` |
| Default reasoning | `high` |
| Reasoning levels | `low`, `high`, `max` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | no |
| Verbosity control | yes |


#### `google` provider

All models under this provider share the same `[model_providers.google]` block (base_url / wire_api). When you switch to a model from this provider via `scripts/install.sh`, that block is created/updated automatically.


##### `gemini-3.5-flash`

**Gemini 3.5 Flash** · priority 1 · [JSON file](models/google/gemini-3.5-flash.json)


| Field | Value |
| --- | --- |
| Description | Google fast/cheap (2026). 1M-token context, $1.50 per MTok input. Best for high-volume agentic coding where cost dominates. |
| Slug | `gemini-3.5-flash` |
| Display name | Gemini 3.5 Flash |
| Provider | `google` |
| Priority | 1 |
| Context window | 1,000,000 tokens |
| Max context | 1,000,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `low` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


##### `gemini-3.6-flash`

**Gemini 3.6 Flash** · priority 1 · [JSON file](models/google/gemini-3.6-flash.json)


| Field | Value |
| --- | --- |
| Description | Google newest Flash. 1M context, $1.50/Mtok input. Designed for production-scale agents: document parsing, chart analysis, code migrations, multi-agent orchestration with fewer output tokens. |
| Slug | `gemini-3.6-flash` |
| Display name | Gemini 3.6 Flash |
| Provider | `google` |
| Priority | 1 |
| Context window | 1,000,000 tokens |
| Max context | 1,000,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `low` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


#### `openai` provider

All models under this provider share the same `[model_providers.openai]` block (base_url / wire_api). When you switch to a model from this provider via `scripts/install.sh`, that block is created/updated automatically.


##### `gpt-5.5-instant`

**GPT-5.5 Instant** · priority 1 · [JSON file](models/openai/gpt-5.5-instant.json)


| Field | Value |
| --- | --- |
| Description | OpenAI fast variant (May 2026). 400K-token context, lower latency than flagship GPT-5.5. Drop-in for chat/intent-classification workloads where reasoning depth is less critical. |
| Slug | `gpt-5.5-instant` |
| Display name | GPT-5.5 Instant |
| Provider | `openai` |
| Priority | 1 |
| Context window | 400,000 tokens |
| Max context | 400,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `low` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


##### `gpt-5.6-luna`

**GPT-5.6 Luna** · priority 1 · [JSON file](models/openai/gpt-5.6-luna.json)


| Field | Value |
| --- | --- |
| Description | OpenAI fast/cheap variant (GPT-5.6 family). ~$0.20 input per MTok. Designed for high-volume, low-stakes tasks where speed and cost matter more than depth. |
| Slug | `gpt-5.6-luna` |
| Display name | GPT-5.6 Luna |
| Provider | `openai` |
| Priority | 1 |
| Context window | 128,000 tokens |
| Max context | 128,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `low` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


#### `kimi` provider

All models under this provider share the same `[model_providers.kimi]` block (base_url / wire_api). When you switch to a model from this provider via `scripts/install.sh`, that block is created/updated automatically.


##### `kimi-k3`

**Kimi K3** · priority 1 · [JSON file](models/kimi/kimi-k3.json)


| Field | Value |
| --- | --- |
| Description | Moonshot AI's frontier MoE: 2.8T total / ~104B active params, KDA hybrid linear attention + Attention Residuals, native vision, 1M context. Released 2026-07-17, weights open-sourced 2026-07-27 (Kimi K3 License). API at platform.kimi.ai (OpenAI-/Anthropic-compatible). |
| Slug | `kimi-k3` |
| Display name | Kimi K3 |
| Provider | `kimi` |
| Priority | 1 |
| Context window | 1,048,576 tokens |
| Max context | 1,048,576 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `max` |
| Reasoning levels | `low`, `high`, `max` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


#### `anthropic` provider

All models under this provider share the same `[model_providers.anthropic]` block (base_url / wire_api). When you switch to a model from this provider via `scripts/install.sh`, that block is created/updated automatically.


##### `claude-sonnet-4-5`

**Claude Sonnet 4.5** · priority 2 · [JSON file](models/anthropic/claude-sonnet-4.5.json)


| Field | Value |
| --- | --- |
| Description | Anthropic balanced model (Sep 2025). Cost-effective ($3/$15) with SOTA coding. 30-hour focus on long-horizon tasks, OSWorld leader. Best price/quality in the family. |
| Slug | `claude-sonnet-4-5` |
| Display name | Claude Sonnet 4.5 |
| Provider | `anthropic` |
| Priority | 2 |
| Context window | 200,000 tokens |
| Max context | 200,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `medium` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


##### `claude-sonnet-4-6`

**Claude Sonnet 4.6** · priority 2 · [JSON file](models/anthropic/claude-sonnet-4.6.json)


| Field | Value |
| --- | --- |
| Description | Anthropic Sonnet 4.6 (Feb 2026). 1M-token context (beta), strong coding/agent planning, lower hallucination than 4.5. Approaches Opus quality at $3/$15 per MTok. |
| Slug | `claude-sonnet-4-6` |
| Display name | Claude Sonnet 4.6 |
| Provider | `anthropic` |
| Priority | 2 |
| Context window | 1,000,000 tokens |
| Max context | 1,000,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `medium` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


#### `deepseek` provider

All models under this provider share the same `[model_providers.deepseek]` block (base_url / wire_api). When you switch to a model from this provider via `scripts/install.sh`, that block is created/updated automatically.


##### `deepseek-v4-pro`

**DeepSeek-V4-Pro** · priority 2 · [JSON file](models/deepseek/deepseek-v4-pro.json)


| Field | Value |
| --- | --- |
| Description | Most capable DeepSeek frontier model. MoE 49B active / 1.6T total. Best quality/cost balance for long-horizon agentic coding on 1M context. |
| Slug | `deepseek-v4-pro` |
| Display name | DeepSeek-V4-Pro |
| Provider | `deepseek` |
| Priority | 2 |
| Context window | 1,048,576 tokens |
| Max context | 1,048,576 tokens |
| Effective context % | 95% |
| Input modalities | `text` |
| Default reasoning | `high` |
| Reasoning levels | `low`, `high`, `max` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | no |
| Verbosity control | yes |


#### `google` provider

All models under this provider share the same `[model_providers.google]` block (base_url / wire_api). When you switch to a model from this provider via `scripts/install.sh`, that block is created/updated automatically.


##### `gemini-3.1-pro`

**Gemini 3.1 Pro** · priority 2 · [JSON file](models/google/gemini-3.1-pro.json)


| Field | Value |
| --- | --- |
| Description | Google flagship (Feb 2026). 2M-token context. Native video input (mp4/mov/webm, up to 5 min, 1080p). $2 input / $12 output per MTok — best long-context multimodal retrieval in this list. |
| Slug | `gemini-3.1-pro` |
| Display name | Gemini 3.1 Pro |
| Provider | `google` |
| Priority | 2 |
| Context window | 2,000,000 tokens |
| Max context | 2,000,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image`, `video` |
| Default reasoning | `high` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


#### `openai` provider

All models under this provider share the same `[model_providers.openai]` block (base_url / wire_api). When you switch to a model from this provider via `scripts/install.sh`, that block is created/updated automatically.


##### `gpt-5.5`

**GPT-5.5** · priority 2 · [JSON file](models/openai/gpt-5.5.json)


| Field | Value |
| --- | --- |
| Description | OpenAI flagship (Apr 2026). 922K-token context, $5 input / $20 output per MTok. Multi-step workflows, tool use, and persistent agent execution. Top-1 on GPQA Diamond (93.5%) at release. |
| Slug | `gpt-5.5` |
| Display name | GPT-5.5 |
| Provider | `openai` |
| Priority | 2 |
| Context window | 922,000 tokens |
| Max context | 922,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `high` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


##### `gpt-5.6-terra`

**GPT-5.6 Terra** · priority 2 · [JSON file](models/openai/gpt-5.6-terra.json)


| Field | Value |
| --- | --- |
| Description | OpenAI balanced model (GPT-5.6 family). $2.50 input / $15 output per MTok. Sits between Sol and Luna — competitive with GPT-5.5 at significantly lower cost. |
| Slug | `gpt-5.6-terra` |
| Display name | GPT-5.6 Terra |
| Provider | `openai` |
| Priority | 2 |
| Context window | 400,000 tokens |
| Max context | 400,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `medium` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


#### `minimax` provider

All models under this provider share the same `[model_providers.minimax]` block (base_url / wire_api). When you switch to a model from this provider via `scripts/install.sh`, that block is created/updated automatically.


##### `MiniMax-M3`

**MiniMax-M3** · priority 3 · [JSON file](models/minimax/MiniMax-M3.json)


| Field | Value |
| --- | --- |
| Description | MiniMax Agent Model — MoE 23B active / 428B total, native multimodal (text/image/video), 1M context. Sourced from local ~/.codex/models.json baseline. |
| Slug | `MiniMax-M3` |
| Display name | MiniMax-M3 |
| Provider | `minimax` |
| Priority | 3 |
| Context window | 1,000,000 tokens |
| Max context | 1,000,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image`, `video` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |


#### `anthropic` provider

All models under this provider share the same `[model_providers.anthropic]` block (base_url / wire_api). When you switch to a model from this provider via `scripts/install.sh`, that block is created/updated automatically.


##### `claude-opus-4-5`

**Claude Opus 4.5** · priority 3 · [JSON file](models/anthropic/claude-opus-4.5.json)


| Field | Value |
| --- | --- |
| Description | Anthropic flagship (Nov 2025). Best SWE-bench Verified at launch (80.9%). Input $5 / Output $25 per MTok. Effort parameter (low/medium/high) for cost-quality tradeoffs. |
| Slug | `claude-opus-4-5` |
| Display name | Claude Opus 4.5 |
| Provider | `anthropic` |
| Priority | 3 |
| Context window | 500,000 tokens |
| Max context | 500,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `high` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


##### `claude-opus-4-6`

**Claude Opus 4.6** · priority 3 · [JSON file](models/anthropic/claude-opus-4.6.json)


| Field | Value |
| --- | --- |
| Description | Anthropic flagship (Feb 2026). First Opus with 1M-token context (beta) and Adaptive Thinking. 128K max output, BigLaw Bench 90.2, Finance Agent 60.7. Same pricing as 4.5: $5/$25 per MTok. |
| Slug | `claude-opus-4-6` |
| Display name | Claude Opus 4.6 |
| Provider | `anthropic` |
| Priority | 3 |
| Context window | 1,000,000 tokens |
| Max context | 1,000,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `high` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


##### `claude-opus-4-7`

**Claude Opus 4.7** · priority 3 · [JSON file](models/anthropic/claude-opus-4.7.json)


| Field | Value |
| --- | --- |
| Description | Anthropic Opus 4.7 (Apr 2026). Stronger SWE-bench and long-running workflows than 4.6, sharper instruction following and self-verification. $5/$25 per MTok. |
| Slug | `claude-opus-4-7` |
| Display name | Claude Opus 4.7 |
| Provider | `anthropic` |
| Priority | 3 |
| Context window | 1,000,000 tokens |
| Max context | 1,000,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `high` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


##### `claude-opus-4-8`

**Claude Opus 4.8** · priority 3 · [JSON file](models/anthropic/claude-opus-4.8.json)


| Field | Value |
| --- | --- |
| Description | Anthropic Opus 4.8 (May 2026). Stronger coding, agentic workflows and honesty. Same $5/$25 pricing as 4.7. Introduces Effort control + Fast mode + dynamic parallel subagent orchestration in Claude Code. |
| Slug | `claude-opus-4-8` |
| Display name | Claude Opus 4.8 |
| Provider | `anthropic` |
| Priority | 3 |
| Context window | 1,000,000 tokens |
| Max context | 1,000,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `high` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


##### `claude-opus-5`

**Claude Opus 5** · priority 3 · [JSON file](models/anthropic/claude-opus-5.json)


| Field | Value |
| --- | --- |
| Description | Anthropic's everyday coding/knowledge-work flagship. Stronger than Opus 4.8 at the same $5/$25 price point; configures effort for intelligence/speed/token-efficiency. Use Fable 5 for the frontier; Opus 5 for cost-effective production. |
| Slug | `claude-opus-5` |
| Display name | Claude Opus 5 |
| Provider | `anthropic` |
| Priority | 3 |
| Context window | 1,000,000 tokens |
| Max context | 1,000,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `high` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


##### `claude-fable-5`

**Claude Fable 5** · priority 4 · [JSON file](models/anthropic/claude-fable-5.json)


| Field | Value |
| --- | --- |
| Description | Anthropic frontier (Jun 2026). Mythos-class architecture, 1M context, $10/$50 per MTok. SWE-Bench Pro 80.3%, 24h 50M-line Ruby migration in benchmark. Auto-routes high-risk (cyber/bio/chem/distillation) requests to a separate model. |
| Slug | `claude-fable-5` |
| Display name | Claude Fable 5 |
| Provider | `anthropic` |
| Priority | 4 |
| Context window | 1,000,000 tokens |
| Max context | 1,000,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `high` |
| Reasoning levels | `low`, `medium`, `high` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |


#### `openai` provider

All models under this provider share the same `[model_providers.openai]` block (base_url / wire_api). When you switch to a model from this provider via `scripts/install.sh`, that block is created/updated automatically.


##### `gpt-5.6-sol`

**GPT-5.6 Sol** · priority 4 · [JSON file](models/openai/gpt-5.6-sol.json)


| Field | Value |
| --- | --- |
| Description | OpenAI flagship (2026, GPT-5.6 family). $5 input / $30 output per MTok. New 'max' reasoning effort + ultra mode that spawns subagents. Strong on command-line coding, long-horizon security, genomics. |
| Slug | `gpt-5.6-sol` |
| Display name | GPT-5.6 Sol |
| Provider | `openai` |
| Priority | 4 |
| Context window | 400,000 tokens |
| Max context | 400,000 tokens |
| Effective context % | 95% |
| Input modalities | `text`, `image` |
| Default reasoning | `high` |
| Reasoning levels | `low`, `medium`, `high`, `max` |
| Shell type | `shell_command` |
| Min Codex client | 0.144.0 |
| Parallel tool calls | yes |
| Image detail original | yes |
| Verbosity control | yes |
<!-- END: MODELS_DETAIL -->

---

## License

BSD 2-Clause — see [LICENSE](LICENSE).
