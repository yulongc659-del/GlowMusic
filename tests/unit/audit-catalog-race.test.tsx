// @vitest-environment jsdom
import { act } from 'react';
import assert from 'node:assert/strict';
import { test } from 'vitest';
import { deferred } from '../support/deferred';
import { calls, stream, track, withApp } from '../support/catalog-race';
import type { CatalogSearchResult } from '../../src/core/musicPlatformApi';
import { lyricText } from '../support/lyrics';

test('F09 old stream resolution must not retake playback or add recent history', async () => {
  const result = await withApp(async (app) => {
    const a = deferred<ReturnType<typeof stream>>();
    const b = deferred<ReturnType<typeof stream>>();
    calls.stream.mockImplementation((_, name) => name === 'A' ? a.promise : b.promise);
    await act(async () => {
      app.shell().onPlayCatalogTrack(track('A'));
      app.shell().onPlayCatalogTrack(track('B'));
    });
    await act(async () => b.resolve(stream('B')));
    assert.equal(app.shell().displayedTrack.id, 'qq:B');
    await act(async () => a.resolve(stream('A')));
    const current = app.shell().displayedTrack;
    return {
      id: current.id, audio: current.audioUrl, lyric: lyricText(current.lines[0]),
      history: calls.recent.mock.calls.map(([item]) => item.id),
    };
  });
  assert.deepEqual(result, { id: 'qq:B', audio: 'blob:fixture-B', lyric: 'B', history: ['qq:B'] });
});

test('F09 a delayed search cannot replace results for the latest query', async () => {
  const result = await withApp(async (app) => {
    const searchResult = (name: string): CatalogSearchResult => ({
      backend: 'all', songs: [track(name)], playlists: [], albums: [], artists: [],
    });
    const first = deferred<ReturnType<typeof searchResult>>();
    const second = deferred<ReturnType<typeof searchResult>>();
    calls.search.mockImplementation((_, name) => name === 'A' ? first.promise : second.promise);
    await act(async () => app.shell().onSearchSubmit('A'));
    await act(async () => app.shell().onSearchSubmit('B'));
    await act(async () => second.resolve(searchResult('B')));
    assert.equal(app.shell().searchResult?.songs[0]?.id, 'qq:B');
    await act(async () => first.resolve(searchResult('A')));
    const { searchQuery, searchResult: currentResult, searching } = app.shell();
    return { query: searchQuery, ids: currentResult?.songs.map(({ id }) => id), searching };
  });
  assert.deepEqual(result, { query: 'B', ids: ['qq:B'], searching: false });
});
