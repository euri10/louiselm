# Interactive Demo promotion checklist

Before promotion, run all four journeys and the privacy checks against
the candidate artifact. A failed or pending check blocks deployment.
After deployment, repeat the matrix and privacy checks on the deployed
URL. Record results separately for each stage. Include the URL, artifact
manifest hash, tester, UTC time and evidence link. A passing candidate
cannot certify the deployed site.

## Immutable inputs

| Asset | Version | Commit | Archive SHA256 |
| --- | --- | --- | --- |
| Neovim WASM | `v0.13.0-dev-1531+g48864161cd` | `48864161cd75ae4b58f7af94d6c9add0ba876107` | `851e16a89a159750af9d4d85cc0edcc309090fd9b453c74294bfa1161238e2b2` |
| Snacks | `v2.31.0` | `e6fd58c82f2f3fcddd3fe81703d47d6d48fc7b9f` | `171fa47c5751d07d1e5b2fbde24327e9a94bf84e2ca400601f8ec39699de6cd5` |
| which-key | `v3.17.0` | `fcbf4eea17cb299c02557d576f0d568878e354a4` | `6059cef541dd8d13abb19d6465a76bf447ca23b9b5f17dbbf5a4c251852b9941` |

`demo/assets.lock.json` is authoritative. The build verifies each archive and
license digest and writes hashes for every published demo file to
`demo/asset-manifest.json`. Snacks receives only the two recorded
LuaJIT-to-Neovim OS-check substitutions needed by the WASM build; source-shape
drift fails the build.

The Neovim archive is copied from the recorded upstream asset into the
commit-addressed project package because upstream replaces numeric assets on
every nightly release. CI authenticates with `CI_JOB_TOKEN`; local builds need
`LOUISELM_DEMO_PACKAGE_TOKEN` with package-read access.

### Offline builds

`npm run site:build -- --offline-assets /private/demo-assets` reads every demo
download from that directory, using its lowercase SHA256 as the filename, with
no extension. Supply the original Neovim ZIP, Neovim license, msgpackr archive,
Snacks archive and which-key archive at the digests in `demo/assets.lock.json`.
The latter archives include their licenses, which retain their separate digest
checks. Every selected file must be regular, not a symlink, and match its pin;
missing or changed bytes fail without a download fallback. This mode never
looks up the package token. Already-rendered demo output cannot replace these
original inputs. Running without the option retains online downloading.

The option controls demo assets, not npm or MyST provisioning. Before an offline
build, trusted preparation must also supply the pinned Node/npm/MyST dependencies
and the complete installed theme cache under
`_build/templates/site/<SHA256 of the template URL in myst.yml>`, including its
own dependencies. `myst clean --site --html --yes` preserves that cache while
rebuilding all site content. MyST has no offline switch: use denied external
networking with namespace-local loopback available for its rendering servers.
Keep credentials out of offline builds. Supply missing inputs before retrying.

`npm run site:test` includes an offline builder fixture with synthetic archives
and explicit missing/drifted-input refusals. It needs Python 3 (standard-library
ZIP creation), tar and unzip, and no downloads or credentials. These fixtures
do not certify a real site build or deployed journeys.

## Deployed journey matrix

Copy the matrix for each stage. Leave a row pending until all its checks pass.

| Profile | Language | Result | Evidence |
| --- | --- | --- | --- |
| Core | English | pending | |
| Core | Simplified Chinese | pending | |
| Enhanced | English | pending | |
| Enhanced | Simplified Chinese | pending | |

Both recordings used OpenCode 2.7.0 and Muse Ember 1.1 Free. The browser
connects to no Agent. It runs no calculator code, worker or test. The
Chinese prompts, assignments and replies are translations.

- **Exercise 1** uses the approved excerpts in louiselm-bsca8.2, comment
  11274. English replies are unchanged. We omitted tool details, outer
  prompt whitespace and three stray backticks after the last prompt.
  The Agent read two files. It ran no tests.
- **Exercise 2** uses louiselm-bsca8.3, comment 11280. Check the evidence
  in 11282. Both English prompts are complete. We shortened assignments
  and replies. We left out private details, tool messages and repeated
  checks. In this recording Tests really ran the existing test once on
  the saved fix. It passed. The Coordinator only read reports and files.

Start each row in a fresh browser context.

1. Check the replay label, Model and language. Open the demo with one
   Session and a copy of the broken sample. Try changing the prompt. The
   guide should explain how to try again. No recorded answer should appear.
2. Send the exact prompt shown. **Type it for me** must stop before Enter.
   Check the real diff. Press `d`. Compare the saved bytes with the original.
   At Ready, send the retry. It goes straight to the same review, as it did
   in the recording. Press `a`. Only `left - right` changes to `left + right`.
3. Run `:LouiselmSessionNew`. Send the displayed check in the new Session.
   Read the recorded answer and compare the saved file with the assertion.
   The Agent read both files. It did not run the test.
4. Run `:LouiselmSessionSwitch`. Choose **Fix calculator**. Check that the
   first conversation is intact. The guide should show the result and the
   install link. Choose **Start exercise 2 with a Coordinator**. Check
   that only the Coordinator Chat is open. The fresh calculator subtracts
   again. No report or permission should remain from the first exercise.
5. Read the full four-paragraph prompt. Try changing it. Check for local
   guidance only. Use **Type it for me**, then press Enter. Run
   `:LouiselmReviewAssignments`. Both shortened assignments and the keys
   must be visible. Press `q`. No worker starts. Reopen the review and
   press `R`. No worker starts. Send the original prompt again.
6. Reopen the review. Press `A` to approve both assignments once. The
   Coordinator starts two local replays. Use `:LouiselmSessionSwitch`
   to open **Fix**. Review the diff. Press `a` to allow this edit. Read
   the report. Check that only the minus sign changed.
7. Switch to **Tests**. Review the test command. Press `q`, select
   **Allow once** and press Enter. Read the recorded result. The test
   needed separate permission. The test file must still match the sample.
8. The first wait ended before both reports arrived. Switch back to
   **Coordinator**. Send the second prompt in that same Chat. Check
   the recorded review against the saved file and the unchanged assertion.
   There must still be only three Sessions. Check the install and replay
   actions. Skip must never count as a completed exercise.

Also check these paths on a fresh copy.

1. Try accepting early, rejecting twice and cancelling. Check that no extra
   answer appears. Change either file during review. A stale proposal must
   never overwrite an edit or certify the result.
2. In exercise 2, try the second message before both reports arrive.
   Reject the edit or the command. No missing report may be filled in.
   No final review may appear. Reset with the assignments open and again
   during the replay. Pending decisions must disappear.
3. Reset, replay and change profile. Each starts with one fresh Session and
   the original file. Core uses a numbered selector and never requests
   `vendor-bundle.js`. Enhanced uses Snacks. Check the Session shortcuts
   under `Space l` and confirm `snacks.util.spawn` stays unloaded.
4. Check 1920×1030, 1440×900 and 1280×720. The guide, controls and last
   Neovim row stay visible, even with the long prompt or the final answer.
   Only the editor scrolls. The static fallback may scroll normally.

The required GitLab `playwright` job downloads the candidate `site-build`
artifact and runs the browser suite before `site-deploy` can be started.
It uses the mirrored to-be-continuous component at
`c9ddc28361794d4103989501b6658f47f96236f3` (1.10.0), with the Playwright Test
version in `package.json` and the matching digest-pinned browser image in
`.gitlab-ci.yml`. The component handles npm installation, caching and JUnit
reporting. The job must pass on branch and merge-request pipelines,
including drafts, before deployment.

To run the same check locally against a built artifact:

```bash
npm ci
npx playwright install chromium
npm run site:build
npm run site:test:browser
```

Playwright starts and stops `scripts/serve-demo.mjs` on loopback, serving only
`_build/html` with the isolation headers below. Set `LOUISELM_SITE_ARTIFACT`
to an extracted CI artifact directory when testing a downloaded build.
The tests never use the component's environment URL or the production site.

Each profile and language pair runs both exercises in order without Skip.
Separate layout tests use Skip to measure all seven steps of exercise 1,
all nine steps of exercise 2 and both preview endings at all three sizes.
The full journey also measures the check prompt and both endings.
Other cases cover edited input, keyboard entry, refusal, cancellation,
stale files, privacy, reset, profile changes and unsupported browsers.

Failures exit nonzero and produce JUnit, screenshots and traces under
`reports/`, kept as GitLab artifacts. Keep the deployed journey matrix
pending until each row passes on the deployed route.

## Privacy and fallback audit

- Confirm all runtime requests are same-origin static `GET` requests. After
  entering a unique prompt marker, verify no new request contains it in a URL,
  header or body. Any prompt egress fails this check.
- Confirm the page requests no credentials and reads no Provider token or
  environment value.
- Confirm cookies, `localStorage`, `sessionStorage`, and IndexedDB contain no
  demo state before and after the journey. Check for persistence. Normal
  browser caching of immutable assets is allowed.
- Compare `bundle.js` with the public plugin Lua, Tutor and three sample
  files. Look for private paths, raw captures and credentials.
- Confirm there is no client analytics request or analytics script in the
  artifact.
- Confirm project reads and writes remain under the Neovim WASM in-memory
  filesystem. The demo must have no host filesystem access.
- At a mobile width and again without cross-origin isolation, confirm the
  localized steps for both exercises and the install link are usable and no
  WASM/runtime asset is requested.
- Confirm `/demo/**` responses carry
  `Cross-Origin-Opener-Policy: same-origin` and
  `Cross-Origin-Embedder-Policy: require-corp`.

Stop at either stage on a failed or pending row, changed digest, unexpected
request, retained state, missing fallback or missing security header. Update pins only in a reviewed change and rerun the complete matrix;
never resolve a moving `main`, nightly URL, package registry tag, or CDN asset
at runtime.
