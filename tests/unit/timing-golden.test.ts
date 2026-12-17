import { expect, test, vi } from 'vitest';
import { PlaybackClock } from '../../src/core/clock';
import { DEFAULT_ENGINE_CONFIG } from '../../src/core/config';
import { createWordSpringTiming, createWordSpringTuning, sampleWordSpringGlyph } from '../../src/core/engine/wordSpring';
import { buildLyricSweep, sweepCrossingTime, updateLyricSweep } from '../../src/renderer/lyricSweep';
import fixture from '../fixtures/timing.json';
import golden from '../fixtures/springs-golden.json';
import { sampleSprings } from '../support/spring-samples';

test('clock uses deterministic reference time with independent raw and lyric offsets', () => {
  const { position, duration, pausedOffsets, expectedLyricTimes, progressionSeconds, expectedRawTimes } = fixture.clock;
  vi.spyOn(performance, 'now').mockReturnValue(1000);
  const clock = new PlaybackClock();
  clock.loadExternal(duration, position);
  for (const [i, offset] of pausedOffsets.entries()) {
    clock.setTimeOffset(offset);
    expect(clock.getRawTime(1000)).toBeCloseTo(position, 9);
    expect(clock.getTime(1000)).toBeCloseTo(expectedLyricTimes[i], 9);
  }
  clock.loadExternal(duration, position, true);
  for (const [i, seconds] of progressionSeconds.entries()) {
    expect(clock.getRawTime(1000 + seconds * 1000)).toBeCloseTo(expectedRawTimes[i], 9);
  }
});

test('sweep holds through short rests and splits long rests and wrapped rows', () => {
  const { spans, fontSize, glyphRuns, samples } = fixture.sweep;
  const sweep = buildLyricSweep(spans, fontSize);
  expect(sweep.glyphRuns).toEqual(glyphRuns);
  expect(sweep.runs.map(({ rowIndex }) => rowIndex)).toEqual([0, 1, 1]);
  for (const { time, fronts } of samples) {
    updateLyricSweep(sweep, time);
    sweep.runs.forEach((run, index) => expect(run.frontX).toBeCloseTo(fronts[index], 9));
  }
  expect(sweepCrossingTime(sweep, 0, 32.5)).toBeCloseTo(1.25, 9);
});

test.each(golden.rates.map(({ rate }, index) => ({ rate, index })))(
  'v3.1 ordinary lift and single-Han, multi-Han, English springs at $rate Hz',
  ({ index, rate }) => {
    const actual = sampleSprings()[index];
    const expected = golden.rates[index];
    expect(actual.rate).toBe(rate);
    expect(actual.word.map(({ name }) => name)).toEqual(expected.word.map(({ name }) => name));
    const expectedValues = [...expected.ordinary.flat(), ...expected.word.flatMap(({ samples }) => samples.flat())];
    const actualValues = [...actual.ordinary.flat(), ...actual.word.flatMap(({ samples }) => samples.flat())];
    expect(actualValues).toHaveLength(expectedValues.length);
    for (const [sample, value] of actualValues.entries()) {
      expect(Math.abs(value - expectedValues[sample]), 'sample ' + sample).toBeLessThanOrEqual(1e-9);
    }
  },
);

test.each(fixture.springs.scenarios)('expansion and lift derivatives agree across the turn for $name',
  ({ duration, glyphCount }) => {
    const timing = createWordSpringTiming(duration, glyphCount);
    const tuning = createWordSpringTuning(DEFAULT_ENGINE_CONFIG);
    const h = 1e-5;
    for (let i = 0; i < glyphCount; i++) {
      const turn = (i + 1) * timing.stagger + timing.returnOffset;
      const a = sampleWordSpringGlyph(timing, turn - h, i, tuning);
      const b = sampleWordSpringGlyph(timing, turn, i, tuning);
      const c = sampleWordSpringGlyph(timing, turn + h, i, tuning);
      for (const key of ['expansion', 'liftY'] as const) {
        const leftDerivative = (b[key] - a[key]) / h;
        const rightDerivative = (c[key] - b[key]) / h;
        expect(Math.abs(leftDerivative - rightDerivative)).toBeLessThan(1e-3);
      }
    }
  },
);
