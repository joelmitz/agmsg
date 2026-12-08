# contrib/muse-seat — a Muse seat's custom agmsg wiring (pre-1.10)

How one Muse seat (a hosted Muse VM) was wired into an agmsg team before
upstream gained a `muse` agent type (1.10 / rc line). The seat borrowed the
`claude-code` type; everything Muse-specific lived outside the agmsg tree,
in the Muse runtime's own hook system. Kept here as a record and a
starting point for similar hosted seats.

## Pieces

| File | Role |
| --- | --- |
| `ensure-agmsg.sh` | Keeper: checks the SSH tunnel to the sync server and the remote-sync engine, and repairs both (restart tunnel / `remote.sh sync start`). Idempotent; `--check-only` reports without repairing. |
| `agmsg-health.sh` | Muse runtime hook script, polled every 30 s. Runs the keeper, then checks the inbox. New mail wakes the agent **with the message body** (up to 12,000 chars, `truncated` flag beyond that); a connection that stays unhealthy after self-repair also wakes the agent. Otherwise silent. |
| `agmsg-health.json` | The hook definition: 30 s polling, delivery to a dedicated side chat, and the relay prompt (forward new mail verbatim; never start review work unprompted; never send agmsg mail from the notification path). |

## How the seat connects

- The sync server runs on a separate host, listening on localhost only.
  A dedicated SSH key (server-side `restrict,port-forwarding,permitopen`
  limited to the server port) holds a local forward; reachability is the
  only authentication, matching the fleet's plain profile.
- The remote-sync engine keeps the local team store in step through the
  tunnel. End-to-end latency of a notification is roughly the sync cycle
  plus the 30 s hook poll (an estimated worst case of ~35 s).

## Placeholders

Environment-specific values are placeholders in the templates:
`<TEAM>`, `<AGENT>`, `<SSH_USER>`, `<SERVER_IP>`, `<TUNNEL_KEY>`
(key file name under `~/.ssh`), `<LOCAL_PORT>`, `<REMOTE_PORT>`,
`<WORKSPACE>` (where `ensure-agmsg.sh` lives, relative to `$HOME`),
and `<CHAT_ID>` (the delivery side chat). The keeper accepts the server host key on first connection (`accept-new`); verifying and pinning the host key beforehand is preferable. No credentials or tokens are
involved beyond the SSH key itself, which is never committed.

## Notes

- The inbox check uses `inbox.sh --quiet`, which **marks messages read**.
  That is deliberate here (the wake delivers the body, so the seat has
  already "seen" the mail), but it means the notification path and an
  interactive inbox check can race; checking by hand should use
  `history.sh` instead.
- Upstream 1.10 adds a real `muse` type and a `muse-hook.sh` wake hook
  (unread-count based, no body forwarding, no read-marking). Seats that
  adopt it can retire the wake half of this wiring and keep only the
  keeper (health + self-repair) from `ensure-agmsg.sh`.
