export interface InterludeSegment {
  previousLineIndex: number;
  nextLineIndex: number;
  startTime: number;
  endTime: number;
  showStart: number;
  showEnd: number;
}

export interface InterludeDotSample {
  centerX: number;
  centerY: number;
  size: number;
  scale: number;
  alpha: number;
}

/** 间奏三点严格触发门槛：前奏与曲中统一 > 7.0s（1:1 对齐 iOS v4.1 Metal） */
export const INTERLUDE_THRESHOLD_SEC = 7.0;
/** 人声前 1.8s 触发收尾预热脉冲（1.0s 蓄力膨至 1.2× → 0.3s 弹缩至 0.2× + 0.5s 淡出，在 endTime - 0.30s 淡尽） */
export const INTERLUDE_CUE_LEAD_SEC = 1.8;
export const INTERLUDE_OPEN_SEC = 0.5;
export const INTERLUDE_CLOSE_SEC = 0.5;
export const INTERLUDE_EXIT_LEAD_SEC = 0.3;
export const INTERLUDE_FOCUS_RELEASE_SEC = 0.55;

/** 歌词层非对称进出转场参数：进场延迟 0.10s / 0.18s 淡入 + 0.30s 缓出位移，退场 0.0s 延迟 / 0.10s 极速清空 */
export const LYRICS_ENTER_DELAY_SEC = 0.1;
export const LYRICS_ENTER_FADE_DURATION_SEC = 0.18;
export const LYRICS_ENTER_OFFSET_DURATION_SEC = 0.3;
export const LYRICS_ENTER_INITIAL_OFFSET_Y = 130.0;
export const LYRICS_EXIT_FADE_DURATION_SEC = 0.1;
export const LYRICS_EXIT_TARGET_OFFSET_Y = 24.0;

/** 背景模式（封面 ⇄ 歌词）与切歌 Crossfade 过渡时长 */
export const BACKDROP_CROSSFADE_DURATION_SEC = 0.8;
export const BACKDROP_MODE_DURATION_SEC = 0.8;
export const BACKDROP_WARP_TIMING_SPEED = 3.5;
export const BACKDROP_WHITE_SCRIM_ALPHA = 0.1;

export function clamp01(value: number): number {
  return Math.min(1, Math.max(0, value));
}

export function smoothstep01(value: number): number {
  const t = clamp01(value);
  return t * t * (3 - 2 * t);
}

/**
 * 精确求解标准三次贝塞尔时间曲线 `cubic-bezier(x1, y1, x2, y2)`（等价 CAMediaTimingFunction），零内存分配
 */
export function evalCubicBezier(x1: number, y1: number, x2: number, y2: number, rawT: number): number {
  const x = clamp01(rawT);
  if (x <= 0) return 0;
  if (x >= 1) return 1;

  const cx = 3 * x1;
  const bx = 3 * (x2 - x1) - cx;
  const ax = 1 - cx - bx;

  const cy = 3 * y1;
  const by = 3 * (y2 - y1) - cy;
  const ay = 1 - cy - by;

  const sampleX = (u: number) => ((ax * u + bx) * u + cx) * u;
  const sampleDerivativeX = (u: number) => (3 * ax * u + 2 * bx) * u + cx;
  const sampleY = (u: number) => ((ay * u + by) * u + cy) * u;

  let u = x;
  for (let i = 0; i < 6; i++) {
    const err = sampleX(u) - x;
    if (Math.abs(err) < 1e-6) break;
    const d = sampleDerivativeX(u);
    if (Math.abs(d) < 1e-6) break;
    u -= err / d;
  }
  if (u < 0 || u > 1 || Math.abs(sampleX(u) - x) > 1e-4) {
    let lo = 0;
    let hi = 1;
    u = x;
    for (let i = 0; i < 12; i++) {
      const val = sampleX(u);
      if (Math.abs(val - x) < 1e-6) break;
      if (val < x) lo = u;
      else hi = u;
      u = (lo + hi) * 0.5;
    }
  }
  return clamp01(sampleY(u));
}

/**
 * 计算 2×2 环境（横/竖屏 × 封面/歌词态）对应的目标背景饱和度倍率与目标模糊半径
 */
export function backdropEnvironmentTargets(
  isLandscape: boolean,
  lyricsMode: number
): { satScale: number; blurRadius: number } {
  const m = clamp01(lyricsMode);
  if (isLandscape) {
    const satScale = (2.9 + (2.4 - 2.9) * m) / 2.4;
    const blurRadius = 200.0 + (120.0 - 200.0) * m;
    return { satScale, blurRadius };
  }
  const satScale = (2.4 + (2.0 - 2.4) * m) / 2.4;
  const blurRadius = 160.0 + (85.0 - 160.0) * m;
  return { satScale, blurRadius };
}

/**
 * 计算歌词层非对称进出转场的实时透明度与纵向位移：
 * - 进场：延迟 0.10s 后用 0.18s easeInOut 淡入，同时 0.30s cubic-bezier(0.33, 0, 0.20, 1) 从 +130pt 滑落归零；
 * - 退场：0.0s 延迟、0.10s easeInOut 极速清空。
 */
export function sampleLyricsLayerTransition(
  entering: boolean,
  elapsed: number,
  startAlpha: number,
  startOffsetY: number
): { alpha: number; offsetY: number } {
  const t = Math.max(0, elapsed);
  if (entering) {
    const fadeU = clamp01((t - LYRICS_ENTER_DELAY_SEC) / LYRICS_ENTER_FADE_DURATION_SEC);
    const fadeEase = evalCubicBezier(0.42, 0.0, 0.58, 1.0, fadeU);
    const alpha = startAlpha + (1 - startAlpha) * fadeEase;

    const moveU = clamp01(t / LYRICS_ENTER_OFFSET_DURATION_SEC);
    const moveEase = evalCubicBezier(0.33, 0.0, 0.2, 1.0, moveU);
    const offsetY = startOffsetY * (1 - moveEase);
    return { alpha, offsetY };
  }
  const exitU = clamp01(t / LYRICS_EXIT_FADE_DURATION_SEC);
  const exitEase = evalCubicBezier(0.42, 0.0, 0.58, 1.0, exitU);
  const alpha = startAlpha * (1 - exitEase);
  const offsetY = startOffsetY + (LYRICS_EXIT_TARGET_OFFSET_Y - startOffsetY) * exitEase;
  return { alpha, offsetY };
}

/**
 * 计算间奏三点在任意时刻的几何位置、缩放与透明度（1:1 对齐 iOS v4.1 Metal 状态机）：
 * - 尺寸：窄屏 12pt 圆点 + 8pt 间距（宽屏等比 15pt + 10pt）；
 * - 错位锚点：左点 anchorPoint.x +1.3、右点 -1.3，使膨胀时整体外扩、收缩时向中心聚拢；
 * - 整数周期呼吸：在 [startTime, endTime - 1.8] 内按 floor(span * 0.25) 均分整数周期，0.9× ⇄ 1.2× 交替并在 endTime - 1.8 精准落回 0.9×；
 * - 逐点充能：开场留 1.0s 缓冲，随后三点依次在 (dotSlot - 0.1s) 内由 0.25 渐亮至 1.0；
 * - 收尾预热脉冲：endTime - 1.8 起 1.0s ease 膨至 1.2×，endTime - 0.8 起并发 0.3s 弹缩至 0.2× 与 0.5s 淡出。
 */
export function sampleInterludeDots(
  nowSec: number,
  interlude: InterludeSegment,
  startX: number,
  anchorY: number,
  widescreen: boolean,
  layerAlpha = 1.0
): InterludeDotSample[] {
  if (nowSec < interlude.showStart || nowSec >= interlude.showEnd) return [];

  const dotLength = widescreen ? 15.0 : 12.0;
  const dotMargin = widescreen ? 10.0 : 8.0;
  const dotSpacing = dotLength + dotMargin;
  const activeEnd = interlude.endTime - INTERLUDE_CUE_LEAD_SEC;
  const elapsed = Math.max(0, nowSec - interlude.startTime);

  let groupScale: number;
  let exitAlpha: number;
  if (nowSec < activeEnd) {
    const breathSpan = Math.max(0.5, activeEnd - interlude.startTime);
    const breathCount = Math.max(1.0, Math.floor(breathSpan * 0.25));
    const halfCycle = (breathSpan / breathCount) * 0.5;
    const totalHalfCycles = Math.trunc(breathCount) * 2;
    const rawHalfIdx = Math.floor(elapsed / halfCycle);
    const halfIdx = Math.min(totalHalfCycles - 1, Math.max(0, rawHalfIdx));
    const localT = elapsed - halfIdx * halfCycle;
    const moveDur = Math.max(0.1, halfCycle - 0.4);
    const u = clamp01((localT - 0.2) / moveDur);
    const ease = evalCubicBezier(0.42, 0.0, 0.58, 1.0, u);
    if (halfIdx % 2 === 0) {
      groupScale = 0.9 + (1.2 - 0.9) * ease;
    } else {
      groupScale = 1.2 + (0.9 - 1.2) * ease;
    }
    exitAlpha = 1.0;
  } else {
    const cueElapsed = nowSec - activeEnd;
    if (cueElapsed < 1.0) {
      const u = clamp01(cueElapsed / 1.0);
      const ease = evalCubicBezier(0.25, 0.1, 0.25, 1.0, u);
      groupScale = 0.9 + (1.2 - 0.9) * ease;
      exitAlpha = 1.0;
    } else {
      const shrinkU = clamp01((cueElapsed - 1.0) / 0.3);
      const shrinkEase = evalCubicBezier(0.42, 0.0, 0.58, 1.0, shrinkU);
      groupScale = 1.2 + (0.2 - 1.2) * shrinkEase;

      const fadeU = clamp01((cueElapsed - 1.0) / 0.5);
      const fadeEase = evalCubicBezier(0.42, 0.0, 0.58, 1.0, fadeU);
      exitAlpha = 1.0 - fadeEase;
    }
  }
  if (exitAlpha <= 0.004 || groupScale <= 0.004) return [];

  const chargeStart = interlude.startTime + 1.0;
  const dotSlot = Math.max(0.2, (activeEnd - chargeStart) / 3.0);
  const dotFadeDur = Math.max(0.1, dotSlot - 0.1);

  const samples: InterludeDotSample[] = [];
  for (let d = 0; d < 3; d++) {
    const enterT = clamp01((elapsed - d * 0.06) / 0.8);
    const enterEase = evalCubicBezier(0.25, 0.1, 0.25, 1.0, enterT);
    if (enterEase <= 0.004) continue;

    const dotScale = 0.2 + (groupScale - 0.2) * enterEase;
    const size = dotLength * Math.max(0, dotScale);
    if (size <= 0.2) continue;

    const dotChargeStart = chargeStart + d * dotSlot;
    const chargeP = clamp01((nowSec - dotChargeStart) / dotFadeDur);
    const lit = evalCubicBezier(0.42, 0.0, 0.58, 1.0, chargeP);
    const baseDotAlpha = 0.25 + 0.75 * lit;
    const alpha = baseDotAlpha * enterEase * exitAlpha * layerAlpha;
    if (alpha <= 0.004) continue;

    const baseCenterX = startX + dotLength * 0.5 + d * dotSpacing;
    const anchorOffsetX = (d === 0 ? 1.3 : d === 2 ? -1.3 : 0.0) * dotLength;
    const centerX = baseCenterX + anchorOffsetX * (1.0 - dotScale);
    samples.push({
      centerX,
      centerY: anchorY,
      size,
      scale: dotScale,
      alpha,
    });
  }
  return samples;
}
