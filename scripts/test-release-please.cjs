// Uses the action's exact locked Release Please library with in-memory GitHub
// history/content fixtures. No network, credentials, PRs, or tags are created.
const assert = require('node:assert/strict');
const {readFileSync, readdirSync, mkdtempSync, rmSync, existsSync, writeFileSync} = require('node:fs');
const {tmpdir} = require('node:os');
const {join} = require('node:path');
const {spawnSync} = require('node:child_process');
const {test} = require('node:test');
const {GitHub, Manifest} = require('release-please');
const {setLogger} = require('release-please/build/src/util/logger');
setLogger({debug() {}, info() {}, warn() {}, error() {}});

const config = JSON.parse(readFileSync('release-please-config.json'));
const releaseSha = 'b'.repeat(40);
async function proposal(message, files, previous = '0.4.2', history = [], previousCapture = '0.0.0', previousAndroid = '0.0.0') {
  const github = {
    repository: {owner: 'fixture', repo: 'plugin'},
    async getFileJson(path) {
      return path === 'release-please-config.json' ? config : {'.': previous, 'capture-service': previousCapture, android: previousAndroid};
    },
    async getFileContentsOnBranch(path) {
      return {parsedContent: readFileSync(path, 'utf8')};
    },
    async *releaseIterator() {
      if (previous !== '0.0.0') yield {tagName: `plugin-v${previous}`, sha: releaseSha};
      if (previousAndroid !== '0.0.0') yield {tagName: `android-v${previousAndroid}`, sha: releaseSha};
      if (previousCapture !== '0.0.0') yield {tagName: `capture-v${previousCapture}`, sha: releaseSha};
    },
    async *tagIterator() {},
    async *mergeCommitIterator(branch, {maxResults}) {
      assert.equal(branch, 'main');
      const commits = [{sha: 'a'.repeat(40), message, files}, ...history];
      if (previous !== '0.0.0') commits.push(
        {sha: releaseSha, message: 'chore: release plugin', files: ['VERSION']},
        {sha: 'c'.repeat(40), message: 'feat: already released', files: ['lua/old.lua']},
      );
      yield* commits.slice(0, maxResults);
    },
  };
  const manifest = await Manifest.fromManifest(github, 'main');
  return manifest.buildPullRequests();
}

test('excluded components and tracker/site directories never bump plugin', async () => {
  for (const directory of config.packages['.']['exclude-paths']) {
    const candidates = await proposal('feat!: other component', [`${directory}/file`]);
    assert.deepEqual(candidates.filter(candidate => candidate.headRefName.endsWith('components--plugin')), [], directory);
  }
  assert.deepEqual(await proposal('build(site): update tooling', ['package.json']), []);
  assert.deepEqual(await proposal('chore: update receiver installer', ['scripts/install-capture-service']), []);
});

test('capture-only change proposes its own Cargo release with no plugin bump', async () => {
  const candidates = await proposal('fix: accept capture input', ['capture-service/src/cli.rs']);
  assert.equal(candidates.length, 1);
  const candidate = candidates[0];
  assert.match(candidate.headRefName, /components--capture$/);
  assert.equal(candidate.version.toString(), '0.1.0');
  const updated = Object.fromEntries(candidate.updates.map(update => [
    update.path, update.updater.updateContent(existsSync(update.path) ? readFileSync(update.path, 'utf8') : ''),
  ]));
  assert.match(updated['capture-service/Cargo.toml'], /version = "0.1.0"/);
  assert.match(updated['capture-service/Cargo.lock'], /name = "louiselm-capture"\nversion = "0.1.0"/);
  assert.equal(JSON.parse(updated['.release-please-manifest.json'])['capture-service'], '0.1.0');
  assert.equal(updated.VERSION, undefined);
  for (const [message, expected] of [['fix: repair capture', '0.2.1'], ['feat: extend capture', '0.3.0'], ['feat!: change capture interface', '0.3.0']]) {
    const next = await proposal(message, ['capture-service/src/cli.rs'], '0.4.2', [], '0.2.0');
    assert.equal(next.length, 1);
    assert.equal(next[0].version.toString(), expected);
    assert.match(next[0].headRefName, /components--capture$/);
  }
});

test('Android-only change proposes only its own version file, changelog and manifest entry', async () => {
  for (const [message, previous, expected] of [
    ['feat: show the version', '0.0.0', '0.1.0'], ['fix: repair the app', '0.2.0', '0.2.1'],
    ['feat: extend the app', '0.2.4', '0.3.0'], ['feat!: change the pairing', '0.2.0', '0.3.0'],
  ]) {
    const candidates = await proposal(message, ['android/app/src/main/AndroidManifest.xml'], '0.4.2', [], '0.2.0', previous);
    assert.equal(candidates.length, 1);
    assert.equal(candidates[0].version.toString(), expected);
    assert.match(candidates[0].headRefName, /components--android$/);
    const updated = Object.fromEntries(candidates[0].updates.map(update => [update.path, update.updater.updateContent(
      existsSync(update.path) ? readFileSync(update.path, 'utf8') : '')]));
    assert.deepEqual(Object.keys(updated).sort(), ['.release-please-manifest.json', 'android/CHANGELOG.md', 'android/VERSION']);
    assert.equal(updated['android/VERSION'].trim(), expected);
    assert.equal(JSON.parse(updated['.release-please-manifest.json']).android, expected);
  }
});

test('plugin and intentional shared changes select patch/minor, never automatic 1.0', async () => {
  for (const [message, version] of [
    ['fix: correct initialization', '0.4.3'],
    ['feat: add capability', '0.5.0'],
    ['feat!: change interface\n\nBREAKING CHANGE: update the enabled capture companion.', '0.5.0'],
  ]) {
    const [candidate] = await proposal(message, ['lua/louiselm/acp/init.lua', 'capture-service/src/lib.rs']);
    assert.equal(candidate.version.toString(), version);
    assert.match(candidate.headRefName, /components--plugin$/);
    assert.match(candidate.body.toString(), new RegExp(version.replaceAll('.', '\\.')));
    if (message.includes('BREAKING')) assert.match(candidate.body.toString(), /update the enabled capture companion/);
  }
  assert.equal((await proposal('fix: explain installation', ['README.md']))[0].version.toString(), '0.4.3');
  assert.equal((await proposal('feat!: alpha breaking change', ['lua/x.lua'], '0.99.9'))[0].version.toString(), '0.100.0');
});

test('first release is explicit and projection survives the real updaters', async () => {
  const [candidate] = await proposal('feat: release plugin', ['lua/x.lua'], '0.0.0');
  assert.equal(candidate.version.toString(), '0.1.0');
  const updated = Object.fromEntries(candidate.updates.map(update => [
    update.path, update.updater.updateContent(readFileSync(update.path, 'utf8')),
  ]));
  assert.equal(updated.VERSION.trim(), '0.1.0');
  assert.equal(JSON.parse(updated['.release-please-manifest.json'])['.'], '0.1.0');
  assert.equal(updated['lua/louiselm/version.lua'], readFileSync('lua/louiselm/version.lua', 'utf8').replace(/version = "[^"]+"/, 'version = "0.1.0"'));
  assert.match(updated['CHANGELOG.md'], /0\.1\.0/);
  assert.match(candidate.body.toString(), /release plugin/);
});

test('first release reaches root beyond 1000 commits and the former audit cutoff', async () => {
  const history = Array.from({length: 1100}, (_, i) => ({
    sha: i.toString(16).padStart(40, '0'), message: 'chore: record work', files: ['README.md'],
  }));
  history.splice(50, 0, {
    sha: 'c905fdafa60370d1a07e6853bba741cce9da9870',
    message: 'fix: change at former cutoff', files: ['lua/old.lua'],
  });
  history.push({sha: 'd'.repeat(40), message: 'feat: earliest plugin feature', files: ['lua/first.lua']});
  const [candidate] = await proposal('fix: recent change', ['lua/x.lua'], '0.0.0', history);
  assert.equal(candidate.version.toString(), '0.1.0');
  const changelog = candidate.updates.find(update => update.path === 'CHANGELOG.md').updater.updateContent('');
  assert.match(changelog, /recent change/);
  assert.match(changelog, /change at former cutoff/);
  assert.match(changelog, /earliest plugin feature/);
});

test('subsequent releases stop at the last real plugin release', async () => {
  const [candidate] = await proposal('fix: recent change', ['lua/x.lua']);
  assert.equal(candidate.version.toString(), '0.4.3');
  assert.match(candidate.body.toString(), /recent change/);
  assert.doesNotMatch(candidate.body.toString(), /already released/);
});

test('merged PR prepares a draft at the exact approved SHA without an early tag', async () => {
  const [proposalPr] = await proposal('feat: release plugin', ['lua/x.lua'], '0.0.0');
  const sha = 'c'.repeat(40);
  const github = {
    repository: {owner: 'fixture', repo: 'plugin'},
    async getFileJson(path) {
      return path === 'release-please-config.json' ? config : {'.': '0.1.0'};
    },
    async *pullRequestIterator() {
      yield {
        number: 4, sha, title: proposalPr.title.toString(), body: proposalPr.body.toString(),
        headBranchName: proposalPr.headRefName, baseBranchName: 'main', labels: ['autorelease: pending'],
      };
    },
  };
  const manifest = await Manifest.fromManifest(github, 'main');
  const [candidate] = await manifest.buildReleases();
  assert.equal(candidate.sha, sha);
  assert.equal(candidate.tag.toString(), 'plugin-v0.1.0');
  assert.equal(candidate.draft, true);
  assert.notEqual(candidate.forceTag, true);
  assert.equal(candidate.prerelease, true);
});

test('connection closure escapes the pinned history reader without a retry', async () => {
  // Run 37630077454, job 112821727120: "release-please failed: other side closed".
  // The run exposes the message; the fetch rejection below is synthetic.
  let requests = 0;
  const github = await GitHub.create({
    owner: 'fixture', repo: 'plugin', defaultBranch: 'main',
    async fetch() {
      requests++;
      throw new TypeError('fetch failed', {cause: new Error('other side closed')});
    },
  });
  await assert.rejects(github.mergeCommitIterator('main').next(), {
    message: 'other side closed', status: 500,
  });
  assert.equal(requests, 1);
});

test('release actions pin full commits with version comments for Dependabot', () => {
  const yaml = require('js-yaml');
  const source = readFileSync('.github/workflows/release-please.yml', 'utf8');
  const jobs = Object.values(yaml.load(source).jobs);
  // YAML aliases share step objects. Count each declaration once, including repeated uses of one action.
  const steps = new Set(jobs.flatMap(job => [job, ...(job.steps ?? [])]));
  const uses = [...steps].filter(step => 'uses' in step).map(step => step.uses);
  const pinned = /^ *(?:- +)?uses: ([\w.-]+\/[\w./-]+@[a-f0-9]{40}) # v\d+\.\d+\.\d+$/gm;
  assert.ok(uses.length);
  assert.deepEqual([...source.matchAll(pinned)].map(match => match[1]).sort(), uses.sort());

  const {updates} = yaml.load(readFileSync('.github/dependabot.yml', 'utf8'));
  assert.ok(updates.some(update => update['package-ecosystem'] === 'github-actions' && update.directory === '/'));
});

test('workflow retains ordinary bot-PR CI and guards publication separately', () => {
  const yaml = require('js-yaml'); // already in the pinned tool's lockfile
  const workflow = yaml.load(readFileSync('.github/workflows/release-please.yml', 'utf8'));
  const ci = yaml.load(readFileSync('.github/workflows/ci.yml', 'utf8'));
  const pin = 'googleapis/release-please-action@45996ed1f6d02564a971a2fa1b5860e934307cf7';
  assert.equal(require('release-please/package.json').version, '17.6.0');
  assert.ok(ci.on.pull_request);
  assert.ok(ci.jobs['plugin-release-contract']);
  const contractSteps = ci.jobs['plugin-release-contract'].steps;
  assert.equal(contractSteps.find(step => step.uses?.startsWith('actions/setup-node@')).with['node-version'], '24');
  assert.ok(contractSteps.some(step => step.run?.includes(`checkout --quiet ${pin.split('@')[1]}`)));
  assert.equal(ci.permissions.contents, 'read');
  assert.deepEqual(workflow.on.workflow_run.workflows, ['CI']);
  assert.equal(workflow.concurrency['cancel-in-progress'], false);
  assert.equal(workflow.concurrency.group,
    "${{ github.ref == 'refs/heads/main' && (github.event_name == 'workflow_dispatch' || " +
    "(github.event.workflow_run.event == 'push' && github.event.workflow_run.head_repository.full_name == github.repository)) " +
    "&& 'plugin-releases' || 'plugin-releases-skipped' }}");
  const {plugin, capture} = workflow.jobs;
  assert.equal(plugin.env.COMPONENT, 'plugin');
  assert.equal(capture.env.COMPONENT, 'capture');
  assert.deepEqual(plugin.steps, capture.steps);
  assert.deepEqual(plugin.outputs, capture.outputs);
  assert.equal(plugin.if, capture.if);
  assert.equal(plugin.needs, 'supersession');
  assert.equal(capture.needs, 'supersession');
  assert.match(plugin.if, /github.ref == 'refs\/heads\/main'/);
  assert.match(plugin.if, /github.repository == 'euri10\/louiselm'/);
  assert.match(plugin.if, /workflow_run.event == 'push'/);
  assert.match(plugin.if, /workflow_run.head_repository.full_name == github.repository/);
  assert.doesNotMatch(plugin.if, /conclusion == 'success'/);
  assert.equal(workflow.env.CI_RUN_ID, '${{ github.event.workflow_run.id || inputs.ci_run_id }}');
  assert.equal(workflow.env.TRIGGER_SHA, '${{ github.event.workflow_run.head_sha }}');
  assert.equal(workflow.env.TRIGGER_ATTEMPT, '${{ github.event.workflow_run.run_attempt }}');
  // Android uses the same release steps, but only this job chain ever signs.
  const {android, 'android-build': build, 'android-sign': signing} = workflow.jobs;
  assert.equal(android.env.COMPONENT, 'android');
  assert.deepEqual(android.steps, plugin.steps);
  assert.equal(android.if.replace(" vars.ANDROID_RELEASES_ENABLED == 'true' &&", ''), plugin.if);
  assert.match(android.if, /vars\.ANDROID_RELEASES_ENABLED == 'true'/);
  assert.deepEqual(build.permissions, {contents: 'read'});
  assert.equal(build.environment, undefined);
  assert.equal(build.steps[0].with.ref, '${{ needs.android.outputs.unsigned }}');
  assert.equal(signing.environment, 'android-release');
  assert.deepEqual(signing.needs, ['android', 'android-build']);
  assert.match(signing.if, /needs\.android-build\.result == 'success'/);
  assert.ok(!signing.steps.some(step => /gradle/i.test(step.run ?? '')));
  for (const [name, job] of Object.entries(workflow.jobs)) {
    const holders = job.steps.filter(step => JSON.stringify(step).includes('secrets.ANDROID_'));
    assert.deepEqual(holders.map(step => step.id), name === 'android-sign' ? ['publish'] : []);
  }
  const steps = plugin.steps;
  const token = steps.find(step => step.id === 'release-token');
  assert.equal(token?.uses, 'actions/create-github-app-token@f418cff399f7aef4c2f0ad47e25ca7a6abbdd6fc');
  assert.deepEqual(token.with, {
    'client-id': '${{ secrets.RELEASE_PLEASE_APP_ID }}',
    'private-key': '${{ secrets.RELEASE_PLEASE_APP_PRIVATE_KEY }}',
    'permission-contents': 'write',
    'permission-issues': 'write',
    'permission-pull-requests': 'write',
  }); // Default token scope is this repository; default cleanup revokes it.
  const settingsToken = steps.find(step => step.id === 'immutability-token');
  assert.equal(settingsToken?.uses, token.uses);
  assert.deepEqual(settingsToken.with, {
    'client-id': '${{ secrets.RELEASE_PLEASE_APP_ID }}',
    'private-key': '${{ secrets.RELEASE_PLEASE_APP_PRIVATE_KEY }}',
    'permission-administration': 'read',
  });
  assert.match(plugin.if, /vars\.PLUGIN_RELEASES_ENABLED == 'true'/);
  assert.equal(steps.find(step => step.uses?.startsWith('actions/checkout@')).with.ref, 'main');
  assert.equal(steps.find(step => step.uses?.startsWith('actions/checkout@')).with['persist-credentials'], false);
  const tool = steps.find(step => step.with?.repository === 'googleapis/release-please-action');
  assert.equal(tool.with.ref, pin.split('@')[1]);
  assert.equal(tool.with['persist-credentials'], false);
  assert.ok(steps.some(step => step.run?.includes('npm ci') && step.run.includes('--ignore-scripts')));
  const byId = id => steps.find(step => step.id === id);
  const check = byId('eligible');
  assert.ok(steps.indexOf(check) < steps.indexOf(token));
  assert.match(check.run, /--check-push/);
  const actions = steps.filter(step => step.run?.includes('node scripts/release-component.cjs'));
  assert.equal(actions.length, 3);
  for (const action of actions) {
    assert.equal(action.env.RELEASE_TOKEN, '${{ steps.release-token.outputs.token }}');
    assert.equal(action.env.CHECKED_SHA, '${{ steps.eligible.outputs.sha }}');
    assert.ok(steps.indexOf(token) < steps.indexOf(action));
  }
  assert.match(actions[0].run, /release-component.cjs draft/);
  assert.match(actions[1].run, /release-component.cjs propose/);
  assert.equal(actions[1].if, "steps.pending.outputs.ready == 'true'");
  assert.equal(actions[1].id, 'proposals');
  assert.equal(actions[1]['continue-on-error'], true);
  assert.equal(actions[2].if, "steps.proposals.outcome == 'failure'");
  assert.equal(actions[2].run, actions[1].run);
  assert.deepEqual(actions[2].env, actions[1].env);
  assert.notEqual(actions[2]['continue-on-error'], true);
  assert.ok(steps.indexOf(byId('recovered')) < steps.indexOf(actions[0]));
  assert.ok(steps.indexOf(byId('published')) > steps.indexOf(actions[0]));
  assert.ok(steps.indexOf(byId('published')) < steps.indexOf(actions[1]));
  for (const step of [byId('recovered'), byId('published')]) {
    assert.ok(steps.indexOf(settingsToken) < steps.indexOf(step));
    assert.equal(step.env.GH_TOKEN, '${{ github.token }}');
    assert.equal(step.env.GH_IMMUTABILITY_TOKEN, '${{ steps.immutability-token.outputs.token }}');
    assert.match(step.run, /--metadata-file/);
    assert.match(step.run, /--component "\$COMPONENT"/);
  }
  const sync = workflow.jobs['gitlab-sync'];
  assert.deepEqual(sync.needs, ['plugin', 'capture', 'android', 'android-sign']);
  assert.match(sync.if, /!cancelled\(\).*needs\.plugin\.outputs\.metadata.*needs\.capture\.outputs\.metadata/);
  assert.deepEqual(sync.permissions, {contents: 'read'});
  assert.equal(sync.steps[0].with.ref, '${{ needs.plugin.outputs.workflow_sha || needs.capture.outputs.workflow_sha || needs.android.outputs.workflow_sha }}');
  assert.equal(sync.steps[0].with['persist-credentials'], false);
  assert.equal(plugin.outputs.metadata, '${{ steps.published.outputs.metadata || steps.recovered.outputs.metadata }}');
  assert.equal(plugin.outputs.workflow_sha, '${{ steps.source.outputs.sha }}');
  assert.ok(ci.jobs['plugin-release-contract'].steps.some(step => step.run?.includes('scripts/test-gitlab-release-sync.py')));
  const syncStep = sync.steps[2];
  assert.equal(syncStep.env.RELEASE_METADATA, '${{ steps.records.outputs.metadata }}');
  assert.equal(syncStep.env.GITLAB_SYNC_KEY, '${{ secrets.GITLAB_RELEASE_SYNC_SSH_KEY }}');
  assert.equal(syncStep.env.GITLAB_SYNC_KNOWN_HOSTS, '${{ vars.GITLAB_RELEASE_SYNC_KNOWN_HOSTS }}');
  assert.match(syncStep.run, /StrictHostKeyChecking=yes/);
  assert.match(syncStep.run, /--source https:\/\/github\.com\/euri10\/louiselm\.git/);
  assert.match(syncStep.run, /--destination git@gitlab\.bartab\.fr:oss-public\/louiselm\.git/);
});

test('sync workflow reports missing credentials without running Git or exposing the key', () => {
  const yaml = require('js-yaml');
  const workflow = yaml.load(readFileSync('.github/workflows/release-please.yml', 'utf8'));
  const script = workflow.jobs['gitlab-sync'].steps[2].run;
  for (const [key, knownHosts, message] of [
    ['', '', 'dedicated SSH key'],
    ['private-key-fixture', '', 'verified SSH host key'],
  ]) {
    const run = spawnSync('bash', ['-e', '-c', script], {
      encoding: 'utf8', env: {...process.env, GITLAB_SYNC_KEY: key, GITLAB_SYNC_KNOWN_HOSTS: knownHosts},
    });
    assert.notEqual(run.status, 0);
    assert.match(run.stderr, new RegExp(message));
    assert.doesNotMatch(run.stderr + run.stdout, /private-key-fixture/);
  }
});

test('sync workflow confines and removes its credential files', () => {
  const yaml = require('js-yaml');
  const workflow = yaml.load(readFileSync('.github/workflows/release-please.yml', 'utf8'));
  const script = workflow.jobs['gitlab-sync'].steps[2].run;
  const directory = mkdtempSync(join(tmpdir(), 'release-credential-'));
  try {
    const stub = `python3() {
      [[ "\${GITLAB_SYNC_KEY-unset}" == unset && "\${GITLAB_SYNC_KNOWN_HOSTS-unset}" == unset ]]
      [[ "$GIT_SSH_COMMAND" == *StrictHostKeyChecking=yes* ]]
      [[ "$(stat -c %a "$RUNNER_TEMP"/gitlab-sync.*/key)" == 600 ]]
      [[ "$(stat -c %a "$RUNNER_TEMP"/gitlab-sync.*/known_hosts)" == 600 ]]
      [[ "$1" == scripts/sync-gitlab-release.py && "$2" == --source && "$4" == --destination ]]
      read -r metadata || [[ -n "$metadata" ]]
      [[ "$metadata" == "$RELEASE_METADATA" ]]
    }\n`;
    const run = spawnSync('bash', ['-e', '-c', stub + script], {
      encoding: 'utf8', env: {...process.env, RUNNER_TEMP: directory, RELEASE_METADATA: '[]',
        GITLAB_SYNC_KEY: 'private-key-fixture', GITLAB_SYNC_KNOWN_HOSTS: 'verified-host-fixture'},
    });
    assert.equal(run.status, 0, run.stderr);
    assert.deepEqual(readdirSync(directory), []);
    assert.doesNotMatch(run.stdout + run.stderr, /private-key-fixture/);
  } finally {
    rmSync(directory, {recursive: true, force: true});
  }
});

test('publication step passes both exact metadata files to the sync job', () => {
  const yaml = require('js-yaml');
  const workflow = yaml.load(readFileSync('.github/workflows/release-please.yml', 'utf8'));
  const publish = workflow.jobs.plugin.steps.find(step => step.id === 'published').run;
  assert.equal(publish, workflow.jobs.plugin.steps.find(step => step.id === 'recovered').run);
  const records = workflow.jobs['gitlab-sync'].steps[1];
  assert.equal(records.env.PLUGIN_METADATA, "${{ needs.plugin.outputs.metadata || '[]' }}");
  assert.equal(records.env.CAPTURE_METADATA, "${{ needs.capture.outputs.metadata || '[]' }}");
  assert.equal(records.env.ANDROID_METADATA,
    "${{ needs.android-sign.outputs.metadata || needs.android.outputs.metadata || '[]' }}");
  assert.equal(workflow.jobs.android.outputs.unsigned,
    '${{ steps.published.outputs.unsigned || steps.recovered.outputs.unsigned }}');
  const directory = mkdtempSync(join(tmpdir(), 'release-metadata-'));
  const plugin = [{component: 'plugin', version: '0.1.0', tag: 'plugin-v0.1.0', sha: 'a'.repeat(40), release_id: 7}];
  const capture = [{component: 'capture', version: '0.2.0', tag: 'capture-v0.2.0', sha: 'a'.repeat(40), release_id: 8}];
  try {
    const stub = `python3() {
      local output='' component='plugin'
      while (($#)); do
        case "$1" in --metadata-file) output="$2"; shift ;; --component) component="$2"; shift ;; esac
        shift
      done
      if [[ "$component" == capture ]]; then printf '%s' "$CAPTURE_METADATA" > "$output";
      else printf '%s' "$PLUGIN_METADATA" > "$output"; fi
      echo 'noisy publisher output is not metadata'
    }\n`;
    for (const [left, right] of [[plugin, capture], [plugin, []], [[], capture], [[], []]]) {
      const env = {...process.env, RUNNER_TEMP: directory, REPOSITORY: 'fixture', CI_RUN_ID: '10',
        PLUGIN_METADATA: JSON.stringify(left), CAPTURE_METADATA: JSON.stringify(right), ANDROID_METADATA: '[]'};
      for (const [component, expected] of [['plugin', left], ['capture', right]]) {
        const output = join(directory, component + left.length + right.length);
        const run = spawnSync('bash', ['-e', '-c', stub + publish], {
          encoding: 'utf8', env: {...env, COMPONENT: component, GITHUB_OUTPUT: output},
        });
        assert.equal(run.status, 0, run.stderr);
        if (!expected.length) assert.equal(existsSync(output), false);
        else assert.equal(readFileSync(output, 'utf8').trim(), 'metadata=' + JSON.stringify(expected));
      }
      const output = join(directory, 'combined' + left.length + right.length);
      const run = spawnSync('bash', ['-e', '-c', records.run], {encoding: 'utf8', env: {...env, GITHUB_OUTPUT: output}});
      assert.equal(run.status, 0, run.stderr);
      assert.deepEqual(JSON.parse(readFileSync(output, 'utf8').trim().slice('metadata='.length)), [...left, ...right]);
    }
    // An unsigned Android draft names its commit for the signing chain and is never sent to GitLab.
    const app = {component: 'android', version: '0.3.0', tag: 'android-v0.3.0', sha: 'c'.repeat(40), release_id: 9};
    for (const [record, expected] of [[{...app, pending: true}, 'unsigned=' + app.sha], [app, 'metadata=' + JSON.stringify([app])]]) {
      const output = join(directory, 'android' + Boolean(record.pending));
      const run = spawnSync('bash', ['-e', '-c', stub + publish], {encoding: 'utf8', env: {...process.env,
        RUNNER_TEMP: directory, REPOSITORY: 'fixture', CI_RUN_ID: '10', COMPONENT: 'android',
        PLUGIN_METADATA: JSON.stringify([record]), GITHUB_OUTPUT: output}});
      assert.equal(run.status, 0, run.stderr);
      assert.equal(readFileSync(output, 'utf8').trim(), expected);
    }
  } finally {
    rmSync(directory, {recursive: true, force: true});
  }
});

test('draft gate executes pagination filtering and fails closed on API errors', () => {
  const yaml = require('js-yaml');
  const workflow = yaml.load(readFileSync('.github/workflows/release-please.yml', 'utf8'));
  const script = workflow.jobs.plugin.steps.find(step => step.id === 'pending').run;
  const directory = mkdtempSync(join(tmpdir(), 'release-drafts-'));
  try {
    for (const [pages, expected] of [
      [[[]], 'true'],
      [[[{draft: false, tag_name: 'plugin-v0.1.0'}, {draft: true, tag_name: 'capture-v0.1.0'}]], 'true'],
      [[[], [{draft: true, tag_name: 'plugin-v0.1.0'}]], 'false'],
    ]) {
      const output = join(directory, expected + '.output');
      const run = spawnSync('bash', ['-e', '-c', 'gh() { printf "%s\\n" "$RELEASE_PAGES"; }\n' + script], {
        encoding: 'utf8',
        env: {...process.env, REPOSITORY: 'fixture/plugin', COMPONENT: 'plugin', RELEASE_PAGES: JSON.stringify(pages), GITHUB_OUTPUT: output},
      });
      assert.equal(run.status, 0, run.stderr);
      assert.equal(readFileSync(output, 'utf8').trim().split('\n').at(-1), `ready=${expected}`);
    }
    for (const api of ['gh() { return 1; }', 'gh() { printf "invalid JSON"; }']) {
      const run = spawnSync('bash', ['-e', '-c', api + '\n' + script], {
        encoding: 'utf8', env: {...process.env, REPOSITORY: 'fixture/plugin', COMPONENT: 'plugin', GITHUB_OUTPUT: join(directory, 'failure.output')},
      });
      assert.notEqual(run.status, 0);
      assert.equal(existsSync(join(directory, 'failure.output')), false);
    }
  } finally {
    rmSync(directory, {recursive: true, force: true});
  }
});

test('CI classifies every displayed check and separates shared interfaces from component builds', () => {
  const {jobs, on} = require('js-yaml').load(readFileSync('.github/workflows/ci.yml', 'utf8'));
  for (const id of ['plugin-release-contract', 'public-site', 'plugin-version', 'capture-release']) {
    assert.equal(jobs[id].steps[0].with?.ref, '${{ github.event.pull_request.head.sha || github.sha }}', id);
  }
  const commands = id => jobs[id].steps.map(step => step.run).join('\n');
  assert.match(commands('qualification-preview'), /test-qualification-preview.py/);
  assert.ok(Object.hasOwn(on, 'workflow_dispatch'));
  assert.match(commands('phone-integration'), /LOUISELM_TEST_ANDROID=1/);
  assert.match(commands('capture-neovim'), /for spec in real_verifier [^;]*; do\n +\.\/scripts\/test-lua "tests\/phone_control\/\$\{spec\}_spec\.lua"/);
  assert.match(commands('capture-neovim'), /test-phone-gate-order.py/);
  assert.match(commands('public-site'), /npm run site:test/);
  assert.match(commands('capture-release'), /test-capture-release.py/);
  assert.match(commands('plugin-version'), /generate-plugin-version --check/);
  assert.deepEqual(jobs.test.strategy.matrix, {neovim: ['stable', 'nightly']});
  // A matrix job shows one check per entry, named by its only placeholder.
  const displayed = ({name, strategy}) => {
    if (!strategy) return [name];
    const [placeholder, key] = name.match(/\$\{\{ matrix\.(\w+) \}\}/);
    const values = strategy.matrix[key] ?? strategy.matrix.include.map(entry => entry[key]);
    return values.map(value => name.replace(placeholder, value));
  };
  const names = Object.values(jobs).flatMap(displayed);
  const parts = jobs['phone-integration'].strategy.matrix.part;
  assert.equal(parts.length, 5);
  const groups = spawnSync('python3', ['-c',
    'import runpy; print(*runpy.run_path("scripts/test-capture-isolated.py")["PHONE"], sep="\\n")',
  ], {encoding: 'utf8'});
  assert.equal(groups.status, 0, groups.stderr);
  assert.deepEqual([...parts].sort(), groups.stdout.trim().split('\n').sort());
  assert.equal(displayed(jobs.android).length, 3);
  const owners = JSON.parse(readFileSync('scripts/release-checks.json'));
  assert.deepEqual([...new Set(Object.values(owners).flat())].sort(), ['android', 'capture', 'plugin']);
  assert.deepEqual(names.sort(), Object.keys(owners).sort());
  for (const [id, components] of Object.entries({
    'capture-service': ['capture'], android: ['android'],
    'qualification-preview': [], 'usage-cli': [],
    'phone-integration': ['plugin', 'capture', 'android'], 'capture-neovim': ['plugin', 'capture'],
    'plugin-release-contract': ['plugin', 'capture', 'android'],
  })) for (const name of displayed(jobs[id])) assert.deepEqual(owners[name], components, name);
});

test('only main seeds Gradle tools and fork builds never restore them', () => {
  const {jobs} = require('js-yaml').load(readFileSync('.github/workflows/ci.yml', 'utf8'));
  const reader = jobs['phone-integration'].steps.find(step => step.id === 'gradle-tools');
  const writer = jobs.android.steps.find(step => step.with?.key === reader.with.key);
  assert.equal(writer.if, "matrix.part == 'Gradle isolation' && github.event_name == 'push' && github.ref == 'refs/heads/main'");
  assert.equal(reader.if, "matrix.part != 'Gradle isolation' && (github.event_name == 'push' || github.event.pull_request.head.repo.full_name == github.repository)");
  assert.match(writer.uses, /^actions\/cache@[a-f0-9]{40}$/);
  assert.match(reader.uses, /^actions\/cache\/restore@[a-f0-9]{40}$/);
  assert.deepEqual(jobs.android.steps.find(step => step.id === reader.id), reader);
  assert.deepEqual(reader.with, writer.with);
  assert.equal(writer.with['lookup-only'], "${{ matrix.part == 'Gradle isolation' }}");
  assert.deepEqual(writer.with.path.trim().split('\n'), [
    '~/.gradle/caches/*/kotlin-dsl', '~/.gradle/caches/*/transforms', '!~/.gradle/caches/**/*.lock',
  ]);
});

test('phone jobs restore one SDK, fall back on a miss and reject a corrupt hit', () => {
  const {jobs} = require('js-yaml').load(readFileSync('.github/workflows/ci.yml', 'utf8'));
  const steps = jobs['phone-integration'].steps;
  const sdk = steps.find(step => step.id === 'phone-sdk');
  assert.match(sdk.uses, /^actions\/cache\/restore@[a-f0-9]{40}$/);
  const writer = jobs.android.steps.find(step => step.with?.key === sdk.with.key);
  assert.match(writer.uses, /^actions\/cache@[a-f0-9]{40}$/);
  assert.deepEqual(writer.with, sdk.with);
  assert.match(writer.if, /github\.event_name == 'push' && github\.ref == 'refs\/heads\/main'/);
  assert.equal(sdk.with['lookup-only'], "${{ github.job == 'android' }}");
  assert.equal(steps.find(step => step.name === 'Restore Robolectric SDKs').if,
    "steps.phone-sdk.outputs.cache-hit != 'true'");
  const verify = steps.find(step => step.name === 'Verify Robolectric SDKs');
  const directory = mkdtempSync(join(tmpdir(), 'phone-sdk-'));
  try {
    assert.match(sdk.with.path, /^\$\{\{ runner\.temp \}\}\/robolectric\/android-all-instrumented-11-[\w.-]+\.jar$/);
    const jar = sdk.with.path.replace('${{ runner.temp }}', directory);
    const run = spawnSync('bash', ['-e', '-c', `
      timeout() { exit 99; }
      mkdir "$RUNNER_TEMP/robolectric"
      echo corrupt > "$JAR"
      ${verify.run}
    `], {encoding: 'utf8', env: {PATH: process.env.PATH, GITHUB_JOB: 'phone-integration', RUNNER_TEMP: directory, JAR: jar}});
    assert.equal(run.status, 1, run.stderr);
    assert.ok(run.stdout.includes(`${jar}: FAILED`), run.stdout);
  } finally {
    rmSync(directory, {recursive: true, force: true});
  }
});

test('phone preparation waits for both builds and reports either failure', () => {
  const {jobs} = require('js-yaml').load(readFileSync('.github/workflows/ci.yml', 'utf8'));
  const prepare = jobs['phone-integration'].steps.find(step => step.run?.includes('cargo test')).run;
  const directory = mkdtempSync(join(tmpdir(), 'phone-preparation-'));
  try {
    const stubs = `
      mkdir -p android capture-service "$GRADLE_USER_HOME/init.d"
      rustup() { :; }
      cargo() { echo "cargo $1"; [[ "$FAIL" != "$1" ]]; }
      function ./gradlew() {
        local test=\${!#} results=app/build/test-results/testDebugUnitTest
        echo "gradle $test"
        [[ "$FAIL" != gradle ]] || return 1
        mkdir -p "$results"
        echo 'tests="5" skipped="0" failures="0" errors="0"' > "$results/TEST-$test.xml"
      }
    `;
    for (const FAIL of ['', 'build', 'test', 'gradle']) {
      const run = spawnSync('bash', ['-e', '-c', stubs + prepare], {
        cwd: directory, encoding: 'utf8',
        env: {PATH: process.env.PATH, FAIL, GRADLE_USER_HOME: directory, RUNNER_TEMP: directory},
      });
      assert.equal(run.status, FAIL ? 1 : 0, run.stderr);
      assert.match(run.stdout, /cargo build/);
      assert.match(run.stdout, /gradle dev\.louiselm\.capture\.ProtocolTest/);
      if (FAIL !== 'build') assert.match(run.stdout, /cargo test/);
      if (FAIL !== 'gradle') assert.match(run.stdout, /gradle dev\.louiselm\.capture\.PhoneControlDiscoveryReplyTest/);
    }
  } finally {
    rmSync(directory, {recursive: true, force: true});
  }
});

test('a pending peer PR cannot suppress a checked proposal or become its draft', async () => {
  const {runComponent} = require('./release-component.cjs');
  const sha = 'a'.repeat(40);
  const candidates = await proposal('fix: shared', ['lua/x.lua', 'capture-service/src/lib.rs']);
  assert.equal(candidates.length, 2);
  for (const component of ['plugin', 'capture']) {
    const branch = 'release-please--branches--main--components--' + component;
    const writes = [];
    let main = sha;
    let merged = candidates.filter(pr => pr.headRefName !== branch);
    const github = {
      octokit: {git: {async getRef({ref}) {
        assert.equal(ref, 'heads/main');
        return {data: {object: {sha: main}}};
      }}},
      repository: {owner: 'fixture', repo: 'plugin'},
      async getFileJson(path) {
        return path === 'release-please-config.json' ? config : {'.': '0.4.2', 'capture-service': '0.0.0'};
      },
      async getFileContentsOnBranch(path) { return {parsedContent: readFileSync(path, 'utf8')}; },
      async *releaseIterator() { yield {tagName: 'plugin-v0.4.2', sha: releaseSha}; },
      async *tagIterator() {},
      async *mergeCommitIterator() {
        yield {sha, message: 'fix: shared', files: ['lua/x.lua', 'capture-service/src/lib.rs']};
        yield {sha: releaseSha, message: 'chore: release plugin', files: ['VERSION']};
      },
      async *pullRequestIterator(base, status) {
        assert.equal(base, 'main');
        if (status === 'MERGED') for (const pr of merged) yield {
          number: 4, sha, title: pr.title.toString(), body: pr.body.toString(),
          headBranchName: pr.headRefName, baseBranchName: 'main', labels: ['autorelease: pending'],
        };
      },
      async createPullRequest(pr) { writes.push(pr.headBranchName); return pr; },
      async createRelease(release, options) {
        assert.equal(options.draft, true);
        assert.notEqual(options.forceTag, true);
        writes.push(release.tag.toString());
        return {tagName: release.tag.toString()};
      },
      async commentOnIssue() {}, async removeIssueLabels() {}, async addIssueLabels() {},
    };
    await runComponent(github, component, 'propose', sha);
    assert.deepEqual(writes, [branch]);
    main = releaseSha;
    await assert.rejects(runComponent(github, component, 'propose', sha), /main advanced/);
    main = sha;
    merged = candidates;
    await runComponent(github, component, 'propose', sha);
    await runComponent(github, component, 'draft', releaseSha);
    assert.deepEqual(writes, [branch]);
    await runComponent(github, component, 'draft', sha);
    assert.deepEqual(writes, [branch, component === 'plugin' ? 'plugin-v0.4.3' : 'capture-v0.1.0']);
  }
});

test('unchanged notes still refresh a proposal that holds another component\'s old version', async () => {
  const {runComponent} = require('./release-component.cjs');
  const sha = 'a'.repeat(40);
  const manifestFile = '.release-please-manifest.json';
  const released = {'.': '0.4.2', 'capture-service': '0.2.0', android: '0.1.0'};
  for (const [component, path, file, next] of [
    ['plugin', '.', 'lua/x.lua', '0.4.3'], ['capture', 'capture-service', 'capture-service/src/lib.rs', '0.2.1'],
    ['android', 'android', 'android/app/src/main/AndroidManifest.xml', '0.1.1'],
  ]) {
    const branch = 'release-please--branches--main--components--' + component;
    const peer = component === 'capture' ? '.' : 'capture-service';
    const body = (await proposal('fix: shared', [file], '0.4.2', [], '0.2.0', '0.1.0'))[0].body.toString();
    // The peer merged after this proposal: main has its new version, the proposal its old one.
    const current = {...released, [peer]: '0.9.0'};
    const withoutPeer = {...released, [path]: next};
    delete withoutPeer[peer];
    for (const [held, notes, writes] of [
      [{...released, [path]: next}, body, 1], [withoutPeer, body, 1],
      [{...current, [path]: next}, body, 0], [{...current, [path]: next}, body + 'older notes', 1], [null, body, 1],
    ]) {
      let main = sha;
      let advance = false;
      const updates = [];
      const created = [];
      const github = {
        repository: {owner: 'fixture', repo: 'plugin'},
        octokit: {git: {async getRef() { return {data: {object: {sha: main}}}; }}},
        async getFileJson(name, ref) {
          if (name === 'release-please-config.json') return config;
          assert.equal(name, manifestFile);
          if (ref === 'main') return current;
          assert.equal(ref, branch);
          if (advance) main = releaseSha; // Another merge lands while this refresh runs.
          return held;
        },
        async getFileContentsOnBranch(name) { return {parsedContent: readFileSync(name, 'utf8')}; },
        async *releaseIterator() {
          for (const [key, name] of [['.', 'plugin'], ['capture-service', 'capture'], ['android', 'android']])
            yield {tagName: `${name}-v${current[key]}`, sha: releaseSha};
        },
        async *tagIterator() {},
        async *mergeCommitIterator() {
          yield {sha, message: 'fix: shared', files: [file]};
          yield {sha: releaseSha, message: 'chore: release', files: ['VERSION']};
        },
        async *pullRequestIterator(base, status) {
          if (status === 'OPEN' && held) yield {number: 5, sha: 'd'.repeat(40), title: 'open', body: notes,
            headBranchName: branch, baseBranchName: 'main', labels: ['autorelease: pending']};
        },
        async updatePullRequest(number, pr) { assert.equal(number, 5); updates.push(pr); return pr; },
        async createPullRequest(pr, base, message, changes) { created.push({updates: changes}); return pr; },
      };
      await runComponent(github, component, 'propose', sha);
      assert.equal(updates.length, held ? writes : 0, `${component} ${JSON.stringify(held)}`);
      assert.equal(created.length, held ? 0 : 1);
      for (const pr of [...updates, ...created]) {
        const change = pr.updates.find(update => update.path === manifestFile);
        assert.deepEqual(JSON.parse(change.updater.updateContent(JSON.stringify(current))), {...current, [path]: next});
      }
      if (held && writes) {
        advance = true;
        await assert.rejects(runComponent(github, component, 'propose', sha), /main advanced/);
        assert.equal(updates.length, 1);
      }
    }
  }
});

test('commit files come from local history, with the API only for an unknown commit', async () => {
  const {readFilesLocally} = require('./release-component.cjs');
  const directory = mkdtempSync(join(tmpdir(), 'release-files-'));
  const git = args => {
    const result = spawnSync('git', ['-c', 'user.name=x', '-c', 'user.email=x@example.invalid', '-c', 'commit.gpgsign=false', ...args],
      {cwd: directory, encoding: 'utf8'});
    if (result.status !== 0) throw new Error(result.stderr);
    return result.stdout;
  };
  const commit = message => { git(['add', '-A']); git(['commit', '-qm', message]); return git(['rev-parse', 'HEAD']).trim(); };
  try {
    git(['init', '-q', '--initial-branch=main']);
    writeFileSync(join(directory, 'old name.txt'), 'one\ntwo\nthree\nfour\n');
    const root = commit('root');
    git(['mv', 'old name.txt', 'né\nw.txt']);
    const renamed = commit('rename');
    git(['switch', '-qc', 'side', root]);
    writeFileSync(join(directory, 'side.txt'), 'side');
    commit('side');
    git(['switch', '-q', 'main']);
    git(['merge', '-q', '--no-ff', '-m', 'merge', 'side']);
    const merge = git(['rev-parse', 'HEAD']).trim();
    const requests = [];
    const github = readFilesLocally({async getCommitFiles(sha) { requests.push(sha); return ['remote.txt']; }}, git);
    assert.deepEqual(await github.getCommitFiles(root), ['old name.txt']);
    assert.deepEqual(await github.getCommitFiles(renamed), ['né\nw.txt']);
    assert.deepEqual(await github.getCommitFiles(merge), ['side.txt']);
    assert.deepEqual(requests, []);
    assert.deepEqual(await github.getCommitFiles('c'.repeat(40)), ['remote.txt']);
    assert.deepEqual(requests, ['c'.repeat(40)]);
  } finally {
    rmSync(directory, {recursive: true, force: true});
  }
});

test('a refused call is named without request data', () => {
  const {describeFailure} = require('./release-component.cjs');
  const cause = {request: {method: 'GET', url: 'https://user:secret@api.github.com/repos/o/r/commits/abc?token=secret',
    headers: {authorization: 'secret'}, body: 'secret'}, response: {headers: {'x-ratelimit-remaining': '0'}, data: {message: 'secret'}}};
  assert.equal(describeFailure({status: 403, message: 'secret', cause}),
    ' (HTTP 403) at GET /repos/o/r/commits/abc: hourly request limit used up');
  assert.equal(describeFailure(new Error('secret')), '');
});

test('automatic and manual preflight isolate blocked jobs and retries recheck the selected main', () => {
  const {jobs} = require('js-yaml').load(readFileSync('.github/workflows/release-please.yml', 'utf8'));
  const directory = mkdtempSync(join(tmpdir(), 'release-preflight-'));
  const sha = 'a'.repeat(40);
  // Execute the actual workflow commands against the offline publisher API.
  const stubs = `python3() {
    command python3 - "$@" <<'PY'
import os, runpy, sys
sys.path.insert(0, "scripts")
fixture = runpy.run_path("scripts/test-plugin-release.py")
case = fixture["Publication"]()
case.setUp()
case.fail_job(case.run, os.environ["FAIL_JOB"])
publisher = fixture["release"]
publisher.github_api = case.api
sys.argv = sys.argv[1:]
publisher.main()
assert not case.writes
PY
  }
  gh() { echo "$MAIN_SHA"; }
  node() { [[ "$1" == scripts/release-component.cjs && "$2" == propose ]]; echo proposed; }
`;
  try {
    for (const [failure, eligible] of [
      ['cargo (usage-cli)', ['plugin', 'capture']],
      ['cargo (capture-service)', ['plugin']],
      ['mini.test (nvim stable)', ['capture']],
      ['Capture and Neovim phone control', []],
    ]) for (const component of ['plugin', 'capture']) {
      const job = jobs[component];
      const check = job.steps.find(step => step.id === 'eligible');
      const retry = job.steps.at(-1);
      const output = join(directory, 'output');
      const env = {...process.env, ...job.env, REPOSITORY: 'euri10/louiselm', CI_RUN_ID: '10',
        GITHUB_OUTPUT: output, FAIL_JOB: failure, CHECKED_SHA: sha, MAIN_SHA: sha};
      const execute = (step, overrides) => spawnSync('bash', ['-e', '-c', stubs + step.run], {
        encoding: 'utf8', env: {...env, ...overrides},
      });
      const allowed = eligible.includes(component);
      for (const TRIGGER_SHA of [sha, '']) {
        const run = execute(check, {TRIGGER_SHA, TRIGGER_ATTEMPT: TRIGGER_SHA ? '2' : '',
          GITHUB_EVENT_NAME: TRIGGER_SHA ? 'workflow_run' : 'workflow_dispatch'});
        assert.equal(run.status === 0, allowed, run.stderr);
        if (!allowed) assert.match(run.stderr, /required check/);
        else assert.equal(readFileSync(output, 'utf8').trim().split('\n').at(-1), 'sha=' + sha);
      }
      const result = execute(retry);
      assert.equal(result.status === 0, allowed, result.stderr);
      assert.equal(result.stdout.includes('proposed'), allowed);
      assert.equal(execute(retry, {MAIN_SHA: releaseSha}).stdout.includes('proposed'), false);
      assert.notEqual(execute(check, {TRIGGER_SHA: releaseSha}).status, 0);
    }
  } finally {
    rmSync(directory, {recursive: true, force: true});
  }
});

test('only a first automatic cancellation can request one full retry after peer decisions', () => {
  const yaml = require('js-yaml');
  const ci = yaml.load(readFileSync('.github/workflows/ci.yml', 'utf8'));
  const {jobs} = yaml.load(readFileSync('.github/workflows/release-please.yml', 'utf8'));
  assert.equal(ci.concurrency['cancel-in-progress'], true);
  assert.equal(ci.concurrency.group,
    "${{ github.workflow }}-${{ github.run_attempt == '1' && github.event_name != 'workflow_dispatch' && github.ref || github.run_id }}");
  const {supersession, retry} = jobs;
  assert.match(supersession.if, /workflow_run.conclusion == 'cancelled'/);
  assert.match(supersession.if, /PLUGIN_RELEASES_ENABLED/);
  assert.match(supersession.if, /github.event.workflow_run.event == 'push'/);
  assert.deepEqual(retry.needs, ['supersession', 'plugin', 'capture', 'android', 'android-sign']);
  assert.match(retry.if, /!cancelled\(\)/);
  assert.match(retry.if, /github.event_name == 'workflow_run'/);
  assert.match(retry.if, /github.run_attempt == '1'/);
  assert.match(retry.if, /needs.supersession.outputs.plan == 'retry'/);
  assert.deepEqual(Object.keys(jobs).filter(k => jobs[k].permissions.actions === 'write'), ['retry']);
  assert.equal(retry.permissions.contents, 'read');
  for (const job of [jobs.plugin, jobs.capture, jobs.android]) {
    assert.equal(job.permissions.checks, 'read');
    assert.match(job.if, /needs.supersession.outputs.plan != 'skip'/);
  }
  const step = retry.steps.at(-1);
  assert.match(supersession.steps.at(-1).run, /--cancelled-plan "\$TRIGGER_SHA"/);
  const stubs = `
    python3() {
      command python3 - "$@" <<'PY'
import os, runpy, sys
sys.path.insert(0, "scripts")
fixture = runpy.run_path("scripts/test-plugin-release.py")
case = fixture["Publication"]()
case.setUp()
scenario = os.environ["SCENARIO"]
case.cancel(case.run, "cargo (usage-cli)" if scenario == "unrelated" else "Plugin version")
if scenario == "ordinary":
    case.pr["head"]["ref"] = "ordinary"
elif scenario == "duplicate":
    case.run.update(run_attempt=2)
elif scenario == "operator-stop":
    case.annotations.clear()
publisher = fixture["release"]
publisher.github_api = case.api
sys.argv = sys.argv[1:]
publisher.main()
assert not case.writes
PY
    }
    gh() { echo "$*"; }
  `;
  for (const [SCENARIO, error] of [
    ['ordinary'], ['unrelated'], ['interrupted'], ['duplicate', /first cancelled push/],
    ['operator-stop', /supersession/], ['dispatch', /triggering attempt/],
  ]) {
    const run = spawnSync('bash', ['-e', '-c', stubs + step.run], {
      encoding: 'utf8', env: {...process.env, SCENARIO, REPOSITORY: 'euri10/louiselm',
        GITHUB_EVENT_NAME: SCENARIO === 'dispatch' ? 'workflow_dispatch' : 'workflow_run',
        CI_RUN_ID: '10', TRIGGER_SHA: 'a'.repeat(40), TRIGGER_ATTEMPT: '1'},
    });
    assert.equal(run.status === 0, !error, run.stderr);
    if (error) assert.match(run.stderr, error);
    if (SCENARIO === 'ordinary') assert.match(run.stderr, /Skipped superseded push a{40}: no release/);
    assert.equal(run.stdout.trim(), SCENARIO === 'interrupted'
      ? 'api --method POST repos/euri10/louiselm/actions/runs/10/rerun' : '');
  }
});
