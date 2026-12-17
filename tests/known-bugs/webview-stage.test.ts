// @vitest-environment jsdom
import assert from 'node:assert/strict';
import { vi } from 'vitest';
import { FALLBACK_PALETTE } from '../../src/core/colorExtractor';
import { knownBug } from '../support/knownBug.mjs';
import { deferred } from '../support/deferred';
import { effects, track, snapshot, frame, mount } from '../support/webview-stage';

for (const [kind, payload] of [
  ['artwork', { coverDataUrl: 'fixture-cover' }],
  ['translation', { translationLrc: '[00:10]蓝河' }],
] as const) {
  knownBug('F18 same-track ' + kind + ' arrival preserves the browsing anchor', async () => {
    effects.extract.mockResolvedValue(FALLBACK_PALETTE);
    const stage = await mount();
    const { CascadeSpringScrollEngine: Scroll } = await import('../../src/core/engine/physics');
    const reset = vi.spyOn(Scroll.prototype, 'reset');
    stage.loadTrack(track('A'));
    stage.syncClock(snapshot('A', 1));
    document.querySelector('canvas')!.dispatchEvent(new WheelEvent('wheel', { deltaY: 37 }));
    frame(performance.now());
    const before = reset.mock.calls.length;
    const layoutBefore = effects.setLines.mock.calls.length;
    const pending = deferred<typeof payload>();
    const apply = pending.promise.then((update) => stage.loadTrack(track('A', update)));
    pending.resolve(payload);
    await apply;
    return { resets: reset.mock.calls.length - before, layouts: effects.setLines.mock.calls.length - layoutBefore };
  }, ({ resets, layouts }) => {
    if (kind === 'artwork') assert.equal(layouts, 0, 'cover update should skip lyric layout');
    assert.equal(resets, 0, 'no browsing anchor reset on same-track metadata update');
  });
}
