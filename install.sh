#!/usr/bin/env bash
# CO2 Claude — installer/uninstaller
# Track your AI footprint: CO2, water, energy in Claude Code status bar
#
# Install:   curl -fsSL https://fmondora.github.io/co2-claude/install.sh | bash
# Uninstall: curl -fsSL https://fmondora.github.io/co2-claude/install.sh | bash -s -- --uninstall
set -euo pipefail

BASE_URL="https://fmondora.github.io/co2-claude"
INSTALL_DIR="$HOME/.claude/co2"
SETTINGS="$HOME/.claude/settings.json"
BACKUP="$HOME/.claude/settings.json.co2bak"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# ─── Uninstall ──────────────────────────────────────────────
if [[ "${1:-}" == "--uninstall" ]]; then
  echo -e "${YELLOW}Uninstalling CO2 Claude...${NC}"

  if [[ -f "$BACKUP" ]]; then
    cp "$BACKUP" "$SETTINGS"
    rm "$BACKUP"
    echo -e "  ${GREEN}✓${NC} settings.json restored from backup"
  elif [[ -f "$SETTINGS" ]] && command -v jq &>/dev/null; then
    # Remove our entries from settings.json via jq.
    # The PostToolUse hook shipped before v2 and is no longer installed, but a
    # settings.json written by an old installer may still reference it.
    TMP=$(mktemp)
    jq '
      (.hooks.PostToolUse // []) |= [.[] | select(.command != "bash ~/.claude/co2/co2-hook.sh")] |
      if .hooks.PostToolUse == [] then del(.hooks.PostToolUse) else . end |
      if .statusLine.command == "bash ~/.claude/co2/co2-statusline.sh" then del(.statusLine) else . end |
      if .hooks == {} then del(.hooks) else . end
    ' "$SETTINGS" > "$TMP" && mv "$TMP" "$SETTINGS"
    echo -e "  ${GREEN}✓${NC} settings.json cleaned"
  else
    echo -e "  ${YELLOW}!${NC} No backup found — manually remove co2 entries from $SETTINGS"
  fi

  if [[ -d "$INSTALL_DIR" ]]; then
    rm -rf "$INSTALL_DIR"
    echo -e "  ${GREEN}✓${NC} Removed $INSTALL_DIR"
  fi

  echo -e "${GREEN}Done.${NC} CO2 tracking removed."
  exit 0
fi

# ─── Install ────────────────────────────────────────────────
echo -e "${BOLD}${CYAN}"
echo '  💨 CO2 Claude'
echo '  Track your AI footprint'
echo -e "${NC}"

# Check jq
if ! command -v jq &>/dev/null; then
  echo -e "${RED}Error:${NC} jq is required but not installed."
  echo ""
  echo "  macOS:   brew install jq"
  echo "  Ubuntu:  sudo apt install jq"
  echo "  Other:   https://jqlang.github.io/jq/download/"
  echo ""
  echo "After installing jq, re-run this script."
  exit 1
fi

# Create directories
mkdir -p "$INSTALL_DIR/sessions"

# Download scripts
echo -e "  ${CYAN}↓${NC} Downloading scripts..."
curl -fsSL "$BASE_URL/co2-statusline.sh" -o "$INSTALL_DIR/co2-statusline.sh"
curl -fsSL "$BASE_URL/co2-usage.sh"      -o "$INSTALL_DIR/co2-usage.sh"
curl -fsSL "$BASE_URL/co2-factors.env"   -o "$INSTALL_DIR/co2-factors.env"
chmod +x "$INSTALL_DIR/co2-statusline.sh" "$INSTALL_DIR/co2-usage.sh"

# Retire the pre-v2 estimation hook and its logs, if present.
rm -f "$INSTALL_DIR/co2-hook.sh"
rm -rf "$INSTALL_DIR/logs"
echo -e "  ${GREEN}✓${NC} Scripts installed in $INSTALL_DIR"

# Backup settings.json
if [[ -f "$SETTINGS" ]]; then
  cp "$SETTINGS" "$BACKUP"
  echo -e "  ${GREEN}✓${NC} settings.json backed up"
else
  # Create minimal settings.json
  mkdir -p "$(dirname "$SETTINGS")"
  echo '{}' > "$SETTINGS"
fi

# Merge into settings.json (idempotent)
TMP=$(mktemp)
HOOK_CMD="bash ~/.claude/co2/co2-hook.sh"
STATUS_CMD="bash ~/.claude/co2/co2-statusline.sh"

jq --arg hook "$HOOK_CMD" --arg status "$STATUS_CMD" '
  # Drop the pre-v2 estimation hook if an older install left it behind.
  # Accounting now reads real token usage from the session transcript, so no
  # hook is needed.
  (if (.hooks.PostToolUse | type) == "array"
   then .hooks.PostToolUse |= [.[] | select(.command != $hook)]
   else . end) |
  (if (.hooks.PostToolUse | length) == 0 then del(.hooks.PostToolUse) else . end) |
  (if (.hooks | type) == "object" and (.hooks | length) == 0 then del(.hooks) else . end) |

  .statusLine = {"type": "command", "command": $status}
' "$SETTINGS" > "$TMP" && mv "$TMP" "$SETTINGS"

echo -e "  ${GREEN}✓${NC} settings.json updated"

# ─── Done ───────────────────────────────────────────────────
echo ""
echo -e "${GREEN}${BOLD}  ✅ Installed!${NC}"
echo ""
echo -e "  Open Claude Code and you'll see in your status bar:"
echo -e "  ${CYAN}📁 myproject (main) 💨193gEq 💧1.7L ⚡502Wh (🪫241gEq \$0.42)${NC}"
echo ""
echo -e "  ${BOLD}What it tracks:${NC}"
echo -e "    💨 CO2 equivalent (grams)"
echo -e "    💧 Cooling water (mL)"
echo -e "    ⚡ Energy use (Wh)"
echo -e "    🪫 Daily cumulative CO2, and session cost in USD"
echo ""
echo -e "  Counted from the token usage the Claude API itself reports for each"
echo -e "  request, read out of the session transcript. No estimation."
echo ""
echo -e "  Tune the factors for your grid: ${CYAN}~/.claude/co2/co2-factors.env${NC}"
echo -e "  State: ${CYAN}~/.claude/co2/sessions/${NC}"
echo -e "  Uninstall: ${CYAN}curl -fsSL $BASE_URL/install.sh | bash -s -- --uninstall${NC}"
echo ""
