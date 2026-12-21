import assert from 'node:assert/strict';
import test from 'node:test';
import {
  compareStableTagsDesc,
  parseStableReleaseTag,
  planReleaseAssetRetention,
} from './prune-old-release-binaries.mjs';

test('parseStableReleaseTag accepts strict vX.Y.Z tags and rejects prereleases/non-semver', () => {
  assert.deepEqual(parseStableReleaseTag('v4.5.22'), {major: 4, minor: 5, patch: 22});
  assert.equal(parseStableReleaseTag('v4.5.22-rc.1'), null);
  assert.equal(parseStableReleaseTag('4.5.22'), null);
  assert.equal(parseStableReleaseTag('latest'), null);
});

test('compareStableTagsDesc sorts numerically rather than lexicographically', () => {
  const tags = ['v4.5.9', 'v4.5.22', 'v4.5.21', 'v4.5.10', 'v4.6.0', 'v3.12.9'];
  assert.deepEqual([...tags].sort(compareStableTagsDesc), [
    'v4.6.0',
    'v4.5.22',
    'v4.5.21',
    'v4.5.10',
    'v4.5.9',
    'v3.12.9',
  ]);
});

test('planReleaseAssetRetention keeps Latest + N-1, preserves drafts/prereleases, and prunes older stable assets', () => {
  const mkAssets = (tag) => [
    {id: `${tag}-1`, name: `oscar-${tag.slice(1)}.zip`, size: 300_000_000},
    {id: `${tag}-2`, name: `oscar-${tag.slice(1)}-ubuntu-x86_64-offline-full.zip`, size: 1_500_000_000},
  ];
  const releases = [
    {id: 100, tag_name: 'v4.5.23', draft: true, prerelease: false, assets: mkAssets('v4.5.23')},
    {id: 99, tag_name: 'v4.6.0-rc.1', draft: false, prerelease: true, assets: mkAssets('v4.6.0-rc.1')},
    {id: 98, tag_name: 'v4.5.22', draft: false, prerelease: false, assets: mkAssets('v4.5.22')},
    {id: 97, tag_name: 'v4.5.21', draft: false, prerelease: false, assets: mkAssets('v4.5.21')},
    {id: 96, tag_name: 'v4.5.20', draft: false, prerelease: false, assets: mkAssets('v4.5.20')},
    {id: 95, tag_name: 'v4.5.19', draft: false, prerelease: false, assets: []},
    {id: 94, tag_name: 'v4.5.9', draft: false, prerelease: false, assets: mkAssets('v4.5.9')},
  ];

  const plan = planReleaseAssetRetention(releases, {keepCount: 2, latestTag: 'v4.5.22'});
  assert.deepEqual(plan.kept.map((r) => r.tag), ['v4.5.22', 'v4.5.21']);
  assert.deepEqual(plan.prune.map((r) => r.tag), ['v4.5.20', 'v4.5.9']);
  assert.equal(plan.totalAssetsToDelete, 4);
  assert.equal(plan.totalBytesToReclaim, 3_600_000_000);
  assert.deepEqual(plan.skipped, [
    {tag: 'v4.5.23', reason: 'draft'},
    {tag: 'v4.6.0-rc.1', reason: 'prerelease'},
  ]);
});

test('planReleaseAssetRetention never prunes latestTag even if an older release is marked Latest', () => {
  const releases = [
    {id: 3, tag_name: 'v4.5.22', draft: false, prerelease: false, assets: [{id: 1, name: 'a.zip', size: 10}]},
    {id: 2, tag_name: 'v4.5.21', draft: false, prerelease: false, assets: [{id: 2, name: 'b.zip', size: 10}]},
    {id: 1, tag_name: 'v4.5.20', draft: false, prerelease: false, assets: [{id: 3, name: 'c.zip', size: 10}]},
  ];
  const plan = planReleaseAssetRetention(releases, {keepCount: 2, latestTag: 'v4.5.20'});
  assert.deepEqual(plan.kept.map((r) => r.tag), ['v4.5.22', 'v4.5.21', 'v4.5.20']);
  assert.deepEqual(plan.prune, []);
});
