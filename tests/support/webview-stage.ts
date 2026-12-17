// @vitest-environment jsdom
import assert from 'node:assert/strict';
import { beforeEach, test, vi } from 'vitest';
import { FALLBACK_PALETTE } from '../../src/core/colorExtractor';
import { deferred } from '../support/deferred';
import type { ExtractedPalette } from '../../src/core/lyrics/types';

const effects = vi.hoisted(() => ({
  setLines: vi.fn(), setPalette: vi.fn(), renderFrame: vi.fn(), extract: vi.fn(),
}));
vi.mock('../../src/core/colorExtractor', async (original) => ({
  ...(await original<typeof import('../../src/core/colorExtractor')>()),
  extractPaletteFromImage: effects.extract,
}));
vi.mock('../../src/renderer/LyricEngineGL', () => ({
  LyricEngineGL: class {
    getLineDocYs = () => [0, 80];
    getTotalContentHeight = () => 600;
    getPlaybackLayout = () => ({ lineYs: this.getLineDocYs() });
    findActiveLineIndex = () => 0;
    resolveActiveLine = () => ({ index: 0, transitionGapSec: 0.2 });
    isWordSyncedTrack = () => true;
    hitTestLine = () => 0;
    setLines = effects.setLines;
    setPalette = effects.setPalette;
    renderFrame = effects.renderFrame;
    resize() {}
    setStageLayout() {}
    setArtworkUrl() {}
  },
}));

export const track = (id: string, extra = {}) => ({
  id, title: id, artist: 'Fixture', durationSec: 120, lyricFormat: 'lrc' as const,
  lyricContent: '[00:10]Blue river\n[00:13]Second line', ...extra,
});
export const snapshot = (id: string, seq: number) => ({
  trackKey: id, timelineSeq: seq, positionSec: 10, durationSec: 120,
  positionCalibrated: true, isPlaying: false,
});
export let frame: FrameRequestCallback;
beforeEach(() => {
  vi.resetModules();
  vi.clearAllMocks();
  vi.stubGlobal('ResizeObserver', class { observe() {} });
  vi.stubGlobal('requestAnimationFrame', (cb: FrameRequestCallback) => { frame = cb; return 1; });
  vi.stubGlobal('cancelAnimationFrame', () => {});
  document.body.innerHTML = '<canvas id="lyrics"></canvas><p id="status"></p>';
});

export async function mount() {
  await import('../../src/ios-stage/index');
  assert.ok(window.__AM_STAGE__);
  return window.__AM_STAGE__;
}


export { effects };
