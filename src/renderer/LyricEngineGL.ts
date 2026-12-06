import {
  DEFAULT_ENGINE_CONFIG,
  LONG_NOTE_MOTION,
  MIN_ENGLISH_LONG_NOTE_DURATION_SEC,
  ENGLISH_LONG_NOTE_WAVE,
  ORDINARY_LYRIC_LIFT,
  getEnglishLongNoteMotion,
  type EngineConfig,
} from '../core/config';
import { FALLBACK_PALETTE } from '../core/colorExtractor';
import {
  ENGLISH_DEPTH_LEAD_SEC, englishDepthSettleTime, layoutEnglishDepth,
  limitEnglishDepth, sampleEnglishDepthFrame, sampleEnglishDepthGlyph,
  type EnglishDepthFrame, type EnglishDepthLayout,
} from '../core/engine/englishDepth';
import { depthForInkGrowth, GLYPH_PERSPECTIVE_PX } from '../core/engine/glyphDepth';
import {
  createHanDepth, HAN_DEPTH_LEAD_SEC, HAN_DEPTH_BUDGET_SHARE, layoutHanRowDepth, sampleHanDepth, sampleHanGlow, type HanDepth,
} from '../core/engine/hanDepth';
import {
  buildLongNoteLensPath,
  describeLongNoteUnit,
  resolveLineLongNoteUnits,
  sampleDampedLensCursor,
  sampleEnglishLongNoteGlow,
  sampleEnglishLongNoteWave,
  sampleLongNoteExpansion,
  sampleLongNoteGlowEnvelope,
  sampleLongNoteLensWeight,
  type DampedLensCursor,
  type EnglishLongNoteGlyphFrame,
  type EnglishLongNoteWaveFrame,
  type LensKnot,
  type LongNoteGlyph,
  type LongNoteTiming,
  type LongNoteUnit,
  type UnitDiagnostic,
} from '../core/engine/longNote';
import type { CascadeSpringScrollEngine, InterludeScrollFocus, LineSpringState } from '../core/engine/physics';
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
import bloomCompFragSrc from './shaders/bloomComposite.frag.glsl?raw';
import { buildLyricSweep, sweepCrossingTime, updateLyricSweep, type LyricSweep, type SweepSpan } from './lyricSweep';

interface LaidOutChar {
  char: string;
  han: boolean;
  /** X offset from the measured prefix plus any static tracking. */
  offsetX: number;
  advance: number;
  startTime: number;
  endTime: number;
  indexInSyllable: number;
  longNote?: LaidOutNoteGlyph;
}

interface LaidOutLongNote extends LongNoteTiming {
  lensPath: LensKnot[];
  englishWave?: LongNoteUnit['englishWave'];
  englishDepth?: EnglishDepthLayout;
  glyphCount: number;
  manual?: boolean;
}

interface LongNoteLayoutEntry {
  unit: LaidOutLongNote;
  centerTimes: number[];
  englishCenters: number[];
}

interface LaidOutNoteGlyph extends LongNoteTiming, EnglishLongNoteGlyphFrame {
  unit: LaidOutLongNote;
  index: number;
  centerX: number;
  inkWidth: number;
  hanDepth?: HanDepth;
  frameDepthPx: number;
  frameShiftX: number;
  frameExtraWidth: number;
  frameContour: number;
}

interface LaidOutExpansionRow {
  chars: LaidOutChar[];
  /** Each entry caps the total added ink width across a gap. */
  gapLimits: number[];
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
}

interface LyricRow {
  items: (MeasuredLyricSpan & { leadTracking: number })[];
  totalWidth: number;
}

const ENGLISH_WRAP_WORD = /[\p{Script=Latin}\p{Decimal_Number}][\p{Script=Latin}\p{Decimal_Number}\p{Mark}]*(?:['’\u2010\u2011-][\p{Script=Latin}\p{Decimal_Number}][\p{Script=Latin}\p{Decimal_Number}\p{Mark}]*)*/gu;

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
const KERNED_PAIR_GROWTH_LIMIT_PX = 2.5;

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

function wrapLyricRows(
  groups: readonly LyricWrapGroup[],
  maxWidth: number,
  measureLeadTracking: (previous: MeasuredLyricSpan | undefined, next: MeasuredLyricSpan) => number,
  maxRowUnits = Infinity
): LyricRow[] {
  const rows: LyricRow[] = [];
  const limitCharacters = Number.isFinite(maxRowUnits);
  let row: LyricRow = { items: [], totalWidth: 0 };
  let usedUnits = 0;

  for (const group of groups) {
    const { items } = group;
    let width = items[0].width;
    for (let i = 1; i < items.length; i++) {
      width += items[i - 1].trailSpace + measureLeadTracking(items[i - 1], items[i]) + items[i].width;
    }

    // Keep a word whole unless it cannot fit on an empty row.
    const groupUnits = limitCharacters ? countRowUnits(items) : 0;
    let parts = [items];
    if ((group.englishWord || limitCharacters) && (width > maxWidth || groupUnits > maxRowUnits)) {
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
          parts.push([sliceMeasuredLyricSpan(span, start, end)]);
          start = end;
        }
      }
    }

    for (const part of parts) {
      const partWidth = part === items ? width : part[0].width;
      const previous = row.items.at(-1);
      const lead = measureLeadTracking(previous, part[0]);
      const partUnits = part === items ? groupUnits : limitCharacters ? countRowUnits(part) : 0;
      const spaceUnits = limitCharacters && previous?.trailSpace &&
        (group.englishWord || rowUnits(previous.chars[previous.chars.length - 1]) === 0.5) ? 0.5 : 0;
      if (row.items.length > 0 &&
          (row.totalWidth + lead + partWidth > maxWidth || usedUnits + spaceUnits + partUnits > maxRowUnits)) {
        rows.push(row);
        row = { items: [], totalWidth: 0 };
        usedUnits = 0;
      }
      usedUnits += partUnits + (row.items.length ? spaceUnits : 0);
      for (const item of part) {
        const leadTracking = measureLeadTracking(row.items.at(-1), item);
        row.items.push({ ...item, leadTracking });
        row.totalWidth += leadTracking + item.width + item.trailSpace;
      }
    }
  }

  if (row.items.length > 0) {
    const last = row.items[row.items.length - 1];
    row.totalWidth -= last.trailSpace;
    last.trailSpace = 0;
    rows.push(row);
  }
  return rows;
}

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
  transFontSize: number;
  transChars: LaidOutTransChar[];
  expansionRows: LaidOutExpansionRow[];
  unitList: LongNoteUnit[];
}

function layoutLongNotes(
  syllables: LaidOutSyllable[],
  glyphsBySyllable: Map<string, LongNoteGlyph[]>,
  sweep: LyricSweep,
  manualGlyphs?: ManualGlowGlyphs
): void {
  const automaticUnits = new Map<LongNoteUnit, LongNoteLayoutEntry>();
  const units: LongNoteLayoutEntry[] = [];
  let manualEntry: LongNoteLayoutEntry | undefined;
  for (const syllable of syllables) {
    const glyphs = glyphsBySyllable.get(syllable.syl.id);
    const marked = manualGlyphs?.get(syllable.syl);
    for (const char of syllable.chars) {
      const effect = glyphs?.[char.indexInSyllable];
      char.longNote = undefined;
      let entry: LongNoteLayoutEntry;

      if (effect) {
        manualEntry = undefined;
        const automatic = automaticUnits.get(effect.unit);
        entry = automatic ?? {
          unit: { startTime: char.startTime, endTime: char.endTime, lensPath: [], glyphCount: 0, englishWave: effect.unit.englishWave },
          centerTimes: [], englishCenters: [],
        };
        if (!automatic) {
          automaticUnits.set(effect.unit, entry);
          units.push(entry);
        }
      } else if ((marked === true || marked?.has(char.indexInSyllable)) && !/\s/u.test(char.char)) {
        const english = !char.han &&
          (syllable.syl.lang === 'en' || /[\p{Script=Latin}\p{Decimal_Number}]/u.test(char.char));
        if (!manualEntry || Boolean(manualEntry.unit.englishWave) !== english) {
          const timing = { startTime: char.startTime, endTime: char.endTime };
          manualEntry = {
            unit: {
              ...timing, lensPath: [], glyphCount: 0, manual: true,
              englishWave: english ? { ...timing, leadSec: 0, glyphSpans: [] } : undefined,
            },
            centerTimes: [], englishCenters: [],
          };
          units.push(manualEntry);
        }
        entry = manualEntry;
      } else {
        manualEntry = undefined;
        continue;
      }
      const { unit } = entry;
      unit.startTime = Math.min(unit.startTime, char.startTime);
      unit.endTime = Math.max(unit.endTime, char.endTime);
      const centerX = syllable.x + syllable.sweepOffsetX + char.offsetX + char.advance * 0.5;
      char.longNote = {
        unit, index: unit.glyphCount++, centerX, startTime: char.startTime, endTime: char.endTime,
        inkWidth: 0,
        frameScale: 1, frameDepthPx: 0, frameShiftX: 0, frameExtraWidth: 0, frameContour: 0, frameLiftY: 0, frameGlow: 0,
      };
      if (unit.englishWave) entry.englishCenters.push(centerX);
      if (unit.englishWave && unit.manual) {
        unit.englishWave.endTime = unit.endTime;
        unit.englishWave.glyphSpans.push({ startTime: char.startTime, endTime: char.endTime });
      } else if (!unit.englishWave) {
        const glyphIndex = syllable.sweepGlyphOffset + char.indexInSyllable;
        entry.centerTimes.push(sweepCrossingTime(sweep, glyphIndex, centerX));
      }
    }
    if (syllable.spaceWidth > 0) manualEntry = undefined;
  }
  for (const { unit, centerTimes, englishCenters } of units) {
    if (unit.englishWave) unit.englishDepth = layoutEnglishDepth(englishCenters);
    else unit.lensPath = buildLongNoteLensPath(unit, centerTimes);
  }
}

interface RowInk {
  char: LaidOutChar;
  left: number;
  right: number;
  depth?: HanDepth;
  breakBefore: boolean;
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
  const { zhTriggerMode, zhBaseDurationSec, zhStepDurationSec, enWordDurationSec, longNoteRiseSec, longNoteRecoverySec } = config;
  return [
    zhTriggerMode, zhBaseDurationSec.toFixed(3), zhStepDurationSec.toFixed(3), enWordDurationSec.toFixed(3),
    longNoteRiseSec, longNoteRecoverySec,
  ].join('|');
}

function layoutExpansionRows(line: LaidOutLine, atlas: GlyphAtlasGL, config: EngineConfig): LaidOutExpansionRow[] {
  if (!line.syllables.some(({ chars }) => chars.some((char) => char.longNote))) return [];
  const rows: LaidOutExpansionRow[] = [];
  const edgeLimit = LONG_NOTE_MOTION.edgeExpansionLimitPx * 2;
  let row: RowInk[] = [];
  let rowY = -Infinity;

  const flushRow = () => {
    if (!row.some(({ char }) => char.longNote)) return;
    const gapLimits = [edgeLimit];
    for (let i = 1; i < row.length; i++) {
      const left = row[i - 1].char.longNote;
      const right = row[i].char.longNote;
      const gapLimit = 2 * Math.max(0, row[i].left - row[i - 1].right);
      gapLimits.push(gapLimit);
      const leftDepth = left?.unit.englishDepth;
      const rightDepth = right?.unit.englishDepth;
      if (leftDepth || rightDepth) {
        const leftHan = left?.hanDepth;
        const rightHan = right?.hanDepth;
        const leftInk = leftDepth || leftHan ? left.inkWidth * (leftHan ? HAN_DEPTH_BUDGET_SHARE : 1) : 0;
        const rightInk = rightDepth || rightHan ? right.inkWidth * (rightHan ? HAN_DEPTH_BUDGET_SHARE : 1) : 0;
        const depthInk = leftInk + rightInk;
        // A kerned Latin pair may already overlap at rest. Preserve its small expansion allowance.
        const tightPairAllowance = leftDepth && leftDepth === rightDepth ? KERNED_PAIR_GROWTH_LIMIT_PX : 0;
        const growth = Math.max(gapLimit * 0.9, tightPairAllowance);
        if (leftDepth) limitEnglishDepth(leftDepth, growth, depthInk);
        if (rightDepth && rightDepth !== leftDepth) limitEnglishDepth(rightDepth, growth, depthInk);
        // A mixed pair spends the same measured gap on both projected glyphs.
        if (leftHan) leftHan.depthPx = Math.min(leftHan.depthPx, depthForInkGrowth(growth, depthInk));
        if (rightHan) rightHan.depthPx = Math.min(rightHan.depthPx, depthForInkGrowth(growth, depthInk));
      }
    }
    gapLimits.push(edgeLimit);
    layoutHanRowDepth(row);
    rows.push({
      chars: row.map(({ char }) => char),
      gapLimits,
    });
  };

  let separated = false;
  for (const syllable of line.syllables) {
    if (syllable.rowY !== rowY) {
      flushRow();
      row = [];
      rowY = syllable.rowY;
      separated = false;
    }
    for (const ch of syllable.chars) {
      const metric = atlas.get(ch.char, line.fontSize, line.fontWeight);
      const bounds = metric?.textBounds;
      if (!bounds || bounds.right <= bounds.left) {
        separated ||= /\s/u.test(ch.char);
        continue;
      }
      const penX = syllable.x + ch.offsetX;
      if (ch.longNote) {
        const note = ch.longNote;
        note.inkWidth = bounds.right - bounds.left;
        const englishDepth = note.unit.englishDepth;
        if (englishDepth || ch.han) {
          const glyphIndex = syllable.sweepGlyphOffset + ch.indexInSyllable;
          const centerX = penX + syllable.sweepOffsetX + (bounds.left + bounds.right) * 0.5;
          // Both scripts take their motion cues from the sweep over the actual ink.
          const ready = sweepCrossingTime(line.sweep, glyphIndex, centerX - line.sweep.feather * 0.20);
          if (englishDepth) {
            englishDepth.sweepReadySec[note.index] = ready;
            englishDepth.sungSpans[note.index] = { startTime: note.startTime, endTime: note.endTime };
          } else {
            const entry = sweepCrossingTime(line.sweep, glyphIndex, centerX - line.sweep.feather * 0.60);
            note.hanDepth = createHanDepth(note, entry, ready, config);
          }
        }
      }
      const previous = row.at(-1);
      row.push({
        char: ch, left: penX + bounds.left, right: penX + bounds.right, depth: ch.longNote?.hanDepth,
        breakBefore: separated || Boolean(previous && ch.startTime - previous.char.endTime > 0.36),
      });
      separated = false;
    }
    separated ||= syllable.spaceWidth > 0;
  }
  flushRow();
  return rows;
}

function fitExpansionWidth(width: number, limit: number): number {
  // Ease into the width cap so a moving peak does not change speed abruptly.
  const knee = limit * 0.18;
  if (width <= limit - knee) return 1;
  if (width >= limit + knee) return limit / width;
  const excess = width - (limit - knee);
  return 1 - excess * excess / (4 * knee * width);
}

function hasGlyphDepth(note: LaidOutNoteGlyph | undefined): boolean {
  return Boolean(note?.unit.englishDepth || note?.hanDepth);
}

function fitGlyphExpansion({ chars, gapLimits }: LaidOutExpansionRow): void {
  let width = chars[0].longNote?.frameExtraWidth ?? 0;
  let leftFit = fitExpansionWidth(width, gapLimits[0] * 0.9);
  for (let i = 0; i < chars.length; i++) {
    const note = chars[i].longNote;
    const next = chars[i + 1]?.longNote;
    const nextWidth = next?.frameExtraWidth ?? 0;
    const englishDepth = note?.unit.englishDepth;
    // Letter boxes can overlap under kerning, such as T and o in the same word.
    const kernedPairLimit = englishDepth && englishDepth === next?.unit.englishDepth
      ? KERNED_PAIR_GROWTH_LIMIT_PX : 0;
    const rightFit = fitExpansionWidth(width + nextWidth, Math.max(gapLimits[i + 1] * 0.9, kernedPairLimit));
    if (note) {
      const fit = Math.min(leftFit, rightFit);
      note.frameExtraWidth = width * fit;
      if (hasGlyphDepth(note)) {
        const apparentScale = 1 + note.frameExtraWidth / note.inkWidth;
        // Set screen-space growth independently of the camera magnification.
        note.frameScale = apparentScale * (1 - note.frameDepthPx / GLYPH_PERSPECTIVE_PX);
      } else if (width > 0) {
        note.frameScale = 1 + (note.frameScale - 1) * fit;
        note.frameContour *= fit;
      }
    }
    leftFit = rightFit;
    width = nextWidth;
  }
}

const TAIL_GAP_DRIFT_PX = 0.34;

function fitHanTailSpacing({ chars }: LaidOutExpansionRow, shiftStrength: number): void {
  if (shiftStrength <= 0) return;
  for (let i = 1; i < chars.length; i++) {
    const left = chars[i - 1].longNote;
    const right = chars[i].longNote;
    if (!left?.hanDepth || !right?.hanDepth?.isPhraseTail) continue;
    const shiftLimit = right.hanDepth.shiftPx * shiftStrength;

    // The ink edges move with both the local offset and half of the projected width.
    const growth = (left.frameExtraWidth + right.frameExtraWidth) * 0.5;
    const drift = right.frameShiftX - left.frameShiftX - growth;
    if (drift < -TAIL_GAP_DRIFT_PX) {
      const correction = -TAIL_GAP_DRIFT_PX - drift;
      const leftCorrection = Math.min(Math.max(0, left.frameShiftX), correction);
      left.frameShiftX -= leftCorrection;
      right.frameShiftX = Math.min(shiftLimit, right.frameShiftX + correction - leftCorrection);
    } else if (drift > TAIL_GAP_DRIFT_PX) {
      const correction = drift - TAIL_GAP_DRIFT_PX;
      const rightCorrection = Math.min(Math.max(0, right.frameShiftX), correction);
      right.frameShiftX -= rightCorrection;
      left.frameShiftX += Math.min(Math.max(0, -left.frameShiftX), correction - rightCorrection);
    }
  }
}

function fitLocalShifts({ chars, gapLimits }: LaidOutExpansionRow): void {
  for (let i = 1; i < chars.length; i++) {
    const left = chars[i - 1].longNote;
    const right = chars[i].longNote;
    const leftToward = Math.max(0, left?.frameShiftX ?? 0);
    const rightToward = Math.max(0, -(right?.frameShiftX ?? 0));
    if (leftToward + rightToward <= 0) continue;
    const reserved = ((left?.frameExtraWidth ?? 0) + (right?.frameExtraWidth ?? 0)) * 0.5;
    const remaining = Math.max(0, gapLimits[i] * 0.5 - reserved) * 0.9;
    const fit = fitExpansionWidth(leftToward + rightToward, remaining);
    if (left && leftToward > 0) left.frameShiftX *= fit;
    if (right && rightToward > 0) right.frameShiftX *= fit;
  }
}

function motionMultiplier(value: number | undefined): number {
  return typeof value === 'number' && Number.isFinite(value) ? Math.max(0, Math.min(1.5, value)) : 1;
}

function sampleExpansionRows(
  rows: readonly LaidOutExpansionRow[],
  nowSec: number,
  config: EngineConfig,
  englishMotion: ReturnType<typeof getEnglishLongNoteMotion>,
  englishFrame: EnglishLongNoteWaveFrame,
  depthFrame: EnglishDepthFrame,
  showExpansion: boolean,
  showEnglishWave: boolean,
  mobileExpansion: boolean,
  settledLiftPx: number,
): void {
  const {
    maxScale, contourLeadSec, contourLiftPx, contourMaxRadiusPx, contourWidthShare,
  } = LONG_NOTE_MOTION;
  const scaleDelta = Math.max(1, Math.min(config.longNoteScale, maxScale)) - 1;
  const amplitude = scaleDelta / (maxScale - 1);
  const { longNoteRiseSec, longNoteRecoverySec } = config;
  const englishDepthStrength = englishMotion.scaleDelta / ENGLISH_LONG_NOTE_WAVE.scaleDelta;
  const hanDepthStrength = scaleDelta / (DEFAULT_ENGINE_CONFIG.longNoteScale - 1);
  const expansionStrength = motionMultiplier(config.longNoteExpansionStrength);
  const depthExpansionPeak = expansionStrength * LONG_NOTE_MOTION.depthExpansionPeak;
  const liftStrength = motionMultiplier(config.longNoteLiftStrength);
  const shiftStrength = motionMultiplier(config.longNoteShiftStrength);
  let currentEnglishWave: LongNoteUnit['englishWave'];
  for (const row of rows) {
    const { chars } = row;
    for (const char of chars) {
      const note = char.longNote;
      if (!note) continue;
      note.frameShiftX = 0;
      note.frameExtraWidth = 0;
      const wave = note.unit.englishWave;
      if (wave) {
        if (!showEnglishWave) continue;
        if (wave !== currentEnglishWave) {
          currentEnglishWave = wave;
          sampleEnglishLongNoteWave(wave, nowSec, englishMotion.riseSec, englishMotion.tailSec, englishFrame);
          if (note.unit.englishDepth) {
            sampleEnglishDepthFrame(note.unit.englishDepth, nowSec, wave.startTime, wave.endTime,
              englishMotion.riseSec, englishMotion.tailSec, depthFrame);
          }
        }
        note.frameGlow = sampleEnglishLongNoteGlow(wave, englishFrame, note, note.index, nowSec, englishMotion.tailSec);
        if (note.unit.englishDepth) {
          const amount = sampleEnglishDepthGlyph(
            note.unit.englishDepth, depthFrame, note.centerX, englishDepthStrength, note, note.index,
            settledLiftPx, liftStrength,
          );
          note.frameShiftX *= shiftStrength;
          note.frameExtraWidth = note.inkWidth * depthExpansionPeak * amount;
        }
        continue;
      }
      if (!showExpansion) continue;
      if (note.hanDepth) {
        const amount = sampleHanDepth(note.hanDepth, nowSec, hanDepthStrength, note, settledLiftPx, liftStrength);
        note.frameShiftX *= shiftStrength;
        note.frameExtraWidth = note.inkWidth * depthExpansionPeak * amount;
        continue;
      }
      const peakWidth = note.inkWidth * scaleDelta * expansionStrength;
      const shape = sampleLongNoteExpansion(note, nowSec, longNoteRiseSec, longNoteRecoverySec);
      const edge = sampleLongNoteExpansion(note, nowSec + contourLeadSec, longNoteRiseSec, longNoteRecoverySec);
      const peakContour = Math.min(contourMaxRadiusPx, peakWidth * contourWidthShare);
      const bodyWidth = (mobileExpansion ? peakWidth : peakWidth - 2 * peakContour) * shape;
      note.frameScale = 1 + bodyWidth / note.inkWidth;
      note.frameContour = peakContour * edge;
      const peakLiftPx = Math.max(contourLiftPx * amplitude, settledLiftPx);
      note.frameLiftY = -peakLiftPx * sampleLongNoteExpansion(
        note, nowSec + contourLeadSec, longNoteRiseSec, longNoteRecoverySec, settledLiftPx / peakLiftPx,
      );
      note.frameExtraWidth = bodyWidth + 2 * note.frameContour;
    }
    fitGlyphExpansion(row);
    fitHanTailSpacing(row, shiftStrength);
    fitLocalShifts(row);
  }
}

interface Interlude {
  previousLineIndex: number;
  nextLineIndex: number;
  showStart: number;
  showEnd: number;
}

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
const DOF_PX_PER_LEVEL = 2.4;
const EDGE_BLUR_MARGIN = 0.08;
const MIN_EDGE_FADE_SPAN = 0.0001;
const VOCAL_FOCUS_LEAD_SEC = 0.12;
const VOCAL_FOCUS_RELEASE_SEC = 0.22;
const INTERLUDE_OPEN_SEC = 0.46;
const INTERLUDE_CLOSE_SEC = 0.48;
const INTERLUDE_EXIT_LEAD_SEC = 0.34;
const INTERLUDE_FOCUS_RELEASE_SEC = 0.55;

function clamp01(value: number): number {
  return Math.min(1, Math.max(0, value));
}

function smoothstep01(value: number): number {
  const t = clamp01(value);
  return t * t * (3 - 2 * t);
}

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

function createLinearTex(gl: WebGL2RenderingContext, w: number, h: number): WebGLTexture {
  const tex = gl.createTexture()!;
  gl.bindTexture(gl.TEXTURE_2D, tex);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, w, h, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
  return tex;
}

function createTarget(gl: WebGL2RenderingContext, width: number, height: number): MipTarget {
  const tex = createLinearTex(gl, width, height);
  const fbo = gl.createFramebuffer()!;
  gl.bindFramebuffer(gl.FRAMEBUFFER, fbo);
  gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0);
  gl.bindFramebuffer(gl.FRAMEBUFFER, null);
  return { fbo, tex, width, height };
}

const MOBILE_FLUID_INTERVAL = 1 / 30;
const BLOOM_EMISSIVE_SCALE = 0.6;
const MOBILE_BLOOM_NEAR_SCALE = 0.9;

/**
 * Unified Single-Canvas WebGL2 Renderer:
 *  - Fluid Mesh Background + Instanced GPU Glyph Atlas + Pre-baked 3-Level DOF Blur
 *    + Direct GPU Emissive FBO -> Dual-Kawase Optical Bloom -> Additive Composite.
 *  - ZERO ctx.fillText() and ZERO texImage2D(canvas) during requestAnimationFrame!
 *  - 100% floating-point glyph geometry eliminates DirectWrite sub-pixel hinting jitter.
 */
export class LyricEngineGL {
  private gl: WebGL2RenderingContext;
  private readonly mobileGpu: boolean;
  private readonly bloomLevels: number;
  private atlas: GlyphAtlasGL;
  private measureCtx: CanvasRenderingContext2D;

  // Programs
  private fluidProg: WebGLProgram;
  private fluidCompositeProg: WebGLProgram;
  private glyphProg: WebGLProgram;
  private downProg: WebGLProgram;
  private upProg: WebGLProgram;
  private bloomCompProg: WebGLProgram;

  // VAOs / VBOs
  private fullscreenVao: WebGLVertexArrayObject;
  private glyphVao: WebGLVertexArrayObject;
  private quadVbo: WebGLBuffer;
  private instanceVbo: WebGLBuffer;

  // Pre-allocated dynamic CPU instance arrays (zero GC pressure per frame)
  private mainInstances = new Float32Array(MAX_INSTANCES * FLOATS_PER_INSTANCE);
  private emissiveInstances = new Float32Array(MAX_INSTANCES * FLOATS_PER_INSTANCE);

  // Uniforms: Fluid
  private uFluidTime: WebGLUniformLocation | null;
  private uFluidRes: WebGLUniformLocation | null;
  private uFluidColors: WebGLUniformLocation | null;
  private uFluidScrim: WebGLUniformLocation | null;
  private uFluidSaturation: WebGLUniformLocation | null;
  private uFluidContrast: WebGLUniformLocation | null;
  private uFluidBackground: WebGLUniformLocation | null;

  // Uniforms: Glyph
  private uGlyphViewport: WebGLUniformLocation | null;
  private uGlyphAtlas0: WebGLUniformLocation | null;
  private uGlyphAtlas1: WebGLUniformLocation | null;
  private uGlyphAtlas2: WebGLUniformLocation | null;
  private uGlyphAtlas3: WebGLUniformLocation | null;
  private uGlyphEdgeMask: WebGLUniformLocation | null;

  // Uniforms: Kawase & Bloom Composite
  private uDownTex: WebGLUniformLocation | null;
  private uDownHalfPixel: WebGLUniformLocation | null;
  private uDownOffset: WebGLUniformLocation | null;

  private uUpTex: WebGLUniformLocation | null;
  private uUpHalfPixel: WebGLUniformLocation | null;
  private uUpOffset: WebGLUniformLocation | null;

  private uCompTight: WebGLUniformLocation | null;
  private uCompWide: WebGLUniformLocation | null;
  private uCompIntensity: WebGLUniformLocation | null;
  private uCompHighlight: WebGLUniformLocation | null;
  private uCompTintMix: WebGLUniformLocation | null;
  private uCompEdgeMask: WebGLUniformLocation | null;

  private fluidTarget: MipTarget | null = null;
  private fluidDirty = true;
  private lastFluidTime = -Infinity;
  private lastFluidScrim = NaN;
  private lastFluidSaturation = NaN;
  private lastFluidContrast = NaN;

  // GPU Bloom FBO chain (runs strictly GPU-to-GPU)
  private emissiveTarget: MipTarget | null = null;
  private downMips: MipTarget[] = [];
  private upMips: MipTarget[] = [];

  // Palette smooth transition state
  private currentColors: RGBColor[] = FALLBACK_PALETTE.colors.map((c) => [...c]);
  private targetColors: RGBColor[] = FALLBACK_PALETTE.colors.map((c) => [...c]);
  private currentHighlight: RGBColor = [...FALLBACK_PALETTE.highlightColor];
  private targetHighlight: RGBColor = [...FALLBACK_PALETTE.highlightColor];
  private colorUniformBuf = new Float32Array(18);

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
  private interludes: Interlude[] = [];
  private lineDocYs: number[] = [];
  private readonly interludeLineYs: number[] = [];
  private readonly interludeFocus: InterludeScrollFocus = { docY: 0, nextLineIndex: 0, weight: 0, gapPx: 0 };
  private readonly playbackLayout: PlaybackLyricLayout = { lineYs: [] };
  private layoutTimeSec = NaN;
  private totalContentHeight = 0;

  private cachedLongNoteSig = '';
  private cachedManualGlowGlyphs?: ManualGlowGlyphs;
  private readonly dampedLensCursor: DampedLensCursor = { near: 0, middle: 0, far: 0 };
  private readonly englishDepthFrame: EnglishDepthFrame = {
    elapsedSec: 0, timeSec: 0, riseSec: 1, spreadSec: 0, fallSec: 1,
  };
  private readonly englishWaveFrame: EnglishLongNoteWaveFrame = { cursor: 0, attack: 0, release: 0, collectiveLift: 0 };

  constructor(canvas: HTMLCanvasElement) {
    this.mobileGpu = canvas.hasAttribute('data-ios-lyric-stage') ||
      /Android|iPhone|iPad|iPod/i.test(navigator.userAgent) ||
      (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
    this.bloomLevels = this.mobileGpu ? 3 : 4;
    const gl = canvas.getContext('webgl2', {
      alpha: false,
      antialias: false,
      depth: false,
      stencil: false,
      powerPreference: this.mobileGpu ? 'default' : 'high-performance',
    });
    if (!gl) throw new Error('WebGL2 context unavailable');
    this.gl = gl;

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
    this.bloomCompProg = compileProgram(gl, fullVertSrc, bloomCompFragSrc);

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
    this.uFluidTime = gl.getUniformLocation(this.fluidProg, 'uTime');
    this.uFluidRes = gl.getUniformLocation(this.fluidProg, 'uResolution');
    this.uFluidColors = gl.getUniformLocation(this.fluidProg, 'uColors[0]');
    this.uFluidScrim = gl.getUniformLocation(this.fluidProg, 'uScrimStrength');
    this.uFluidSaturation = gl.getUniformLocation(this.fluidProg, 'uBgSaturation');
    this.uFluidContrast = gl.getUniformLocation(this.fluidProg, 'uBgContrast');
    this.uFluidBackground = gl.getUniformLocation(this.fluidCompositeProg, 'uBackground');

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

    this.uCompTight = gl.getUniformLocation(this.bloomCompProg, 'uBloomTight');
    this.uCompWide = gl.getUniformLocation(this.bloomCompProg, 'uBloomWide');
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

    const interlude = this.interludes.find(({ showStart, showEnd }) => nowSec > showStart && nowSec < showEnd);
    layout.interlude = interlude;
    if (!interlude) return layout;

    const { previousLineIndex, nextLineIndex, showStart, showEnd } = interlude;
    const elapsed = nowSec - showStart;
    const remaining = showEnd - nowSec;
    const widescreen = this.stageLayout?.widescreen ?? false;
    const hasPreviousLine = previousLineIndex >= 0;
    const gapPx = hasPreviousLine
      ? (widescreen ? 40 : 32) * smoothstep01(elapsed / INTERLUDE_OPEN_SEC) * smoothstep01(remaining / INTERLUDE_CLOSE_SEC)
      : 0;
    if (gapPx > 0) {
      for (let i = 0; i < this.lineDocYs.length; i++) {
        this.interludeLineYs[i] = this.lineDocYs[i] + (i >= nextLineIndex ? gapPx : 0);
      }
      layout.lineYs = this.interludeLineYs;
    }

    const nextY = layout.lineYs[nextLineIndex];
    const previous = this.laidOut[previousLineIndex];
    const dotY = previous ? (previous.docY + previous.height + nextY) * 0.5 : nextY - (widescreen ? 54 : 44);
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
    const scale = Math.min(1, (this.mobileGpu ? 152 : 384) / shortEdge, (this.mobileGpu ? 320 : 768) / longEdge);
    const width = Math.max(2, Math.round(this.fbWidth * scale));
    const height = Math.max(2, Math.round(this.fbHeight * scale));
    this.fluidDirty = true;
    if (this.fluidTarget?.width === width && this.fluidTarget.height === height) return;
    this.destroyFluidTarget();
    this.fluidTarget = createTarget(this.gl, width, height);
  }

  private destroyFluidTarget(): void {
    if (!this.fluidTarget) return;
    this.gl.deleteFramebuffer(this.fluidTarget.fbo);
    this.gl.deleteTexture(this.fluidTarget.tex);
    this.fluidTarget = null;
  }

  private drawFluidBackground(timeSec: number, config: EngineConfig): void {
    if (!this.fluidTarget) this.resizeFluidTarget();
    const target = this.fluidTarget!;
    const gl = this.gl;
    gl.disable(gl.BLEND);
    gl.bindVertexArray(this.fullscreenVao);

    if (!this.mobileGpu || this.fluidDirty || timeSec < this.lastFluidTime ||
        timeSec - this.lastFluidTime >= MOBILE_FLUID_INTERVAL - 0.0001 ||
        config.scrimStrength !== this.lastFluidScrim ||
        config.bgSaturation !== this.lastFluidSaturation ||
        config.bgDepthContrast !== this.lastFluidContrast) {
      for (let i = 0; i < this.currentColors.length; i++) {
        for (let c = 0; c < 3; c++) {
          this.colorUniformBuf[i * 3 + c] = Math.pow(Math.max(0.001, this.currentColors[i][c]), 2.2);
        }
      }

      gl.bindFramebuffer(gl.FRAMEBUFFER, target.fbo);
      gl.viewport(0, 0, target.width, target.height);
      gl.useProgram(this.fluidProg);
      gl.uniform1f(this.uFluidTime, timeSec);
      // Use the presentation aspect ratio even when the cache's dimensions have been rounded.
      gl.uniform2f(this.uFluidRes, this.fbWidth, this.fbHeight);
      gl.uniform3fv(this.uFluidColors, this.colorUniformBuf);
      gl.uniform1f(this.uFluidScrim, config.scrimStrength);
      gl.uniform1f(this.uFluidSaturation, config.bgSaturation);
      gl.uniform1f(this.uFluidContrast, config.bgDepthContrast);
      gl.drawArrays(gl.TRIANGLES, 0, 3);

      this.fluidDirty = false;
      this.lastFluidTime = timeSec;
      this.lastFluidScrim = config.scrimStrength;
      this.lastFluidSaturation = config.bgSaturation;
      this.lastFluidContrast = config.bgDepthContrast;
    }

    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    gl.viewport(0, 0, this.fbWidth, this.fbHeight);
    gl.useProgram(this.fluidCompositeProg);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, target.tex);
    gl.uniform1i(this.uFluidBackground, 0);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
  }

  private rebuildBloomTargets(emW: number, emH: number): void {
    const gl = this.gl;
    this.destroyBloomTargets();

    this.emissiveTarget = createTarget(gl, emW, emH);

    let w = emW;
    let h = emH;
    for (let i = 0; i < this.bloomLevels; i++) {
      w = Math.max(2, Math.floor(w * 0.5));
      h = Math.max(2, Math.floor(h * 0.5));
      // The near glow is sampled directly by the composite, so give it a finer grid on phones.
      const near = i === 0 && this.mobileGpu;
      this.downMips.push(createTarget(gl,
        near ? Math.max(w, Math.round(emW * MOBILE_BLOOM_NEAR_SCALE)) : w,
        near ? Math.max(h, Math.round(emH * MOBILE_BLOOM_NEAR_SCALE)) : h,
      ));
    }

    for (let i = this.bloomLevels - 2; i >= 0; i--) {
      const mip = this.downMips[i];
      // Preserve the original upsample sizes even when the near texture is larger.
      this.upMips.push(createTarget(gl,
        i === 0 ? Math.max(2, Math.floor(emW * 0.5)) : mip.width,
        i === 0 ? Math.max(2, Math.floor(emH * 0.5)) : mip.height,
      ));
    }
    this.upMips.push(createTarget(gl, emW, emH));
  }

  private destroyBloomTargets(): void {
    const gl = this.gl;
    const all = [
      ...(this.emissiveTarget ? [this.emissiveTarget] : []),
      ...this.downMips,
      ...this.upMips,
    ];
    for (const t of all) {
      gl.deleteFramebuffer(t.fbo);
      gl.deleteTexture(t.tex);
    }
    this.emissiveTarget = null;
    this.downMips = [];
    this.upMips = [];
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
    for (const item of this.laidOut) {
      const resolved = resolveLineLongNoteUnits(item.line, config);
      layoutLongNotes(item.syllables, resolved.map, item.sweep, manualGlowGlyphs);
      item.unitList = resolved.list;
      item.expansionRows = layoutExpansionRows(item, this.atlas, config);
    }
    return true;
  }

  /**
   * Computes exact kerning positions using measureText(word.slice(0, k))
   * and builds the static GPU Glyph Atlas ONCE.
   */
  public relayout(config: EngineConfig): void {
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

    for (const line of this.lines) {
      const isBacking = line.role === 'backing';
      const isRightAligned = line.alignment ? line.alignment === 'right' : isBacking;
      const fontSize = isBacking ? backingFontSize : leadFontSize;
      const fontWeight = 700;
      const lineHeight = fontSize * (isBacking ? 1.24 : mobileTypography ? 1.25 : 1.18);
      // Leave a small inner margin on phones so the last syllable has room at the wrap edge.
      const maxWidthForLine = isBacking ? maxLineWidth * 0.86 : mobileTypography ? maxLineWidth - 6 : maxLineWidth;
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
          });
        }

        if (chars.length) spans.push({ syl, width: wordW + innerTracking, trailSpace: trail, chars });
      }

      const groups = groupLyricsForWrap(spans);
      const wrapGroups = mobileTypography ? groupMobileWrapItems(groups, ctx, fontSize) : groups;
      const rows = wrapLyricRows(wrapGroups, maxWidthForLine, (last, next) => {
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
      }, mobileTypography ? 10 : Infinity);

      const syllables: LaidOutSyllable[] = [];
      const sweepSpans: SweepSpan[] = [];
      let readingX = 0;
      rows.forEach((row, rIdx) => {
        const baselineY = rIdx * lineHeight + fontSize * 0.88;
        const rowInkWidth = row.totalWidth - (row.items.at(-1)?.trailSpace ?? 0);
        let x = isRightAligned ? backingX - rowInkWidth : leadX;
        // Consecutive wrapped rows share one reading coordinate, regardless of their visual alignment.
        const sweepOffsetX = readingX - x;
        for (const item of row.items) {
          x += item.leadTracking;
          readingX += item.leadTracking;
          syllables.push({
            syl: item.syl,
            x,
            rowY: baselineY,
            sweepOffsetX,
            sweepGlyphOffset: sweepSpans.length - item.chars[0].indexInSyllable,
            width: item.width,
            spaceWidth: item.trailSpace,
            chars: item.chars,
          });
          for (const char of item.chars) {
            const startX = readingX + char.offsetX;
            sweepSpans.push({
              startTime: char.startTime,
              endTime: char.endTime,
              startX,
              endX: startX + char.advance,
            });
          }
          const advance = item.width + item.trailSpace;
          x += advance;
          readingX += advance;
        }
      });

      let lineTotalHeight = Math.max(lineHeight, rows.length * lineHeight);

      // Lay out translation subtitle character-by-character with exact prefix kerning
      const transChars: LaidOutTransChar[] = [];
      if (showTranslation && line.translation) {
        ctx.font = getGlyphFont(transFontSize, 600);
        const wrappedTrans = this.wrapPlainText(ctx, line.translation, maxWidthForLine);
        const transStartY = lineTotalHeight + 6 + transFontSize * 0.85;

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
        lineTotalHeight += 8 + wrappedTrans.length * transLineHeight;
      }

      const sweep = buildLyricSweep(sweepSpans, fontSize);
      layoutLongNotes(syllables, resolved.map, sweep, this.cachedManualGlowGlyphs);
      const vocalStartSec = Math.min(line.startTime, sweep.startTime);
      const vocalEndSec = sweepSpans.reduce((end, span) => Math.max(end, span.endTime), line.endTime);
      const lineIndex = results.length;
      const isIntro = lineIndex === 0;
      if (vocalStartSec - latestVocalEndSec >= (isIntro ? 4 : 5)) {
        interludes.push({
          previousLineIndex: lineIndex - 1,
          nextLineIndex: lineIndex,
          showStart: isIntro ? 0.35 : latestVocalEndSec + 0.65,
          showEnd: vocalStartSec - INTERLUDE_EXIT_LEAD_SEC,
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
        transFontSize,
        transChars,
        expansionRows: [],
        unitList: resolved.list,
      });
      docYs.push(cursorY);

      const gapAfter = isBacking ? (widescreen ? 26 : 22) : (widescreen ? 42 : mobileTypography ? 28 : 34);
      cursorY += lineTotalHeight + gapAfter;
    }

    this.laidOut = results;
    this.interludes = interludes;
    this.lineDocYs = docYs;
    this.interludeLineYs.length = docYs.length;
    this.layoutTimeSec = NaN;
    this.totalContentHeight = cursorY + this.cssHeight * 0.55;

    // Build static High-DPI GPU Glyph Atlas + pre-baked 3-level DOF blur textures ONCE
    this.atlas.build(glyphRequests, mobileTypography);
    for (const item of this.laidOut) item.expansionRows = layoutExpansionRows(item, this.atlas, config);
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

  public findActiveLineIndex(nowSec: number): number {
    if (this.laidOut.length === 0) return 0;

    let activeBacking = -1;
    let nearbyLead = -1;
    let nearbyLine = -1;
    for (let i = 0; i < this.laidOut.length; i++) {
      const item = this.laidOut[i];
      // Hold the scroll on the first singing lead during an overlap.
      if (nowSec >= item.vocalStartSec && nowSec < item.vocalEndSec) {
        if (!item.isBacking) return i;
        if (activeBacking === -1) activeBacking = i;
      }
      if (nowSec >= item.vocalStartSec - VOCAL_FOCUS_LEAD_SEC && nowSec <= item.vocalEndSec + 0.18) {
        nearbyLine = i;
        if (!item.isBacking) nearbyLead = i;
      }
    }
    if (activeBacking !== -1) return activeBacking;
    if (nearbyLead !== -1) return nearbyLead;
    if (nearbyLine !== -1) return nearbyLine;

    for (let i = 0; i < this.laidOut.length; i++) {
      const untilStart = this.laidOut[i].vocalStartSec - nowSec;
      if (untilStart > 0) {
        if (untilStart < 0.45) return i;
        return Math.max(0, i - 1);
      }
    }
    return this.laidOut.length - 1;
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
    const expandCss = dofLevel <= 0.002 ? 1.5 : dofLevel <= 1 ? 10 : dofLevel <= 2 ? 18 : g.padCss;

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
  }): { activeBloomCount: number; bloomSkipped: boolean } {
    const { nowSec, elapsedPerfSec, dtSec, activeLineIndex, scrollEngine, config } = params;
    const gl = this.gl;

    const manualGlowGlyphs = params.manualGlowGlyphs;
    this.syncLongNoteConfig(config, manualGlowGlyphs?.size ? manualGlowGlyphs : undefined);

    // Smooth crossfade palette & highlight color on track switch
    const palAlpha = 1 - Math.exp(-3.4 * Math.min(0.05, Math.max(0.001, dtSec)));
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
    const topBlurStart = edgeTopSolid + EDGE_BLUR_MARGIN;
    const botBlurStart = edgeBotSolid - EDGE_BLUR_MARGIN;
    const maxEdgeBlurPx = Math.max(config.maxDofBlurPx * 1.15, 7.5);
    const lineCount = this.contentWidthPx > 0 ? this.laidOut.length : 0;
    const paddingX = this.paddingX;
    const leadX = this.contentLeftPx + paddingX;
    const backingX = this.contentLeftPx + this.contentWidthPx - paddingX;
    const transOpacity = this.stageLayout?.widescreen ? 0.64 : 0.58;

    let mainCount = 0;
    let emissiveCount = 0;

    // 1. Build GPU instance buffers (pure floating-point math, zero DOM/Canvas text calls!)
    const playbackLayout = this.getPlaybackLayout(nowSec);
    if (playbackLayout.interlude) {
      mainCount = this.appendInterludeDots(mainCount, nowSec, playbackLayout.interlude, states);
    }

    const bloomEnabled = config.bloomIntensity > 0.005;
    const gaussianFalloff = 0.5 / (config.lensSigma * config.lensSigma);
    const { heightEm, maxHeightPx, baseRiseSec, syllableDurationWeight, maxShortNoteRiseSec } = ORDINARY_LYRIC_LIFT;
    const maxExpansionTime = LONG_NOTE_MOTION.deformationDelaySec
      + LONG_NOTE_MOTION.maxRiseSec + LONG_NOTE_MOTION.maxRecoverySec;
    const expansionPreRoll = Math.max(HAN_DEPTH_LEAD_SEC, LONG_NOTE_MOTION.contourLeadSec - LONG_NOTE_MOTION.deformationDelaySec);
    const englishMotion = getEnglishLongNoteMotion(config);
    const mobileExpansion = this.stageLayout?.mobileTypography ?? false;
    const englishSettleTime = Math.max(englishMotion.tailSec * 2.6, englishDepthSettleTime(englishMotion.tailSec));

    for (let i = 0; i < lineCount; i++) {
      const item = this.laidOut[i];
      const st = states[i];
      if (!st) continue;

      if (st.y + item.height < -90 || st.y > this.cssHeight + 100) continue;

      const linePivotX = item.isRightAligned ? backingX : leadX;
      const lineCenterY = st.y + item.height * 0.5;
      // Each singing line retains its own focus independently of the scroll anchor.
      const vocalFocus = smoothstep01(1 + (nowSec - item.vocalStartSec) / VOCAL_FOCUS_LEAD_SEC) *
        (1 - smoothstep01((nowSec - item.vocalEndSec) / VOCAL_FOCUS_RELEASE_SEC));
      let edgeBlurPx = 0;
      if (!isBrowsing && i !== activeLineIndex) {
        const yNorm = lineCenterY / this.cssHeight;
        const top = clamp01((topBlurStart - yNorm) / (topBlurStart - edgeTopStart));
        const bottom = clamp01((yNorm - botBlurStart) / (edgeBotEnd - botBlurStart));
        const edge = Math.max(top, bottom);
        edgeBlurPx = edge * edge * (3 - 2 * edge) * maxEdgeBlurPx;
      }
      const effectiveBlur = Math.max(st.blur, edgeBlurPx) * (1 - vocalFocus);
      const dofLevel = Math.max(0, Math.min(3, effectiveBlur / DOF_PX_PER_LEVEL));

      const releaseWindow = Math.max(1.8, config.releaseTailSec * 2.4);
      const isLineNearPlayback =
        i === activeLineIndex ||
        (nowSec >= item.vocalStartSec - 0.3 && nowSec <= item.vocalEndSec + releaseWindow);
      const lineAlpha = st.opacity + (1 - st.opacity) * vocalFocus;
      const lineScale = st.scale + (1 - st.scale) * vocalFocus;
      const showGlow = bloomEnabled && (isLineNearPlayback || isBrowsing || st.blur < DOF_PX_PER_LEVEL * 0.25);
      const showExpansion = item.expansionRows.length > 0 &&
        nowSec >= item.vocalStartSec - expansionPreRoll && nowSec < item.vocalEndSec + maxExpansionTime;
      const showEnglishWave = item.expansionRows.length > 0 &&
        nowSec >= item.vocalStartSec - ENGLISH_DEPTH_LEAD_SEC && nowSec < item.vocalEndSec + englishSettleTime;
      const ordinaryLiftPx = Math.min(item.fontSize * heightEm, maxHeightPx);
      if (showExpansion || showEnglishWave) {
        sampleExpansionRows(item.expansionRows, nowSec, config, englishMotion, this.englishWaveFrame, this.englishDepthFrame,
          showExpansion, showEnglishWave, mobileExpansion, ordinaryLiftPx);
      }

      // The dim part of a glyph follows the continuous focus animation across the
      // sweep handoff. Keep the previous endpoints for pending and fully focused text.
      const baseAlpha = Math.min(0.52 * lineAlpha, 0.17 + 0.17 * lineAlpha);
      const releaseFade = smoothstep01((nowSec - item.vocalEndSec) / releaseWindow);
      const focusHold = Math.min(1, Math.max(0, (lineAlpha - 0.76) / 0.24));
      const sweepWeight = 1 - releaseFade * (1 - focusHold);
      const showSweep = nowSec >= item.sweep.startTime && sweepWeight > 0;
      if (showSweep) updateLyricSweep(item.sweep, nowSec);
      const hiAlpha = baseAlpha + (0.99 * lineAlpha - baseAlpha) * sweepWeight;
      let currentUnit: LaidOutLongNote | undefined;
      for (const s of item.syllables) {
        const baseBaselineY = st.y + s.rowY;

        for (const ch of s.chars) {
          const g = this.atlas.get(ch.char, item.fontSize, item.fontWeight);
          if (!g) continue;

          const charPenX = s.x + ch.offsetX;
          const sweepRun = item.sweep.runs[item.sweep.glyphRuns[s.sweepGlyphOffset + ch.indexInSyllable]];
          const runFrontX = sweepRun.frontX;

          let baseEmission = 0;
          let peakEmission = 0;
          const sweepFrontX = showSweep ? runFrontX : null;
          const effect = ch.longNote;
          const english = Boolean(effect?.unit.englishWave);
          const expansion = (english ? showEnglishWave : showExpansion) ? effect : undefined;
          const glyphScale = expansion?.frameScale ?? 1;
          const depthPx = expansion?.frameDepthPx ?? 0;
          const shiftX = expansion?.frameShiftX ?? 0;
          const contourPx = expansion?.frameContour ?? 0;
          const bounds = expansion ? g.textBounds : undefined;
          // Cancel the part of perspective growth that would push the lower edge down.
          // The remaining lift is a real gap above the glyph's resting ink baseline.
          const hasPerspective = hasGlyphDepth(expansion);
          const lowerGrowth = hasPerspective && bounds && expansion && expansion.inkWidth > 0
            ? (bounds.bottom - bounds.top) * 0.5 * expansion.frameExtraWidth / expansion.inkWidth
            : 0;
          let liftY = (expansion?.frameLiftY ?? 0) - lowerGrowth;
          if (!expansion && nowSec >= ch.startTime) {
            // This also holds the settled height after a long-note animation ends.
            const duration = ch.endTime - ch.startTime;
            const riseSec = Math.max(duration, Math.min(maxShortNoteRiseSec, baseRiseSec + duration * syllableDurationWeight));
            liftY = -ordinaryLiftPx * smoothstep01((nowSec - ch.startTime) / riseSec);
          }
          const anchorX = charPenX + (bounds ? (bounds.left + bounds.right) * 0.5 : ch.advance * 0.5);
          const anchorY = bounds
            ? baseBaselineY + (hasPerspective ? (bounds.top + bounds.bottom) * 0.5 : bounds.bottom)
            : baseBaselineY;
          if (showGlow && sweepFrontX !== null && effect) {
            const inkStartX = charPenX - g.bearingLeft + s.sweepOffsetX;
            if (english) {
              if (showEnglishWave && runFrontX > sweepRun.anchors[0].x && inkStartX < sweepFrontX + item.sweep.feather) {
                const glow = effect.frameGlow * lineAlpha;
                baseEmission = 0.28 * glow;
                peakEmission = 0.68 * sweepWeight * glow;
              }
            } else if (runFrontX > sweepRun.anchors[0].x && inkStartX < sweepFrontX + item.sweep.feather) {
              const envelope = sampleLongNoteGlowEnvelope(effect.unit, nowSec, config.unitReleaseSec);
              const hanEnvelope = effect.hanDepth ? sampleHanGlow(effect.hanDepth, nowSec, config.unitReleaseSec) : 0;
              if (envelope > 0 || hanEnvelope > 0) {
                if (effect.unit !== currentUnit) {
                  currentUnit = effect.unit;
                  sampleDampedLensCursor(currentUnit.lensPath, nowSec, this.dampedLensCursor);
                }
                const weight = sampleLongNoteLensWeight(effect.index, this.dampedLensCursor, gaussianFalloff);
                // Keep the moving lens and add a soft per-glyph tail inside the same bloom pass.
                baseEmission = (LONG_NOTE_MOTION.baseGlow * envelope + 0.115 * hanEnvelope) * lineAlpha;
                peakEmission = (LONG_NOTE_MOTION.lensGlow * weight * envelope +
                  (0.105 + 0.085 * weight) * hanEnvelope * sweepWeight) * lineAlpha;
              }
            }
          }

          const glowStrength = clamp01((baseEmission + peakEmission) * 1.6);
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
            contourPx,
            glowStrength,
            depthPx,
            shiftX
          );

          // Pack the veil and tighter lens highlight into the same emissive batch.
          if (baseEmission + peakEmission > 0.001) {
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
              baseEmission,
              peakEmission,
              0.0,
              item.sweep.feather,
              1.0,
              s.sweepOffsetX,
              0,
              0,
              depthPx,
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
          const ty = st.y + tc.y;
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
    if (isBrowsing && lineCount > 0 && states.length > 0) {
      mainCount = this.appendBrowseScrollbar(mainCount, states, playbackLayout.focus?.gapPx ?? 0);
    }

    // =========================================================================
    // PASS 1 (Optional — Skipped completely when emissiveCount === 0!):
    // Direct GPU Emissive FBO + 4-Level Dual-Kawase Pyramid
    // =========================================================================
    const bloomSkipped = emissiveCount === 0 || !bloomEnabled || !this.emissiveTarget ||
      this.downMips.length !== this.bloomLevels || this.upMips.length !== this.bloomLevels;
    if (!bloomSkipped && this.emissiveTarget) {
      // 1a. Render glowing characters directly into half-res emissive FBO
      gl.bindFramebuffer(gl.FRAMEBUFFER, this.emissiveTarget.fbo);
      gl.viewport(0, 0, this.emissiveTarget.width, this.emissiveTarget.height);
      gl.clearColor(0, 0, 0, 0);
      gl.clear(gl.COLOR_BUFFER_BIT);

      gl.enable(gl.BLEND);
      gl.blendFunc(gl.ONE, gl.ONE);

      this.drawGlyphInstances(
        this.emissiveInstances,
        emissiveCount,
        edgeTopStart,
        edgeTopSolid,
        edgeBotSolid,
        edgeBotEnd
      );

      // 1b. Dual-Kawase Downsample (GPU-to-GPU)
      gl.disable(gl.BLEND);
      gl.bindVertexArray(this.fullscreenVao);
      gl.useProgram(this.downProg);
      gl.uniform1i(this.uDownTex, 0);
      gl.activeTexture(gl.TEXTURE0);

      let prevTex = this.emissiveTarget.tex;
      let prevW = this.emissiveTarget.width;
      let prevH = this.emissiveTarget.height;
      const baseOffset = Math.max(0.35, config.bloomRadius);

      for (let i = 0; i < this.downMips.length; i++) {
        const dst = this.downMips[i];
        gl.bindFramebuffer(gl.FRAMEBUFFER, dst.fbo);
        gl.viewport(0, 0, dst.width, dst.height);
        gl.bindTexture(gl.TEXTURE_2D, prevTex);
        gl.uniform2f(this.uDownHalfPixel, 0.5 / prevW, 0.5 / prevH);
        gl.uniform1f(this.uDownOffset, baseOffset * (0.9 + i * 0.16));
        gl.drawArrays(gl.TRIANGLES, 0, 3);
        prevTex = dst.tex;
        // Preserve the original screen-space tap distance through the wider blur chain.
        prevW = Math.max(2, Math.floor(prevW * 0.5));
        prevH = Math.max(2, Math.floor(prevH * 0.5));
      }

      // 1c. Dual-Kawase Upsample (GPU-to-GPU)
      gl.useProgram(this.upProg);
      gl.uniform1i(this.uUpTex, 0);
      for (let i = 0; i < this.upMips.length; i++) {
        const dst = this.upMips[i];
        gl.bindFramebuffer(gl.FRAMEBUFFER, dst.fbo);
        gl.viewport(0, 0, dst.width, dst.height);
        gl.bindTexture(gl.TEXTURE_2D, prevTex);
        gl.uniform2f(this.uUpHalfPixel, 0.5 / prevW, 0.5 / prevH);
        const upLevel = i + (4 - this.bloomLevels);
        // A wider first tent replaces the dropped deepest down/up pair on mobile.
        const offset = this.mobileGpu && i === 0
          ? Math.hypot(1.4, baseOffset * 2.7)
          : baseOffset * (1.05 - upLevel * 0.08);
        gl.uniform1f(this.uUpOffset, offset);
        gl.drawArrays(gl.TRIANGLES, 0, 3);
        prevTex = dst.tex;
        prevW = dst.width;
        prevH = dst.height;
      }
    }

    // =========================================================================
    // PASS 2: Single Synchronized Main Screen Composition
    // =========================================================================
    // 2a. Composite the cached fluid mesh before layering bloom and lyrics.
    this.drawFluidBackground(elapsedPerfSec, config);

    // 2b. Additive Optical Bloom Composite (frame-locked to lyrics, zero stutter!)
    if (!bloomSkipped) {
      gl.enable(gl.BLEND);
      gl.blendFunc(gl.ONE, gl.ONE);
      gl.useProgram(this.bloomCompProg);
      gl.bindVertexArray(this.fullscreenVao);

      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, this.downMips[0].tex);
      gl.uniform1i(this.uCompTight, 0);

      gl.activeTexture(gl.TEXTURE1);
      gl.bindTexture(gl.TEXTURE_2D, this.upMips[this.upMips.length - 1].tex);
      gl.uniform1i(this.uCompWide, 1);

      gl.uniform1f(this.uCompIntensity, config.bloomIntensity);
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

    return {
      activeBloomCount: emissiveCount,
      bloomSkipped,
    };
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
    states: readonly LineSpringState[]
  ): number {
    const dot = this.atlas.getSpecial('__DOT__');
    if (!dot) return count;
    const { previousLineIndex, nextLineIndex, showStart, showEnd } = interlude;
    const nextLine = states[nextLineIndex];
    if (!nextLine) return count;

    const span = showEnd - showStart;
    const progress = Math.max(0, Math.min(1, (nowSec - showStart) / span));

    const fadeOut = smoothstep01((showEnd - nowSec) / 0.38);
    if (fadeOut <= 0.005) return count;

    const previousLine = states[previousLineIndex];
    const anchorY = previousLine
      ? (previousLine.y + this.laidOut[previousLineIndex].height + nextLine.y) * 0.5
      : nextLine.y - (this.stageLayout?.widescreen ? 54 : 44);
    const startX = this.contentLeftPx + this.paddingX;

    let c = count;
    for (let d = 0; d < 3; d++) {
      const fadeIn = smoothstep01((nowSec - showStart - d * 0.045) / 0.34);
      if (fadeIn <= 0.005) continue;
      const lit = smoothstep01((progress - d / 3) * 4.4);
      const size = 11.2 * (0.79 + 0.21 * fadeIn) * (0.90 + 0.10 * fadeOut);
      const alpha = (0.24 + 0.70 * lit) * fadeIn * fadeOut;
      const x = startX + d * 21 + (11.2 - size) * 0.5;
      c = this.pushInstance(
        this.mainInstances,
        c,
        x,
        anchorY - size * 0.5 + (1 - fadeIn) * 5,
        size,
        size,
        dot.inkU0,
        dot.inkV0,
        dot.inkU1,
        dot.inkV1,
        0,
        alpha,
        alpha,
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
    this.destroyBloomTargets();
    this.destroyFluidTarget();
    this.atlas.destroy();
    this.measureCtx.canvas.width = 0;
    this.measureCtx.canvas.height = 0;
    gl.deleteProgram(this.fluidProg);
    gl.deleteProgram(this.fluidCompositeProg);
    gl.deleteProgram(this.glyphProg);
    gl.deleteProgram(this.downProg);
    gl.deleteProgram(this.upProg);
    gl.deleteProgram(this.bloomCompProg);
    gl.deleteVertexArray(this.fullscreenVao);
    gl.deleteVertexArray(this.glyphVao);
    gl.deleteBuffer(this.quadVbo);
    gl.deleteBuffer(this.instanceVbo);
  }
}
