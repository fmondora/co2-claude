#!/usr/bin/env bash
# Shared helpers. Callers source co2-factors.env first.
# Override the data dir with CO2_HOME (tests do).
: "${CO2_HOME:=$HOME/.claude/co2}"
CO2_SESSIONS="$CO2_HOME/sessions"
CO2_LEDGER="$CO2_HOME/ledger.json"

co2_mkdirs() { mkdir -p "$CO2_SESSIONS"; }

# Model size multiplier. Names are matched as substrings, case-insensitive.
co2_model_factor() {
  local m
  m=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')
  case "$m" in
    *fable*|*mythos*) printf '%s' "$MF_FABLE" ;;
    *opus*)           printf '%s' "$MF_OPUS" ;;
    *sonnet*)         printf '%s' "$MF_SONNET" ;;
    *haiku*)          printf '%s' "$MF_HAIKU" ;;
    *grok*)           printf '%s' "$MF_GROK" ;;
    *gpt*|*codex*|*o1*|*o3*|*o4*) printf '%s' "$MF_GPT" ;;
    *)                printf '%s' "$MF_UNKNOWN" ;;
  esac
}

# teq from a token breakdown: model input cache_creation cache_read output
co2_teq() {
  awk -v mf="$(co2_model_factor "${1:-}")" \
      -v wi="$W_INPUT" -v wc="$W_CACHE_CREATION" -v wr="$W_CACHE_READ" -v wo="$W_OUTPUT" \
      -v i="${2:-0}" -v c="${3:-0}" -v r="${4:-0}" -v o="${5:-0}" \
      'BEGIN { printf "%.6f", mf * (wi * i + wc * c + wr * r + wo * o) }'
}

# teq → "wh g ml"
co2_impact() {
  awk -v teq="${1:-0}" -v wh="$WH_PER_1K_TEQ" -v gco2="$GRID_GCO2_PER_KWH" -v wue="$WUE_L_PER_KWH" 'BEGIN {
    e = teq / 1000 * wh
    printf "%.6f %.6f %.6f", e, e / 1000 * gco2, e * wue
  }'
}

co2_fmt_co2() {
  awk -v v="$1" 'BEGIN {
    if (v < 0.05)    printf "<0.1g"
    else if (v < 10) printf "%.1f%s", v, "g"
    else             printf "%d%s", v + 0.5, "g"
  }'
}

co2_fmt_wh() {
  awk -v v="$1" 'BEGIN {
    if (v < 0.01)     printf "<0.01Wh"
    else if (v < 1)   printf "%.2f%s", v, "Wh"
    else if (v < 100) printf "%.1f%s", v, "Wh"
    else              printf "%d%s", v + 0.5, "Wh"
  }'
}

co2_fmt_ml() {
  awk -v v="$1" 'BEGIN {
    if (v < 1)         printf "<1mL"
    else if (v < 1000) printf "%d%s", v + 0.5, "mL"
    else               printf "%.1f%s", v / 1000, "L"
  }'
}

co2_fmt_usd() {
  awk -v v="$1" 'BEGIN { if (v + 0 > 0) printf "$%.2f", v }'
}

# One relatable stick: car-km once it is a number a human can feel.
# Below ~20 g the km figure is a rounding error, so stay quiet.
co2_fmt_eq() {
  awk -v v="$1" -v gkm="${CAR_GCO2_PER_KM:-200}" 'BEGIN {
    if (v < 20 || gkm <= 0) exit
    km = v / gkm
    if (km < 10) printf " ≈ %.1f km", km
    else         printf " ≈ %d km", km + 0.5
  }'
}

# Session CO2 → ANSI color (green / yellow / red).
co2_ansi() {
  awk -v v="$1" 'BEGIN {
    if (v < 20)  print "32"
    else if (v < 100) print "33"
    else print "31"
  }'
}

co2_paint() {
  printf '\033[%sm%s\033[0m' "$1" "$2"
}

# Apply a days-object delta to the durable ledger. Sessions can die with the
# 30-day transcript purge; the ledger is what "today" and the weekly report
# keep reading.
co2_ledger_apply() {
  local old_days="$1" new_days="$2"
  co2_mkdirs
  local lock="$CO2_HOME/ledger.lock" i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if mkdir "$lock" 2>/dev/null; then
      _co2_ledger_write "$old_days" "$new_days"
      rmdir "$lock" 2>/dev/null || true
      return 0
    fi
    # A crashed render can leave the lock; steal it after 2s.
    if [[ -d "$lock" ]]; then
      local age
      age=$(( $(date +%s) - $(stat -f %m "$lock" 2>/dev/null || stat -c %Y "$lock" 2>/dev/null || echo 0) ))
      if (( age > 2 )); then rmdir "$lock" 2>/dev/null || true; fi
    fi
    sleep 0.05
  done
  _co2_ledger_write "$old_days" "$new_days"
}

_co2_ledger_write() {
  local old_days="$1" new_days="$2"
  local cur='{}'
  [[ -f "$CO2_LEDGER" ]] && cur=$(cat "$CO2_LEDGER" 2>/dev/null || echo '{}')
  echo "$cur" | jq -e . >/dev/null 2>&1 || cur='{}'
  local next
  next=$(jq -c -n --argjson cur "$cur" --argjson old "$old_days" --argjson new "$new_days" '
    ($old | keys) + ($new | keys) | unique as $ks
    | reduce $ks[] as $k ($cur;
        .[$k] = ((.[$k] // 0) + ($new[$k] // 0) - ($old[$k] // 0)))
    | with_entries(select(.value > 0.0001))
  ') || return 0
  printf '%s\n' "$next" > "$CO2_LEDGER.tmp$$" && mv "$CO2_LEDGER.tmp$$" "$CO2_LEDGER"
}
