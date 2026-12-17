interface StagePerformanceSample {
  name: string;
  value: number;
  unit: 'ms' | 'bytes';
  atMs: number;
}

const maxSamples = 16384;
const samples: StagePerformanceSample[] = [];
let cursor = 0;

export const stagePerformance = {
  enabled: false,
  clear() {
    samples.length = 0;
    cursor = 0;
  },
  snapshot(): StagePerformanceSample[] {
    return samples.slice(cursor).concat(samples.slice(0, cursor));
  },
};

declare global {
  interface Window {
    __GLOW_PERF__?: typeof stagePerformance;
  }
}

if (typeof window !== 'undefined') window.__GLOW_PERF__ = stagePerformance;

export function recordStageSample(name: string, value: number, unit: StagePerformanceSample['unit']): void {
  if (!stagePerformance.enabled || !Number.isFinite(value) || value < 0) return;
  const sample = { name, value, unit, atMs: performance.now() };
  if (samples.length < maxSamples) samples.push(sample);
  else {
    samples[cursor] = sample;
    cursor = (cursor + 1) % maxSamples;
  }
}

export function beginStageMeasure(name: string): number | undefined {
  if (!stagePerformance.enabled) return;
  const markName = 'glow:' + name + ':start';
  const start = performance.mark(markName).startTime;
  performance.clearMarks(markName);
  return start;
}

export function endStageMeasure(name: string, start: number | undefined): void {
  if (start === undefined) return;
  const measureName = 'glow:' + name;
  const entry = performance.measure(measureName, { start, end: performance.now() });
  recordStageSample(name, entry.duration, 'ms');
  // Long runs retain only the bounded samples. PerformanceObserver can still
  // capture the entire run without filling the browser's User Timing buffer.
  performance.clearMeasures(measureName);
}
