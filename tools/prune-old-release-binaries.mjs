#!/usr/bin/env node
/*
 * Retain GitHub Release binary assets on only the newest N stable releases
 * (default: 2 = Latest + N-1) while preserving 100% of git tags, release notes,
 * draft/prerelease entries, and GitHub's automatic Source Code archives.
 */

const STABLE_SEMVER_RE = /^v(\d+)\.(\d+)\.(\d+)$/;

export function parseStableReleaseTag(tagName) {
  if (typeof tagName !== 'string') return null;
  const match = STABLE_SEMVER_RE.exec(tagName.trim());
  if (!match) return null;
  return {
    major: Number.parseInt(match[1], 10),
    minor: Number.parseInt(match[2], 10),
    patch: Number.parseInt(match[3], 10),
  };
}

export function compareStableTagsDesc(aTag, bTag) {
  const a = parseStableReleaseTag(aTag);
  const b = parseStableReleaseTag(bTag);
  if (!a && !b) return 0;
  if (!a) return 1;
  if (!b) return -1;
  if (a.major !== b.major) return b.major - a.major;
  if (a.minor !== b.minor) return b.minor - a.minor;
  return b.patch - a.patch;
}

/**
 * Pure planner: returns which stable releases keep assets and which older
 * stable releases have uploaded binary assets scheduled for pruning.
 *
 * Invariants:
 *  - Drafts and prereleases are NEVER touched.
 *  - Non-vX.Y.Z tags are NEVER touched.
 *  - The top `keepCount` stable releases (plus `latestTag`, if explicitly passed)
 *    ALWAYS retain 100% of their assets.
 *  - Git tags, release objects, release notes, and GitHub's automatic Source
 *    Code archives are NEVER deleted (only uploaded `release.assets` entries).
 */
export function planReleaseAssetRetention(releases, options = {}) {
  const keepCount = Math.max(1, Number.isInteger(options.keepCount) ? options.keepCount : 2);
  const latestTag = typeof options.latestTag === 'string' ? options.latestTag.trim() : '';

  const stable = [];
  const skipped = [];

  for (const rel of releases ?? []) {
    const tag = String(rel?.tag_name ?? '').trim();
    if (!tag) continue;
    if (rel?.draft === true) {
      skipped.push({tag, reason: 'draft'});
      continue;
    }
    if (rel?.prerelease === true) {
      skipped.push({tag, reason: 'prerelease'});
      continue;
    }
    if (!parseStableReleaseTag(tag)) {
      skipped.push({tag, reason: 'non-semver-tag'});
      continue;
    }
    stable.push(rel);
  }

  stable.sort((a, b) => compareStableTagsDesc(a.tag_name, b.tag_name));

  const keptTags = new Set();
  for (const rel of stable.slice(0, keepCount)) {
    keptTags.add(rel.tag_name);
  }
  if (latestTag && stable.some((r) => r.tag_name === latestTag)) {
    keptTags.add(latestTag);
  }

  const kept = [];
  const prune = [];
  for (const rel of stable) {
    const assets = Array.isArray(rel.assets) ? rel.assets : [];
    const totalBytes = assets.reduce((sum, a) => sum + (Number(a?.size) || 0), 0);
    if (keptTags.has(rel.tag_name)) {
      kept.push({
        tag: rel.tag_name,
        assetCount: assets.length,
        totalBytes,
      });
    } else if (assets.length > 0) {
      prune.push({
        tag: rel.tag_name,
        releaseId: rel.id,
        assets: assets.map((a) => ({
          id: a.id,
          name: a.name,
          size: Number(a.size) || 0,
        })),
        totalBytes,
      });
    }
  }

  const totalAssetsToDelete = prune.reduce((sum, r) => sum + r.assets.length, 0);
  const totalBytesToReclaim = prune.reduce((sum, r) => sum + r.totalBytes, 0);

  return {
    keepCount,
    latestTag,
    kept,
    prune,
    skipped,
    totalAssetsToDelete,
    totalBytesToReclaim,
  };
}

function formatGiB(bytes) {
  return `${(bytes / (1024 ** 3)).toFixed(2)} GiB`;
}

async function githubApi(path, token, method = 'GET') {
  const url = path.startsWith('https://') ? path : `https://api.github.com${path}`;
  const res = await fetch(url, {
    method,
    headers: {
      Authorization: `Bearer ${token}`,
      Accept: 'application/vnd.github+json',
      'X-GitHub-Api-Version': '2022-11-28',
      'User-Agent': 'oscar-release-asset-retention',
    },
  });
  if (!res.ok) {
    const body = await res.text().catch(() => '');
    throw new Error(`GitHub API ${method} ${path} failed (${res.status}): ${body.slice(0, 300)}`);
  }
  if (res.status === 204) return {data: null, nextUrl: null};
  const link = res.headers.get('link') || '';
  const nextMatch = /<([^>]+)>;\s*rel="next"/.exec(link);
  const data = await res.json();
  return {data, nextUrl: nextMatch ? nextMatch[1] : null};
}

async function listAllReleases(repo, token) {
  const all = [];
  let nextUrl = `/repos/${repo}/releases?per_page=100`;
  while (nextUrl) {
    const {data, nextUrl: next} = await githubApi(nextUrl, token, 'GET');
    if (Array.isArray(data)) all.push(...data);
    nextUrl = next;
  }
  return all;
}

async function getLatestReleaseTag(repo, token) {
  try {
    const {data} = await githubApi(`/repos/${repo}/releases/latest`, token, 'GET');
    return typeof data?.tag_name === 'string' ? data.tag_name : '';
  } catch {
    return '';
  }
}

function parseCliArgs(argv) {
  const args = {
    repo: process.env.GITHUB_REPOSITORY || 'ORNL/oscar',
    keepCount: 2,
    dryRun: true,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--apply') {
      args.dryRun = false;
    } else if (a === '--dry-run') {
      args.dryRun = true;
    } else if (a === '--repo' && argv[i + 1]) {
      args.repo = argv[++i];
    } else if (a.startsWith('--repo=')) {
      args.repo = a.slice('--repo='.length);
    } else if (a === '--keep' && argv[i + 1]) {
      args.keepCount = Number.parseInt(argv[++i], 10);
    } else if (a.startsWith('--keep=')) {
      args.keepCount = Number.parseInt(a.slice('--keep='.length), 10);
    } else {
      throw new Error(`Unknown argument: ${a}`);
    }
  }
  if (!Number.isInteger(args.keepCount) || args.keepCount < 2) {
    throw new Error(`--keep must be an integer >= 2 (Latest + N-1); got ${args.keepCount}`);
  }
  if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(args.repo)) {
    throw new Error(`Invalid --repo format: ${args.repo}`);
  }
  return args;
}

async function main() {
  const args = parseCliArgs(process.argv.slice(2));
  const token = process.env.GH_TOKEN || process.env.GITHUB_TOKEN || '';
  if (!token) {
    throw new Error('GH_TOKEN or GITHUB_TOKEN environment variable is required.');
  }

  const [releases, latestTag] = await Promise.all([
    listAllReleases(args.repo, token),
    getLatestReleaseTag(args.repo, token),
  ]);

  const plan = planReleaseAssetRetention(releases, {
    keepCount: args.keepCount,
    latestTag,
  });

  console.log(`Repository: ${args.repo}`);
  console.log(`Mode: ${args.dryRun ? 'DRY RUN (no assets deleted)' : 'APPLY (deleting old release binary assets)'}`);
  console.log(`Retention policy: keep top ${plan.keepCount} stable releases (Latest + N-1); latest=${plan.latestTag || 'none'}`);
  console.log(`Retaining assets on (${plan.kept.length}): ${plan.kept.map((r) => `${r.tag} (${r.assetCount} assets, ${formatGiB(r.totalBytes)})`).join(', ') || 'none'}`);
  console.log(`Skipped non-stable (${plan.skipped.length}): ${plan.skipped.map((s) => `${s.tag}[${s.reason}]`).join(', ') || 'none'}`);

  if (plan.prune.length === 0) {
    console.log('Nothing to prune — all older stable releases already have 0 uploaded binary assets.');
    return;
  }

  console.log(`Pruning ${plan.totalAssetsToDelete} uploaded binary asset(s) (${formatGiB(plan.totalBytesToReclaim)}) across ${plan.prune.length} older stable release(s):`);
  let deletedAssets = 0;
  for (const rel of plan.prune) {
    console.log(`  - ${rel.tag}: ${rel.assets.length} asset(s), ${formatGiB(rel.totalBytes)}`);
    if (args.dryRun) continue;
    for (const asset of rel.assets) {
      await githubApi(`/repos/${args.repo}/releases/assets/${asset.id}`, token, 'DELETE');
      deletedAssets++;
    }
  }

  if (args.dryRun) {
    console.log('Dry run complete. Re-run with --apply to delete the listed binary assets.');
  } else {
    console.log(`Deleted ${deletedAssets} uploaded binary asset(s) (${formatGiB(plan.totalBytesToReclaim)} reclaimed). All git tags, release notes, and automatic Source Code archives remain intact.`);
  }
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main().catch((err) => {
    console.error(`ERROR: ${err.message}`);
    process.exit(1);
  });
}
