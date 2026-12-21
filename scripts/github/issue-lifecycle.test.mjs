import test from 'node:test';
import assert from 'node:assert/strict';
import {
  LABEL_FIXED_UNRELEASED,
  LABEL_IN_BETA,
  LABEL_NEEDS_INFO,
  buildReleaseCommentMarker,
  evaluateNeedsInfoIssue,
  extractIssueNumbers,
  extractPrNumbers,
  findPreviousReleaseTag,
  runPushMode,
  runReleaseMode,
  runStaleNeedsInfoMode,
} from './issue-lifecycle.mjs';

function createFakeGitHub(initial = {}) {
  const issues = new Map(Object.entries(initial.issues ?? {}).map(([k, v]) => [Number(k), structuredClone(v)]));
  const pulls = new Map(Object.entries(initial.pulls ?? {}).map(([k, v]) => [Number(k), structuredClone(v)]));
  const comments = new Map(Object.entries(initial.comments ?? {}).map(([k, v]) => [Number(k), structuredClone(v)]));
  const events = new Map(Object.entries(initial.events ?? {}).map(([k, v]) => [Number(k), structuredClone(v)]));
  const ops = [];

  return {
    ops,
    issues,
    comments,
    async getIssue(number) {
      return issues.get(number) ?? null;
    },
    async getPull(number) {
      return pulls.get(number) ?? null;
    },
    async listComments(number) {
      return comments.get(number) ?? [];
    },
    async listEvents(number) {
      return events.get(number) ?? [];
    },
    async listOpenIssuesByLabel(label) {
      return [...issues.values()].filter(
        (i) => i.state === 'open' && (i.labels ?? []).some((l) => l.name === label),
      );
    },
    async addLabels(number, labels) {
      ops.push({ type: 'addLabels', number, labels });
      const issue = issues.get(number);
      const existing = new Set((issue.labels ?? []).map((l) => l.name));
      for (const name of labels) {
        if (!existing.has(name)) issue.labels.push({ name });
      }
    },
    async removeLabel(number, label) {
      ops.push({ type: 'removeLabel', number, label });
      const issue = issues.get(number);
      issue.labels = (issue.labels ?? []).filter((l) => l.name !== label);
    },
    async createComment(number, body) {
      ops.push({ type: 'createComment', number, body });
      const list = comments.get(number) ?? [];
      list.push({ body, user: { login: 'github-actions[bot]', type: 'Bot' }, created_at: new Date().toISOString() });
      comments.set(number, list);
    },
    async closeIssue(number, stateReason) {
      ops.push({ type: 'closeIssue', number, stateReason });
      const issue = issues.get(number);
      issue.state = 'closed';
      issue.state_reason = stateReason;
    },
  };
}

test('extractIssueNumbers matches Ref/Fixes/Closes/Resolves and ignores bare PR suffixes', () => {
  assert.deepEqual(extractIssueNumbers('fix(logi): harden discovery (#1100)'), []);
  assert.deepEqual(extractIssueNumbers('fix(scroll): smooth delta\n\nRef #123, #456'), [123, 456]);
  assert.deepEqual(
    extractIssueNumbers('Fixes: https://github.com/Caldis/Mos/issues/99 and closes #42'),
    [42, 99],
  );
  assert.deepEqual(extractPrNumbers('fix(input): retry tap (#1100)'), [1100]);
});

test('findPreviousReleaseTag picks previous stable for stable releases and latest published for beta', () => {
  const releases = [
    { tag_name: '4.5.0', prerelease: false, draft: false, published_at: '2026-12-25T00:00:00Z' },
    { tag_name: '4.5.0-beta-20261222.1', prerelease: true, draft: false, published_at: '2026-12-22T00:00:00Z' },
    { tag_name: '4.4.1', prerelease: false, draft: false, published_at: '2026-12-03T00:00:00Z' },
  ];
  assert.equal(findPreviousReleaseTag(releases, '4.5.0', false), '4.4.1');
  assert.equal(findPreviousReleaseTag(releases, '4.5.0-beta-20261222.1', true), '4.4.1');
});

test('runPushMode tags open issues referenced by Ref #N and skips closed issues and PRs', async () => {
  const gh = createFakeGitHub({
    issues: {
      10: { number: 10, state: 'open', labels: [] },
      11: { number: 11, state: 'open', labels: [{ name: LABEL_FIXED_UNRELEASED }] },
      12: { number: 12, state: 'closed', labels: [] },
      1100: { number: 1100, state: 'open', labels: [], pull_request: { url: '...' } },
    },
    pulls: {
      1100: { number: 1100, body: 'Ref #10' },
    },
  });

  const summary = await runPushMode({
    gh,
    messages: ['fix(ui): align buttons (#1100)\n\nRef #11, #12'],
    delayMs: 0,
    log: () => {},
  });

  assert.deepEqual(summary.labeled, [10]);
  assert.deepEqual(gh.issues.get(10).labels.map((l) => l.name), [LABEL_FIXED_UNRELEASED]);
  assert.equal(gh.ops.filter((o) => o.type === 'createComment').length, 0);
});

test('runReleaseMode transitions open issues to in-beta on prerelease and deduplicates comments', async () => {
  const gh = createFakeGitHub({
    issues: {
      20: { number: 20, state: 'open', labels: [{ name: LABEL_FIXED_UNRELEASED }] },
    },
  });

  const release = {
    tag_name: '4.5.0-beta-20261222.1',
    html_url: 'https://github.com/Caldis/Mos/releases/tag/4.5.0-beta-20261222.1',
    prerelease: true,
    draft: false,
  };

  await runReleaseMode({ gh, release, messages: ['fix(scroll): jitter\n\nRef #20'], delayMs: 0, log: () => {} });
  assert.deepEqual(gh.issues.get(20).labels.map((l) => l.name), [LABEL_IN_BETA]);
  assert.equal(gh.issues.get(20).state, 'open');
  assert.equal(gh.comments.get(20).length, 1);

  // Re-running is idempotent and does not duplicate the beta comment.
  await runReleaseMode({ gh, release, messages: ['fix(scroll): jitter\n\nRef #20'], delayMs: 0, log: () => {} });
  assert.equal(gh.comments.get(20).length, 1);
});

test('runReleaseMode closes tracked issues on stable, notifies closed PR issues, and skips manually untagged open issues', async () => {
  const gh = createFakeGitHub({
    issues: {
      30: { number: 30, state: 'open', labels: [{ name: LABEL_IN_BETA }] },
      31: { number: 31, state: 'open', labels: [] }, // manually untagged after failed beta verification
      32: { number: 32, state: 'closed', labels: [] }, // auto-closed by external PR Fixes #32
    },
  });

  const release = {
    tag_name: '4.5.0',
    html_url: 'https://github.com/Caldis/Mos/releases/tag/4.5.0',
    prerelease: false,
    draft: false,
  };

  await runReleaseMode({
    gh,
    release,
    messages: ['fix(scroll): a\n\nRef #30, #31\nFixes #32'],
    delayMs: 0,
    log: () => {},
  });

  assert.equal(gh.issues.get(30).state, 'closed');
  assert.equal(gh.issues.get(30).state_reason, 'completed');
  assert.deepEqual(gh.issues.get(30).labels, []);
  assert.ok(gh.comments.get(30)[0].body.includes(buildReleaseCommentMarker('4.5.0')));

  // #31 stayed open because status label was removed
  assert.equal(gh.issues.get(31).state, 'open');
  assert.equal(gh.comments.get(31), undefined);

  // #32 was already closed by external PR, still receives shipped comment
  assert.equal(gh.issues.get(32).state, 'closed');
  assert.equal(gh.comments.get(32).length, 1);
});

test('runReleaseMode also transitions manually labeled issues when commit omitted Ref #N', async () => {
  const gh = createFakeGitHub({
    issues: {
      35: { number: 35, state: 'open', labels: [{ name: LABEL_FIXED_UNRELEASED }] },
      36: { number: 36, state: 'open', labels: [{ name: LABEL_IN_BETA }] },
    },
  });

  const betaRelease = {
    tag_name: '4.5.0-beta-20261222.1',
    html_url: 'https://github.com/Caldis/Mos/releases/tag/4.5.0-beta-20261222.1',
    prerelease: true,
    draft: false,
  };
  await runReleaseMode({ gh, release: betaRelease, messages: ['fix(ui): minor polish'], delayMs: 0, log: () => {} });
  assert.deepEqual(gh.issues.get(35).labels.map((l) => l.name), [LABEL_IN_BETA]);
  assert.equal(gh.issues.get(35).state, 'open');

  const stableRelease = {
    tag_name: '4.5.0',
    html_url: 'https://github.com/Caldis/Mos/releases/tag/4.5.0',
    prerelease: false,
    draft: false,
  };
  await runReleaseMode({ gh, release: stableRelease, messages: ['chore: release 4.5.0'], delayMs: 0, log: () => {} });
  assert.equal(gh.issues.get(35).state, 'closed');
  assert.equal(gh.issues.get(35).state_reason, 'completed');
  assert.equal(gh.issues.get(36).state, 'closed');
  assert.equal(gh.issues.get(36).state_reason, 'completed');
});

test('evaluateNeedsInfoIssue and runStaleNeedsInfoMode close inactive issues and clear label on reporter reply', async () => {
  const nowMs = Date.parse('2026-12-21T00:00:00Z');
  const gh = createFakeGitHub({
    issues: {
      40: { number: 40, state: 'open', user: { login: 'alice' }, updated_at: '2026-11-01T00:00:00Z', labels: [{ name: LABEL_NEEDS_INFO }] },
      41: { number: 41, state: 'open', user: { login: 'bob' }, updated_at: '2026-12-10T00:00:00Z', labels: [{ name: LABEL_NEEDS_INFO }] },
      42: { number: 42, state: 'open', user: { login: 'carol' }, updated_at: '2026-12-15T00:00:00Z', labels: [{ name: LABEL_NEEDS_INFO }] },
    },
    events: {
      40: [{ event: 'labeled', label: { name: LABEL_NEEDS_INFO }, created_at: '2026-11-01T00:00:00Z' }],
      41: [{ event: 'labeled', label: { name: LABEL_NEEDS_INFO }, created_at: '2026-11-01T00:00:00Z' }],
      42: [{ event: 'labeled', label: { name: LABEL_NEEDS_INFO }, created_at: '2026-12-15T00:00:00Z' }],
    },
    comments: {
      40: [],
      41: [{ user: { login: 'bob', type: 'User' }, created_at: '2026-11-05T00:00:00Z', body: 'Here are the logs' }],
      42: [],
    },
  });

  const decision40 = evaluateNeedsInfoIssue({
    issue: gh.issues.get(40),
    events: [{ event: 'labeled', label: { name: LABEL_NEEDS_INFO }, created_at: '2026-11-01T00:00:00Z' }],
    comments: [],
    nowMs,
  });
  assert.equal(decision40.action, 'close');

  const summary = await runStaleNeedsInfoMode({ gh, nowMs, delayMs: 0, log: () => {} });
  assert.deepEqual(summary.closed, [40]);
  assert.deepEqual(summary.cleared, [41]);
  assert.deepEqual(summary.waiting, [42]);

  assert.equal(gh.issues.get(40).state, 'closed');
  assert.equal(gh.issues.get(40).state_reason, 'not_planned');
  assert.deepEqual(gh.issues.get(40).labels, []);
  assert.deepEqual(gh.issues.get(41).labels, []);
  assert.equal(gh.issues.get(41).state, 'open');
  assert.equal(gh.issues.get(42).state, 'open');
});
