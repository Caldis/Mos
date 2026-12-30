#!/usr/bin/env node
/**
 * GitHub Issue lifecycle automation for Mos.
 *
 * Modes:
 *   push             - Tag open issues referenced via `Ref #N` on master with `status: fixed-unreleased`.
 *   release          - Transition issues in `<prev_tag>..<tag>` on GitHub Release publish:
 *                        prerelease -> `status: in-beta` + bilingual verification comment
 *                        stable     -> clear status labels + bilingual shipped comment + close (completed)
 *   stale-needs-info - Auto-close open issues labeled `status: needs-info` after 30 days without reporter reply.
 *
 * Usage:
 *   node scripts/github/issue-lifecycle.mjs <push|release|stale-needs-info> [--dry-run]
 */

import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

export const LABEL_FIXED_UNRELEASED = 'status: fixed-unreleased';
export const LABEL_IN_BETA = 'status: in-beta';
export const LABEL_NEEDS_INFO = 'status: needs-info';
export const DEFAULT_STALE_DAYS = 30;
export const DEFAULT_RATE_LIMIT_DELAY_MS = 1000;

const KEYWORD_REF_RE =
  /\b(?:ref|refs|references|fix|fixes|fixed|close|closes|closed|resolve|resolves|resolved)\b[:\s]+((?:(?:https?:\/\/github\.com\/[^/\s]+\/[^/\s]+\/issues\/|#)\d+(?:[\s,;&]+(?:and\s+)?)?)+)/gi;
const ISSUE_NUM_RE = /(?:https?:\/\/github\.com\/[^/\s]+\/[^/\s]+\/issues\/|#)(\d+)/gi;
const SQUASH_PR_RE = /\(#(\d+)\)/g;

/**
 * Extract unique issue numbers explicitly linked with Ref/Fixes/Closes/Resolves keywords.
 * Deliberately ignores bare `(#123)` squash-merge PR suffixes.
 */
export function extractIssueNumbers(text) {
  if (!text) return [];
  const found = new Set();
  for (const match of text.matchAll(KEYWORD_REF_RE)) {
    const segment = match[1] ?? '';
    for (const numMatch of segment.matchAll(ISSUE_NUM_RE)) {
      const n = Number.parseInt(numMatch[1], 10);
      if (Number.isInteger(n) && n > 0) found.add(n);
    }
  }
  return [...found].sort((a, b) => a - b);
}

/**
 * Extract PR numbers from squash-merge subject lines like `fix(logi): ... (#1100)`.
 */
export function extractPrNumbers(text) {
  if (!text) return [];
  const found = new Set();
  for (const match of text.matchAll(SQUASH_PR_RE)) {
    const n = Number.parseInt(match[1], 10);
    if (Number.isInteger(n) && n > 0) found.add(n);
  }
  return [...found].sort((a, b) => a - b);
}

/**
 * Choose the baseline release tag to compare against for a newly published release.
 * - Stable release compares against the previous published stable release so fixes
 *   that soaked in intervening betas are included and closed on stable.
 * - Prerelease compares against the most recent published release (stable or prerelease).
 */
export function findPreviousReleaseTag(releases, currentTag, isPrerelease) {
  const current = releases.find((r) => r.tag_name === currentTag);
  const currentTime = current?.published_at ? Date.parse(current.published_at) : Number.POSITIVE_INFINITY;

  const candidates = releases
    .filter((r) => !r.draft && r.tag_name !== currentTag)
    .filter((r) => (isPrerelease ? true : !r.prerelease))
    .filter((r) => {
      if (!r.published_at) return true;
      return Date.parse(r.published_at) <= currentTime;
    })
    .sort((a, b) => Date.parse(b.published_at ?? 0) - Date.parse(a.published_at ?? 0));

  return candidates[0]?.tag_name ?? null;
}

export function buildReleaseCommentMarker(tagName) {
  return `<!-- mos-release-notify:${tagName} -->`;
}

export function buildBetaComment(tagName, htmlUrl) {
  const marker = buildReleaseCommentMarker(tagName);
  return [
    `测试版 [${tagName}](${htmlUrl}) 已包含此修复，升级后如仍有问题请回复版本号和复现情况。`,
    '',
    '---',
    '',
    `Included in prerelease [${tagName}](${htmlUrl}). If it still reproduces after updating, reply with your Mos version and details.`,
    '',
    marker,
  ].join('\n');
}

export function buildStableComment(tagName, htmlUrl) {
  const marker = buildReleaseCommentMarker(tagName);
  return [
    `已在 [${tagName}](${htmlUrl}) 发布修复。如在 ${tagName} 上仍复现，直接回复环境信息，我们会重新打开。`,
    '',
    '---',
    '',
    `Shipped in [${tagName}](${htmlUrl}). If it still reproduces on ${tagName}, reply with your environment details and we will reopen this.`,
    '',
    marker,
  ].join('\n');
}

export function buildNeedsInfoCloseComment(staleDays = DEFAULT_STALE_DAYS) {
  return [
    `等待补充信息超过 ${staleDays} 天暂无回复，先关闭。后续如在最新版仍遇到，补充信息后回复即可重开。`,
    '',
    '---',
    '',
    `Closing after ${staleDays} days without follow-up. Reply with the requested details if it still happens on the latest version and we can reopen it.`,
    '',
    '<!-- mos-needs-info-close -->',
  ].join('\n');
}

/**
 * Evaluate whether an open issue with `status: needs-info` should be closed,
 * cleared (reporter replied), or left waiting.
 */
export function evaluateNeedsInfoIssue({
  issue,
  events,
  comments,
  nowMs = Date.now(),
  staleDays = DEFAULT_STALE_DAYS,
}) {
  const labelEvents = (events ?? [])
    .filter((e) => e.event === 'labeled' && e.label?.name === LABEL_NEEDS_INFO && e.created_at)
    .sort((a, b) => Date.parse(b.created_at) - Date.parse(a.created_at));

  const labeledAtMs = labelEvents[0]
    ? Date.parse(labelEvents[0].created_at)
    : Date.parse(issue.updated_at);

  const nonBotCommentsAfterLabel = (comments ?? [])
    .filter((c) => c.user?.type !== 'Bot' && Date.parse(c.created_at) > labeledAtMs)
    .sort((a, b) => Date.parse(b.created_at) - Date.parse(a.created_at));

  const reporterReplied = nonBotCommentsAfterLabel.some(
    (c) => c.user?.login && issue.user?.login && c.user.login === issue.user.login,
  );
  if (reporterReplied) {
    return { action: 'clear-label', reason: 'reporter replied after status: needs-info was applied' };
  }

  const latestActivityMs = nonBotCommentsAfterLabel[0]
    ? Date.parse(nonBotCommentsAfterLabel[0].created_at)
    : labeledAtMs;

  const thresholdMs = staleDays * 24 * 60 * 60 * 1000;
  if (nowMs - latestActivityMs >= thresholdMs) {
    return { action: 'close', reason: `inactive for >= ${staleDays} days since needs-info` };
  }

  return { action: 'wait', reason: `inactive for < ${staleDays} days` };
}

function sleep(ms) {
  if (!ms || ms <= 0) return Promise.resolve();
  return new Promise((resolve) => setTimeout(resolve, ms));
}

export function createGitHubClient({ token, owner, repo, fetchImpl = fetch }) {
  const baseUrl = `https://api.github.com/repos/${owner}/${repo}`;

  async function request(method, path, body, { allowNotFound = false } = {}) {
    const res = await fetchImpl(`${baseUrl}${path}`, {
      method,
      headers: {
        Accept: 'application/vnd.github+json',
        Authorization: `Bearer ${token}`,
        'X-GitHub-Api-Version': '2022-11-28',
        ...(body !== undefined ? { 'Content-Type': 'application/json' } : {}),
      },
      ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
    });

    if (allowNotFound && res.status === 404) return null;
    if (!res.ok) {
      const text = await res.text().catch(() => '');
      throw new Error(`GitHub API ${method} ${path} failed (${res.status}): ${text}`);
    }
    if (res.status === 204) return null;
    return res.json();
  }

  async function paginate(path) {
    const results = [];
    let page = 1;
    while (true) {
      const sep = path.includes('?') ? '&' : '?';
      const chunk = await request('GET', `${path}${sep}per_page=100&page=${page}`);
      if (!Array.isArray(chunk) || chunk.length === 0) break;
      results.push(...chunk);
      if (chunk.length < 100) break;
      page += 1;
    }
    return results;
  }

  return {
    getIssue: (number) => request('GET', `/issues/${number}`, undefined, { allowNotFound: true }),
    getPull: (number) => request('GET', `/pulls/${number}`, undefined, { allowNotFound: true }),
    listComments: (number) => paginate(`/issues/${number}/comments`),
    listEvents: (number) => paginate(`/issues/${number}/events`),
    listReleases: () => request('GET', '/releases?per_page=50'),
    listOpenIssuesByLabel: (label) =>
      paginate(`/issues?state=open&labels=${encodeURIComponent(label)}`),
    addLabels: (number, labels) => request('POST', `/issues/${number}/labels`, { labels }),
    removeLabel: (number, label) =>
      request('DELETE', `/issues/${number}/labels/${encodeURIComponent(label)}`, undefined, {
        allowNotFound: true,
      }),
    createComment: (number, body) => request('POST', `/issues/${number}/comments`, { body }),
    closeIssue: (number, stateReason) =>
      request('PATCH', `/issues/${number}`, { state: 'closed', state_reason: stateReason }),
  };
}

function readGitCommitMessages(range) {
  const args = range
    ? ['log', range, '--format=%B%x1e']
    : ['log', '-n', '20', '--format=%B%x1e'];
  const out = execFileSync('git', args, { encoding: 'utf8' });
  return out
    .split('\x1e')
    .map((s) => s.trim())
    .filter(Boolean);
}

async function collectIssueNumbersFromMessages(messages, gh) {
  const issueSet = new Set();
  const prSet = new Set();

  for (const msg of messages) {
    for (const n of extractIssueNumbers(msg)) issueSet.add(n);
    for (const pr of extractPrNumbers(msg)) prSet.add(pr);
  }

  for (const prNumber of prSet) {
    const pr = await gh.getPull(prNumber);
    if (pr?.body) {
      for (const n of extractIssueNumbers(pr.body)) issueSet.add(n);
    }
  }

  return [...issueSet].sort((a, b) => a - b);
}

export async function runPushMode({
  gh,
  messages,
  dryRun = false,
  delayMs = DEFAULT_RATE_LIMIT_DELAY_MS,
  log = console.log,
}) {
  const issueNumbers = await collectIssueNumbersFromMessages(messages, gh);
  const summary = { checked: issueNumbers.length, labeled: [], skipped: [] };

  for (const number of issueNumbers) {
    const issue = await gh.getIssue(number);
    if (!issue || issue.pull_request) {
      summary.skipped.push({ number, reason: 'not-an-issue' });
      continue;
    }
    if (issue.state !== 'open') {
      summary.skipped.push({ number, reason: `state:${issue.state}` });
      continue;
    }

    const labels = (issue.labels ?? []).map((l) => l.name);
    if (labels.includes(LABEL_FIXED_UNRELEASED) || labels.includes(LABEL_IN_BETA)) {
      summary.skipped.push({ number, reason: 'already-tracked' });
      continue;
    }

    if (dryRun) {
      log(`[dry-run] #${number}: add label "${LABEL_FIXED_UNRELEASED}"`);
    } else {
      await gh.addLabels(number, [LABEL_FIXED_UNRELEASED]);
      log(`#${number}: added label "${LABEL_FIXED_UNRELEASED}"`);
      await sleep(delayMs);
    }
    summary.labeled.push(number);
  }

  return summary;
}

export async function runReleaseMode({
  gh,
  release,
  messages,
  dryRun = false,
  delayMs = DEFAULT_RATE_LIMIT_DELAY_MS,
  log = console.log,
}) {
  if (!release || release.draft) {
    log('Release is a draft or missing; skipping.');
    return { skippedDraft: true, processed: [] };
  }

  const tagName = release.tag_name;
  const htmlUrl = release.html_url;
  const isPrerelease = Boolean(release.prerelease);
  const marker = buildReleaseCommentMarker(tagName);
  const commitIssueNumbers = await collectIssueNumbersFromMessages(messages, gh);
  const trackedFixed = await gh.listOpenIssuesByLabel(LABEL_FIXED_UNRELEASED);
  const trackedInBeta = isPrerelease ? [] : await gh.listOpenIssuesByLabel(LABEL_IN_BETA);
  const issueSet = new Set(commitIssueNumbers);
  for (const item of [...trackedFixed, ...trackedInBeta]) {
    if (!item.pull_request && Number.isInteger(item.number)) {
      issueSet.add(item.number);
    }
  }
  const issueNumbers = [...issueSet].sort((a, b) => a - b);
  const processed = [];

  for (const number of issueNumbers) {
    const issue = await gh.getIssue(number);
    if (!issue || issue.pull_request) continue;

    const labels = (issue.labels ?? []).map((l) => l.name);
    const hasFixedUnreleased = labels.includes(LABEL_FIXED_UNRELEASED);
    const hasInBeta = labels.includes(LABEL_IN_BETA);
    const comments = await gh.listComments(number);
    const alreadyNotified = comments.some((c) => typeof c.body === 'string' && c.body.includes(marker));

    if (isPrerelease) {
      if (issue.state !== 'open') continue;
      const actions = [];

      if (hasFixedUnreleased) {
        if (!dryRun) await gh.removeLabel(number, LABEL_FIXED_UNRELEASED);
        actions.push(`remove:${LABEL_FIXED_UNRELEASED}`);
      }
      if (!hasInBeta) {
        if (!dryRun) await gh.addLabels(number, [LABEL_IN_BETA]);
        actions.push(`add:${LABEL_IN_BETA}`);
      }
      if (!alreadyNotified) {
        if (!dryRun) await gh.createComment(number, buildBetaComment(tagName, htmlUrl));
        actions.push('comment:beta');
      }

      if (actions.length > 0) {
        log(`${dryRun ? '[dry-run] ' : ''}#${number} (beta ${tagName}): ${actions.join(', ')}`);
        processed.push({ number, actions });
        if (!dryRun) await sleep(delayMs);
      }
      continue;
    }

    // Stable release:
    // - Always clear status labels and post shipped notice (for both open and PR-auto-closed issues).
    // - Auto-close open issues only when they still carry a fix-tracking status label so that
    //   manually removing `status: in-beta` after a failed beta verification blocks auto-close.
    const actions = [];

    if (hasFixedUnreleased) {
      if (!dryRun) await gh.removeLabel(number, LABEL_FIXED_UNRELEASED);
      actions.push(`remove:${LABEL_FIXED_UNRELEASED}`);
    }
    if (hasInBeta) {
      if (!dryRun) await gh.removeLabel(number, LABEL_IN_BETA);
      actions.push(`remove:${LABEL_IN_BETA}`);
    }

    const shouldClose = issue.state === 'open' && (hasFixedUnreleased || hasInBeta);
    const shouldComment =
      !alreadyNotified && (shouldClose || issue.state === 'closed');

    if (shouldComment) {
      if (!dryRun) await gh.createComment(number, buildStableComment(tagName, htmlUrl));
      actions.push('comment:stable');
    }

    if (shouldClose) {
      if (!dryRun) await gh.closeIssue(number, 'completed');
      actions.push('close:completed');
    } else if (issue.state === 'open' && !hasFixedUnreleased && !hasInBeta) {
      log(`#${number} (stable ${tagName}): open without status label; skipped auto-close`);
    }

    if (actions.length > 0) {
      log(`${dryRun ? '[dry-run] ' : ''}#${number} (stable ${tagName}): ${actions.join(', ')}`);
      processed.push({ number, actions });
      if (!dryRun) await sleep(delayMs);
    }
  }

  return { skippedDraft: false, processed };
}

export async function runStaleNeedsInfoMode({
  gh,
  nowMs = Date.now(),
  staleDays = DEFAULT_STALE_DAYS,
  dryRun = false,
  delayMs = DEFAULT_RATE_LIMIT_DELAY_MS,
  log = console.log,
}) {
  const issues = await gh.listOpenIssuesByLabel(LABEL_NEEDS_INFO);
  const summary = { scanned: 0, closed: [], cleared: [], waiting: [] };

  for (const issue of issues) {
    if (issue.pull_request) continue;
    summary.scanned += 1;

    const [events, comments] = await Promise.all([
      gh.listEvents(issue.number),
      gh.listComments(issue.number),
    ]);

    const decision = evaluateNeedsInfoIssue({ issue, events, comments, nowMs, staleDays });

    if (decision.action === 'clear-label') {
      if (!dryRun) await gh.removeLabel(issue.number, LABEL_NEEDS_INFO);
      log(`${dryRun ? '[dry-run] ' : ''}#${issue.number}: cleared "${LABEL_NEEDS_INFO}" (${decision.reason})`);
      summary.cleared.push(issue.number);
      if (!dryRun) await sleep(delayMs);
    } else if (decision.action === 'close') {
      if (!dryRun) {
        await gh.createComment(issue.number, buildNeedsInfoCloseComment(staleDays));
        await gh.removeLabel(issue.number, LABEL_NEEDS_INFO);
        await gh.closeIssue(issue.number, 'not_planned');
      }
      log(`${dryRun ? '[dry-run] ' : ''}#${issue.number}: closed as not_planned (${decision.reason})`);
      summary.closed.push(issue.number);
      if (!dryRun) await sleep(delayMs);
    } else {
      summary.waiting.push(issue.number);
    }
  }

  return summary;
}

async function main() {
  const args = process.argv.slice(2);
  const mode = args.find((a) => !a.startsWith('--'));
  const dryRun = args.includes('--dry-run');

  if (!['push', 'release', 'stale-needs-info'].includes(mode)) {
    console.error('Usage: node scripts/github/issue-lifecycle.mjs <push|release|stale-needs-info> [--dry-run]');
    process.exit(1);
  }

  const token = process.env.GITHUB_TOKEN;
  const repoFull = process.env.GITHUB_REPOSITORY ?? 'Caldis/Mos';
  if (!token) {
    console.error('GITHUB_TOKEN is required.');
    process.exit(1);
  }

  const [owner, repo] = repoFull.split('/');
  const gh = createGitHubClient({ token, owner, repo });
  const event = process.env.GITHUB_EVENT_PATH
    ? JSON.parse(readFileSync(process.env.GITHUB_EVENT_PATH, 'utf8'))
    : {};

  if (mode === 'push') {
    const before = event.before;
    const after = event.after;
    let messages = [];
    if (before && after && !/^0+$/.test(before)) {
      try {
        messages = readGitCommitMessages(`${before}..${after}`);
      } catch {
        messages = (event.commits ?? []).map((c) => c.message).filter(Boolean);
      }
    } else {
      messages = (event.commits ?? []).map((c) => c.message).filter(Boolean);
    }
    const summary = await runPushMode({ gh, messages, dryRun });
    console.log('Push summary:', JSON.stringify(summary));
    return;
  }

  if (mode === 'release') {
    const release = event.release;
    if (!release || release.draft) {
      console.log('No published release in event payload; exiting.');
      return;
    }
    const releases = await gh.listReleases();
    const prevTag = findPreviousReleaseTag(releases, release.tag_name, Boolean(release.prerelease));
    const range = prevTag ? `${prevTag}..${release.tag_name}` : release.tag_name;
    console.log(`Release range: ${range} (prerelease=${Boolean(release.prerelease)})`);
    const messages = readGitCommitMessages(range);
    const summary = await runReleaseMode({ gh, release, messages, dryRun });
    console.log('Release summary:', JSON.stringify(summary));
    return;
  }

  if (mode === 'stale-needs-info') {
    const staleDays = Number.parseInt(process.env.STALE_DAYS ?? `${DEFAULT_STALE_DAYS}`, 10);
    const summary = await runStaleNeedsInfoMode({ gh, staleDays, dryRun });
    console.log('Stale needs-info summary:', JSON.stringify(summary));
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch((err) => {
    console.error(err);
    process.exit(1);
  });
}
