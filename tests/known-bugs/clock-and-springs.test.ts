// @vitest-environment jsdom
import assert from 'node:assert/strict';
import { vi } from 'vitest';
import { knownBug } from '../support/knownBug.mjs';
import { PlaybackClock } from '../../src/core/clock';
import { DEFAULT_ENGINE_CONFIG } from '../../src/core/config';
import { createWordSpringTuning, OrdinaryLiftSpring } from '../../src/core/engine/wordSpring';

class FakeAudio extends EventTarget {
  static instances: FakeAudio[] = [];
  duration = NaN;
  readyState = 0;
  constructor() {
    super();
    FakeAudio.instances.push(this);
  }
  pause() {}
  load() {}
  removeAttribute() {}
}

for (const oldEvent of ['loadedmetadata', 'error', 'timeout']) {
  knownBug('F04 late A ' + oldEvent + ' cannot change B duration', async () => {
    vi.useFakeTimers();
    vi.stubGlobal('Audio', FakeAudio);
    FakeAudio.instances = [];
    try {
      const clock = new PlaybackClock();
      const first = clock.loadAudio('blob:fixture-a', 41);
      const second = clock.loadAudio('blob:fixture-b', 180);
      const [a, b] = FakeAudio.instances;
      b.duration = 203;
      b.dispatchEvent(new Event('loadedmetadata'));
      assert.equal(await second, 203);
      assert.equal(clock.getDuration(), 203);
      a.duration = 41;
      if (oldEvent === 'timeout') await vi.advanceTimersByTimeAsync(4000);
      else a.dispatchEvent(new Event(oldEvent));
      await Promise.allSettled([first]);
      return clock.getDuration();
    } finally {
      vi.useRealTimers();
    }
  }, (duration) => assert.equal(duration, 203));
}

knownBug('F23 outer glow radius uses a continuous point scale', () =>
  [1.5, 1.79, 1.8, 5, 12].map((bloomRadius) =>
    createWordSpringTuning({ ...DEFAULT_ENGINE_CONFIG, bloomRadius }).glowRadiusPt),
  (radii) => assert.deepEqual(radii, [1.5, 1.79, 1.8, 5, 12]));

for (const dt of [NaN, Infinity]) {
  knownBug('F38 invalid step ' + dt + ' leaves the next valid spring step finite', () => {
    const spring = new OrdinaryLiftSpring();
    spring.step(1, dt);
    spring.step(1, 0.016);
    return [spring.value, spring.velocity];
  }, ([displacement, velocity]) => {
    assert.ok(Number.isFinite(displacement));
    assert.ok(Number.isFinite(velocity));
    const reference = new OrdinaryLiftSpring();
    reference.step(1, 0.016);
    assert.ok(Math.abs(displacement - reference.value) < 1e-10);
    assert.ok(Math.abs(velocity - reference.velocity) < 1e-10);
  });
}
