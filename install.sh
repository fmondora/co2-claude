#!/usr/bin/env bash
# CO2 — installer/uninstaller
# Track your AI footprint in Claude Code, Grok Build, and Codex CLI
#
# Install:   curl -fsSL https://fmondora.github.io/co2-claude/install.sh | bash
# Uninstall: curl -fsSL https://fmondora.github.io/co2-claude/install.sh | bash -s -- --uninstall
set -euo pipefail

BASE_URL="https://fmondora.github.io/co2-claude"
INSTALL_DIR="$HOME/.claude/co2"
SETTINGS="$HOME/.claude/settings.json"
BACKUP="$HOME/.claude/settings.json.co2bak"
COMMANDS="$HOME/.claude/commands"
GROK_TOML="$HOME/.grok/config.toml"
GROK_TOML_BAK="$HOME/.grok/config.toml.co2bak"
GROK_SKILL="$HOME/.grok/skills/co2/SKILL.md"
CODEX_SKILL="$HOME/.codex/skills/co2/SKILL.md"
STATUS_CMD="bash ~/.claude/co2/co2-statusline.sh"
WRAP_CMD="bash ~/.claude/co2/co2-wrap.sh"
HOOK_CMD="bash ~/.claude/co2/co2-hook.sh"
GROK_CMD="~/.claude/co2/co2-statusline.sh"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

restore_key() {
  local src="$1" dest="$2" key="$3"
  [[ -f "$src" ]] || return 0
  local val
  val=$(grep -E "^${key}=" "$src" | tail -1 || true)
  [[ -n "$val" ]] || return 0
  if grep -qE "^${key}=" "$dest"; then
    local tmp
    tmp=$(mktemp)
    awk -v k="$key" -v v="$val" '
      BEGIN { done=0 }
      $0 ~ "^" k "=" { print v; done=1; next }
      { print }
      END { if (!done) print v }
    ' "$dest" > "$tmp" && mv "$tmp" "$dest"
  fi
}

write_skill() {
  local dest="$1"
  mkdir -p "$(dirname "$dest")"
  cat > "$dest" <<'EOF'
---
name: co2
description: Show CO2, water and energy for Claude Code, Grok Build, and Codex CLI sessions.
---
Run `bash ~/.claude/co2/co2-report.sh` and show the output as-is.
These are order-of-magnitude estimates. If empty, offer `bash ~/.claude/co2/co2-report.sh --backfill`.
EOF
}

grok_upsert_statusline() {
  python3 - "$GROK_TOML" "$GROK_CMD" "$INSTALL_DIR" <<'PY'
import pathlib, re, sys
path, command, inst = map(pathlib.Path, sys.argv[1:4])
text = path.read_text() if path.exists() else ""
m = re.search(r'(?ms)^\[ui\.status_line\](.*?)(?=^\[|\Z)', text)
existing_cmd = None
existing_type = None
if m:
    body = m.group(1)
    cm = re.search(r'(?m)^command\s*=\s*"(.*)"', body)
    tm = re.search(r'(?m)^type\s*=\s*"(.*)"', body)
    if cm: existing_cmd = cm.group(1)
    if tm: existing_type = tm.group(1)
ours = {command.as_posix(), str(command), "~/.claude/co2/co2-statusline.sh",
        "bash ~/.claude/co2/co2-statusline.sh", "bash ~/.claude/co2/co2-wrap-grok.sh"}
text = re.sub(r'(?ms)^\[ui\.status_line\][^\[]*', '', text).rstrip() + "\n"
if existing_type == "command" and existing_cmd and existing_cmd not in ours:
    (inst / "wrapped-grok-cmd").write_text(existing_cmd + "\n")
    wrap = inst / "co2-wrap-grok.sh"
    wrap.write_text("""#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INPUT=$(cat)
ORIG=$(cat "$DIR/wrapped-grok-cmd")
echo "$INPUT" | bash -c "$ORIG" || true
echo "$INPUT" | bash "$DIR/co2-statusline.sh"
""")
    wrap.chmod(0o755)
    cmd = "~/.claude/co2/co2-wrap-grok.sh"
    print("wrap")
else:
    cmd = "~/.claude/co2/co2-statusline.sh"
    print("set")
path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(text + "\n[ui.status_line]\ntype = \"command\"\ncommand = \"" + cmd + "\"\n")
PY
}

grok_remove_statusline() {
  python3 - "$GROK_TOML" <<'PY'
import pathlib, re, sys
path = pathlib.Path(sys.argv[1])
if not path.exists():
    raise SystemExit(0)
text = path.read_text()
m = re.search(r'(?ms)^\[ui\.status_line\](.*?)(?=^\[|\Z)', text)
if not m:
    raise SystemExit(0)
body = m.group(1)
if "co2-statusline" not in body and "co2-wrap-grok" not in body:
    raise SystemExit(0)
path.write_text(re.sub(r'(?ms)^\[ui\.status_line\][^\[]*', '', text))
print("removed")
PY
}

# ─── Uninstall ──────────────────────────────────────────────
if [[ "${1:-}" == "--uninstall" ]]; then
  echo -e "${YELLOW}Uninstalling CO2...${NC}"

  if [[ -f "$BACKUP" ]]; then
    cp "$BACKUP" "$SETTINGS"
    rm "$BACKUP"
    echo -e "  ${GREEN}✓${NC} Claude settings.json restored"
  elif [[ -f "$SETTINGS" ]] && command -v jq &>/dev/null; then
    TMP=$(mktemp)
    jq --arg status "$STATUS_CMD" --arg wrap "$WRAP_CMD" --arg hook "$HOOK_CMD" '
      (.hooks.PostToolUse // []) |= [.[] | select(.command != $hook)] |
      if .hooks.PostToolUse == [] then del(.hooks.PostToolUse) else . end |
      if .statusLine.command == $status or .statusLine.command == $wrap then del(.statusLine) else . end |
      if .hooks == {} then del(.hooks) else . end
    ' "$SETTINGS" > "$TMP" && mv "$TMP" "$SETTINGS"
    echo -e "  ${GREEN}✓${NC} Claude settings.json cleaned"
  fi

  if [[ -f "$GROK_TOML_BAK" ]]; then
    cp "$GROK_TOML_BAK" "$GROK_TOML"
    rm "$GROK_TOML_BAK"
    echo -e "  ${GREEN}✓${NC} Grok config.toml restored"
  else
    grok_remove_statusline 2>/dev/null || true
  fi

  rm -f "$COMMANDS/co2.md" "$GROK_SKILL" "$CODEX_SKILL"
  rmdir "$HOME/.grok/skills/co2" 2>/dev/null || true
  rmdir "$HOME/.codex/skills/co2" 2>/dev/null || true

  if [[ -d "$INSTALL_DIR" ]]; then
    rm -rf "$INSTALL_DIR"
    echo -e "  ${GREEN}✓${NC} Removed $INSTALL_DIR"
  fi
  echo -e "${GREEN}Done.${NC}"
  exit 0
fi

# ─── Install ────────────────────────────────────────────────
echo -e "${BOLD}${CYAN}"
echo '  💨 CO2'
echo '  Claude Code · Grok Build · Codex CLI'
echo -e "${NC}"

if ! command -v jq &>/dev/null; then
  echo -e "${RED}Error:${NC} jq is required but not installed."
  echo "  macOS: brew install jq    Ubuntu: sudo apt install jq"
  exit 1
fi

mkdir -p "$INSTALL_DIR/sessions" "$COMMANDS"

OLD_FACTORS=""
[[ -f "$INSTALL_DIR/co2-factors.env" ]] && OLD_FACTORS=$(mktemp) && cp "$INSTALL_DIR/co2-factors.env" "$OLD_FACTORS"

FILES=(co2-statusline.sh co2-usage.sh co2-factors.env co2-lib.sh co2-report.sh)
SRC=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [[ -f "$HERE/co2-usage.sh" ]] && SRC="$HERE"
fi
if [[ -n "$SRC" ]]; then
  echo -e "  ${CYAN}↓${NC} Installing from $SRC"
  for f in "${FILES[@]}"; do cp "$SRC/$f" "$INSTALL_DIR/$f"; done
  [[ -f "$SRC/skills/co2/SKILL.md" ]] && mkdir -p "$SRC/skills/co2"
else
  echo -e "  ${CYAN}↓${NC} Downloading scripts..."
  for f in "${FILES[@]}"; do curl -fsSL "$BASE_URL/$f" -o "$INSTALL_DIR/$f"; done
fi
chmod +x "$INSTALL_DIR"/co2-*.sh

if [[ -n "$OLD_FACTORS" ]]; then
  restore_key "$OLD_FACTORS" "$INSTALL_DIR/co2-factors.env" GRID_GCO2_PER_KWH
  restore_key "$OLD_FACTORS" "$INSTALL_DIR/co2-factors.env" WUE_L_PER_KWH
  restore_key "$OLD_FACTORS" "$INSTALL_DIR/co2-factors.env" CAR_GCO2_PER_KM
  rm -f "$OLD_FACTORS"
  echo -e "  ${GREEN}✓${NC} Kept your grid / WUE / car-km overrides"
fi

rm -f "$INSTALL_DIR/co2-hook.sh"
rm -rf "$INSTALL_DIR/logs"
echo -e "  ${GREEN}✓${NC} Scripts in $INSTALL_DIR"

write_skill "$COMMANDS/co2.md"
echo -e "  ${GREEN}✓${NC} /co2 (Claude Code)"

# ── Claude Code ─────────────────────────────────────────────
if command -v claude >/dev/null 2>&1 || [[ -d "$HOME/.claude" ]]; then
  if [[ -f "$SETTINGS" ]]; then
    if [[ ! -f "$BACKUP" ]]; then
      cp "$SETTINGS" "$BACKUP"
    fi
  else
    mkdir -p "$(dirname "$SETTINGS")"
    echo '{}' > "$SETTINGS"
  fi
  EXISTING=$(jq -r '.statusLine.command // empty' "$SETTINGS")
  TMP=$(mktemp)
  if [[ -z "$EXISTING" || "$EXISTING" == "$STATUS_CMD" ]]; then
    jq --arg status "$STATUS_CMD" --arg hook "$HOOK_CMD" '
      (if (.hooks.PostToolUse | type) == "array"
       then .hooks.PostToolUse |= [.[] | select(.command != $hook)]
       else . end) |
      (if (.hooks.PostToolUse | length) == 0 then del(.hooks.PostToolUse) else . end) |
      (if (.hooks | type) == "object" and (.hooks | length) == 0 then del(.hooks) else . end) |
      .statusLine = {"type": "command", "command": $status}
    ' "$SETTINGS" > "$TMP" && mv "$TMP" "$SETTINGS"
    echo -e "  ${GREEN}✓${NC} Claude Code status line"
  elif [[ "$EXISTING" == "$WRAP_CMD" ]]; then
    echo -e "  ${GREEN}✓${NC} Claude Code status line (already wrapping)"
  else
    printf '%s\n' "$EXISTING" > "$INSTALL_DIR/wrapped-cmd"
    cat > "$INSTALL_DIR/co2-wrap.sh" <<'WRAP'
#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INPUT=$(cat)
ORIG=$(cat "$DIR/wrapped-cmd")
echo "$INPUT" | bash -c "$ORIG" || true
echo "$INPUT" | bash "$DIR/co2-statusline.sh"
WRAP
    chmod +x "$INSTALL_DIR/co2-wrap.sh"
    jq --arg wrap "$WRAP_CMD" --arg hook "$HOOK_CMD" '
      (if (.hooks.PostToolUse | type) == "array"
       then .hooks.PostToolUse |= [.[] | select(.command != $hook)]
       else . end) |
      (if (.hooks.PostToolUse | length) == 0 then del(.hooks.PostToolUse) else . end) |
      (if (.hooks | type) == "object" and (.hooks | length) == 0 then del(.hooks) else . end) |
      .statusLine = {"type": "command", "command": $wrap}
    ' "$SETTINGS" > "$TMP" && mv "$TMP" "$SETTINGS"
    echo -e "  ${GREEN}✓${NC} Claude Code status line (wrapped yours)"
  fi
fi

# ── Grok Build ──────────────────────────────────────────────
if command -v grok >/dev/null 2>&1 || [[ -d "$HOME/.grok" ]]; then
  if [[ -f "$GROK_TOML" && ! -f "$GROK_TOML_BAK" ]]; then
    cp "$GROK_TOML" "$GROK_TOML_BAK"
  fi
  grok_kind=$(grok_upsert_statusline)
  write_skill "$GROK_SKILL"
  echo -e "  ${GREEN}✓${NC} Grok Build status line (${grok_kind}) + skill"
  echo -e "    ${YELLOW}restart grok${NC} so it picks up config.toml"
fi

# ── Codex CLI ───────────────────────────────────────────────
if command -v codex >/dev/null 2>&1 || [[ -d "$HOME/.codex" ]]; then
  write_skill "$CODEX_SKILL"
  echo -e "  ${GREEN}✓${NC} Codex skill /co2"
  echo -e "    Codex has no custom statusline hook. Use ${CYAN}/co2${NC} or"
  echo -e "    ${CYAN}bash ~/.claude/co2/co2-statusline.sh --codex --segment${NC} in tmux."
  echo -e "    Your existing ${CYAN}notify${NC} hook is left alone."
fi

echo ""
echo -e "${GREEN}${BOLD}  ✅ Installed!${NC}"
echo ""
echo -e "  ${CYAN}co2-claude · main  💨193g  💧1.7L  ⚡502Wh  oggi 241g ≈ 1.2 km  \$0.42${NC}"
echo ""
echo -e "  Claude + Grok: live in the status bar. Codex: /co2 or --codex."
echo -e "  Report: ${CYAN}/co2${NC}  ·  ${CYAN}bash ~/.claude/co2/co2-report.sh${NC}"
echo -e "  Grid:   ${CYAN}~/.claude/co2/co2-factors.env${NC}"
echo ""

if [[ -d "$HOME/.claude/projects" || -d "${CODEX_HOME:-$HOME/.codex}/sessions" ]]; then
  echo -e "  ${CYAN}↺${NC} Backfilling Claude + Codex history in the background..."
  nohup bash "$INSTALL_DIR/co2-report.sh" --backfill \
    >"$INSTALL_DIR/backfill.log" 2>&1 &
  echo -e "    log: ${CYAN}~/.claude/co2/backfill.log${NC}"
fi
echo ""
