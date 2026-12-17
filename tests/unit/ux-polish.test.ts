// @vitest-environment jsdom
import assert from 'node:assert/strict';
import { test, vi } from 'vitest';
import { DEFAULT_ENGINE_CONFIG } from '../../src/core/config';
import { CascadeSpringScrollEngine, dofLevelFromBlurPt, maxAppleBlurPt } from '../../src/core/engine/physics';
import { track, snapshot, mount } from '../support/webview-stage';

test('Apple Music DOF blur curve maps 0 / 2 / 3 / 4 pt cleanly onto pure Gaussian levels', () => {
  assert.ok(Math.abs(maxAppleBlurPt(DEFAULT_ENGINE_CONFIG) - 4.0) < 1e-9);
  assert.equal(dofLevelFromBlurPt(0), 0);
  assert.equal(dofLevelFromBlurPt(2.0), 1.0);
  assert.equal(dofLevelFromBlurPt(3.0), 2.0);
  assert.equal(dofLevelFromBlurPt(4.0), 3.0);
  assert.equal(dofLevelFromBlurPt(9.0), 3.0);

  const scroll = new CascadeSpringScrollEngine();
  const lineYs = [0, 80, 160, 240, 320, 400, 480];
  scroll.reset(lineYs, 800, 900);
  scroll.step(0.016, 1.0, 2, lineYs, DEFAULT_ENGINE_CONFIG);
  const blurs = scroll.getStates().map((s) => s.blur);
  // -2, -1 (sung) = 3.0pt; active (2) = 0pt; +1 = 2.0pt; +2 = 3.0pt; +3/+4 = 4.0pt
  assert.deepEqual(blurs, [3.0, 3.0, 0.0, 2.0, 3.0, 4.0, 4.0]);
});

test('WebGL2 iOS stage blocks tap-to-seek inside visible bottom and top control insets', async () => {
  const postMessage = vi.fn();
  window.webkit = { messageHandlers: { amBridge: { postMessage } } };
  const stage = await mount();
  const canvas = document.querySelector<HTMLCanvasElement>('#lyrics')!;
  canvas.setPointerCapture = vi.fn();
  Object.defineProperty(canvas, 'clientWidth', { value: 390, configurable: true });
  Object.defineProperty(canvas, 'clientHeight', { value: 844, configurable: true });
  canvas.getBoundingClientRect = () => ({
    left: 0, top: 0, right: 390, bottom: 844, width: 390, height: 844, x: 0, y: 0, toJSON() { return {}; },
  });

  stage.loadTrack(track('A'));
  stage.syncClock(snapshot('A', 1));
  stage.updateOptions({ topInsetPx: 120, bottomInsetPx: 260 });

  const tapAt = (clientY: number) => {
    const down = new MouseEvent('pointerdown', { clientX: 180, clientY, button: 0, bubbles: true });
    Object.defineProperty(down, 'isPrimary', { value: true });
    Object.defineProperty(down, 'pointerId', { value: 1 });
    const up = new MouseEvent('pointerup', { clientX: 180, clientY, button: 0, bubbles: true });
    Object.defineProperty(up, 'isPrimary', { value: true });
    Object.defineProperty(up, 'pointerId', { value: 1 });
    canvas.dispatchEvent(down);
    canvas.dispatchEvent(up);
  };

  // Tap inside bottom playback controls (y = 700 >= 844 - 260 = 584) -> must NOT seek
  tapAt(700);
  // Tap inside top header bar (y = 60 <= 120 - 8 = 112) -> must NOT seek
  tapAt(60);
  assert.equal(postMessage.mock.calls.filter(([m]) => m.type === 'seek').length, 0);

  // Tap on lyric area between top header and bottom controls (y = 320) -> MUST seek
  tapAt(320);
  assert.equal(postMessage.mock.calls.filter(([m]) => m.type === 'seek').length, 1);
});
