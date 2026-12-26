# Session activity extension (version 1)

A completed `session/prompt` can be followed by a scheduled wake. Send
ordered `session/update` notifications so LouiseLM can track live work
between prompts. Use native signals from the root Session. Silence, tool
completion, usage, text and subagent activity cannot establish its state.

## Report activity

LouiseLM advertises this capability in `initialize`.

```json
{"clientCapabilities":{"_meta":{"io.github.euri10.louiselm.sessionActivity":{"version":1}}}}
```

Mirror it in `agentCapabilities._meta`. This is a producer convention.
LouiseLM accepts valid live updates for the matching Session even without
the mirrored entry. Use these notification `params` for a wake.

```json
{
  "sessionId": "the ACP Session id",
  "update": {
    "sessionUpdate": "session_info_update",
    "_meta": {
      "io.github.euri10.louiselm.sessionActivity": {
        "version": 1,
        "state": "running"
      }
    }
  }
}
```

- `running` and `requires_action` mean active. A permission prompt still
  needs a permission request and a policy that asks the user.
- `idle` ends independent activity. It cannot complete a pending prompt
  or dismiss an outstanding permission.
- Unknown optional fields and unsupported numeric versions are ignored.
  A malformed extension, missing or nonnumeric version, or invalid v1
  state is a protocol error.

Never replay historical activity. LouiseLM ignores activity during startup,
including history loading, and after error or disposal. Report any current
activity once loading finishes. The managed Claude adapter uses
`session_state_changed` for compatible subscribers. Without activity updates,
the ordinary prompt lifecycle applies.

The `running` status keeps the winbar active, queues input until ready,
allows cancellation and protects work on editor exit. For background work,
wait for idle to confirm cancellation. Prompt completion callbacks and
recording still run once per client request. A wake adds no prompt or
usage record.

## Failed turns

An AIR v1 `sessionFailure` with severity `error` identifies a failed turn.
The prompt response owns completion, including after an earlier notification.
Without a pending prompt LouiseLM emits the error directly. A quota rejection
(`-32003`) also leaves a retryable Session with a failed turn.

Claude may omit the failure for an autonomous turn. During live work a
`usage_update` with rejected `_meta["_claude/rateLimit"]` is provisional.
Allowed or warning reports, paid overage and further output discard it.
An ordinary usage update without that key leaves it alone. Idle confirms
the stop for background work. For a prompt, the response confirms it.
Cancellation discards the candidate. A typed error takes precedence.
This signal belongs to the turn and never updates Account limits.

The Session keeps the reason in `session_failure` and the optional reset in
`resets_at` (Unix seconds). A reset only changes the display. A new wake
without progress or a visit to the buffer leaves the error visible.
