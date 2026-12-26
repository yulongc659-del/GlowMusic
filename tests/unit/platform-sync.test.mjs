import { strict as assert } from 'node:assert';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, test } from 'vitest';
import {
  parseManualKugouCredentials,
  signatureAndroid,
  signatureWeb,
} from '../../server/kugouService.mjs';
import {
  createPlatformSyncCoordinator,
  normalizeStrictOrigin,
  setPlatformMirrorsDir,
} from '../../server/platformSyncStore.mjs';

const tempDirs = [];

function makeTempDir() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'glow-platform-sync-'));
  tempDirs.push(dir);
  setPlatformMirrorsDir(dir);
  return dir;
}

afterEach(() => {
  while (tempDirs.length) {
    const dir = tempDirs.pop();
    try {
      fs.rmSync(dir, { recursive: true, force: true });
    } catch {}
  }
});

test('normalizeStrictOrigin resolves NetEase, QQ, and Kugou strict keys accurately', () => {
  assert.deepEqual(normalizeStrictOrigin({ id: 'ne:123456', backend: 'netease' }), {
    platform: 'netease',
    songId: '123456',
    strictKey: 'netease:song_id:123456',
  });
  assert.deepEqual(normalizeStrictOrigin({ id: 'qq:001AbC', backend: 'qq' }), {
    platform: 'qq',
    songId: '001AbC',
    strictKey: 'qq:song_mid:001AbC',
  });
  assert.deepEqual(normalizeStrictOrigin({ id: 'kugou:ABCDEF1234', backend: 'kugou' }), {
    platform: 'kugou',
    songId: 'abcdef1234',
    strictKey: 'kugou:hash:abcdef1234',
  });
  assert.equal(normalizeStrictOrigin({ id: 'smtc:foo', backend: 'smtc' }), null);
});

test('parseManualKugouCredentials parses cookie-style and JSON credentials and signs deterministically', () => {
  const fromKv = parseManualKugouCredentials('token=abc123; userid=98765; dfid=df999; nickname=Tester');
  assert.equal(fromKv?.token, 'abc123');
  assert.equal(fromKv?.userid, '98765');
  assert.equal(fromKv?.dfid, 'df999');
  assert.equal(fromKv?.nickname, 'Tester');

  const fromJson = parseManualKugouCredentials('{"data":{"token":"tok2","userid":555,"nickname":"KG"}}');
  assert.equal(fromJson?.token, 'tok2');
  assert.equal(fromJson?.userid, '555');

  const sig1 = signatureAndroid({ b: '2', a: '1' }, '{"x":1}');
  const sig2 = signatureAndroid({ a: '1', b: '2' }, '{"x":1}');
  assert.equal(sig1, sig2);
  assert.equal(sig1.length, 32);
  assert.equal(signatureWeb({ a: '1', b: '2' }).length, 32);
});

test('platformSync isolates accounts by generation, preserves complete snapshots on partial failure, and replays in-flight favorite deltas', async () => {
  const dir = makeTempDir();
  let resolveRefresh;
  let callCount = 0;

  const coord = createPlatformSyncCoordinator({
    kugou: {
      fetchSnapshot: async () => {
        callCount += 1;
        if (callCount === 1) {
          return {
            likedContainerId: 'gid-1',
            likedDirId: 2,
            likedTracks: [{ id: 'kugou:aaa', rawId: 'aaa', backend: 'kugou', title: 'Initial', artist: 'A', kugouFileId: '1001' }],
            createdPlaylists: [],
            collectedPlaylists: [],
            likedSongKeys: ['kugou:hash:aaa'],
            kugouFileIdByHash: { aaa: '1001' },
            coverage: 'complete',
          };
        }
        if (callCount === 2) {
          // Simulate slow refresh while a favorite mutation happens in flight
          await new Promise((r) => {
            resolveRefresh = r;
          });
          return {
            likedContainerId: 'gid-1',
            likedDirId: 2,
            likedTracks: [{ id: 'kugou:aaa', rawId: 'aaa', backend: 'kugou', title: 'Initial', artist: 'A', kugouFileId: '1001' }],
            createdPlaylists: [],
            collectedPlaylists: [],
            likedSongKeys: ['kugou:hash:aaa'],
            kugouFileIdByHash: { aaa: '1001' },
            coverage: 'complete',
          };
        }
        // 3rd call: partial pagination failure must NOT downgrade existing complete snapshot
        return {
          likedContainerId: 'gid-1',
          likedDirId: 2,
          likedTracks: [],
          createdPlaylists: [],
          collectedPlaylists: [],
          likedSongKeys: [],
          kugouFileIdByHash: {},
          coverage: 'partial',
        };
      },
      setFavorite: async ({ desired }) => ({
        ok: true,
        fileId: desired ? '2002' : '',
      }),
    },
  });

  coord.updateAccount('kugou', 'userA');
  const r1 = await coord.refreshPlatform('kugou', { force: true });
  assert.equal(r1.ok, true);
  assert.equal(coord.getSnapshot('kugou')?.likedTracks.length, 1);

  // Start slow refresh #2, then star a new track while refresh #2 is in flight
  const slowPromise = coord.refreshPlatform('kugou', { force: true });
  const trackB = { id: 'kugou:bbb', rawId: 'bbb', backend: 'kugou', title: 'New Like', artist: 'B' };
  const syncRes = await coord.syncFavorite(trackB, true);
  assert.equal(syncRes.ok, true);
  assert.equal(syncRes.synced, true);
  resolveRefresh();
  await slowPromise;

  const afterReplay = coord.getSnapshot('kugou');
  assert.ok(afterReplay?.likedSongKeys.includes('kugou:hash:bbb'), 'in-flight favorite delta must survive stale refresh');
  assert.equal(afterReplay?.kugouFileIdByHash?.bbb, '2002');

  // Partial refresh #3 must preserve complete snapshot
  const r3 = await coord.refreshPlatform('kugou', { force: true });
  assert.equal(r3.preservedPrevious, true);
  assert.equal(coord.getSnapshot('kugou')?.coverage, 'complete');
  assert.equal(coord.getSnapshot('kugou')?.likedTracks.length, 2);

  // Logout deletes old mirror file and clears memory
  const mirrorPath = path.join(dir, 'mirrors', 'mirror-kugou-userA.json');
  assert.equal(fs.existsSync(mirrorPath), true);
  coord.updateAccount('kugou', '');
  assert.equal(coord.getSnapshot('kugou'), null);
  assert.equal(fs.existsSync(mirrorPath), false);
});
