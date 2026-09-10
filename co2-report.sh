#!/usr/bin/env bash
# co2-report.sh — text report of tracked impact.
#   co2-report.sh            today / 7d / all-time, by model
#   co2-report.sh --backfill ingest Claude transcripts + Codex rollouts
# Grok Build is live-only: billed totals arrive on the statusline, not on disk.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=co2-factors.env
source "$SCRIPT_DIR/co2-factors.env"
# shellcheck source=co2-lib.sh
source "$SCRIPT_DIR/co2-lib.sh"

PROJECTS="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects"

backfill() {
  local n=0
  if [[ -d "$PROJECTS" ]]; then
    while IFS= read -r -d '' f; do
      local sid
      sid=$(basename "$f" .jsonl)
      "$SCRIPT_DIR/co2-usage.sh" "$f" "$sid" >/dev/null
      n=$((n + 1))
      printf '\r  ingested %d Claude transcripts' "$n" >&2
    done < <(find "$PROJECTS" -name '*.jsonl' ! -path '*/subagents/*' -print0 2>/dev/null)
    printf '\n' >&2
  fi
  local cx=0
  local CHOME="${CODEX_HOME:-$HOME/.codex}"
  if [[ -d "$CHOME/sessions" ]]; then
    while IFS= read -r -d '' f; do
      local sid
      sid=$(basename "$f" .jsonl)
      "$SCRIPT_DIR/co2-usage.sh" --codex "$f" "x:${sid}" >/dev/null
      cx=$((cx + 1))
      printf '\r  ingested %d Codex rollouts' "$cx" >&2
    done < <(find "$CHOME/sessions" -name 'rollout-*.jsonl' -print0 2>/dev/null)
    printf '\n' >&2
  fi
  echo "Backfilled $n Claude + $cx Codex sessions into $CO2_SESSIONS"
  echo "Grok Build is counted live from the status line (no disk ledger to replay)."
}

if [[ "${1:-}" == "--backfill" ]]; then
  backfill
  echo ""
fi

co2_mkdirs

# Prefer the ledger for days (survives purge). Models/tokens come from session files.
DAYS='{}'
if [[ -f "$CO2_LEDGER" ]] && jq -e . "$CO2_LEDGER" >/dev/null 2>&1; then
  DAYS=$(cat "$CO2_LEDGER")
fi

AGG='{"days":{},"models":{},"calls":0,"tokens":{"input":0,"cache_creation":0,"cache_read":0,"output":0,"thinking":0},"sessions":0}'
if compgen -G "$CO2_SESSIONS/*.json" >/dev/null; then
  AGG=$(jq -s '
    reduce .[] as $s ({
        days: {}, models: {}, calls: 0, sessions: 0,
        tokens: {input:0, cache_creation:0, cache_read:0, output:0, thinking:0}
      };
      .sessions += 1
      | .calls += ($s.calls // 0)
      | .tokens.input          += ($s.tokens.input // 0)
      | .tokens.cache_creation += ($s.tokens.cache_creation // 0)
      | .tokens.cache_read     += ($s.tokens.cache_read // 0)
      | .tokens.output         += ($s.tokens.output // 0)
      | .tokens.thinking       += ($s.tokens.thinking // 0)
      | reduce (($s.days // {}) | to_entries[]) as $d (.; .days[$d.key] = ((.days[$d.key] // 0) + $d.value))
      | reduce (($s.models // {}) | to_entries[]) as $m (.; .models[$m.key] = ((.models[$m.key] // 0) + $m.value))
    )
  ' "$CO2_SESSIONS"/*.json)
fi

# Ledger wins for daily totals when present (it outlives deleted session files).
if [[ "$DAYS" != '{}' ]]; then
  AGG=$(echo "$AGG" | jq -c --argjson days "$DAYS" '.days = $days')
fi

TODAY=$(date +%Y-%m-%d)
WEEK_DAYS=""
for i in 6 5 4 3 2 1 0; do
  if d=$(date -v-"${i}"d +%Y-%m-%d 2>/dev/null); then
    WEEK_DAYS="$WEEK_DAYS$d"$'\n'
  else
    WEEK_DAYS="$WEEK_DAYS$(date -d "$i days ago" +%Y-%m-%d)"$'\n'
  fi
done

line() {
  local label="$1" teq="$2"
  local wh g ml
  read -r wh g ml <<<"$(co2_impact "$teq")"
  printf '  %-10s  %8s  %8s  %8s%s\n' \
    "$label" "$(co2_fmt_co2 "$g")" "$(co2_fmt_ml "$ml")" "$(co2_fmt_wh "$wh")" "$(co2_fmt_eq "$g")"
}

TODAY_TEQ=$(echo "$AGG" | jq -r --arg d "$TODAY" '.days[$d] // 0')
WEEK_TEQ=$(echo "$AGG" | jq -r --argjson ds "$(printf '%s' "$WEEK_DAYS" | grep -v '^$' | jq -R . | jq -s .)" '
  [ .days[$ds[]] ] | add // 0
')
ALL_TEQ=$(echo "$AGG" | jq -r '[.days[]] | add // 0')
SESSIONS=$(echo "$AGG" | jq -r '.sessions')
CALLS=$(echo "$AGG" | jq -r '.calls')

echo "CO2 Claude"
echo ""
printf '  %-10s  %8s  %8s  %8s\n' "" "CO₂" "water" "energy"
line "today" "$TODAY_TEQ"
line "7 days" "$WEEK_TEQ"
line "all time" "$ALL_TEQ"
echo ""
echo "  $SESSIONS sessions  ·  $CALLS API calls"
echo "  grid ${GRID_GCO2_PER_KWH} gCO2e/kWh (location-based)  ·  ${WUE_L_PER_KWH} L/kWh"
echo ""

echo "  by model"
echo "$AGG" | jq -r '
  (.models // {}) as $m
  | ($m | to_entries | map(.value) | add // 1) as $tot
  | $m | to_entries | sort_by(-.value)[]
  | "  \(.key)\t\((.value / $tot * 100 + 0.5 | floor))%"
' | awk -F'\t' '{printf "  %-42s %s\n", $1, $2}'

echo ""
echo "$AGG" | jq -r '
  .tokens
  | "  tokens  in \(.input)  cache+ \(.cache_creation)  cache-read \(.cache_read)  out \(.output)"
'

echo ""
echo "  Order-of-magnitude estimates. See co2-factors.env."
echo "  Backfill history:  bash $SCRIPT_DIR/co2-report.sh --backfill"
