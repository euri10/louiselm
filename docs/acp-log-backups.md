# ACP log backups

Start with `acp-log-backup status`. For a new installation, configure a
private destination and verify you can recover the password from another
device. Then initialize, run a backup and test a staged restore before
enabling timers. For recovery after disk loss, skip initialization and use
the cloud recovery steps below.

Backups are opt-in. The command never installs itself, enables timers or
generates credentials. Local snapshots protect against accidental deletion.
Only a successful off-device copy protects against losing the disk.
**Retention always requires manual review.** Watch free space, especially
while offline.

## Scope and consistency

Select the adapter root, normally `~/.local/state/acp-llm-adapter`.
Everything under it can enter the encrypted backup, including connection
logs, direct and proxy Session logs, metadata and unrelated files. The only
named exclusion is `recovered-partials` at any depth. Symlinks are saved
as links. Their external targets are outside the backup.

A live backup can mix times or end mid-record. For a consistent generation,
stop writers first. After a successful local verification, check
`last_verified.consistency` (`non-atomic-live-source`) and `source_changed`.
The latter compares inventories before and after backup. An unchanged
inventory cannot prove completeness. New appends or rotations may appear
on the next run. Initial status can lack both fields.

## Prepare configuration (not enablement)

Use Linux, Python 3.10+ and Restic 0.19.1. The systemd templates expect
`scripts/acp-log-backup` at `~/.local/bin/acp-log-backup`. No Neovim setup
is needed.

Create an owned private regular file (0600) at
`${XDG_CONFIG_HOME:-$HOME/.config}/louiselm/backup.json`. Replace these
examples with absolute paths. Avoid symlinks. Neither `~` nor variables expand.

```json
{
  "source": "/home/user/.local/state/acp-llm-adapter",
  "destination": "/home/user/Backups/louiselm-acp",
  "password_file": "/home/user/.config/louiselm/backup-password"
}
```

- All three fields are required. Only `cloud_credentials_file` is optional.
  Use the adapter directory, never a home or state root.
- The destination parent must exist. Use an owned 0700 directory or let the
  command create it. Its repository, caches, locks and status must stay
  separate from source and state. No overlap in either direction.
- Keep configuration outside state. The nonempty password file must be
  owned, regular, private and separate from source, state and destination.
  Keep secrets out of Git. Verify password manager access on another device,
  including key files and account recovery.
- Missing default configuration disables `run`, `status` and `cloud-copy`.
  A missing explicit `--config` path or malformed config fails.

## Operator commands

```sh
acp-log-backup init
acp-log-backup run
acp-log-backup status
acp-log-backup preview FULL_SNAPSHOT_ID
acp-log-backup restore FULL_SNAPSHOT_ID /absolute/new-staging-directory
```

Use `init` once for a new repository. It needs no logs. Never initialize
in response to a failed operation. `run` requires readable source data with
at least one nonempty regular JSONL log. Missing or unreadable files and
incomplete Restic results fail the run. Only a successful full
`check --read-data` advances `last_verified`. This check grows with the
repository. A failed attempt keeps the previous verified ID. A killed
attempt may stay `running`.

Use the full ID from status. Preview shows file metadata. Restore uses
`--overwrite never --verify`. Choose a new absolute staging directory outside
source, state, password and backup paths. A failed restore leaves partial
files. Retry in a different new directory. Never follow untrusted links
or silently import staged fragments as complete live logs.

## Explicit cloud setup and recovery

For a new repository, obtain the dedicated bucket-only uploader credential
out of band after verifying password recovery. Set `cloud_credentials_file`
to its absolute path. Use an owned private file (0600) outside source,
state and backup directories for
`louiselm-acp-backup@louiselm.iam.gserviceaccount.com`. Avoid personal ADC
and CI identities. The wrapper removes inherited `RESTIC_*` and `GOOGLE_*`
overrides.

The fixed destination is `gs:louiselm-acp-backups:/restic`. The separate
`infra/foundation` repository manages the private EU bucket in project
`louiselm` under `louiselm-backups/`. Its EUR 5/month alert is no spending
cap. Both repositories use the same password and independent encryption
keys. Cloud initialization copies local chunker parameters for deduplication.

```sh
acp-log-backup cloud-init
acp-log-backup cloud-copy
acp-log-backup status
```

Copy accepts only locally verified IDs. A retry detects existing copies.
It checks original ID, tree, timestamp and source paths before recording
a receipt bound to both repositories. A changed identity stops copying.
`last_copy.metadata_checked_at` covers metadata only. The count includes
existing copies.

```sh
acp-log-backup cloud-list
acp-log-backup cloud-verify FULL_CLOUD_SNAPSHOT_ID
acp-log-backup cloud-preview FULL_CLOUD_SNAPSHOT_ID
acp-log-backup cloud-restore FULL_CLOUD_SNAPSHOT_ID /absolute/new-staging-directory
```

`cloud-verify` downloads and checks all data before recording the selected
snapshot as `last_verified`. Egress may cost money. A verified staged cloud
restore records `last_restore`. Failures advance neither success time.

After disk loss, recover the password and authorized bucket credential.
Configure paths on the replacement machine. Use `cloud-list`, `cloud-preview`
and `cloud-restore` without the old source, repository or status files.
Never use `cloud-init` for recovery. Review repository identities before
resuming writes after status loss. Never fabricate receipts.

## Reviewed retention, never an automatic prune

```sh
acp-log-backup retention-preview local
acp-log-backup retention-apply local EXACT_APPROVAL_FROM_LOCAL_PREVIEW
acp-log-backup retention-preview cloud
```

Review `remove` and `protected` before applying. Review local retention first.
Use a fresh preview for each scope. Approval binds scope, repository identities,
catalogs, policy, verified ledger and receipts. Any change requires review.

Restic groups by host and source paths. It counts occupied periods. Local
policy keeps 48 hourly and 7 daily snapshots. Cloud keeps 48 hourly,
30 daily and 12 monthly. Protections can keep more.

- Keep unknown, unverified and uncopied local snapshots, the latest verified
  local snapshot and the original of the latest fully verified cloud snapshot.
- Keep cloud copies without valid receipts, copies still present locally,
  the latest fully verified snapshot and the latest successful cloud restore.

Both scopes require a nonempty source, successful local backup, cloud copy
and full cloud verification, with both last-good snapshots present.
Apply fully checks both repositories before deleting only reviewed IDs.
Prune skips repacking to limit scratch space and egress. Partly used packs
remain. GCS soft delete can still incur charges for seven days.

After interruption, `running` or `failed` may hide partial deletion. Never
assume rollback or reuse approval. Preview again. The wrapper leaves source
logs alone. Direct Restic mutations bypass its locks.

## Locks and retries

Local init, backup, preview and restore share a lock. Cloud commands use a
separate lock and status file. Retention takes both locks. Overlap fails.
Each Restic invocation has a 2,700-second timeout and retries native lock
conflicts for one minute. Exit 11 triggers one plain `restic unlock` per
repository and one retry. Cloud operations including copy can unlock both.
Restic removes stale locks only (dead local process or no refresh for 30
minutes). Never use `--remove-all`. Persistent conflicts fail explicitly.

## Scheduling and acceptance

Check paths, password recovery, disk space and failure notifications before
enabling the templates in `contrib/systemd/`. Both services prepend
`~/.local/bin` to their own PATH. User services normally need login.

- `louiselm-acp-backup.{service,timer}` runs hourly.
- `louiselm-acp-cloud-copy.{service,timer}` retries every 15 minutes. When
  both are due, systemd orders copy after local backup. Local-only config
  leaves cloud copy inactive.
- Both use one-minute accuracy and `Persistent=true`. Reactivation catches
  up a missed run without waking the machine or replaying every missed hour.
  Running services do not start twice. Neither timer prunes or verifies the
  full cloud repository.

Check JSON status and sanitized stderr. Verify that
`louiselm-acp-backup-failure.service` delivers static, payload-free
`notify-send` alerts. The journal works without a desktop. Observe a scheduled
run and test a staged restore on each installation.

```sh
systemctl --user list-timers --all 'louiselm-acp-*.timer'
systemctl --user status louiselm-acp-backup.service
journalctl --user -u louiselm-acp-backup.service
```

## Checks

```sh
python3 scripts/test-acp-log-backup.py
systemd-analyze --user verify contrib/systemd/louiselm-acp-*.service contrib/systemd/louiselm-acp-*.timer
git diff --check
```

Tests use synthetic data and local repositories for cloud transport.
Real-Restic cases skip without the runtime. These checks cannot verify
live GCS access, scheduling, physical disk exhaustion or power loss.

See [Restic scripting](https://restic.readthedocs.io/en/stable/075_scripting.html),
[restore semantics](https://restic.readthedocs.io/en/stable/050_restore.html)
and [systemd timers](https://www.freedesktop.org/software/systemd/man/latest/systemd.timer.html).
