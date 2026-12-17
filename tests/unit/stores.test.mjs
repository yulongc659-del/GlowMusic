import { strict as assert } from 'node:assert';
import { test } from 'vitest';
import { withStore } from '../support/storage.mjs';

test('settings persist validated preferences and expose only credential presence', () =>
  withStore('settings', async (store, _, reload) => {
    store.saveSettings({ storefront: 'HK', smtcLyricOffsetSec: -7, playbackVolume: 0.37 });
    const publicSettings = (await reload()).getPublicSettings();
    assert.equal(publicSettings.storefront, 'hk');
    assert.equal(publicSettings.smtcLyricOffsetSec, -3);
    assert.equal(publicSettings.playbackVolume, 0.37);
    assert.equal(publicSettings.hasNeteaseCookie, false);
    assert.equal(publicSettings.hasQqCookie, false);
    assert.ok(!Object.hasOwn(publicSettings, 'qqCookie'));
    assert.ok(!Object.hasOwn(publicSettings, 'neteaseCookie'));
  }));

test('library favorites and recents persist independently and support removal', () =>
  withStore('library', async (store, _, reload) => {
    const track = { id: 'qq:fixture', backend: 'qq', title: 'Fixture' };
    store.setFavoriteTrack(track, true);
    store.recordRecentTrack(track);
    const reopened = await reload();
    assert.deepEqual(reopened.loadLibraryState().favorites.map(({ id }) => id), [track.id]);
    reopened.setFavoriteTrack(track, false);
    const { favorites, recent } = (await reload()).loadLibraryState();
    assert.deepEqual(favorites, []);
    assert.deepEqual(recent.map(({ id }) => id), [track.id]);
  }));
