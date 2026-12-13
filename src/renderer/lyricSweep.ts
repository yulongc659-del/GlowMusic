import { APPLE_LYRIC_CONSTANTS } from '../core/engine/wordSpring';

export interface SweepSpan {
  rowIndex?: number;
  startTime: number;
  endTime: number;
  startX: number;
  endX: number;
  wordLength?: number;
  syllableTextCount?: number;
  hasNextSyllableInWord?: boolean;
  isWordEnd?: boolean;
  glyphCount?: number;
}

interface SweepAnchor {
  time: number;
  x: number;
}

export interface SweepRun {
  rowIndex: number;
  startTime: number;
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
/** 超过 15ms 的短停顿在扫光锚点中保持原位，对齐 Apple 静音间隙驻留逻辑 */
const HOLD_GAP_EPSILON_SEC = 0.015;
/** 起始/收尾微裕量，覆盖粗体字形左右 bearing 探出，确保起唱前 0% 亮、收尾后 100% 亮 */
const START_PAD_PT = 2.0;
const END_PAD_PT = 2.0;

/**
 * 对齐 Apple Music `Line.updateProgress` 四档动态羽化系数：
 * 1. 视觉行尾 / 长停顿前句段尾：1.0（满羽化完全扫透）
 * 2. 短词（wordLength ∈ 1..2）：0.5
 * 3. 长词内的短音节（后继同词音节存在且 text.length < 3）：0.25
 * 4. 长音节 / 长词尾音节（≥ 3 字符）：0.12
 */
function featherFactor(
  isRunOrRowEnd: boolean,
  wordLength: number,
  hasNextSyllableInWord: boolean,
  syllableTextCount: number
): number {
  if (isRunOrRowEnd) return 1.0;
  if (wordLength > 0 && wordLength < 3) return 0.5;
  if (hasNextSyllableInWord && syllableTextCount < 3) return 0.25;
  return 0.12;
}

export function buildLyricSweep(spans: readonly SweepSpan[], fontSize: number): LyricSweep {
  // 对齐 Apple 30pt 线性羽化，宽屏大字号等比舒展
  const feather = Math.max(APPLE_LYRIC_CONSTANTS.lyricSweepFeatherPt, fontSize * 0.82);
  if (spans.length === 0) {
    return { runs: [], glyphRuns: [], feather, startTime: Infinity };
  }

  // 先按视觉行边界、长停顿间隙（> 0.12s）与时间单调性切分独立 sweep run
  const runRanges: Array<[number, number]> = [];
  let runStart = 0;
  for (let i = 1; i < spans.length; i++) {
    const prev = spans[i - 1];
    const cur = spans[i];
    const gap = cur.startTime - prev.endTime;
    const sameRow = (cur.rowIndex ?? 0) === (prev.rowIndex ?? 0);
    const canJoin =
      sameRow &&
      gap <= MAX_JOIN_GAP_SEC &&
      gap >= -MAX_JOIN_OVERLAP_SEC &&
      cur.startTime >= prev.startTime &&
      cur.endTime >= prev.endTime;
    if (!canJoin) {
      runRanges.push([runStart, i]);
      runStart = i;
    }
  }
  runRanges.push([runStart, spans.length]);

  const runs: SweepRun[] = [];
  const glyphRuns: number[] = [];
  let startTime = Infinity;

  for (const [lower, upper] of runRanges) {
    const first = spans[lower];
    startTime = Math.min(startTime, first.startTime);
    const initialX = first.startX - START_PAD_PT;
    const anchors: SweepAnchor[] = [{ time: first.startTime, x: initialX }];
    let prevEndTime = first.startTime;
    const runIdx = runs.length;

    for (let idx = lower; idx < upper; idx++) {
      const span = spans[idx];
      const isLastInRun = idx === upper - 1;
      const nextSpan = isLastInRun ? undefined : spans[idx + 1];

      if (idx > lower) {
        const gap = span.startTime - prevEndTime;
        if (gap > HOLD_GAP_EPSILON_SEC) {
          // 短停顿间隙保持扫光前缘原地驻留，不提前渗入下一个词
          anchors.push({ time: span.startTime, x: anchors[anchors.length - 1].x });
        } else if (gap < 0) {
          const midTime = (prevEndTime + span.startTime) * 0.5;
          const prevPrevTime = anchors.length >= 2 ? anchors[anchors.length - 2].time : -Infinity;
          if (midTime > prevPrevTime) {
            anchors[anchors.length - 1] = {
              time: midTime,
              x: anchors[anchors.length - 1].x,
            };
          }
        }
      }

      const wordLength = span.wordLength ?? 1;
      const sylTextCount = span.syllableTextCount ?? 1;
      const isWordEnd = span.isWordEnd ?? true;
      const hasNextInWord = span.hasNextSyllableInWord ?? false;

      const factor = featherFactor(isLastInRun, wordLength, hasNextInWord, sylTextCount);
      const targetX = nextSpan && isWordEnd ? Math.max(span.endX, nextSpan.startX) : span.endX;
      const rawEndX = targetX + feather * factor + (isLastInRun ? END_PAD_PT : 0);
      const lastAnchor = anchors[anchors.length - 1];
      const safeEndX = Math.max(lastAnchor.x, rawEndX);
      const safeEndTime =
        span.endTime > lastAnchor.time + 1e-6 ? span.endTime : lastAnchor.time + 1e-4;

      anchors.push({ time: safeEndTime, x: safeEndX });
      prevEndTime = safeEndTime;

      const gCount = Math.max(1, span.glyphCount ?? 1);
      for (let g = 0; g < gCount; g++) {
        glyphRuns.push(runIdx);
      }
    }

    runs.push({
      rowIndex: first.rowIndex ?? 0,
      startTime: first.startTime,
      anchors,
      frontX: initialX,
    });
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
  const dx = b.x - a.x;
  return Math.abs(dx) > 1e-9 ? a.time + ((b.time - a.time) * (x - a.x)) / dx : a.time;
}

export function updateLyricSweep(sweep: LyricSweep, nowSec: number): void {
  for (const run of sweep.runs) {
    const { anchors } = run;
    if (anchors.length === 0) continue;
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
      const dt = right.time - left.time;
      const progress = Math.abs(dt) > 1e-9 ? (nowSec - left.time) / dt : 0;
      run.frontX = left.x + (right.x - left.x) * progress;
    }
  }
}
