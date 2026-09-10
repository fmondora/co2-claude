---
name: co2
description: Show CO2, water and energy for Claude Code, Grok Build, and Codex CLI sessions. Use when asked for /co2, carbon, footprint, or water usage of this session.
---

Run `bash ~/.claude/co2/co2-report.sh` and show the output as-is.

These are order-of-magnitude estimates, not measurements. Energy is the only primitive; carbon and water are derived from it.

If the report looks empty, offer to run `bash ~/.claude/co2/co2-report.sh --backfill`.
Grok Build sessions are counted live from the status line; they will not appear until that row has run at least once.
