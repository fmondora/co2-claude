#!/usr/bin/env bash
# Status line: repo/branch + environmental impact (CO2, water, energy)
#
# Reads real per-request token usage from the session transcript (see
# co2-usage.sh), never from context_window — that field is a snapshot of the
# LAST API response, not the session total, so with prompt caching it
# understates actual consumption by an order of magnitude on long sessions.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=co2-factors.env
source "$SCRIPT_DIR/co2-factors.env"

INPUT=$(cat)

DIR=$(echo "$INPUT" | jq -r '.workspace.current_dir // "."')
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // "unknown"')
TRANSCRIPT=$(echo "$INPUT" | jq -r '.transcript_path // ""')
# Claude Code computes this client-side at list price. On a seat-based plan
# (Team, Pro, Max) it is NOT what anyone is billed — the marginal cost of a
# request there is zero. Read it as "what this session would have cost on
# pay-as-you-go", which is the honest comparison, not an invoice line.
COST_USD=$(echo "$INPUT" | jq -r '.cost.total_cost_usd // 0')
BRANCH=$(cd "$DIR" 2>/dev/null && git -c core.useBuiltinFSMonitor=false rev-parse --abbrev-ref HEAD 2>/dev/null || true)

# ─── Accumulate this session's real usage ───────────────────────────────────
STATE=$("$SCRIPT_DIR/co2-usage.sh" "$TRANSCRIPT" "$SESSION_ID" 2>/dev/null || echo '{}')

TODAY=$(date +%Y-%m-%d)
S_TEQ=$(echo "$STATE" | jq -r --arg d "$TODAY" '(.days[$d] // 0) | floor')

# ─── Daily total across every session ───────────────────────────────────────
# Each session owns exactly one state file, so summing them cannot double count
# the way the old append-only JSONL log did.
STATE_DIR="$HOME/.claude/co2/sessions"
D_TEQ=$(jq -s -r --arg d "$TODAY" '[.[] | .days[$d] // 0] | add // 0 | floor' \
  "$STATE_DIR"/*.json 2>/dev/null || echo "$S_TEQ")

# Housekeeping: drop state files untouched for a week.
find "$STATE_DIR" -name '*.json' -type f -mtime +7 -delete 2>/dev/null || true

# ─── TEQ → energy → carbon, water ───────────────────────────────────────────
read -r S_WH S_CO2 S_ML D_CO2 <<<"$(awk -v steq="$S_TEQ" -v dteq="$D_TEQ" \
  -v wh="$WH_PER_1K_TEQ" -v gco2="$GRID_GCO2_PER_KWH" -v wue="$WUE_L_PER_KWH" '
  BEGIN {
    swh = steq / 1000 * wh
    dwh = dteq / 1000 * wh
    printf "%.4f %.2f %.1f %.2f", swh, swh / 1000 * gco2, swh * wue, dwh / 1000 * gco2
  }')"

# ─── Formatting ─────────────────────────────────────────────────────────────
fmt_co2() { awk -v v="$1" 'BEGIN {
  if (v < 0.05)   printf "<0.1gEq"
  else if (v < 10) printf "%.1fgEq", v
  else             printf "%dgEq", v + 0.5 }'; }

fmt_wh() { awk -v v="$1" 'BEGIN {
  if (v < 0.01)   printf "<0.01Wh"
  else if (v < 1) printf "%.2fWh", v
  else if (v < 100) printf "%.1fWh", v
  else            printf "%dWh", v + 0.5 }'; }

fmt_ml() { awk -v v="$1" 'BEGIN {
  if (v < 1)         printf "<1mL"
  else if (v < 1000) printf "%dmL", v + 0.5
  else               printf "%.1fL", v / 1000 }'; }

fmt_usd() { awk -v v="$1" 'BEGIN { if (v > 0) printf " $%.2f", v }'; }

REPO=$(basename "$DIR")
printf '📁 %s%s 💨%s 💧%s ⚡%s (🪫%s%s)\n' \
  "$REPO" "${BRANCH:+ ($BRANCH)}" \
  "$(fmt_co2 "$S_CO2")" "$(fmt_ml "$S_ML")" "$(fmt_wh "$S_WH")" \
  "$(fmt_co2 "$D_CO2")" "$(fmt_usd "$COST_USD")"
