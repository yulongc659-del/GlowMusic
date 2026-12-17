// @vitest-environment jsdom
import { act } from 'react';
import assert from 'node:assert/strict';
import { knownBug } from '../support/knownBug.mjs';
import { deferred } from '../support/deferred';
import { calls, stream, track, withApp } from '../support/catalog-race';
import type { CatalogSearchResult } from '../../src/core/musicPlatformApi';
import { lyricText } from '../support/lyrics';

knownBug('F09 old stream resolution must not retake playback or add recent history', () =>
  withApp(async (app) => {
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
  }),
  (result) => assert.deepEqual(result, { id: 'qq:B', audio: 'blob:fixture-B', lyric: 'B', history: ['qq:B'] }));

knownBug('F09 a delayed search cannot replace results for the latest query', () =>
  withApp(async (app) => {
    const result = (name: string): CatalogSearchResult => ({
      backend: 'all', songs: [track(name)], playlists: [], albums: [], artists: [],
    });
    const first = deferred<ReturnType<typeof result>>();
    const second = deferred<ReturnType<typeof result>>();
    calls.search.mockImplementation((_, name) => name === 'A' ? first.promise : second.promise);
    await act(async () => app.shell().onSearchSubmit('A'));
    await act(async () => app.shell().onSearchSubmit('B'));
    await act(async () => second.resolve(result('B')));
    assert.equal(app.shell().searchResult?.songs[0]?.id, 'qq:B');
    await act(async () => first.resolve(result('A')));
    const { searchQuery, searchResult, searching } = app.shell();
    return { query: searchQuery, ids: searchResult?.songs.map(({ id }) => id), searching };
  }),
  (result) => assert.deepEqual(result, { query: 'B', ids: ['qq:B'], searching: false }));
