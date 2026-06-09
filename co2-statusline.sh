#!/usr/bin/env bash
# Status line: repo/branch + environmental impact (CO2, water, energy)
# Input on stdin: JSON with workspace, context_window, session_id
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/co2-factors.env"

INPUT=$(cat)

DIR=$(echo "$INPUT" | jq -r '.workspace.current_dir')
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // "unknown"')
BRANCH=$(cd "$DIR" 2>/dev/null && git -c core.useBuiltinFSMonitor=false rev-parse --abbrev-ref HEAD 2>/dev/null || true)

# Real tokens from current session
TOTAL_INPUT=$(echo "$INPUT" | jq -r '.context_window.total_input_tokens // 0')
TOTAL_OUTPUT=$(echo "$INPUT" | jq -r '.context_window.total_output_tokens // 0')
TK=$(( TOTAL_INPUT + TOTAL_OUTPUT ))

# Session impact
S_CO2=$(awk "BEGIN {printf \"%.0f\", $TK/1000*$CO2_PER_1K_TOKENS}")
S_WH=$(awk  "BEGIN {printf \"%.2f\", $TK/1000*$WH_PER_1K_TOKENS}")
S_ML=$(awk  "BEGIN {printf \"%.0f\", $TK/1000*$ML_PER_1K_TOKENS}")

# Daily total (other sessions) from JSONL log
TODAY=$(date +%Y-%m-%d)
LOG_FILE="$HOME/.claude/co2/logs/co2-daily-${TODAY}.jsonl"
O_CO2=0; O_WH=0; O_ML=0

if [[ -f "$LOG_FILE" ]]; then
  OTHER=$(grep -v "\"session\":\"${SESSION_ID}\"" "$LOG_FILE" 2>/dev/null || true)
  if [[ -n "$OTHER" ]]; then
    O_CO2=$(echo "$OTHER" | jq -s '[.[].gco2e // 0] | add // 0')
    O_WH=$(echo "$OTHER"  | jq -s '[.[].wh // 0] | add // 0')
    O_ML=$(echo "$OTHER"  | jq -s '[.[].ml // 0] | add // 0')
  fi
fi

D_CO2=$(awk "BEGIN {printf \"%.0f\", $S_CO2 + $O_CO2}")

# Formatting
fmt_co2() {
  if [[ "$1" -eq 0 ]]; then echo "0gEq"
  elif [[ "$1" -lt 1 ]]; then echo "<1gEq"
  else echo "${1}gEq"
  fi
}

fmt_wh() {
  awk "BEGIN {v=$1; if(v<0.01) printf \"<0.01Wh\"; else if(v<1) printf \"%.2fWh\",v; else printf \"%.1fWh\",v}"
}

fmt_ml() {
  if [[ "$1" -eq 0 ]]; then echo "0mL"
  elif [[ "$1" -lt 1000 ]]; then echo "${1}mL"
  else awk "BEGIN {printf \"%.1fL\", $1/1000}"
  fi
}

SC=$(fmt_co2 "$S_CO2")
SW=$(fmt_wh "$S_WH")
SM=$(fmt_ml "$S_ML")
DC=$(fmt_co2 "$D_CO2")

REPO=$(basename "$DIR")
echo "📁 ${REPO}${BRANCH:+ ($BRANCH)} 💨${SC} 💧${SM} ⚡${SW} (🪫${DC})"
