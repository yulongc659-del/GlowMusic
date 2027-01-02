import { ZERO_AUDIO_BANDS, type AudioSpectrumBands } from '../core/audioSpectrum';
import { beginStageMeasure, endStageMeasure, recordStageSample, stagePerformance } from '../core/stagePerformance';
import { StageGpuTimer } from './StageGpuTimer';
import {
  DEFAULT_ENGINE_CONFIG,
  LONG_NOTE_MOTION,
  MIN_ENGLISH_LONG_NOTE_DURATION_SEC,
  type EngineConfig,
} from '../core/config';
import { FALLBACK_PALETTE } from '../core/colorExtractor';
import { GLYPH_PERSPECTIVE_PX } from '../core/engine/glyphDepth';
import {
  describeLongNoteUnit,
  resolveLineLongNoteUnits,
  resolveSweepWordInfo,
  type LongNoteGlyph,
  type LongNoteUnit,
  type UnitDiagnostic,
} from '../core/engine/longNote';
import {
  APPLE_LYRIC_CONSTANTS,
  OrdinaryLiftSpring,
  createWordSpringTiming,
  createWordSpringTuning,
  sampleWordSpringGlow,
  sampleWordSpringGlyph,
  type WordSpringTiming,
} from '../core/engine/wordSpring';
import { appleLineChangeSpring, dofLevelFromBlurPt, type CascadeSpringScrollEngine, type InterludeScrollFocus, type LineSpringState } from '../core/engine/physics';
import type { ManualGlowGlyphs } from '../core/lyrics/manualGlow';
import type { ExtractedPalette, LyricLine, LyricSyllable, RGBColor } from '../core/lyrics/types';
import { getGlyphFont, GlyphAtlasGL, type GlyphMetric, type GlyphRequest } from './GlyphAtlasGL';

import fullVertSrc from './shaders/fullscreen.vert.glsl?raw';
import fluidFragSrc from './shaders/fluid.frag.glsl?raw';
import fluidCompositeFragSrc from './shaders/fluidComposite.frag.glsl?raw';
import glyphVertSrc from './shaders/glyph.vert.glsl?raw';
import glyphFragSrc from './shaders/glyph.frag.glsl?raw';
import downFragSrc from './shaders/kawaseDown.frag.glsl?raw';
import upFragSrc from './shaders/kawaseUp.frag.glsl?raw';
import glowBlurFragSrc from './shaders/glowGaussianBlur.frag.glsl?raw';
import bloomCompFragSrc from './shaders/bloomComposite.frag.glsl?raw';
import { buildLyricSweep, updateLyricSweep, type LyricSweep, type SweepSpan } from './lyricSweep';
import {
  BACKDROP_CROSSFADE_DURATION_SEC,
  BACKDROP_MODE_DURATION_SEC,
  BACKDROP_WARP_TIMING_SPEED,
  BACKDROP_WHITE_SCRIM_ALPHA,
  INTERLUDE_CLOSE_SEC,
  INTERLUDE_EXIT_LEAD_SEC,
  INTERLUDE_FOCUS_RELEASE_SEC,
  INTERLUDE_OPEN_SEC,
  INTERLUDE_THRESHOLD_SEC,
  LYRICS_ENTER_DELAY_SEC,
  LYRICS_ENTER_FADE_DURATION_SEC,
  LYRICS_ENTER_INITIAL_OFFSET_Y,
  LYRICS_ENTER_OFFSET_DURATION_SEC,
  LYRICS_EXIT_FADE_DURATION_SEC,
  backdropEnvironmentTargets,
  clamp01,
  evalCubicBezier,
  sampleInterludeDots,
  sampleLyricsLayerTransition,
  smoothstep01,
  type InterludeSegment,
} from './backdropInterludeMath';

interface LaidOutChar {
  char: string;
  han: boolean;
  /** X offset from the measured prefix plus any static tracking. */
  offsetX: number;
  advance: number;
  startTime: number;
  endTime: number;
  indexInSyllable: number;
  ordinaryLiftUnitIndex: number;
  longNote?: LaidOutNoteGlyph;
}

interface OrdinaryLiftUnit {
  startTime: number;
  spring: OrdinaryLiftSpring;
}

interface LaidOutNoteGlyph {
  startTime: number;
  timing: WordSpringTiming;
  index: number;
  stretchOffset: number;
  emphasisFactor: number;
}

interface LaidOutSyllable {
  syl: LyricSyllable;
  x: number;
  rowY: number;
  sweepOffsetX: number;
  /** Added to the original syllable's character index, including for wrapped fragments. */
  sweepGlyphOffset: number;
  width: number;
  spaceWidth: number;
  chars: LaidOutChar[];
}

interface MeasuredLyricSpan {
  syl: LyricSyllable;
  width: number;
  trailSpace: number;
  chars: LaidOutChar[];
}

interface LyricWrapGroup {
  englishWord: boolean;
  items: MeasuredLyricSpan[];
  isAtomicEffect?: boolean;
}

type EffectWrapTag = string | null;

interface LyricRow {
  items: (MeasuredLyricSpan & { leadTracking: number })[];
  totalWidth: number;
}

const ENGLISH_WRAP_WORD = /[\p{Script=Latin}\p{Decimal_Number}][\p{Script=Latin}\p{Decimal_Number}\p{Mark}]*(?:['’\u2010\u2011\u2013\uFF0D-][\p{Script=Latin}\p{Decimal_Number}][\p{Script=Latin}\p{Decimal_Number}\p{Mark}]*)*/gu;

function sliceMeasuredLyricSpan(span: MeasuredLyricSpan, start: number, end: number): MeasuredLyricSpan {
  if (start === 0 && end === span.chars.length) return span;
  const offset = span.chars[start].offsetX;
  return {
    syl: span.syl,
    width: (span.chars[end]?.offsetX ?? span.width) - offset,
    trailSpace: end === span.chars.length ? span.trailSpace : 0,
    chars: span.chars.slice(start, end).map((char) => ({ ...char, offsetX: char.offsetX - offset })),
  };
}

function groupLyricsForWrap(spans: readonly MeasuredLyricSpan[]): LyricWrapGroup[] {
  const text = spans.map(({ syl }) => syl.text + (syl.hasTrailingSpace ? ' ' : '')).join('');
  const words = Array.from(text.matchAll(ENGLISH_WRAP_WORD), (match) => ({
    start: match.index, end: match.index + match[0].length,
  }));
  if (!words.length) return spans.map((span) => ({ englishWord: false, items: [span] }));

  const groups: LyricWrapGroup[] = [];
  let offset = 0;
  let cursor = 0;
  let previousWord = -1;
  for (const span of spans) {
    let sliceStart = 0;
    let sliceWord = -1;
    const append = (end: number) => {
      if (end === sliceStart) return;
      const item = sliceMeasuredLyricSpan(span, sliceStart, end);
      const previous = groups.at(-1);
      if (sliceWord !== -1 && sliceWord === previousWord && previous) {
        previous.items.push(item);
      } else {
        groups.push({ englishWord: sliceWord !== -1, items: [item] });
      }
      previousWord = sliceWord;
    };
    span.chars.forEach((char, idx) => {
      while (cursor < words.length && offset >= words[cursor].end) cursor++;
      const word = cursor < words.length && offset >= words[cursor].start ? cursor : -1;
      if (word !== sliceWord) {
        append(idx);
        sliceStart = idx;
        sliceWord = word;
      }
      offset += char.char.length;
    });
    append(span.chars.length);
    if (span.syl.hasTrailingSpace) offset++;
  }
  return groups;
}

const CLOSING_PUNCTUATION = /^[,.;:!?%…，。；：！？、）】》」』”’]/u;

const MOBILE_ENGLISH_TRACKING_EM = 0.014;

function measureMobileEnglishWord(
  items: readonly MeasuredLyricSpan[],
  ctx: CanvasRenderingContext2D,
  fontSize: number
): void {
  const maxTightening = fontSize * 0.036;
  const minInkGap = fontSize * 0.026;
  const tracking = fontSize * MOBILE_ENGLISH_TRACKING_EM;
  let previous: { glyph: LaidOutChar; metrics: TextMetrics } | undefined;

  // Kerning follows the whole word, including across authored timing spans.
  for (const item of items) {
    for (const glyph of item.chars) {
      const metrics = ctx.measureText(glyph.char);
      glyph.advance = metrics.width;
      if (previous) {
        const naturalAdvance = ctx.measureText(previous.glyph.char + glyph.char).width - metrics.width;
        const naturalGap = naturalAdvance - previous.metrics.actualBoundingBoxRight - metrics.actualBoundingBoxLeft;
        const tightening = Math.min(maxTightening, Math.max(0, naturalGap - minInkGap));
        previous.glyph.advance = Math.max(1, naturalAdvance - tightening) + tracking;
      }
      previous = { glyph, metrics };
    }
  }

  for (const item of items) {
    let width = 0;
    for (const glyph of item.chars) {
      glyph.offsetX = width;
      width += glyph.advance;
    }
    item.width = width;
  }
}

function groupMobileWrapItems(
  groups: readonly LyricWrapGroup[],
  ctx: CanvasRenderingContext2D,
  fontSize: number
): LyricWrapGroup[] {
  const result: LyricWrapGroup[] = [];
  for (const group of groups) {
    if (group.englishWord) {
      measureMobileEnglishWord(group.items, ctx, fontSize);
      result.push({ ...group, items: [...group.items] });
      continue;
    }

    for (const span of group.items) {
      for (let index = 0; index < span.chars.length; index++) {
        const glyph = sliceMeasuredLyricSpan(span, index, index + 1);
        const char = glyph.chars[0].char;
        const previous = result.at(-1);
        const last = previous?.items.at(-1);
        if (/^\s$/u.test(char)) {
          if (last) last.trailSpace += glyph.width + glyph.trailSpace;
          continue;
        }
        if (previous && !last?.trailSpace && CLOSING_PUNCTUATION.test(char)) {
          previous.items.push(glyph);
        } else {
          result.push({ englishWord: false, items: [glyph] });
        }
      }
    }
  }
  return result;
}

function rowUnits(char: LaidOutChar): number {
  if (/[\p{Mark}\p{Cf}\s]/u.test(char.char)) return 0;
  return /[\p{Script=Latin}\p{ASCII}]/u.test(char.char) ? 0.5 : 1;
}

function countRowUnits(spans: readonly MeasuredLyricSpan[]): number {
  let units = 0;
  for (const span of spans) {
    for (const char of span.chars) units += rowUnits(char);
  }
  return units;
}

function measureGroupWidth(
  items: readonly MeasuredLyricSpan[],
  measureLeadTracking: (previous: MeasuredLyricSpan | undefined, next: MeasuredLyricSpan) => number
): number {
  if (!items.length) return 0;
  let width = items[0].width;
  for (let i = 1; i < items.length; i++) {
    width += items[i - 1].trailSpace + measureLeadTracking(items[i - 1], items[i]) + items[i].width;
  }
  return width;
}

function measureRowGroupsWidth(
  rowGroups: readonly LyricWrapGroup[],
  measureLeadTracking: (previous: MeasuredLyricSpan | undefined, next: MeasuredLyricSpan) => number
): number {
  let total = 0;
  let prevItem: MeasuredLyricSpan | undefined;
  for (const group of rowGroups) {
    for (const item of group.items) {
      if (prevItem) {
        total += prevItem.trailSpace + measureLeadTracking(prevItem, item);
      }
      total += item.width;
      prevItem = item;
    }
  }
  return total;
}

function getEffectTagForChar(
  syl: LyricSyllable,
  char: LaidOutChar,
  glyphsBySyllable: ReadonlyMap<string, (LongNoteGlyph | undefined)[]>,
  autoUnitIds: Map<LongNoteUnit, number>,
  manualGlyphs?: ManualGlowGlyphs
): EffectWrapTag {
  if (/^\s+$/u.test(char.char)) return null;
  const effect = glyphsBySyllable.get(syl.id)?.[char.indexInSyllable];
  if (effect) {
    let id = autoUnitIds.get(effect.unit);
    if (id === undefined) {
      id = autoUnitIds.size + 1;
      autoUnitIds.set(effect.unit, id);
    }
    return `auto:${id}`;
  }
  const marked = manualGlyphs?.get(syl);
  if (marked === true || marked?.has(char.indexInSyllable)) {
    return 'manual';
  }
  return null;
}

function applyEffectWrapGrouping(
  groups: readonly LyricWrapGroup[],
  maxWidth: number,
  glyphsBySyllable: ReadonlyMap<string, (LongNoteGlyph | undefined)[]>,
  manualGlyphs: ManualGlowGlyphs | undefined,
  measureLeadTracking: (previous: MeasuredLyricSpan | undefined, next: MeasuredLyricSpan) => number
): LyricWrapGroup[] {
  const autoUnitIds = new Map<LongNoteUnit, number>();
  const tagged: { group: LyricWrapGroup; tag: EffectWrapTag }[] = [];

  for (const group of groups) {
    if (group.englishWord) {
      let dominantTag: EffectWrapTag = null;
      let mixed = false;
      for (const item of group.items) {
        for (const ch of item.chars) {
          if (/^[\s\p{Punctuation}\p{Mark}\p{Format}]+$/u.test(ch.char)) continue;
          const t = getEffectTagForChar(item.syl, ch, glyphsBySyllable, autoUnitIds, manualGlyphs);
          if (dominantTag === null) dominantTag = t;
          else if (dominantTag !== t) {
            mixed = true;
            break;
          }
        }
        if (mixed) break;
      }
      tagged.push({ group, tag: mixed ? null : dominantTag });
      continue;
    }

    for (const span of group.items) {
      if (!span.chars.length) continue;
      let runStart = 0;
      let runTag = getEffectTagForChar(span.syl, span.chars[0], glyphsBySyllable, autoUnitIds, manualGlyphs);
      for (let idx = 1; idx < span.chars.length; idx++) {
        const ch = span.chars[idx];
        let t: EffectWrapTag;
        if (/^\s+$/u.test(ch.char)) {
          t = null;
        } else if (CLOSING_PUNCTUATION.test(ch.char)) {
          t = runTag;
        } else {
          t = getEffectTagForChar(span.syl, ch, glyphsBySyllable, autoUnitIds, manualGlyphs);
        }
        if (t !== runTag) {
          tagged.push({
            group: { englishWord: false, items: [sliceMeasuredLyricSpan(span, runStart, idx)] },
            tag: runTag,
          });
          runStart = idx;
          runTag = t;
        }
      }
      tagged.push({
        group: { englishWord: false, items: [sliceMeasuredLyricSpan(span, runStart, span.chars.length)] },
        tag: runTag,
      });
    }
  }

  const result: LyricWrapGroup[] = [];
  let i = 0;
  while (i < tagged.length) {
    const tag = tagged[i].tag;
    if (!tag) {
      result.push(tagged[i].group);
      i++;
      continue;
    }
    let j = i + 1;
    while (j < tagged.length && tagged[j].tag === tag) j++;

    let end = j;
    if (
      end < tagged.length &&
      tagged[end].tag === null &&
      (tagged[end - 1].group.items.at(-1)?.trailSpace ?? 0) === 0 &&
      tagged[end].group.items.length === 1 &&
      tagged[end].group.items[0].chars.every((ch) => CLOSING_PUNCTUATION.test(ch.char))
    ) {
      end++;
    }

    if (end - i >= 2) {
      const mergedItems: MeasuredLyricSpan[] = [];
      for (let k = i; k < end; k++) mergedItems.push(...tagged[k].group.items);
      if (measureGroupWidth(mergedItems, measureLeadTracking) <= maxWidth) {
        result.push({ englishWord: false, items: mergedItems, isAtomicEffect: true });
        i = end;
        continue;
      }
    }

    for (let k = i; k < j; k++) result.push(tagged[k].group);
    i = j;
  }
  return result;
}

function applyPushOutLineBreakStrategy(
  rowGroups: LyricWrapGroup[][],
  maxWidth: number,
  measureLeadTracking: (previous: MeasuredLyricSpan | undefined, next: MeasuredLyricSpan) => number
): void {
  if (rowGroups.length < 2) return;
  const prevIdx = rowGroups.length - 2;
  const lastIdx = rowGroups.length - 1;
  const prevRow = rowGroups[prevIdx];
  const lastRow = rowGroups[lastIdx];
  if (prevRow.length < 3 || !lastRow.length) return;

  let lastNonLatinVisible = 0;
  let lastLatinVisible = 0;
  for (const g of lastRow) {
    for (const item of g.items) {
      for (const ch of item.chars) {
        if (/^[\s\p{Punctuation}\p{Mark}\p{Format}]+$/u.test(ch.char)) continue;
        if (/[\p{Script=Latin}\p{ASCII}]/u.test(ch.char)) lastLatinVisible++;
        else lastNonLatinVisible++;
      }
    }
  }

  // Case 1: 中/日/韩孤字（末行仅 1 个非拉丁可见字）
  if (lastNonLatinVisible === 1 && lastLatinVisible === 0 && prevRow.length >= 4) {
    for (let split = prevRow.length - 1; split >= 2; split--) {
      if ((prevRow[split - 1].items.at(-1)?.trailSpace ?? 0) <= 0) continue;
      const candidatePrev = prevRow.slice(0, split);
      const candidateLast = [...prevRow.slice(split), ...lastRow];
      const candidateLastW = measureRowGroupsWidth(candidateLast, measureLeadTracking);
      const candidatePrevW = measureRowGroupsWidth(candidatePrev, measureLeadTracking);
      if (candidateLastW <= maxWidth && candidatePrevW >= maxWidth * 0.3) {
        rowGroups[prevIdx] = candidatePrev;
        rowGroups[lastIdx] = candidateLast;
        return;
      }
    }
    const split = prevRow.length - 1;
    const candidateLast = [prevRow[split], ...lastRow];
    if (measureRowGroupsWidth(candidateLast, measureLeadTracking) <= maxWidth) {
      rowGroups[prevIdx] = prevRow.slice(0, split);
      rowGroups[lastIdx] = candidateLast;
    }
    return;
  }

  // Case 2: 英文短孤词（末行仅 1 个短词且宽 < 30% 行宽）
  if (lastRow.length === 1 && lastRow[0].englishWord && lastLatinVisible > 0 && lastLatinVisible <= 6) {
    const lastW = measureRowGroupsWidth(lastRow, measureLeadTracking);
    if (lastW < maxWidth * 0.3) {
      const split = prevRow.length - 1;
      const candidatePrev = prevRow.slice(0, split);
      const candidateLast = [prevRow[split], ...lastRow];
      const candidateLastW = measureRowGroupsWidth(candidateLast, measureLeadTracking);
      const candidatePrevW = measureRowGroupsWidth(candidatePrev, measureLeadTracking);
      if (candidatePrev.length >= 2 && candidateLastW <= maxWidth && candidatePrevW >= maxWidth * 0.35) {
        rowGroups[prevIdx] = candidatePrev;
        rowGroups[lastIdx] = candidateLast;
      }
    }
  }
}

export function wrapLyricRows(
  groups: readonly LyricWrapGroup[],
  maxWidth: number,
  measureLeadTracking: (previous: MeasuredLyricSpan | undefined, next: MeasuredLyricSpan) => number,
  maxRowUnits = Infinity
): LyricRow[] {
  const rowGroups: LyricWrapGroup[][] = [];
  const limitCharacters = Number.isFinite(maxRowUnits);
  let currentGroups: LyricWrapGroup[] = [];
  let currentWidth = 0;
  let lastSpanInRow: MeasuredLyricSpan | undefined;
  let usedUnits = 0;

  for (const group of groups) {
    const { items } = group;
    if (!items.length) continue;
    const width = measureGroupWidth(items, measureLeadTracking);

    // Keep a word or atomic effect whole unless it cannot fit on an empty row.
    const groupUnits = limitCharacters ? countRowUnits(items) : 0;
    let parts: LyricWrapGroup[] = [group];
    if (!group.isAtomicEffect && (group.englishWord || limitCharacters) && (width > maxWidth || groupUnits > maxRowUnits)) {
      parts = [];
      for (const span of items) {
        let start = 0;
        while (start < span.chars.length) {
          let end = start + 1;
          let units = limitCharacters ? rowUnits(span.chars[start]) : 0;
          while (end < span.chars.length &&
                 (span.chars[end + 1]?.offsetX ?? span.width) - span.chars[start].offsetX <= maxWidth) {
            const nextUnits = limitCharacters ? rowUnits(span.chars[end]) : 0;
            if (units + nextUnits > maxRowUnits) break;
            units += nextUnits;
            end++;
          }
          parts.push({ englishWord: group.englishWord, items: [sliceMeasuredLyricSpan(span, start, end)] });
          start = end;
        }
      }
    }

    for (const part of parts) {
      const firstItem = part.items[0];
      if (!firstItem) continue;
      const partWidth = measureGroupWidth(part.items, measureLeadTracking);
      const lead = measureLeadTracking(lastSpanInRow, firstItem);
      const partUnits = limitCharacters ? countRowUnits(part.items) : 0;
      const spaceUnits = limitCharacters && lastSpanInRow?.trailSpace &&
        (part.englishWord || rowUnits(lastSpanInRow.chars[lastSpanInRow.chars.length - 1]) === 0.5) ? 0.5 : 0;
      if (currentGroups.length > 0 &&
          (currentWidth + lead + partWidth > maxWidth || usedUnits + spaceUnits + partUnits > maxRowUnits)) {
        rowGroups.push(currentGroups);
        currentGroups = [];
        currentWidth = 0;
        lastSpanInRow = undefined;
        usedUnits = 0;
      }
      usedUnits += partUnits + (currentGroups.length ? spaceUnits : 0);
      currentGroups.push(part);
      for (const item of part.items) {
        const lt = measureLeadTracking(lastSpanInRow, item);
        currentWidth += lt + item.width + item.trailSpace;
        lastSpanInRow = item;
      }
    }
  }

  if (currentGroups.length > 0) {
    rowGroups.push(currentGroups);
  }

  applyPushOutLineBreakStrategy(rowGroups, maxWidth, measureLeadTracking);

  const rows: LyricRow[] = [];
  for (const rg of rowGroups) {
    const row: LyricRow = { items: [], totalWidth: 0 };
    for (const group of rg) {
      for (const item of group.items) {
        const leadTracking = measureLeadTracking(row.items.at(-1), item);
        row.items.push({ ...item, leadTracking });
        row.totalWidth += leadTracking + item.width + item.trailSpace;
      }
    }
    const last = row.items.at(-1);
    if (last) {
      row.totalWidth -= last.trailSpace;
      last.trailSpace = 0;
      rows.push(row);
    }
  }
  return rows;
}

export { applyEffectWrapGrouping };

interface LaidOutTransChar {
  char: string;
  x: number;
  y: number;
}

interface LaidOutLine {
  line: LyricLine;
  fontSize: number;
  fontWeight: number;
  lineHeight: number;
  isBacking: boolean;
  isRightAligned: boolean;
  docY: number;
  height: number;
  vocalStartSec: number;
  vocalEndSec: number;
  syllables: LaidOutSyllable[];
  sweep: LyricSweep;
  ordinaryLiftUnits: OrdinaryLiftUnit[];
  hasActiveOrdinaryLift: boolean;
  longNoteLiftReturnSpring: OrdinaryLiftSpring;
  wasLineSelectedForLift: boolean;
  transFontSize: number;
  transChars: LaidOutTransChar[];
  unitList: LongNoteUnit[];
}

/**
 * 1:1 对齐 iOS MetalLyricRenderer.layoutLongNotes：
 * 为每个自动长音或手动标注词块构建 Apple WordSpringTiming 与居中外扩 stretchOffset
 */
function layoutLongNotes(
  syllables: LaidOutSyllable[],
  glyphsBySyllable: Map<string, LongNoteGlyph[]>,
  manualGlyphs?: ManualGlowGlyphs
): void {
  interface Entry {
    english: boolean;
    emphasisFactor: number;
    unitStartTime?: number;
    unitEndTime?: number;
    glyphs: Array<{ char: LaidOutChar; x: number; rowY: number }>;
  }

  const automaticUnits = new Map<LongNoteUnit, Entry>();
  const entries: Entry[] = [];
  let manualEntry: Entry | undefined;

  for (const syllable of syllables) {
    const glyphs = glyphsBySyllable.get(syllable.syl.id);
    const marked = manualGlyphs?.get(syllable.syl);
    for (const ch of syllable.chars) {
      ch.longNote = undefined;
      const effect = glyphs?.[ch.indexInSyllable];
      let entry: Entry;

      if (effect) {
        manualEntry = undefined;
        let existing = automaticUnits.get(effect.unit);
        if (!existing) {
          existing = {
            english: effect.unit.lang === 'en',
            emphasisFactor: effect.unit.emphasisFactor,
            unitStartTime: effect.unit.startTime,
            unitEndTime: effect.unit.endTime,
            glyphs: [],
          };
          automaticUnits.set(effect.unit, existing);
          entries.push(existing);
        }
        entry = existing;
      } else if ((marked === true || marked?.has(ch.indexInSyllable)) && !/\s/u.test(ch.char)) {
        const english =
          !ch.han &&
          (syllable.syl.lang === 'en' || /[\p{Script=Latin}\p{Decimal_Number}]/u.test(ch.char));
        if (!manualEntry || manualEntry.english !== english) {
          manualEntry = { english, emphasisFactor: 1.0, glyphs: [] };
          entries.push(manualEntry);
        }
        entry = manualEntry;
      } else {
        manualEntry = undefined;
        continue;
      }

      entry.glyphs.push({ char: ch, x: syllable.x + ch.offsetX, rowY: syllable.rowY });
    }
    if (syllable.spaceWidth > 0) manualEntry = undefined;
  }

  for (const entry of entries) {
    let glyphStart = Infinity;
    let glyphEnd = -Infinity;
    const rowBounds = new Map<number, { left: number; right: number }>();
    for (const g of entry.glyphs) {
      glyphStart = Math.min(glyphStart, g.char.startTime);
      glyphEnd = Math.max(glyphEnd, g.char.endTime);
      const right = g.x + g.char.advance;
      const existing = rowBounds.get(g.rowY);
      if (existing) {
        existing.left = Math.min(existing.left, g.x);
        existing.right = Math.max(existing.right, right);
      } else {
        rowBounds.set(g.rowY, { left: g.x, right });
      }
    }

    const start = entry.unitStartTime ?? glyphStart;
    const end = entry.unitEndTime ?? glyphEnd;
    const duration = end - start;
    if (!Number.isFinite(duration) || duration <= 0) continue;
    const timing = createWordSpringTiming(duration, entry.glyphs.length);
    for (let index = 0; index < entry.glyphs.length; index++) {
      const glyph = entry.glyphs[index];
      const bounds = rowBounds.get(glyph.rowY);
      if (!bounds) continue;
      const relativeCenter = glyph.x + glyph.char.advance * 0.5 - (bounds.left + bounds.right) * 0.5;
      glyph.char.longNote = {
        startTime: start,
        timing,
        index,
        stretchOffset: relativeCenter * 0.5,
        emphasisFactor: entry.emphasisFactor,
      };
    }
  }
}

function needsHanTracking(left: LaidOutChar | undefined, rightChar: string, rightHan: boolean): boolean {
  if (!left) return false;
  return left.han ? /[\p{Letter}\p{Number}]/u.test(rightChar) :
    rightHan && /[\p{Letter}\p{Number}]/u.test(left.char);
}

function measureEnglishPairTracking(
  ctx: CanvasRenderingContext2D,
  left: string,
  right: string,
  advance: number,
  limit: number
): number {
  const a = ctx.measureText(left);
  const b = ctx.measureText(right);
  const naturalGap = advance - a.actualBoundingBoxRight - b.actualBoundingBoxLeft;
  const inkWidth = a.actualBoundingBoxLeft + a.actualBoundingBoxRight +
    b.actualBoundingBoxLeft + b.actualBoundingBoxRight;
  const preferredGap = inkWidth * LONG_NOTE_MOTION.englishLongNoteGapPerInkWidth;
  return Math.min(limit, Math.max(0, preferredGap - naturalGap));
}

function longNoteLayoutSignature(config: EngineConfig): string {
  const { zhTriggerMode, zhBaseDurationSec, zhStepDurationSec, enWordDurationSec } = config;
  return [
    zhTriggerMode, zhBaseDurationSec.toFixed(3), zhStepDurationSec.toFixed(3), enWordDurationSec.toFixed(3),
  ].join('|');
}

type Interlude = InterludeSegment;

interface PlaybackLyricLayout {
  lineYs: number[];
  interlude?: Interlude;
  focus?: InterludeScrollFocus;
}

interface MipTarget {
  fbo: WebGLFramebuffer;
  tex: WebGLTexture;
  width: number;
  height: number;
}

export interface RenderTelemetry {
  fps: number;
  activeLineIndex: number;
  activeBloomCount: number;
  bloomSkipped: boolean;
  isBrowsing: boolean;
  diagnostics: UnitDiagnostic[];
}

export interface LyricStageLayout {
  /** Horizontal start X of the lyric column in CSS px (default: 0) */
  contentLeftPx: number;
  /** Width of the lyric column in CSS px (default: full canvas cssWidth) */
  contentWidthPx: number;
  /** Optional normalized vertical fade mask overrides [0..1] */
  edgeTopStart?: number;
  edgeTopSolid?: number;
  edgeBotSolid?: number;
  edgeBotEnd?: number;
  /** Whether to render translation subtitles (default: true) */
  showTranslation?: boolean;
  /** Use the iOS stage's typography and line wrapping. */
  mobileTypography?: boolean;
  /** Widescreen dual-pane typography: larger airy font sizes & generous line gaps */
  widescreen?: boolean;
}

const FLOATS_PER_INSTANCE = 19; // aRect(4) + aUvRect(4) + aAnim(4) + aSweep(4) + aPerspective(3)
const MAX_INSTANCES = 4096;
const DOF_PX_PER_LEVEL = 2.0;
const MIN_EDGE_FADE_SPAN = 0.0001;
const VOCAL_FOCUS_LEAD_SEC = 0.12;
const BACKDROP_KAWASE_DOWN_OFFSETS = [2.0, 2.6, 3.2, 3.8] as const;
const BACKDROP_KAWASE_UP_OFFSETS = [3.2, 2.6, 2.0, 1.4] as const;

function edgeMaskPosition(override: number | undefined, fallback: number): number {
  return override === undefined || Number.isNaN(override) ? fallback : clamp01(override);
}

function compileProgram(gl: WebGL2RenderingContext, vsSrc: string, fsSrc: string): WebGLProgram {
  const compile = (type: number, src: string) => {
    const sh = gl.createShader(type)!;
    gl.shaderSource(sh, src);
    gl.compileShader(sh);
    if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
      const log = gl.getShaderInfoLog(sh);
      gl.deleteShader(sh);
      throw new Error(`LyricEngineGL shader error: ${log}`);
    }
    return sh;
  };
  const vs = compile(gl.VERTEX_SHADER, vsSrc);
  const fs = compile(gl.FRAGMENT_SHADER, fsSrc);
  const prog = gl.createProgram()!;
  gl.attachShader(prog, vs);
  gl.attachShader(prog, fs);
  gl.linkProgram(prog);
  gl.deleteShader(vs);
  gl.deleteShader(fs);
  if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
    throw new Error(`LyricEngineGL link error: ${gl.getProgramInfoLog(prog)}`);
  }
  return prog;
}

function createFluidTarget(
  gl: WebGL2RenderingContext,
  width: number,
  height: number,
  preferFloat: boolean
): MipTarget & { isFloat: boolean } {
  const tex = gl.createTexture()!;
  gl.bindTexture(gl.TEXTURE_2D, tex);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
  const fbo = gl.createFramebuffer()!;
  gl.bindFramebuffer(gl.FRAMEBUFFER, fbo);
  let isFloat = false;
  if (preferFloat) {
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA16F, width, height, 0, gl.RGBA, gl.HALF_FLOAT, null);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0);
    isFloat = gl.checkFramebufferStatus(gl.FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE;
  }
  if (!isFloat) {
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, width, height, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0);
  }
  gl.bindFramebuffer(gl.FRAMEBUFFER, null);
  return { fbo, tex, width, height, isFloat };
}

function createR8Target(gl: WebGL2RenderingContext, width: number, height: number): MipTarget {
  const tex = gl.createTexture()!;
  gl.bindTexture(gl.TEXTURE_2D, tex);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.R8, width, height, 0, gl.RED, gl.UNSIGNED_BYTE, null);
  const fbo = gl.createFramebuffer()!;
  gl.bindFramebuffer(gl.FRAMEBUFFER, fbo);
  gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0);
  if (gl.checkFramebufferStatus(gl.FRAMEBUFFER) !== gl.FRAMEBUFFER_COMPLETE) {
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, width, height, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0);
  }
  gl.bindFramebuffer(gl.FRAMEBUFFER, null);
  return { fbo, tex, width, height };
}

const MOBILE_FLUID_INTERVAL = 1 / 30;
const BLOOM_EMISSIVE_SCALE = 1.0;

/**
 * Unified Single-Canvas WebGL2 Renderer (1:1 synchronized with iOS GlowMusic v3.0):
 *  - Real Album Artwork 4-Layer Rotating + 4-Level Kawase Silk Blur + Pinch Swirl & Adaptive Scrim Backdrop
 *  - Instanced R8 GPU Glyph Atlas + Full-Resolution Separable Gaussian 3-Level DOF Blur
 *  - Apple 5pt Separable 15-Tap Gaussian Silhouette Contour Glow -> Additive Composite.
 */
export class LyricEngineGL {
  private gl: WebGL2RenderingContext;
  private readonly mobileGpu: boolean;
  private atlas: GlyphAtlasGL;
  private measureCtx: CanvasRenderingContext2D;

  // Programs
  private fluidProg: WebGLProgram;
  private fluidCompositeProg: WebGLProgram;
  private glyphProg: WebGLProgram;
  private downProg: WebGLProgram;
  private upProg: WebGLProgram;
  private glowBlurProg: WebGLProgram;
  private bloomCompProg: WebGLProgram;

  // VAOs / VBOs
  private fullscreenVao: WebGLVertexArrayObject;
  private glyphVao: WebGLVertexArrayObject;
  private quadVbo: WebGLBuffer;
  private instanceVbo: WebGLBuffer;

  // Pre-allocated dynamic CPU instance arrays (zero GC pressure per frame)
  private mainInstances = new Float32Array(MAX_INSTANCES * FLOATS_PER_INSTANCE);
  private emissiveInstances = new Float32Array(MAX_INSTANCES * FLOATS_PER_INSTANCE);

  // Uniforms: Fluid Rotation Pass
  private uFluidSourceArt: WebGLUniformLocation | null;
  private uFluidDestArt: WebGLUniformLocation | null;
  private uFluidTime: WebGLUniformLocation | null;
  private uFluidRes: WebGLUniformLocation | null;
  private uFluidFallbackColors: WebGLUniformLocation | null;
  private uFluidTransitionMix: WebGLUniformLocation | null;
  private uFluidScrim: WebGLUniformLocation | null;
  private uFluidSaturation: WebGLUniformLocation | null;
  private uFluidHasArtwork: WebGLUniformLocation | null;
  private uFluidAudioBands: WebGLUniformLocation | null;

  // Uniforms: Fluid Composite / Pinch / Color Grading Pass
  private uFluidBackground: WebGLUniformLocation | null;
  private uFluidCompRes: WebGLUniformLocation | null;
  private uFluidCompTime: WebGLUniformLocation | null;
  private uFluidCompContrast: WebGLUniformLocation | null;
  private uFluidCompLyricsMode: WebGLUniformLocation | null;
  private uFluidCompWhiteScrim: WebGLUniformLocation | null;
  private uFluidCompWarpMix: WebGLUniformLocation | null;

  // Uniforms: Glyph
  private uGlyphViewport: WebGLUniformLocation | null;
  private uGlyphAtlas0: WebGLUniformLocation | null;
  private uGlyphAtlas1: WebGLUniformLocation | null;
  private uGlyphAtlas2: WebGLUniformLocation | null;
  private uGlyphAtlas3: WebGLUniformLocation | null;
  private uGlyphEdgeMask: WebGLUniformLocation | null;

  // Uniforms: Kawase (Backdrop Blur), Glow Gaussian Blur & Bloom Composite
  private uDownTex: WebGLUniformLocation | null;
  private uDownHalfPixel: WebGLUniformLocation | null;
  private uDownOffset: WebGLUniformLocation | null;

  private uUpTex: WebGLUniformLocation | null;
  private uUpHalfPixel: WebGLUniformLocation | null;
  private uUpOffset: WebGLUniformLocation | null;

  private uGlowBlurTex: WebGLUniformLocation | null;
  private uGlowBlurStepUv: WebGLUniformLocation | null;

  private uCompGlowTex: WebGLUniformLocation | null;
  private uCompIntensity: WebGLUniformLocation | null;
  private uCompHighlight: WebGLUniformLocation | null;
  private uCompTintMix: WebGLUniformLocation | null;
  private uCompEdgeMask: WebGLUniformLocation | null;

  // Backdrop FBOs & real album artwork crossfade textures
  private gpuTimer?: StageGpuTimer;
  private lastMemorySampleSec = -Infinity;
  private lastMeasuredFrameSec?: number;
  private sourceArtBytes = 0;
  private destArtBytes = 0;
  private fluidTarget: (MipTarget & { isFloat: boolean }) | null = null;
  private fluidBlurPyr: Array<MipTarget & { isFloat: boolean }> = [];
  private supportsFloatFluid = false;
  private fluidDirty = true;
  private lastFluidTime = -Infinity;
  private lastFluidMix = -1;
  private lastFluidBass = 0;
  private lastFluidMid = 0;
  private lastFluidHi = 0;
  private lastFluidBlurRadius = NaN;
  private lastFluidLyricsMode = -1;
  private lastFluidLandscape = false;
  private lastFluidScrim = NaN;
  private lastFluidSaturation = NaN;
  private lastFluidContrast = NaN;
  private backdropTimeSec = 0;
  private currentBackdropBlurRadius = 160.0;
  private hasInitializedBackdropBlur = false;
  private lyricsLayerAlpha = 1.0;
  private lyricsLayerOffsetY = 0.0;
  private targetLyricsLayerVisible = true;
  private lyricsTransitionInitialized = false;
  private lyricsTransitionElapsed = 1.0;
  private lyricsTransitionStartAlpha = 1.0;
  private lyricsTransitionStartOffsetY = 0.0;
  private backdropLyricsMode = 1.0;
  private backdropLyricsModeElapsed = BACKDROP_MODE_DURATION_SEC;
  private backdropLyricsModeStart = 1.0;

  private fallbackArtTex: WebGLTexture;
  private sourceArtTex: WebGLTexture | null = null;
  private destArtTex: WebGLTexture | null = null;
  private artworkTransitionMix = 1.0;
  private hasArtworkTexture = false;
  private lastArtworkUrl = '';
  private artworkLoadSeq = 0;

  // Interactive tap press-feedback pill (matches iOS v3.0+ Metal flags == 3)
  private pressedLineIndex = -1;
  private pressAnimLineIndex = -1;
  private pressProgress = 0;

  // Apple 5pt silhouette contour glow targets (R8 separable Gaussian)
  private emissiveTarget: MipTarget | null = null;
  private glowBlurTempTarget: MipTarget | null = null;
  private glowBlurTarget: MipTarget | null = null;

  // Palette smooth transition state (fallback backdrop & optional highlight tint)
  private currentColors: RGBColor[] = FALLBACK_PALETTE.colors.map((c) => [...c]);
  private targetColors: RGBColor[] = FALLBACK_PALETTE.colors.map((c) => [...c]);
  private currentHighlight: RGBColor = [...FALLBACK_PALETTE.highlightColor];
  private targetHighlight: RGBColor = [...FALLBACK_PALETTE.highlightColor];
  private fallbackColorUniformBuf = new Float32Array(12);

  // Viewport & Layout state
  private cssWidth = 402;
  private cssHeight = 874;
  private dpr = 2;
  private fbWidth = 804;
  private fbHeight = 1748;
  private stageLayout: LyricStageLayout | null = null;
  private contentLeftPx = 0;
  private contentWidthPx = this.cssWidth;

  private get paddingX(): number {
    if (this.stageLayout?.mobileTypography) return Math.min(32, this.contentWidthPx * 0.08);
    return Math.min(Math.max(22, this.contentWidthPx * 0.072), this.contentWidthPx * 0.25);
  }

  private lines: LyricLine[] = [];
  private laidOut: LaidOutLine[] = [];
  private wordSyncedTrack = false;
  private interludes: Interlude[] = [];
  private lineDocYs: number[] = [];
  private readonly interludeLineYs: number[] = [];
  private readonly interludeFocus: InterludeScrollFocus = { docY: 0, nextLineIndex: 0, weight: 0, gapPx: 0 };
  private readonly playbackLayout: PlaybackLyricLayout = { lineYs: [] };
  private layoutTimeSec = NaN;
  private totalContentHeight = 0;

  private cachedLongNoteSig = '';
  private cachedManualGlowGlyphs?: ManualGlowGlyphs;

  constructor(canvas: HTMLCanvasElement) {
    this.mobileGpu = canvas.hasAttribute('data-ios-lyric-stage') ||
      /Android|iPhone|iPad|iPod/i.test(navigator.userAgent) ||
      (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
    const gl = canvas.getContext('webgl2', {
      alpha: false,
      antialias: false,
      depth: false,
      stencil: false,
      powerPreference: this.mobileGpu ? 'default' : 'high-performance',
    });
    if (!gl) throw new Error('WebGL2 context unavailable');
    this.gl = gl;
    this.supportsFloatFluid = Boolean(
      gl.getExtension('EXT_color_buffer_float') || gl.getExtension('EXT_color_buffer_half_float')
    );

    const scratch = document.createElement('canvas');
    scratch.width = 16;
    scratch.height = 16;
    this.measureCtx = scratch.getContext('2d', { willReadFrequently: true })!;

    this.atlas = new GlyphAtlasGL(gl);

    this.fluidProg = compileProgram(gl, fullVertSrc, fluidFragSrc);
    this.fluidCompositeProg = compileProgram(gl, fullVertSrc, fluidCompositeFragSrc);
    this.glyphProg = compileProgram(gl, glyphVertSrc, glyphFragSrc);
    this.downProg = compileProgram(gl, fullVertSrc, downFragSrc);
    this.upProg = compileProgram(gl, fullVertSrc, upFragSrc);
    this.glowBlurProg = compileProgram(gl, fullVertSrc, glowBlurFragSrc);
    this.bloomCompProg = compileProgram(gl, fullVertSrc, bloomCompFragSrc);

    this.fallbackArtTex = gl.createTexture()!;
    gl.bindTexture(gl.TEXTURE_2D, this.fallbackArtTex);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.texImage2D(
      gl.TEXTURE_2D, 0, gl.RGBA8, 2, 2, 0, gl.RGBA, gl.UNSIGNED_BYTE,
      new Uint8Array([24, 30, 48, 255, 32, 42, 66, 255, 18, 22, 38, 255, 28, 26, 52, 255])
    );

    this.fullscreenVao = gl.createVertexArray()!;
    this.glyphVao = gl.createVertexArray()!;

    // Static unit quad (2 triangles)
    const quadVerts = new Float32Array([0, 0, 1, 0, 0, 1, 1, 0, 1, 1, 0, 1]);
    this.quadVbo = gl.createBuffer()!;
    this.instanceVbo = gl.createBuffer()!;

    gl.bindVertexArray(this.glyphVao);

    gl.bindBuffer(gl.ARRAY_BUFFER, this.quadVbo);
    gl.bufferData(gl.ARRAY_BUFFER, quadVerts, gl.STATIC_DRAW);
    gl.enableVertexAttribArray(0);
    gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);

    gl.bindBuffer(gl.ARRAY_BUFFER, this.instanceVbo);
    gl.bufferData(gl.ARRAY_BUFFER, MAX_INSTANCES * FLOATS_PER_INSTANCE * 4, gl.DYNAMIC_DRAW);

    const stride = FLOATS_PER_INSTANCE * 4;
    for (let loc = 1; loc <= 4; loc++) {
      gl.enableVertexAttribArray(loc);
      gl.vertexAttribPointer(loc, 4, gl.FLOAT, false, stride, (loc - 1) * 16);
      gl.vertexAttribDivisor(loc, 1);
    }
    gl.enableVertexAttribArray(5);
    gl.vertexAttribPointer(5, 3, gl.FLOAT, false, stride, 16 * 4);
    gl.vertexAttribDivisor(5, 1);

    gl.bindVertexArray(null);

    // Cache uniform locations
    this.uFluidSourceArt = gl.getUniformLocation(this.fluidProg, 'uSourceArt');
    this.uFluidDestArt = gl.getUniformLocation(this.fluidProg, 'uDestArt');
    this.uFluidTime = gl.getUniformLocation(this.fluidProg, 'uTime');
    this.uFluidRes = gl.getUniformLocation(this.fluidProg, 'uResolution');
    this.uFluidFallbackColors = gl.getUniformLocation(this.fluidProg, 'uFallbackColors[0]');
    this.uFluidTransitionMix = gl.getUniformLocation(this.fluidProg, 'uTransitionMix');
    this.uFluidScrim = gl.getUniformLocation(this.fluidProg, 'uScrimStrength');
    this.uFluidSaturation = gl.getUniformLocation(this.fluidProg, 'uBgSaturation');
    this.uFluidHasArtwork = gl.getUniformLocation(this.fluidProg, 'uHasArtwork');
    this.uFluidAudioBands = gl.getUniformLocation(this.fluidProg, 'uAudioBands');

    this.uFluidBackground = gl.getUniformLocation(this.fluidCompositeProg, 'uBackground');
    this.uFluidCompRes = gl.getUniformLocation(this.fluidCompositeProg, 'uResolution');
    this.uFluidCompTime = gl.getUniformLocation(this.fluidCompositeProg, 'uTime');
    this.uFluidCompContrast = gl.getUniformLocation(this.fluidCompositeProg, 'uBgContrast');
    this.uFluidCompLyricsMode = gl.getUniformLocation(this.fluidCompositeProg, 'uLyricsMode');
    this.uFluidCompWhiteScrim = gl.getUniformLocation(this.fluidCompositeProg, 'uWhiteScrimAlpha');
    this.uFluidCompWarpMix = gl.getUniformLocation(this.fluidCompositeProg, 'uWarpMix');

    gl.useProgram(this.glyphProg);
    gl.uniform1f(gl.getUniformLocation(this.glyphProg, 'uPerspectiveDistance'), GLYPH_PERSPECTIVE_PX);
    this.uGlyphViewport = gl.getUniformLocation(this.glyphProg, 'uViewport');
    this.uGlyphAtlas0 = gl.getUniformLocation(this.glyphProg, 'uAtlas0');
    this.uGlyphAtlas1 = gl.getUniformLocation(this.glyphProg, 'uAtlas1');
    this.uGlyphAtlas2 = gl.getUniformLocation(this.glyphProg, 'uAtlas2');
    this.uGlyphAtlas3 = gl.getUniformLocation(this.glyphProg, 'uAtlas3');
    this.uGlyphEdgeMask = gl.getUniformLocation(this.glyphProg, 'uEdgeMask');

    this.uDownTex = gl.getUniformLocation(this.downProg, 'uTexture');
    this.uDownHalfPixel = gl.getUniformLocation(this.downProg, 'uHalfPixel');
    this.uDownOffset = gl.getUniformLocation(this.downProg, 'uOffset');

    this.uUpTex = gl.getUniformLocation(this.upProg, 'uTexture');
    this.uUpHalfPixel = gl.getUniformLocation(this.upProg, 'uHalfPixel');
    this.uUpOffset = gl.getUniformLocation(this.upProg, 'uOffset');

    this.uGlowBlurTex = gl.getUniformLocation(this.glowBlurProg, 'uTexture');
    this.uGlowBlurStepUv = gl.getUniformLocation(this.glowBlurProg, 'uStepUv');

    this.uCompGlowTex = gl.getUniformLocation(this.bloomCompProg, 'uGlowTex');
    this.uCompIntensity = gl.getUniformLocation(this.bloomCompProg, 'uIntensity');
    this.uCompHighlight = gl.getUniformLocation(this.bloomCompProg, 'uHighlightColor');
    this.uCompTintMix = gl.getUniformLocation(this.bloomCompProg, 'uTintMix');
    this.uCompEdgeMask = gl.getUniformLocation(this.bloomCompProg, 'uEdgeMask');
  }

  public setPalette(palette: ExtractedPalette, immediate = false): void {
    this.fluidDirty = true;
    this.targetColors = palette.colors.map((c) => [...c]);
    this.targetHighlight = [...palette.highlightColor];
    if (immediate) {
      this.currentColors = palette.colors.map((c) => [...c]);
      this.currentHighlight = [...palette.highlightColor];
    }
  }

  /**
   * Uploads real album cover artwork to GPU texture for the Apple Music 4-layer rotating backdrop
   * with smooth 0.72s crossfade on track changes.
   */
  public setArtworkImage(
    img: HTMLImageElement | HTMLCanvasElement | ImageBitmap | null,
    immediate = false
  ): void {
    const gl = this.gl;
    if (!img) {
      if (this.hasArtworkTexture) {
        this.hasArtworkTexture = false;
        this.artworkTransitionMix = 1.0;
        this.lastArtworkUrl = '';
        this.fluidDirty = true;
      }
      return;
    }

    const side = 128;
    const off = document.createElement('canvas');
    off.width = side;
    off.height = side;
    const ctx = off.getContext('2d');
    if (!ctx) return;
    try {
      ctx.drawImage(img, 0, 0, side, side);
    } catch {
      off.width = 0;
      off.height = 0;
      return;
    }

    const newTex = gl.createTexture()!;
    gl.bindTexture(gl.TEXTURE_2D, newTex);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, true);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
    try {
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE, off);
    } catch {
      gl.deleteTexture(newTex);
      off.width = 0;
      off.height = 0;
      return;
    } finally {
      gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
      off.width = 0;
      off.height = 0;
    }

    if (immediate || !this.hasArtworkTexture || !this.destArtTex) {
      if (this.sourceArtTex && this.sourceArtTex !== this.destArtTex) gl.deleteTexture(this.sourceArtTex);
      if (this.destArtTex) gl.deleteTexture(this.destArtTex);
      this.sourceArtTex = newTex;
      this.destArtTex = newTex;
      this.sourceArtBytes = 0;
      this.destArtBytes = side * side * 4;
      this.artworkTransitionMix = 1.0;
    } else {
      if (this.sourceArtTex && this.sourceArtTex !== this.destArtTex) gl.deleteTexture(this.sourceArtTex);
      this.sourceArtTex = this.destArtTex;
      this.destArtTex = newTex;
      this.sourceArtBytes = this.destArtBytes;
      this.destArtBytes = side * side * 4;
      this.artworkTransitionMix = 0.0;
    }
    this.hasArtworkTexture = true;
    this.fluidDirty = true;
  }

  public setArtworkUrl(imageUrl: string | null | undefined, immediate = false): void {
    const trimmed = (imageUrl || '').trim();
    if (!trimmed) {
      this.artworkLoadSeq += 1;
      this.lastArtworkUrl = '';
      this.setArtworkImage(null, immediate);
      return;
    }
    if (trimmed === this.lastArtworkUrl && this.hasArtworkTexture) return;
    const seq = ++this.artworkLoadSeq;
    const el = new Image();
    el.crossOrigin = 'anonymous';
    el.onload = () => {
      if (seq !== this.artworkLoadSeq) return;
      this.lastArtworkUrl = trimmed;
      this.setArtworkImage(el, immediate);
    };
    el.onerror = () => {
      // Keep previous cover or graceful palette fallback on transient network errors
    };
    el.src = trimmed;
  }

  public setPressedLine(index: number): void {
    const valid = index >= 0 && index < this.laidOut.length ? index : -1;
    this.pressedLineIndex = valid;
    if (valid >= 0) {
      if (this.pressAnimLineIndex !== valid) {
        this.pressProgress = 0;
      }
      this.pressAnimLineIndex = valid;
    }
  }

  public rebuildAtlasForFonts(config: EngineConfig): void {
    this.atlas.invalidate();
    if (this.lines.length > 0) {
      this.relayout(config);
    }
  }

  public getLineDocYs(): number[] {
    return this.lineDocYs;
  }

  public getTotalContentHeight(): number {
    return this.totalContentHeight;
  }

  public getPlaybackLayout(nowSec: number): PlaybackLyricLayout {
    const layout = this.playbackLayout;
    if (nowSec === this.layoutTimeSec) return layout;
    this.layoutTimeSec = nowSec;
    layout.lineYs = this.lineDocYs;
    layout.focus = undefined;

    const interlude = this.interludes.find(({ showStart, showEnd }) => nowSec >= showStart && nowSec < showEnd);
    layout.interlude = interlude;
    if (!interlude) return layout;

    const { previousLineIndex, nextLineIndex, showStart, showEnd } = interlude;
    const elapsed = nowSec - showStart;
    const remaining = showEnd - nowSec;
    const widescreen = this.stageLayout?.widescreen ?? false;
    const hasPreviousLine = previousLineIndex >= 0;
    const gapPx = hasPreviousLine
      ? (widescreen ? 46 : 40) * smoothstep01(elapsed / INTERLUDE_OPEN_SEC) * smoothstep01(remaining / INTERLUDE_CLOSE_SEC)
      : 0;
    if (gapPx > 0) {
      for (let i = 0; i < this.lineDocYs.length; i++) {
        this.interludeLineYs[i] = this.lineDocYs[i] + (i >= nextLineIndex ? gapPx : 0);
      }
      layout.lineYs = this.interludeLineYs;
    }

    const nextY = layout.lineYs[nextLineIndex];
    const previous = this.laidOut[previousLineIndex];
    const dotY = previous ? (previous.docY + previous.height + nextY) * 0.5 : nextY - (widescreen ? 58 : 48);
    const dotFocusY = dotY - this.laidOut[nextLineIndex].fontSize * 0.64;
    const focusWeight = smoothstep01((elapsed - 0.14) / 0.50)
      * smoothstep01(remaining / INTERLUDE_FOCUS_RELEASE_SEC);
    // The focus starts at the previous lyric and settles on the next as the gap closes.
    const baseY = remaining < INTERLUDE_FOCUS_RELEASE_SEC ? nextY : previous?.docY ?? nextY;
    const focus = this.interludeFocus;
    focus.docY = baseY + (dotFocusY - baseY) * focusWeight;
    focus.nextLineIndex = nextLineIndex;
    focus.weight = focusWeight;
    focus.gapPx = gapPx;
    layout.focus = focus;
    return layout;
  }

  public getLineDiagnostics(lineIndex: number): UnitDiagnostic[] {
    const item = this.laidOut[lineIndex];
    if (!item) return [];
    return item.unitList.map(describeLongNoteUnit);
  }

  public setStageLayout(layout: LyricStageLayout | null, config: EngineConfig): boolean {
    const prevLeft = this.contentLeftPx;
    const prevWidth = this.contentWidthPx;
    const prevWidescreen = this.stageLayout?.widescreen ?? false;
    const prevMobileTypography = this.stageLayout?.mobileTypography ?? false;
    const prevShowTranslation = this.stageLayout?.showTranslation ?? true;

    this.stageLayout = layout ? { ...layout } : null;
    this.updateContentBounds();
    const changed =
      prevLeft !== this.contentLeftPx || prevWidth !== this.contentWidthPx ||
      prevWidescreen !== (layout?.widescreen ?? false) ||
      prevMobileTypography !== (layout?.mobileTypography ?? false) ||
      prevShowTranslation !== (layout?.showTranslation ?? true);
    if (changed) this.relayout(config);
    return changed;
  }

  private updateContentBounds(): void {
    const left = this.stageLayout?.contentLeftPx ?? 0;
    const width = this.stageLayout?.contentWidthPx ?? this.cssWidth;
    this.contentLeftPx = Math.max(0, Math.min(this.cssWidth, Number.isNaN(left) ? 0 : left));
    const availableWidth = this.cssWidth - this.contentLeftPx;
    this.contentWidthPx = Math.max(0, Math.min(availableWidth, Number.isNaN(width) ? availableWidth : width));
  }

  public resize(cssWidth: number, cssHeight: number, config: EngineConfig): boolean {
    const gl = this.gl;
    const dpr = Math.min(window.devicePixelRatio || 1, 2.5);
    const w = Math.max(240, cssWidth);
    const h = Math.max(320, cssHeight);
    const fbW = Math.max(2, Math.round(w * dpr));
    const fbH = Math.max(2, Math.round(h * dpr));

    const layoutChanged = Math.abs(w - this.cssWidth) > 0.5 || Math.abs(h - this.cssHeight) > 0.5;
    const fbChanged = fbW !== this.fbWidth || fbH !== this.fbHeight || !this.emissiveTarget;

    if (!layoutChanged && !fbChanged) return false;

    this.cssWidth = w;
    this.cssHeight = h;
    this.dpr = dpr;
    this.fbWidth = fbW;
    this.fbHeight = fbH;
    this.updateContentBounds();

    gl.canvas.width = fbW;
    gl.canvas.height = fbH;

    if (fbChanged) {
      this.resizeFluidTarget();
      this.rebuildBloomTargets(Math.max(4, Math.round(w * BLOOM_EMISSIVE_SCALE)), Math.max(4, Math.round(h * BLOOM_EMISSIVE_SCALE)));
    }

    if (layoutChanged && this.lines.length > 0) {
      this.relayout(config);
    }

    return layoutChanged || fbChanged;
  }

  private resizeFluidTarget(): void {
    const shortEdge = Math.min(this.fbWidth, this.fbHeight);
    const longEdge = Math.max(this.fbWidth, this.fbHeight);
    const scale = Math.min(1, 184 / Math.max(1, shortEdge), 368 / Math.max(1, longEdge));
    const width = Math.max(16, Math.round(this.fbWidth * scale));
    const height = Math.max(16, Math.round(this.fbHeight * scale));
    this.fluidDirty = true;
    if (this.fluidTarget?.width === width && this.fluidTarget.height === height && this.fluidBlurPyr.length === 4) return;
    this.destroyFluidTarget();
    this.fluidTarget = createFluidTarget(this.gl, width, height, this.supportsFloatFluid);
    const useFloat = this.fluidTarget.isFloat;
    let pw = width;
    let ph = height;
    for (let i = 0; i < 4; i++) {
      pw = Math.max(4, Math.floor(pw * 0.5));
      ph = Math.max(4, Math.floor(ph * 0.5));
      this.fluidBlurPyr.push(createFluidTarget(this.gl, pw, ph, useFloat));
    }
  }

  private destroyFluidTarget(): void {
    const gl = this.gl;
    if (this.fluidTarget) {
      gl.deleteFramebuffer(this.fluidTarget.fbo);
      gl.deleteTexture(this.fluidTarget.tex);
      this.fluidTarget = null;
    }
    for (const t of this.fluidBlurPyr) {
      gl.deleteFramebuffer(t.fbo);
      gl.deleteTexture(t.tex);
    }
    this.fluidBlurPyr = [];
  }

  private drawFluidBackground(
    elapsedPerfSec: number,
    config: EngineConfig,
    audioBands: AudioSpectrumBands = ZERO_AUDIO_BANDS,
    envSatScale = 1.0,
    isLandscapeViewport = false
  ): void {
    if (!this.fluidTarget || this.fluidBlurPyr.length < 4) this.resizeFluidTarget();
    const target = this.fluidTarget!;
    const gl = this.gl;
    gl.disable(gl.BLEND);
    gl.bindVertexArray(this.fullscreenVao);

    // 切歌 Crossfade 强缓出曲线 cubic-bezier(0.0, 0.0, 0.3, 1.0)
    const tClamped = clamp01(this.artworkTransitionMix);
    const crossfadeMix = evalCubicBezier(0.0, 0.0, 0.3, 1.0, tClamped);
    // 形态扭曲节拍 warpMix = (sin(t / 3.5) + 1) * 0.5（完整周期 ≈ 22.0s）
    const warpMix = (Math.sin(this.backdropTimeSec / BACKDROP_WARP_TIMING_SPEED) + 1.0) * 0.5;
    // 模糊前饱和度：按 2×2 环境（竖屏封面 2.4 / 竖屏歌词 2.0 / 横屏封面 2.9 / 横屏歌词 2.4）× 用户滑块
    const effectiveSaturation = config.bgSaturation * 2.4 * envSatScale;

    const beatActive =
      audioBands.isLive &&
      (Math.abs(audioBands.bass - this.lastFluidBass) > 0.005 ||
        Math.abs(audioBands.mid - this.lastFluidMid) > 0.008 ||
        Math.abs(audioBands.hi - this.lastFluidHi) > 0.008 ||
        audioBands.bass > 0.015 ||
        audioBands.mid > 0.06);
    const fluidInterval = beatActive ? 1 / 60 : MOBILE_FLUID_INTERVAL;

    const needsBlurRefresh =
      this.fluidDirty ||
      elapsedPerfSec < this.lastFluidTime ||
      elapsedPerfSec - this.lastFluidTime >= fluidInterval - 0.0001 ||
      Math.abs(crossfadeMix - this.lastFluidMix) > 0.0005 ||
      Math.abs(this.backdropLyricsMode - this.lastFluidLyricsMode) > 0.001 ||
      Math.abs(this.currentBackdropBlurRadius - this.lastFluidBlurRadius) > 0.25 ||
      isLandscapeViewport !== this.lastFluidLandscape ||
      config.scrimStrength !== this.lastFluidScrim ||
      config.bgSaturation !== this.lastFluidSaturation ||
      config.bgDepthContrast !== this.lastFluidContrast;

    if (needsBlurRefresh) {
      for (let i = 0; i < 4; i++) {
        this.fallbackColorUniformBuf[i * 3 + 0] = this.currentColors[i][0];
        this.fallbackColorUniformBuf[i * 3 + 1] = this.currentColors[i][1];
        this.fallbackColorUniformBuf[i * 3 + 2] = this.currentColors[i][2];
      }

      // Pass 0a: 3-layer parent-child nested orbital album artwork into RGBA16F target
      gl.bindFramebuffer(gl.FRAMEBUFFER, target.fbo);
      gl.viewport(0, 0, target.width, target.height);
      gl.useProgram(this.fluidProg);
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, this.sourceArtTex ?? this.destArtTex ?? this.fallbackArtTex);
      gl.uniform1i(this.uFluidSourceArt, 0);
      gl.activeTexture(gl.TEXTURE1);
      gl.bindTexture(gl.TEXTURE_2D, this.destArtTex ?? this.fallbackArtTex);
      gl.uniform1i(this.uFluidDestArt, 1);
      gl.uniform1f(this.uFluidTime, this.backdropTimeSec);
      gl.uniform2f(this.uFluidRes, this.fbWidth, this.fbHeight);
      gl.uniform3fv(this.uFluidFallbackColors, this.fallbackColorUniformBuf);
      gl.uniform1f(this.uFluidTransitionMix, crossfadeMix);
      gl.uniform1f(this.uFluidScrim, config.scrimStrength);
      gl.uniform1f(this.uFluidSaturation, effectiveSaturation);
      gl.uniform1f(this.uFluidHasArtwork, this.hasArtworkTexture ? 1.0 : 0.0);
      gl.uniform3f(this.uFluidAudioBands, audioBands.bass, audioBands.mid, audioBands.hi);
      gl.drawArrays(gl.TRIANGLES, 0, 3);

      const blurStart = beginStageMeasure('blur.backdrop.submit');
      // Pass 0b: 4-level Dual-Kawase silk blur scaled by smooth 2x2 target blur radius
      const blurOffsetScale = 0.72 + clamp01((this.currentBackdropBlurRadius - 85.0) / 115.0) * 0.46;
      gl.useProgram(this.downProg);
      gl.uniform1i(this.uDownTex, 0);
      gl.activeTexture(gl.TEXTURE0);
      let srcTex = target.tex;
      for (let i = 0; i < 4; i++) {
        const dst = this.fluidBlurPyr[i];
        gl.bindFramebuffer(gl.FRAMEBUFFER, dst.fbo);
        gl.viewport(0, 0, dst.width, dst.height);
        gl.bindTexture(gl.TEXTURE_2D, srcTex);
        gl.uniform2f(this.uDownHalfPixel, 0.5 / dst.width, 0.5 / dst.height);
        gl.uniform1f(this.uDownOffset, BACKDROP_KAWASE_DOWN_OFFSETS[i] * blurOffsetScale);
        gl.drawArrays(gl.TRIANGLES, 0, 3);
        srcTex = dst.tex;
      }

      gl.useProgram(this.upProg);
      gl.uniform1i(this.uUpTex, 0);
      for (let i = 3; i >= 0; i--) {
        const dst = i === 0 ? target : this.fluidBlurPyr[i - 1];
        gl.bindFramebuffer(gl.FRAMEBUFFER, dst.fbo);
        gl.viewport(0, 0, dst.width, dst.height);
        gl.bindTexture(gl.TEXTURE_2D, srcTex);
        gl.uniform2f(this.uUpHalfPixel, 0.5 / dst.width, 0.5 / dst.height);
        gl.uniform1f(this.uUpOffset, BACKDROP_KAWASE_UP_OFFSETS[3 - i] * blurOffsetScale);
        gl.drawArrays(gl.TRIANGLES, 0, 3);
        srcTex = dst.tex;
      }

      endStageMeasure('blur.backdrop.submit', blurStart);
      this.fluidDirty = false;
      this.lastFluidTime = elapsedPerfSec;
      this.lastFluidMix = crossfadeMix;
      this.lastFluidLyricsMode = this.backdropLyricsMode;
      this.lastFluidBlurRadius = this.currentBackdropBlurRadius;
      this.lastFluidLandscape = isLandscapeViewport;
      this.lastFluidScrim = config.scrimStrength;
      this.lastFluidSaturation = config.bgSaturation;
      this.lastFluidContrast = config.bgDepthContrast;
      this.lastFluidBass = audioBands.bass;
      this.lastFluidMid = audioBands.mid;
      this.lastFluidHi = audioBands.hi;
    }

    // Pass 2a: Pinch mesh warp + 10% soft white veil + linear velvet gamut convergence + dither
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    gl.viewport(0, 0, this.fbWidth, this.fbHeight);
    gl.useProgram(this.fluidCompositeProg);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, target.tex);
    gl.uniform1i(this.uFluidBackground, 0);
    gl.uniform2f(this.uFluidCompRes, this.fbWidth, this.fbHeight);
    gl.uniform1f(this.uFluidCompTime, this.backdropTimeSec);
    gl.uniform1f(this.uFluidCompContrast, config.bgDepthContrast);
    gl.uniform1f(this.uFluidCompLyricsMode, this.backdropLyricsMode);
    gl.uniform1f(this.uFluidCompWhiteScrim, BACKDROP_WHITE_SCRIM_ALPHA);
    gl.uniform1f(this.uFluidCompWarpMix, warpMix);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
  }

  private rebuildBloomTargets(emW: number, emH: number): void {
    const gl = this.gl;
    this.destroyBloomTargets();

    this.emissiveTarget = createR8Target(gl, emW, emH);
    this.glowBlurTempTarget = createR8Target(gl, emW, emH);
    this.glowBlurTarget = createR8Target(gl, emW, emH);
  }

  private destroyBloomTargets(): void {
    const gl = this.gl;
    const all = [
      this.emissiveTarget,
      this.glowBlurTempTarget,
      this.glowBlurTarget,
    ];
    for (const t of all) {
      if (!t) continue;
      gl.deleteFramebuffer(t.fbo);
      gl.deleteTexture(t.tex);
    }
    this.emissiveTarget = null;
    this.glowBlurTempTarget = null;
    this.glowBlurTarget = null;
  }

  public setLines(lines: LyricLine[], config: EngineConfig): void {
    this.lines = lines;
    this.relayout(config);
  }

  public syncLongNoteConfig(config: EngineConfig, manualGlowGlyphs?: ManualGlowGlyphs): boolean {
    const sig = longNoteLayoutSignature(config);
    if (sig === this.cachedLongNoteSig && manualGlowGlyphs === this.cachedManualGlowGlyphs) return false;
    this.cachedLongNoteSig = sig;
    this.cachedManualGlowGlyphs = manualGlowGlyphs;
    if (this.lines.length > 0) {
      this.relayout(config);
      return true;
    }
    return false;
  }

  /**
   * Computes exact kerning positions using measureText(word.slice(0, k))
   * and builds the static GPU Glyph Atlas ONCE.
   */
  public relayout(config: EngineConfig): void {
    const layoutStart = beginStageMeasure('lyrics.layout');
    const ctx = this.measureCtx;
    const contentWidth = this.contentWidthPx;
    const paddingX = this.paddingX;
    const leadX = this.contentLeftPx + paddingX;
    const backingX = this.contentLeftPx + contentWidth - paddingX;
    const maxLineWidth = contentWidth - paddingX * 2;
    const widescreen = this.stageLayout?.widescreen ?? false;
    const mobileTypography = this.stageLayout?.mobileTypography ?? false;
    const showTranslation = this.stageLayout?.showTranslation ?? true;

    const leadFontSize = widescreen
      ? Math.round(Math.min(44, Math.max(34, contentWidth * 0.058)))
      : mobileTypography ? (contentWidth < 360 ? 30 : 34) : (contentWidth < 360 ? 28 : 33);
    const backingFontSize = widescreen
      ? Math.round(leadFontSize * 0.68)
      : mobileTypography ? Math.round(leadFontSize * 0.67) : (contentWidth < 360 ? 19 : 22);
    const transFontSize = widescreen ? Math.round(Math.min(20, Math.max(16, leadFontSize * 0.46))) : 16;
    const transLineHeight = widescreen ? Math.ceil(transFontSize * 1.3) : 21;

    this.cachedLongNoteSig = longNoteLayoutSignature(config);

    const glyphRequests: GlyphRequest[] = [];
    const results: LaidOutLine[] = [];
    const docYs: number[] = [];
    const interludes: Interlude[] = [];
    let latestVocalEndSec = 0;
    let cursorY = 12;

    const songHasMultipleVocalists = this.lines.some((l) => l.role !== 'backing' && l.alignment === 'right');

    for (const line of this.lines) {
      const isBacking = line.role === 'backing';
      const isRightAligned = line.alignment ? line.alignment === 'right' : isBacking;
      const fontSize = isBacking ? backingFontSize : leadFontSize;
      const fontWeight = 700;
      const lineHeight = widescreen
        ? fontSize * (isBacking ? 1.32 : 1.44)
        : fontSize * (isBacking ? 1.24 : mobileTypography ? 1.25 : 1.28);
      // 对齐 vocalGroupWidthCoefficient = 0.85：单人主唱 100%，多人对唱及和声行 85%
      const widthCoefficient = isBacking || songHasMultipleVocalists ? 0.85 : 1.0;
      const maxWidthForLine = maxLineWidth * widthCoefficient;
      const resolved = resolveLineLongNoteUnits(line, config);
      // Reserve space for words that can trigger at any supported threshold.
      // Adjusting the threshold during playback then leaves the layout in place.
      const englishTrackingGlyphs = mobileTypography ? undefined
        : config.enWordDurationSec <= MIN_ENGLISH_LONG_NOTE_DURATION_SEC
          ? resolved.map
          : resolveLineLongNoteUnits(line, { ...config, enWordDurationSec: MIN_ENGLISH_LONG_NOTE_DURATION_SEC }).map;

      ctx.font = getGlyphFont(fontSize, fontWeight, mobileTypography);
      const spaceWidth = ctx.measureText(' ').width;
      const hanTracking = mobileTypography ? 0 : fontSize * 0.015;
      const mixedHanTracking = fontSize * (mobileTypography ? 0.075 : LONG_NOTE_MOTION.hanTrackingEm);
      const englishTrackingLimit = fontSize * LONG_NOTE_MOTION.englishLongNoteTrackingEm;

      const spans: MeasuredLyricSpan[] = [];
      const ordinaryLiftUnits: OrdinaryLiftUnit[] = [];

      for (let sIdx = 0; sIdx < line.syllables.length; sIdx++) {
        const syl = line.syllables[sIdx];
        const wordW = ctx.measureText(syl.text).width;
        const trail = syl.hasTrailingSpace && sIdx < line.syllables.length - 1 ? spaceWidth : 0;

        const graphemes = Array.from(syl.text);
        const chars: LaidOutChar[] = [];
        const sylDur = Math.max(0.04, syl.endTime - syl.startTime);
        const trackingGlyphs = englishTrackingGlyphs?.get(syl.id);

        let innerTracking = 0;
        for (let k = 0; k < graphemes.length; k++) {
          const ch = graphemes[k];
          const han = /\p{Script=Han}/u.test(ch);
          const previousChar = chars[k - 1];
          const word = trackingGlyphs?.[k]?.unit;
          glyphRequests.push({ char: ch, fontSize, fontWeight });

          // Exact kerning via full-word prefix width
          const prefixW = k === 0 ? 0 : ctx.measureText(graphemes.slice(0, k).join('')).width;
          const nextPrefixW =
            k === graphemes.length - 1
              ? wordW
              : ctx.measureText(graphemes.slice(0, k + 1).join('')).width;
          const advance = Math.max(1, nextPrefixW - prefixW);
          if (needsHanTracking(previousChar, ch, han)) {
            innerTracking += previousChar?.han && han ? hanTracking : mixedHanTracking;
          } else if (previousChar && word?.lang === 'en' && word === trackingGlyphs?.[k - 1]?.unit) {
            const naturalAdvance = prefixW - (previousChar.offsetX - innerTracking);
            innerTracking += measureEnglishPairTracking(ctx, previousChar.char, ch, naturalAdvance, englishTrackingLimit);
          }

          // Proportional time interpolation across character advances inside multi-char words
          const fracStart = wordW > 0 ? prefixW / wordW : k / graphemes.length;
          const fracEnd = wordW > 0 ? nextPrefixW / wordW : (k + 1) / graphemes.length;

          chars.push({
            char: ch,
            han,
            offsetX: prefixW + innerTracking,
            advance,
            startTime: syl.startTime + sylDur * fracStart,
            endTime: syl.startTime + sylDur * fracEnd,
            indexInSyllable: k,
            ordinaryLiftUnitIndex: -1,
          });
        }

        if (chars.length) {
          // 1:1 对齐 iOS：为普通音节分配独立 OrdinaryLiftSpring（mass=1, k=14, c=7）
          const isSingleEnglishUnit =
            syl.lang === 'en' && chars.every((c) => !c.han && !/\s/u.test(c.char));
          if (isSingleEnglishUnit) {
            const unitIdx = ordinaryLiftUnits.length;
            ordinaryLiftUnits.push({ startTime: syl.startTime, spring: new OrdinaryLiftSpring() });
            for (const c of chars) c.ordinaryLiftUnitIndex = unitIdx;
          } else {
            let currentTokenUnit: number | null = null;
            for (let k = 0; k < chars.length; k++) {
              const c = chars[k];
              if (/^\s+$/u.test(c.char)) {
                currentTokenUnit = null;
                c.ordinaryLiftUnitIndex = -1;
              } else if (c.han) {
                currentTokenUnit = null;
                const unitIdx = ordinaryLiftUnits.length;
                ordinaryLiftUnits.push({ startTime: c.startTime, spring: new OrdinaryLiftSpring() });
                c.ordinaryLiftUnitIndex = unitIdx;
              } else if (/^[\p{Punctuation}\p{Mark}\p{Format}]+$/u.test(c.char)) {
                if (currentTokenUnit !== null) {
                  c.ordinaryLiftUnitIndex = currentTokenUnit;
                } else if (k > 0 && chars[k - 1].ordinaryLiftUnitIndex >= 0) {
                  c.ordinaryLiftUnitIndex = chars[k - 1].ordinaryLiftUnitIndex;
                } else {
                  const unitIdx = ordinaryLiftUnits.length;
                  ordinaryLiftUnits.push({ startTime: c.startTime, spring: new OrdinaryLiftSpring() });
                  c.ordinaryLiftUnitIndex = unitIdx;
                }
              } else {
                if (currentTokenUnit !== null) {
                  c.ordinaryLiftUnitIndex = currentTokenUnit;
                } else {
                  const unitIdx = ordinaryLiftUnits.length;
                  ordinaryLiftUnits.push({ startTime: c.startTime, spring: new OrdinaryLiftSpring() });
                  currentTokenUnit = unitIdx;
                  c.ordinaryLiftUnitIndex = unitIdx;
                }
              }
            }
          }
          spans.push({ syl, width: wordW + innerTracking, trailSpace: trail, chars });
        }
      }

      const measureLeadTracking = (last: MeasuredLyricSpan | undefined, next: MeasuredLyricSpan): number => {
        // Geometry within a timed span already includes its kerning and tracking.
        if (!last || last.syl === next.syl || last.trailSpace > 0) return 0;
        const lastChar = last.chars[last.chars.length - 1];
        const firstChar = next.chars[0];
        if (needsHanTracking(lastChar, firstChar.char, firstChar.han)) {
          return lastChar.han && firstChar.han ? hanTracking : mixedHanTracking;
        }
        const firstWord = englishTrackingGlyphs?.get(next.syl.id)?.[firstChar.indexInSyllable]?.unit;
        const previousWord = englishTrackingGlyphs?.get(last.syl.id)?.[lastChar.indexInSyllable]?.unit;
        return firstWord?.lang === 'en' && firstWord === previousWord
          ? measureEnglishPairTracking(
            ctx, lastChar.char, firstChar.char, last.width - lastChar.offsetX + firstChar.offsetX, englishTrackingLimit)
          : 0;
      };

      const groups = groupLyricsForWrap(spans);
      const baseWrapGroups = mobileTypography ? groupMobileWrapItems(groups, ctx, fontSize) : groups;
      const wrapGroups = applyEffectWrapGrouping(
        baseWrapGroups,
        maxWidthForLine,
        resolved.map,
        this.cachedManualGlowGlyphs,
        measureLeadTracking
      );
      const rows = wrapLyricRows(wrapGroups, maxWidthForLine, measureLeadTracking, Infinity);

      const sweepWordMeta = resolveSweepWordInfo(line);
      const syllables: LaidOutSyllable[] = [];
      const sweepSpans: SweepSpan[] = [];
      let sweepGlyphCount = 0;

      rows.forEach((row, rIdx) => {
        const baselineY = rIdx * lineHeight + fontSize * 0.88;
        const rowInkWidth = row.totalWidth - (row.items.at(-1)?.trailSpace ?? 0);
        const rowStartX = isRightAligned ? backingX - rowInkWidth : leadX;
        let x = rowStartX;
        let rowX = 0;
        // 每个折行视觉行使用独立局部 X 坐标系 [0, rowInkWidth]，杜绝行尾满羽化渗入下一行
        const sweepOffsetX = -rowStartX;

        for (let itemIdx = 0; itemIdx < row.items.length; itemIdx++) {
          const item = row.items[itemIdx];
          x += item.leadTracking;
          rowX += item.leadTracking;
          const firstIdx = item.chars[0]?.indexInSyllable ?? 0;
          const charCount = item.chars.length;
          syllables.push({
            syl: item.syl,
            x,
            rowY: baselineY,
            sweepOffsetX,
            sweepGlyphOffset: sweepGlyphCount - firstIdx,
            width: item.width,
            spaceWidth: item.trailSpace,
            chars: item.chars,
          });

          if (charCount > 0) {
            const spanStartTime = item.chars[0].startTime;
            const spanEndTime = item.chars[charCount - 1].endTime;
            const nextItem = itemIdx + 1 < row.items.length ? row.items[itemIdx + 1] : undefined;
            const sameSyllableFollows = nextItem?.syl === item.syl;
            const nonPunctCount = item.chars.filter(
              (c) => !/^[\s\p{Punctuation}\p{Mark}\p{Format}]+$/u.test(c.char)
            ).length;
            const sylTextCount = nonPunctCount > 0 ? nonPunctCount : charCount;
            const sylMetaArr = sweepWordMeta.get(item.syl.id);
            const meta =
              sylMetaArr?.[item.chars[charCount - 1].indexInSyllable] ??
              sylMetaArr?.[item.chars[0].indexInSyllable];
            const wordLength = meta?.wordLength ?? Math.max(1, sylTextCount);
            const isWordEnd = sameSyllableFollows
              ? false
              : item.trailSpace > 0
                ? true
                : (meta?.isWordEnd ?? true);
            const hasNextSyllableInWord = !isWordEnd && nextItem !== undefined;

            sweepSpans.push({
              rowIndex: rIdx,
              startTime: spanStartTime,
              endTime: spanEndTime,
              startX: rowX,
              endX: rowX + item.width,
              wordLength,
              syllableTextCount: sylTextCount,
              hasNextSyllableInWord,
              isWordEnd,
              glyphCount: charCount,
            });
            sweepGlyphCount += charCount;
          }

          const advance = item.width + item.trailSpace;
          x += advance;
          rowX += advance;
        }
      });

      let lineTotalHeight = Math.max(lineHeight, rows.length * lineHeight);

      // Lay out translation subtitle character-by-character with generous visual breathing gap
      const transChars: LaidOutTransChar[] = [];
      let hasTrans = false;
      if (showTranslation && line.translation) {
        ctx.font = getGlyphFont(transFontSize, 600);
        const wrappedTrans = this.wrapPlainText(ctx, line.translation, maxWidthForLine);
        if (wrappedTrans.length > 0) {
          hasTrans = true;
          const lastRowBaseline = Math.max(0, rows.length - 1) * lineHeight + fontSize * 0.88;
          const lyricVisualBottom = Math.max(lineTotalHeight, lastRowBaseline + fontSize * 0.22);
          const transTopGap = widescreen ? 15 : 11;
          const transStartY = lyricVisualBottom + transTopGap + transFontSize * 0.85;

          wrappedTrans.forEach((txt, tIdx) => {
            const rowW = ctx.measureText(txt).width;
            const rowX = isRightAligned ? backingX - rowW : leadX;
            const rowY = transStartY + tIdx * transLineHeight;
            const gs = Array.from(txt);
            for (let k = 0; k < gs.length; k++) {
              const ch = gs[k];
              if (/^\s+$/.test(ch)) continue;
              glyphRequests.push({ char: ch, fontSize: transFontSize, fontWeight: 600 });
              const px = k === 0 ? 0 : ctx.measureText(gs.slice(0, k).join('')).width;
              transChars.push({ char: ch, x: rowX + px, y: rowY });
            }
          });
          lineTotalHeight = lyricVisualBottom + transTopGap + wrappedTrans.length * transLineHeight;
        }
      }

      const sweep = buildLyricSweep(sweepSpans, fontSize);
      layoutLongNotes(syllables, resolved.map, this.cachedManualGlowGlyphs);
      const vocalStartSec = Math.min(line.startTime, sweep.startTime);
      const vocalEndSec = sweepSpans.reduce((end, span) => Math.max(end, span.endTime), line.endTime);
      const lineIndex = results.length;
      const isIntro = lineIndex === 0;
      const gapBeforeLine = vocalStartSec - latestVocalEndSec;
      if (gapBeforeLine > INTERLUDE_THRESHOLD_SEC) {
        const startTime = isIntro ? 0.0 : latestVocalEndSec + 0.1;
        const endTime = vocalStartSec;
        interludes.push({
          previousLineIndex: lineIndex - 1,
          nextLineIndex: lineIndex,
          startTime,
          endTime,
          showStart: startTime,
          showEnd: Math.max(startTime + 0.5, endTime - INTERLUDE_EXIT_LEAD_SEC),
        });
      }
      latestVocalEndSec = Math.max(latestVocalEndSec, vocalEndSec);

      results.push({
        line,
        fontSize,
        fontWeight,
        lineHeight,
        isBacking,
        isRightAligned,
        docY: cursorY,
        height: lineTotalHeight,
        vocalStartSec,
        vocalEndSec,
        syllables,
        sweep,
        ordinaryLiftUnits,
        hasActiveOrdinaryLift: false,
        longNoteLiftReturnSpring: new OrdinaryLiftSpring(),
        wasLineSelectedForLift: false,
        transFontSize,
        transChars,
        unitList: resolved.list,
      });
      docYs.push(cursorY);

      const gapAfter = isBacking
        ? (widescreen ? 28 : 22)
        : widescreen
          ? (hasTrans ? 48 : 38)
          : mobileTypography
            ? (hasTrans ? 32 : 28)
            : (hasTrans ? 38 : 34);
      cursorY += lineTotalHeight + gapAfter;
    }

    this.laidOut = results;
    this.wordSyncedTrack = results.some((item) => item.syllables.length > 1);
    this.interludes = interludes;
    this.lineDocYs = docYs;
    this.interludeLineYs.length = docYs.length;
    this.layoutTimeSec = NaN;
    this.totalContentHeight = cursorY + this.cssHeight * 0.55;

    endStageMeasure('lyrics.layout', layoutStart);
    // Build static High-DPI GPU Glyph Atlas + pre-baked 3-level DOF blur textures ONCE
    this.atlas.build(glyphRequests, mobileTypography);
  }

  private wrapPlainText(ctx: CanvasRenderingContext2D, text: string, maxWidth: number): string[] {
    if (ctx.measureText(text).width <= maxWidth) return [text];
    const parts = text.split(/(\s+)/);
    const out: string[] = [];
    let cur = '';
    for (const part of parts) {
      if (ctx.measureText(cur + part).width <= maxWidth) {
        cur += part;
        continue;
      }
      if (cur.trim()) out.push(cur.trim());
      cur = '';
      for (const ch of part.trimStart()) {
        if (cur && ctx.measureText(cur + ch).width > maxWidth) {
          out.push(cur);
          cur = '';
        }
        cur += ch;
      }
    }
    if (cur.trim().length > 0) out.push(cur.trim());
    return out;
  }

  public hitTestLine(
    yInCanvasCss: number,
    springStates: readonly LineSpringState[],
    xInCanvasCss?: number
  ): number {
    if (xInCanvasCss !== undefined &&
      !(xInCanvasCss >= this.contentLeftPx && xInCanvasCss <= this.contentLeftPx + this.contentWidthPx)) {
      return -1;
    }
    for (let i = 0; i < this.laidOut.length; i++) {
      const st = springStates[i];
      if (!st) continue;
      if (yInCanvasCss >= st.y - 10 && yInCanvasCss <= st.y + this.laidOut[i].height + 16) {
        return i;
      }
    }
    return -1;
  }

  public isWordSyncedTrack(): boolean {
    return this.wordSyncedTrack;
  }

  private static isLineInTail(startSec: number, endSec: number, nowSec: number): boolean {
    const dur = Math.max(0.05, endSec - startSec);
    const tailAllowance = Math.min(0.06, dur * 0.08);
    return nowSec >= endSec - tailAllowance;
  }

  public resolveActiveLine(nowSec: number, allowLookahead = true): { index: number; transitionGapSec: number } {
    if (this.laidOut.length === 0) return { index: 0, transitionGapSec: 0.2 };

    let curLead = -1;
    let curBacking = -1;
    let lastStarted = -1;
    let lastStartedLead = -1;

    for (let i = 0; i < this.laidOut.length; i++) {
      const item = this.laidOut[i];
      if (nowSec >= item.vocalStartSec) {
        lastStarted = i;
        if (!item.isBacking) lastStartedLead = i;
      }
      if (nowSec < item.vocalStartSec || nowSec >= item.vocalEndSec) continue;
      if (!item.isBacking) {
        if (curLead === -1) {
          curLead = i;
        } else {
          const prev = this.laidOut[curLead];
          if (LyricEngineGL.isLineInTail(prev.vocalStartSec, prev.vocalEndSec, nowSec)) {
            curLead = i;
          }
        }
      } else {
        if (curBacking === -1) {
          curBacking = i;
        } else {
          const prev = this.laidOut[curBacking];
          if (LyricEngineGL.isLineInTail(prev.vocalStartSec, prev.vocalEndSec, nowSec)) {
            curBacking = i;
          }
        }
      }
    }

    const currentIdx = curLead !== -1
      ? curLead
      : curBacking !== -1
        ? curBacking
        : lastStartedLead !== -1
          ? lastStartedLead
          : lastStarted;

    if (allowLookahead) {
      let nextIdx = -1;
      for (let j = Math.max(0, currentIdx + 1); j < this.laidOut.length; j++) {
        if (this.laidOut[j].vocalStartSec > nowSec) {
          if (!this.laidOut[j].isBacking) {
            nextIdx = j;
            break;
          }
          if (nextIdx === -1) nextIdx = j;
        }
      }
      if (nextIdx !== -1) {
        const nextItem = this.laidOut[nextIdx];
        let gap = 0.75;
        let canAdvanceFromPrev = true;
        if (currentIdx >= 0) {
          const prevItem = this.laidOut[currentIdx];
          gap = Math.max(0, nextItem.vocalStartSec - prevItem.vocalEndSec);
          canAdvanceFromPrev = LyricEngineGL.isLineInTail(
            prevItem.vocalStartSec,
            prevItem.vocalEndSec,
            nowSec
          );
        }
        if (canAdvanceFromPrev) {
          const spring = appleLineChangeSpring(gap, this.wordSyncedTrack);
          if (nowSec + spring.leadSec >= nextItem.vocalStartSec) {
            return { index: nextIdx, transitionGapSec: gap };
          }
        }
      }
    }

    if (currentIdx >= 0) {
      const prevGap = currentIdx > 0
        ? Math.max(0, this.laidOut[currentIdx].vocalStartSec - this.laidOut[currentIdx - 1].vocalEndSec)
        : 0.75;
      return { index: currentIdx, transitionGapSec: prevGap };
    }
    return { index: 0, transitionGapSec: 0.75 };
  }

  public findActiveLineIndex(nowSec: number, allowLookahead = true): number {
    return this.resolveActiveLine(nowSec, allowLookahead).index;
  }

  private pushInstance(
    buf: Float32Array,
    count: number,
    x: number,
    y: number,
    w: number,
    h: number,
    u0: number,
    v0: number,
    u1: number,
    v1: number,
    sweepEnabled: number,
    baseAlpha: number,
    hiAlpha: number,
    dofLevel: number,
    sweepDistanceLeft: number,
    sweepDistanceRight: number,
    feather: number,
    flags: number,
    projectionX = 0,
    projectionY = 0,
    depthPx = 0
  ): number {
    if (count >= MAX_INSTANCES) return count;
    const o = count * FLOATS_PER_INSTANCE;
    buf[o] = x;
    buf[o + 1] = y;
    buf[o + 2] = w;
    buf[o + 3] = h;
    buf[o + 4] = u0;
    buf[o + 5] = v0;
    buf[o + 6] = u1;
    buf[o + 7] = v1;
    buf[o + 8] = sweepEnabled;
    buf[o + 9] = baseAlpha;
    buf[o + 10] = hiAlpha;
    buf[o + 11] = dofLevel;
    buf[o + 12] = sweepDistanceLeft;
    buf[o + 13] = sweepDistanceRight;
    buf[o + 14] = feather;
    buf[o + 15] = flags;
    buf[o + 16] = projectionX;
    buf[o + 17] = projectionY;
    buf[o + 18] = depthPx;
    return count + 1;
  }

  private emitGlyphQuad(
    buf: Float32Array,
    count: number,
    g: GlyphMetric,
    penX: number,
    baselineY: number,
    scalePivotX: number,
    scalePivotY: number,
    glyphScale: number,
    liftY: number,
    linePivotX: number,
    linePivotY: number,
    lineScale: number,
    sweepFrontX: number | null,
    baseAlpha: number,
    hiAlpha: number,
    dofLevel: number,
    feather: number,
    flags: number,
    sweepOffsetX = 0,
    contourPx = 0,
    glowStrength = 0,
    depthPx = 0,
    shiftX = 0
  ): number {
    // Each blend needs the complete footprint of its wider atlas, even at a small blend weight.
    const expandCss = dofLevel <= 0.002 ? 1.5 : dofLevel <= 1 ? 8 : dofLevel <= 2 ? 12 : Math.min(16, g.padCss);

    const rawX = penX - g.bearingLeft - expandCss;
    const rawY = baselineY - g.ascent - expandCss;
    const rawW = g.inkWidth + expandCss * 2;
    const rawH = g.inkHeight + expandCss * 2;

    let x0 = scalePivotX + (rawX - scalePivotX) * glyphScale + shiftX;
    let y0 = scalePivotY + (rawY - scalePivotY) * glyphScale + liftY;
    let w = rawW * glyphScale;
    let h = rawH * glyphScale;
    let projectionX = scalePivotX + shiftX;
    let projectionY = scalePivotY + liftY;

    // Apply per-line scale around line pivot
    if (Math.abs(lineScale - 1.0) > 0.0005) {
      x0 = linePivotX + (x0 - linePivotX) * lineScale;
      y0 = linePivotY + (y0 - linePivotY) * lineScale;
      w *= lineScale;
      h *= lineScale;
      projectionX = linePivotX + (projectionX - linePivotX) * lineScale;
      projectionY = linePivotY + (projectionY - linePivotY) * lineScale;
    }

    const u0 = Math.max(g.cellU0, g.inkU0 - expandCss * g.uvPerCssX);
    const v0 = Math.max(g.cellV0, g.inkV0 - expandCss * g.uvPerCssY);
    const u1 = Math.min(g.cellU1, g.inkU1 + expandCss * g.uvPerCssX);
    const v1 = Math.min(g.cellV1, g.inkV1 + expandCss * g.uvPerCssY);

    // Sample the mask in layout space, so lift, scale and the emissive quad stay aligned.
    const sweepDistanceLeft = sweepFrontX === null ? 0 : rawX + sweepOffsetX - sweepFrontX;

    return this.pushInstance(
      buf,
      count,
      x0,
      y0,
      w,
      h,
      u0,
      v0,
      u1,
      v1,
      sweepFrontX === null ? 0 : 1 + glowStrength,
      baseAlpha,
      hiAlpha,
      dofLevel,
      sweepDistanceLeft,
      sweepDistanceLeft + rawW,
      feather,
      // Integer flags identify the pass; the fractional part carries a subpixel contour radius.
      flags + Math.min(0.45, contourPx * lineScale * 0.5),
      projectionX,
      projectionY,
      depthPx
    );
  }

  public renderFrame(params: {
    nowSec: number;
    elapsedPerfSec: number;
    dtSec: number;
    activeLineIndex: number;
    scrollEngine: CascadeSpringScrollEngine;
    config: EngineConfig;
    manualGlowGlyphs?: ManualGlowGlyphs;
    audioBands?: AudioSpectrumBands;
    showLyricsLayer?: boolean;
    isPlayingBackdrop?: boolean;
    isReduceMotion?: boolean;
  }): { activeBloomCount: number; bloomSkipped: boolean } {
    const { nowSec, elapsedPerfSec, dtSec, activeLineIndex, scrollEngine, config } = params;
    const audioBands = params.audioBands ?? ZERO_AUDIO_BANDS;
    const showLyricsLayer = params.showLyricsLayer ?? true;
    const isPlayingBackdrop = params.isPlayingBackdrop ?? true;
    const isReduceMotion = params.isReduceMotion ?? false;
    const gl = this.gl;

    const frameStart = beginStageMeasure('frame.cpu');
    const manualGlowGlyphs = params.manualGlowGlyphs;
    if (this.syncLongNoteConfig(config, manualGlowGlyphs?.size ? manualGlowGlyphs : undefined)) {
      scrollEngine.updateLayoutMetrics(this.getLineDocYs(), this.cssHeight, this.getTotalContentHeight());
    }

    // 0. 推进封面⇄歌词非对称交错转场、背景模式过渡（0.8s）、切歌封面 crossfade（0.8s）与背景呼吸时间
    const safeDt = Math.min(0.05, Math.max(0.001, dtSec));
    if (!this.lyricsTransitionInitialized) {
      this.lyricsTransitionInitialized = true;
      this.targetLyricsLayerVisible = showLyricsLayer;
      this.lyricsLayerAlpha = showLyricsLayer ? 1.0 : 0.0;
      this.lyricsLayerOffsetY = 0.0;
      this.lyricsTransitionElapsed = 1.0;
      this.backdropLyricsMode = showLyricsLayer ? 1.0 : 0.0;
      this.backdropLyricsModeElapsed = BACKDROP_MODE_DURATION_SEC;
    } else {
      if (this.targetLyricsLayerVisible !== showLyricsLayer) {
        this.targetLyricsLayerVisible = showLyricsLayer;
        this.lyricsTransitionStartAlpha = this.lyricsLayerAlpha;
        this.lyricsTransitionStartOffsetY =
          showLyricsLayer && this.lyricsLayerAlpha <= 0.004
            ? LYRICS_ENTER_INITIAL_OFFSET_Y
            : this.lyricsLayerOffsetY;
        this.lyricsTransitionElapsed = 0.0;
        this.backdropLyricsModeStart = this.backdropLyricsMode;
        this.backdropLyricsModeElapsed = 0.0;
      }
      this.lyricsTransitionElapsed += safeDt;
      const sampled = sampleLyricsLayerTransition(
        this.targetLyricsLayerVisible,
        this.lyricsTransitionElapsed,
        this.lyricsTransitionStartAlpha,
        this.lyricsTransitionStartOffsetY
      );
      this.lyricsLayerAlpha = sampled.alpha;
      this.lyricsLayerOffsetY = sampled.offsetY;
      if (
        this.targetLyricsLayerVisible &&
        this.lyricsTransitionElapsed >=
          Math.max(LYRICS_ENTER_DELAY_SEC + LYRICS_ENTER_FADE_DURATION_SEC, LYRICS_ENTER_OFFSET_DURATION_SEC)
      ) {
        this.lyricsLayerAlpha = 1.0;
        this.lyricsLayerOffsetY = 0.0;
      } else if (!this.targetLyricsLayerVisible && this.lyricsTransitionElapsed >= LYRICS_EXIT_FADE_DURATION_SEC) {
        this.lyricsLayerAlpha = 0.0;
        this.lyricsLayerOffsetY = 0.0;
      }

      this.backdropLyricsModeElapsed = Math.min(BACKDROP_MODE_DURATION_SEC, this.backdropLyricsModeElapsed + safeDt);
      const modeU = this.backdropLyricsModeElapsed / BACKDROP_MODE_DURATION_SEC;
      const modeEase = evalCubicBezier(0.42, 0.0, 0.58, 1.0, modeU);
      const modeTarget = this.targetLyricsLayerVisible ? 1.0 : 0.0;
      this.backdropLyricsMode = this.backdropLyricsModeStart + (modeTarget - this.backdropLyricsModeStart) * modeEase;
    }

    if (this.artworkTransitionMix < 1.0) {
      this.artworkTransitionMix = Math.min(1.0, this.artworkTransitionMix + safeDt / BACKDROP_CROSSFADE_DURATION_SEC);
      this.fluidDirty = true;
    }
    const backdropTimeRate = isReduceMotion ? 0.1 : isPlayingBackdrop ? 1.0 : 0.22;
    this.backdropTimeSec += safeDt * backdropTimeRate;

    const isLandscapeViewport = this.cssWidth > this.cssHeight * 1.05;
    const envTargets = backdropEnvironmentTargets(isLandscapeViewport, this.backdropLyricsMode);
    if (!this.hasInitializedBackdropBlur) {
      this.currentBackdropBlurRadius = envTargets.blurRadius;
      this.hasInitializedBackdropBlur = true;
    } else {
      const maxBlurStep = 60.0 * safeDt;
      const blurDiff = envTargets.blurRadius - this.currentBackdropBlurRadius;
      if (Math.abs(blurDiff) <= maxBlurStep) {
        this.currentBackdropBlurRadius = envTargets.blurRadius;
      } else {
        this.currentBackdropBlurRadius += blurDiff > 0 ? maxBlurStep : -maxBlurStep;
      }
    }

    // Advance interactive tap press-feedback pill (~85ms press-in, ~190ms release)
    if (this.pressedLineIndex >= 0 && this.pressedLineIndex === this.pressAnimLineIndex) {
      this.pressProgress = Math.min(1.0, this.pressProgress + safeDt / 0.085);
    } else if (this.pressProgress > 0) {
      this.pressProgress = Math.max(0.0, this.pressProgress - safeDt / 0.19);
      if (this.pressProgress <= 0.001) {
        this.pressProgress = 0;
        this.pressAnimLineIndex = -1;
      }
    }

    // Smooth crossfade palette & highlight color on track switch
    const palAlpha = 1 - Math.exp(-3.4 * safeDt);
    for (let i = 0; i < 6; i++) {
      for (let c = 0; c < 3; c++) {
        this.currentColors[i][c] += (this.targetColors[i][c] - this.currentColors[i][c]) * palAlpha;
      }
    }
    for (let c = 0; c < 3; c++) {
      this.currentHighlight[c] += (this.targetHighlight[c] - this.currentHighlight[c]) * palAlpha;
    }

    const states = scrollEngine.getStates();
    const isBrowsing = scrollEngine.isBrowsing();

    // Keep smoothstep endpoints distinct, including when a layout disables an edge fade.
    const edgeTopStart = Math.min(1 - MIN_EDGE_FADE_SPAN,
      edgeMaskPosition(this.stageLayout?.edgeTopStart, Math.min(0.13, 92 / this.cssHeight)));
    const edgeTopSolid = Math.max(edgeTopStart + MIN_EDGE_FADE_SPAN,
      edgeMaskPosition(this.stageLayout?.edgeTopSolid, Math.min(0.22, 158 / this.cssHeight)));
    const edgeBotEnd = Math.max(MIN_EDGE_FADE_SPAN,
      edgeMaskPosition(this.stageLayout?.edgeBotEnd, Math.max(0.93, 1 - 50 / this.cssHeight)));
    const edgeBotSolid = Math.min(edgeBotEnd - MIN_EDGE_FADE_SPAN,
      edgeMaskPosition(this.stageLayout?.edgeBotSolid, Math.max(0.79, 1 - 146 / this.cssHeight)));
    const lineCount = this.contentWidthPx > 0 ? this.laidOut.length : 0;
    const paddingX = this.paddingX;
    const leadX = this.contentLeftPx + paddingX;
    const backingX = this.contentLeftPx + this.contentWidthPx - paddingX;
    const transOpacity = this.stageLayout?.widescreen ? 0.50 : 0.52;

    const drawLyrics = this.lyricsLayerAlpha > 0.002;
    const layerAlphaScale = this.lyricsLayerAlpha;
    const lyricShiftY = this.lyricsLayerOffsetY;

    let mainCount = 0;
    let emissiveCount = 0;

    // 1. Build GPU instance buffers (pure floating-point math, zero DOM/Canvas text calls!)
    const playbackLayout = this.getPlaybackLayout(nowSec);
    if (drawLyrics && playbackLayout.interlude) {
      mainCount = this.appendInterludeDots(
        mainCount,
        nowSec,
        playbackLayout.interlude,
        states,
        layerAlphaScale,
        lyricShiftY
      );
    }

    const bloomEnabled = drawLyrics && config.bloomIntensity > 0.005;
    const wordSpringTuning = createWordSpringTuning(config);

    for (let i = 0; drawLyrics && i < lineCount; i++) {
      const item = this.laidOut[i];
      const st = states[i];
      if (!st) continue;

      const isInterludePastLine = playbackLayout.interlude?.previousLineIndex === i;
      const isLineSelectedForLift =
        !isInterludePastLine &&
        (i === activeLineIndex || (nowSec >= item.vocalStartSec && nowSec <= item.vocalEndSec));
      const lineTopY = st.y + lyricShiftY;
      const isOffscreen = lineTopY + item.height < -90 || lineTopY > this.cssHeight + 100;

      // 长音词失焦/进入间奏回落门控弹簧：与普通音节共用完全一致的 Apple (mass=1, k=14, c=7) 弹簧，杜绝回落后高度差
      if (isLineSelectedForLift) {
        if (!item.wasLineSelectedForLift && item.longNoteLiftReturnSpring.value < 1e-4) {
          item.longNoteLiftReturnSpring.value = 1.0;
          item.longNoteLiftReturnSpring.velocity = 0.0;
        } else if (
          item.longNoteLiftReturnSpring.value < 1.0 ||
          Math.abs(item.longNoteLiftReturnSpring.velocity) > 1e-4
        ) {
          item.longNoteLiftReturnSpring.step(1.0, safeDt);
        }
      } else if (
        item.longNoteLiftReturnSpring.value > 1e-4 ||
        Math.abs(item.longNoteLiftReturnSpring.velocity) > 1e-4
      ) {
        item.longNoteLiftReturnSpring.step(0.0, safeDt);
      }
      item.wasLineSelectedForLift = isLineSelectedForLift;

      // 推进普通逐字物理弹簧（即使离屏也平滑回落至 0）
      if (isLineSelectedForLift || item.hasActiveOrdinaryLift) {
        let anyActive = false;
        for (let uIdx = 0; uIdx < item.ordinaryLiftUnits.length; uIdx++) {
          const unit = item.ordinaryLiftUnits[uIdx];
          const target = isLineSelectedForLift && nowSec >= unit.startTime ? 1.0 : 0.0;
          const moving = unit.spring.step(target, safeDt);
          if (moving || unit.spring.value > 1e-4) {
            anyActive = true;
          }
        }
        item.hasActiveOrdinaryLift = anyActive;
      }

      if (isOffscreen) continue;

      const linePivotX = item.isRightAligned ? backingX : leadX;
      const lineCenterY = lineTopY + item.height * 0.5;
      // 1:1 对齐原版 Apple Music：只有已换行到焦点上方（或退居间奏点上方）的歌词才失焦模糊；
      // 只要尚未换行（i >= activeLineIndex），已开唱的歌词即使唱完也保持纯白扫光高亮与清晰无模糊。
      const isScrolledAboveFocus =
        i < activeLineIndex ||
        (playbackLayout.interlude != null && i <= playbackLayout.interlude.previousLineIndex);
      const vocalFocus = isScrolledAboveFocus
        ? 0
        : smoothstep01(1 + (nowSec - item.vocalStartSec) / VOCAL_FOCUS_LEAD_SEC);
      const pressAmt = i === this.pressAnimLineIndex ? smoothstep01(this.pressProgress) : 0;
      const effectiveBlur = st.blur * (1 - vocalFocus) * (1 - pressAmt);
      const dofLevel = dofLevelFromBlurPt(effectiveBlur);

      const releaseWindow = Math.max(1.8, config.releaseTailSec * 2.4);
      const isLineNearPlayback =
        i === activeLineIndex ||
        (nowSec >= item.vocalStartSec - 0.3 && nowSec <= item.vocalEndSec + releaseWindow);
      const lineAlpha = Math.max(st.opacity + (1 - st.opacity) * vocalFocus, 0.86 * pressAmt) * layerAlphaScale;
      const lineScale = (st.scale + (1 - st.scale) * vocalFocus) * (1 - 0.045 * pressAmt);
      if (pressAmt > 0.01) {
        const padH = 16;
        const padV = 10;
        const rawPillX = this.contentLeftPx + Math.max(4, paddingX - padH);
        const rawPillW = Math.max(48, this.contentWidthPx - Math.max(8, (paddingX - padH) * 2));
        const rawPillY = lineTopY - padV;
        const rawPillH = item.height + padV * 2;
        const pillW = rawPillW * lineScale;
        const pillH = rawPillH * lineScale;
        const pillX = linePivotX + (rawPillX - linePivotX) * lineScale;
        const pillY = lineCenterY + (rawPillY - lineCenterY) * lineScale;
        mainCount = this.pushInstance(
          this.mainInstances,
          mainCount,
          pillX,
          pillY,
          pillW,
          pillH,
          -pillW * 0.5,
          -pillH * 0.5,
          pillW * 0.5,
          pillH * 0.5,
          0,
          0.08 * pressAmt * layerAlphaScale,
          0,
          0,
          0,
          0,
          16.0,
          3.0
        );
      }
      const showGlow = bloomEnabled && (isLineNearPlayback || isBrowsing || st.blur < DOF_PX_PER_LEVEL * 0.25);

      const baseAlpha = Math.min(0.52 * lineAlpha, (0.175 + 0.175 * lineAlpha) * layerAlphaScale);
      const releaseFade = smoothstep01((nowSec - item.vocalEndSec) / releaseWindow);
      const focusHold = Math.min(1, Math.max(0, (lineAlpha / Math.max(0.01, layerAlphaScale) - 0.76) / 0.24));
      const sweepWeight = 1 - releaseFade * (1 - focusHold);
      const showSweep = nowSec >= item.sweep.startTime && sweepWeight > 0;
      if (showSweep) updateLyricSweep(item.sweep, nowSec);
      const hiAlpha = baseAlpha + (1.0 * lineAlpha - baseAlpha) * sweepWeight;

      for (const s of item.syllables) {
        const baseBaselineY = lineTopY + s.rowY;

        for (const ch of s.chars) {
          const g = this.atlas.get(ch.char, item.fontSize, item.fontWeight);
          if (!g) continue;

          const charPenX = s.x + ch.offsetX;
          const sweepRun = item.sweep.runs[item.sweep.glyphRuns[s.sweepGlyphOffset + ch.indexInSyllable]];
          const sweepFrontX = showSweep && nowSec >= sweepRun.startTime ? sweepRun.frontX : null;

          let glyphScale = 1.0;
          let shiftX = 0.0;
          let liftY = 0.0;
          let glow = 0.0;

          if (ch.longNote) {
            const effect = ch.longNote;
            const age = nowSec - effect.startTime;
            const returnGate = item.longNoteLiftReturnSpring.value;
            if (returnGate > 1e-4) {
              const pose = sampleWordSpringGlyph(
                effect.timing,
                age,
                effect.index,
                wordSpringTuning,
                effect.emphasisFactor
              );
              const effectiveExpansion = pose.expansion * returnGate;
              glyphScale += wordSpringTuning.scaleGain * effectiveExpansion;
              shiftX = effect.stretchOffset * wordSpringTuning.shiftGain * effectiveExpansion;
              liftY = pose.liftY * returnGate;
            }
            if (showGlow) {
              glow = sampleWordSpringGlow(
                effect.timing,
                age,
                wordSpringTuning,
                effect.emphasisFactor
              );
            }
          } else if (
            ch.ordinaryLiftUnitIndex >= 0 &&
            ch.ordinaryLiftUnitIndex < item.ordinaryLiftUnits.length
          ) {
            const liftProgress = item.ordinaryLiftUnits[ch.ordinaryLiftUnitIndex].spring.value;
            if (liftProgress > 1e-4) {
              liftY = -APPLE_LYRIC_CONSTANTS.settledLiftPx * liftProgress;
            }
          }

          const bounds = g.textBounds;
          const anchorX = charPenX + (bounds ? (bounds.left + bounds.right) * 0.5 : ch.advance * 0.5);
          const anchorY = baseBaselineY + (bounds?.bottom ?? 0);

          mainCount = this.emitGlyphQuad(
            this.mainInstances,
            mainCount,
            g,
            charPenX,
            baseBaselineY,
            anchorX,
            anchorY,
            glyphScale,
            liftY,
            linePivotX,
            lineCenterY,
            lineScale,
            sweepFrontX,
            baseAlpha,
            hiAlpha,
            dofLevel,
            item.sweep.feather,
            0.0,
            s.sweepOffsetX,
            0,
            glow,
            0,
            shiftX
          );

          // Apple 5pt silhouette contour glow：baseAlpha=0 严格保证未唱到的灰字绝不提前套白光框
          if (glow > 0.002 && sweepFrontX !== null) {
            emissiveCount = this.emitGlyphQuad(
              this.emissiveInstances,
              emissiveCount,
              g,
              charPenX,
              baseBaselineY,
              anchorX,
              anchorY,
              glyphScale,
              liftY,
              linePivotX,
              lineCenterY,
              lineScale,
              sweepFrontX,
              0.0,
              hiAlpha * glow,
              0.0,
              item.sweep.feather,
              1.0,
              s.sweepOffsetX,
              0,
              0,
              0,
              shiftX
            );
          }
        }
      }

      // Translation subtitle glyphs (rendered with identical GPU DOF & float coords)
      if (item.transChars.length > 0) {
        const transAlpha = transOpacity * lineAlpha;
        for (const tc of item.transChars) {
          const g = this.atlas.get(tc.char, item.transFontSize, 600);
          if (!g) continue;
          const ty = lineTopY + tc.y;
          mainCount = this.emitGlyphQuad(
            this.mainInstances,
            mainCount,
            g,
            tc.x,
            ty,
            tc.x + g.inkWidth * 0.5,
            ty - 5,
            1.0,
            0,
            linePivotX,
            lineCenterY,
            lineScale,
            null,
            transAlpha,
            transAlpha,
            dofLevel,
            0,
            0.0
          );
        }
      }
    }

    // Slim translucent right-edge browse scrollbar pill
    if (drawLyrics && isBrowsing && lineCount > 0 && states.length > 0) {
      mainCount = this.appendBrowseScrollbar(mainCount, states, playbackLayout.focus?.gapPx ?? 0);
    }

    // =========================================================================
    // PASS 1 (Optional — Skipped completely when emissiveCount === 0!):
    // Apple 5pt 2-Pass Separable 15-Tap Gaussian Silhouette Contour Glow (R8)
    // =========================================================================
    let gpuSample = false;
    if (stagePerformance.enabled) {
      const timer = this.gpuTimer ??= new StageGpuTimer();
      this.sampleFrameMetrics(elapsedPerfSec);
      gpuSample = timer.begin(gl, elapsedPerfSec);
    } else if (this.gpuTimer) {
      this.gpuTimer.clear(gl);
      this.gpuTimer = undefined;
      this.lastMeasuredFrameSec = undefined;
      this.lastMemorySampleSec = -Infinity;
    }
    const submitStart = beginStageMeasure('frame.submit');

    const bloomSkipped = emissiveCount === 0 || !bloomEnabled ||
      !this.emissiveTarget || !this.glowBlurTempTarget || !this.glowBlurTarget;
    if (!bloomSkipped && this.emissiveTarget && this.glowBlurTempTarget && this.glowBlurTarget) {
      // 1a. Emissive silhouette pass with MAX blend to prevent overlap seams
      gl.bindFramebuffer(gl.FRAMEBUFFER, this.emissiveTarget.fbo);
      gl.viewport(0, 0, this.emissiveTarget.width, this.emissiveTarget.height);
      gl.clearColor(0, 0, 0, 0);
      gl.clear(gl.COLOR_BUFFER_BIT);

      gl.enable(gl.BLEND);
      gl.blendEquation(gl.MAX);
      gl.blendFunc(gl.ONE, gl.ONE);

      this.drawGlyphInstances(
        this.emissiveInstances,
        emissiveCount,
        edgeTopStart,
        edgeTopSolid,
        edgeBotSolid,
        edgeBotEnd
      );
      gl.blendEquation(gl.FUNC_ADD);

      // 1b & 1c. 2-Pass Separable 1D Gaussian Blur matching CALayer.shadowRadius = 5.0pt
      const blurStart = beginStageMeasure('blur.glow.submit');
      const glowRadiusPt = wordSpringTuning.glowRadiusPt;
      const sigmaPt = 0.68 * glowRadiusPt;
      const stepPt = (2.4 * sigmaPt) / 14.0;
      const stepUvX = stepPt / Math.max(1.0, this.cssWidth);
      const stepUvY = stepPt / Math.max(1.0, this.cssHeight);

      gl.disable(gl.BLEND);
      gl.bindVertexArray(this.fullscreenVao);
      gl.useProgram(this.glowBlurProg);
      gl.uniform1i(this.uGlowBlurTex, 0);
      gl.activeTexture(gl.TEXTURE0);

      // Horizontal
      gl.bindFramebuffer(gl.FRAMEBUFFER, this.glowBlurTempTarget.fbo);
      gl.viewport(0, 0, this.glowBlurTempTarget.width, this.glowBlurTempTarget.height);
      gl.bindTexture(gl.TEXTURE_2D, this.emissiveTarget.tex);
      gl.uniform2f(this.uGlowBlurStepUv, stepUvX, 0);
      gl.drawArrays(gl.TRIANGLES, 0, 3);

      // Vertical
      gl.bindFramebuffer(gl.FRAMEBUFFER, this.glowBlurTarget.fbo);
      gl.viewport(0, 0, this.glowBlurTarget.width, this.glowBlurTarget.height);
      gl.bindTexture(gl.TEXTURE_2D, this.glowBlurTempTarget.tex);
      gl.uniform2f(this.uGlowBlurStepUv, 0, stepUvY);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
      endStageMeasure('blur.glow.submit', blurStart);
    }

    // =========================================================================
    // PASS 2: Single Synchronized Main Screen Composition
    // =========================================================================
    // 2a. Composite the Apple Music v4.1 3-layer orbital real-artwork fluid backdrop before bloom and lyrics.
    this.drawFluidBackground(elapsedPerfSec, config, audioBands, envTargets.satScale, isLandscapeViewport);

    // 2b. Additive Apple 5pt Contour Glow Composite
    if (!bloomSkipped && this.glowBlurTarget) {
      gl.enable(gl.BLEND);
      gl.blendFunc(gl.ONE, gl.ONE);
      gl.useProgram(this.bloomCompProg);
      gl.bindVertexArray(this.fullscreenVao);

      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, this.glowBlurTarget.tex);
      gl.uniform1i(this.uCompGlowTex, 0);

      gl.uniform1f(this.uCompIntensity, Math.min(1.5, wordSpringTuning.glowOpacityMax) * layerAlphaScale);
      gl.uniform3f(
        this.uCompHighlight,
        this.currentHighlight[0],
        this.currentHighlight[1],
        this.currentHighlight[2]
      );
      gl.uniform1f(this.uCompTintMix, config.bloomTintMix);
      gl.uniform4f(this.uCompEdgeMask, edgeTopStart, edgeTopSolid, edgeBotSolid, edgeBotEnd);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
    }

    // 2c. Single Batched Instanced Draw Call for ALL Lyrics + Translations + DOF Blur!
    if (mainCount > 0) {
      gl.enable(gl.BLEND);
      gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
      this.drawGlyphInstances(
        this.mainInstances,
        mainCount,
        edgeTopStart,
        edgeTopSolid,
        edgeBotSolid,
        edgeBotEnd
      );
    }

    if (gpuSample) this.gpuTimer?.end(gl);
    endStageMeasure('frame.submit', submitStart);
    endStageMeasure('frame.cpu', frameStart);
    return {
      activeBloomCount: emissiveCount,
      bloomSkipped,
    };
  }

  private sampleFrameMetrics(nowSec: number): void {
    if (this.lastMeasuredFrameSec !== undefined) {
      recordStageSample('frame.interval', (nowSec - this.lastMeasuredFrameSec) * 1000, 'ms');
    }
    this.lastMeasuredFrameSec = nowSec;
    if (nowSec - this.lastMemorySampleSec < 1) return;
    this.lastMemorySampleSec = nowSec;
    const pixels = (target: MipTarget | null) => target ? target.width * target.height : 0;
    const fluidBytesPerPixel = this.fluidTarget?.isFloat ? 8 : 4;
    const rgbaTargets = pixels(this.fluidTarget) + this.fluidBlurPyr.reduce((total, target) => total + pixels(target), 0);
    const r8Targets = pixels(this.emissiveTarget) + pixels(this.glowBlurTempTarget) + pixels(this.glowBlurTarget);
    const gpuBytes = fluidBytesPerPixel * rgbaTargets + r8Targets + this.atlas.estimatedTextureBytes
      + this.sourceArtBytes + this.destArtBytes + this.mainInstances.byteLength;
    recordStageSample('memory.webglEstimated', gpuBytes, 'bytes');
    const memory = (performance as Performance & { memory?: { usedJSHeapSize: number } }).memory;
    if (memory) recordStageSample('memory.jsHeap', memory.usedJSHeapSize, 'bytes');
  }

  private drawGlyphInstances(
    data: Float32Array,
    count: number,
    topStart: number,
    topSolid: number,
    botSolid: number,
    botEnd: number
  ): void {
    const gl = this.gl;
    if (!this.atlas.textures[0]) return;

    gl.useProgram(this.glyphProg);
    gl.bindVertexArray(this.glyphVao);

    gl.bindBuffer(gl.ARRAY_BUFFER, this.instanceVbo);
    gl.bufferSubData(gl.ARRAY_BUFFER, 0, data.subarray(0, count * FLOATS_PER_INSTANCE));

    for (let t = 0; t < 4; t++) {
      gl.activeTexture(gl.TEXTURE0 + t);
      gl.bindTexture(gl.TEXTURE_2D, this.atlas.textures[t] ?? this.atlas.textures[0]);
    }

    gl.uniform2f(this.uGlyphViewport, this.cssWidth, this.cssHeight);
    gl.uniform1i(this.uGlyphAtlas0, 0);
    gl.uniform1i(this.uGlyphAtlas1, 1);
    gl.uniform1i(this.uGlyphAtlas2, 2);
    gl.uniform1i(this.uGlyphAtlas3, 3);
    gl.uniform4f(this.uGlyphEdgeMask, topStart, topSolid, botSolid, botEnd);

    gl.drawArraysInstanced(gl.TRIANGLES, 0, 6, count);
  }

  private appendInterludeDots(
    count: number,
    nowSec: number,
    interlude: Interlude,
    states: readonly LineSpringState[],
    layerAlpha = 1.0,
    layerOffsetY = 0.0
  ): number {
    const dot = this.atlas.getSpecial('__DOT__');
    if (!dot) return count;
    const { previousLineIndex, nextLineIndex } = interlude;
    const nextLine = states[nextLineIndex];
    if (!nextLine) return count;

    const widescreen = this.stageLayout?.widescreen ?? false;
    const previousLine = states[previousLineIndex];
    const anchorY = previousLine
      ? (previousLine.y + this.laidOut[previousLineIndex].height + nextLine.y) * 0.5 + layerOffsetY
      : nextLine.y - (widescreen ? 58 : 48) + layerOffsetY;

    const startX = this.contentLeftPx + this.paddingX;
    const samples = sampleInterludeDots(nowSec, interlude, startX, anchorY, widescreen, layerAlpha);
    let c = count;
    for (const sample of samples) {
      c = this.pushInstance(
        this.mainInstances,
        c,
        sample.centerX - sample.size * 0.5,
        sample.centerY - sample.size * 0.5,
        sample.size,
        sample.size,
        dot.inkU0,
        dot.inkV0,
        dot.inkU1,
        dot.inkV1,
        0,
        sample.alpha,
        sample.alpha,
        0,
        0,
        0,
        0,
        0.0
      );
    }
    return c;
  }

  private appendBrowseScrollbar(count: number, states: readonly LineSpringState[], gapPx: number): number {
    const pill = this.atlas.getSpecial('__PILL__');
    const totalHeight = this.totalContentHeight + gapPx;
    if (!pill || totalHeight <= this.cssHeight || this.contentWidthPx <= 8) return count;

    const firstY = states[0].y;
    const scrolled = Math.max(0, -firstY + this.cssHeight * 0.25);
    const maxScroll = Math.max(1, totalHeight - this.cssHeight * 0.7);
    const ratio = Math.max(0, Math.min(1, scrolled / maxScroll));

    const trackTop = 148;
    const trackHeight = this.cssHeight - 290;
    const thumbHeight = Math.max(
      46,
      Math.min(140, (this.cssHeight / totalHeight) * trackHeight)
    );
    const thumbY = trackTop + ratio * (trackHeight - thumbHeight);

    return this.pushInstance(
      this.mainInstances,
      count,
      this.contentLeftPx + this.contentWidthPx - 8,
      thumbY,
      3.2,
      thumbHeight,
      pill.inkU0,
      pill.inkV0,
      pill.inkU1,
      pill.inkV1,
      0,
      0.38,
      0.38,
      0,
      0,
      1,
      0.3,
      2.0 // solidNoMask
    );
  }

  public destroy(): void {
    const gl = this.gl;
    this.artworkLoadSeq += 1;
    this.destroyBloomTargets();
    this.destroyFluidTarget();
    if (this.sourceArtTex && this.sourceArtTex !== this.destArtTex) gl.deleteTexture(this.sourceArtTex);
    if (this.destArtTex) gl.deleteTexture(this.destArtTex);
    gl.deleteTexture(this.fallbackArtTex);
    this.sourceArtTex = null;
    this.destArtTex = null;
    this.atlas.destroy();
    this.measureCtx.canvas.width = 0;
    this.measureCtx.canvas.height = 0;
    gl.deleteProgram(this.fluidProg);
    gl.deleteProgram(this.fluidCompositeProg);
    gl.deleteProgram(this.glyphProg);
    gl.deleteProgram(this.downProg);
    gl.deleteProgram(this.upProg);
    gl.deleteProgram(this.glowBlurProg);
    gl.deleteProgram(this.bloomCompProg);
    gl.deleteVertexArray(this.fullscreenVao);
    gl.deleteVertexArray(this.glyphVao);
    gl.deleteBuffer(this.quadVbo);
    gl.deleteBuffer(this.instanceVbo);
  }
}
