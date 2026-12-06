import {
  depthForInkGrowth, MAX_LOCAL_SHIFT_PX, MAX_NEIGHBOR_DEPTH_PX, sampleLiftFromPulse,
} from './glyphDepth';

const MAX_DEPTH_PX = 30;
const BASELINE_CLEARANCE_PX = 1.2;
const MAX_SMOOTHERSTEP_SLOPE = 1.875;
const MAX_COSINE_SLOPE = Math.PI / 2;
const MAX_SPREAD_SEC = 0.52;
const TIMED_RISE_MULTIPLIER = 1.14;
const TIMED_FALL_MULTIPLIER = 1.28;
const SUNG_PEAK_FRACTION = 0.42;
export const ENGLISH_DEPTH_LEAD_SEC = 0.20;

export interface EnglishDepthLayout {
  centers: readonly number[];
  sweepReadySec: number[];
  sungSpans: { startTime: number; endTime: number }[];
  firstX: number;
  spanPx: number;
  widestGapRatio: number;
  maxDepthPx: number;
  timing?: EnglishDepthTiming;
}

interface EnglishDepthTiming {
  start: number;
  end: number;
  baseRise: number;
  baseFall: number;
  spread: number;
  rise: number;
  fall: number;
  peaks?: number[];
}

export interface EnglishDepthFrame {
  elapsedSec: number;
  riseSec: number;
  firstRiseSec?: number;
  spreadSec: number;
  fallSec: number;
  timeSec: number;
  peaks?: readonly number[];
}

function clamp01(value: number): number {
  return Math.max(0, Math.min(1, value));
}

function smootherstep(value: number): number {
  const t = clamp01(value);
  return t * t * t * (t * (t * 6 - 15) + 10);
}

function fallDuration(tailSec: number): number {
  return Math.max(0.36, Math.min(0.94, tailSec * 0.58));
}

export function englishDepthSettleTime(tailSec: number): number {
  return fallDuration(tailSec) * TIMED_FALL_MULTIPLIER;
}

export function layoutEnglishDepth(centers: readonly number[]): EnglishDepthLayout {
  const firstX = centers[0] ?? 0;
  const spanPx = Math.max(0, (centers.at(-1) ?? firstX) - firstX);
  let widestGap = 0;
  for (let i = 1; i < centers.length; i++) {
    widestGap = Math.max(widestGap, Math.abs(centers[i] - centers[i - 1]));
  }
  return {
    centers, sweepReadySec: [], sungSpans: [], firstX, spanPx,
    widestGapRatio: spanPx === 0 ? 0 : widestGap / spanPx,
    maxDepthPx: MAX_DEPTH_PX,
  };
}

export function limitEnglishDepth(layout: EnglishDepthLayout, inkGrowth: number, inkWidth: number): void {
  // One cap for the whole word avoids per-letter jumps in the depth wave.
  layout.maxDepthPx = Math.min(layout.maxDepthPx, depthForInkGrowth(inkGrowth, inkWidth));
}

function glyphPosition(layout: EnglishDepthLayout, x: number): number {
  return layout.spanPx > 0 ? clamp01((x - layout.firstX) / layout.spanPx) : 0;
}

function maxPhaseDelta(rise: number, fall: number, depthPx: number): number {
  const slope = Math.max(MAX_SMOOTHERSTEP_SLOPE / rise, MAX_COSINE_SLOPE / fall);
  return depthPx > 0 ? MAX_NEIGHBOR_DEPTH_PX / (slope * depthPx) : Infinity;
}

function buildDepthTiming(
  layout: EnglishDepthLayout,
  start: number,
  end: number,
  baseRise: number,
  baseFall: number,
): EnglishDepthTiming {
  const duration = Math.max(0, end - start);
  const maxSpread = layout.widestGapRatio > 0
    ? maxPhaseDelta(baseRise, baseFall, MAX_DEPTH_PX) / layout.widestGapRatio
    : 0;
  const spread = Math.min(
    duration * 0.44,
    MAX_SPREAD_SEC,
    maxSpread,
    Math.max(0, duration + ENGLISH_DEPTH_LEAD_SEC - baseRise),
  );
  const timing = { start, end, baseRise, baseFall, spread, rise: baseRise, fall: baseFall };
  const firstPeak = start - ENGLISH_DEPTH_LEAD_SEC + baseRise;
  const nominal = layout.centers.map(x => firstPeak + spread * glyphPosition(layout, x));
  // Keep the existing curve where the wipe already reaches each glyph before its peak.
  if (!layout.sweepReadySec.some((cue, index) => cue > nominal[index] + 0.001)) return timing;

  const rise = Math.min(duration + ENGLISH_DEPTH_LEAD_SEC, baseRise * TIMED_RISE_MULTIPLIER);
  const fall = baseFall * TIMED_FALL_MULTIPLIER;
  const earliestPeak = start - ENGLISH_DEPTH_LEAD_SEC + rise;
  const peaks = nominal.map((peak, index) => {
    const span = layout.sungSpans[index];
    const sungCue = span
      ? span.startTime + (span.endTime - span.startTime) * SUNG_PEAK_FRACTION
      : peak;
    const earliest = index === 0 ? firstPeak : earliestPeak;
    return Math.min(end, Math.max(earliest, peak, sungCue, layout.sweepReadySec[index] ?? peak));
  });

  // Keep consecutive peaks ordered and share late cues among the following letters.
  // The first letter keeps the peak set by its own timing and sweep.
  for (let i = 1; i < peaks.length; i++) peaks[i] = Math.max(peaks[i], peaks[i - 1]);
  const maxLag = maxPhaseDelta(rise, fall, layout.maxDepthPx);
  for (let i = peaks.length - 2; i > 0; i--) peaks[i] = Math.max(peaks[i], peaks[i + 1] - maxLag);
  return { ...timing, rise, fall, peaks };
}

export function sampleEnglishDepthFrame(
  layout: EnglishDepthLayout,
  time: number,
  start: number,
  end: number,
  riseSec: number,
  tailSec: number,
  out: EnglishDepthFrame,
): void {
  const duration = Math.max(0, end - start);
  const baseRise = Math.max(0.18, Math.min(1.15, riseSec * 0.95, duration * 0.63 + 0.14));
  const baseFall = fallDuration(tailSec);
  let timing = layout.timing;
  if (!timing || timing.start !== start || timing.end !== end || timing.baseRise !== baseRise || timing.baseFall !== baseFall) {
    timing = buildDepthTiming(layout, start, end, baseRise, baseFall);
    layout.timing = timing;
  }
  out.elapsedSec = time - start + ENGLISH_DEPTH_LEAD_SEC;
  out.timeSec = time;
  out.riseSec = timing.rise;
  out.firstRiseSec = timing.baseRise;
  out.fallSec = timing.fall;
  out.spreadSec = timing.spread;
  out.peaks = timing.peaks;
}

export function sampleEnglishDepthGlyph(
  layout: EnglishDepthLayout,
  frame: EnglishDepthFrame,
  centerX: number,
  strength: number,
  out: { frameLiftY: number; frameDepthPx: number; frameShiftX: number },
  glyphIndex = layout.centers.indexOf(centerX),
  settledLiftPx = 0,
  liftStrength = 1,
): number {
  const position = glyphPosition(layout, centerX);
  const peak = frame.peaks?.[glyphIndex];
  const riseSec = glyphIndex === 0 ? frame.firstRiseSec ?? frame.riseSec : frame.riseSec;
  const elapsed = peak === undefined
    ? frame.elapsedSec - frame.spreadSec * position
    : frame.timeSec - peak + riseSec;
  const lift = smootherstep(elapsed / riseSec);
  const fallProgress = clamp01((elapsed - riseSec) / frame.fallSec);
  const pulseAmount = lift * (0.5 + 0.5 * Math.cos(Math.PI * fallProgress));
  const motionStrength = clamp01(strength);
  const amount = motionStrength * pulseAmount;
  out.frameLiftY = sampleLiftFromPulse(
    BASELINE_CLEARANCE_PX * motionStrength * liftStrength, settledLiftPx, pulseAmount, elapsed >= riseSec,
  );
  out.frameDepthPx = layout.maxDepthPx * amount;
  // The interior keeps its pen position. Edge letters can open the word slightly.
  const isEdge = glyphIndex === 0 || glyphIndex === layout.centers.length - 1;
  const side = isEdge && layout.spanPx > 0 ? 2 * position - 1 : 0;
  out.frameShiftX = MAX_LOCAL_SHIFT_PX * side * amount;
  return amount;
}
