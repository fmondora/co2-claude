#!/usr/bin/env bash
# PostToolUse hook: estimate tokens from tool call and log environmental impact
# Input on stdin: JSON with session_id, tool_name, tool_input, tool_response
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/co2-factors.env"

LOG_DIR="$HOME/.claude/co2/logs"
mkdir -p "$LOG_DIR"
TODAY=$(date +%Y-%m-%d)
LOG_FILE="$LOG_DIR/co2-daily-${TODAY}.jsonl"

INPUT=$(cat)

TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // "unknown"')
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // "unknown"')

INPUT_WORDS=$(echo "$INPUT" | jq -r '(.tool_input // {}) | tostring' | wc -w | tr -d ' ')
OUTPUT_WORDS=$(echo "$INPUT" | jq -r '[.tool_response.stdout // "", .tool_response.stderr // ""] | join(" ")' | wc -w | tr -d ' ')

case "$TOOL_NAME" in
  Read|Glob|Grep)       OVERHEAD=200 ;;
  Edit|Write)           OVERHEAD=300 ;;
  Bash)                 OVERHEAD=400 ;;
  Agent)                OVERHEAD=2000 ;;
  *)                    OVERHEAD=150 ;;
esac

EST_TOKENS=$(( (INPUT_WORDS * 13 / 10) + (OUTPUT_WORDS * 13 / 10) + OVERHEAD ))

GCO2E=$(awk "BEGIN {printf \"%.4f\", $EST_TOKENS / 1000 * $CO2_PER_1K_TOKENS}")
WH=$(awk "BEGIN {printf \"%.6f\", $EST_TOKENS / 1000 * $WH_PER_1K_TOKENS}")
ML=$(awk "BEGIN {printf \"%.4f\", $EST_TOKENS / 1000 * $ML_PER_1K_TOKENS}")

TS=$(date +%Y-%m-%dT%H:%M:%S)

printf '{"ts":"%s","session":"%s","tool":"%s","est_tokens":%d,"gco2e":%s,"wh":%s,"ml":%s}\n' \
  "$TS" "$SESSION_ID" "$TOOL_NAME" "$EST_TOKENS" "$GCO2E" "$WH" "$ML" >> "$LOG_FILE"
