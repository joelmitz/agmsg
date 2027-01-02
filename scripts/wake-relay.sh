#!/usr/bin/env bash
# wake-relay.sh — optional, standalone on-demand wake trigger relay for remote agents.
#
# Watches per-target request directories (<requests_dir>/<target>/) and, when any
# trigger entry is present, safely removes the entries and sends a single minimal
# wake trigger via one of three adapters:
#   - bearer_webhook: HTTP POST JSON with Authorization: Bearer <key>
#   - hmac_webhook:   HTTP POST JSON with Stripe-style t=<unix>,v1=<hex HMAC-SHA256>
#   - slack_webhook:  HTTP POST Slack Incoming Webhook with a short wake marker
#
# Design & safety:
#   - Optional standalone tool: does not touch agmsg SQLite databases, team configs,
#     install.sh, delivery hooks, or the server.
#   - Trigger filenames and contents are never read, executed, logged, or sent.
#   - Request and state directories are opened with O_DIRECTORY | O_NOFOLLOW and
#     operated via dir_fd; symlinks and regular files are unlinked, subdirectories
#     are removed only with rmdir (no recursive deletion).
#   - Target configuration (JSON) names environment variables (url_env, secret_env),
#     never secret values themselves.
#   - URLs, keys, secrets, HMAC signatures, and message bodies never appear in logs,
#     stdout, stderr, or failure notifications.
#   - Production mode requires https:// (and https://hooks.slack.com/ for
#     slack_webhook) and refuses 3xx redirects.
#   - Per-target cooldown, per-target hourly cap, and non-blocking flock guard
#     against storms. Requests arriving during cooldown or after hitting the hourly
#     cap are discarded and NOT replayed later; keep a periodic inbox check as a
#     fallback.
#   - HTTP acceptance is decided from the status code alone (response body is not
#     read, preventing false timeouts on delayed bodies).
#   - 429, 5xx, redirects, and timeouts are never retried automatically.
#
# Usage:
#   wake-relay.sh [--config <path>] [--team <team>] [--once] [--dry-run] [--target <name>]
#   wake-relay.sh [--config <path>] [--team <team>] --notify-failed
#
# Environment variables:
#   WAKE_RELAY_CONFIG                 Path to JSON target configuration file
#   WAKE_RELAY_TEAM                   Team identifier included in minimal wake payloads
#   WAKE_RELAY_REQUESTS_DIR           Base dir containing <target>/ subdirs
#                                     (default: ${XDG_STATE_HOME:-$HOME/.local/state}/agmsg-wake-relay/requests)
#   WAKE_RELAY_STATE_DIR              State and log directory
#                                     (default: ${XDG_STATE_HOME:-$HOME/.local/state}/agmsg-wake-relay/state)
#   WAKE_RELAY_COOLDOWN_SEC           Per-target cooldown seconds (default: 300)
#   WAKE_RELAY_MAX_PER_HOUR           Per-target max attempts per hour (default: 10)
#   WAKE_RELAY_HTTP_TIMEOUT_SEC       HTTP request timeout seconds (default: 15)
#   WAKE_RELAY_ALERT_COOLDOWN_SEC     Throttle seconds for repeated failure alerts (default: 3600)
#   WAKE_RELAY_MAX_SCAN               Max entries scanned per sweep (default: 1000)
#   WAKE_RELAY_NOTIFY_SEND_BIN        Path to send.sh for optional failure alerts (default: <script_dir>/send.sh)
#   WAKE_RELAY_NOTIFY_FROM            Sender seat for optional failure alerts (both FROM and TO required)
#   WAKE_RELAY_NOTIFY_TO              Recipient seat for optional failure alerts
#   WAKE_RELAY_ALLOW_LOOPBACK_HTTP    Set to 1 to allow http:// on loopback hosts (testing only)
#   WAKE_RELAY_NOW_EPOCH              Override current UNIX epoch seconds (testing only)

if [[ $- == *x* ]]; then
  printf '%s\n' 'wake-relay: refusing to run with xtrace enabled.' >&2
  exit 78
fi
set -euo pipefail
umask 077
ulimit -c 0

mode="run"
dry_run="0"
config_path="${WAKE_RELAY_CONFIG:-}"
team_name="${WAKE_RELAY_TEAM:-}"
only_target=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --once)
      shift
      ;;
    --dry-run)
      dry_run="1"
      shift
      ;;
    --notify-failed)
      mode="notify-failed"
      shift
      ;;
    --config)
      if [[ $# -lt 2 ]]; then
        printf '%s\n' 'wake-relay: --config requires a path.' >&2
        exit 2
      fi
      config_path="$2"
      shift 2
      ;;
    --team)
      if [[ $# -lt 2 ]]; then
        printf '%s\n' 'wake-relay: --team requires a team name.' >&2
        exit 2
      fi
      team_name="$2"
      shift 2
      ;;
    --target)
      if [[ $# -lt 2 ]]; then
        printf '%s\n' 'wake-relay: --target requires a target name.' >&2
        exit 2
      fi
      only_target="$2"
      shift 2
      ;;
    *)
      printf '%s\n' 'wake-relay: usage: wake-relay.sh [--config <path>] [--team <team>] [--once] [--dry-run] [--target <name>] | --notify-failed' >&2
      exit 2
      ;;
  esac
done

if [[ $mode == notify-failed && ( $dry_run == 1 || -n $only_target ) ]]; then
  printf '%s\n' 'wake-relay: --notify-failed cannot be combined with --dry-run or --target.' >&2
  exit 2
fi

script_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
default_send_bin="$script_dir/send.sh"

export WAKE_RELAY_MODE="$mode"
export WAKE_RELAY_DRY_RUN="$dry_run"
export WAKE_RELAY_CONFIG="$config_path"
export WAKE_RELAY_TEAM="$team_name"
export WAKE_RELAY_ONLY_TARGET="$only_target"
export WAKE_RELAY_DEFAULT_SEND_BIN="$default_send_bin"

exec /usr/bin/python3 -I - <<'PY'
import errno
import fcntl
import hashlib
import hmac
import ipaddress
import json
import os
import re
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timezone

SUPPORTED_ADAPTERS = ("bearer_webhook", "hmac_webhook", "slack_webhook")
SLACK_WEBHOOK_PREFIX = "https://hooks.slack.com/"
SAFE_NAME_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$")
ENV_NAME_RE = re.compile(r"^[A-Z_][A-Z0-9_]{0,127}$")
HEADER_NAME_RE = re.compile(r"^[A-Za-z][A-Za-z0-9-]{0,63}$")


class NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Never follow 3xx redirects so credentials and wake payloads cannot leak."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def fail_config(message: str) -> None:
    sys.stderr.write(f"wake-relay: {message}\n")
    raise SystemExit(78)


def env_int(name: str, default: int, minimum: int = 0) -> int:
    raw = os.environ.get(name, "")
    if raw == "":
        return default
    if not re.fullmatch(r"\d+", raw):
        fail_config(f"{name} must be an integer.")
    val = int(raw)
    if val < minimum:
        fail_config(f"{name} must be >= {minimum}.")
    return val


def load_targets_config(config_path: str) -> dict[str, dict]:
    if not config_path:
        fail_config("--config or WAKE_RELAY_CONFIG is required.")
    try:
        fd = os.open(config_path, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        fail_config("cannot open config file.")
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            fail_config("config path must be a regular file.")
        if st.st_size > 262144:
            fail_config("config file is too large.")
        raw = os.read(fd, 262145).decode("utf-8", errors="strict")
    except (OSError, UnicodeDecodeError):
        fail_config("cannot read config file.")
    finally:
        os.close(fd)

    try:
        doc = json.loads(raw)
    except ValueError:
        fail_config("config file must be valid JSON.")
    if not isinstance(doc, dict) or not isinstance(doc.get("targets"), dict) or not doc["targets"]:
        fail_config("config JSON must contain a non-empty 'targets' object.")

    targets: dict[str, dict] = {}
    for name, spec in doc["targets"].items():
        if not isinstance(name, str) or not SAFE_NAME_RE.fullmatch(name):
            fail_config("invalid target name in config.")
        if not isinstance(spec, dict):
            targets[name] = {
                "adapter": "unknown",
                "url_env": "",
                "secret_env": None,
                "sig_header": "X-Webhook-Signature",
                "expect_status": None,
                "config_error": "invalid_spec",
            }
            continue
        adapter = spec.get("adapter")
        url_env = spec.get("url_env")
        secret_env = spec.get("secret_env")
        sig_header = spec.get("sig_header", "X-Webhook-Signature")
        expect_status = spec.get("expect_status")
        cfg_err: str | None = None
        if adapter not in SUPPORTED_ADAPTERS:
            adapter = "unknown"
            cfg_err = "unsupported_adapter"
        elif not isinstance(url_env, str) or not ENV_NAME_RE.fullmatch(url_env):
            cfg_err = "invalid_url_env"
        elif adapter in ("bearer_webhook", "hmac_webhook") and (
            not isinstance(secret_env, str) or not ENV_NAME_RE.fullmatch(secret_env)
        ):
            cfg_err = "invalid_secret_env"
        elif adapter == "slack_webhook" and secret_env is not None:
            cfg_err = "unexpected_secret_env"
        elif not isinstance(sig_header, str) or not HEADER_NAME_RE.fullmatch(sig_header):
            cfg_err = "invalid_sig_header"
        elif expect_status is not None and (
            not isinstance(expect_status, int)
            or isinstance(expect_status, bool)
            or not (200 <= expect_status <= 299)
        ):
            cfg_err = "invalid_expect_status"
        targets[name] = {
            "adapter": adapter,
            "url_env": url_env if isinstance(url_env, str) else "",
            "secret_env": secret_env if isinstance(secret_env, str) else None,
            "sig_header": sig_header if isinstance(sig_header, str) else "X-Webhook-Signature",
            "expect_status": expect_status if isinstance(expect_status, int) and not isinstance(expect_status, bool) else None,
            "config_error": cfg_err,
        }
    return targets


def load_config() -> dict:
    home = os.environ.get("HOME", "")
    if not home:
        fail_config("HOME is not set.")

    team = os.environ.get("WAKE_RELAY_TEAM", "")
    if not team or not SAFE_NAME_RE.fullmatch(team):
        fail_config("--team or WAKE_RELAY_TEAM is required and must be a valid name.")

    now_override = os.environ.get("WAKE_RELAY_NOW_EPOCH", "")
    if now_override != "" and not re.fullmatch(r"\d+", now_override):
        fail_config("WAKE_RELAY_NOW_EPOCH must be a non-negative integer.")

    all_targets = load_targets_config(os.environ.get("WAKE_RELAY_CONFIG", ""))
    only_target = os.environ.get("WAKE_RELAY_ONLY_TARGET", "")
    if only_target:
        if only_target not in all_targets:
            fail_config(f"--target '{only_target}' is not defined in config.")
        selected_names = [only_target]
    else:
        selected_names = list(all_targets.keys())

    notify_from = os.environ.get("WAKE_RELAY_NOTIFY_FROM", "")
    notify_to = os.environ.get("WAKE_RELAY_NOTIFY_TO", "")
    if (notify_from and not notify_to) or (notify_to and not notify_from):
        fail_config("WAKE_RELAY_NOTIFY_FROM and WAKE_RELAY_NOTIFY_TO must be set together.")
    if notify_from and (not SAFE_NAME_RE.fullmatch(notify_from) or not SAFE_NAME_RE.fullmatch(notify_to)):
        fail_config("WAKE_RELAY_NOTIFY_FROM or WAKE_RELAY_NOTIFY_TO is invalid.")

    xdg_state = os.environ.get("XDG_STATE_HOME", "") or os.path.join(home, ".local", "state")
    default_base = os.path.join(xdg_state, "agmsg-wake-relay")

    return {
        "home": home,
        "mode": os.environ.get("WAKE_RELAY_MODE", "run"),
        "dry_run": os.environ.get("WAKE_RELAY_DRY_RUN", "0") == "1",
        "team": team,
        "all_targets": all_targets,
        "selected_names": selected_names,
        "requests_dir": os.environ.get("WAKE_RELAY_REQUESTS_DIR", "") or os.path.join(default_base, "requests"),
        "state_dir": os.environ.get("WAKE_RELAY_STATE_DIR", "") or os.path.join(default_base, "state"),
        "cooldown_sec": env_int("WAKE_RELAY_COOLDOWN_SEC", 300, 0),
        "max_per_hour": env_int("WAKE_RELAY_MAX_PER_HOUR", 10, 1),
        "http_timeout_sec": env_int("WAKE_RELAY_HTTP_TIMEOUT_SEC", 15, 1),
        "alert_cooldown_sec": env_int("WAKE_RELAY_ALERT_COOLDOWN_SEC", 3600, 0),
        "max_scan": env_int("WAKE_RELAY_MAX_SCAN", 1000, 1),
        "notify_send_bin": os.environ.get("WAKE_RELAY_NOTIFY_SEND_BIN", "") or os.environ["WAKE_RELAY_DEFAULT_SEND_BIN"],
        "notify_from": notify_from,
        "notify_to": notify_to,
        "allow_loopback_http": os.environ.get("WAKE_RELAY_ALLOW_LOOPBACK_HTTP", "0") == "1",
        "now_override": int(now_override) if now_override != "" else None,
    }


def now_epoch(cfg: dict) -> int:
    if cfg["now_override"] is not None:
        return cfg["now_override"]
    return int(time.time())


def format_utc(cfg: dict) -> str:
    dt = datetime.fromtimestamp(now_epoch(cfg), tz=timezone.utc)
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def ensure_state_dir(state_dir: str) -> int:
    os.makedirs(state_dir, mode=0o700, exist_ok=True)
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    try:
        dfd = os.open(state_dir, flags)
    except OSError:
        fail_config("cannot open state directory.")
    st = os.fstat(dfd)
    if st.st_uid != os.getuid():
        os.close(dfd)
        fail_config("state directory owner mismatch.")
    os.fchmod(dfd, 0o700)
    return dfd


def open_target_requests_dir(base_dir: str, target: str) -> int | None:
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    try:
        base_dfd = os.open(base_dir, flags)
    except FileNotFoundError:
        return None
    except OSError:
        fail_config("cannot open requests base directory.")
    try:
        base_st = os.fstat(base_dfd)
        if base_st.st_uid != os.getuid():
            fail_config("requests base directory owner mismatch.")
        try:
            tgt_dfd = os.open(target, flags, dir_fd=base_dfd)
        except FileNotFoundError:
            return None
        except OSError:
            fail_config(f"cannot open requests directory for target '{target}'.")
        tgt_st = os.fstat(tgt_dfd)
        if tgt_st.st_uid != os.getuid():
            os.close(tgt_dfd)
            fail_config(f"requests directory owner mismatch for target '{target}'.")
        return tgt_dfd
    finally:
        os.close(base_dfd)


def open_state_file_write(state_dfd: int, name: str, append: bool = False) -> int:
    flags = os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW
    flags |= os.O_APPEND if append else os.O_TRUNC
    return os.open(name, flags, 0o600, dir_fd=state_dfd)


def atomic_write_state(state_dfd: int, name: str, content: str) -> None:
    tmp_name = f".{name}.{os.getpid()}.tmp"
    fd = os.open(
        tmp_name,
        os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW,
        0o600,
        dir_fd=state_dfd,
    )
    try:
        os.write(fd, content.encode("utf-8"))
        os.fsync(fd)
    finally:
        os.close(fd)
    os.replace(tmp_name, name, src_dir_fd=state_dfd, dst_dir_fd=state_dfd)


def read_state_text(state_dfd: int, name: str) -> str:
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=state_dfd)
    except OSError:
        return ""
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return ""
        chunks = []
        total = 0
        while total < 65536:
            data = os.read(fd, 4096)
            if not data:
                break
            chunks.append(data)
            total += len(data)
        return b"".join(chunks).decode("utf-8", errors="ignore")
    finally:
        os.close(fd)


def append_log(cfg: dict, state_dfd: int, message: str) -> None:
    line = f"{format_utc(cfg)} {message}\n"
    fd = open_state_file_write(state_dfd, "relay.log", append=True)
    try:
        os.write(fd, line.encode("utf-8"))
    finally:
        os.close(fd)


def load_json_dict(state_dfd: int, name: str) -> dict:
    raw = read_state_text(state_dfd, name)
    if not raw:
        return {}
    try:
        data = json.loads(raw)
    except ValueError:
        return {}
    return data if isinstance(data, dict) else {}


def save_json_dict(state_dfd: int, name: str, data: dict) -> None:
    atomic_write_state(state_dfd, name, json.dumps(data, sort_keys=True) + "\n")


def load_history(state_dfd: int, target: str, current_ts: int) -> list[tuple[str, int]]:
    raw = read_state_text(state_dfd, f"history-{target}")
    kept: list[tuple[str, int]] = []
    cutoff = current_ts - 3600
    for line in raw.splitlines():
        token = line.strip()
        match = re.fullmatch(r"(\d+)(?::\d+:\d+)?", token)
        if not match:
            continue
        ep = int(match.group(1))
        if ep >= cutoff:
            kept.append((token, ep))
    return kept


def save_history(state_dfd: int, target: str, entries: list[tuple[str, int]]) -> None:
    atomic_write_state(state_dfd, f"history-{target}", "".join(f"{token}\n" for token, _ep in entries))


def load_last_epoch(state_dfd: int, target: str) -> int | None:
    raw = read_state_text(state_dfd, f"last-{target}").strip()
    if re.fullmatch(r"\d+", raw):
        return int(raw)
    return None


def save_last_epoch(state_dfd: int, target: str, epoch: int) -> None:
    atomic_write_state(state_dfd, f"last-{target}", f"{epoch}\n")


def notify(
    cfg: dict,
    state_dfd: int,
    summary_line: str,
    throttle_key: str | None = None,
) -> None:
    if not cfg["notify_from"] or not cfg["notify_to"]:
        return

    current_ts = now_epoch(cfg)
    if throttle_key is not None:
        alerts = load_json_dict(state_dfd, "alerts.json")
        last_ts = alerts.get(throttle_key)
        if isinstance(last_ts, int) and 0 <= current_ts - last_ts < cfg["alert_cooldown_sec"]:
            return
        alerts[throttle_key] = current_ts
        save_json_dict(state_dfd, "alerts.json", alerts)

    send_bin = cfg["notify_send_bin"]
    if not send_bin or not os.path.isfile(send_bin):
        append_log(cfg, state_dfd, "notify=skipped reason=send_missing")
        return

    body = "\n".join(
        [
            "wake-relay automated notice (contains no message body, secrets, or URLs)",
            summary_line,
            f"time: {format_utc(cfg)}",
        ]
    )
    env = {
        "HOME": cfg["home"],
        "PATH": "/usr/local/bin:/usr/bin:/bin",
        "AGMSG_SELF_NAME": "off",
    }
    try:
        proc = subprocess.run(
            ["/usr/bin/bash", send_bin, cfg["team"], cfg["notify_from"], cfg["notify_to"], "--body", "-", "--force"],
            input=body,
            capture_output=True,
            text=True,
            timeout=30,
            env=env,
            check=False,
        )
        if proc.returncode == 0:
            append_log(cfg, state_dfd, "notify=ok")
        else:
            append_log(cfg, state_dfd, f"notify=failed rc={proc.returncode}")
    except subprocess.TimeoutExpired:
        append_log(cfg, state_dfd, "notify=timeout")
    except OSError:
        append_log(cfg, state_dfd, "notify=error")


def has_pending_request(req_dfd: int) -> bool:
    with os.scandir(req_dfd) as it:
        return next(it, None) is not None


def clear_requests(req_dfd: int, max_scan: int) -> tuple[int, int, bool]:
    removed = 0
    unremovable = 0
    truncated = False
    scanned = 0

    with os.scandir(req_dfd) as it:
        for entry in it:
            if scanned >= max_scan:
                truncated = True
                break
            scanned += 1
            try:
                is_dir = entry.is_dir(follow_symlinks=False)
            except OSError:
                unremovable += 1
                continue
            if is_dir:
                try:
                    os.rmdir(entry.name, dir_fd=req_dfd)
                    removed += 1
                except OSError:
                    unremovable += 1
            else:
                try:
                    os.unlink(entry.name, dir_fd=req_dfd)
                    removed += 1
                except OSError as exc:
                    if exc.errno == errno.ENOENT:
                        continue
                    if exc.errno == errno.EISDIR:
                        try:
                            os.rmdir(entry.name, dir_fd=req_dfd)
                            removed += 1
                        except OSError:
                            unremovable += 1
                    else:
                        unremovable += 1
    return removed, unremovable, truncated


def is_loopback_host(hostname: str | None) -> bool:
    if not hostname:
        return False
    if hostname == "localhost":
        return True
    try:
        return ipaddress.ip_address(hostname).is_loopback
    except ValueError:
        return False


def validate_url(url: str, *, allow_loopback_http: bool, require_slack_prefix: bool = False) -> str | None:
    if not url or any(ch.isspace() for ch in url):
        return "invalid_url"
    try:
        parsed = urllib.parse.urlsplit(url)
        hostname = parsed.hostname
        _port = parsed.port
    except ValueError:
        return "invalid_url"
    if parsed.username or parsed.password:
        return "invalid_url"
    if not hostname:
        return "invalid_url"
    if parsed.scheme == "https":
        if require_slack_prefix and not url.startswith(SLACK_WEBHOOK_PREFIX):
            return "invalid_slack_host"
        return None
    if parsed.scheme == "http" and allow_loopback_http and is_loopback_host(hostname):
        return None
    return "disallowed_scheme"


def target_config_error(cfg: dict, target: str) -> tuple[str, str | None]:
    spec = cfg["all_targets"][target]
    adapter = spec["adapter"]
    if spec.get("config_error") is not None:
        return adapter, spec["config_error"]
    url = os.environ.get(spec["url_env"], "")
    err = validate_url(
        url,
        allow_loopback_http=cfg["allow_loopback_http"],
        require_slack_prefix=(adapter == "slack_webhook"),
    )
    if err is not None:
        return adapter, err
    if adapter == "bearer_webhook":
        key = os.environ.get(spec["secret_env"], "")
        if not key:
            return adapter, "missing_bearer_key"
        # Require printable ASCII so HTTP header encoding never raises UnicodeEncodeError.
        if not re.fullmatch(r"[\x21-\x7e]+", key):
            return adapter, "invalid_bearer_key"
    elif adapter == "hmac_webhook":
        secret = os.environ.get(spec["secret_env"], "")
        if not secret or "\n" in secret or "\r" in secret:
            return adapter, "missing_secret"
    return adapter, None


def post_json(
    url: str,
    body_bytes: bytes,
    headers: dict[str, str],
    timeout_sec: int,
    *,
    expect_status: int | None = None,
) -> tuple[str, int | None]:
    opener = urllib.request.build_opener(NoRedirectHandler())
    req = urllib.request.Request(url, data=body_bytes, headers=headers, method="POST")
    try:
        with opener.open(req, timeout=timeout_sec) as resp:
            status = getattr(resp, "status", None) or resp.getcode()
            # Decide acceptance from the status line alone; do not wait for body bytes.
            if expect_status is not None:
                if status == expect_status:
                    return "sent", status
                return f"http_{status}", status
            if 200 <= status < 300:
                return "sent", status
            return f"http_{status}", status
    except urllib.error.HTTPError as exc:
        code = exc.code
        if 300 <= code < 400:
            return f"redirect_blocked_{code}", code
        if code == 429:
            return "http_429", code
        return f"http_{code}", code
    except (TimeoutError, urllib.error.URLError) as exc:
        reason = getattr(exc, "reason", None)
        if isinstance(exc, TimeoutError) or isinstance(reason, TimeoutError):
            return "timeout", None
        return "network_error", None
    except (UnicodeEncodeError, ValueError):
        return "invalid_request", None
    except OSError:
        return "network_error", None


def compute_hmac_signature(secret: str, ts_epoch: int, body_bytes: bytes) -> str:
    payload = f"{ts_epoch}.".encode("ascii") + body_bytes
    digest = hmac.new(secret.encode("utf-8"), payload, hashlib.sha256).hexdigest()
    return f"t={ts_epoch},v1={digest}"


def dispatch_target(cfg: dict, target: str) -> tuple[str, str, int | None]:
    spec = cfg["all_targets"][target]
    adapter = spec["adapter"]
    url = os.environ.get(spec["url_env"], "")
    ts_iso = format_utc(cfg)
    event_id = uuid.uuid4().hex[:16]

    if adapter == "slack_webhook":
        text = f"[agmsg-wake] team={cfg['team']} target={target} ts={ts_iso} id={event_id}"
        body_bytes = json.dumps({"text": text}, separators=(",", ":"), ensure_ascii=True).encode("utf-8")
        headers = {
            "Content-Type": "application/json",
            "User-Agent": "agmsg-wake-relay/0.1",
        }
        res, code = post_json(
            url,
            body_bytes,
            headers,
            cfg["http_timeout_sec"],
            expect_status=spec["expect_status"],
        )
        return adapter, res, code

    payload_obj = {
        "event": "agmsg_wake",
        "team": cfg["team"],
        "target": target,
        "ts": ts_iso,
        "id": event_id,
    }
    body_bytes = json.dumps(payload_obj, separators=(",", ":"), ensure_ascii=True).encode("utf-8")
    headers = {
        "Content-Type": "application/json",
        "User-Agent": "agmsg-wake-relay/0.1",
    }
    if adapter == "bearer_webhook":
        key = os.environ.get(spec["secret_env"], "")
        headers["Authorization"] = f"Bearer {key}"
    elif adapter == "hmac_webhook":
        secret = os.environ.get(spec["secret_env"], "")
        headers[spec["sig_header"]] = compute_hmac_signature(secret, now_epoch(cfg), body_bytes)
    else:
        return adapter, "unsupported_adapter", None

    res, code = post_json(
        url,
        body_bytes,
        headers,
        cfg["http_timeout_sec"],
        expect_status=spec["expect_status"],
    )
    return adapter, res, code


def process_target(cfg: dict, state_dfd: int, target: str) -> int:
    req_dfd = open_target_requests_dir(cfg["requests_dir"], target)
    if req_dfd is None:
        return 0
    try:
        if not has_pending_request(req_dfd):
            return 0
        # Validate before clearing entries so a misconfigured target never drops requests.
        adapter, cfg_err = target_config_error(cfg, target)
        if cfg_err is not None:
            append_log(cfg, state_dfd, f"target={target} adapter={adapter} result={cfg_err} removed=0")
            notify(
                cfg,
                state_dfd,
                f"target={target} adapter={adapter} skipped due to invalid configuration (result={cfg_err})",
                throttle_key=f"config:{target}:{cfg_err}",
            )
            return 1
        removed, unremovable, truncated = clear_requests(req_dfd, cfg["max_scan"])
    finally:
        os.close(req_dfd)

    if unremovable > 0:
        append_log(cfg, state_dfd, f"target={target} sweep=unremovable count={unremovable}")
        notify(
            cfg,
            state_dfd,
            f"target={target} skipped {unremovable} unremovable entry/entries (no recursive delete)",
            throttle_key=f"unremovable:{target}",
        )
    if truncated:
        append_log(cfg, state_dfd, f"target={target} sweep=truncated limit={cfg['max_scan']}")
        notify(
            cfg,
            state_dfd,
            f"target={target} stopped scanning at limit={cfg['max_scan']}",
            throttle_key=f"truncated:{target}",
        )
    if removed == 0:
        return 0

    current_ts = now_epoch(cfg)
    last_epoch = load_last_epoch(state_dfd, target)
    if last_epoch is not None:
        elapsed = current_ts - last_epoch
        if elapsed < 0:
            append_log(cfg, state_dfd, f"target={target} result=future_clock removed={removed}")
            notify(
                cfg,
                state_dfd,
                f"target={target} skipped because recorded timestamp is in the future",
                throttle_key=f"future_clock:{target}",
            )
            return 0
        if elapsed < cfg["cooldown_sec"]:
            remain = cfg["cooldown_sec"] - elapsed
            append_log(cfg, state_dfd, f"target={target} result=cooldown remain={remain} removed={removed}")
            return 0

    history = load_history(state_dfd, target, current_ts)
    if len(history) >= cfg["max_per_hour"]:
        save_history(state_dfd, target, history)
        append_log(
            cfg,
            state_dfd,
            f"target={target} result=rate_limited removed={removed} count_1h={len(history)} limit_1h={cfg['max_per_hour']}",
        )
        notify(
            cfg,
            state_dfd,
            f"target={target} reached hourly limit ({cfg['max_per_hour']}/h); request discarded",
            throttle_key=f"rate_limited:{target}",
        )
        return 0

    reserve_token = f"{current_ts}:{os.getpid()}:{time.time_ns()}"
    history.append((reserve_token, current_ts))
    save_history(state_dfd, target, history)
    save_last_epoch(state_dfd, target, current_ts)

    adapter, result, http_code = dispatch_target(cfg, target)
    code_part = f" http={http_code}" if http_code is not None else ""
    append_log(cfg, state_dfd, f"target={target} adapter={adapter} result={result}{code_part} removed={removed}")
    if result == "sent":
        return 0

    notify(
        cfg,
        state_dfd,
        f"target={target} adapter={adapter} failed (result={result}{code_part}; no auto-retry)",
        throttle_key=f"fail:{target}:{result}",
    )
    return 1


def notify_unit_failed(cfg: dict, state_dfd: int) -> int:
    raw_reason = os.environ.get("WAKE_RELAY_FAILED_REASON", "")
    reason = raw_reason if re.fullmatch(r"[a-z0-9_=-]{1,32}", raw_reason) else "unit_failed"
    append_log(cfg, state_dfd, f"result=supervisor_failed reason={reason}")
    notify(
        cfg,
        state_dfd,
        f"wake-relay supervisor reported failure (reason={reason})",
        throttle_key="supervisor_failed",
    )
    return 0


def run_dry_run(cfg: dict) -> int:
    items = []
    for target in cfg["selected_names"]:
        adapter, err = target_config_error(cfg, target)
        ok = err is None
        status = "ok" if ok else err
        items.append(f"{target}:adapter={adapter},config={status}")
    print(f"wake-relay: dry-run team={cfg['team']} targets={';'.join(items)}")
    return 0


def main() -> int:
    cfg = load_config()
    if cfg["dry_run"]:
        return run_dry_run(cfg)

    state_dfd = ensure_state_dir(cfg["state_dir"])
    try:
        if cfg["mode"] == "notify-failed":
            return notify_unit_failed(cfg, state_dfd)

        lock_fd = os.open(
            "lock",
            os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW,
            0o600,
            dir_fd=state_dfd,
        )
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            os.close(lock_fd)
            return 0

        try:
            exit_code = 0
            for target in cfg["selected_names"]:
                rc = process_target(cfg, state_dfd, target)
                if rc != 0:
                    exit_code = rc
            return exit_code
        finally:
            os.close(lock_fd)
    finally:
        os.close(state_dfd)


if __name__ == "__main__":
    raise SystemExit(main())
PY
