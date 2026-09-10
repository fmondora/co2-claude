#!/usr/bin/env bash
# Golden-vector tests. No network, no Claude Code.
set -euo pipefail
ROOT="$(cd "$(dirname "$BASH_SOURCE[0]")/.." && pwd)"
# shellcheck source=../co2-factors.env
source "$ROOT/co2-factors.env"
# shellcheck source=../co2-lib.sh
source "$ROOT/co2-lib.sh"

FAIL=0
pass() { printf '  ok  %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; FAIL=$((FAIL + 1)); }

near() {
  # $1 got $2 want $3 label  — abs rel 1e-3
  awk -v a="$1" -v b="$2" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(d < 0.001 || d / (b + 1e-9) < 0.001) }'
}

echo "== impact math"

# 1000 Sonnet input TEQ = 1000 → 0.158 Wh → 0.06083 g → 0.5214 mL
read -r wh g ml <<<"$(co2_impact 1000)"
near "$wh" 0.158 "1k TEQ Wh" && pass "1k TEQ = 0.158 Wh" || fail "1k TEQ Wh got $wh"
near "$g"  0.06083 "1k TEQ g" && pass "1k TEQ = 0.06083 g" || fail "1k TEQ g got $g"
near "$ml" 0.5214 "1k TEQ mL" && pass "1k TEQ = 0.5214 mL" || fail "1k TEQ mL got $ml"

# 1000 Opus output = 2.0 * 16.6 * 1000 = 33200 TEQ
OPUS_OUT_TEQ=$(awk -v w="$W_OUTPUT" -v m="$MF_OPUS" 'BEGIN { print m * w * 1000 }')
near "$OPUS_OUT_TEQ" 33200 "opus out teq" && pass "1k Opus output = 33200 TEQ" || fail "opus out teq $OPUS_OUT_TEQ"

echo "== transcript ingest"

WORKDIR=$(mktemp -d -t co2test)
trap 'rm -rf "$WORKDIR"' EXIT
export CO2_HOME="$WORKDIR/co2"
mkdir -p "$CO2_HOME/sessions" "$WORKDIR/proj"

# Streaming duplicate requestId must count once.
cat > "$WORKDIR/proj/s1.jsonl" <<'JSON'
{"type":"assistant","timestamp":"2026-09-10T12:00:01.000Z","requestId":"req_1","message":{"model":"claude-sonnet-4","usage":{"input_tokens":1000,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}
{"type":"assistant","timestamp":"2026-09-10T12:00:01.050Z","requestId":"req_1","message":{"model":"claude-sonnet-4","usage":{"input_tokens":1000,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}
{"type":"assistant","timestamp":"2026-09-10T12:00:02.000Z","requestId":"req_2","message":{"model":"claude-opus-4","usage":{"input_tokens":0,"output_tokens":1000,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}
JSON

STATE=$(bash "$ROOT/co2-usage.sh" "$WORKDIR/proj/s1.jsonl" s1)
CALLS=$(echo "$STATE" | jq '.calls')
TEQ=$(echo "$STATE" | jq '[.days[]] | add')
[[ "$CALLS" == "2" ]] && pass "dedup requestId → 2 calls" || fail "calls=$CALLS want 2"
near "$TEQ" 34200 "session teq" && pass "session TEQ 1000 + 33200" || fail "teq=$TEQ want 34200"

# Incremental: append a third request, offset must advance, calls=3.
cat >> "$WORKDIR/proj/s1.jsonl" <<'JSON'
{"type":"assistant","timestamp":"2026-09-10T12:00:03.000Z","requestId":"req_3","message":{"model":"claude-haiku-4","usage":{"input_tokens":1000,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}
JSON
STATE=$(bash "$ROOT/co2-usage.sh" "$WORKDIR/proj/s1.jsonl" s1)
CALLS=$(echo "$STATE" | jq '.calls')
TEQ=$(echo "$STATE" | jq '[.days[]] | add')
# haiku input 0.5 * 1000 = 500
[[ "$CALLS" == "3" ]] && pass "incremental append → 3 calls" || fail "calls=$CALLS want 3"
near "$TEQ" 34700 "teq after haiku" && pass "TEQ after haiku +500" || fail "teq=$TEQ want 34700"

# Subagent file next to the main transcript.
mkdir -p "$WORKDIR/proj/s1/subagents"
cat > "$WORKDIR/proj/s1/subagents/agent-abc.jsonl" <<'JSON'
{"type":"assistant","timestamp":"2026-09-10T12:00:04.000Z","requestId":"req_sa","message":{"model":"claude-sonnet-4","usage":{"input_tokens":0,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":10000}}}
JSON
STATE=$(bash "$ROOT/co2-usage.sh" "$WORKDIR/proj/s1.jsonl" s1)
CALLS=$(echo "$STATE" | jq '.calls')
TEQ=$(echo "$STATE" | jq '[.days[]] | add')
# cache_read 10000 * 0.08 * 1.0 = 800
[[ "$CALLS" == "4" ]] && pass "subagent counted" || fail "calls=$CALLS want 4"
near "$TEQ" 35500 "teq with cache read" && pass "cache-read ×0.08" || fail "teq=$TEQ want 35500"

# Truncation replays without double counting.
printf '%s\n' '{"type":"assistant","timestamp":"2026-09-10T12:00:01.000Z","requestId":"req_x","message":{"model":"claude-sonnet-4","usage":{"input_tokens":1000,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}' \
  > "$WORKDIR/proj/s1.jsonl"
rm -rf "$WORKDIR/proj/s1/subagents"
STATE=$(bash "$ROOT/co2-usage.sh" "$WORKDIR/proj/s1.jsonl" s1)
CALLS=$(echo "$STATE" | jq '.calls')
TEQ=$(echo "$STATE" | jq '[.days[]] | add')
[[ "$CALLS" == "1" ]] && pass "truncation resets calls" || fail "calls=$CALLS want 1"
near "$TEQ" 1000 "teq after truncate" && pass "truncation does not double-count" || fail "teq=$TEQ want 1000"

# Ledger today equals session after apply.
LED=$(jq -r --arg d "$(date +%Y-%m-%d)" '.[$d] // 0' "$CO2_HOME/ledger.json")
# timestamps in fixtures are 2026-09-10, local day depends on TZ. Use the key in state.
DAY=$(echo "$STATE" | jq -r '.days | keys[0]')
LED=$(jq -r --arg d "$DAY" '.[$d] // 0' "$CO2_HOME/ledger.json")
near "$LED" 1000 "ledger" && pass "ledger tracks the session day" || fail "ledger[$DAY]=$LED want 1000"

echo "== grok snapshot"
STATE=$(bash "$ROOT/co2-usage.sh" --snapshot g:test grok-4.6 2026-09-10 1000 0 0 0)
TEQ=$(echo "$STATE" | jq -r '.teq')
near "$TEQ" 2000 "grok 1k input" && pass "Grok 4.6 1k input = 2000 TEQ (×2)" || fail "grok teq=$TEQ want 2000"
STATE=$(bash "$ROOT/co2-usage.sh" --snapshot g:test grok-4.6 2026-09-10 1000 0 0 100)
TEQ=$(echo "$STATE" | jq -r '.teq')
# 2.0 * (1000 + 16.6*100) = 2*(1000+1660)=5320
near "$TEQ" 5320 "grok grew" && pass "Grok snapshot grows, does not double" || fail "grok teq=$TEQ want 5320"
DAY=$(echo "$STATE" | jq -r '.days["2026-09-10"]')
near "$DAY" 5320 "grok day" && pass "Grok day tracks snapshot" || fail "grok day=$DAY"

echo "== grok rewind"
STATE=$(bash "$ROOT/co2-usage.sh" --snapshot g:test grok-4.6 2026-09-10 100 0 0 0)
TEQ=$(echo "$STATE" | jq -r '.teq')
near "$TEQ" 200 "grok rewind" && pass "Grok rewind drops TEQ" || fail "grok rewind teq=$TEQ want 200"

echo "== codex token_count"
cat > "$WORKDIR/proj/rollout.jsonl" <<'JSON'
{"timestamp":"2026-08-15T16:19:40.585Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":200,"output_tokens":10,"total_tokens":1010},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":200,"output_tokens":10,"total_tokens":1010}}}}
JSON
STATE=$(bash "$ROOT/co2-usage.sh" --codex "$WORKDIR/proj/rollout.jsonl" x:roll)
TEQ=$(echo "$STATE" | jq -r '.teq')
# uncached 800, cache_read 200, output 10, MF_GPT=1.5
# 1.5*(800 + 0.08*200 + 16.6*10) = 1.5*(800+16+166)=1473
near "$TEQ" 1473 "codex teq" && pass "Codex cached is cache-read, not summed twice" || fail "codex teq=$TEQ want 1473"
# second event, larger cumulative — snapshot, not add
cat >> "$WORKDIR/proj/rollout.jsonl" <<'JSON'
{"timestamp":"2026-08-15T16:20:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2000,"cached_input_tokens":200,"output_tokens":10,"total_tokens":2010}}}}
JSON
STATE=$(bash "$ROOT/co2-usage.sh" --codex "$WORKDIR/proj/rollout.jsonl" x:roll)
TEQ=$(echo "$STATE" | jq -r '.teq')
# uncached 1800 + 16 + 166 = 1982 * 1.5 = 2973
near "$TEQ" 2973 "codex snapshot 2" && pass "Codex second event is snapshot not sum" || fail "codex teq=$TEQ want 2973"

echo "== grok statusline stdin"
PAYLOAD=$(jq -nc '{session_id:"gs",model:{id:"grok-4.6"},workspace:{current_dir:"/tmp/demo",branch:"main"},transcript_path:"/tmp/x/updates.jsonl",context_window:{session_usage:{input_tokens:1000,output_tokens:0,cache_creation_input_tokens:0,cache_read_input_tokens:0}},cost:{total_cost_usd:0}}')
LINE=$(printf '%s' "$PAYLOAD" | bash "$ROOT/co2-statusline.sh" --segment)
[[ "$LINE" == *"g"* ]] && pass "Grok statusline renders segment" || fail "grok statusline '$LINE'"

echo "== format"
[[ "$(co2_fmt_co2 193.4)" == "193g" ]] && pass "fmt 193g" || fail "fmt co2 $(co2_fmt_co2 193.4)"
[[ "$(co2_fmt_co2 2.04)" == "2.0g" ]] && pass "fmt 2.0g" || fail "fmt co2 $(co2_fmt_co2 2.04)"
[[ "$(co2_fmt_ml 1700)" == "1.7L" ]] && pass "fmt 1.7L" || fail "fmt ml $(co2_fmt_ml 1700)"
[[ "$(co2_fmt_co2 0.01)" == "<0.1g" ]] && pass "fmt tiny" || fail "fmt tiny"

echo ""
if [[ "$FAIL" -eq 0 ]]; then
  echo "all passed"
  exit 0
fi
echo "$FAIL failed"
exit 1
