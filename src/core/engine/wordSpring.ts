import type { EngineConfig } from '../config';
import type { LangTag } from '../lyrics/types';

/**
 * 1:1 复刻 Apple Music (iOS 26.1) 歌词物理动效（对齐 ios/GlowMusic/Stage/Metal/MetalLongNoteEngine.swift）
 * - OrdinaryLiftSpring: UISpringTimingParameters(mass: 1.0, stiffness: 14.0, damping: 7.0)
 * - WordSpring: 临界阻尼整词弹性放大、横向呼吸 stretchOffset、唱完连续 C¹ 回落与 deglowTask 退光
 */

export const APPLE_LYRIC_CONSTANTS = {
  /** Apple Specs.syllableLift = 2.0 pt (0x79300c) */
  settledLiftPx: 2.0,
  /** Apple Specs.lineProgressionGradientFeather = 30.0 pt */
  lyricSweepFeatherPt: 30.0,
  /** 普通逐字弹簧: mass=1, stiffness=14, damping=7 */
  ordinaryLiftMass: 1.0,
  ordinaryLiftStiffness: 14.0,
  ordinaryLiftDamping: 7.0,
  /** B 方案轻柔起步强调系数 */
  emphasisFloor: 0.25,
  emphasisRampSec: 1.0,
  zhEmphasisFloor: 0.35,
  zhEmphasisDurationRampSec: 2.0,
} as const;

const ORDINARY_GAMMA =
  APPLE_LYRIC_CONSTANTS.ordinaryLiftDamping / (2.0 * APPLE_LYRIC_CONSTANTS.ordinaryLiftMass);
const ORDINARY_OMEGA_D = Math.sqrt(
  Math.max(
    1e-9,
    APPLE_LYRIC_CONSTANTS.ordinaryLiftStiffness / APPLE_LYRIC_CONSTANTS.ordinaryLiftMass -
      ORDINARY_GAMMA * ORDINARY_GAMMA
  )
);
const ORDINARY_SETTLE_THRESHOLD = 1e-4;

export class OrdinaryLiftSpring {
  public value = 0.0;
  public velocity = 0.0;

  /** 精确解析推进 dt 秒至 target（0.0 回落 / 1.0 抬升），返回是否仍在运动 */
  public step(target: number, dt: number): boolean {
    const e0 = this.value - target;
    if (Math.abs(e0) <= ORDINARY_SETTLE_THRESHOLD && Math.abs(this.velocity) <= ORDINARY_SETTLE_THRESHOLD) {
      this.value = target;
      this.velocity = 0.0;
      return false;
    }
    if (dt <= 0) return true;

    const decay = Math.exp(-ORDINARY_GAMMA * dt);
    const phase = ORDINARY_OMEGA_D * dt;
    const cosP = Math.cos(phase);
    const sinP = Math.sin(phase);
    const a = e0;
    const b = (this.velocity + ORDINARY_GAMMA * e0) / ORDINARY_OMEGA_D;

    const nextError = decay * (a * cosP + b * sinP);
    const nextVelocity =
      decay *
      ((b * ORDINARY_OMEGA_D - a * ORDINARY_GAMMA) * cosP -
        (a * ORDINARY_OMEGA_D + b * ORDINARY_GAMMA) * sinP);

    if (
      Math.abs(nextError) <= ORDINARY_SETTLE_THRESHOLD &&
      Math.abs(nextVelocity) <= ORDINARY_SETTLE_THRESHOLD
    ) {
      this.value = target;
      this.velocity = 0.0;
      return false;
    }
    this.value = target + nextError;
    this.velocity = nextVelocity;
    return true;
  }

  public reset(): void {
    this.value = 0.0;
    this.velocity = 0.0;
  }
}

export interface WordSpringTiming {
  duration: number;
  stagger: number;
  returnOffset: number;
}

export interface WordSpringTuning {
  scaleGain: number;
  shiftGain: number;
  liftAdjustment: number;
  maxResponseSec: number;
  returnResponseScale: number;
  glowRecoveryScale: number;
  glowOpacityMax: number;
  glowRadiusPt: number;
}

export interface WordSpringPose {
  expansion: number;
  liftY: number;
}

const DEGLOW_STIFFNESS = 14.0;
const DEGLOW_DAMPING = 7.0;

export function createWordSpringTiming(duration: number, glyphCount: number): WordSpringTiming {
  // 对齐 Apple 0x95c834 / 0x95c8e8：单/双字分母兜底 max(3, N) 保持自然起落节奏
  const effectiveCount = Math.max(3, glyphCount);
  const average = duration / effectiveCount;
  const stagger = glyphCount <= 1 ? Math.min(0.15, 0.25 * average) : Math.min(0.4, 0.4 * average);
  const returnOffset = 2.0 * average;
  return { duration, stagger, returnOffset };
}

function clamp(v: number, lo: number, hi: number): number {
  return Math.max(lo, Math.min(hi, v));
}

export function createWordSpringTuning(config: EngineConfig): WordSpringTuning {
  const baseGain = Math.max(0.0, Math.min(1.24, config.longNoteScale) - 1.0);
  const expStrength = clamp(config.longNoteExpansionStrength ?? 1.0, 0.0, 1.5);
  const shiftStrength = clamp(config.longNoteShiftStrength ?? 1.0, 0.0, 1.5);
  const liftStrength = clamp(config.longNoteLiftStrength ?? 1.05, 0.0, 1.5);

  // 兼容旧配置存储值（旧 longNoteRecoverySec 默认 2.0s / unitReleaseSec 默认 0.6s）
  return {
    scaleGain: baseGain * expStrength,
    shiftGain: baseGain * shiftStrength,
    liftAdjustment: liftStrength - 1.0,
    maxResponseSec: clamp(config.longNoteRiseSec, 0.5, 5.0),
    returnResponseScale: clamp(config.longNoteRecoverySec, 0.25, 3.0),
    glowRecoveryScale: clamp(config.unitReleaseSec, 0.25, 3.0),
    glowOpacityMax: clamp(config.bloomIntensity, 0.0, 1.5),
    glowRadiusPt:
      config.bloomRadius < 1.8
        ? clamp(config.bloomRadius * 12.5, 2.5, 10.0)
        : clamp(config.bloomRadius, 1.5, 16.0),
  };
}

function criticalStep(x: number): number {
  return 1.0 - (1.0 + x) * Math.exp(-x);
}

export function sampleWordSpringGlyph(
  timing: WordSpringTiming,
  age: number,
  index: number,
  tuning: WordSpringTuning,
  emphasisFactor = 1.0
): WordSpringPose {
  const elapsed = age - (index + 1) * timing.stagger;
  if (elapsed <= 0) return { expansion: 0, liftY: 0 };

  const response = Math.max(1e-6, Math.min(timing.duration, tuning.maxResponseSec));
  const riseOmega = (2.0 * Math.PI) / response;
  const lifted = criticalStep(elapsed * riseOmega);

  let rawExpansion: number;
  if (elapsed <= timing.returnOffset) {
    rawExpansion = lifted;
  } else {
    // 唱完后由回落弹簧自然收敛，切换点保持位置与速度 C¹ 连续
    const recoveryOmega = riseOmega / tuning.returnResponseScale;
    const turn = timing.returnOffset * riseOmega;
    const position = criticalStep(turn);
    const velocity = (turn * Math.exp(-turn) * riseOmega) / recoveryOmega;
    const release = (elapsed - timing.returnOffset) * recoveryOmega;
    rawExpansion = (position + (velocity + position) * release) * Math.exp(-release);
  }

  const expansion = rawExpansion * emphasisFactor;
  const liftY = -APPLE_LYRIC_CONSTANTS.settledLiftPx * (lifted + tuning.liftAdjustment * expansion);
  return { expansion, liftY };
}

export function sampleWordSpringGlow(
  timing: WordSpringTiming,
  age: number,
  tuning: WordSpringTuning,
  emphasisFactor = 1.0
): number {
  if (age <= 0) return 0;

  const response = Math.max(1e-6, Math.min(timing.duration, tuning.maxResponseSec));
  const omega = (2.0 * Math.PI) / response;
  const glowFactor = Math.sqrt(Math.max(0.0, emphasisFactor));
  const level = criticalStep(Math.min(age, timing.duration) * omega) * glowFactor;
  if (age <= timing.duration) return level;

  // 唱完后触发 Apple deglowTask（k=14, c=7）阻尼退光至 0
  const release = (age - timing.duration) / tuning.glowRecoveryScale;
  const halfDamping = DEGLOW_DAMPING * 0.5;
  const frequency = Math.sqrt(DEGLOW_STIFFNESS - halfDamping * halfDamping);
  const recovery =
    Math.exp(-halfDamping * release) *
    (Math.cos(frequency * release) + (halfDamping / frequency) * Math.sin(frequency * release));
  return level * Math.max(0.0, recovery);
}

export function computeEmphasisFactor(
  lang: LangTag,
  duration: number,
  threshold: number,
  config: Pick<EngineConfig, 'zhBaseDurationSec'>
): number {
  if (lang === 'zh') {
    const progress = clamp(
      (duration - config.zhBaseDurationSec) / APPLE_LYRIC_CONSTANTS.zhEmphasisDurationRampSec,
      0.0,
      1.0
    );
    return (
      APPLE_LYRIC_CONSTANTS.zhEmphasisFloor +
      (1.0 - APPLE_LYRIC_CONSTANTS.zhEmphasisFloor) * progress
    );
  }
  const progress = clamp((duration - threshold) / APPLE_LYRIC_CONSTANTS.emphasisRampSec, 0.0, 1.0);
  return APPLE_LYRIC_CONSTANTS.emphasisFloor + (1.0 - APPLE_LYRIC_CONSTANTS.emphasisFloor) * progress;
}
