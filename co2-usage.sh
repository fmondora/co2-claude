#!/usr/bin/env bash
# co2-usage.sh — ingest token usage into per-session state.
#
#   co2-usage.sh <transcript_path> <session_id>
#       Claude Code JSONL (assistant.usage), including subagents.
#   co2-usage.sh --snapshot <session_id> <model> <day> <in> <cc> <cr> <out>
#       Cumulative session totals (Grok Build statusline session_usage).
#   co2-usage.sh --codex <rollout.jsonl> <session_id>
#       Codex CLI token_count events; last total_token_usage is the snapshot.
#
# State: $CO2_HOME/sessions/<session_id>.json  (default ~/.claude/co2)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=co2-factors.env
source "$SCRIPT_DIR/co2-factors.env"
# shellcheck source=co2-lib.sh
source "$SCRIPT_DIR/co2-lib.sh"

: "${MF_GROK:=2.0}"
: "${MF_GPT:=1.5}"

EMPTY_STATE='{"files":{},"days":{},"models":{},"calls":0,"teq":0,
  "tokens":{"input":0,"cache_creation":0,"cache_read":0,"output":0,"thinking":0}}'

load_state() {
  local sid="$1"
  STATE_FILE="$CO2_SESSIONS/${sid}.json"
  STATE=$(cat "$STATE_FILE" 2>/dev/null || echo "$EMPTY_STATE")
  echo "$STATE" | jq -e . >/dev/null 2>&1 || STATE="$EMPTY_STATE"
  STATE=$(echo "$STATE" | jq -c '.files = (.files // {}) | .days = (.days // {})')
}

save_state() {
  printf '%s\n' "$STATE" > "$STATE_FILE.tmp$$" && mv "$STATE_FILE.tmp$$" "$STATE_FILE"
  printf '%s\n' "$STATE"
}

# Replace a session's lifetime TEQ with a new snapshot. The delta lands on $day
# (usually today live, the last event's day on backfill).
apply_snapshot() {
  local sid="$1" model="$2" day="$3"
  local inn="$4" cc="$5" cr="$6" out="$7"
  local new_teq old_teq old_days delta
  co2_mkdirs
  load_state "$sid"
  old_days=$(echo "$STATE" | jq -c '.days // {}')
  old_teq=$(echo "$STATE" | jq -r '.teq // ([.days[]] | add // 0)')
  new_teq=$(co2_teq "$model" "$inn" "$cc" "$cr" "$out")
  delta=$(awk -v n="$new_teq" -v o="$old_teq" 'BEGIN { printf "%.6f", n - o }')
  STATE=$(jq -c -n --argjson state "$STATE" --argjson inn "$inn" --argjson cc "$cc" \
    --argjson cr "$cr" --argjson out "$out" --argjson teq "$new_teq" --argjson delta "$delta" \
    --arg day "$day" --arg model "$model" --arg sid "$sid" '
      $state
      | .teq = $teq
      | .tokens.input = $inn
      | .tokens.cache_creation = $cc
      | .tokens.cache_read = $cr
      | .tokens.output = $out
      | .days[$day] = ((.days[$day] // 0) + $delta)
      | .models[$model] = $teq
      | if (($delta | if . < 0 then -. else . end) > 0.0001) then .calls += 1 else . end
      | .session = $sid
      | .updated = (now | todateiso8601)
    ')
  co2_ledger_apply "$old_days" "$(echo "$STATE" | jq -c '.days')"
  save_state
}

if [[ "${1:-}" == "--snapshot" ]]; then
  apply_snapshot "${2:-unknown}" "${3:-unknown}" "${4:-$(date +%Y-%m-%d)}" \
    "${5:-0}" "${6:-0}" "${7:-0}" "${8:-0}"
  exit 0
fi

if [[ "${1:-}" == "--codex" ]]; then
  TRANSCRIPT="${2:-}"
  SESSION_ID="${3:-unknown}"
  co2_mkdirs
  load_state "$SESSION_ID"
  if [[ ! -f "$TRANSCRIPT" ]]; then
    echo "$STATE"; exit 0
  fi
  size=$(LC_ALL=C wc -c < "$TRANSCRIPT" | tr -d ' ')
  off=$(echo "$STATE" | jq -r --arg k "$TRANSCRIPT" '.files[$k].offset // 0')
  if (( size < off )); then
    STATE="$EMPTY_STATE"
    off=0
  fi
  if (( size == off )); then
    echo "$STATE"; exit 0
  fi
  tmp=$(mktemp -t co2codex)
  tail -c "+$((off + 1))" "$TRANSCRIPT" > "$tmp"
  chunk_bytes=$(LC_ALL=C wc -c < "$tmp" | tr -d ' ')
  last_byte=$(LC_ALL=C tail -c 1 "$tmp" | od -An -tu1 | tr -d ' \n')
  if [[ "$last_byte" != "10" ]]; then
    partial=$(LC_ALL=C tail -n 1 "$tmp" | LC_ALL=C wc -c | tr -d ' ')
    chunk_bytes=$(( chunk_bytes - partial ))
    if (( chunk_bytes <= 0 )); then rm -f "$tmp"; echo "$STATE"; exit 0; fi
    head -c "$chunk_bytes" "$tmp" > "$tmp.c"
    chunk="$tmp.c"
  else
    chunk="$tmp"
  fi
  info=$(jq -R -s '
    split("\n")
    | map(select(length>0) | try fromjson catch empty)
    | map(select(.type == "event_msg" and .payload.type == "token_count"))
    | last
    | if . == null then null
      else {
        ts: (.timestamp // ""),
        u:  (.payload.info.total_token_usage // .payload.info.last_token_usage // {}),
        model: (.payload.info.model // .payload.model // "gpt-5-codex")
      } end
  ' "$chunk")
  STATE=$(echo "$STATE" | jq -c --arg k "$TRANSCRIPT" --argjson off "$chunk_bytes" \
    '.files[$k] = ((.files[$k] // {}) + {offset: ((.files[$k].offset // 0) + $off)})')
  save_state >/dev/null
  rm -f "$tmp" "$tmp.c"
  if [[ "$info" == "null" || -z "$info" ]]; then
    echo "$STATE"; exit 0
  fi
  inn=$(echo "$info" | jq -r '.u.input_tokens // 0')
  cached=$(echo "$info" | jq -r '.u.cached_input_tokens // 0')
  out=$(echo "$info" | jq -r '.u.output_tokens // 0')
  # Codex input_tokens includes cached. Don't double-count.
  uncached=$(awk -v i="$inn" -v c="$cached" 'BEGIN { v=i-c; if (v<0) v=0; print v }')
  ts=$(echo "$info" | jq -r '.ts // empty')
  if [[ -n "$ts" ]]; then
    day=$(echo "$ts" | jq -R 'sub("\\.[0-9]+Z$";"Z") | fromdateiso8601 | strflocaltime("%Y-%m-%d")' 2>/dev/null || date +%Y-%m-%d)
  else
    day=$(date +%Y-%m-%d)
  fi
  model=$(echo "$info" | jq -r '.model // "gpt-5-codex"')
  apply_snapshot "$SESSION_ID" "$model" "$day" "$uncached" 0 "$cached" "$out"
  exit 0
fi

TRANSCRIPT="${1:-}"
SESSION_ID="${2:-unknown}"

co2_mkdirs
STATE_FILE="$CO2_SESSIONS/${SESSION_ID}.json"

EMPTY_STATE='{"files":{},"days":{},"models":{},"calls":0,
  "tokens":{"input":0,"cache_creation":0,"cache_read":0,"output":0,"thinking":0}}'

STATE=$(cat "$STATE_FILE" 2>/dev/null || echo "$EMPTY_STATE")
echo "$STATE" | jq -e . >/dev/null 2>&1 || STATE="$EMPTY_STATE"

# v2 stored a single offset on the root. Fold it into files[main] once.
if echo "$STATE" | jq -e '.offset != null and .files == null' >/dev/null 2>&1; then
  STATE=$(echo "$STATE" | jq -c --arg t "$TRANSCRIPT" '
    .files = ((.files // {}) + {($t): {offset: (.offset // 0), last_rid: .last_rid}})
    | del(.offset, .last_rid)
  ')
fi
# Always have a files object.
STATE=$(echo "$STATE" | jq -c '.files = (.files // {})')

WEIGHTS=$(jq -nc --argjson i "$W_INPUT" --argjson c "$W_CACHE_CREATION" \
  --argjson r "$W_CACHE_READ" --argjson o "$W_OUTPUT" \
  '{input:$i, cache_creation:$c, cache_read:$r, output:$o}')
MODELS=$(jq -nc --argjson o "$MF_OPUS" --argjson s "$MF_SONNET" \
  --argjson h "$MF_HAIKU" --argjson f "$MF_FABLE" --argjson g "$MF_GROK" \
  --argjson p "$MF_GPT" --argjson u "$MF_UNKNOWN" \
  '{opus:$o, sonnet:$s, haiku:$h, fable:$f, grok:$g, gpt:$p, unknown:$u}')

# --- file list: main transcript + its subagents --------------------------------
FILES=()
if [[ -n "$TRANSCRIPT" && -f "$TRANSCRIPT" ]]; then
  FILES+=("$TRANSCRIPT")
  SID_DIR="${TRANSCRIPT%.jsonl}"
  if [[ -d "$SID_DIR/subagents" ]]; then
    # nullglob: no agents → no literal glob
    shopt -s nullglob
    for f in "$SID_DIR/subagents"/agent-*.jsonl; do
      FILES+=("$f")
    done
    shopt -u nullglob
  fi
fi

if [[ ${#FILES[@]} -eq 0 ]]; then
  echo "$STATE"; exit 0
fi

# If any tracked file shrank, the transcript was rewritten. Replay everything
# from zero so totals stay a mirror of the files, never a double count.
# A vanished file (30-day purge) is left as-is: its contribution already sits
# in this state and in the ledger, and we cannot re-read it.
OLD_DAYS=$(echo "$STATE" | jq -c '.days // {}')
NEED_REPLAY=0
for f in "${FILES[@]}"; do
  size=$(LC_ALL=C wc -c < "$f" | tr -d ' ')
  off=$(echo "$STATE" | jq -r --arg k "$f" '.files[$k].offset // 0')
  if (( size < off )); then NEED_REPLAY=1; break; fi
done
if [[ "$NEED_REPLAY" -eq 1 ]]; then
  STATE="$EMPTY_STATE"
fi

ingest_file() {
  local file="$1"
  local size off last_rid consumed chunk tmp
  size=$(LC_ALL=C wc -c < "$file" | tr -d ' ')
  off=$(echo "$STATE" | jq -r --arg k "$file" '.files[$k].offset // 0')
  last_rid=$(echo "$STATE" | jq -r --arg k "$file" '.files[$k].last_rid // empty')

  if (( size == off )); then
    return 0
  fi

  tmp=$(mktemp -t co2usage)
  tail -c "+$((off + 1))" "$file" > "$tmp"

  local chunk_bytes last_byte partial
  chunk_bytes=$(LC_ALL=C wc -c < "$tmp" | tr -d ' ')
  last_byte=$(LC_ALL=C tail -c 1 "$tmp" | od -An -tu1 | tr -d ' \n')
  if [[ "$last_byte" == "10" ]]; then
    consumed=$chunk_bytes
    chunk="$tmp"
  else
    partial=$(LC_ALL=C tail -n 1 "$tmp" | LC_ALL=C wc -c | tr -d ' ')
    consumed=$(( chunk_bytes - partial ))
    if (( consumed <= 0 )); then
      rm -f "$tmp"
      return 0
    fi
    head -c "$consumed" "$tmp" > "$tmp.c"
    chunk="$tmp.c"
  fi

  local new
  new=$(jq -R -s \
    --argjson state "$STATE" \
    --argjson consumed "$consumed" \
    --arg file "$file" \
    --arg sid "$SESSION_ID" \
    --arg last "$last_rid" \
    --argjson w "$WEIGHTS" \
    --argjson mf "$MODELS" '

    def model_factor($m):
      if   ($m | test("fable|mythos";"i")) then $mf.fable
      elif ($m | test("opus";"i"))         then $mf.opus
      elif ($m | test("sonnet";"i"))       then $mf.sonnet
      elif ($m | test("haiku";"i"))        then $mf.haiku
      elif ($m | test("grok";"i"))         then $mf.grok
      elif ($m | test("gpt|codex|o[0-9]";"i")) then $mf.gpt
      else $mf.unknown end;

    def local_day($ts):
      ($ts // "") as $t
      | if $t == "" then "unknown"
        else ($t | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601 | strflocaltime("%Y-%m-%d"))
        end;

    split("\n")
    | map(select(length > 0) | try fromjson catch empty)
    | map(select(.type == "assistant" and .message.usage != null and .requestId != null)
        | { rid:   .requestId,
            day:   local_day(.timestamp),
            model: (.message.model // "unknown"),
            u:     .message.usage })

    | reduce .[] as $e ({seen: {}, out: []};
        if (.seen[$e.rid] // false) or ($e.rid == $last)
        then .
        else .seen[$e.rid] = true | .out += [$e]
        end)
    | .out
    | map(. + {
        teq: (model_factor(.model) * (
                $w.input          * (.u.input_tokens // 0)
              + $w.cache_creation * (.u.cache_creation_input_tokens // 0)
              + $w.cache_read     * (.u.cache_read_input_tokens // 0)
              + $w.output         * (.u.output_tokens // 0)))
      })
    as $new

    | $state
    | .files[$file] = {
        offset:   ((.files[$file].offset // 0) + $consumed),
        last_rid: (if ($new | length) > 0 then ($new | last | .rid) else (.files[$file].last_rid // null) end)
      }
    | .calls += ($new | length)
    | .tokens.input          += ($new | map(.u.input_tokens // 0)               | add // 0)
    | .tokens.cache_creation += ($new | map(.u.cache_creation_input_tokens // 0) | add // 0)
    | .tokens.cache_read     += ($new | map(.u.cache_read_input_tokens // 0)     | add // 0)
    | .tokens.output         += ($new | map(.u.output_tokens // 0)               | add // 0)
    | .tokens.thinking       += ($new | map(.u.output_tokens_details.thinking_tokens // 0) | add // 0)
    | reduce $new[] as $e (.;
          .days[$e.day]     = ((.days[$e.day]     // 0) + $e.teq)
        | .models[$e.model] = ((.models[$e.model] // 0) + $e.teq))
    | .session = $sid
    | .updated = (now | todateiso8601)
  ' "$chunk") || { rm -f "$tmp" "$tmp.c"; return 0; }

  STATE="$new"
  rm -f "$tmp" "$tmp.c"
}

for f in "${FILES[@]}"; do
  ingest_file "$f"
done

NEW_DAYS=$(echo "$STATE" | jq -c '.days // {}')
co2_ledger_apply "$OLD_DAYS" "$NEW_DAYS"

printf '%s\n' "$STATE" > "$STATE_FILE.tmp$$" && mv "$STATE_FILE.tmp$$" "$STATE_FILE"
printf '%s\n' "$STATE"
