import assert from 'node:assert/strict';
import { hash } from 'node:crypto';
import { appendFileSync, readFileSync, writeFileSync } from 'node:fs';

const env = process.env;
const { bindRelease, requireArtifact } = await import(env.SDK_PUBLISHER_API);
const release = bindRelease({ repository: 'amplitude/experiment-ios-client', repositoryId: 370453279, branch: 'main' });
const { api } = release;
const { MODE, REVISION, PREPARE_RUN_ID, RECEIPT_RUN_ID, GITHUB_RUN_ID } = env;
const stable = /^\d+\.\d+\.\d+$/;
const id = /^[1-9]\d{0,14}$/;
const read = path => JSON.parse(readFileSync(path, 'utf8'));
const save = (path, data) => writeFileSync(path, JSON.stringify(data), { flag: 'wx' });

async function request() {
  await release.validateRequest();
  if (MODE === 'dry-run' || MODE === 'prepare') {
    assert(!env.RELEASE_PR && !PREPARE_RUN_ID && !RECEIPT_RUN_ID);
    return;
  }
  assert(id.test(env.RELEASE_PR) && id.test(PREPARE_RUN_ID));
  if (MODE === 'recover') {
    const { plan } = await release.receipt(RECEIPT_RUN_ID);
    assert(plan.prepareWorkflowSha === env.PIN && plan.workflow === env.CALLEE);
    return;
  }
  assert(MODE === 'publish' && !RECEIPT_RUN_ID);
  const plan = await release.plan();
  await release.verifyMerge(plan);
  assert(stable.test(plan.version));
  assert(!await api('/git/ref/tags/v' + plan.version, null, true), 'Version reserved. Use recover.');
  save('release-receipt.json', { plan, merge: REVISION });
}

async function prepare() {
  assert(MODE === 'prepare');
  await requireArtifact(env.CANDIDATE_ID, 'ios-candidate');
  const { sourceSha, previousVersion, version, notes, files } = read('candidate/candidate.json');
  assert(sourceSha === REVISION && stable.test(previousVersion));
  const [major, minor, patch] = previousVersion.split('.').map(Number);
  assert([`${major + 1}.0.0`, `${major}.${minor + 1}.0`, `${major}.${minor}.${patch + 1}`].includes(version),
    'Expected one stable version bump');
  assert(typeof notes === 'string' && notes && notes === notes.trim());
  const previous = await api('/releases/latest');
  assert(previous.tag_name === 'v' + previousVersion && previous.published_at, 'Finish the previous release first');

  // Unprivileged npm tooling may only prepend the notes and replace the single version constant.
  const swift = 'Sources/Experiment/ExperimentConfig.swift';
  const log = 'CHANGELOG.md';
  async function original(path) {
    const file = await api('/contents/' + path + '?ref=' + sourceSha);
    assert(file.type === 'file' && file.encoding === 'base64');
    return Buffer.from(file.content, 'base64').toString();
  }
  const config = await original(swift);
  const before = 'internal static let Version: String = "' + previousVersion + '"';
  assert.deepEqual(config.match(/internal static let Version: String = .*$/gm), [before]);
  assert.deepEqual(files, {
    [swift]: Buffer.from(config.replace(before, before.replace(previousVersion, version))).toString('base64'),
    [log]: Buffer.from(notes + '\n\n' + (await original(log)).trim() + '\n').toString('base64'),
  });
  const plan = await release.openRelease({
    sourceSha, version, notes, files, paths: [log, swift],
    head: 'sdk-publisher/stable/v' + version + '/' + GITHUB_RUN_ID + '/' + sourceSha,
    title: 'chore(release): ' + version,
  });
  save('release-plan.json', plan);
  appendFileSync(env.GITHUB_OUTPUT, 'pr=' + plan.releasePr + '\n');
  appendFileSync(env.GITHUB_STEP_SUMMARY, 'https://github.com/amplitude/experiment-ios-client/pull/' + plan.releasePr + '\n');
}

async function publish() {
  const recovery = MODE === 'recover';
  assert(recovery ? id.test(RECEIPT_RUN_ID) : MODE === 'publish' && !RECEIPT_RUN_ID);
  if (!recovery) await requireArtifact(env.RECEIPT_ID, 'release-receipt-370453279');
  const run = RECEIPT_RUN_ID || GITHUB_RUN_ID;
  const saved = await release.receipt(run);
  const { plan, merge } = saved;
  assert(plan.prepareWorkflowSha === env.PIN && stable.test(plan.version) && plan.notes);
  const tag = 'v' + plan.version;
  const record = { run, prepare: PREPARE_RUN_ID, receiptHash: hash('sha256', JSON.stringify(saved)) };
  const message = JSON.stringify(record);
  async function verifyTag() {
    const ref = await api('/git/ref/tags/' + tag);
    assert(ref.ref === 'refs/tags/' + tag && ref.object.type === 'tag');
    const object = await api('/git/tags/' + ref.object.sha);
    assert(object.tag === tag && object.object.type === 'commit' && object.object.sha === merge &&
      object.message.trim() === message, 'Tag does not match the approved merge and original receipt');
  }

  // A source tag distributes the SDK. Reject conflicting drafts before reserving it.
  let existing;
  for (let page = 1; ; page++) {
    const releases = await api('/releases?per_page=100&page=' + page);
    for (const item of releases.filter(r => r.tag_name === tag)) {
      assert(recovery && !existing && !item.draft, 'Conflicting release or draft');
      existing = item;
    }
    if (releases.length < 100) break;
  }
  if (!recovery) {
    const object = await api('/git/tags', { tag, message, object: merge, type: 'commit' });
    await api('/git/refs', { ref: 'refs/tags/' + tag, sha: object.sha });
  }
  await verifyTag();
  const result = existing ?? await api('/releases', {
    tag_name: tag, target_commitish: merge, name: tag, body: plan.notes, draft: false, prerelease: false,
  });
  const published = await api('/releases/tags/' + tag);
  assert(published.id === result.id && published.tag_name === tag && published.name === tag &&
    !published.draft && !published.prerelease && published.published_at && !published.assets.length &&
    published.body.replaceAll('\r\n', '\n').trim() === plan.notes, 'Unexpected GitHub Release');
  await verifyTag();
  save('verified.json', { tag, merge, ...record, releaseId: published.id });
}

switch (process.argv[2]) {
  case 'request': await request(); break;
  case 'prepare': await prepare(); break;
  case 'ready': await release.markPrepared(read('release-plan.json'), env.PLAN_ID); break;
  case 'publish': await publish(); break;
  default: throw new Error('Unknown Experiment iOS release step');
}
