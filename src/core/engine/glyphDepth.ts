export const GLYPH_PERSPECTIVE_PX = 420;
export const MAX_NEIGHBOR_DEPTH_PX = 7.8;
export const MAX_LOCAL_SHIFT_PX = 1.65;

const RISE_EDGE = 0.07;
const BOUND_SAMPLES = 96;

export interface DepthPulse {
  start: number;
  peak: number;
  fall: number;
}

export function projectedInkGrowth(depthPx: number, inkWidth: number): number {
  return inkWidth * depthPx / (GLYPH_PERSPECTIVE_PX - depthPx);
}

export function depthForInkGrowth(inkGrowth: number, inkWidth: number): number {
  return GLYPH_PERSPECTIVE_PX * inkGrowth / (inkWidth + inkGrowth);
}

export function sampleDepthPulse(time: number, pulse: DepthPulse): number {
  if (time <= pulse.start) return 0;
  if (time >= pulse.peak) {
    const t = Math.min(1, (time - pulse.peak) / pulse.fall);
    return (1 + Math.cos(Math.PI * t)) * 0.5;
  }
  const t = (time - pulse.start) / (pulse.peak - pulse.start);
  const edge = RISE_EDGE;
  if (t < edge) return t * t / (2 * edge * (1 - edge));
  if (t > 1 - edge) return 1 - (1 - t) ** 2 / (2 * edge * (1 - edge));
  return (t - edge * 0.5) / (1 - edge);
}

export function sampleLiftFromPulse(
  peakLiftPx: number,
  settledLiftPx: number,
  pulseAmount: number,
  returning: boolean,
): number {
  const crest = Math.max(peakLiftPx, settledLiftPx);
  const landing = returning ? settledLiftPx : 0;
  return -(landing + (crest - landing) * pulseAmount);
}

function maxDepthSpeed(pulse: DepthPulse): number {
  return Math.max(1 / ((pulse.peak - pulse.start) * (1 - RISE_EDGE)), Math.PI / (2 * pulse.fall));
}

export function boundDepthPair(left: DepthPulse, right: DepthPulse, leftInk = 0, rightInk = 0) {
  const leftEnd = left.peak + left.fall;
  const rightEnd = right.peak + right.fall;
  const overlapStart = Math.max(left.start, right.start);
  const overlapEnd = Math.min(leftEnd, rightEnd);
  if (overlapEnd <= overlapStart) return { difference: 1, ink: Math.max(leftInk, rightInk) };

  const step = (overlapEnd - overlapStart) / BOUND_SAMPLES;
  const leftSpeed = maxDepthSpeed(left);
  const rightSpeed = maxDepthSpeed(right);
  // Outside the overlap, the maximum is at a crest or the overlap boundary.
  let difference = Number(left.peak < overlapStart || right.peak < overlapStart ||
    left.peak > overlapEnd || right.peak > overlapEnd);
  let ink = Math.max(leftInk, rightInk);
  for (let i = 0; i <= BOUND_SAMPLES; i++) {
    const time = overlapStart + i * step;
    const a = sampleDepthPulse(time, left);
    const b = sampleDepthPulse(time, right);
    difference = Math.max(difference, Math.abs(a - b));
    ink = Math.max(ink, a * leftInk + b * rightInk);
  }
  // The steepest possible change over half a sample also covers between frames.
  return {
    difference: Math.min(1, difference + (leftSpeed + rightSpeed) * step * 0.5),
    ink: Math.min(leftInk + rightInk, ink + (leftInk * leftSpeed + rightInk * rightSpeed) * step * 0.5),
  };
}
