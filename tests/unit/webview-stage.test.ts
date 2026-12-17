// @vitest-environment jsdom
import assert from 'node:assert/strict';
import { test } from 'vitest';
import { FALLBACK_PALETTE } from '../../src/core/colorExtractor';
import { deferred } from '../support/deferred';
import type { ExtractedPalette } from '../../src/core/lyrics/types';
import { effects, track, snapshot, frame, mount } from '../support/webview-stage';

test('F05 JS bridge honors absolute repeated user offsets and applies lead once', async () => {
  const stage = await mount();
  stage.loadTrack(track('A'));
  stage.syncClock(snapshot('A', 1));
  for (const offset of [0, 0.25, 0.25, -0.25, 0]) {
    stage.updateOptions({ lyricOffsetSec: offset });
    frame(performance.now());
    const time = effects.renderFrame.mock.lastCall![0].nowSec;
    assert.ok(Math.abs(time - (10.1 + offset)) <= 0.001, 'settled time at offset ' + offset + ': ' + time);
  }
});

test('F18 late artwork for A cannot replace B palette', async () => {
  const a = deferred<ExtractedPalette>();
  const b = deferred<ExtractedPalette>();
  effects.extract.mockImplementation((url) => url === 'fixture-a' ? a.promise : b.promise);
  const stage = await mount();
  stage.loadTrack(track('A', { coverDataUrl: 'fixture-a' }));
  stage.loadTrack(track('B', { coverDataUrl: 'fixture-b' }));
  const palette = { ...FALLBACK_PALETTE, highlightColor: [0.2, 0.3, 0.4] as [number, number, number] };
  b.resolve(palette);
  await b.promise;
  await Promise.resolve();
  assert.equal(effects.setPalette.mock.lastCall![0], palette);
  const calls = effects.setPalette.mock.calls.length;
  a.resolve(FALLBACK_PALETTE);
  await a.promise;
  await Promise.resolve();
  assert.equal(effects.setPalette.mock.calls.length, calls);
});

