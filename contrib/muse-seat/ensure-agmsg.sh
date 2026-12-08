#!/usr/bin/env bash
# Keeper for a Muse seat's agmsg connection (template — fill in the
# placeholders below for your environment; see README.md).
# Ensures: (1) the SSH tunnel to the agmsg sync server,
# (2) the agmsg remote-sync engine for the team.
# Idempotent. Usage: ensure-agmsg.sh [--check-only]
# Exit 0 = healthy, 1 = still unhealthy after any repair attempts.
set -uo pipefail

# --- environment-specific values (placeholders) ---
TEAM="<TEAM>"                       # agmsg team name
SSH_TARGET="<SSH_USER>@<SERVER_IP>" # sync server host
KEY="$HOME/.ssh/<TUNNEL_KEY>"       # dedicated tunnel-only key
LOCAL_PORT="<LOCAL_PORT>"           # local end of the forward
REMOTE_PORT="<REMOTE_PORT>"         # agmsg server port on the server host
# --------------------------------------------------

HEALTH_URL="http://127.0.0.1:${LOCAL_PORT}/v1/health"
REMOTE_SH="$HOME/.agents/skills/agmsg/scripts/remote.sh"
CHECK_ONLY=0
[ "${1:-}" = "--check-only" ] && CHECK_ONLY=1

healthy=1

if curl -fs --max-time 8 "$HEALTH_URL" 2>/dev/null | grep -q '"status":"ok"'; then
  echo "tunnel: ok"
else
  echo "tunnel: DOWN"
  healthy=0
  if [ "$CHECK_ONLY" -eq 0 ]; then
    pkill -f "ssh -N -L ${LOCAL_PORT}:127.0.0.1:${REMOTE_PORT}" 2>/dev/null
    sleep 1
    nohup ssh -N -L "${LOCAL_PORT}:127.0.0.1:${REMOTE_PORT}" \
      -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes \
      -o StrictHostKeyChecking=accept-new -o ExitOnForwardFailure=yes \
      -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
      "$SSH_TARGET" >>/tmp/ensure-agmsg.log 2>&1 &
    for i in 1 2 3 4 5 6; do
      sleep 3
      if curl -fs --max-time 5 "$HEALTH_URL" 2>/dev/null | grep -q '"status":"ok"'; then
        echo "tunnel: repaired"
        healthy=1
        break
      fi
    done
  fi
fi

engine_running() {
  local out
  out=$(bash "$REMOTE_SH" status "$TEAM" 2>/dev/null || true)
  case "$out" in *"engine running"*) return 0 ;; *) return 1 ;; esac
}

if engine_running; then
  echo "engine: ok"
else
  echo "engine: NOT RUNNING"
  healthy=0
  if [ "$CHECK_ONLY" -eq 0 ]; then
    bash "$REMOTE_SH" sync start "$TEAM" >/dev/null 2>&1
    sleep 5
    if engine_running; then
      echo "engine: repaired"
      healthy=1
    fi
  fi
fi

[ "$healthy" -eq 1 ] && exit 0 || exit 1
