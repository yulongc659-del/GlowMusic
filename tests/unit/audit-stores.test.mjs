import { strict as assert } from 'node:assert';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { test, vi } from 'vitest';
import { withStore } from '../support/storage.mjs';

test('F02 preserves backend and provider fields on backup round trip', async () => {
  const { favorites, actual } = await withStore('library', async (store, _, reopen) => {
    const items = [
      { id: 'kg:1', backend: 'kugou', title: 'Aurora', artist: 'Fixture', kugouHqHash: 'fixture-hash', inlineLyricContent: '[00:01]Test' },
      { id: 'kg:2', backend: 'kugou', title: 'Aurora', artist: 'Fixture', album: 'Live', kugouHqHash: 'live-fixture-hash' },
      { id: 'am:1', backend: 'apple_music', title: 'Blue', appleMusicUrl: 'am-test-id', customBackupField: 'retain' },
    ];
    assert.equal(store.importLibraryBundle({ favorites: items }, 'replace').ok, true);
    return { favorites: items, actual: (await reopen()).exportLibraryBundle().favorites };
  });
  assert.equal(actual.length, 3);
  for (const track of favorites) {
    const restored = actual.find(({ id }) => id === track.id);
    assert.deepEqual(Object.fromEntries(Object.keys(track).map((key) => [key, restored?.[key]])), track);
  }
});

test('F02 retains all 120 iOS recents and reports the actual count', async () => {
  const { added, retained, ids } = await withStore('library', async (store, _, reopen) => {
    const recent = Array.from({ length: 120 }, (_, n) => ({
      id: 'qq:' + n, backend: 'qq', title: 'Track ' + n, playedAt: n + 1,
    }));
    const result = store.importLibraryBundle({ recent }, 'replace');
    assert.equal(result.ok, true);
    return { added: result.addedRecent, retained: result.totalRecent, ids: (await reopen()).exportLibraryBundle().recent.map(({ id }) => id) };
  });
  assert.equal(added, 120);
  assert.equal(retained, 120);
  assert.deepEqual(ids, Array.from({ length: 120 }, (_, n) => 'qq:' + (119 - n)));
});

test('F31 keeps same-title cross-platform favorites distinct and removes only the selected one', async () => {
  const { counts, remaining } = await withStore('library', async (store, _, reopen) => {
    const tracks = ['itunes', 'netease', 'qq'].map((backend, n) => ({
      id: backend + ':' + n, backend, title: 'Shared title', artist: 'Shared artist',
    }));
    const c = tracks.map((track) => store.setFavoriteTrack(track, true).state.favorites.length);
    store.setFavoriteTrack(tracks[1], false);
    return { counts: c, remaining: (await reopen()).loadLibraryState().favorites.map(({ id }) => id) };
  });
  assert.deepEqual(counts, [1, 2, 3]);
  assert.deepEqual(remaining, ['qq:2', 'itunes:0']);
});

const storeActions = {
  library: {
    load: (store) => store.loadLibraryState().favorites.length,
    save: (store) => store.setFavoriteTrack({ id: 'qq:fixture', title: 'Fixture', backend: 'qq' }, true),
    reportsSuccess: (result) => result?.liked === true,
  },
  settings: {
    load: (store) => store.loadSettings().playbackVolume,
    save: (store) => store.saveSettings({ playbackVolume: 0.4 }),
    reportsSuccess: (result) => result?.playbackVolume === 0.4,
  },
};

for (const [kind, action] of Object.entries(storeActions)) {
  test('F32 ' + kind + ' failed write leaves cached state unchanged and reports failure', async () => {
    const { before, after, success, warned } = await withStore(kind, async (store, filename) => {
      const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
      const prev = action.load(store);
      await mkdir(filename);
      let result;
      try { result = action.save(store); } catch (error) {
        if (!['EISDIR', 'ENOTDIR', 'EACCES', 'EPERM'].includes(error?.code)) throw error;
      }
      return { before: prev, after: action.load(store), success: action.reportsSuccess(result), warned: warn.mock.calls.length };
    });
    assert.ok(warned || !success, 'I/O failure must be reported');
    assert.deepEqual({ after, success }, { after: before, success: false });
  });

  test('F32 ' + kind + ' preserves the original corrupt JSON', async () => {
    const { corrupt, bytes } = await withStore(kind, async (store, filename) => {
      vi.spyOn(console, 'warn').mockImplementation(() => {});
      const raw = '{"fixture-corruption":';
      await writeFile(filename, raw);
      action.load(store);
      try { action.save(store); } catch (error) {
        if (!(error instanceof Error)) throw error;
      }
      return { corrupt: raw, bytes: await readFile(filename, 'utf8') };
    });
    assert.equal(bytes, corrupt);
  });
}
