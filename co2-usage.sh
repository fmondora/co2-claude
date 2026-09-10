#!/usr/bin/env bash
# co2-usage.sh — read REAL token usage from a Claude Code transcript.
#
#   usage: co2-usage.sh <transcript_path> <session_id>
#
# Every `assistant` line of a transcript carries the `usage` object exactly as
# the Claude API returned it: input_tokens, output_tokens,
# cache_creation_input_tokens, cache_read_input_tokens, plus `model` and
# `requestId`. No estimation, no word counting.
#
# Two things make this non-trivial:
#   1. Streaming writes the same requestId on several consecutive lines, so the
#      stream must be deduplicated by requestId or usage is counted 3-4x.
#   2. Transcripts grow to tens of MB; re-parsing on every status line render
#      would be slow. So we keep a per-session state file with a byte offset and
#      only parse what was appended since last time.
#
# State: ~/.claude/co2/sessions/<session_id>.json
# Output on stdout: the updated state as JSON.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=co2-factors.env
source "$SCRIPT_DIR/co2-factors.env"

TRANSCRIPT="${1:-}"
SESSION_ID="${2:-unknown}"

STATE_DIR="$HOME/.claude/co2/sessions"
mkdir -p "$STATE_DIR"
STATE_FILE="$STATE_DIR/${SESSION_ID}.json"

EMPTY_STATE='{"offset":0,"last_rid":null,"days":{},"models":{},"calls":0,
  "tokens":{"input":0,"cache_creation":0,"cache_read":0,"output":0,"thinking":0}}'

STATE=$(cat "$STATE_FILE" 2>/dev/null || echo "$EMPTY_STATE")
# A malformed state file must not wedge the status line.
echo "$STATE" | jq -e . >/dev/null 2>&1 || STATE="$EMPTY_STATE"

if [[ ! -f "$TRANSCRIPT" ]]; then
  echo "$STATE"; exit 0
fi

OFFSET=$(echo "$STATE" | jq -r '.offset // 0')
SIZE=$(LC_ALL=C wc -c < "$TRANSCRIPT" | tr -d ' ')

# Transcript rewritten or truncated → replay it from the start. The totals must
# be cleared too, not just the offset: replaying onto surviving totals would
# count the whole surviving prefix twice. The transcript is the source of truth,
# so the state mirrors it even if that means the day total dips.
if (( SIZE < OFFSET )); then
  STATE="$EMPTY_STATE"
  OFFSET=0
fi

if (( SIZE == OFFSET )); then
  echo "$STATE"; exit 0
fi

TMP=$(mktemp -t co2usage); trap 'rm -f "$TMP" "$TMP.c"' EXIT
tail -c "+$((OFFSET + 1))" "$TRANSCRIPT" > "$TMP"

# Never consume a half-written trailing line: it would be lost forever once the
# offset moves past it.
CHUNK_BYTES=$(LC_ALL=C wc -c < "$TMP" | tr -d ' ')
LAST_BYTE=$(LC_ALL=C tail -c 1 "$TMP" | od -An -tu1 | tr -d ' \n')
if [[ "$LAST_BYTE" == "10" ]]; then
  CONSUMED=$CHUNK_BYTES
  CHUNK="$TMP"
else
  PARTIAL=$(LC_ALL=C tail -n 1 "$TMP" | LC_ALL=C wc -c | tr -d ' ')
  CONSUMED=$(( CHUNK_BYTES - PARTIAL ))
  head -c "$CONSUMED" "$TMP" > "$TMP.c"
  CHUNK="$TMP.c"
fi

if (( CONSUMED == 0 )); then
  echo "$STATE"; exit 0
fi

NEW_STATE=$(jq -s \
  --argjson state "$STATE" \
  --argjson consumed "$CONSUMED" \
  --arg sid "$SESSION_ID" \
  --argjson w "{\"input\":$W_INPUT,\"cache_creation\":$W_CACHE_CREATION,\"cache_read\":$W_CACHE_READ,\"output\":$W_OUTPUT}" \
  --argjson mf "{\"opus\":$MF_OPUS,\"sonnet\":$MF_SONNET,\"haiku\":$MF_HAIKU,\"fable\":$MF_FABLE,\"unknown\":$MF_UNKNOWN}" '

  # Matches bare and date-suffixed ids alike (claude-haiku-4-5-20251001).
  # Mythos shares the Fable tier.
  def model_factor($m):
    if   ($m | test("fable|mythos";"i")) then $mf.fable
    elif ($m | test("opus";"i"))         then $mf.opus
    elif ($m | test("sonnet";"i"))       then $mf.sonnet
    elif ($m | test("haiku";"i"))        then $mf.haiku
    else $mf.unknown end;

  # ISO-8601 UTC timestamp → local calendar day, so "today" matches the wall
  # clock of whoever is reading the status line.
  def local_day($ts):
    ($ts // "") as $t
    | if $t == "" then "unknown"
      else ($t | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601 | strflocaltime("%Y-%m-%d"))
      end;

  [ .[]
    | select(.type == "assistant" and .message.usage != null and .requestId != null)
    | { rid:   .requestId,
        day:   local_day(.timestamp),
        model: (.message.model // "unknown"),
        u:     .message.usage }
  ]

  # Streaming repeats a requestId across consecutive lines; the boundary case is
  # a requestId already counted at the tail of the previous chunk.
  | reduce .[] as $e ({seen: {}, out: []};
      if (.seen[$e.rid] // false) or ($e.rid == $state.last_rid)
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
  | .offset  = (.offset + $consumed)
  | .calls   = (.calls + ($new | length))
  | .last_rid = (if ($new | length) > 0 then ($new | last | .rid) else .last_rid end)
  | .tokens.input          += ($new | map(.u.input_tokens // 0)                 | add // 0)
  | .tokens.cache_creation += ($new | map(.u.cache_creation_input_tokens // 0)   | add // 0)
  | .tokens.cache_read     += ($new | map(.u.cache_read_input_tokens // 0)       | add // 0)
  | .tokens.output         += ($new | map(.u.output_tokens // 0)                 | add // 0)
  | .tokens.thinking       += ($new | map(.u.output_tokens_details.thinking_tokens // 0) | add // 0)
  | reduce $new[] as $e (.;
        .days[$e.day]     = ((.days[$e.day]     // 0) + $e.teq)
      | .models[$e.model] = ((.models[$e.model] // 0) + $e.teq))
  | .session = $sid
  | .updated = (now | todateiso8601)
' "$CHUNK") || { echo "$STATE"; exit 0; }

# Atomic replace: a status line render must never observe a half-written state.
printf '%s\n' "$NEW_STATE" > "$STATE_FILE.tmp$$" && mv "$STATE_FILE.tmp$$" "$STATE_FILE"
printf '%s\n' "$NEW_STATE"
