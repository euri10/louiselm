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

For each row, start in a fresh browser context and verify:

1. The summary identifies the guided Agent behavior as scripted, and the
   Neovim conversation retains its scripted-demo labels.
2. An arbitrary non-empty prompt opens the real LouiseLM diff review. Reject
   once and confirm the file is unchanged; retry, accept, and confirm the
   browser-local file now contains `left + right`.
3. Resume the seeded Session, create a Session on the other Agent, switch back,
   inspect the simulated reached limit, edit and submit the Handoff review, and
   return to the retained source Session.
4. Guide progress advances from observed Neovim state. Assisted entry stops
   before Enter; Skip and Reset remain available.
5. Completion names the practiced behaviors. Installation through onboarding
   is the sole primary action; replay and cross-profile replay are secondary.
6. Cross-profile replay returns to step one with one fresh Session. Core uses
   the native numbered selector and never requests `vendor-bundle.js`.
   Enhanced uses the searchable Snacks picker, shows LouiseLM descriptions
   after `Space l`, and never loads `snacks.util.spawn`.
7. The compact guide and complete Neovim panel fit without page scrolling at
   browser content sizes 1920×1030, 1440×900, and 1280×720. Resize while on the
   longest instruction and on completion; confirm all controls and Neovim's
   bottom status line remain visible. Neovim buffer scrolling stays inside
   Neovim. The static mobile/unsupported fallback may scroll normally.

The required GitLab `playwright` job downloads the candidate `site-build`
artifact and runs eight browser tests before `site-deploy` can be started.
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

Each profile and language pair runs two tests against the artifact.

- The journey uses **Type it for me** and Enter, waits for the calculator
  review and the Reject instruction, then rejects and verifies the file is
  unchanged. It retries, accepts the edit, checks the exact file change and
  continues through Resume, Session creation and switching, Limits, Handoff
  and return to the original Session. It reaches completion without Skip.
- The layout test freezes automatic progress and uses Skip to measure all
  11 guide states at all three sizes (132 checks across the four pairs).
  It checks Neovim startup, document overflow, guide controls and grid fit.

Failures exit nonzero and produce JUnit, screenshots and traces under
`reports/`, kept as GitLab artifacts. Keep the deployed journey matrix
pending until each row passes on the deployed route.

## Privacy and fallback audit

- Confirm all runtime requests are same-origin static `GET` requests. After
  entering a unique prompt marker, verify no new request contains it in a URL,
  header, or body: there must be no prompt egress.
- Confirm the page requests no credentials and reads no Provider token or
  environment value.
- Confirm cookies, `localStorage`, `sessionStorage`, and IndexedDB contain no
  demo state before and after the journey: there is no persistence. Normal
  browser caching of immutable assets is allowed.
- Confirm there is no client analytics request or analytics script in the
  artifact.
- Confirm project reads and writes remain under the Neovim WASM in-memory
  filesystem. The demo must have no host filesystem access.
- At a mobile width and again without cross-origin isolation, confirm the
  localized static walkthrough and installation link are usable and that no
  WASM/runtime asset is requested.
- Confirm `/demo/**` responses carry
  `Cross-Origin-Opener-Policy: same-origin` and
  `Cross-Origin-Embedder-Policy: require-corp`.

Stop at either stage on a failed or pending row, changed digest, unexpected
request, retained state, missing fallback or missing security header. Update pins only in a reviewed change and rerun the complete matrix;
never resolve a moving `main`, nightly URL, package registry tag, or CDN asset
at runtime.
