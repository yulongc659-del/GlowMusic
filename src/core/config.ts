export type ZhTriggerMode = 'unit' | 'phrase' | 'char';

export const LONG_NOTE_CHARACTER_LIMITS = { zh: 7, en: 7, other: 7 } as const;
export const MIN_ENGLISH_LONG_NOTE_DURATION_SEC = 0.50;
export const LYRIC_SWEEP_FEATHER_EM = 0.55;
export const ORDINARY_LYRIC_LIFT = {
  heightEm: 0.056,
  maxHeightPx: 2.0,
  baseRiseSec: 0.55,
  syllableDurationWeight: 0.55,
  maxShortNoteRiseSec: 0.90,
};

export const LONG_NOTE_MOTION = {
  maxScale: 1.24,
  deformationDelaySec: 0.08,
  maxRiseSec: 5.00,
  maxRecoverySec: 3.00,
  risePerGlyphSec: 0.12,
  recoveryPerGlyphSec: 0.25,
  edgeExpansionLimitPx: 4.5,
  depthExpansionPeak: 0.07,
  hanTrackingEm: 0.105,
  englishLongNoteTrackingEm: 0.048,
  englishLongNoteGapPerInkWidth: 0.055,
  hanContourWidthShare: 0.10,
  hanContourLiftPx: 1.4,
  contourLeadSec: 0.12,
  contourLiftPx: 1.05,
  contourMaxRadiusPx: 0.55,
  contourWidthShare: 0.22,
  lensBufferChars: 1.5,
  lensDampingSec: 0.020,
  glowAttackProgress: 0.23,
  glowFadeProgress: 0.73,
  glowEndWeight: 0.46,
  baseGlow: 0.38,
  lensGlow: 0.62,
};

export const ENGLISH_LONG_NOTE_WAVE = {
  leadSec: 0.14,
  riseSec: 0.90,
  tailSec: 1.10,
  liftPx: 4.0,
  scaleDelta: 0.032,
  spread: 2.4 * 1.45,
  referenceScale: 1.12,
  referenceRiseSec: 0.95,
  referenceRecoverySec: 1.55,
};

export interface EngineConfig {
  // Language-aware dynamic long-note thresholds
  zhBaseDurationSec: number; // T_base: 0.5 - 1.8s
  zhStepDurationSec: number; // T_step: 0.2 - 0.8s
  enWordDurationSec: number; // T_word: 0.5 - 2.0s

  zhTriggerMode: ZhTriggerMode;
  longNoteScale: number;
  longNoteRiseSec: number;
  longNoteRecoverySec: number;
  longNoteExpansionStrength?: number; // multiplier, 0 to 1.5
  longNoteLiftStrength?: number; // multiplier, 0 to 2.0
  longNoteShiftStrength?: number; // multiplier, 0 to 1.5
  lensSigma: number; // 0.8 - 3.0 characters
  releaseTailSec: number; // 0.3 - 2.0s
  unitReleaseSec: number; // 0.45 - 0.70s

  // Restrained, translucent Optical Bloom (WebGL2 Dual-Kawase + Soft-Knee limiter)
  bloomIntensity: number; // 0.0 - 2.5
  bloomRadius: number; // 0.4 - 2.8
  bloomTintMix: number; // 0.0 - 1.0

  // Cascade wave spring scroll physics (critically damped ~0.99 by default)
  springStiffness: number; // 60 - 360
  springDamping: number; // 10 - 45
  lineCascadeDelayMs: number; // 0 - 50ms

  // Depth of field & dark-velvet fluid background
  maxDofBlurPx: number; // 0 - 12px
  scrimStrength: number; // 0.0 - 0.85 (darkness / velvet scrim)
  bgSaturation: number; // 0.20 - 1.40 (color intensity)
  bgDepthContrast: number; // 0.50 - 1.50 (shadow/mist contrast)

  // Preview audio synth for mock tracks
  synthAudioEnabled: boolean;
}

export interface FluidVelvetPreset {
  id: 'velvet' | 'midnight' | 'vivid';
  label: string;
  scrimStrength: number;
  bgSaturation: number;
  bgDepthContrast: number;
}

export const FLUID_VELVET_PRESETS: readonly FluidVelvetPreset[] = [
  { id: 'velvet', label: '原版流光', scrimStrength: 0.22, bgSaturation: 1.00, bgDepthContrast: 1.04 },
  { id: 'vivid', label: '鲜活绚丽', scrimStrength: 0.06, bgSaturation: 1.22, bgDepthContrast: 0.94 },
  { id: 'midnight', label: '极夜暗丝绒', scrimStrength: 0.52, bgSaturation: 0.80, bgDepthContrast: 1.14 },
];

export const DEFAULT_ENGINE_CONFIG: EngineConfig = {
  zhBaseDurationSec: 1.45,
  zhStepDurationSec: 0.70,
  enWordDurationSec: 1.20,

  zhTriggerMode: 'unit',
  longNoteScale: 1.14,
  longNoteRiseSec: 3.00,
  longNoteRecoverySec: 1.00,
  longNoteExpansionStrength: 1.00,
  longNoteLiftStrength: 1.80,
  longNoteShiftStrength: 1.00,
  lensSigma: 1.00,
  releaseTailSec: 2.00,
  unitReleaseSec: 1.00,

  bloomIntensity: 0.50,
  bloomRadius: 5.0,
  bloomTintMix: 0.0,

  springStiffness: 175,
  springDamping: 26.2, // zeta = 0.99 (base scale; Apple adaptive line spring uses 0.90..0.78)
  lineCascadeDelayMs: 50,

  maxDofBlurPx: 5.5,
  scrimStrength: 0.22,
  bgSaturation: 1.00,
  bgDepthContrast: 1.04,

  synthAudioEnabled: true,
};

export function getEnglishLongNoteMotion(config: EngineConfig) {
  // Keep the slider-to-motion calibration fixed when the startup preset changes.
  const wave = ENGLISH_LONG_NOTE_WAVE;
  return {
    scaleDelta: wave.scaleDelta *
      (Math.max(1, Math.min(config.longNoteScale, LONG_NOTE_MOTION.maxScale)) - 1) / (wave.referenceScale - 1),
    riseSec: wave.riseSec * config.longNoteRiseSec / wave.referenceRiseSec,
    tailSec: Math.max(0.25, wave.tailSec * config.longNoteRecoverySec / wave.referenceRecoverySec),
  };
}

/**
 * Structured export schema tailored for 1:1 migration to macOS/iOS SwiftUI + Metal.
 */
export function buildSwiftMigrationExport(config: EngineConfig) {
  const dampingRatio = config.springDamping / (2 * Math.sqrt(Math.max(1, config.springStiffness)));
  return {
    schema: 'apple-music-lyric-engine/v2.1-silk-wave',
    exportedAt: new Date().toISOString(),
    targetPlatforms: ['WebGL2-GlyphAtlas', 'SwiftUI+Metal'],
    ordinaryLift: {
      ...ORDINARY_LYRIC_LIFT,
      startsAt: 'glyph-onset',
      curve: 'smoothstep',
      holdAfterRise: true,
    },
    longNote: {
      zhTriggerMode: config.zhTriggerMode,
      maxLyricLineCharacters: LONG_NOTE_CHARACTER_LIMITS.zh,
      maxPhraseCharactersByLanguage: { ...LONG_NOTE_CHARACTER_LIMITS },
      characterLimitScope: 'per-space-delimited-phrase-per-language',
      dynamicThresholdModel: {
        cjkFormula: 'T_min(N) = zhBaseDurationSec + (N - 1) * zhStepDurationSec',
        zhBaseDurationSec: Number(config.zhBaseDurationSec.toFixed(3)),
        zhStepDurationSec: Number(config.zhStepDurationSec.toFixed(3)),
        enWordDurationSec: Number(config.enWordDurationSec.toFixed(3)),
      },
      envelopeModel: 'ContinuousGlyphExpansion',
      scaleTiming: {
        startsAt: 'glyph-onset',
        curve: 'smootherstep',
        delaySeconds: LONG_NOTE_MOTION.deformationDelaySec,
        riseSeconds: config.longNoteRiseSec,
        recoverySeconds: config.longNoteRecoverySec,
        maxRiseSeconds: LONG_NOTE_MOTION.maxRiseSec,
        maxRecoverySeconds: LONG_NOTE_MOTION.maxRecoverySec,
        risePerGlyphDuration: LONG_NOTE_MOTION.risePerGlyphSec,
        recoveryPerGlyphDuration: LONG_NOTE_MOTION.recoveryPerGlyphSec,
      },
      maxScale: config.longNoteScale,
      scaleOrigin: 'ink-bottom-center',
      elasticKerning: 0,
      perEdgeExpansionLimitPt: LONG_NOTE_MOTION.edgeExpansionLimitPx,
      hanExpansion: {
        anchor: 'fixed-ink-center-x',
        trackingEm: LONG_NOTE_MOTION.hanTrackingEm,
        contourWidthShare: LONG_NOTE_MOTION.hanContourWidthShare,
        liftPt: LONG_NOTE_MOTION.hanContourLiftPx,
      },
      englishLongNoteTrackingEm: LONG_NOTE_MOTION.englishLongNoteTrackingEm,
      englishLongNoteGapPerInkWidth: LONG_NOTE_MOTION.englishLongNoteGapPerInkWidth,
      englishExpansion: {
        scope: 'traveling-word-wave',
        releaseCurve: 'critically-damped-from-word-end',
        anchor: 'fixed-ink-center-x',
        firstPhraseLeadSeconds: ENGLISH_LONG_NOTE_WAVE.leadSec,
        liftPt: ENGLISH_LONG_NOTE_WAVE.liftPx,
        spreadCharacters: ENGLISH_LONG_NOTE_WAVE.spread,
        ...getEnglishLongNoteMotion(config),
      },
      contour: {
        leadSeconds: LONG_NOTE_MOTION.contourLeadSec,
        liftPt: LONG_NOTE_MOTION.contourLiftPx,
        maxRadiusPt: LONG_NOTE_MOTION.contourMaxRadiusPx,
        widthShare: LONG_NOTE_MOTION.contourWidthShare,
      },
      sweepFeatherEm: LYRIC_SWEEP_FEATHER_EM,
      releaseTailSeconds: Number(config.releaseTailSec.toFixed(2)),
    },
    opticalBloom: {
      pipeline: 'UnifiedGL-DualKawase4Level-SoftKneeReinhard',
      premultipliedAlpha: true,
      intensity: Number(config.bloomIntensity.toFixed(3)),
      radius: Number(config.bloomRadius.toFixed(3)),
      albumHighlightTintMix: Number(config.bloomTintMix.toFixed(3)),
      baseGlowWeight: LONG_NOTE_MOTION.baseGlow,
      lensGlowWeight: LONG_NOTE_MOTION.lensGlow,
      attackProgress: LONG_NOTE_MOTION.glowAttackProgress,
      fadeProgress: LONG_NOTE_MOTION.glowFadeProgress,
      endWeight: LONG_NOTE_MOTION.glowEndWeight,
      lensSigma: Number(config.lensSigma.toFixed(2)),
      lensBufferChars: LONG_NOTE_MOTION.lensBufferChars,
      lensDampingSeconds: LONG_NOTE_MOTION.lensDampingSec,
      unitReleaseSeconds: Number(config.unitReleaseSec.toFixed(2)),
    },
    scrollPhysics: {
      integrator: 'SemiImplicitEuler',
      fixedSubstepHz: 240,
      floatingPointCoordinates: true,
      anchorViewportYRatio: 0.25,
      stiffness: Number(config.springStiffness.toFixed(1)),
      damping: Number(config.springDamping.toFixed(2)),
      effectiveDampingRatioZeta: Number(dampingRatio.toFixed(3)),
      cascadeDelayPerLineMs: Math.round(config.lineCascadeDelayMs),
    },
    depthOfField: {
      maxBlurRadiusPt: Number(config.maxDofBlurPx.toFixed(2)),
      strategy: 'PrebakedGpuAtlasBlurMips',
    },
    fluidBackground: {
      scrimStrength: Number(config.scrimStrength.toFixed(3)),
      bgSaturation: Number(config.bgSaturation.toFixed(3)),
      bgDepthContrast: Number(config.bgDepthContrast.toFixed(3)),
      colorAnchors: 6,
      domainWarpOctaves: 2,
    },
  };
}
