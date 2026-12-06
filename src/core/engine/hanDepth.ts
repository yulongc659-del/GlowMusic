import { DEFAULT_ENGINE_CONFIG, type EngineConfig } from '../config';
import {
  boundDepthPair, depthForInkGrowth, MAX_NEIGHBOR_DEPTH_PX,
  sampleDepthPulse, sampleLiftFromPulse, type DepthPulse,
} from './glyphDepth';
import type { LongNoteTiming } from './longNote';

export const HAN_DEPTH_LEAD_SEC = 0.18;
export const HAN_DEPTH_BUDGET_SHARE = 0.45;
const MAX_FALL_SEC = 1.1;
const MAX_HAN_DEPTH_PX = 36;
const MAX_HAN_SHIFT_PX = 2.25;
const HAN_END_SHIFT_PX = 0.85;
const HAN_END_PREFERRED_GAP_PX = 2;
const BASELINE_CLEARANCE_PX = 2.80;
const MIN_INK_GAP_PX = 0.18;
const RISE_OVERLAP_PER_PEAK_GAP = 2.4;
const FALL_OVERLAP_PER_PEAK_GAP = 3.4;
const MAX_RISE_OVERLAP_SEC = 2.25;
const MAX_FALL_OVERLAP_SEC = 2.85;
const FIRST_GLYPH_FALL_EXTENSION = 0.26;
const MAX_FIRST_GLYPH_EXTENSION_SEC = 0.50;
const TAIL_CREST_LAG_SEC = 0.36;
const TAIL_PREVIOUS_FALL_SHARE = 0.78;
const TAIL_FINISH_LEAD_SEC = 0.16;

export interface HanDepth extends DepthPulse {
  depthPx: number;
  shiftPx: number;
  glowStart: number;
  glowHoldUntil: number;
  glowRiseSec: number;
  sweepReady: number;
  isPhraseTail?: boolean;
  motionPulse?: DepthPulse;
}

export function createHanDepth(
  timing: LongNoteTiming,
  sweepEntry: number,
  sweepReady: number,
  config: Pick<EngineConfig, 'longNoteRiseSec' | 'longNoteRecoverySec'>,
): HanDepth {
  const duration = timing.endTime - timing.startTime;
  const riseRatio = config.longNoteRiseSec / DEFAULT_ENGINE_CONFIG.longNoteRiseSec;
  const fallRatio = config.longNoteRecoverySec / DEFAULT_ENGINE_CONFIG.longNoteRecoverySec;
  const rise = Math.max(0.26, Math.min(0.90, (0.52 + 0.45 * duration) * riseRatio));
  const fall = Math.max(0.28, Math.min(MAX_FALL_SEC, (0.49 + 0.35 * duration) * fallRatio));
  const start = sweepEntry - Math.min(HAN_DEPTH_LEAD_SEC, rise * 0.40);
  const peak = Math.max(sweepReady, start + rise);
  return {
    start, peak, fall, sweepReady, depthPx: MAX_HAN_DEPTH_PX, shiftPx: 0,
    glowStart: sweepEntry - 0.06,
    glowHoldUntil: Math.max(timing.endTime, peak) + 0.09,
    glowRiseSec: Math.max(0.13, Math.min(0.26, duration * 0.42)),
  };
}

interface HanInk {
  left: number;
  right: number;
  depth?: HanDepth;
  breakBefore: boolean;
}

function linkHanTail(beforeTail: HanDepth, tail: HanDepth): void {
  tail.isPhraseTail = true;
  const peak = Math.max(tail.sweepReady, beforeTail.peak + TAIL_CREST_LAG_SEC);
  if (peak >= tail.peak) return;

  // Let the tail begin its descent sooner and finish close to the preceding glyph.
  const before = beforeTail.motionPulse ?? beforeTail;
  const precedingFall = beforeTail.motionPulse ? before.fall : Math.max(tail.fall, before.fall * TAIL_PREVIOUS_FALL_SHARE);
  if (!beforeTail.motionPulse) beforeTail.motionPulse = { start: before.start, peak: before.peak, fall: precedingFall };
  const fall = Math.max(tail.fall, precedingFall - (peak - before.peak) - TAIL_FINISH_LEAD_SEC);
  tail.motionPulse = { start: tail.start, peak, fall };
}

function linkHanPhrase(glyphs: readonly HanInk[], first: number, end: number): void {
  const count = end - first;
  const lead = glyphs[first].depth!;
  let previous = lead;
  for (let i = first; i < end; i++) {
    const depth = glyphs[i].depth!;
    const side = count === 1 ? -0.6 : 2 * (i - first) / (count - 1) - 1;
    depth.shiftPx = MAX_HAN_SHIFT_PX * side;
    if (count > 1 && i === end - 1) {
      // A tail glyph only needs room to move farther right when the gap to its neighbour is tight.
      const gap = glyphs[i].left - glyphs[i - 1].right;
      depth.shiftPx = Math.min(depth.shiftPx, HAN_END_SHIFT_PX + Math.max(0, HAN_END_PREFERRED_GAP_PX - gap));
    }
    if (i > first) {
      // Keep the sung crests. Ease the next character in while the previous one is
      // still near its crest, then let the previous one recede through the overlap.
      const peakGap = depth.peak - previous.peak;
      const riseOverlap = Math.min(MAX_RISE_OVERLAP_SEC, peakGap * RISE_OVERLAP_PER_PEAK_GAP);
      const fallOverlap = Math.min(MAX_FALL_OVERLAP_SEC, peakGap * FALL_OVERLAP_PER_PEAK_GAP);
      depth.start = Math.min(depth.start, Math.max(previous.start, depth.peak - riseOverlap));
      previous.fall = Math.max(previous.fall, fallOverlap);
    }
    previous = depth;
  }
  if (count > 1) {
    const extra = Math.min(MAX_FIRST_GLYPH_EXTENSION_SEC, lead.fall * FIRST_GLYPH_FALL_EXTENSION);
    lead.motionPulse = { start: lead.start, peak: lead.peak, fall: lead.fall + extra };
    linkHanTail(glyphs[end - 2].depth!, glyphs[end - 1].depth!);
  }
}

export function layoutHanRowDepth(glyphs: readonly HanInk[]): void {
  let first = 0;
  while (first < glyphs.length) {
    if (!glyphs[first].depth) {
      first++;
      continue;
    }

    let end = first + 1;
    while (end < glyphs.length && glyphs[end].depth) end++;
    let phraseStart = first;
    for (let i = first + 1; i <= end; i++) {
      if (i < end && !glyphs[i].breakBefore) continue;
      linkHanPhrase(glyphs, phraseStart, i);
      phraseStart = i;
    }
    let cap = MAX_HAN_DEPTH_PX;
    for (let i = Math.max(1, first); i <= end && i < glyphs.length; i++) {
      const left = glyphs[i - 1];
      const right = glyphs[i];
      const leftInk = left.depth ? left.right - left.left : 0;
      const rightInk = right.depth ? right.right - right.left : 0;
      const pair = left.depth && right.depth
        ? boundDepthPair(left.depth.motionPulse ?? left.depth, right.depth.motionPulse ?? right.depth, leftInk, rightInk)
        : undefined;
      const gap = Math.max(0, right.left - left.right - MIN_INK_GAP_PX);
      cap = Math.min(cap, depthForInkGrowth(gap * 2, (pair?.ink ?? leftInk + rightInk) * HAN_DEPTH_BUDGET_SHARE));
      if (pair && !right.breakBefore && pair.difference > 0) cap = Math.min(cap, MAX_NEIGHBOR_DEPTH_PX / pair.difference);
    }
    // One limit per contiguous run keeps neighbouring glyphs within the same depth budget.
    for (let i = first; i < end; i++) {
      const depth = glyphs[i].depth!;
      cap = Math.min(cap, depth.depthPx);
    }
    for (let i = first; i < end; i++) glyphs[i].depth!.depthPx = cap;
    first = end;
  }
}

export function sampleHanDepth(
  depth: HanDepth,
  time: number,
  strength: number,
  out: { frameDepthPx: number; frameLiftY: number; frameShiftX: number },
  settledLiftPx = 0,
  liftStrength = 1,
): number {
  const pulse = depth.motionPulse ?? depth;
  const pulseAmount = sampleDepthPulse(time, pulse);
  const motionStrength = Math.min(1, strength);
  const amount = pulseAmount * motionStrength;
  out.frameDepthPx = depth.depthPx * amount;
  out.frameLiftY = sampleLiftFromPulse(
    BASELINE_CLEARANCE_PX * motionStrength * liftStrength, settledLiftPx, pulseAmount, time >= pulse.peak,
  );
  out.frameShiftX = depth.shiftPx * amount;
  return amount;
}

function smoothstep(value: number): number {
  const t = Math.max(0, Math.min(1, value));
  return t * t * (3 - 2 * t);
}

export function sampleHanGlow(depth: HanDepth, time: number, releaseSec: number): number {
  const fadeSec = Math.max(releaseSec * 1.65, Math.min(1.25, depth.fall * 0.48));
  const attack = smoothstep((time - depth.glowStart) / depth.glowRiseSec);
  const fade = smoothstep((time - depth.glowHoldUntil) / fadeSec);
  return attack * (1 - fade);
}
