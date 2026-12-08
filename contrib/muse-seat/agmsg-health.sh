#!/usr/bin/env bash
# Muse runtime hook script (template — see README.md): health-check the
# agmsg connection, self-repair via ensure-agmsg.sh, and wake the agent
# with the inbox body when new mail waits.
set -euo pipefail
source "$HATCH_HOOK_RUNTIME"

TEAM="<TEAM>"     # agmsg team name
AGENT="<AGENT>"   # this seat's agent name
SKILL_SCRIPTS="$HOME/.agents/skills/agmsg/scripts"
ENSURE="$HOME/<WORKSPACE>/ensure-agmsg.sh"

OUT=$("$ENSURE" 2>&1) && RC=0 || RC=$?
INBOX=$(bash "$SKILL_SCRIPTS/inbox.sh" "$TEAM" "$AGENT" --quiet 2>/dev/null || true)
log "agmsg health+inbox check" "{\"rc\":$RC, \"inbox_bytes\":${#INBOX}}"

if [ -n "$INBOX" ]; then
  PAYLOAD=$(printf '%s' "$INBOX" | python3 -c 'import json,sys; s=sys.stdin.read(); print(json.dumps({"inbox": s[:12000], "truncated": len(s) > 12000}))')
  wake "agmsg new message for $AGENT" "{\"inbox_payload\":$PAYLOAD, \"health_rc\":$RC}"
elif [ "$RC" -ne 0 ]; then
  wake "agmsg connection unhealthy after self-repair" "{\"detail\":$(printf '%s' "$OUT" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')}"
else
  silent "agmsg tunnel, sync engine and inbox all quiet" "{\"detail\":\"all ok\"}"
fi
