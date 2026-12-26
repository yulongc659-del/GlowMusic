import { DEFAULT_ENGINE_CONFIG, type EngineConfig } from '../../src/core/config';
import { computeUnitThreshold } from '../../src/core/engine/longNote';
import {
  computeEmphasisFactor, createWordSpringTiming, createWordSpringTuning,
  OrdinaryLiftSpring, sampleWordSpringGlow, sampleWordSpringGlyph,
} from '../../src/core/engine/wordSpring';
import timing from '../fixtures/timing.json';

// v3.1 golden baseline matching tests/fixtures/springs-golden.json
const config: EngineConfig = {
  ...DEFAULT_ENGINE_CONFIG,
  zhBaseDurationSec: 1.20,
  zhStepDurationSec: 0.60,
  enWordDurationSec: 1.0,
  longNoteLiftStrength: 1.70,
};

export function sampleSprings() {
  const tuning = createWordSpringTuning(config);
  const { rates, checkpointsSec, releaseOrdinarySec, scenarios } = timing.springs;
  return rates.map((rate) => {
    const ordinary = new OrdinaryLiftSpring();
    const ordinaryTrace = [];
    let tick = 0;
    for (const seconds of checkpointsSec) {
      while (tick < Math.round(seconds * rate)) {
        ordinary.step(tick < Math.round(releaseOrdinarySec * rate) ? 1 : 0, 1 / rate);
        tick++;
      }
      ordinaryTrace.push([ordinary.value, ordinary.velocity]);
    }
    const word = scenarios.map(({ name, lang, duration, glyphCount }) => {
      const language = lang === 'zh' ? 'zh' : 'en';
      const intervals = createWordSpringTiming(duration, glyphCount);
      const threshold = computeUnitThreshold(language, glyphCount, config);
      const emphasis = computeEmphasisFactor(language, duration, threshold, config);
      const samples = checkpointsSec.map((seconds) => {
        const time = Math.round(seconds * rate) / rate;
        return [
          sampleWordSpringGlow(intervals, time, tuning, emphasis),
          ...Array.from({ length: glyphCount }, (_, i) => {
            const pose = sampleWordSpringGlyph(intervals, time, i, tuning, emphasis);
            return [pose.expansion, pose.liftY];
          }).flat(),
        ];
      });
      return { name, samples };
    });
    return { rate, ordinary: ordinaryTrace, word };
  });
}
