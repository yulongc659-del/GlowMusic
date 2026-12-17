import { ENGLISH_LONG_NOTE_WAVE, LONG_NOTE_CHARACTER_LIMITS, LONG_NOTE_MOTION, type EngineConfig, type ZhTriggerMode } from '../config';
import { containsSpaceDelimitedOther } from '../lyrics/parser';
import type { LangTag, LyricLine, LyricSyllable } from '../lyrics/types';
import { computeEmphasisFactor } from './wordSpring';

export interface SweepWordMeta {
  wordLength: number;
  isWordEnd: boolean;
}

export interface LongNoteTiming {
  startTime: number;
  endTime: number;
}

export interface LongNoteUnit extends LongNoteTiming {
  unitId: string;
  text: string;
  lang: LangTag;
  duration: number;
  requiredThreshold: number;
  blockedByPhraseLength: boolean;
  isLongNote: boolean;
  emphasisFactor: number;
  lyricCharCount: number;
  englishWave?: EnglishLongNoteWave;
}

interface EnglishLongNoteWave extends LongNoteTiming {
  leadSec: number;
  glyphSpans: LongNoteTiming[];
}

export interface EnglishLongNoteWaveFrame {
  cursor: number;
  attack: number;
  release: number;
  collectiveLift: number;
}

export interface EnglishLongNoteGlyphFrame {
  frameScale: number;
  frameLiftY: number;
  frameGlow: number;
}

export interface LongNoteGlyph {
  unit: LongNoteUnit;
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

const PUNCTUATION_SPLIT_REGEX = /[，。！？、；：,.!?;:·—…()（）[\]【】""''「」『』]/;
const ENGLISH_WORD_START = /^[\p{Script=Latin}\p{Decimal_Number}'’-]/u;
const ENGLISH_WORD_END = /[\p{Script=Latin}\p{Decimal_Number}'’-]$/u;
const ENGLISH_WORD_JOINER = /^['’-]+$/u;
const LONG_NOTE_BLOCKING_HYPHEN = /[-\u2010\u2011\u2013\uFF0D]/;
const LONG_NOTE_BLOCKING_HYPHEN_ONLY = /^[-\u2010\u2011\u2013\uFF0D]+$/;
const SPACE_DELIMITED_OTHER_WORD_START =
  /^[\p{Script=Hangul}\p{Script=Cyrillic}\p{Script=Greek}\p{Script=Armenian}\p{Script=Georgian}\p{Script=Hebrew}\p{Script=Arabic}'’-]/u;
const SPACE_DELIMITED_OTHER_WORD_END =
  /[\p{Script=Hangul}\p{Script=Cyrillic}\p{Script=Greek}\p{Script=Armenian}\p{Script=Georgian}\p{Script=Hebrew}\p{Script=Arabic}'’-]\p{Mark}*$/u;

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

function canJoinEnglishSpans(left: EffectSyllable, right: EffectSyllable): boolean {
  return !left.hasTrailingSpace &&
    ENGLISH_WORD_END.test(left.text) && ENGLISH_WORD_START.test(right.text);
}

function canJoinSpaceDelimitedOtherSpans(left: EffectSyllable, right: EffectSyllable): boolean {
  return !left.hasTrailingSpace &&
    SPACE_DELIMITED_OTHER_WORD_END.test(left.text) &&
    SPACE_DELIMITED_OTHER_WORD_START.test(right.text);
}

function groupEffectSyllables(syls: EffectSyllable[], mode: ZhTriggerMode): EffectSyllable[][] {
  const groups: EffectSyllable[][] = [];
  let i = 0;
  while (i < syls.length) {
    const cur = syls[i];

    if (cur.lang === 'en') {
      const start = i++;
      while (i < syls.length && canJoinEnglishSpans(syls[i - 1], syls[i])) {
        const next = syls[i];
        const after = syls[i + 1];
        if (ENGLISH_WORD_JOINER.test(next.text)) {
          if (after?.lang !== 'en' || !canJoinEnglishSpans(next, after)) break;
        } else if (next.lang !== 'en') {
          break;
        }
        i++;
      }
      groups.push(syls.slice(start, i));
      continue;
    }

    if (cur.lang === 'other' && containsSpaceDelimitedOther(cur.text)) {
      const start = i++;
      while (i < syls.length && canJoinSpaceDelimitedOtherSpans(syls[i - 1], syls[i])) {
        const next = syls[i];
        const after = syls[i + 1];
        if (ENGLISH_WORD_JOINER.test(next.text)) {
          if (
            after?.lang !== 'other' ||
            !containsSpaceDelimitedOther(after.text) ||
            !canJoinSpaceDelimitedOtherSpans(next, after)
          ) {
            break;
          }
        } else if (next.lang !== 'other' || !containsSpaceDelimitedOther(next.text)) {
          break;
        }
        i++;
      }
      groups.push(syls.slice(start, i));
      continue;
    }

    if (cur.lang !== 'zh' || mode === 'char') {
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

/** 解析整行（含主唱与和声）的逻辑词长度与词尾标记，供扫光四档动态羽化与词间桥接使用 */
export function resolveSweepWordInfo(line: LyricLine): Map<string, SweepWordMeta[]> {
  const result = new Map<string, SweepWordMeta[]>();
  const syllables: EffectSyllable[] = [];
  for (const span of line.syllables) {
    const previous = syllables.at(-1);
    if (
      previous &&
      (previous.lang === 'en' || containsSpaceDelimitedOther(previous.text)) &&
      /^\s/u.test(span.text)
    ) {
      previous.hasTrailingSpace = true;
    }
    syllables.push(...splitEffectSyllable(span));
  }
  let phraseStart = 0;
  for (let index = 0; index < syllables.length; index++) {
    if (!syllables[index].hasTrailingSpace && index < syllables.length - 1) continue;
    const phrase = syllables.slice(phraseStart, index + 1);
    for (const group of groupEffectSyllables(phrase, 'phrase')) {
      let wordLength = 0;
      for (const syl of group) {
        const chars = Array.from(syl.text);
        const nonPunct = chars.filter((c) => !/^[\s\p{Punctuation}\p{Mark}\p{Format}]+$/u.test(c)).length;
        wordLength += nonPunct > 0 ? nonPunct : chars.length;
      }
      for (let gIdx = 0; gIdx < group.length; gIdx++) {
        const syl = group[gIdx];
        const meta: SweepWordMeta = {
          wordLength: Math.max(1, wordLength),
          isWordEnd: gIdx === group.length - 1,
        };
        const arr = result.get(syl.id) ?? [];
        const count = Array.from(syl.text).length;
        for (let k = 0; k < count; k++) {
          arr[syl.firstGlyph + k] = meta;
        }
        result.set(syl.id, arr);
      }
    }
    phraseStart = index + 1;
  }
  return result;
}

/** Resolves long-note effects using the original lyric spaces as phrase boundaries. */
export function resolveLineLongNoteUnits(
  line: LyricLine,
  config: Pick<EngineConfig, 'zhBaseDurationSec' | 'zhStepDurationSec' | 'enWordDurationSec' | 'zhTriggerMode'>
): { map: Map<string, LongNoteGlyph[]>; list: LongNoteUnit[] } {
  const map = new Map<string, LongNoteGlyph[]>();
  const list: LongNoteUnit[] = [];
  // 对齐 Apple Music：和声行禁止自动触发长音强调，仅响应用户手动标注
  if (line.role === 'backing') {
    return { map, list };
  }
  const syllables: EffectSyllable[] = [];
  for (const span of line.syllables) {
    const previous = syllables.at(-1);
    if (
      previous &&
      (previous.lang === 'en' || containsSpaceDelimitedOther(previous.text)) &&
      /^\s/u.test(span.text)
    ) {
      previous.hasTrailingSpace = true;
    }
    syllables.push(...splitEffectSyllable(span));
  }
  let phraseStart = 0;
  for (let index = 0; index < syllables.length; index++) {
    if (!syllables[index].hasTrailingSpace && index < syllables.length - 1) continue;

    const phrase = syllables.slice(phraseStart, index + 1);
    const phraseCharacters = countLyricCharacters(phrase);

    const groups = groupEffectSyllables(phrase, config.zhTriggerMode);
    const groupTexts = groups.map((g) => g.map((s) => s.text).join(''));

    for (let groupIdx = 0; groupIdx < groups.length; groupIdx++) {
      const group = groups[groupIdx];
      const { lang, startTime } = group[0];
      const endTime = (lang === 'en' || lang === 'other')
        ? group.reduce((end, span) => Math.max(end, span.endTime), startTime)
        : group[group.length - 1].endTime;
      const duration = Math.max(0, endTime - startTime);
      const unitText = groupTexts[groupIdx];
      const prevIsHyphen = groupIdx > 0 && LONG_NOTE_BLOCKING_HYPHEN_ONLY.test(groupTexts[groupIdx - 1]);
      const nextIsHyphen = groupIdx + 1 < groupTexts.length && LONG_NOTE_BLOCKING_HYPHEN_ONLY.test(groupTexts[groupIdx + 1]);
      const blockedByHyphen = LONG_NOTE_BLOCKING_HYPHEN.test(unitText) || prevIsHyphen || nextIsHyphen;

      const lyricCharCount = countLyricCharacters(group)[lang];
      const blockedByPhraseLength =
        lang === 'zh' && config.zhTriggerMode === 'char'
          ? lyricCharCount > LONG_NOTE_CHARACTER_LIMITS[lang]
          : phraseCharacters[lang] > LONG_NOTE_CHARACTER_LIMITS[lang];
      const requiredThreshold = computeUnitThreshold(lang, lyricCharCount, config);
      const isLongNote = lyricCharCount > 0 && !blockedByPhraseLength && !blockedByHyphen && duration >= requiredThreshold - 0.005;
      const emphasisFactor = isLongNote
        ? computeEmphasisFactor(lang, duration, requiredThreshold, config)
        : 0.0;
      const unit: LongNoteUnit = {
        unitId: group.map((g) => `${g.id}:${g.firstGlyph}`).join('+'),
        text: unitText,
        lang,
        startTime,
        endTime,
        duration,
        requiredThreshold,
        blockedByPhraseLength,
        isLongNote,
        emphasisFactor,
        lyricCharCount,
      };
      list.push(unit);
      if (!isLongNote) continue;

      const englishWave: EnglishLongNoteWave | undefined = lang === 'en'
        ? { startTime, endTime, leadSec: phraseStart === 0 ? ENGLISH_LONG_NOTE_WAVE.leadSec : 0, glyphSpans: [] }
        : undefined;
      if (englishWave) unit.englishWave = englishWave;
      for (const syllable of group) {
        const glyphs = map.get(syllable.id) ?? [];
        const count = Array.from(syllable.text).length;
        const spanDuration = Math.max(0.04, syllable.endTime - syllable.startTime);
        for (let k = 0; k < count; k++) {
          glyphs[syllable.firstGlyph + k] = { unit };
          if (englishWave) {
            englishWave.glyphSpans.push({
              startTime: syllable.startTime + spanDuration * k / count,
              endTime: syllable.startTime + spanDuration * (k + 1) / count,
            });
          }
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

function smootherstep01(progress: number): number {
  const t = Math.max(0, Math.min(1, progress));
  return t * t * t * (t * (6 * t - 15) + 10);
}

/** A continuous, seekable expansion pulse driven by the authored glyph timing. */
export function sampleLongNoteExpansion(
  glyph: LongNoteTiming,
  nowSec: number,
  riseBaseSec: number,
  recoveryBaseSec: number,
  settledValue = 0,
): number {
  const elapsed = nowSec - glyph.startTime - LONG_NOTE_MOTION.deformationDelaySec;
  if (elapsed <= 0) return 0;
  const duration = Math.max(0, glyph.endTime - glyph.startTime);
  const rise = Math.min(LONG_NOTE_MOTION.maxRiseSec, riseBaseSec + duration * LONG_NOTE_MOTION.risePerGlyphSec);
  if (elapsed <= rise) return smootherstep01(elapsed / rise);
  const recovery = Math.min(LONG_NOTE_MOTION.maxRecoverySec,
    recoveryBaseSec + duration * LONG_NOTE_MOTION.recoveryPerGlyphSec);
  return 1 - (1 - settledValue) * smootherstep01((elapsed - rise) / recovery);
}

function smoothstep01(progress: number): number {
  const t = Math.max(0, Math.min(1, progress));
  return t * t * (3 - 2 * t);
}

function easedLinearRise(progress: number): number {
  const t = Math.max(0, Math.min(1, progress));
  const edge = 0.14;
  const slope = 1 / (1 - edge);
  if (t < edge) return slope * t * t / (2 * edge);
  if (t > 1 - edge) return 1 - slope * (1 - t) ** 2 / (2 * edge);
  return slope * (t - edge / 2);
}

/** The November English wave follows the authored letter spans, including gaps. */
export function sampleEnglishLongNoteWave(
  wave: EnglishLongNoteWave,
  nowSec: number,
  riseSec: number,
  tailSec: number,
  frame: EnglishLongNoteWaveFrame
): void {
  frame.attack = easedLinearRise((nowSec - wave.startTime + wave.leadSec) / riseSec);
  const elapsed = Math.max(0, nowSec - wave.endTime) * 3.35 / tailSec;
  frame.release = (1 + elapsed) * Math.exp(-elapsed);
  frame.collectiveLift = 0.28 * easedLinearRise(nowSec - wave.startTime);
  frame.cursor = nowSec <= wave.startTime ? 0 : wave.glyphSpans.length;
  if (frame.attack * frame.release <= 0.002 || nowSec <= wave.startTime || nowSec >= wave.endTime) return;

  for (let index = 0; index < wave.glyphSpans.length; index++) {
    const span = wave.glyphSpans[index];
    if (nowSec <= span.endTime) {
      frame.cursor = index + Math.max(0, nowSec - span.startTime) / Math.max(0.03, span.endTime - span.startTime);
      break;
    }
  }
}

export function sampleEnglishLongNoteGlow(
  wave: EnglishLongNoteWave,
  frame: EnglishLongNoteWaveFrame,
  glyph: LongNoteTiming,
  index: number,
  nowSec: number,
  tailSec: number,
): number {
  const carrier = frame.attack * frame.release;
  if (carrier <= 0.002) return 0;

  const fromWordStart = nowSec - wave.startTime;
  const distance = index + 0.5 - frame.cursor;
  const passedTime = Math.max(0, nowSec - glyph.endTime);
  const { spread } = ENGLISH_LONG_NOTE_WAVE;
  let profile: number;
  if (wave.glyphSpans.length <= 1) {
    profile = 1 + 0.028 * Math.sin(fromWordStart * 3) * frame.attack;
  } else if (distance > 0) {
    const arc = Math.exp(-0.5 * (distance / (spread * 0.62)) ** 2);
    profile = frame.collectiveLift + (1 - frame.collectiveLift) * arc;
  } else {
    const wake = Math.exp(-passedTime / Math.max(0.35, tailSec * 1.15));
    const crest = Math.exp(-0.5 * (distance / (spread * 0.9)) ** 2);
    profile = Math.max(0.56 + 0.44 * wake, 0.48 + 0.52 * crest);
  }

  const shimmer = 1 + 0.022 * Math.sin(fromWordStart * 2.8 - index * 0.32);
  const envelope = Math.max(0, Math.min(1.05, carrier * profile * shimmer));
  const glowRiseSec = 0.14 + Math.min(0.32, Math.max(0.06, glyph.endTime - glyph.startTime) * 0.85);
  const glowRise = smoothstep01((nowSec - glyph.startTime + 0.14) / glowRiseSec);
  const glowWake = 0.48 + 0.52 * Math.exp(-passedTime / Math.max(0.35, tailSec * 1.05));
  const glowEntry = smoothstep01(frame.attack * profile / 0.64);
  return Math.min(1.12, glowEntry * glowRise * glowWake * frame.release * (0.85 + 0.25 * envelope));
}

/** Keep emission present at the end of the sung unit, then fade into the configured tail. */
export function sampleLongNoteGlowEnvelope(
  timing: LongNoteTiming,
  nowSec: number,
  releaseSec: number
): number {
  const { glowAttackProgress, glowFadeProgress, glowEndWeight } = LONG_NOTE_MOTION;
  if (nowSec >= timing.endTime) {
    return glowEndWeight * (1 - smootherstep01((nowSec - timing.endTime) / releaseSec));
  }
  const progress = (nowSec - timing.startTime) / (timing.endTime - timing.startTime);
  const attack = smootherstep01(progress / glowAttackProgress);
  const fade = smootherstep01((progress - glowFadeProgress) / (1 - glowFadeProgress));
  return attack * (1 - (1 - glowEndWeight) * fade);
}

export interface LensKnot {
  time: number;
  index: number;
  velocity: number;
}

/** A monotone cubic cursor through the times at which the sweep crosses each glyph center. */
export function buildLongNoteLensPath(timing: LongNoteTiming, centerTimes: readonly number[]): LensKnot[] {
  const buffer = LONG_NOTE_MOTION.lensBufferChars;
  const knots: LensKnot[] = [{ time: timing.startTime, index: -buffer, velocity: 0 }];
  const minStep = Math.min(0.012, (timing.endTime - timing.startTime) / (2 * (centerTimes.length + 1)));
  for (let index = 0; index < centerTimes.length; index++) {
    // Overlapping timed spans can put adjacent centers out of order.
    const earliest = knots[index].time + minStep;
    const latest = timing.endTime - minStep * (centerTimes.length - index);
    knots.push({ time: Math.max(earliest, Math.min(latest, centerTimes[index])), index, velocity: 0 });
  }
  knots.push({ time: timing.endTime, index: centerTimes.length - 1 + buffer, velocity: 0 });

  for (let i = 1; i < knots.length - 1; i++) {
    const prev = knots[i - 1];
    const here = knots[i];
    const next = knots[i + 1];
    const incoming = (here.index - prev.index) / (here.time - prev.time);
    const outgoing = (next.index - here.index) / (next.time - here.time);
    here.velocity = 2 * incoming * outgoing / (incoming + outgoing);
  }
  return knots;
}

function sampleLensCursor(knots: readonly LensKnot[], time: number): number {
  if (time <= knots[0].time) return knots[0].index;
  let i = 1;
  while (i < knots.length && time > knots[i].time) i++;
  if (i === knots.length) return knots[i - 1].index;
  const a = knots[i - 1];
  const b = knots[i];
  const dt = b.time - a.time;
  const u = (time - a.time) / dt;
  return a.index + (b.index - a.index) * u * u * (3 - 2 * u) +
    dt * u * (1 - u) * ((1 - u) * a.velocity - u * b.velocity);
}

export interface DampedLensCursor {
  near: number;
  middle: number;
  far: number;
}

export function sampleDampedLensCursor(knots: readonly LensKnot[], time: number, out: DampedLensCursor): void {
  // Three-point quadrature of the critically damped impulse s * exp(-s).
  // Compensate its mean delay (2 time constants) to stay aligned with the wipe.
  const tau = LONG_NOTE_MOTION.lensDampingSec;
  out.near = sampleLensCursor(knots, time + (2 - 0.935822) * tau);
  out.middle = sampleLensCursor(knots, time + (2 - 3.305407) * tau);
  out.far = sampleLensCursor(knots, time + (2 - 7.758770) * tau);
}

function blendDampedLens(near: number, middle: number, far: number): number {
  return 0.58868148 * near + 0.39121606 * middle + 0.02010246 * far;
}

export function sampleLongNoteLensWeight(index: number, cursor: DampedLensCursor, gaussianFalloff: number): number {
  const near = index - cursor.near;
  const middle = index - cursor.middle;
  const far = index - cursor.far;
  return blendDampedLens(
    Math.exp(-near * near * gaussianFalloff),
    Math.exp(-middle * middle * gaussianFalloff),
    Math.exp(-far * far * gaussianFalloff)
  );
}
