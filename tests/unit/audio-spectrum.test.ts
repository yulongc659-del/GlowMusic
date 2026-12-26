import { describe, expect, test } from 'vitest';
import {
  extractThreeBandsFromFloatSpectrum,
  quinticSmootherstep,
  SpectrumReactivityProcessor,
} from '../../src/core/audioSpectrum';

function makeSpectrumDb(
  sampleRate: number,
  fftSize: number,
  tones: Array<{ hz: number; db: number }>
): Float32Array {
  const bins = new Float32Array(fftSize / 2);
  bins.fill(-120);
  const binHz = sampleRate / fftSize;
  for (const t of tones) {
    const idx = Math.max(1, Math.min(bins.length - 1, Math.round(t.hz / binHz)));
    bins[idx] = t.db;
  }
  return bins;
}

describe('Web Audio 3-band full-spectrum reactivity', () => {
  test('extracts 20-300Hz Bass, 300-3500Hz Mid, and 3500-24000Hz Hi cleanly without cross-bleed', () => {
    for (const sr of [44100, 48000, 96000]) {
      const fftSize = 2048;

      const bassSpec = makeSpectrumDb(sr, fftSize, [
        { hz: 65, db: -12 },
        { hz: 140, db: -16 },
      ]);
      const bassBands = extractThreeBandsFromFloatSpectrum(bassSpec, sr, fftSize);
      expect(bassBands.isLive).toBe(true);
      expect(bassBands.bass).toBeGreaterThan(0.55);
      expect(bassBands.mid).toBe(0);
      expect(bassBands.hi).toBe(0);

      const midSpec = makeSpectrumDb(sr, fftSize, [
        { hz: 650, db: -14 },
        { hz: 1400, db: -16 },
      ]);
      const midBands = extractThreeBandsFromFloatSpectrum(midSpec, sr, fftSize);
      expect(midBands.mid).toBeGreaterThan(0.55);
      expect(midBands.bass).toBe(0);
      expect(midBands.hi).toBe(0);

      const hiSpec = makeSpectrumDb(sr, fftSize, [
        { hz: 6500, db: -18 },
        { hz: 11000, db: -20 },
      ]);
      const hiBands = extractThreeBandsFromFloatSpectrum(hiSpec, sr, fftSize);
      expect(hiBands.hi).toBeGreaterThan(0.55);
      expect(hiBands.bass).toBe(0);
      expect(hiBands.mid).toBe(0);
    }
  });

  test('applies Perlin quintic smootherstep and per-band asymmetric decay (/50 < /100 < /1000)', () => {
    expect(quinticSmootherstep(0)).toBeCloseTo(0, 6);
    expect(quinticSmootherstep(0.5)).toBeCloseTo(0.5, 6);
    expect(quinticSmootherstep(1)).toBeCloseTo(1, 6);
    expect(quinticSmootherstep(0.15)).toBeLessThan(0.03);

    const proc = new SpectrumReactivityProcessor();
    // Drive all 3 bands to peak over 6 frames
    for (let i = 0; i < 6; i++) {
      proc.step(1 / 60, { bass: 0.92, mid: 0.92, hi: 0.92, isLive: true }, true);
    }

    // Feed live silence for 30 frames (0.50s @ 60Hz) and verify Bass decays fastest, Hi floats slowest
    let latest = { bass: 0, mid: 0, hi: 0, isLive: true };
    for (let i = 0; i < 30; i++) {
      latest = proc.step(1 / 60, { bass: 0, mid: 0, hi: 0, isLive: true }, true);
    }
    expect(latest.isLive).toBe(true);
    expect(latest.bass).toBeLessThan(latest.mid);
    expect(latest.mid).toBeLessThan(latest.hi);
    expect(latest.hi).toBeGreaterThan(0.85);

    // Pause settles cleanly toward zero
    for (let i = 0; i < 90; i++) {
      latest = proc.step(1 / 60, null, false);
    }
    expect(latest.isLive).toBe(false);
    expect(latest.bass).toBeLessThan(0.01);
    expect(latest.mid).toBeLessThan(0.01);
    expect(latest.hi).toBeLessThan(0.01);
  });
});
