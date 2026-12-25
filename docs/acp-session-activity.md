# Session activity extension (version 1)

An ACP `session/prompt` response completes that request. It does not prove the
Agent is idle: a scheduled wakeup can start work without another client prompt.

LouiseLM advertises this opt-in capability in `initialize`:

```json
{"clientCapabilities":{"_meta":{"io.github.euri10.louiselm.sessionActivity":{"version":1}}}}
```

Supporting Agents advertise the same entry in `agentCapabilities._meta` and
forward authoritative, live root-Session activity as ordered `session/update`
notifications, including activity outside a client prompt:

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

`state` is `running`, `idle`, or `requires_action`. The last value means the Agent
is still active; LouiseLM shows a permission prompt only when it receives an
actual permission request. Other optional fields are ignored. Unsupported
versions are ignored; malformed version-1 state is a protocol error.

The producer must use native lifecycle signals, not silence, tool completion,
usage updates, or text matching. States describe the root Session, never a
subagent, and must not replay historical activity. LouiseLM ignores activity
while loading history and after error or disposal. A loaded active Session must
publish its current state after loading completes.

LouiseLM's `running` status represents Agent activity beyond the pending client
prompt. It keeps the winbar active, queues input until ready, permits a cancel
request, and protects active work on editor exit. Native idle cannot complete a
pending prompt or dismiss an outstanding permission. Prompt completion callbacks
and recording still run once per client request; autonomous activity does not
fabricate an additional prompt or usage record. Cancellation remains a request
until the Agent reports idle; dispatch alone does not prove work stopped.

The managed Claude adapter maps SDK `session_state_changed` events to this
extension for compatible subscribers. Peers without the extension retain their
existing prompt lifecycle. See `louiselm-gmcod` for captured evidence and live
acceptance; the deferred Copilot integration is separate.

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
