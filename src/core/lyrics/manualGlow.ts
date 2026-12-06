import type { LyricLine, LyricSyllable } from './types';

export interface ManualGlowMark {
  lineKey: string;
  phrase: string;
}

interface ManualGlowOccurrence {
  line: LyricLine;
  text: string;
  index: number;
}

export interface ManualGlowLine {
  text: string;
  occurrences: ManualGlowOccurrence[];
}

type MarkedGlyphs = true | ReadonlySet<number>;
export type ManualGlowGlyphs = ReadonlyMap<LyricSyllable, MarkedGlyphs>;
type TrackMarks = Partial<Record<string, ManualGlowMark[]>>;

const STORAGE_KEY = 'lyric-lab.manual-glow';
const TEXT_KEY_PREFIX = 'text:';
export const EMPTY_MANUAL_GLOW_MARKS: readonly ManualGlowMark[] = [];

function syllableText(syllable: LyricSyllable): string {
  return syllable.text + (syllable.hasTrailingSpace ? ' ' : '');
}

export function normalizeManualGlowText(text: string, offsets?: number[]): string {
  return text.replace(/\s+|\S/gu, (token, offset: number) => {
    let normalized = token;
    if (/^\s/u.test(token)) {
      const end = offset + token.length;
      if (!offset || end === text.length ||
          (/\p{Script=Han}$/u.test(text.slice(0, offset)) && /^\p{Script=Han}/u.test(text.slice(end)))) {
        return '';
      }
      normalized = ' ';
    }
    if (offsets) {
      for (let i = 0; i < normalized.length; i++) offsets.push(offset + i);
    }
    return normalized;
  });
}

export function getManualGlowLines(lines: readonly LyricLine[]): ReadonlyMap<string, ManualGlowLine> {
  const choices = new Map<string, ManualGlowLine>();
  lines.forEach((line, index) => {
    if (line.id.startsWith('placeholder-')) return;
    const text = line.syllables.map(syllableText).join('');
    const normalized = normalizeManualGlowText(text);
    if (!normalized) return;
    const key = TEXT_KEY_PREFIX + normalized;
    let choice = choices.get(key);
    if (!choice) {
      choice = { text: text.trim(), occurrences: [] };
      choices.set(key, choice);
    }
    choice.occurrences.push({ line, text, index });
  });
  return choices;
}

function markOccurrence(
  glyphs: Map<LyricSyllable, MarkedGlyphs>,
  { line, text }: ManualGlowOccurrence,
  phrase: string
): void {
  if (!phrase) {
    for (const syllable of line.syllables) glyphs.set(syllable, true);
    return;
  }

  const sourceOffsets: number[] = [];
  const normalized = normalizeManualGlowText(text, sourceOffsets);
  const characterOffsets = new Set<number>();
  for (let start = normalized.indexOf(phrase); start >= 0; start = normalized.indexOf(phrase, start + 1)) {
    for (let offset = start; offset < start + phrase.length; offset++) characterOffsets.add(sourceOffsets[offset]);
  }
  if (!characterOffsets.size) return;

  let offset = 0;
  for (const syllable of line.syllables) {
    const existing = glyphs.get(syllable);
    if (existing !== true) {
      const indices = new Set(existing);
      let position = offset;
      Array.from(syllable.text).forEach((char, index) => {
        if (characterOffsets.has(position)) indices.add(index);
        position += char.length;
      });
      if (indices.size) glyphs.set(syllable, indices);
    }
    offset += syllableText(syllable).length;
  }
}

export function resolveManualGlowGlyphs(
  choices: ReadonlyMap<string, ManualGlowLine>,
  marks: readonly ManualGlowMark[]
): ManualGlowGlyphs {
  const glyphs = new Map<LyricSyllable, MarkedGlyphs>();
  for (const { lineKey, phrase } of marks) {
    const choice = choices.get(lineKey);
    if (!choice) continue;
    const normalizedPhrase = normalizeManualGlowText(phrase);
    for (const occurrence of choice.occurrences) {
      markOccurrence(glyphs, occurrence, normalizedPhrase);
    }
  }
  return glyphs;
}

function upgradeLineKey(key: string): string {
  if (key.startsWith(TEXT_KEY_PREFIX)) return key;
  try {
    // Former keys stored the role, line text, and which repeat was selected.
    const [identity] = JSON.parse(key);
    const [, text] = JSON.parse(identity);
    return typeof text === 'string' ? TEXT_KEY_PREFIX + normalizeManualGlowText(text) : key;
  } catch {
    return key;
  }
}

export function decodeManualGlowMarks(value: unknown): TrackMarks {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return {};
  return Object.fromEntries(Object.entries(value).flatMap(([key, entries]) => {
    if (!Array.isArray(entries)) return [];
    const marks = new Map<string, ManualGlowMark>();
    for (const mark of entries) {
      if (typeof mark?.lineKey !== 'string' || typeof mark?.phrase !== 'string') continue;
      const lineKey = upgradeLineKey(mark.lineKey);
      const phrase = normalizeManualGlowText(mark.phrase);
      marks.set(JSON.stringify([lineKey, phrase]), { lineKey, phrase });
    }
    return [[key, [...marks.values()]]];
  }));
}

export function readManualGlowMarks(): TrackMarks {
  try {
    return decodeManualGlowMarks(JSON.parse(localStorage.getItem(STORAGE_KEY) ?? '{}'));
  } catch {
    return {};
  }
}

export function saveManualGlowMarks(marks: TrackMarks): void {
  try {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(marks));
  } catch {
    // Editing stays available when browser storage is restricted or full.
  }
}
