# LouiseLM releases

Choose a [plugin pin](#installation-and-pinning) or check the
[Capture download and interfaces](#capture-releases-and-compatibility)
or the [Android app](#android-releases).
Capture and Android are optional. For a stalled release, inspect
[CI eligibility](#component-eligibility) before [retrying](#publication-and-retry-contract).
[GitLab synchronization](#gitlab-release-synchronization) runs after publication.

[GitHub](https://github.com/euri10/louiselm/releases) is authoritative.
Check the exact tag and commit there.
`VERSION` and `capture-service/Cargo.toml` give the plugin and Capture versions
in a checkout. A checkout can include unpublished changes. Never select the
repository-wide “latest” release or publish a global `v0.1.0` tag.

## Installation and pinning

For Attention or phone access, pair
[`plugin-v0.5.0`](https://github.com/euri10/louiselm/releases/tag/plugin-v0.5.0)
with [`capture-v0.3.1`](https://github.com/euri10/louiselm/releases/tag/capture-v0.3.1).
For the phone, add
[`android-v0.2.2`](https://github.com/euri10/louiselm/releases/tag/android-v0.2.2)
as the [install steps](https://github.com/euri10/louiselm/blob/main/android/README.md#install-a-release)
explain. Before you upgrade, read the notes of each release. A summary or
breaking changes come first.

Use an exact published component tag. A wildcard SemVer selector may miss
the prefix. This lazy.nvim example pins the plugin at
`a059256019bf07512d7e60a79fe712cba5b694f8`.

```lua
{
  url = "https://github.com/euri10/louiselm.git",
  tag = "plugin-v0.5.0",
  config = function()
    require("louiselm").setup({
      agents = { codex = { command = "codex-acp", provider = "OpenAI" } },
    })
  end,
}
```

For development, **replace** `tag` with `commit = "<reviewed full SHA>"`.
Public source needs no access grant. Never put a personal token in a URL
or plugin configuration. For the README quickstart you can also download the
[tagged source archive](https://github.com/euri10/louiselm/archive/refs/tags/plugin-v0.5.0.tar.gz)
and use the extracted directory as the plugin path.
Core chat needs Neovim, SQLite and a configured ACP Agent.

## Status and first release

The first plugin release is immutable. Its hosted checks are recorded in
`louiselm-component-releases-oa0d.1`. Each plugin release PR updates `VERSION`,
the `.` entry of `.release-please-manifest.json`, `CHANGELOG.md` and
the marked line in `lua/louiselm/version.lua`. Regenerate the Lua module
with `scripts/generate-plugin-version`. Its `--check` gate compares the
manifest and the entire module with `VERSION`. ACP initialize reads that
module without Git, filesystem or process discovery. ACP `protocolVersion`
is separate. Unreleased commits can share a package version.

The initial version is `0.1.0` (`0.0.0` means unreleased). No
`bootstrap-sha` limits the scan. Keep `commit-search-depth` at
9007199254740991 to avoid the 500-commit default. Scan back to the last
release or the root commit, subject to component and commit filters.
Check `CHANGELOG.md` for full notes. The PR preview clips at 65,536 characters.

## Changes and proposals

Each component job uses Release Please 17.6.0 from the v5.0.0 action lockfile
at `45996ed1f6d02564a971a2fa1b5860e934307cf7`. In manifest mode the action
ignores its path input. `scripts/release-component.cjs` calls the same library
with one manifest path and filters release PRs to that component’s branch.
This keeps a merged pending Capture PR from suppressing plugin proposals and
vice versa. All jobs use the same release manifest and target `main`.
After one component merges, the next checked push refreshes any open proposal
that still holds the old version of that component, even with unchanged notes.

| Change | Plugin release effect |
| --- | --- |
| `fix:` touching plugin code | Patch |
| `feat:` touching plugin code | Minor |
| Breaking plugin change (`!` or `BREAKING CHANGE:`) | Minor during 0.x |
| Only excluded companion, tracker, site/demo/asset directories | None, including their `feat:`/`fix:` commits |
| Shared README, `docs/`, `doc/`, tests, plugin scripts, GitHub CI, policy and root release metadata | Intentionally plugin-owned; their `fix:`/`feat:` commits count |
| Site/companion tooling files outside their directories | Use `build:`, `chore:`, `ci:`, `docs:`, `style:` or `test:`, without breaking/Release-As trailers; CI enforces the enumerated file list |
| Mixed plugin and companion changes | Plugin participates; companions will classify their own paths |

The pinned tool’s `exclude-paths` matches directories only. Keep the individual tooling files
in `scripts/check-release-commits.py` separate from release-driving changes.
CI checks all commits after `AUDIT_BASELINE`
(`c905fdafa60370d1a07e6853bba741cce9da9870`, exclusive). This boundary
does not limit release notes or shipped files. `ACCEPTED` lists single
reviewed exceptions by full commit ID. Review both lists when
adding tooling or components. Fix commit messages before merging. Squash
with the reviewed Conventional Commit title. Never squash tooling alone
under a release-driving title.

Breaking notes must explain the upgrade and name required enabled-companion
updates. They do not authorize compatibility shims. The version gate refuses
1.x, including an explicit `Release-As: 1.0.0`; a maintainer stability decision
must deliberately change the policy and gate. A breaking commit cannot infer 1.0.

## Activation and hosted acceptance

Only the maintainer decides to publish by merging the checked release PR.
These checks grant no permission to change credentials or publish.

1. Restrict a dedicated GitHub App to `euri10/louiselm`. Grant Contents,
   Pull requests and Issues read/write (including labels and comments).
   Grant Administration **read-only** to check immutable releases. Approve
   changes on the installation too. Disable webhooks and user authorization.
   The App needs no Actions or Workflows write access.
2. Store the complete private PEM in repository Actions secret
   `RELEASE_PLEASE_APP_PRIVATE_KEY`. The workflow passes secret
   `RELEASE_PLEASE_APP_ID` as `client-id`. Keep both out of commits and chat.
   Never reuse personal CLI credentials, bundle-signing keys or a signing
   environment. The workflow does not use `RELEASE_PLEASE_TOKEN`.
3. Enable **immutable releases**. The publisher refuses a disabled setting.
   Protect `main` with maintainer review and required CI, including Plugin
   release contract, stable Lua and the existing component checks.
   Prohibit automatic bot merging.
4. Set `PLUGIN_RELEASES_ENABLED=true` to opt in. Wait for main-push CI.
   Check the component-only App PR, version and history. Record PR URL,
   exact head SHA, `pull_request` CI URL and job results. Include the
   applicable generator, stable Lua and release fixtures.
5. After the maintainer merges, verify CI at the exact merge commit and
   the immutable release and tag. Local tests cannot prove event delivery.

Both uses of `actions/create-github-app-token` pin v3.4.0 at
`f418cff399f7aef4c2f0ad47e25ca7a6abbdd6fc`. Each job revokes both
short-lived repository tokens at exit.

- The App's three writing permissions cover drafts and proposals. App
  authorship allows maintainer approval and triggers PR CI. The default
  `GITHUB_TOKEN` suppresses ordinary downstream PR workflows. Enabling
  Actions approvals cannot replace the App. Ordinary PR CI stays read-only.
- The Administration token (`GH_IMMUTABILITY_TOKEN`) serves only the
  immutable-releases settings GET. The publisher uses the job's
  `GITHUB_TOKEN` for other reads and publication.

If older workflow files prevent preparation, review that restriction before
retrying. Never silently broaden access.

## Component eligibility

The release workflow starts after completed **main-push** CI. Plugin and
Capture have independent jobs. Each checks eligibility before requesting App
tokens, recovering drafts or preparing proposals. A refusal fails that job and
leaves the other job free to proceed. Keep branch protections and track each
red job in its own issue.

The separate **Platforms** workflow checks the Windows health message and
runs the Lua tests on macOS. It runs on related pushes to `main`, weekly
and by hand. Keep both jobs optional. A failure there cannot fail CI or
block a release.

`scripts/release-checks.json` maps every displayed CI job name to its consumers.
The release contract fixture checks the Android, phone and Neovim matrices.
When changing CI, review the consumers of each moved or renamed test.

| Checks | Releases requiring success |
| --- | --- |
| Release contract and public skill privacy | Plugin, Capture, Android |
| Plugin version, StyLua, LuaLS and stable Neovim | Plugin |
| Capture assets and standalone Capture Cargo | Capture |
| Android unit tests, Android lint and build, Android Gradle isolation | Android |
| All five Android, Capture and Neovim phone control parts | Android, Capture, plugin |
| Neovim phone integration | Capture, plugin |

An empty consumer list marks advisory nightly checks, qualification preview,
repository tooling and site checks. Android also needs the maintainer's
approval of the [signing step](#android-releases). No workflow token grants
signing authority.

## Publication and retry contract

The publisher checks the CI workflow ID, event, repository, branch and exact
revision independently on the main push and the maintainer-merged release PR
head. Each requires one complete set of applicable successful jobs from the
current attempt. Missing, skipped, cancelled, duplicate, unknown or stale
required checks cannot authorize release. An aggregate failure must have an
observed unrelated failure. For each revision and event, the complete listing
must contain exactly one CI run whose repository and head repository both
match this project. Automatic release events also pin the triggering push
attempt. Main-push CI and manual dispatches on `main` share the release
queue. Skipped events use a separate concurrency group.

GitHub's **Re-run failed jobs** starts a new attempt. It runs the failed jobs
again and lists the earlier green results of the same commit with new job IDs.
Those results count, because the code is the same. A required job that fails
again, or is not listed in the new attempt, still blocks its component.

For CI before the Android split (including Plugin 0.4.0 PR #28), the
publisher accepts the three previous phone jobs and combined Android job
only with the exact previous `scripts/release-checks.json` pinned in
`scripts/release_ci.py`. It checks the map at each revision separately.
A new push and an older PR can qualify together. One attempt cannot mix
job names from the two layouts.

Ordinary pushes and PR updates supersede earlier CI on the same ref.
For a cancelled run, the publisher requires GitHub's concurrency cancellation
annotation on a cancelled job and a newer CI run for a different revision
of the same repository, workflow, event and ref during that run. It logs the
job and both runs. A newer tip alone proves nothing. Operator stops, unknown
causes and conflicting annotations block publication and automatic retry.
A proven superseded push with no release merge logs the skipped SHA and reason.

If supersession interrupted required jobs on a human-approved main release
merge, the automatic release workflow waits for both component decisions.
Its separate retry job alone has Actions write access. It rechecks the
original push and can request **one full CI rerun** for that SHA, shared by
both components. Only the first release workflow attempt for the first CI
attempt can request it. A required failure still blocks its component through
a peer's automatic retry. The publisher reads the results listed in the
current attempt. It never takes a missing result from an older attempt.
Ordinary pushes cannot cancel retry attempts.

For failed or missing checks, another interruption, or a release workflow
cancelled before evaluation, inspect the original runs. Use **Re-run failed
jobs** on the affected original CI run at the exact revision, or **Re-run all
jobs** if a result is missing or you want fresh ones. If PR checks
needed repair, also dispatch Component releases on main with the original
push CI run ID after both revisions qualify. Dispatch alone supplies no
missing checks and cannot request another automatic retry.

Each job recovers an existing draft before preparing a draft for its checked
commit. Release Please never forces a tag. Publication requires matching
version metadata, release notes, an approved release PR and GitHub immutability.
The publisher rechecks both attempts after asset preparation. Privileged code
comes from reviewed main. PR artifacts and PR checkout never supply it.

The plugin tag and GitHub source archives cover the whole approved remote
Git tree. No local changes, compiled assets, signing or runtime build
step enter the release. Failed gates leave drafts unpublished.

For recovery, dispatch on `main` with `ci_run_id` set to the completed
main-push CI run for the release commit. Both jobs check eligibility again.
Recover interrupted drafts and label updates first. Verify published
immutable releases without moving tags or replacing assets. Stop on a
wrong tag target. An unchecked newer draft waits for its own main CI.
An outstanding draft suppresses proposals only for that component.
Old runs can recover their own release. Only checked current main can
propose the next version.

Component proposals retry once on failure, including a closed connection
during history scanning. Each attempt rechecks main and component CI and
retains the full history scan. A second failure fails that job. Successful,
skipped or cancelled proposals do not retry. Neither attempt publishes.

Hosted acceptance remains open in `louiselm-component-releases-oa0d.7.4`.
With separate authorization, record exact push and release PR revisions, run
IDs, job conclusions and observed eligibility for both unrelated and relevant
failures. Include attempts, cancellation annotations, superseding run IDs,
operator stops, concurrent events, peer failures, retry limits and the
published identities sent to synchronization. Leave unobserved cases open.
Never break main for a test.

For the plugin verify `tag_name=plugin-v<version>`, `target_commitish=<full SHA>`,
release `id`, `immutable=true`, `VERSION` and the manifest's `.` entry at that SHA.

### Optional release summary

Before merging a release PR, commit the maintainer-approved Markdown to
`main` as `.github/release-summaries/<tag>.md`. Use the full tag, for example
`plugin-v0.4.0.md` or `capture-v0.2.0.md`. Use a `docs:` commit. Check the
file and the tag again when reviewing the refreshed release PR. Release
Please can regenerate the PR and changelog without touching this file.

The publisher reads the file at the checked release commit, even if `main`
has advanced. It sends the summary, a blank line and the generated notes
in the same request that publishes the draft. Without the file, the draft
body stays unchanged. Retries skip the prefix if the draft already starts
with it and leave published releases untouched.

Use a regular UTF-8 file with visible text. A blank file, an invalid file
or a combined body over 125,000 characters stops publication before Capture
asset preparation. Check the combined length before merging. A later commit
cannot change the file used by a retry of the original commit.

## GitLab release synchronization

Hosted acceptance is blocked on `louiselm-component-releases-oa0d.6`.
The separate job consumes JSON `{component, version, tag, sha, release_id}`
from Plugin, Capture and Android. Include recovered releases for that CI run even
if the peer job or a later proposal fails. Empty results skip synchronization.
Check each component-prefixed `-v0.x.y` tag against its record.

The job fetches each named tag from GitHub, checks that it resolves to the
approved commit, and compares the complete tag object ID with GitLab. It checks
GitLab `main` against that commit before one atomic, non-forced push of only
`main` and the named tags. Git supplies missing ancestors. A GitLab `main`
already descended from the release is left intact; identical tags are no-ops.
Other branches, tags, GitLab pipelines, and any GitLab-only commits already on
that history are preserved. The job rechecks destination refs after the push.
GitLab must support atomic pushes. The mirrored tag includes the same committed
summary file. Synchronization creates no GitLab Release or artifact and never
changes either repository's visibility.

Activation needs a dedicated GitLab deploy key with only the writes required
for `oss-public/louiselm`, including protected `main` and release tags. Review
access without changing visibility. Store the private key in Actions secret
`GITLAB_RELEASE_SYNC_SSH_KEY` and the independently verified SSH host key
entry for `gitlab.bartab.fr` in variable `GITLAB_RELEASE_SYNC_KNOWN_HOSTS`.
The job fails if either is missing. Never print them.

Use reviewed GitHub PRs and the existing protected `main` process for ordinary
development. GitHub publication remains authoritative; the GitLab job runs
afterward and may start the existing GitLab pipeline when `main` advances. A
failed or skipped GitLab job does not revoke a GitHub release. Check both job
statuses, the immutable GitHub release and the exact GitLab refs separately.
Do not use the local `origin` remote as a generic mirror: it has multiple push
destinations. Never force-push or move a release tag to make a retry pass.

For an interrupted or unavailable GitLab update, inspect its failed job, confirm
the GitHub release and tag are still immutable, repair only the missing
credential/host or availability issue, then rerun the release workflow with
the original eligible main-push `ci_run_id`. The publisher verifies the
existing release before emitting the same metadata; the GitLab job completes
only missing refs. A dispatch also runs the existing draft/proposal steps, so
review that scope before dispatching. If publication failed before metadata was
emitted, repair that failure first. If GitLab has a conflicting tag, stop and
investigate its exact object ID; do not delete or replace it. If histories
diverge, preserve both and use a separately reviewed reconciliation that makes
the GitLab history an ancestor of an approved GitHub commit. A later approved
release can advance GitLab to that descendant; the older release can then be
retried to add its unchanged tag. Squashing or cherry-picking GitLab-only
commits does not preserve their ancestry. Do not resolve a real conflict inside
the synchronization job.

For hosted acceptance, after a separately authorized release and key setup,
record the exact GitHub release ID, tag, commit, eligible CI run and release
workflow run; compare both hosts' raw tag IDs and `main` ancestry, then confirm
the existing GitLab pipeline behavior. A failed GitLab job is not hosted
acceptance. Local disposable-repository checks prove no hosted credentials,
event delivery, branch protection or pipeline behavior. See the blocked issue for the exact
candidate and retry authorization.

## Android releases

Android uses `android-v0.x.y` tags. `android/VERSION` is the only version
source. The app shows it at the bottom of **Settings**. Gradle derives
`versionCode` as `(major × 1000 + minor) × 1000 + patch + 1`, so a later
version always has a higher code and a retry keeps it. `0.0.0` is an
unreleased checkout. The publisher refuses a version that is not higher
than every published one.

A release holds `louiselm-android-VERSION.apk`, a `.json` identity record and
a `.sha256` file. Three jobs make it:

1. `android` checks CI and the release PR, and prepares the draft.
2. `android-build` builds the approved commit without any key or write access.
   `scripts/android_release.py --check` checks the package ID, version, backup,
   cleartext traffic and every component that other apps can reach. Review a
   new library component before you add it to `EXPORTED` there.
3. `android-sign` waits for the maintainer in the `android-release`
   environment. It signs the same file, checks its certificate against
   `android/release-certificate.sha256` and publishes.

A missing key or a different certificate stops the release. It never uses a
debug signature. The app contains no Firebase settings. The paired laptop
sends them, see
[Set up push notifications](https://github.com/euri10/louiselm/blob/main/android/README.md#set-up-push-notifications).

### Set up signing once

The maintainer runs these steps in their own terminal, never through an Agent.

1. Run `scripts/android-signing-key`. It makes the key in
   `~/louiselm-android-key`, creates the protected environment and gives GitHub
   its copy. It needs `keytool`, `openssl`, `jq` and a signed-in `gh`.
2. Save `key.p12` and `password.txt` in a password manager. Delete the folder.
3. Commit `android/release-certificate.sha256`.
4. Turn on proposals with
   `gh variable set ANDROID_RELEASES_ENABLED --body true --repo euri10/louiselm`.

**Lost GitHub copy:** put both saved files back in the folder and run the script
again. It refuses any other key. **Lost both copies:** installed apps can never
update. People must uninstall, which deletes their local recordings and pairing.

### Publish

1. Merge the Android release PR after its checks pass.
2. Open the Component releases run and approve `android-release`. Other
   releases wait in the same queue, so approve or reject soon. After a
   rejection, [dispatch it again](#publication-and-retry-contract) with the same
   CI run ID.
3. Check the certificate of the download:
   `apksigner verify --print-certs louiselm-android-VERSION.apk`.
4. On a phone with the previous release, a recording and a pairing, run
   `adb install -r louiselm-android-VERSION.apk`. The recording and pairing must
   survive. Record both versions and the result in the release task.
5. After each Android release, update the app version and link in `README.md`
   under **Install**, `docs/onboarding.md` under **Answer from Android** and
   `android/README.md` under **Install a release**. Link to the new
   `android-v…` release page on GitHub. Check that it lists the APK, JSON and
   checksum files. Keep the Capture service requirement next to each link.

### Receiver compatibility

Before it pairs or uploads, the app reads the receiver interface from the
pinned health response. It supports interface 2 with any Capture version.
With another interface it neither pairs nor uploads. It keeps recordings and
pairing, and says whether to update Capture or the app. Raise `RECEIVER_INTERFACE` in
`PinnedHttps.kt` together with `capture-service/src/compatibility.rs`.

## Capture releases and compatibility

Capture uses `capture-v0.x.y` tags and the Rust Release Please strategy. Its
canonical version is in `capture-service/Cargo.toml`. Cargo.lock and the
`capture-service` release-manifest entry must agree. `0.0.0` means unpublished.
Release Please starts at `0.1.0`. `python3 scripts/capture_release.py --check`
enforces agreement and the alpha ceiling. Capture-only source commits never
bump the plugin. Mixed interface/client changes may release both components.

The existing publisher also checks capture release PR approval and exact PR/main
CI before building. It builds only a Git archive of the approved source using
the Rust toolchain pinned by that source's `rust-toolchain.toml`, locked dependencies and `x86_64-unknown-linux-gnu` on the workflow's
Ubuntu 24.04 runner. The download requires Linux x86-64 with glibc 2.39 or newer;
it is not a portable static binary. No other target is advertised.

Each release contains `louiselm-capture-VERSION-x86_64-unknown-linux-gnu.tar.gz`,
a matching `.json` identity record and `.sha256` checksum file. The archive holds
the executable and `metadata.json`; identity records bind package version,
source commit, target, toolchain, interface versions and binary digest. The
publisher verifies native `--version`/`metadata` output before packaging. Every
existing remote asset must match the rebuilt bytes; incomplete uploads may add
missing assets, but retries never replace assets or move tags. A mismatching
draft stays unpublished for inspection. Published releases are immutable.

Verify hosted CI, publication and the exact tag after the maintainer merges.
For plugin 0.5.0, download Capture 0.3.1 in an empty directory.

```sh
(
  set -e
  url=https://github.com/euri10/louiselm/releases/download/capture-v0.3.1
  name=louiselm-capture-0.3.1-x86_64-unknown-linux-gnu
  for ext in tar.gz json sha256; do
    curl -fLO "$url/$name.$ext"
  done
  sha256sum --check "$name.sha256"
  tar -xzf "$name.tar.gz"
  cmp "$name.json" metadata.json
  ./louiselm-capture --version
  ./louiselm-capture metadata
)
```

Both checksum entries should say `OK`. Check for version `0.3.1`, Attention
interface `3` and receiver interface `2`.

`:LouiselmAttention` shows connection errors in the inbox. Plugin 0.4.0
only asks you to reconnect. There, use chat once and check `:messages` for the
version error.

If the error names `louiselm-capture 0.1.0`, the running service still uses
Attention interface `1`. Update and restart it as described below, then reopen
`:LouiselmAttention`. If the socket is missing or replies with invalid data,
check that Capture is running with `LOUISELM_ATTENTION_ENABLED=true` and that
Neovim and Capture use the same state directory. Both use
`LOUISELM_CAPTURE_STATE_DIR` when set, otherwise `XDG_STATE_HOME` or
`~/.local/state`. Reopen the inbox to retry.

Retain the previous executable and stop/restart the configured service at a safe
boundary after pending operations finish. Install the verified download at the
existing configured executable path; preserve the service identity, permissions,
environment and data directories. For a user-owned installation, use
`install -m 0755 ./louiselm-capture /exact/configured/path/louiselm-capture` while
the service is stopped. Root-owned deployments require the existing privileged
installation procedure. No release command changes live dotfiles or services.

Check each enabled interface before reloading the plugin. Update the
companion first if needed. Keep package pins, interfaces and persisted
schemas separate. Bump an interface for incompatible changes to its contract.

| Interface | Revision | Where to check |
| --- | --- | --- |
| Capture CLI | 1 | Plugin capture and pairing commands pass `--require-interface=1` before state discovery. |
| Attention socket | 3 | Initial snapshots carry the running daemon's package identity and interfaces. |
| Receiver | 2 | The health response advertises bounded metadata without granting access. |

The phone helpers `phone-control verify` and `phone-control owner-journal`
use their own [versioned messages](phone-control-wire.md#local-controller-channel)
without the CLI flag. Missing, malformed or unsupported metadata stops
the affected client before mutation. Core chat and disabled integrations
remain usable. Recordings and durable Attention state survive refusal.

Attention reports a repeated connection failure once until communication succeeds.
Input and Session actions keep retrying; queued Attention mutations resume when
a compatible companion reconnects. A different failure or a new failure after
recovery is reported again.

Capture checks additionally run `python3 scripts/test-capture-release.py`, the
complete capture Rust and Lua gates, and the existing pinned Release Please
fixtures. Local fixtures prove refusal and retry behavior; hosted PR/event,
download and installed-service acceptance remain distinct.

## Checks and upstream references

Run the local checks from the repository root.

```sh
./scripts/generate-plugin-version --check
python3 scripts/check-release-commits.py
python3 scripts/test-plugin-release.py
python3 scripts/test-gitlab-release-sync.py
```

CI also checks out the Release Please action at its exact commit, installs only its locked production dependencies with scripts
disabled into a temporary directory, then runs
`NODE_PATH=<action-checkout>/node_modules node --test scripts/test-release-please.cjs`.
These are the approved release tool's API fixtures, not another release framework
or a new application dependency. Run the full Lua/generator gates as documented
in [testing](agent-testing.md).

Upstream contracts: [Release Please configuration](https://github.com/googleapis/release-please/blob/v17.6.0/docs/manifest-releaser.md),
[App token action](https://github.com/actions/create-github-app-token/tree/f418cff399f7aef4c2f0ad47e25ca7a6abbdd6fc),
[directory exclusion implementation](https://github.com/googleapis/release-please/blob/v17.6.0/src/util/commit-exclude.ts),
[action credentials](https://github.com/googleapis/release-please-action/tree/45996ed1f6d02564a971a2fa1b5860e934307cf7#github-credentials),
[workflow triggering](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/trigger-a-workflow),
and [immutable releases](https://docs.github.com/en/repositories/releasing-projects-on-github/about-releases).
