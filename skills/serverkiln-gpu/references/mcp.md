# MCP connection and tools

Read this reference for first-time setup, host configuration, exact tool fields, or delivery limitations. The server is a local macOS stdio process that reads the running ServerKiln app's monitoring state. It does not start SSH collection, launch GPU workloads, or open a public API.

## Install the skill

Install the **whole** `serverkiln-gpu` directory, including `references/` and `agents/`, through the host's native skill installer or supported skill directory. Keep its directory name and `SKILL.md` frontmatter. For a bundled skill, copy it to the host's skill directory so an app update does not remove the installation.

Typical user-scoped directories are `~/.agents/skills/` for Codex, `~/.claude/skills/` for Claude Code, and `~/.gemini/skills/` or `~/.agents/skills/` for Gemini CLI. Prefer the current host's supported installer when available. Preserve unrelated skills and settings. Use the host's normal automatic skill discovery; the included Codex metadata allows implicit invocation. A host that does not support skills must explicitly load these instructions; automatic discovery cannot be assumed.

## Connect the MCP server

Use the executable path supplied in the app's copied installation prompt. Otherwise locate the installed app, commonly `/Applications/ServerKiln.app/Contents/MacOS/ServerKiln` or `~/Applications/ServerKiln.app/Contents/MacOS/ServerKiln`. A developer may use a built executable from the local checkout. Do not download or execute an unknown binary to satisfy setup.

Register a stdio server named `serverkiln` in the host's MCP configuration. A common JSON configuration is:

```json
{
  "mcpServers": {
    "serverkiln": {
      "command": "/Applications/ServerKiln.app/Contents/MacOS/ServerKiln",
      "args": ["--mcp"]
    }
  }
}
```

For Codex CLI, register the actual executable path with:

```bash
codex mcp add serverkiln -- /Applications/ServerKiln.app/Contents/MacOS/ServerKiln --mcp
```

Keep the configured Mac collector running, reconnect/reload MCP as required by the host, then call `list_servers`. Successful installation is not a successful MCP connection. Report whether tools are available and whether real server data can be read; do not create a workload as an installation test.

If the agent runs on a different computer, it needs an already supported connection to the Mac's MCP host. This stdio implementation is not a remote HTTP service; do not invent a network endpoint or expose the Mac to make setup appear successful.

## Tool contract

| Tool | Arguments and result |
| --- | --- |
| `list_servers` | No arguments. Returns `servers` with `id`, `name`, `target`, `enabled`, `activity`, and `stale`. Resolve duplicates with UUIDs. |
| `get_server` | `server`: UUID, exact display name, or SSH target. Returns `config`, `snapshot`, `activity`, `sampledAt`, `attemptedAt`, optional `error`, and `stale`. `snapshot.fetchedAt` is stabilized for the UI; use `sampledAt` for actual collection freshness. |
| `watch_server` | Required `server`, `condition`: `idle`, `busy`, `offline`, or `online`. Optional `hold_seconds`: 0–3600, default 0; `once`: boolean, default true; `expires_in`: 1–604800 seconds, default 86400. Returns watch `id`, status, expiry, and `delivery`. Watch creation checks current state immediately. |
| `list_watches` | No arguments. Returns this connection's watches and a cursor. Its cursor is not a delivery acknowledgement; do not use it to skip unread events. |
| `unwatch` | `watch_id`: returned watch UUID. Cancels the watch; previously emitted events remain readable. |
| `wait_for_events` | `after_cursor`: integer, initially 0; `timeout_seconds`: 0–30, default 25. Returns `events`, `next_cursor`, `status`, `history_lost`, and optionally `monitor_error`. Pass `next_cursor` after processing the response. Set the host's tool timeout above the chosen wait time. |

Check each GPU in `get_server` for `requiresReset: true`. Its numeric utilization
is a compatibility field and should be ignored. If a GPU requires a reset,
activity is `busy` while another GPU is in use and `degraded` otherwise. Neither
state satisfies an `idle` watch. A degraded server is still online.

For example, a one-shot availability watch:

```json
{
  "server": "<UUID returned by list_servers>",
  "condition": "idle",
  "hold_seconds": 30,
  "once": true,
  "expires_in": 86400
}
```

Events contain `id`, `cursor`, `watchID`, `serverID`, `serverName`, `condition`, `observedAt`, and `message`. Filter by the tracked `watchID` and `serverID`; an unrelated event must not trigger the next workload. Reusing an event cursor replays events, so handle event IDs idempotently.

`once=false` re-arms only after the condition ceases to match. A continuously idle server emits once, not on every sample. New samples must establish a hold; stale data, collection gaps, and collector restarts reset its timing. Notification muting does not disable MCP monitoring.

Each MCP connection retains up to 128 watches and 256 events, in memory only. Disconnect/restart requires recreating subscriptions and resetting the cursor. Sampling can miss brief changes between polls. No tool provides per-GPU subscriptions, GPU reservations, job submission, job ownership, exit codes, or arbitrary HTTP API monitoring. Check the actual job through the existing execution tools.

## Optional Claude Channel

For a Claude Code host that supports and permits custom Channels, explicitly register the server with `args: ["--mcp", "--claude-channel"]` and enable `server:serverkiln` using the host's current Channel setup. The local research-preview loading command documented by Claude Code is:

```bash
claude --dangerously-load-development-channels server:serverkiln
```

This is opt-in setup, not a default MCP requirement. With it, the server declares `experimental.claude/channel` and sends `notifications/claude/channel` for subscribed events to the session that owns this MCP connection. Delivery is not execution acknowledgement. Events remain available through cursor reads.

In ordinary mode, `delivery` is `wait_for_events_required`; in Channel mode it is `claude_channel_and_wait`. Do not infer background wakeup from successful subscription alone. Waiting can involve multiple tool/model rounds, and host limits may stop an unattended workflow.
