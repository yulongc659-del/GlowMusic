import { strict as assert } from 'node:assert';
import { mkdir, readdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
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

test('v4.0.1 decouples local library membership (+/✓) from star favorites (★) with iOS-compatible backup', async () => {
  const result = await withStore('library', async (store, _, reopen) => {
    const t1 = { id: 'ne:101', rawId: '101', backend: 'netease', title: 'Only Library', artist: 'A' };
    const t2 = { id: 'ne:102', rawId: '102', backend: 'netease', title: 'Only Starred', artist: 'B' };

    // Add t1 to local library only -> must NOT star t1
    store.setLocalLibraryTrack(t1, true);
    // Star t2 only -> must NOT add t2 to local library
    store.setStarredTrack(t2, true);

    const reloaded = await reopen();
    const state = reloaded.loadLibraryState();
    const bundle = reloaded.exportLibraryBundle();

    // Removing t1 from local library leaves t2 star intact
    reloaded.setLocalLibraryTrack(t1, false);
    const afterRemove = (await reopen()).loadLibraryState();

    return {
      libIds: state.favorites.map((x) => x.id),
      stars: state.starredKeys,
      bundleStars: bundle.starredKeys,
      afterRemoveLibIds: afterRemove.favorites.map((x) => x.id),
      afterRemoveStars: afterRemove.starredKeys,
    };
  });

  assert.deepEqual(result.libIds, ['ne:101']);
  assert.deepEqual(result.stars, ['netease:ne:102']);
  assert.deepEqual(result.bundleStars, ['netease:ne:102']);
  assert.deepEqual(result.afterRemoveLibIds, []);
  assert.deepEqual(result.afterRemoveStars, ['netease:ne:102']);
});

test('v4.1.1 atomic persistence writes cleanly without leftover .tmp files and keeps .bak backup', async () => {
  for (const kind of ['settings', 'library']) {
    const { files, bakRaw } = await withStore(kind, async (store, filename) => {
      if (kind === 'settings') {
        store.saveSettings({ playbackVolume: 0.55 });
        store.saveSettings({ playbackVolume: 0.75 });
      } else {
        store.setLocalLibraryTrack({ id: 'qq:a1', backend: 'qq', title: 'First', artist: 'A' }, true);
        store.setLocalLibraryTrack({ id: 'qq:a2', backend: 'qq', title: 'Second', artist: 'B' }, true);
      }
      const dir = path.dirname(filename);
      const entries = await readdir(dir);
      const bak = await readFile(`${filename}.bak`, 'utf8');
      return { files: entries, bakRaw: bak };
    });
    assert.equal(files.some((f) => f.endsWith('.tmp')), false, `${kind} atomic write must not leave stray .tmp files`);
    assert.doesNotThrow(() => JSON.parse(bakRaw), `${kind}.bak must contain valid previous JSON snapshot`);
  }
});
