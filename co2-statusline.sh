#!/usr/bin/env bash
# Status line: repo/branch + environmental impact (CO2, water, energy)
#
# Claude Code: per-request usage in the transcript (never context_window).
# Grok Build:  context_window.session_usage on stdin — billed session totals.
# Codex CLI:   last total_token_usage in ~/.codex/sessions/**/rollout-*.jsonl
#              (no custom statusline hook; use --codex, a skill, or tmux).
#
#   --segment   impact trio only, for composing into another statusline
#   --codex     read the latest Codex rollout for this cwd
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=co2-factors.env
source "$SCRIPT_DIR/co2-factors.env"
# shellcheck source=co2-lib.sh
source "$SCRIPT_DIR/co2-lib.sh"

SEGMENT=0
FORCE_CODEX=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --segment) SEGMENT=1; shift ;;
    --codex)   FORCE_CODEX=1; shift ;;
    *) break ;;
  esac
done

INPUT=$(cat || true)
[[ -n "$INPUT" ]] || INPUT='{}'
echo "$INPUT" | jq -e . >/dev/null 2>&1 || INPUT='{}'

DIR=$(echo "$INPUT" | jq -r '.workspace.current_dir // .cwd // "."')
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // "unknown"')
TRANSCRIPT=$(echo "$INPUT" | jq -r '.transcript_path // ""')
COST_USD=$(echo "$INPUT" | jq -r '.cost.total_cost_usd // 0')
MODEL=$(echo "$INPUT" | jq -r '.model.id // .model.display_name // "unknown"')
BRANCH=$(echo "$INPUT" | jq -r '.workspace.branch // empty')
if [[ -z "$BRANCH" ]]; then
  BRANCH=$(cd "$DIR" 2>/dev/null && git -c core.useBuiltinFSMonitor=false rev-parse --abbrev-ref HEAD 2>/dev/null || true)
fi

is_grok=0
is_codex=$FORCE_CODEX
if echo "$INPUT" | jq -e '.context_window.session_usage != null or (.transcript_path // "" | test("updates\\.jsonl|\\.grok/sessions"))' >/dev/null 2>&1; then
  is_grok=1
fi
if echo "$INPUT" | jq -e '.transcript_path // "" | test("\\.codex/sessions")' >/dev/null 2>&1; then
  is_codex=1
fi

TODAY=$(date +%Y-%m-%d)
STATE='{}'

if [[ "$is_grok" -eq 1 ]]; then
  IN=$(echo "$INPUT" | jq -r '.context_window.session_usage.input_tokens // .context_window.session_input_tokens // 0')
  CC=$(echo "$INPUT" | jq -r '.context_window.session_usage.cache_creation_input_tokens // 0')
  CR=$(echo "$INPUT" | jq -r '.context_window.session_usage.cache_read_input_tokens // 0')
  OUT=$(echo "$INPUT" | jq -r '.context_window.session_usage.output_tokens // .context_window.session_output_tokens // 0')
  STATE=$("$SCRIPT_DIR/co2-usage.sh" --snapshot "g:${SESSION_ID}" "$MODEL" "$TODAY" "$IN" "$CC" "$CR" "$OUT" 2>/dev/null || echo '{}')
elif [[ "$is_codex" -eq 1 ]]; then
  CODEX_HOME="${CODEX_HOME:-$HOME/.codex}"
  ROLL=""
  if [[ -n "$TRANSCRIPT" && -f "$TRANSCRIPT" ]]; then
    ROLL="$TRANSCRIPT"
  else
    # Latest rollout; prefer one whose cwd matches if we can.
    ROLL=$(ls -t "$CODEX_HOME"/sessions/*/*/*/rollout-*.jsonl 2>/dev/null | head -1 || true)
  fi
  SID="$SESSION_ID"
  if [[ "$SID" == "unknown" && -n "$ROLL" ]]; then
    SID=$(basename "$ROLL" .jsonl)
  fi
  if [[ -n "$ROLL" ]]; then
    STATE=$("$SCRIPT_DIR/co2-usage.sh" --codex "$ROLL" "x:${SID}" 2>/dev/null || echo '{}')
  fi
else
  STATE=$("$SCRIPT_DIR/co2-usage.sh" "$TRANSCRIPT" "$SESSION_ID" 2>/dev/null || echo '{}')
fi

S_TEQ=$(echo "$STATE" | jq -r --arg d "$TODAY" '(.days[$d] // .teq // 0)')

if [[ -f "$CO2_LEDGER" ]] && jq -e . "$CO2_LEDGER" >/dev/null 2>&1; then
  D_TEQ=$(jq -r --arg d "$TODAY" '.[$d] // 0' "$CO2_LEDGER")
else
  D_TEQ="$S_TEQ"
fi

read -r S_WH S_CO2 S_ML <<<"$(co2_impact "$S_TEQ")"
read -r _ D_CO2 _ <<<"$(co2_impact "$D_TEQ")"

S_CO2_TXT=$(co2_fmt_co2 "$S_CO2")
S_ML_TXT=$(co2_fmt_ml "$S_ML")
S_WH_TXT=$(co2_fmt_wh "$S_WH")
D_CO2_TXT=$(co2_fmt_co2 "$D_CO2")
EQ=$(co2_fmt_eq "$D_CO2")
USD=$(co2_fmt_usd "$COST_USD")
COLOR=$(co2_ansi "$S_CO2")

IMPACT="$(co2_paint "$COLOR" "💨${S_CO2_TXT}") 💧${S_ML_TXT} ⚡${S_WH_TXT}"

if [[ "$SEGMENT" -eq 1 ]]; then
  printf '%s\n' "$IMPACT"
  exit 0
fi

REPO=$(basename "$DIR")
WHERE="$REPO"
[[ -n "$BRANCH" && "$BRANCH" != "null" ]] && WHERE="$WHERE · $BRANCH"

TRAIL="oggi ${D_CO2_TXT}${EQ}"
[[ -n "$USD" ]] && TRAIL="$TRAIL  $USD"

printf '%s  %s  \033[2m%s\033[0m\n' "$WHERE" "$IMPACT" "$TRAIL"
