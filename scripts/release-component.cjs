// The pinned action ignores path in manifest mode. Use its locked library so
// component selection retains the repository's version, history and file rules.
const {GitHub, Manifest} = require('release-please');

async function runComponent(github, component, operation, sha) {
  if (!['plugin', 'capture'].includes(component) || !['draft', 'propose'].includes(operation)
      || !/^[0-9a-f]{40}$/.test(sha)) throw new Error('Invalid release selection');
  const path = component === 'plugin' ? '.' : 'capture-service';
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
  const manifest = await Manifest.fromManifest(scoped, 'main', undefined, undefined, {}, path);
  const config = manifest.repositoryConfig[path];
  if (config?.component !== component || config.draft !== true || config.forceTag) {
    throw new Error('Expected a non-forcing component draft');
  }
  if (operation === 'draft') return manifest.createReleases();
  return manifest.createPullRequests();
}

module.exports = {runComponent};

if (require.main === module) {
  const {RELEASE_TOKEN, COMPONENT, CHECKED_SHA} = process.env;
  GitHub.create({owner: 'euri10', repo: 'louiselm', defaultBranch: 'main', token: RELEASE_TOKEN})
    .then(github => runComponent(github, COMPONENT, process.argv[2], CHECKED_SHA))
    .catch(error => {
      // API errors can include request data. Report only the operation and status.
      const status = Number.isInteger(error.status) ? ' (HTTP ' + error.status + ')' : '';
      console.error('Release Please failed for ' + COMPONENT + ' ' + process.argv[2] + status);
      process.exitCode = 1;
    });
}
