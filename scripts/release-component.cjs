// The pinned action ignores path in manifest mode. Use its locked library so
// component selection retains the repository's version, history and file rules.
const {execFileSync} = require('node:child_process');
const {isDeepStrictEqual} = require('node:util');
const {GitHub, Manifest} = require('release-please');

// One API request per commit since the last release exhausts GitHub's hourly
// limit. The job has the full history, so read the changed files from Git.
function readFilesLocally(github, git = args => execFileSync('git', args, {encoding: 'utf8', maxBuffer: 2 ** 26, stdio: ['ignore', 'pipe', 'ignore']})) {
  const remote = github.getCommitFiles;
  github.getCommitFiles = async sha => {
    let output;
    try {
      // Like the API: a merge against its first parent, a rename by its new name.
      output = git(['show', '--format=', '--name-only', '--first-parent', '-m', '-M', '-z', sha, '--']);
    } catch {
      return remote.call(github, sha); // main advanced after the checkout
    }
    return output.split('\0').filter(Boolean);
  };
  return github;
}

// Name the refused call, but never its query, headers or body.
function describeFailure(error) {
  const status = Number.isInteger(error.status) ? ' (HTTP ' + error.status + ')' : '';
  const {request, response} = error.cause ?? error;
  let call = '';
  if (/^[A-Z]+$/.test(request?.method) && URL.canParse(request.url)) {
    call = ' at ' + request.method + ' ' + new URL(request.url).pathname;
  }
  const limited = response?.headers?.['x-ratelimit-remaining'] === '0' ? ': hourly request limit used up' : '';
  return status + call + limited;
}

const PATHS = {plugin: '.', capture: 'capture-service', android: 'android'};

const MANIFEST = '.release-please-manifest.json';

// Release Please keeps an open proposal when its notes are unchanged. All
// proposals share one version file, so a merged peer makes that copy conflict.
async function holdsOldPeerVersion(github, path, branch) {
  let open = false;
  for await (const pr of github.pullRequestIterator('main', 'OPEN')) open ||= pr.headBranchName === branch;
  if (!open) return false;
  const peers = async ref => ({...await github.getFileJson(MANIFEST, ref), [path]: null});
  return !isDeepStrictEqual(await peers('main'), await peers(branch));
}

async function runComponent(github, component, operation, sha) {
  if (!Object.hasOwn(PATHS, component) || !['draft', 'propose'].includes(operation)
      || !/^[0-9a-f]{40}$/.test(sha)) throw new Error('Invalid release selection');
  const path = PATHS[component];
  const branch = 'release-please--branches--main--components--' + component;
  const scoped = Object.create(github);
  // Even a single-path manifest scans *all* merged pending PRs before
  // proposing. Keep that interlock for this branch, including older merges.
  scoped.pullRequestIterator = async function* (...args) {
    for await (const pr of github.pullRequestIterator(...args)) {
      if (pr.headBranchName === branch && (operation !== 'draft' || pr.sha === sha)) yield pr;
    }
  };
  // History scans can outlast the checked tip. Recheck before either write.
  for (const method of ['createPullRequest', 'updatePullRequest']) {
    scoped[method] = async (...args) => {
      const {owner, repo} = github.repository;
      const {data} = await github.octokit.git.getRef({owner, repo, ref: 'heads/main'});
      if (data.object.sha !== sha) throw new Error('main advanced during proposal preparation');
      return github[method](...args);
    };
  }
  const alwaysUpdate = operation === 'propose' && await holdsOldPeerVersion(github, path, branch);
  const manifest = await Manifest.fromManifest(scoped, 'main', undefined, undefined, {alwaysUpdate}, path);
  const config = manifest.repositoryConfig[path];
  if (config?.component !== component || config.draft !== true || config.forceTag) {
    throw new Error('Expected a non-forcing component draft');
  }
  if (operation === 'draft') return manifest.createReleases();
  return manifest.createPullRequests();
}

module.exports = {runComponent, readFilesLocally, describeFailure};

if (require.main === module) {
  const {RELEASE_TOKEN, COMPONENT, CHECKED_SHA} = process.env;
  GitHub.create({owner: 'euri10', repo: 'louiselm', defaultBranch: 'main', token: RELEASE_TOKEN})
    .then(github => runComponent(readFilesLocally(github), COMPONENT, process.argv[2], CHECKED_SHA))
    .catch(error => {
      // API errors can include request data. Report only selected facts.
      console.error('Release Please failed for ' + COMPONENT + ' ' + process.argv[2] + describeFailure(error));
      process.exitCode = 1;
    });
}
