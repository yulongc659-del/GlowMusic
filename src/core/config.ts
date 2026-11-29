export type ZhTriggerMode = 'unit' | 'phrase' | 'char';

export const MAX_LONG_NOTE_PHRASE_CHARACTERS = 7;
export const LONG_NOTE_LIFT_TIMING = { leadSec: 0.14, followingPhraseLeadSec: 0, riseSec: 0.9, edgeFraction: 0.14 };

export interface EngineConfig {
  // Language-aware dynamic long-note thresholds
  zhBaseDurationSec: number; // T_base: 0.5 - 1.8s
  zhStepDurationSec: number; // T_step: 0.2 - 0.8s
  enWordDurationSec: number; // T_word: 0.5 - 2.0s

  zhTriggerMode: ZhTriggerMode;
  liftHeightPx: number; // 0 - 8px
  scaleBoost: number; // 1.00 - 1.12
  waveSpread: number; // 1.0 - 4.0 chars
  releaseTailSec: number; // 0.3 - 2.0s

  // Restrained, translucent Optical Bloom (WebGL2 Dual-Kawase + Soft-Knee limiter)
  bloomIntensity: number; // 0.0 - 2.5
  bloomRadius: number; // 0.4 - 2.8
  bloomTintMix: number; // 0.0 - 1.0

  // Cascade wave spring scroll physics (critically damped ~0.99 by default)
  springStiffness: number; // 60 - 360
  springDamping: number; // 10 - 45
  lineCascadeDelayMs: number; // 0 - 50ms

  // Depth of field & fluid background
  maxDofBlurPx: number; // 0 - 12px
  scrimStrength: number; // 0.1 - 0.65

  // Preview audio synth for mock tracks
  synthAudioEnabled: boolean;
}

export const DEFAULT_ENGINE_CONFIG: EngineConfig = {
  zhBaseDurationSec: 1.20,
  zhStepDurationSec: 0.60,
  enWordDurationSec: 1.0,

  zhTriggerMode: 'unit',
  liftHeightPx: 4.0,
  scaleBoost: 1.032,
  waveSpread: 2.4,
  releaseTailSec: 1.1,

  bloomIntensity: 1.20,
  bloomRadius: 0.40,
  bloomTintMix: 1.0,

  springStiffness: 175,
  springDamping: 26.2, // zeta = 0.99 (critically damped, zero bounce)
  lineCascadeDelayMs: 22,

  maxDofBlurPx: 5.5,
  scrimStrength: 0.38,

  synthAudioEnabled: true,
};

/**
 * Structured export schema tailored for 1:1 migration to macOS/iOS SwiftUI + Metal.
 */
export function buildSwiftMigrationExport(config: EngineConfig) {
  const dampingRatio = config.springDamping / (2 * Math.sqrt(Math.max(1, config.springStiffness)));
  return {
    schema: 'apple-music-lyric-engine/v2.1-silk-wave',
    exportedAt: new Date().toISOString(),
    targetPlatforms: ['WebGL2-GlyphAtlas', 'SwiftUI+Metal'],
    longNote: {
      zhTriggerMode: config.zhTriggerMode,
      maxLyricLineCharacters: MAX_LONG_NOTE_PHRASE_CHARACTERS,
      characterLimitScope: 'per-space-delimited-phrase-per-language',
      dynamicThresholdModel: {
        cjkFormula: 'T_min(N) = zhBaseDurationSec + (N - 1) * zhStepDurationSec',
        zhBaseDurationSec: Number(config.zhBaseDurationSec.toFixed(3)),
        zhStepDurationSec: Number(config.zhStepDurationSec.toFixed(3)),
        enWordDurationSec: Number(config.enWordDurationSec.toFixed(3)),
      },
      envelopeModel: 'SpatialCoupledSilkWave+SlowRelease',
      liftTiming: { ...LONG_NOTE_LIFT_TIMING, curve: 'linear-with-eased-edges' },
      maxLiftPt: Number(config.liftHeightPx.toFixed(2)),
      peakScale: Number(config.scaleBoost.toFixed(4)),
      waveSpreadChars: Number(config.waveSpread.toFixed(2)),
      releaseTailSeconds: Number(config.releaseTailSec.toFixed(2)),
      unitCollectiveBuoyancy: 0.28,
      releaseDampingRatio: 1.0,
    },
    opticalBloom: {
      pipeline: 'UnifiedGL-DualKawase4Level-SoftKneeReinhard',
      premultipliedAlpha: true,
      intensity: Number(config.bloomIntensity.toFixed(3)),
      radius: Number(config.bloomRadius.toFixed(3)),
      albumHighlightTintMix: Number(config.bloomTintMix.toFixed(3)),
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
      colorAnchors: 6,
      domainWarpOctaves: 2,
    },
  };
}
