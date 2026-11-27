#!/usr/bin/env bash
#
# start_litellm_proxy.sh — boot the rotating-fallback LiteLLM proxy on :4000.
#
# Reads API keys from ~/dbpasses.txt (gitignored, outside repo), exports
# them into the LiteLLM child process env, then launches the proxy with
# litellm_config.yaml.
#
# Roo / Kilo / any OpenAI-SDK client points at:
#   base_url = http://localhost:4000
#   model    = hybrid-model
#   api_key  = anything   (LiteLLM accepts placeholder; real auth happens
#                          per-upstream from the keys we exported)
#
# Usage:
#   bash tools/start_litellm_proxy.sh                      # foreground
#   bash tools/start_litellm_proxy.sh --background         # nohup + log
#   bash tools/start_litellm_proxy.sh --port 5000          # alt port
#   ALLOW_PAID_SPILLOVER=0 bash tools/start_litellm_proxy.sh -b
#   PROXY_LOG=/tmp/litellm.log bash tools/start_litellm_proxy.sh -b
#   bash tools/start_litellm_proxy.sh --free-tier-hygiene  # EXPERIMENTAL opt-in
#   LITELLM_FREE_TIER_HYGIENE=1 bash tools/start_litellm_proxy.sh
#
# Stop a backgrounded proxy: kill the PID printed at launch, or:
#   pkill -f 'litellm.*litellm_config'

# ---------------------------------------------------------------
# learn_more — ELI5 explainer + interactive mini-menu. Invoked by
#   bash tools/start_litellm_proxy.sh --learn-more
#   bash tools/start_litellm_proxy.sh --menu
# ---------------------------------------------------------------
learn_more() {
  clear 2>/dev/null || true
  cat <<'EOF'
============================================================
 FREELLM proxy at http://localhost:4000/v1 — what is this?
============================================================

ELI5
-----
Think of this as a "phone operator" for AI. You (or your code) call
ONE number — http://localhost:4000/v1 — and the operator secretly
forwards your call to whichever free AI provider has time right now.
If the first provider is busy, it automatically tries the next one, so
you keep getting an answer without having to know which company you
are actually talking to.

Why it exists
-------------
- Free AI providers each have small daily limits (e.g. 1,000 requests
  a day, or 20 requests a minute).
- One provider alone goes quiet quickly. Rotating across many keeps the
  pool always-available.
- Your code only ever talks to ONE fixed address; the proxy does the
  switching behind the scenes.

The three modes
---------------
  free-mode        -> free providers only (default money spent)
  free-mode-fast   -> fastest free providers, with tool calling
  free-mode-large  -> big-context free providers (e.g. 1M tokens)
  paid-mode        -> premium providers (costs money per token)

  You can also use "hybrid-model" — an alias for a sensible mix.

Quick start (all of these point at the SAME :4000 endpoint)
-----------------------------------------------------------
  # 1. Start (foreground):
  bash tools/start_litellm_proxy.sh

  # 2. Start in background (keeps running after you close the terminal):
  bash tools/start_litellm_proxy.sh --background

  # 3. Test:
  curl -s http://localhost:4000/v1/chat/completions \
    -H "Authorization: Bearer anything" \
    -H "Content-Type: application/json" \
    -d '{"model":"free-mode","messages":[{"role":"user","content":"1+1?"}],"max_tokens":50}'

  # 4. Check health:
  curl -s http://localhost:4000/health/readiness

  # 5. Stop a backgrounded proxy:
  pkill -f 'litellm.*litellm_config'

Useful flags
------------
  --background / -b     background + log file
  --port 5000           different port (default 4000)
  --config path.yaml     different config
  --keys-file path       different keys file (default ~/dbpasses.txt)
  --free-tier-hygiene    enable experimental free-tier hygiene (default OFF)
  ALLOW_PAID_SPILLOVER=0   forbid free->paid fallback (strict free mode)
  LITELLM_FREE_TIER_HYGIENE=1   same as --free-tier-hygiene
EOF
  echo
  echo "What would you like to do?"
  echo "  1) Start proxy (foreground)"
  echo "  2) Start proxy (background)"
  echo "  3) Test the endpoint"
  echo "  4) Check health"
  echo "  5) Show this help again"
  echo "  q) Quit"
  read -r -p "Choice: " _learn_choice
  case "$_learn_choice" in
    1) exec bash "$0" ;;
    2) exec bash "$0" --background ;;
    3) exec curl -s http://localhost:4000/v1/chat/completions \
           -H "Authorization: Bearer anything" \
           -H "Content-Type: application/json" \
           -d '{"model":"free-mode","messages":[{"role":"user","content":"1+1?"}],"max_tokens":50}' ;;
    4) exec curl -s http://localhost:4000/health/readiness ;;
    5) learn_more ;;
    q|Q|quit|"") echo "Bye."; exit 0 ;;
    *) echo "Unknown choice."; learn_more ;;
  esac
}

set -euo pipefail

cd "$(dirname "$0")/.."

# tools/litellm_free_tier_router.py subclasses litellm.Router, and litellm >= 1.111 raises
# "Router cannot be subclassed" at import time — pin the last version that still allows it.
LITELLM_VERSION="${LITELLM_VERSION:-1.86.0}"
KEYS_FILE="${KEYS_FILE:-$HOME/dbpasses.txt}"
CONFIG="${CONFIG:-litellm_config.yaml}"
ALLOW_PAID_SPILLOVER="${ALLOW_PAID_SPILLOVER:-0}"   # free-first: free pools never fall through to paid
PORT="${PORT:-4000}"
BG=0
FREE_TIER_HYGIENE="${FREE_TIER_HYGIENE:-0}"
LOG="${PROXY_LOG:-/tmp/litellm_proxy.log}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --background|-b) BG=1; shift ;;
    --port)          PORT="$2"; shift 2 ;;
    --config)        CONFIG="$2"; shift 2 ;;
    --keys-file)     KEYS_FILE="$2"; shift 2 ;;
    --free-tier-hygiene) FREE_TIER_HYGIENE=1; shift ;;
    --learn-more|--menu|-m)
      learn_more
      exit 0 ;;
    -h|--help)
      sed -n '2,25p' "$0"
      exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [[ ! -f "$KEYS_FILE" ]]; then
  echo "ERROR: keys file not found: $KEYS_FILE" >&2
  exit 1
fi
if [[ ! -f "$CONFIG" ]]; then
  echo "ERROR: config not found: $CONFIG" >&2
  exit 1
fi
if [[ "$ALLOW_PAID_SPILLOVER" != "0" && "$ALLOW_PAID_SPILLOVER" != "1" ]]; then
  echo "ERROR: ALLOW_PAID_SPILLOVER must be 0 or 1 (got: $ALLOW_PAID_SPILLOVER)" >&2
  exit 2
fi

proxy_healthy() {
  python3 - "$PORT" << 'PY' >/dev/null 2>&1
import sys
import urllib.request

port = sys.argv[1]
urls = [f"http://127.0.0.1:{port}/health/liveliness", f"http://127.0.0.1:{port}/health"]
ok = False
for url in urls:
    try:
        with urllib.request.urlopen(url, timeout=2.5) as resp:
            if resp.getcode() == 200:
                ok = True
                break
    except Exception:
        continue
raise SystemExit(0 if ok else 1)
PY
}

if proxy_healthy; then
  echo "[litellm-proxy] already running on port ${PORT}; skipping restart."
  exit 0
fi

if pgrep -f "litellm --config" >/dev/null 2>&1; then
  echo "[litellm-proxy] litellm process already running; skipping restart."
  exit 0
fi

ensure_litellm_runtime() {
  if [[ -x .venv/bin/litellm ]]; then
    return 0
  fi

  echo "[litellm-proxy] runtime missing (.venv/bin/litellm). Bootstrapping..."

  if ! command -v python3 >/dev/null 2>&1; then
    echo "ERROR: python3 not found in PATH; cannot bootstrap LiteLLM runtime." >&2
    return 1
  fi

  if [[ ! -d .venv ]]; then
    echo "[litellm-proxy] creating virtualenv: .venv"
    python3 -m venv .venv
  fi

  echo "[litellm-proxy] installing litellm[proxy]==${LITELLM_VERSION} into .venv (first run may take ~1-2 min)"
  .venv/bin/python -m pip install --upgrade pip >/dev/null
  .venv/bin/python -m pip install "litellm[proxy]==${LITELLM_VERSION}"

  if [[ ! -x .venv/bin/litellm ]]; then
    echo "ERROR: bootstrap finished but .venv/bin/litellm still missing." >&2
    return 1
  fi

  echo "[litellm-proxy] runtime bootstrap complete."
}

ensure_litellm_runtime

# ---------------------------------------------------------------------------
# Runtime spillover policy switch
#   ALLOW_PAID_SPILLOVER=1 (default): free groups can fall back to paid groups.
#   ALLOW_PAID_SPILLOVER=0: free groups stay free-only; when free pools exhaust,
#                           requests can fail/wait instead of spending paid keys.
# ---------------------------------------------------------------------------
ACTIVE_CONFIG="$CONFIG"
if [[ "$ALLOW_PAID_SPILLOVER" == "0" ]]; then
  ACTIVE_CONFIG="$(pwd)/litellm_config.nospillover.generated.yaml"   # beside the config: a /tmp copy breaks tools.litellm_smart_cooldown imports
  cp "$CONFIG" "$ACTIVE_CONFIG"

  python3 - "$ACTIVE_CONFIG" << 'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

replacements = [
    (r'^(\s*-\s*hybrid-model:\s*)\[[^\]]*\]', r'\1["free-mode-large", "free-mode"]'),
    (r'^(\s*-\s*free-mode:\s*)\[[^\]]*\]', r'\1["free-mode-large"]'),
    (r'^(\s*-\s*free-mode-large:\s*)\[[^\]]*\]', r'\1["free-mode"]'),
    (r'^(\s*-\s*free-mode-fast:\s*)\[[^\]]*\]', r'\1["free-mode", "free-mode-large"]'),
    (r'^(\s*-\s*free-mode-tools:\s*)\[[^\]]*\]', r'\1["free-mode-fast", "free-mode", "free-mode-large"]'),
]

for pattern, repl in replacements:
    text = re.sub(pattern, repl, text, flags=re.MULTILINE)

path.write_text(text, encoding="utf-8")
PY

  echo "[litellm-proxy] paid spillover: DISABLED (ALLOW_PAID_SPILLOVER=0)"
else
  echo "[litellm-proxy] paid spillover: ENABLED (ALLOW_PAID_SPILLOVER=1)"
fi

# ---------------------------------------------------------------------------
# Parse keys from ~/dbpasses.txt (same label→value pattern as
# tools/consult_multi.py). Each ENV name maps to a label string in the file.
# ---------------------------------------------------------------------------
parse_key() {
  # $1=label, $2=env_var_to_set
  local label="$1" env="$2"
  local val
  # Trim BOTH leading and trailing whitespace so labels under sections like
  # "==PAID_APIS==" (which are indented with 2 spaces: "  XIAOMI_MIMO_TOKEN_PLAN",
  # "  ANTROPHIC") still match the bare labels passed to parse_key.
  # Also handles trailing spaces on labels like "NOUS API KEY ...: ".
  # Smart-skip sub-label lines after the main label. The file has patterns like
  #   GROK:
  #   GROK_SUPER             ← header, NOT the key
  #   xai-YwdFWzx...         ← actual key
  # Rules for what counts as a "value" line:
  #   - non-empty after trim
  #   - NOT a pure-uppercase identifier (skips GROK_SUPER, ANTR, CHUTES_API_KEY_FREE)
  #   - NOT ending in ':' (skips continuation labels)
  #   - NOT a URL (skips https://hypereal.cloud/-style annotation lines)
  val="$(awk -v lbl="$label" '
    { line=$0; gsub(/^[ \t]+|[ \t]+$/, "", line) }
    # Labels can carry a trailing annotation (e.g. "BLUESMIND API KEY, BLUEMINDS-BETA",
    # or "ANYAPI(https://api.anyapi.ai/v1)"), and exact equality then never matches — the
    # key was silently never exported and every deployment for that provider answered 401.
    # Match on "line starts with the label" instead.
    index(line, lbl) == 1 { found=1; next }
    found && NF > 0 {
      if (line ~ /^[A-Z][A-Z0-9_]*$/) next
      if (line ~ /:$/) next
      if (line ~ /^https?:/) next
      if (line ~ /^={2,}/) next
      print line; exit
    }
  ' "$KEYS_FILE")"
  if [[ -n "$val" ]]; then
    # dbpasses values often carry a trailing annotation, e.g.
    #   sk-abc...            # free tier 20 rpm
    # Exporting that verbatim puts spaces and prose inside the key, so every request
    # built from it is rejected. Strip the comment and trim both ends.
    val="${val%%[[:space:]]#*}"
    val="$(printf '%s' "$val" | sed -E 's/[[:space:]]+$//; s/^[[:space:]]+//')"
    export "$env=$val"
  fi
}

parse_key "NVIDIA:"                                                                  NVIDIA_API_KEY
parse_key "NVIDIA ALT KEY:"                                                          NVIDIA_API_KEY_ALT
parse_key "GROQ FREE KEY:"                                                           GROQ_API_KEY
parse_key "GOOGLE GEMINI API KEY:"                                                   GEMINI_API_KEY
parse_key "GOOGLE GEMIINI API KEY ALT:"                                              GEMINI_API_KEY_ALT
parse_key "GOOGLE GEMINI API KEY ALT2:"                                              GEMINI_API_KEY_ALT2
parse_key "GITHUB MODELS API KEY:"                                                   GITHUB_MODELS_KEY
parse_key "TOGETHER AI API KEY:"                                                     TOGETHER_API_KEY
parse_key "CEREBRAS_FREE_API_KEY:"                                                   CEREBRAS_API_KEY
parse_key "COHERE_TRIAL_API_KEY"                                                    COHERE_API_KEY
parse_key "HUGGING_FACE_TOKEN"                                                       HF_API_TOKEN
parse_key "FIREWORKS FREE API KEY:"                                                  FIREWORKS_API_KEY
parse_key "DEEPINFRA API KEY:"                                                       DEEPINFRA_API_KEY
parse_key "DEEPINFRA API KEY ALT:"                                                   DEEPINFRA_API_KEY_ALT
parse_key "NOUS API KEY (USE ONLY FREE MODELS):"                                     NOUS_API_KEY
parse_key "MISTRAL API KEY:"                                                         MISTRAL_API_KEY
parse_key "AIMLAPI.COM"                                                              AIMLAPI_FREE_KEY
parse_key "HYPEREAL CLOUD API KEY:"                                                  HYPEREAL_API_KEY
parse_key "Cloudflare account iD:"                                                   CF_ACCOUNT_ID
parse_key "Cloudflare API key:"                                                      CF_API_TOKEN

# --- Alt keys (extra rotation slots for already-wired providers) ---
parse_key "GITHUB MODELS API KEY2:"                                                  GITHUB_MODELS_KEY2
parse_key "TOGETHER AI API KEY ALT:"                                                 TOGETHER_API_KEY_ALT
parse_key "FIREWORKS FREE API KEY ALT:"                                              FIREWORKS_API_KEY_ALT
parse_key "NOUS API KEY ALT USE ONLY FREE MODELS:"                                   NOUS_API_KEY_ALT
parse_key "MISTRAL API KEY ALT:"                                                     MISTRAL_API_KEY_ALT
parse_key "MISTRAL API KEY ALT2:"                                                    MISTRAL_API_KEY_ALT2
parse_key "AIMLAPIKEY PAID (\$20 limit):"                                            AIMLAPI_PAID_KEY
parse_key "HYPEREAL CLOUD API KEY 2:"                                                HYPEREAL_API_KEY_ALT
parse_key "HUGGING_FACE_TOKEN ALT(TRIED FINE GRAIN AND SETTING BUNCH OF CHECKBOXES):" HF_API_TOKEN_ALT
parse_key "HUGGINF_FACE TOKEN ALT2(READ):"                                           HF_API_TOKEN_READ

# --- New providers (file uses no-colon header style here) ---
# OpenRouter ships two keys under one brand label: the paid one carries a $ cap, the FREE one a
# $0 limit that may only reach :free models. Prefix matching would bind both to the first label.
parse_key "OPEN ROUTER API KEY (OPENROUTER)-->FREE KEY"                                OPENROUTER_API_KEY
parse_key "OPEN ROUTER API KEY (OPENROUTER)-->PAID KEY"                                OPENROUTER_PAID_API_KEY
parse_key "OPEN ROUTER API KEY"                                                        OPENROUTER_API_KEY   # legacy single-label layout
parse_key "OFOX_API_KEY"                                                             OFOX_AI_KEY
parse_key "GROK:"                                                                    XAI_API_KEY      # = GROK NEW (first under GROK:)
parse_key "GROK NEW2:"                                                               XAI_API_KEY_ALT  # second xAI key
parse_key "GROQ_API_KEY"                                                             GROQ_API_KEY_ALT # second Groq key (no-colon label, line 138)
parse_key "OLLAMA_CLOUD_KEY"                                                         OLLAMA_CLOUD_KEY
parse_key "ANTROPHIC"                                                                ANTHROPIC_API_KEY
parse_key "ANTR_MAY2026"                                                             ANTHROPIC_API_KEY_ALT
parse_key "DEEPSEEK_API"                                                             DEEPSEEK_API_KEY
parse_key "XIAOMI_MIMO_TOKEN_PLAN"                                                   XIAOMI_MIMO_TOKEN_PLAN
parse_key "KIMI_MOONSHOT_APIKEY"                                                     MOONSHOT_API_KEY
parse_key "KIMI_MOONSHOT_APIKEY2"                                                    MOONSHOT_API_KEY_ALT
parse_key "SAMBANOVA_API_KEY:"                                                       SAMBANOVA_API_KEY
parse_key "OPENAI_KEY"                                                               OPENAI_API_KEY
parse_key "QWEN_API_KEY_PRO"                                                         QWEN_API_KEY
parse_key "CHUTES"                                                                   CHUTES_API_KEY
parse_key "LLM7_API_KEY_FREE"                                                        LLM7_API_KEY
parse_key "INCEPTION_AI_KEY"                                                         INCEPTION_API_KEY
# dbpasses labels this "SUBQ Token ($5 free credit+$20 more added )" — dollar signs and
# parens included — so the label must be quoted exactly; prefix matching handles the tail.
parse_key "SUBQ Token"                                                                SUBQ_API_KEY
parse_key "NOVITA API KEY:"                                                         NOVITA_API_KEY
parse_key "CURSOR_API_KEY"                                                           CURSOR_API_KEY
parse_key "KILOCODE_API_KEY"                                                         KILOCODE_API_KEY
parse_key "OPENCODE_API_KEY"                                                         OPENCODE_API_KEY
# The 'OPENCODE_API_KEY' label above holds a DEAD key (api_key_expired, verified
# 2026-11-12). The live OpenCode Zen credential is filed under
# OPENCODE_OPENAI_KEY_NOV112026 — it was previously mislabelled as an OpenAI key,
# which is why it looked like an OpenAI credential. parse_key() matches whole
# lines, so this does not collide with "OPENAI_KEY". Added AFTER the stale line
# so it wins.
parse_key "OPENCODE_OPENAI_KEY_NOV112026"                                            OPENCODE_API_KEY
# Backup OpenCode Zen credential. Same account tier as the primary: /models 200,
# free ids 429 FreeUsageLimit, paid ids 402. Wired so it is picked up the moment
# either account is funded or the free gate lifts.
parse_key "OPENCODE_API_KEY_ALT"                                                     OPENCODE_API_KEY_ALT
parse_key "BLUESMIND API KEY"                                                        BLUESMIND_API_KEY
parse_key "MEGANOVA_API_KEY"                                                         MEGANOVA_API_KEY
parse_key "ANYAPI"                                                                   ANYAPI_API_KEY
parse_key "MISTRAL API KEY NEW"                                                      MISTRAL_API_KEY_NEW
parse_key "SCALEWAY"                                                                 SCALEWAY_API_KEY
parse_key "DEEPINFRA API KEY_BEST:"                                                   DEEPINFRA_API_KEY_BEST
parse_key "KIMI AI API KEY part of PROJECT:"                                          KIMI_PLATFORM_API_KEY
parse_key "OLLAMA_ALT"                                                                OLLAMA_CLOUD_TOKEN

# --- Free-tier credentials present in dbpasses.txt but never exported (added 2026-11-12) ---
# parse_key() matches the label as a WHOLE LINE, so exact spelling matters,
# including the trailing spaces inside some labels below.
parse_key "SILICONFLOW.com API KEY:"                                            SILICONFLOW_API_KEY
parse_key "PUBLIC AI KEY"                                                       PUBLICAI_API_KEY
parse_key "HYPERBOLIC API KEY :"                                                HYPERBOLIC_API_KEY
parse_key "MODELSCOPE API KEY :"                                                MODELSCOPE_API_KEY
parse_key "FEATHER API KEY:"                                                    FEATHERLESS_API_KEY
parse_key "ORCAROUTER.AI"                                                       ORCAROUTER_API_KEY
parse_key "ORCAROUTER.AI alterative key (november 2026)"                        ORCAROUTER_API_KEY_ALT
parse_key "REQUESTY API KEY (200 free requests a day)"                          REQUESTY_API_KEY
parse_key "ZAI_API_KEY"                                                          ZAI_API_KEY
parse_key "ZAI_API_KEY2:"                                                        ZAI_API_KEY2
parse_key "ZAI_API_KEY3_NOV2026:"                                                ZAI_API_KEY3
parse_key "WAFER_API_KEY:"                                                       WAFER_API_KEY
parse_key "VERCEL AI API KEY:"                                                   VERCEL_AI_API_KEY
parse_key "INFRON API KEY(FREE 1000 requests a day ):"                           INFRON_API_KEY
parse_key "INFRON API KEY ALT:"                                                  INFRON_API_KEY_ALT
parse_key "UPSTAGE.AI API KEY"                                                   UPSTAGE_API_KEY
parse_key "UPSTAGE.AI ALT API KEY"                                               UPSTAGE_API_KEY_ALT
parse_key "EXA API KEY for serach"                                               EXA_API_KEY
parse_key "EXA_API_KEY"                                                          EXA_API_KEY_ALT
parse_key "FIRECRAWL API KEY"                                                    FIRECRAWL_API_KEY
parse_key "AIONLABS API KEY:"                                                    AIONLABS_API_KEY
parse_key "OPENCODE.AI API KEY test (try Big Pickle or other free models)"        OPENCODE_API_KEY_ALT

# Assemble the full per-account Cloudflare Workers AI URL once so the litellm
# config can reference $CF_API_BASE (litellm's per-provider `account_id` param
# doesn't accept os.environ/... interpolation on the cloudflare provider).
if [[ -n "${CF_ACCOUNT_ID:-}" ]]; then
  export CF_API_BASE="https://api.cloudflare.com/client/v4/accounts/${CF_ACCOUNT_ID}/ai/v1"
  export CLOUDFLARE_ACCOUNT_ID="${CF_ACCOUNT_ID}"   # litellm cloudflare/ provider reads this name
fi

# ---------------------------------------------------------------------------
# Dynamic free-model discovery (run on every start)
#
# Hardcoded model IDs rot: `nvidia_nim/meta/llama-3.1-8b-instruct` was retired
# 2026-08-26 and returned HTTP 410 for months while the config still listed it.
# Gateway catalogs (Kilo, OpenCode) are always current, so we re-read them at
# boot and merge the free ones into ULTRA_FREE_KILO / ULTRA_FREE_OPENCODE.
# Fail-open: if discovery fails, we start from the static config unchanged.
#   LITELLM_DYNAMIC_MODELS=0   disable entirely
#   LITELLM_DYNAMIC_PROVIDERS= kilo,opencode,gemini (default)
#   OPENROUTER_FREE_RPM=       weight for the ULTRA_FREE_OPENROUTER group (default 2)
#
# OpenRouter note: its free pool is metered PER ACCOUNT, not per model —
# 50 req/day with no credit, 1000 req/day once any credit is bought. It is a
# shared budget, so ULTRA_FREE_OPENROUTER is kept at a low rpm weight and is only
# reached as a fallback. Check remaining quota: GET /api/v1/key ->
# free_model_daily_requests.
# ---------------------------------------------------------------------------
if [[ "${LITELLM_DYNAMIC_MODELS:-1}" == "1" ]]; then
  PY_BIN=".venv/bin/python"
  [[ -x "$PY_BIN" ]] || PY_BIN="python3"
  # IMPORTANT: the merged config must live in the repo root, not /tmp. LiteLLM
  # resolves `callbacks: tools.xxx.yyy` relative to the CONFIG FILE's directory,
  # so a /tmp config makes the callback import fail and the proxy exits.
  DYNAMIC_OUT="$PWD/litellm_config.runtime.yaml"
  # Keep discovery output OUT of $LOG: litellm opens $LOG with `>` moments later
  # and truncates it, so every "why was provider X skipped" line vanished.
  DYNAMIC_LOG="${DYNAMIC_LOG:-/tmp/litellm_dynamic.log}"
  # Belt and braces for the same resolution path.
  export PYTHONPATH="$PWD${PYTHONPATH:+:$PYTHONPATH}"
  if "$PY_BIN" tools/litellm_dynamic_models.py \
        --base "$ACTIVE_CONFIG" \
        --out "$DYNAMIC_OUT" \
        --providers "${LITELLM_DYNAMIC_PROVIDERS:-kilo,opencode,gemini,pins,openrouter}" \
        >>"$DYNAMIC_LOG" 2>&1; then
    ACTIVE_CONFIG="$DYNAMIC_OUT"
    echo "[litellm-proxy] dynamic models: merged (+free gateway models) — log: $DYNAMIC_LOG"
  else
    echo "[litellm-proxy] dynamic models: skipped (kept static config) — log: $DYNAMIC_LOG"
  fi
fi

# ---------------------------------------------------------------------------
# Free-tier hygiene (EXPERIMENTAL, OPT-IN, DEFAULT OFF)
#   --free-tier-hygiene | LITELLM_FREE_TIER_HYGIENE=1|true|yes|on  enable
#
# LiteLLM's proxy builds its router internally via litellm.Router.from_config
# and has no `custom_router` config hook in the pinned version. When enabled we
# drop a sitecustomize.py onto PYTHONPATH (tools/free_tier_bootstrap) that swaps
# litellm.Router for our FreeTierRouter subclass at interpreter startup. When the
# flag is off (default) that directory is never on the path, nothing is patched,
# and routing is identical to stock — no model_list entry is ever changed.
# ---------------------------------------------------------------------------
if [[ "${LITELLM_FREE_TIER_HYGIENE:-0}" == "1" || \
      "${LITELLM_FREE_TIER_HYGIENE:-0}" == "true" || \
      "${LITELLM_FREE_TIER_HYGIENE:-0}" == "yes" || \
      "${LITELLM_FREE_TIER_HYGIENE:-0}" == "on" ]]; then
  FREE_TIER_HYGIENE=1
fi
if [[ "$FREE_TIER_HYGIENE" == "1" ]]; then
  export LITELLM_FREE_TIER_HYGIENE=1
  export PYTHONPATH="$PWD/tools/free_tier_bootstrap${PYTHONPATH:+:$PYTHONPATH}"
  echo "[litellm-proxy] free-tier hygiene: ENABLED (experimental; FreeTierRouter)"
else
  echo "[litellm-proxy] free-tier hygiene: OFF (default; stock router)"
fi

# Pre-flight: which keys did we successfully load?
loaded=0; total=0
for v in NVIDIA_API_KEY NVIDIA_API_KEY_ALT GROQ_API_KEY GEMINI_API_KEY GEMINI_API_KEY_ALT GEMINI_API_KEY_ALT2 \
         GITHUB_MODELS_KEY GITHUB_MODELS_KEY2 TOGETHER_API_KEY TOGETHER_API_KEY_ALT \
         CEREBRAS_API_KEY COHERE_API_KEY HF_API_TOKEN HF_API_TOKEN_ALT HF_API_TOKEN_READ \
         FIREWORKS_API_KEY FIREWORKS_API_KEY_ALT DEEPINFRA_API_KEY DEEPINFRA_API_KEY_ALT \
         NOUS_API_KEY NOUS_API_KEY_ALT MISTRAL_API_KEY MISTRAL_API_KEY_ALT MISTRAL_API_KEY_ALT2 \
         AIMLAPI_FREE_KEY AIMLAPI_PAID_KEY HYPEREAL_API_KEY HYPEREAL_API_KEY_ALT \
         CF_ACCOUNT_ID CF_API_TOKEN OPENROUTER_API_KEY OFOX_AI_KEY XAI_API_KEY \
         OLLAMA_CLOUD_KEY ANTHROPIC_API_KEY ANTHROPIC_API_KEY_ALT DEEPSEEK_API_KEY \
         MOONSHOT_API_KEY MOONSHOT_API_KEY_ALT OPENAI_API_KEY QWEN_API_KEY CHUTES_API_KEY LLM7_API_KEY \
         INCEPTION_API_KEY NOVITA_API_KEY CURSOR_API_KEY KILOCODE_API_KEY OPENCODE_API_KEY \
         BLUESMIND_API_KEY XAI_API_KEY_ALT GROQ_API_KEY_ALT \
         DEEPINFRA_API_KEY_BEST KIMI_PLATFORM_API_KEY OLLAMA_CLOUD_TOKEN; do
  total=$((total+1))
  # `-v` tests whether the variable named by $v is set. The old `${!v:-}` form is
  # rejected by bash ("invalid variable name") because indirect expansion cannot
  # be combined with a default value — and under `set -e` it aborted the launch.
  if [[ -v $v ]]; then loaded=$((loaded+1)); fi
done
echo "[litellm-proxy] keys loaded: $loaded / $total"
echo "[litellm-proxy] config: $ACTIVE_CONFIG"
echo "[litellm-proxy] port:   $PORT"

# Record this restart in a history file so the monitor can correctly classify
# Roo "Connection error" diagnostics that coincide with restart windows.
RESTART_HISTORY="${RESTART_HISTORY:-/tmp/litellm_restart_history.jsonl}"
record_restart() {
  python3 -c "
import json, datetime
with open('$RESTART_HISTORY', 'a') as fh:
    fh.write(json.dumps({
        'utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
        'pid': $1,
        'config': '$ACTIVE_CONFIG',
        'port': '$PORT',
    }) + '\n')
"
}

if [[ $BG -eq 1 ]]; then
  echo "[litellm-proxy] starting in background, log → $LOG"
  nohup .venv/bin/litellm --config "$ACTIVE_CONFIG" --port "$PORT" --num_workers 1 \
    > "$LOG" 2>&1 &
  PID=$!
  record_restart "$PID"
  echo "[litellm-proxy] PID: $PID  (kill with: kill $PID)"
  echo "[litellm-proxy] tail -f $LOG  to watch"
  # Preload the latency-first local group so its first request is not a cold
  # model load (3-23s measured). Non-fatal and detached: ollama may be absent.
  if [[ "${WARM_LOCAL_FAST:-1}" == "1" && -f tools/warm_litellm_local_fast.sh ]]; then
    nohup bash tools/warm_litellm_local_fast.sh --config "$ACTIVE_CONFIG" \
      > /tmp/litellm_warm.log 2>&1 &
  fi
else
  record_restart "$$"
  exec .venv/bin/litellm --config "$ACTIVE_CONFIG" --port "$PORT" --num_workers 1
fi
