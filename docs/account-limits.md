---
title: Account limits over ACP
description: How LouiseLM reads the ACP quota draft and the accountLimits v1 fallback, validates snapshots and shows reported entitlement.
---

# Account limits over ACP

Run `:LouiselmLimits [agent]` to open the cached report and refresh it
through an existing ACP Session. Omit the name for the active Session's
Agent or pass one, for example `:LouiselmLimits claude`. The command
never starts an Agent.
Provider quota is separate from recorded usage, cost and context occupancy.

When a fresh report includes a usage page, the bucket shows
`[Enter] Open usage page` followed by the full HTTPS address. Check the
destination, move the cursor to that line and press Enter to open it in
your default browser. Press `q` or Escape to close the inspector.
Opening or refreshing the inspector never visits the page. If the link
is missing, the measurements still work.

If the winbar says `limits not reported`, check again after a turn. Claude
can start with an empty report even on Resume. A reset time or an exhausted
limit can appear without a percentage. A stale report needs a new reading.
Reaching the reset time alone never restores quota locally.

## LouiseLM observation states

The registry caches one report per configured Agent. These states belong
to LouiseLM. Adapters send data or a JSON-RPC error.

| State | Meaning |
| --- | --- |
| `not_observed` | No cache and no eligible initialized Session. Support is unknown. |
| `unsupported` | No cache. Eligible Sessions exist but advertise no supported capability. No request goes out. |
| `loading` | Waiting for the first report or refreshing. Earlier data may remain visible. |
| `fresh` | Valid buckets without account-wide unlimited entitlement. A bucket can have no windows. |
| `empty` | Valid `pools: []` or v1 `buckets: []` without `unlimited: true`. No quota data. |
| `unlimited` | A valid v1 report explicitly sets top-level `unlimited: true`. |
| `unavailable` | A read or validation failed or the source disappeared during refresh. No good snapshot exists. |
| `stale` | A previous snapshot survives a failed read or invalid update. Inspection also marks it stale after any window resets or when no capable live Session remains. |

Headless callers can use `inspect_agent_limits` without I/O,
`refresh_agent_limits` to request data and `on_agent_limits` to observe
changes. A valid snapshot replaces the whole report, clears errors and
sets `updated_at` to the local receipt time. Invalid snapshots never
partially replace good data.

## ACP quota draft

Send `initialize.result.agentCapabilities.quota` as an object, even `{}`,
over ACP v1. Only a missing or null capability permits the v1 extension on
that connection. An empty snapshot or failed read never triggers fallback.

LouiseLM prefers a live quota Session across all Sessions of the configured
Agent. While one is available, a v1 extension push or late v1 read response
cannot overwrite the cache.

After initialization, `quota/status` takes `{}` with no Session ID. Send a
complete snapshot in `result` or in `params` of `quota/status_update`.
A push can precede a read. Omitted pools, meters and fields disappear.
`{"pools":[]}` clears the display.

The draft follows the unstable ACP SDK types. Each pool in `pools` has a
unique `poolId` and a `meters` array, possibly empty. Each `meterId` is
unique within its pool. IDs are opaque nonempty strings. Both arrays
preserve display order.

An optional pool `url` supplies the usage page for that pool alone.
LouiseLM accepts HTTPS addresses with a plain host name and no embedded
credentials. It ignores unusable links, including addresses with control
characters, without discarding meters. The next complete snapshot replaces
all links. LouiseLM never looks up a page based on the Agent name.

Pool `state` can be `available`, `exhausted` or `unavailable`. An unrecognized
state means unavailable. Omitted or null state stays unknown. Meter `status`
can independently report `ok`, `warning` or `exceeded`.

- A rate meter can supply nonnegative `usedPercent` (even above 100), an
  ISO 8601 `window` and an RFC 3339 `resetsAt`. LouiseLM converts `PT5H` and
  `P7D` to exact minutes and preserves a calendar month as `P1M`.
- A balance or cap can supply `remaining`, `used`, `limit` and `unit`.
  Currency amounts are already in main units. A reported zero is meaningful.
  Missing and null measurements stay unknown, even when a meter is exceeded.
- A `-32003` quota rejection fails the turn and keeps the connection open.
  The inspector shows the reported reset time and any matching pool and
  meter. A rejection alone supplies no percentage or account-wide state.
  The next valid snapshot clears the rejection.

Headless APIs expose pools as `snapshot.buckets` and ordered meters as
`bucket.windows`. All meter measurements are optional, even the window
length and reset. The winbar normally shows the first pool. An urgent
pool can take precedence. If another pool is exhausted while the first has
available windows, the winbar shows those windows and names the exhausted
pool.

## Fallback extension v1

An Agent without quota can advertise `accountLimits` under
`io.github.euri10.louiselm`. The examples below use synthetic data.
See [validation](https://github.com/euri10/louiselm/blob/main/lua/louiselm/session/limits.lua)
and the [registry](https://github.com/euri10/louiselm/blob/main/lua/louiselm/session/registry.lua).

### Capability advertisement

Put this inside `initialize.result.agentCapabilities`.

```json
{
  "_meta": {
    "io.github.euri10.louiselm": {
      "accountLimits": {
        "version": 1,
        "readMethod": "_io.github.euri10.louiselm/account_limits/read",
        "updatedMethod": "_io.github.euri10.louiselm/account_limits/updated"
      }
    }
  }
}
```

Set `version` to the number `1`. Both method names must be strings beginning
with `_`. LouiseLM uses the advertised names. Missing, malformed or
unsupported advertisements disable this extension. No extra client
capability or subscription is required.

### Read and update messages

Read through a live initialized Session advertising the extension.
Send an empty object as `params`, without `sessionId`.

```json
{
  "jsonrpc": "2.0",
  "id": 3,
  "method": "_io.github.euri10.louiselm/account_limits/read",
  "params": {}
}
```

Return the complete snapshot directly in `result`.

```json
{
  "jsonrpc": "2.0",
  "id": 3,
  "result": {
    "defaultBucketId": "requests",
    "buckets": [
      {
        "id": "requests",
        "label": "Requests",
        "windows": [
          {
            "usedPercent": 82,
            "windowDurationMins": 300,
            "resetsAt": 4102444800
          },
          {
            "usedPercent": 40.5,
            "windowDurationMins": 10080,
            "resetsAt": 4102452000
          }
        ],
        "reachedType": "short_window",
        "planType": "example-plan",
        "credits": {
          "balance": 7.5,
          "unlimited": false
        }
      }
    ],
    "unlimited": false,
    "resetCredits": {
      "availableCount": 1,
      "credits": [
        {
          "id": "reset-1",
          "expiresAt": 4102448400,
          "title": "Window reset",
          "description": "One available reset credit."
        }
      ]
    }
  }
}
```

An update is a JSON-RPC notification on the advertised `updatedMethod`, with
the same complete snapshot shape directly in `params`. It has no request ID
and is not wrapped in `session/update`, `snapshot`, or `accountLimits`.

```json
{
  "jsonrpc": "2.0",
  "method": "_io.github.euri10.louiselm/account_limits/updated",
  "params": {
    "buckets": [],
    "unlimited": true
  }
}
```

If upstream sends changes, assemble a complete snapshot before sending it.
The update above clears all previous buckets and declares unlimited access.
For a failed read, return a JSON-RPC error with a safe message. Never send
an empty or unlimited snapshot to stand in for failure. V1 defines no error
notification or wire `status`.

## Snapshot fields and validation

These rules apply to v1 only. Use case-sensitive camelCase and the exact
JSON types below. Strings cannot stand in for numbers or booleans. Only
optional fields may be absent or `null`. LouiseLM ignores unknown fields
at every level. Use dense arrays and `[]` for empty lists.

### Snapshot

| Field | Requirement | Meaning and validation |
| --- | --- | --- |
| `buckets` | Required array of bucket objects | Complete bucket list. May be empty. Bucket IDs must be unique. |
| `defaultBucketId` | Required when `buckets` is nonempty | Nonempty string matching a bucket ID. Omit or use `null` when there are no buckets. |
| `unlimited` | Optional boolean | Explicit account-wide unlimited entitlement. `false` or absence does not imply unlimited. |
| `resetCredits` | Optional reset-credit object | Authoritative available reset-credit count and optional details. |

Top-level `unlimited: true` sets initial status to `unlimited` even with
buckets. All bucket checks still apply, including the default ID.

### Bucket

| Field | Requirement | Meaning and validation |
| --- | --- | --- |
| `id` | Required nonempty string | Stable identifier for this metered bucket, unique within the snapshot. |
| `label` | Optional nonempty string | Human-facing bucket name. |
| `windows` | Required array of window objects | Complete quota-window list. May be empty. |
| `reachedType` | Optional nonempty string | Provider classification of a reached limit. No fixed enum. Omit when no reached classification is reported. |
| `planType` | Optional nonempty string | Provider plan identifier or name. No fixed enum. |
| `credits` | Optional credit object | Remaining workspace credit state for this bucket. |

`reachedType` is not inferred from `usedPercent`, and the validator does not
require a particular percentage when it is present. Bucket IDs and labels are
not restricted to a particular Provider or Model.

### Window

| Field | Requirement | Meaning and validation |
| --- | --- | --- |
| `usedPercent` | Required number, inclusive range 0–100 | Consumed capacity. Fractions are accepted. |
| `windowDurationMins` | Required positive integer | Exact quota-window duration in minutes. |
| `resetsAt` | Required positive integer | Unix timestamp in **seconds** for the next reset. |

A past reset passes validation but makes the snapshot stale on inspection.
Windows may be unsorted and repeat durations or reset times. Never invent
a duration, guess a month or mark an account unlimited for a reset-only
quota. Supply a window only with all three measurements. `windows: []`
allows independent credit data but gives no percentage, reset display or
window threshold alerts.

### Workspace credits

| Field | Requirement | Meaning and validation |
| --- | --- | --- |
| `balance` | Optional nonnegative number | Remaining workspace credit balance. Fractions and zero are accepted. |
| `unlimited` | Optional boolean | Explicitly unlimited workspace credits for this bucket. |

An empty credit object is valid. Nested `unlimited` applies only to
workspace credits. The contract assigns no currency and never infers
entitlement from recorded spending.

### Reset credits

| Field | Requirement | Meaning and validation |
| --- | --- | --- |
| `availableCount` | Required nonnegative integer | Authoritative number of available reset credits. |
| `credits` | Optional array of reset-credit detail objects | May be empty, omitted, or `null`. Its length need not equal `availableCount`. |

All detail fields are optional.

| Field | Type and validation |
| --- | --- |
| `id` | Nonempty string. Opaque credit identifier. |
| `expiresAt` | Positive integer Unix timestamp in seconds. |
| `title` | Nonempty string. |
| `description` | Nonempty string. |

An empty detail object is accepted. Detail IDs are not required to be unique.
No available count is inferred from the detail rows or their expiry times.

## Ownership and reference implementations

LouiseLM obtains Account limits only through an Agent-advertised ACP capability.
Neither LouiseLM nor maintainer-maintained adapters may read another tool's
credential store or call a Provider API to obtain Account limits. An external
adapter does not bypass that boundary. `unsupported` is a correct result when
the Agent cannot supply either capability.

[euri10/codex-acp](https://github.com/euri10/codex-acp) and
[euri10/claude-agent-acp](https://github.com/euri10/claude-agent-acp) are
**unsupported v1 extension reference implementations, with no compatibility promise**.
Do not install them as supported distributions. Follow this contract and
the consumer validation. A fork's internal Provider payload can differ.
