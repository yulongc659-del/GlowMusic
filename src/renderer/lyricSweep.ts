import { LYRIC_SWEEP_FEATHER_EM } from '../core/config';

export interface SweepSpan {
  startTime: number;
  endTime: number;
  startX: number;
  endX: number;
}

interface SweepAnchor {
  time: number;
  x: number;
}

interface SweepRun {
  anchors: SweepAnchor[];
  frontX: number;
}

export interface LyricSweep {
  runs: SweepRun[];
  glyphRuns: number[];
  feather: number;
  startTime: number;
}

const MAX_JOIN_GAP_SEC = 0.12;
const MAX_JOIN_OVERLAP_SEC = 0.04;

export function buildLyricSweep(spans: readonly SweepSpan[], fontSize: number): LyricSweep {
  const feather = fontSize * LYRIC_SWEEP_FEATHER_EM;
  // Outside a run, the feather clears the full ink, including typical glyph overhang.
  const edgePadding = feather + fontSize * 0.1;
  const runs: SweepRun[] = [];
  const glyphRuns: number[] = [];
  let startTime = Infinity;
  let previous: SweepSpan | undefined;
  let run: SweepRun | undefined;

  for (const span of spans) {
    startTime = Math.min(startTime, span.startTime);
    const gap = previous ? span.startTime - previous.endTime : 0;
    if (
      previous && run &&
      gap <= MAX_JOIN_GAP_SEC && gap >= -MAX_JOIN_OVERLAP_SEC &&
      span.startTime >= previous.startTime && span.endTime >= previous.endTime
    ) {
      // Cross short timing and layout gaps without restarting the feather at each glyph.
      run.anchors.push({
        time: (previous.endTime + span.startTime) * 0.5,
        x: (previous.endX + span.startX) * 0.5,
      });
    } else {
      if (previous && run) {
        run.anchors.push({ time: previous.endTime, x: previous.endX + edgePadding });
      }
      const firstX = span.startX - edgePadding;
      run = { anchors: [{ time: span.startTime, x: firstX }], frontX: firstX };
      runs.push(run);
    }
    glyphRuns.push(runs.length - 1);
    previous = span;
  }
  if (previous && run) {
    run.anchors.push({ time: previous.endTime, x: previous.endX + edgePadding });
  }

  return { runs, glyphRuns, feather, startTime };
}

/** Invert the authored sweep on one glyph's run without moving its visual mask. */
export function sweepCrossingTime(sweep: LyricSweep, glyphIndex: number, x: number): number {
  const { anchors } = sweep.runs[sweep.glyphRuns[glyphIndex]];
  let low = 0;
  let high = anchors.length - 1;
  if (x <= anchors[low].x) return anchors[low].time;
  if (x >= anchors[high].x) return anchors[high].time;
  while (high - low > 1) {
    const mid = (low + high) >>> 1;
    if (anchors[mid].x <= x) low = mid;
    else high = mid;
  }
  const a = anchors[low];
  const b = anchors[high];
  return a.time + (b.time - a.time) * (x - a.x) / (b.x - a.x);
}

export function updateLyricSweep(sweep: LyricSweep, nowSec: number): void {
  for (const run of sweep.runs) {
    const { anchors } = run;
    let low = 0;
    let high = anchors.length - 1;

    if (nowSec <= anchors[low].time) {
      run.frontX = anchors[low].x;
    } else if (nowSec >= anchors[high].time) {
      run.frontX = anchors[high].x;
    } else {
      while (high - low > 1) {
        const mid = (low + high) >>> 1;
        if (anchors[mid].time <= nowSec) low = mid;
        else high = mid;
      }
      const left = anchors[low];
      const right = anchors[high];
      const progress = (nowSec - left.time) / (right.time - left.time);
      run.frontX = left.x + (right.x - left.x) * progress;
    }
  }
}
