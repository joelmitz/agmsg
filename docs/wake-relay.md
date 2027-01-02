# On-demand wake relay (`scripts/wake-relay.sh`)

`scripts/wake-relay.sh` is an **optional, standalone** helper for hosts that want
to wake remote agents on demand by dropping a marker file into a per-target
directory, instead of polling `unread-count.sh`.

It does not modify `install.sh`, delivery hooks, the reference server, or any
agmsg SQLite database or team configuration file.

## Supported adapters

| Adapter | Auth / wire format | Notes |
| --- | --- | --- |
| `bearer_webhook` | `POST` JSON with `Authorization: Bearer <key>` | Sends only `{event, team, target, ts, id}` (no message body). |
| `hmac_webhook` | `POST` JSON with `t=<unix>,v1=<hex HMAC-SHA256>` | Signs `<unix>.<raw_body>`. Header defaults to `X-Webhook-Signature` (`sig_header` overrides). |
| `slack_webhook` | `POST` JSON `{"text":"[agmsg-wake] team=... target=... ts=... id=..."}` | Requires `https://hooks.slack.com/` prefix outside loopback tests. See [Known limitations](#known-limitations) before relying on it. |

## Configuration

Secret values are never stored in the configuration file. The JSON file only
names the environment variables from which runtime secrets are read:

```json
{
  "targets": {
    "worker-a": {
      "adapter": "bearer_webhook",
      "url_env": "WORKER_A_WEBHOOK_URL",
      "secret_env": "WORKER_A_BEARER_KEY",
      "expect_status": 200
    },
    "worker-b": {
      "adapter": "hmac_webhook",
      "url_env": "WORKER_B_WEBHOOK_URL",
      "secret_env": "WORKER_B_HMAC_SECRET",
      "sig_header": "X-Webhook-Signature",
      "expect_status": 200
    },
    "worker-c": {
      "adapter": "slack_webhook",
      "url_env": "WORKER_C_SLACK_WEBHOOK_URL"
    }
  }
}
```

Inject those environment variables at runtime with your secret manager of choice.

## Usage

```sh
# Validate configuration without sending requests
bash scripts/wake-relay.sh --config /path/to/wake-relay.json --team myteam --dry-run

# Sweep <requests_dir>/<target>/ once and dispatch wake triggers
bash scripts/wake-relay.sh --config /path/to/wake-relay.json --team myteam --once

# Process a single target
bash scripts/wake-relay.sh --config /path/to/wake-relay.json --team myteam --target worker-a --once

# Record/notify a supervisor failure without touching request directories
bash scripts/wake-relay.sh --config /path/to/wake-relay.json --team myteam --notify-failed
```

Run it from whatever trigger mechanism your host uses (for example, a systemd
path unit, launchd `WatchPaths`, or an explicit command).

Default directories follow `XDG_STATE_HOME` (`$HOME/.local/state/agmsg-wake-relay/{requests,state}`)
and can be overridden with `WAKE_RELAY_REQUESTS_DIR` and `WAKE_RELAY_STATE_DIR`.

## Optional failure notifications

Set both `WAKE_RELAY_NOTIFY_FROM` and `WAKE_RELAY_NOTIFY_TO` to send failure
notices through `scripts/send.sh` (override the path with
`WAKE_RELAY_NOTIFY_SEND_BIN`). When unset, failures are written to
`<state_dir>/relay.log` only.

## Known limitations

- **Discarded triggers during cooldown or hourly cap**: Requests arriving while
  a target is in cooldown (`WAKE_RELAY_COOLDOWN_SEC`, default `300`) or has
  reached its hourly limit (`WAKE_RELAY_MAX_PER_HOUR`, default `10`) are removed
  and **discarded**; they are **not** queued or replayed later.
- **Keep a periodic inbox check**: Because wake triggers can be dropped by
  cooldown, rate limits, network errors, timeouts, or upstream outages (no
  automatic retries are performed), keep a periodic inbox check running as a
  fallback.
- **Status-only acceptance**: HTTP acceptance is decided solely from the status
  code (response bodies are not read). Configure `expect_status` (for example
  `200`) when an endpoint treats only a specific 2xx code as accepted.
- **Safe sweeping**: Directories are opened with `O_DIRECTORY | O_NOFOLLOW` and
  swept via `dir_fd`. Subdirectories are never deleted recursively; non-empty
  directories are skipped and logged.
- **Invalid configuration preserves triggers**: If a target's URL or required
  secret environment variable is invalid or missing, its trigger entries are
  left untouched while other targets continue to be processed.
- **No sensitive logging**: Trigger filenames, trigger contents, URLs, tokens,
  HMAC keys, signatures, and message bodies are never logged or sent in
  notifications.
- **Slack Incoming Webhook delivery does not guarantee agent wakeup**: A
  successful Slack post (HTTP 2xx) only confirms that Slack accepted the
  message; it does not mean the receiving agent actually woke up. Incoming
  Webhook messages are delivered as Bot posts, and some agents or event-driven
  integrations do not trigger on Bot posts. Before relying on `slack_webhook`,
  verify end-to-end with a real test that the target agent actually wakes up.
