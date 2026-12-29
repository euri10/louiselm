# Evidence export

For a bug report, use `:LouiselmBugReport` or write in the GitHub bug
form. Keep the Forensics record, raw logs and full transcript private.
You do not need an export to report a bug.

Only prepare an Evidence export for follow-up if a maintainer asks.
Select just the requested items. Check each item's state and read the
whole redacted file locally before sharing it. If evidence is missing
or unusable, say so. Never send the raw source in its place.

## Prepare a local export

Open `:LouiselmForensicsView /path/to/record.json`. Choose observations or
line ranges from one record. Write a new private JSON file.
You can do this without an open chat.
Nothing uploads automatically. The record and sources stay unchanged.

```vim
:LouiselmForensicsExport /path/to/record.json /path/to/evidence.json observation:capabilities source:1:12:18
```

This requests capabilities and lines 12 through 18 of the first entry in
`evidence_sources`. Escape spaces in paths with a backslash. Keep paths
within 4096 bytes and free of NUL. Use an existing directory you own with
no group or world write access. Keep its ancestors under your control.
Export refuses a symlink directory and never overwrites a file. It publishes
through a private temporary file with mode `0600`.

## Select a source at collection

For JSONL ranges, collect Forensics for a live Session with one explicit
source. Use an absolute path of at most 4096 bytes without NUL.
Verify the file belongs to that Session yourself.

```vim
:LouiselmForensics AGENT ACP_SESSION_ID acp_log:/absolute/session.jsonl
```

Use `agent_transcript:/absolute/session.jsonl` for a native transcript.
Headless `collect_forensics` accepts
`source = { kind = "acp_log", path = "/absolute/session.jsonl" }` or kind
`"agent_transcript"`. An ACP pointer replaces the omitted ACP entry.
A native pointer follows the ACP and Git entries.

Collection checks metadata asynchronously. It labels the absolute path as
caller-declared and records present, missing or inaccessible. Symlinks and
nonregular files are inaccessible. Collection never searches for logs or
reads their content. Without a pointer the log is missing. Export rechecks
availability and never follows source symlinks.

## Select observations and ranges

- `observation:FIELD` accepts `agent`, `agent_version`, `cwd`, `model`, `options`,
  `capabilities`, `neovim_version`, `louiselm_version`, `git_commit`, `git_branch`
  and `dirty_files`. The registry leaves both Agent and LouiseLM versions
  unset. Selecting capabilities alone omits Git evidence.
- Git observations come from collection. Export runs no Git command. The
  local branch name retains periods, omits upstream and ahead/behind counts
  and exists even before the first commit. A detached HEAD gives
  `HEAD (no branch)`. Limits are 256 branch bytes and 100 dirty files.
- `source:INDEX:FIRST:LAST` accepts source indices 1–100 and inclusive lines
  1–10,000. Select up to 200 lines total and 64 KiB per selected line.
  **Each range can read from byte zero through a 1 MiB prefix plus one
  sentinel byte**, even for a short selection. Only selected lines enter
  the output. Repeated ranges read independently. Detected changes during
  a read invalidate that range. Writers can continue between reads.

Use 1–16 distinct selectors of at most 80 bytes each. The record and artifact
each have a 256 KiB limit. Oversize output fails before publication. Select less.

## Inspect the result

Look for `kind: evidence_export`, `schema_version: 1` and
`redaction: structure-only-v1`. Each item carries its selector and state.
Only `exported` contains data. A range must decode in full. Even a successful
command can yield only `missing`, `unreadable`, `unsupported`, `invalid_json`,
`changed` or `limit_exceeded` items.

The export keeps fixed protocol keys, selected protocol enums, booleans,
array order and line numbers. Unknown keys become counts. Other scalars
become `[redacted]`, including free text, tool arguments, secrets, IDs,
paths, versions, Models and branches. Depth beyond 8 or width beyond 128
replaces a subtree with `[redacted:limit]`. Over 2,048 visited nodes replace
the whole value. Use the result for shape and order only. It cannot prove
protocol validity or correlate request IDs.

`output_provenance` reports `not_managed` for ordinary Sessions and `unknown`
for missing or unverifiable bindings, including historical ones.

## Asynchronous API

`require('louiselm.forensics.export').write(record_path, output_path, selectors, callback)`
returns a cancellation function or `nil, error` for invalid arguments.
The callback receives `path, error` once on the editor loop. Both together
mean publication succeeded and temporary cleanup failed. Cancellation can
stop publication only before admission. Re-registering UI commands cancels
pending export and suppresses late notifications.
