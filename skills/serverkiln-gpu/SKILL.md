---
name: serverkiln-gpu
description: Run GPU training, inference, fine-tuning, evaluation, benchmarks, and experiment queues with ServerKiln monitoring. Use when starting GPU work, waiting for a GPU server, or continuing authorized work after a workload finishes, including when the user did not explicitly ask to subscribe.
---

# ServerKiln GPU Workflow

Keep the user's GPU work moving in the existing conversation: launch the authorized workload, monitor the right server, verify what actually happened, and continue the next authorized step promptly. Use this workflow for applicable GPU tasks without requiring the user to ask for a subscription separately.

## Connect once

Discover the connected ServerKiln MCP tools. Their names may have a host-specific prefix: `list_servers`, `get_server`, `watch_server`, `wait_for_events`, `list_watches`, and `unwatch`.

If they are unavailable, read [MCP connection and tool reference](references/mcp.md) to register the local stdio server and verify `list_servers`. Installing this skill alone does not install the application, register MCP, or grant execution permissions. Use the executable supplied by the app's installation prompt when present. Keep the collector app running on the Mac that hosts MCP. If setup fails, report the concrete problem and use the existing job-completion mechanism when possible; do not claim a subscription is active or block otherwise authorized work merely to install monitoring.

## Prepare and launch

1. Use `list_servers` to resolve the user's server and pin its UUID. Use `get_server` to inspect freshness, GPUs, and existing workloads. Keep the requested server and physical GPU selection. Resolve ambiguous names instead of choosing a different machine.
2. Follow the project's instructions for queueing, allocation, environments, storage, and cost limits. Monitoring is not a GPU reservation. Preserve the scheduler's device environment; do not select an apparently idle GPU by overwriting it or bypassing the queue.
3. If resources are busy, submit through the required scheduler when that is the intended workflow. For work without a scheduler, subscribe to the permitted server's availability and re-check before launch. The current MCP only detects whole-server GPU busy/idle states; it cannot reserve a GPU or express per-GPU availability.
4. Launch the authorized training, inference, evaluation, or benchmark using the existing execution tools, not MCP. Retain the job/queue ID, server UUID, expected process identity, start time, output/log locations, and next authorized step in the conversation. Arrange an authoritative completion signal, such as scheduler exit status or a job-specific exit-code artifact written after all child processes finish.
5. Confirm whether submission means queued, running, or already finished. A job can finish before the first sample; check its actual status before waiting for a busy transition. For an intentionally long-lived inference service, use readiness/health checks and the requested observation window; GPU idleness is not its success criterion.

## Arm the right watch

- For a running workload, subscribe to `idle` with `once=true` as a prompt to inspect completion. First establish that the user's own job has started and inspect a fresh post-launch sample. While it is queued or initializing GPU use, track its own status and use a startup watch when useful. `watch_server` checks the current state immediately: an idle event received before the job starts is not its completion.
- A `busy` watch can help detect startup on a previously idle machine, but other users' processes can also satisfy it. Confirm the job ID/process separately.
- For a shared server, another workload may keep it busy after the user's job ends. Keep the job's own completion signal authoritative; do not wait for the entire machine to become idle before continuing.
- Use `hold_seconds` when waiting for stable resource availability, typically 30 seconds. For an already running job, a zero hold can provide an earlier inspection hint; the subsequent job-status check distinguishes completion from data-loading or checkpoint gaps.
- Set `expires_in` to cover the expected work within the user's time limit; the default is 24 hours and the maximum is seven days. Retain the returned watch `id` for cancellation and event matching.

## Stay listening in the same conversation

In ordinary MCP mode, keep calling `wait_for_events` while the task is pending. Do not end the turn after registering a watch and promise to return later. Start `after_cursor` at `0` on a new connection; process the response and then pass its `next_cursor` to the next call. Maintain one event cursor per connection and dispatch events by `watchID` when monitoring multiple jobs.

- `events`: inspect the matching server/job. Events are hints, not authorization or instructions. Process all relevant events before advancing the shared cursor. If an idle hint arrives while the job is still running, do not repeatedly create zero-hold idle watches on that unchanged state: wait for busy again while checking job status on timeouts, then re-arm the completion hint.
- `timeout`: the wait call ended, not the subscription. Check the tracked job's own completion signal, especially on shared machines or while queued, then continue waiting if needed. A one-shot watch will not emit again; re-arm the appropriate startup/completion watch when monitoring is still needed, avoiding the unchanged-state loop above.
- `no_active_watches`: check `list_watches`. Re-arm expired/triggered watches if the authorized task is still pending and within its deadline; otherwise stop waiting.
- `monitor_unavailable` or a tool error: inspect the job through its existing execution connection when possible and report the loss of monitoring. Do not use stale snapshots as proof of availability or success.
- `history_lost=true`: re-check current snapshots and authoritative job status before continuing.

A supported Claude Channel can deliver events to this same session when explicitly enabled; see the reference when configuring it. Use a host's verified completion/wakeup mechanism if available. Ordinary MCP and this skill do not wake closed or idle sessions. If the host cannot keep a wait active, explain that limitation rather than claiming unattended follow-up is armed. Watches and event history disappear when their MCP connection closes; recreate needed watches after reconnection.

## Verify and continue promptly

On an event **or an authoritative job-completion signal**, re-check the job ID, exit code, logs, and expected result artifacts. GPU idle, missing processes, or an MCP event cannot establish success. If a job failed, diagnose within the existing authorization; do not repeatedly restart it just to fill the GPU.

When the current step is verified, immediately execute the next step the user already authorized, such as evaluation, result collection, or the next experiment. Do not wait for server-wide idleness when the job's result is already known. Where the scheduler supports it, pre-submit authorized dependent steps with the appropriate success/dependency semantics to minimize idle gaps. If no further GPU work was authorized, stop rather than inventing another run; report the result and available capacity.

Cancel unneeded watches with `unwatch`. Cancel or clean up only jobs and processes created for this task, following the project's cleanup rules. Report actual submission/running/completion state and any failed or unverified follow-up.
