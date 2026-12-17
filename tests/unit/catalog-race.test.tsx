// @vitest-environment jsdom
import { act } from 'react';
import assert from 'node:assert/strict';
import { test } from 'vitest';
import { calls, lyric, track, withApp } from '../support/catalog-race';
import { deferred } from '../support/deferred';
import { lyricText } from '../support/lyrics';

test('F09 fast switch keeps B lyrics when A lyrics arrive last', () =>
  withApp(async (app) => {
    const a = deferred<ReturnType<typeof lyric>>();
    calls.lyrics.mockImplementation(({ title }) => title === 'A' ? a.promise : Promise.resolve(lyric('B')));
    await act(async () => app.shell().onPlayCatalogTrack(track('A')));
    await act(async () => app.shell().onPlayCatalogTrack(track('B')));
    await act(async () => a.resolve(lyric('Old A')));
    assert.equal(app.shell().displayedTrack.id, 'qq:B');
    assert.equal(lyricText(app.shell().displayedTrack.lines[0]), 'B');
  }));

for (const [mode, expected] of [['off', 'B'], ['all', 'A']] as const) {
  test('F07 desktop queue tail in repeat ' + mode, () =>
    withApp(async (app) => {
      const queue = [track('A'), track('B')];
      await act(async () => app.shell().onPlayCatalogTrack(queue[1], queue));
      if (mode === 'off') {
        await act(async () => app.shell().onCycleRepeat());
        await act(async () => app.shell().onCycleRepeat());
      }
      assert.equal(app.shell().repeatMode, mode);
      await act(async () => app.ended());
      assert.equal(app.shell().displayedTrack.id, 'qq:' + expected);
      assert.deepEqual(calls.stream.mock.calls.map(([, id]) => id), mode === 'off' ? ['B'] : ['B', 'A']);
    }));
}
