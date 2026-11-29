import { LONG_NOTE_LIFT_TIMING, MAX_LONG_NOTE_PHRASE_CHARACTERS, type EngineConfig, type ZhTriggerMode } from '../config';
import type { LangTag, LyricLine, LyricSyllable } from '../lyrics/types';

export interface UnitCharSpan {
  startTime: number;
  endTime: number;
}

export interface LongNoteUnit {
  unitId: string;
  text: string;
  lang: LangTag;
  startTime: number;
  endTime: number;
  duration: number;
  requiredThreshold: number;
  blockedByPhraseLength: boolean;
  liftLeadSec: number;
  isLongNote: boolean;
  totalChars: number;
  lyricCharCount: number;
  /** Continuous per-character timing spans for smooth cursor interpolation */
  charSpans: UnitCharSpan[];
}

export interface LongNoteGlyph {
  unit: LongNoteUnit;
  unitCharIndex: number;
}

interface EffectSyllable extends LyricSyllable {
  firstGlyph: number;
}

export interface UnitDiagnostic {
  unitId: string;
  text: string;
  lang: LangTag;
  charCount: number;
  actualDuration: number;
  requiredThreshold: number;
  blockedByPhraseLength: boolean;
  triggered: boolean;
}

export interface CharLongNoteSample {
  /** 0..1 geometric silk-wave lift envelope */
  envelope: number;
  /** Vertical elastic lift in floating-point px (negative = upward) */
  liftY: number;
  /** Subtle breathing scale factor (>= 1.0) */
  scale: number;
  /** Soft-capped optical veil glow weight (0..1) */
  glowWeight: number;
  /** Whether this char belongs to a triggered long-note unit */
  isLongNote: boolean;
}

const PUNCTUATION_SPLIT_REGEX = /[，。！？、；：,.!?;:·—…()（）[\]【】""''「」『』]/;

let zhSegmenter: Intl.Segmenter | null = null;
function getZhSegmenter(): Intl.Segmenter | null {
  if (zhSegmenter) return zhSegmenter;
  if (typeof Intl !== 'undefined' && 'Segmenter' in Intl) {
    zhSegmenter = new Intl.Segmenter('zh-CN', { granularity: 'word' });
  }
  return zhSegmenter;
}

const graphemeSegmenter = typeof Intl.Segmenter === 'function'
  ? new Intl.Segmenter(undefined, { granularity: 'grapheme' })
  : undefined;

function glyphLanguage(glyph: string): LangTag | undefined {
  if (/\p{Script=Han}/u.test(glyph)) return 'zh';
  if (/[\p{Script=Latin}\p{Decimal_Number}]/u.test(glyph)) return 'en';
  if (/^[\s\p{Punctuation}\p{Mark}\p{Format}]+$/u.test(glyph)) return undefined;
  return 'other';
}

function countLyricCharacters(syllables: readonly LyricSyllable[]): Record<LangTag, number> {
  const text = syllables.map((syllable) => syllable.text).join('').normalize('NFC');
  const characters = graphemeSegmenter
    ? Array.from(graphemeSegmenter.segment(text), ({ segment }) => segment)
    : Array.from(text);
  const counts = { zh: 0, en: 0, other: 0 };
  for (const character of characters) {
    const lang = glyphLanguage(character);
    if (lang) counts[lang]++;
  }
  return counts;
}

// A timed span may contain both script changes and explicit spaces. Keep its original
// glyph indices while splitting only the inputs to the effect engine.
function splitEffectSyllable(syllable: LyricSyllable): EffectSyllable[] {
  const glyphs = Array.from(syllable.text);
  const pieces: EffectSyllable[] = [];
  const duration = Math.max(0, syllable.endTime - syllable.startTime);
  let firstGlyph = 0;
  let lang: LangTag | undefined;
  const appendPiece = (endGlyph: number, hasTrailingSpace: boolean) => {
    if (endGlyph <= firstGlyph) return;
    pieces.push({
      ...syllable,
      text: glyphs.slice(firstGlyph, endGlyph).join(''),
      lang: lang ?? syllable.lang,
      firstGlyph,
      startTime: syllable.startTime + duration * firstGlyph / glyphs.length,
      endTime: endGlyph === glyphs.length
        ? syllable.endTime
        : syllable.startTime + duration * endGlyph / glyphs.length,
      hasTrailingSpace,
    });
  };
  for (let index = 0; index < glyphs.length; index++) {
    const glyph = glyphs[index];
    if (/\s/u.test(glyph)) {
      appendPiece(index, true);
      firstGlyph = index + 1;
      lang = undefined;
      continue;
    }
    const nextLanguage = glyphLanguage(glyph);
    if (lang && nextLanguage && nextLanguage !== lang) {
      appendPiece(index, false);
      firstGlyph = index;
    }
    lang = nextLanguage ?? lang;
  }
  appendPiece(glyphs.length, syllable.hasTrailingSpace);
  return pieces;
}

/**
 * Language-Aware Dynamic Character-Duration Threshold Model:
 *  - CJK / Chinese unit of N chars: T_min(N) = T_base + (N - 1) * T_step
 *  - English / Latin word: independent T_word
 */
export function computeUnitThreshold(
  lang: LangTag,
  charCount: number,
  config: Pick<EngineConfig, 'zhBaseDurationSec' | 'zhStepDurationSec' | 'enWordDurationSec'>
): number {
  if (lang === 'zh') {
    const n = Math.max(1, charCount);
    return config.zhBaseDurationSec + (n - 1) * config.zhStepDurationSec;
  }
  return config.enWordDurationSec;
}

function groupEffectSyllables(syls: EffectSyllable[], mode: ZhTriggerMode): EffectSyllable[][] {
  if (mode === 'char') return syls.map((syllable) => [syllable]);
  const groups: EffectSyllable[][] = [];
  let i = 0;
  while (i < syls.length) {
    const cur = syls[i];

    if (cur.lang !== 'zh') {
      groups.push([cur]);
      i++;
      continue;
    }

    const runStart = i;
    while (i + 1 < syls.length) {
      const a = syls[i];
      const b = syls[i + 1];
      if (b.lang !== 'zh') break;
      if (PUNCTUATION_SPLIT_REGEX.test(a.text) || PUNCTUATION_SPLIT_REGEX.test(b.text)) break;
      if (b.startTime - a.endTime > 0.36) break;
      i++;
    }
    const cjkRun = syls.slice(runStart, i + 1);
    i++;

    if (mode === 'unit') {
      groups.push(cjkRun);
    } else {
      const joined = cjkRun.map((s) => s.text).join('');
      const segmenter = getZhSegmenter();
      if (segmenter) {
        const sylCharRanges: { start: number; end: number; syl: EffectSyllable }[] = [];
        let pos = 0;
        for (const s of cjkRun) {
          sylCharRanges.push({ start: pos, end: pos + s.text.length, syl: s });
          pos += s.text.length;
        }

        let rangeIdx = 0;
        for (const seg of segmenter.segment(joined)) {
          const segEnd = seg.index + seg.segment.length;
          const group: EffectSyllable[] = [];
          while (rangeIdx < sylCharRanges.length && sylCharRanges[rangeIdx].start < segEnd) {
            group.push(sylCharRanges[rangeIdx].syl);
            rangeIdx++;
          }
          if (group.length > 0) groups.push(group);
        }
        while (rangeIdx < sylCharRanges.length) {
          groups.push([sylCharRanges[rangeIdx].syl]);
          rangeIdx++;
        }
      } else {
        groups.push(cjkRun);
      }
    }
  }
  return groups;
}

/** Resolves long-note effects using the original lyric spaces as phrase boundaries. */
export function resolveLineLongNoteUnits(
  line: LyricLine,
  config: Pick<EngineConfig, 'zhBaseDurationSec' | 'zhStepDurationSec' | 'enWordDurationSec' | 'zhTriggerMode'>
): { map: Map<string, LongNoteGlyph[]>; list: LongNoteUnit[] } {
  const map = new Map<string, LongNoteGlyph[]>();
  const list: LongNoteUnit[] = [];
  const syllables = line.syllables.flatMap(splitEffectSyllable);
  let phraseStart = 0;
  for (let index = 0; index < syllables.length; index++) {
    if (!syllables[index].hasTrailingSpace && index < syllables.length - 1) continue;

    const phrase = syllables.slice(phraseStart, index + 1);
    const phraseCharacters = countLyricCharacters(phrase);
    const liftLeadSec = phraseStart === 0 ? LONG_NOTE_LIFT_TIMING.leadSec : LONG_NOTE_LIFT_TIMING.followingPhraseLeadSec;

    for (const group of groupEffectSyllables(phrase, config.zhTriggerMode)) {
      const { lang, startTime } = group[0];
      const { endTime } = group[group.length - 1];
      const duration = Math.max(0, endTime - startTime);
      const charSpans: UnitCharSpan[] = [];
      for (const syllable of group) {
        const count = Array.from(syllable.text).length;
        const spanDuration = Math.max(0.04, syllable.endTime - syllable.startTime);
        for (let k = 0; k < count; k++) {
          charSpans.push({
            startTime: syllable.startTime + (spanDuration * k) / count,
            endTime: syllable.startTime + (spanDuration * (k + 1)) / count,
          });
        }
      }

      const lyricCharCount = countLyricCharacters(group)[lang];
      const blockedByPhraseLength = phraseCharacters[lang] > MAX_LONG_NOTE_PHRASE_CHARACTERS;
      const requiredThreshold = computeUnitThreshold(lang, lyricCharCount, config);
      const isLongNote = lyricCharCount > 0 && !blockedByPhraseLength && duration >= requiredThreshold - 0.005;
      const unit: LongNoteUnit = {
        unitId: group.map((g) => `${g.id}:${g.firstGlyph}`).join('+'),
        text: group.map((g) => g.text).join(''),
        lang,
        startTime,
        endTime,
        duration,
        requiredThreshold,
        blockedByPhraseLength,
        liftLeadSec,
        isLongNote,
        totalChars: charSpans.length,
        lyricCharCount,
        charSpans,
      };
      list.push(unit);
      if (!isLongNote) continue;

      let unitCharIndex = 0;
      for (const syllable of group) {
        const glyphs = map.get(syllable.id) ?? [];
        const count = Array.from(syllable.text).length;
        for (let k = 0; k < count; k++) {
          glyphs[syllable.firstGlyph + k] = { unit, unitCharIndex: unitCharIndex++ };
        }
        map.set(syllable.id, glyphs);
      }
    }
    phraseStart = index + 1;
  }

  return { map, list };
}

export function inspectLineDiagnostics(
  line: LyricLine | undefined,
  config: Pick<EngineConfig, 'zhBaseDurationSec' | 'zhStepDurationSec' | 'enWordDurationSec' | 'zhTriggerMode'>
): UnitDiagnostic[] {
  if (!line) return [];
  const { list } = resolveLineLongNoteUnits(line, config);
  return list.map(describeLongNoteUnit);
}

export function describeLongNoteUnit(unit: LongNoteUnit): UnitDiagnostic {
  return {
    unitId: unit.unitId,
    text: unit.text,
    lang: unit.lang,
    charCount: unit.lyricCharCount,
    actualDuration: unit.duration,
    requiredThreshold: unit.requiredThreshold,
    blockedByPhraseLength: unit.blockedByPhraseLength,
    triggered: unit.isLongNote,
  };
}

function smoothstep(edge0: number, edge1: number, x: number): number {
  const t = Math.max(0, Math.min(1, (x - edge0) / Math.max(0.0001, edge1 - edge0)));
  return t * t * (3 - 2 * t);
}

function linearLift(progress: number): number {
  const t = Math.max(0, Math.min(1, progress));
  const edge = LONG_NOTE_LIFT_TIMING.edgeFraction;
  const slope = 1 / (1 - edge);
  // The middle runs at constant speed. Quadratic ends start and stop at zero speed.
  if (t < edge) return (slope * t * t) / (2 * edge);
  if (t > 1 - edge) return 1 - (slope * (1 - t) ** 2) / (2 * edge);
  return slope * (t - edge / 2);
}

/**
 * Critically damped feathery settle (zeta = 1.0, zero overshoot):
 * Smoothly glides from 1 -> 0 over `releaseTailSec` like a feather settling on water.
 */
function slowFeatheryRelease(dt: number, releaseTailSec: number): number {
  if (dt <= 0) return 1.0;
  const tau = Math.max(0.25, releaseTailSec);
  const omega = 3.35 / tau; // ~0.18 remaining at 1*tau, ~0.04 at 1.5*tau
  const wt = omega * dt;
  const val = (1 + wt) * Math.exp(-wt);
  return val < 0.002 ? 0 : val;
}

/**
 * Computes the continuous floating-point vocal sweep cursor position u_cursor in [0, M]
 * across all M characters of a LongNoteUnit.
 */
export function computeUnitCursor(unit: LongNoteUnit, nowSec: number): number {
  const m = unit.charSpans.length;
  if (m === 0) return 0;
  if (nowSec <= unit.startTime) return 0;
  if (nowSec >= unit.endTime) return m;

  for (let i = 0; i < m; i++) {
    const sp = unit.charSpans[i];
    if (nowSec <= sp.startTime) {
      return i;
    }
    if (nowSec <= sp.endTime) {
      const dur = Math.max(0.03, sp.endTime - sp.startTime);
      return i + (nowSec - sp.startTime) / dur;
    }
  }
  return m;
}

/**
 * The crest rises first, followed by the quieter lift across the rest of the phrase.
 * Scale and glow ease in as the glyph lifts, and the phrase settles after the unit ends.
 */
export function sampleCharLongNote(
  unit: LongNoteUnit | undefined,
  charIndexInUnit: number,
  charStartSec: number,
  charEndSec: number,
  nowSec: number,
  unitCursor: number,
  config: EngineConfig
): CharLongNoteSample {
  if (!unit || !unit.isLongNote) {
    return {
      envelope: 0,
      liftY: 0,
      scale: 1,
      glowWeight: 0,
      isLongNote: false,
    };
  }

  const unitEntryStart = unit.startTime - unit.liftLeadSec;
  if (nowSec < unitEntryStart) {
    return {
      envelope: 0,
      liftY: 0,
      scale: 1,
      glowWeight: 0,
      isLongNote: true,
    };
  }

  const unitAttack = linearLift((nowSec - unitEntryStart) / LONG_NOTE_LIFT_TIMING.riseSec);
  const unitRelease =
    nowSec <= unit.endTime
      ? 1.0
      : slowFeatheryRelease(nowSec - unit.endTime, config.releaseTailSec);

  const unitCarrier = unitAttack * unitRelease;
  if (unitCarrier <= 0.002) {
    return {
      envelope: 0,
      liftY: 0,
      scale: 1,
      glowWeight: 0,
      isLongNote: true,
    };
  }

  // English letters are narrower horizontally than CJK squares; widen effective char coupling slightly
  const spread = unit.lang === 'en' ? config.waveSpread * 1.45 : config.waveSpread;

  // Spatial position of character k's visual center in unit-char coordinates
  const charPos = charIndexInUnit + 0.5;
  // Signed distance ahead of cursor (>0 = upcoming, <=0 = reached/passed)
  const distAhead = charPos - unitCursor;

  let waveProfile = 1.0;

  if (unit.totalChars <= 1) {
    // A single glyph uses the shared rise directly and starts breathing as it reaches its peak.
    waveProfile = 1.0 + 0.028 * Math.sin((nowSec - unit.startTime) * 3.0) * unitAttack;
  } else if (distAhead > 0) {
    // AHEAD OF CURSOR: wide Gaussian lookahead ribbon so k+1, k+2 smoothly rise into a continuous arc
    const forwardSigma = Math.max(0.55, spread * 0.62);
    const aheadArc = Math.exp(-0.5 * (distAhead / forwardSigma) * (distAhead / forwardSigma));
    const collectiveLift = 0.28 * linearLift(nowSec - unit.startTime);
    waveProfile = collectiveLift + (1.0 - collectiveLift) * aheadArc;
  } else {
    // Maintain a trailing lift as the cursor advances through the rest of the phrase.
    const passedTime = Math.max(0, nowSec - charEndSec);
    const slowWake = Math.exp(-passedTime / Math.max(0.35, config.releaseTailSec * 1.15));
    // Trailing shelf stays gently buoyed (~56%..100%) while the rest of the phrase sings
    const behindDist = Math.abs(distAhead);
    const crestSupport = Math.exp(-0.5 * (behindDist / Math.max(0.8, spread * 0.9)) ** 2);
    waveProfile = Math.max(0.56 + 0.44 * slowWake, 0.48 + 0.52 * crestSupport);
  }

  // Let the release taper the shimmer naturally after the note ends.
  const shimmer = 1.0 + 0.022 * Math.sin((nowSec - unit.startTime) * 2.8 - charIndexInUnit * 0.32);

  const envelope = Math.max(0, Math.min(1.05, unitCarrier * waveProfile * shimmer));
  const liftY = -config.liftHeightPx * envelope;
  const scale = 1.0 + (config.scaleBoost - 1.0) * envelope * smoothstep(0, 0.72, envelope);

  // Optical veil glow: ignites softly as sweep enters char k, stays gracefully lit along the
  // slow trailing wake (matching lift release!), and fades slowly together after unit.endTime.
  const charDur = Math.max(0.06, charEndSec - charStartSec);
  const glowRise = smoothstep(charStartSec - 0.14, charStartSec + Math.min(0.32, charDur * 0.85), nowSec);
  const glowWake =
    nowSec <= charEndSec
      ? 1.0
      : 0.48 + 0.52 * Math.exp(-(nowSec - charEndSec) / Math.max(0.35, config.releaseTailSec * 1.05));

  // Gate the glow on the rise, then let the existing wake and release handle its tail.
  const glowEntry = smoothstep(0, 0.64, unitAttack * waveProfile);
  const glowWeight = Math.min(1.12, glowEntry * glowRise * glowWake * unitRelease * (0.85 + 0.25 * envelope));

  return {
    envelope,
    liftY,
    scale,
    glowWeight,
    isLongNote: true,
  };
}
