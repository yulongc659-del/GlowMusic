import * as OpenCC from 'opencc-js';
import type { ManualGlowGlyphs } from './manualGlow';
import type { LyricLine, LyricSyllable } from './types';

export type ChineseScriptMode = 'original' | 'simplified' | 'traditional';

const STORAGE_KEY = 'glow-music.track-chinese-script.v1';

let toSimplifiedFn: ((text: string) => string) | null = null;
let toTraditionalFn: ((text: string) => string) | null = null;

function getToSimplified(): (text: string) => string {
  if (!toSimplifiedFn) {
    toSimplifiedFn = OpenCC.Converter({ from: 't', to: 'cn' });
  }
  return toSimplifiedFn;
}

function getToTraditional(): (text: string) => string {
  if (!toTraditionalFn) {
    toTraditionalFn = OpenCC.Converter({ from: 'cn', to: 'tw' });
  }
  return toTraditionalFn;
}

export function containsJapaneseKana(text: string): boolean {
  return /[\u3040-\u309F\u30A0-\u30FF\u31F0-\u31FF]/.test(text);
}

export function convertChineseScript(
  text: string,
  mode: ChineseScriptMode,
  protectJapanese = true
): string {
  if (!text || mode === 'original') return text;
  if (protectJapanese && containsJapaneseKana(text)) return text;
  return mode === 'simplified' ? getToSimplified()(text) : getToTraditional()(text);
}

export function nextChineseScriptMode(mode: ChineseScriptMode): ChineseScriptMode {
  if (mode === 'original') return 'simplified';
  if (mode === 'simplified') return 'traditional';
  return 'original';
}

export function scriptModeShortLabel(mode: ChineseScriptMode): string {
  if (mode === 'simplified') return '简';
  if (mode === 'traditional') return '繁';
  return '原';
}

export function scriptModeTooltip(mode: ChineseScriptMode): string {
  if (mode === 'simplified') return '繁简转换：已转为简体中文（点击切换繁体）';
  if (mode === 'traditional') return '繁简转换：已转为繁體中文（点击恢复原样）';
  return '繁简转换：保持原样（点击转为简体）';
}

export function loadTrackScriptModes(): Record<string, ChineseScriptMode> {
  try {
    const raw = window.localStorage.getItem(STORAGE_KEY);
    if (!raw) return {};
    const parsed = JSON.parse(raw);
    return parsed && typeof parsed === 'object' ? parsed : {};
  } catch {
    return {};
  }
}

export function saveTrackScriptModes(map: Record<string, ChineseScriptMode>): void {
  try {
    window.localStorage.setItem(STORAGE_KEY, JSON.stringify(map));
  } catch {
    // ignore quota errors
  }
}

/**
 * 整句上下文繁简转换并按字数 1:1 切回逐字音节，完整保留 TTML 时间轴、对唱与手动高光引用
 */
export function convertLyricsWithScript(
  lines: LyricLine[],
  mode: ChineseScriptMode,
  manualGlowGlyphs?: ManualGlowGlyphs
): { lines: LyricLine[]; manualGlowGlyphs?: ManualGlowGlyphs } {
  if (mode === 'original' || lines.length === 0) {
    return { lines, manualGlowGlyphs };
  }

  const nextGlowMap = manualGlowGlyphs
    ? new Map<LyricSyllable, NonNullable<ReturnType<ManualGlowGlyphs['get']>>>()
    : undefined;

  const convertedLines = lines.map((line) => {
    const fullText = line.syllables.map((s) => s.text).join('');
    const skipOriginal = containsJapaneseKana(fullText);

    let nextSyllables: LyricSyllable[] = line.syllables;
    if (!skipOriginal && fullText.length > 0) {
      const convertedFull = convertChineseScript(fullText, mode, false);
      const origChars = Array.from(fullText);
      const convChars = Array.from(convertedFull);

      if (origChars.length === convChars.length) {
        let cursor = 0;
        nextSyllables = line.syllables.map((syl) => {
          const len = Array.from(syl.text).length;
          const nextText = convChars.slice(cursor, cursor + len).join('');
          cursor += len;
          const cloned: LyricSyllable = { ...syl, text: nextText };
          if (nextGlowMap && manualGlowGlyphs?.has(syl)) {
            nextGlowMap.set(cloned, manualGlowGlyphs.get(syl)!);
          }
          return cloned;
        });
      } else {
        nextSyllables = line.syllables.map((syl) => {
          const cloned: LyricSyllable = { ...syl, text: convertChineseScript(syl.text, mode, false) };
          if (nextGlowMap && manualGlowGlyphs?.has(syl)) {
            nextGlowMap.set(cloned, manualGlowGlyphs.get(syl)!);
          }
          return cloned;
        });
      }
    } else if (nextGlowMap && manualGlowGlyphs) {
      for (const syl of line.syllables) {
        if (manualGlowGlyphs.has(syl)) {
          nextGlowMap.set(syl, manualGlowGlyphs.get(syl)!);
        }
      }
    }

    const nextTranslation = line.translation
      ? convertChineseScript(line.translation, mode, true)
      : line.translation;

    return {
      ...line,
      syllables: nextSyllables,
      translation: nextTranslation,
    };
  });

  return { lines: convertedLines, manualGlowGlyphs: nextGlowMap };
}
