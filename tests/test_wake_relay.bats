#!/usr/bin/env bats
# wake-relay.sh: optional on-demand wake trigger relay (isolated loopback mocks only).

load test_helper

setup() {
  setup_test_env
  WORK="$BATS_TEST_TMPDIR/wake-relay-work"
  mkdir -p -m 700 "$WORK/requests/alpha" "$WORK/requests/beta" "$WORK/requests/gamma" "$WORK/state" "$WORK/bin"

  BEARER_KEY="TEST_BEARER_KEY_918273645"
  HMAC_KEY="TEST_HMAC_SECRET_564738291"
  URL_PATH_SECRET="secret_token_segment_abc123"
  BAD_URL_MARKER="http://[invalid_secret_url"

  cat >"$WORK/config.json" <<'JSON'
{
  "targets": {
    "alpha": {
      "adapter": "bearer_webhook",
      "url_env": "ALPHA_URL",
      "secret_env": "ALPHA_KEY",
      "expect_status": 200
    },
    "beta": {
      "adapter": "hmac_webhook",
      "url_env": "BETA_URL",
      "secret_env": "BETA_SECRET",
      "sig_header": "X-Custom-Sig",
      "expect_status": 200
    },
    "gamma": {
      "adapter": "slack_webhook",
      "url_env": "GAMMA_URL"
    }
  }
}
JSON

  cat >"$WORK/mock_server.py" <<'PY'
import hashlib, hmac, json, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

out_file = Path(sys.argv[1])
port_file = Path(sys.argv[2])
hmac_secret = sys.argv[3]

def record(item):
    with out_file.open("a", encoding="utf-8") as f:
        f.write(json.dumps(item) + "\n")

class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        if self.path.startswith("/slowbody/"):
            record({"path": self.path, "slowbody": True})
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", "2")
            self.end_headers()
            time.sleep(2.5)
            try:
                self.wfile.write(b"ok")
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        if self.path.startswith("/slow/"):
            time.sleep(2.5)
            self.send_response(200)
            self.end_headers()
            return
        if self.path.startswith("/created/"):
            record({"path": self.path})
            self.send_response(201)
            self.end_headers()
            return
        if self.path.startswith("/redirect/"):
            record({"path": self.path})
            self.send_response(302)
            self.send_header("Location", "http://127.0.0.1:9/evil")
            self.end_headers()
            return
        if self.path.startswith("/ratelimit/"):
            record({"path": self.path})
            self.send_response(429)
            self.end_headers()
            return
        if self.path.startswith("/error/"):
            record({"path": self.path})
            self.send_response(500)
            self.end_headers()
            return
        sig_hdr = self.headers.get("X-Custom-Sig", "")
        sig_ok = False
        if sig_hdr.startswith("t=") and ",v1=" in sig_hdr:
            t_part, v1_part = sig_hdr.split(",v1=", 1)
            ts = t_part[2:]
            expected = hmac.new(hmac_secret.encode("utf-8"), (ts + ".").encode("ascii") + body, hashlib.sha256).hexdigest()
            sig_ok = hmac.compare_digest(v1_part, expected)
        record({
            "path": self.path,
            "content_type": self.headers.get("Content-Type", ""),
            "auth": self.headers.get("Authorization", ""),
            "sig_ok": sig_ok,
            "body": body.decode("utf-8", errors="replace"),
        })
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"ok")

srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port_file.write_text(str(srv.server_address[1]), encoding="utf-8")
srv.serve_forever()
PY

  touch "$WORK/requests.jsonl"
  python3 -u "$WORK/mock_server.py" "$WORK/requests.jsonl" "$WORK/port" "$HMAC_KEY" &
  MOCK_PID=$!
  for _ in $(seq 1 50); do
    [ -s "$WORK/port" ] && break
    sleep 0.05
  done
  PORT="$(<"$WORK/port")"

  cat >"$WORK/bin/send.sh" <<'SH'
#!/usr/bin/env bash
cat >> "$HOME/notify.log"
printf '\n---\n' >> "$HOME/notify.log"
SH
  chmod 700 "$WORK/bin/send.sh"
  : >"$WORK/notify.log"
}

teardown() {
  if [ -n "${MOCK_PID:-}" ]; then
    kill "$MOCK_PID" 2>/dev/null || true
    wait "$MOCK_PID" 2>/dev/null || true
  fi
  teardown_test_env
}

run_relay() {
  env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_NOTIFY_SEND_BIN="$WORK/bin/send.sh" \
    WAKE_RELAY_NOTIFY_FROM="relay-bot" \
    WAKE_RELAY_NOTIFY_TO="ops" \
    "$@" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team"
}

@test "wake-relay: refuses xtrace" {
  run bash -x "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --dry-run
  [ "$status" -eq 78 ]
}

@test "wake-relay: dry-run validates targets without sending or leaking secrets" {
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    ALPHA_URL="http://127.0.0.1:${PORT}/alpha/${URL_PATH_SECRET}" \
    ALPHA_KEY="$BEARER_KEY" \
    BETA_URL="http://127.0.0.1:${PORT}/beta/${URL_PATH_SECRET}" \
    BETA_SECRET="$HMAC_KEY" \
    GAMMA_URL="http://127.0.0.1:${PORT}/gamma/${URL_PATH_SECRET}" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --dry-run
  [ "$status" -eq 0 ]
  case "$output" in *"alpha:adapter=bearer_webhook,config=ok"*) ;; *) return 1 ;; esac
  case "$output" in *"beta:adapter=hmac_webhook,config=ok"*) ;; *) return 1 ;; esac
  case "$output" in *"gamma:adapter=slack_webhook,config=ok"*) ;; *) return 1 ;; esac
  case "$output" in *"$BEARER_KEY"*|*"$HMAC_KEY"*|*"$URL_PATH_SECRET"*) return 1 ;; esac
  [ ! -s "$WORK/requests.jsonl" ]
}

@test "wake-relay: dispatches bearer, hmac, and slack adapters without payload leakage" {
  printf '%s' "SENSITIVE_BODY_ALPHA" > "$WORK/requests/alpha/SECRET_FILE_ALPHA"
  printf '%s' "SENSITIVE_BODY_BETA" > "$WORK/requests/beta/SECRET_FILE_BETA"
  printf '%s' "SENSITIVE_BODY_GAMMA" > "$WORK/requests/gamma/SECRET_FILE_GAMMA"

  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_NOW_EPOCH=1800000000 \
    ALPHA_URL="http://127.0.0.1:${PORT}/alpha/${URL_PATH_SECRET}" \
    ALPHA_KEY="$BEARER_KEY" \
    BETA_URL="http://127.0.0.1:${PORT}/beta/${URL_PATH_SECRET}" \
    BETA_SECRET="$HMAC_KEY" \
    GAMMA_URL="http://127.0.0.1:${PORT}/gamma/${URL_PATH_SECRET}" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --once
  [ "$status" -eq 0 ]

  python3 - "$WORK/requests.jsonl" "$BEARER_KEY" <<'PY'
import json, sys
from pathlib import Path
rows = [json.loads(l) for l in Path(sys.argv[1]).read_text().splitlines() if l.strip()]
assert len(rows) == 3, rows
a = next(r for r in rows if r["path"].startswith("/alpha/"))
b = next(r for r in rows if r["path"].startswith("/beta/"))
c = next(r for r in rows if r["path"].startswith("/gamma/"))
assert a["auth"] == f"Bearer {sys.argv[2]}" and a["content_type"] == "application/json"
ab = json.loads(a["body"])
assert set(ab.keys()) == {"event", "team", "target", "ts", "id"}
assert ab["team"] == "demo-team" and ab["target"] == "alpha" and ab["ts"].endswith("Z")
assert b["sig_ok"] is True and b["auth"] == ""
cb = json.loads(c["body"])
assert set(cb.keys()) == {"text"} and cb["text"].startswith("[agmsg-wake] team=demo-team target=gamma ")
for r in rows:
    assert "SENSITIVE_BODY" not in r["body"]
    assert "SECRET_FILE" not in r["body"]
PY

  if grep -Eq "${BEARER_KEY}|${HMAC_KEY}|${URL_PATH_SECRET}|SECRET_FILE|SENSITIVE_BODY" "$WORK/state/relay.log"; then
    return 1
  fi
}

@test "wake-relay: enforces cooldown and hourly limit and discards excess triggers" {
  touch "$WORK/requests/alpha/first"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_COOLDOWN_SEC=300 \
    WAKE_RELAY_MAX_PER_HOUR=1 \
    WAKE_RELAY_NOW_EPOCH=1800001000 \
    ALPHA_URL="http://127.0.0.1:${PORT}/alpha/${URL_PATH_SECRET}" \
    ALPHA_KEY="$BEARER_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --once
  [ "$status" -eq 0 ]

  touch "$WORK/requests/alpha/during_cooldown"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_COOLDOWN_SEC=300 \
    WAKE_RELAY_MAX_PER_HOUR=1 \
    WAKE_RELAY_NOW_EPOCH=1800001100 \
    ALPHA_URL="http://127.0.0.1:${PORT}/alpha/${URL_PATH_SECRET}" \
    ALPHA_KEY="$BEARER_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --once
  [ "$status" -eq 0 ]
  [ ! -e "$WORK/requests/alpha/during_cooldown" ]
  grep -q "result=cooldown" "$WORK/state/relay.log"

  touch "$WORK/requests/alpha/over_limit"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_COOLDOWN_SEC=300 \
    WAKE_RELAY_MAX_PER_HOUR=1 \
    WAKE_RELAY_NOW_EPOCH=1800001500 \
    ALPHA_URL="http://127.0.0.1:${PORT}/alpha/${URL_PATH_SECRET}" \
    ALPHA_KEY="$BEARER_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --once
  [ "$status" -eq 0 ]
  [ ! -e "$WORK/requests/alpha/over_limit" ]
  [ "$(wc -l < "$WORK/requests.jsonl")" -eq 1 ]
  grep -q "result=rate_limited" "$WORK/state/relay.log"
}

@test "wake-relay: invalid URL does not crash, preserves trigger, hides value, and continues other targets" {
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    ALPHA_URL="$BAD_URL_MARKER" \
    ALPHA_KEY="$BEARER_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --dry-run
  [ "$status" -eq 0 ]
  case "$output" in *"config=invalid_url"*) ;; *) return 1 ;; esac
  case "$output" in *"$BAD_URL_MARKER"*|*"Traceback"*) return 1 ;; esac

  touch "$WORK/requests/alpha/keep_me"
  touch "$WORK/requests/beta/continue_me"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_NOTIFY_SEND_BIN="$WORK/bin/send.sh" \
    WAKE_RELAY_NOTIFY_FROM="relay-bot" \
    WAKE_RELAY_NOTIFY_TO="ops" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_NOW_EPOCH=1800002000 \
    ALPHA_URL="$BAD_URL_MARKER" \
    ALPHA_KEY="$BEARER_KEY" \
    BETA_URL="http://127.0.0.1:${PORT}/beta/${URL_PATH_SECRET}" \
    BETA_SECRET="$HMAC_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --once
  [ "$status" -eq 1 ]
  [ -f "$WORK/requests/alpha/keep_me" ]
  [ ! -e "$WORK/requests/beta/continue_me" ]
  grep -q "target=alpha adapter=bearer_webhook result=invalid_url removed=0" "$WORK/state/relay.log"
  grep -q "target=beta adapter=hmac_webhook result=sent http=200" "$WORK/state/relay.log"
  if grep -q "invalid_secret_url" "$WORK/state/relay.log"; then return 1; fi
  if grep -q "invalid_secret_url" "$WORK/notify.log"; then return 1; fi
}

@test "wake-relay: enforces https, Slack host prefix, and blocks redirects" {
  touch "$WORK/requests/alpha/http_bad"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    ALPHA_URL="http://example.invalid/hook" \
    ALPHA_KEY="$BEARER_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --once
  [ "$status" -eq 1 ]
  [ -f "$WORK/requests/alpha/http_bad" ]
  grep -q "result=disallowed_scheme" "$WORK/state/relay.log"

  touch "$WORK/requests/gamma/slack_bad"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    GAMMA_URL="https://example.invalid/services/T0/B0/X" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target gamma --once
  [ "$status" -eq 1 ]
  [ -f "$WORK/requests/gamma/slack_bad" ]
  grep -q "result=invalid_slack_host" "$WORK/state/relay.log"

  touch "$WORK/requests/alpha/redir"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_NOW_EPOCH=1800003000 \
    ALPHA_URL="http://127.0.0.1:${PORT}/redirect/${URL_PATH_SECRET}" \
    ALPHA_KEY="$BEARER_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --once
  [ "$status" -eq 1 ]
  grep -q "result=redirect_blocked_302" "$WORK/state/relay.log"
}

@test "wake-relay: accepts HTTP 200 without waiting for body; rejects 201, 429, 500, and timeout without retry" {
  touch "$WORK/requests/alpha/slowbody"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_HTTP_TIMEOUT_SEC=1 \
    WAKE_RELAY_NOW_EPOCH=1800004000 \
    ALPHA_URL="http://127.0.0.1:${PORT}/slowbody/${URL_PATH_SECRET}" \
    ALPHA_KEY="$BEARER_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --once
  [ "$status" -eq 0 ]
  tail -n 1 "$WORK/state/relay.log" | grep -q "result=sent http=200"

  touch "$WORK/requests/alpha/c201"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_NOW_EPOCH=1800004400 \
    ALPHA_URL="http://127.0.0.1:${PORT}/created/${URL_PATH_SECRET}" \
    ALPHA_KEY="$BEARER_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --once
  [ "$status" -eq 1 ]
  grep -q "result=http_201 http=201" "$WORK/state/relay.log"

  touch "$WORK/requests/alpha/rl"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_NOW_EPOCH=1800004800 \
    ALPHA_URL="http://127.0.0.1:${PORT}/ratelimit/${URL_PATH_SECRET}" \
    ALPHA_KEY="$BEARER_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --once
  [ "$status" -eq 1 ]
  grep -q "result=http_429 http=429" "$WORK/state/relay.log"

  touch "$WORK/requests/alpha/err"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_NOW_EPOCH=1800005200 \
    ALPHA_URL="http://127.0.0.1:${PORT}/error/${URL_PATH_SECRET}" \
    ALPHA_KEY="$BEARER_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --once
  [ "$status" -eq 1 ]
  grep -q "result=http_500 http=500" "$WORK/state/relay.log"

  touch "$WORK/requests/alpha/slow"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_HTTP_TIMEOUT_SEC=1 \
    WAKE_RELAY_NOW_EPOCH=1800005600 \
    ALPHA_URL="http://127.0.0.1:${PORT}/slow/${URL_PATH_SECRET}" \
    ALPHA_KEY="$BEARER_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --once
  [ "$status" -eq 1 ]
  grep -q "result=timeout" "$WORK/state/relay.log"
}

@test "wake-relay: preserves symlink target and nonempty dir, respects flock, and handles --notify-failed" {
  printf 'keep' > "$WORK/victim.txt"
  ln -s "$WORK/victim.txt" "$WORK/requests/alpha/sym"
  mkdir -p "$WORK/requests/alpha/nonempty"
  printf 'keep' > "$WORK/requests/alpha/nonempty/inside"

  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_NOTIFY_SEND_BIN="$WORK/bin/send.sh" \
    WAKE_RELAY_NOTIFY_FROM="relay-bot" \
    WAKE_RELAY_NOTIFY_TO="ops" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_NOW_EPOCH=1800006000 \
    ALPHA_URL="http://127.0.0.1:${PORT}/alpha/${URL_PATH_SECRET}" \
    ALPHA_KEY="$BEARER_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --once
  [ "$status" -eq 0 ]
  [ -f "$WORK/victim.txt" ]
  [ ! -L "$WORK/requests/alpha/sym" ]
  [ -f "$WORK/requests/alpha/nonempty/inside" ]
  grep -q "sweep=unremovable count=1" "$WORK/state/relay.log"

  touch "$WORK/requests/alpha/locked"
  local before
  before="$(wc -l < "$WORK/requests.jsonl")"
  flock -x "$WORK/state/lock" -c "WAKE_RELAY_REQUESTS_DIR='$WORK/requests' WAKE_RELAY_STATE_DIR='$WORK/state' WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 WAKE_RELAY_NOW_EPOCH=1800006400 ALPHA_URL='http://127.0.0.1:${PORT}/alpha/${URL_PATH_SECRET}' ALPHA_KEY='$BEARER_KEY' bash '$SCRIPTS/wake-relay.sh' --config '$WORK/config.json' --team 'demo-team' --target alpha --once"
  [ "$(wc -l < "$WORK/requests.jsonl")" -eq "$before" ]
  [ -f "$WORK/requests/alpha/locked" ]

  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_NOTIFY_SEND_BIN="$WORK/bin/send.sh" \
    WAKE_RELAY_NOTIFY_FROM="relay-bot" \
    WAKE_RELAY_NOTIFY_TO="ops" \
    WAKE_RELAY_FAILED_REASON="start_limit_hit" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --notify-failed
  [ "$status" -eq 0 ]
  grep -q "result=supervisor_failed reason=start_limit_hit" "$WORK/state/relay.log"

  if grep -Eq "${BEARER_KEY}|${HMAC_KEY}|${URL_PATH_SECRET}|invalid_secret_url|SECRET_FILE|SENSITIVE_BODY" "$WORK/state/relay.log"; then return 1; fi
  if grep -Eq "${BEARER_KEY}|${HMAC_KEY}|${URL_PATH_SECRET}|invalid_secret_url|SECRET_FILE|SENSITIVE_BODY" "$WORK/notify.log"; then return 1; fi
}

@test "wake-relay: rejects bad config/missing secret/unknown target and logs notify=ok on network error" {
  printf '{not json' > "$WORK/bad.json"
  run bash "$SCRIPTS/wake-relay.sh" --config "$WORK/bad.json" --team "demo-team" --dry-run
  [ "$status" -eq 78 ]

  run bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target missing --dry-run
  [ "$status" -eq 78 ]

  touch "$WORK/requests/alpha/missing_secret"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_NOTIFY_SEND_BIN="$WORK/bin/send.sh" \
    WAKE_RELAY_NOTIFY_FROM="relay-bot" \
    WAKE_RELAY_NOTIFY_TO="ops" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    ALPHA_URL="http://127.0.0.1:${PORT}/alpha/${URL_PATH_SECRET}" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --once
  [ "$status" -eq 1 ]
  [ -f "$WORK/requests/alpha/missing_secret" ]
  grep -q "result=missing_bearer_key removed=0" "$WORK/state/relay.log"
  grep -q "notify=ok" "$WORK/state/relay.log"

  rm -f "$WORK/requests/alpha/missing_secret"
  touch "$WORK/requests/alpha/conn_refused"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_NOTIFY_SEND_BIN="$WORK/bin/send.sh" \
    WAKE_RELAY_NOTIFY_FROM="relay-bot" \
    WAKE_RELAY_NOTIFY_TO="ops" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_NOW_EPOCH=1800007000 \
    ALPHA_URL="http://127.0.0.1:1/alpha/${URL_PATH_SECRET}" \
    ALPHA_KEY="$BEARER_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --once
  [ "$status" -eq 1 ]
  grep -q "result=network_error" "$WORK/state/relay.log"
  if grep -Eq "${BEARER_KEY}|${URL_PATH_SECRET}" "$WORK/state/relay.log"; then return 1; fi
  if grep -Eq "${BEARER_KEY}|${URL_PATH_SECRET}" "$WORK/notify.log"; then return 1; fi
}

@test "wake-relay: isolates per-target schema errors and rejects non-ASCII bearer keys without dropping triggers" {
  cat >"$WORK/partial_bad.json" <<'JSON'
{
  "targets": {
    "broken": {
      "adapter": "bearer_webhook",
      "url_env": "BROKEN_URL"
    },
    "beta": {
      "adapter": "hmac_webhook",
      "url_env": "BETA_URL",
      "secret_env": "BETA_SECRET",
      "expect_status": 200
    }
  }
}
JSON
  mkdir -p -m 700 "$WORK/requests/broken"
  touch "$WORK/requests/broken/keep_broken"
  touch "$WORK/requests/beta/run_beta"

  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    BETA_URL="http://127.0.0.1:${PORT}/beta/${URL_PATH_SECRET}" \
    BETA_SECRET="$HMAC_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/partial_bad.json" --team "demo-team" --dry-run
  [ "$status" -eq 0 ]
  case "$output" in *"broken:adapter=bearer_webhook,config=invalid_secret_env"*) ;; *) return 1 ;; esac
  case "$output" in *"beta:adapter=hmac_webhook,config=ok"*) ;; *) return 1 ;; esac

  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_NOW_EPOCH=1800008000 \
    BETA_URL="http://127.0.0.1:${PORT}/beta/${URL_PATH_SECRET}" \
    BETA_SECRET="$HMAC_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/partial_bad.json" --team "demo-team" --once
  [ "$status" -eq 1 ]
  [ -f "$WORK/requests/broken/keep_broken" ]
  [ ! -e "$WORK/requests/beta/run_beta" ]
  grep -q "target=broken adapter=bearer_webhook result=invalid_secret_env removed=0" "$WORK/state/relay.log"
  grep -q "target=beta adapter=hmac_webhook result=sent http=200" "$WORK/state/relay.log"

  local non_ascii_key="tökén_secret_value"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    ALPHA_URL="http://127.0.0.1:${PORT}/alpha/${URL_PATH_SECRET}" \
    ALPHA_KEY="$non_ascii_key" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --target alpha --dry-run
  [ "$status" -eq 0 ]
  case "$output" in *"alpha:adapter=bearer_webhook,config=invalid_bearer_key"*) ;; *) return 1 ;; esac
  case "$output" in *"$non_ascii_key"*) return 1 ;; esac

  touch "$WORK/requests/alpha/keep_nonascii"
  touch "$WORK/requests/beta/continue_nonascii"
  run env -i HOME="$WORK" PATH=/usr/local/bin:/usr/bin:/bin \
    WAKE_RELAY_REQUESTS_DIR="$WORK/requests" \
    WAKE_RELAY_STATE_DIR="$WORK/state" \
    WAKE_RELAY_ALLOW_LOOPBACK_HTTP=1 \
    WAKE_RELAY_NOW_EPOCH=1800008400 \
    ALPHA_URL="http://127.0.0.1:${PORT}/alpha/${URL_PATH_SECRET}" \
    ALPHA_KEY="$non_ascii_key" \
    BETA_URL="http://127.0.0.1:${PORT}/beta/${URL_PATH_SECRET}" \
    BETA_SECRET="$HMAC_KEY" \
    bash "$SCRIPTS/wake-relay.sh" --config "$WORK/config.json" --team "demo-team" --once
  [ "$status" -eq 1 ]
  [ -f "$WORK/requests/alpha/keep_nonascii" ]
  [ ! -e "$WORK/requests/beta/continue_nonascii" ]
  grep -q "target=alpha adapter=bearer_webhook result=invalid_bearer_key removed=0" "$WORK/state/relay.log"
  if grep -q "$non_ascii_key" "$WORK/state/relay.log"; then return 1; fi
  if grep -q "UnicodeEncodeError" "$WORK/state/relay.log"; then return 1; fi
}
