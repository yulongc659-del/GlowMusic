import type { ManualGlowGlyphs } from './manualGlow';
import type { LyricLine, LyricSyllable } from './types';

export type ChineseScriptMode = 'original' | 'simplified' | 'traditional';

const STORAGE_KEY = 'glow-music.track-chinese-script.v1';

let openccModule: typeof import('opencc-js') | null = null;
let openccLoadPromise: Promise<typeof import('opencc-js')> | null = null;
let toSimplifiedFn: ((text: string) => string) | null = null;
let toTraditionalFn: ((text: string) => string) | null = null;

function resolveOpenCcConverter(
  mod: typeof import('opencc-js') | null
): typeof import('opencc-js').Converter | null {
  if (!mod) return null;
  if (typeof mod.Converter === 'function') return mod.Converter;
  const fallback = (mod as unknown as { default?: { Converter?: typeof import('opencc-js').Converter } }).default;
  return typeof fallback?.Converter === 'function' ? fallback.Converter : null;
}

/** 按需动态加载 opencc-js 辞典（移出 Web 首屏包，节省 ~1.2MB 首屏体积） */
export async function ensureChineseScriptLoaded(): Promise<void> {
  if (resolveOpenCcConverter(openccModule)) return;
  if (!openccLoadPromise) {
    openccLoadPromise = import('opencc-js')
      .then((mod) => {
        openccModule = mod;
        return mod;
      })
      .catch((err) => {
        openccLoadPromise = null;
        throw err;
      });
  }
  await openccLoadPromise;
}

export function isChineseScriptLoaded(): boolean {
  return resolveOpenCcConverter(openccModule) !== null;
}

function getToSimplified(): ((text: string) => string) | null {
  const Converter = resolveOpenCcConverter(openccModule);
  if (!Converter) return null;
  if (!toSimplifiedFn) {
    toSimplifiedFn = Converter({ from: 't', to: 'cn' });
  }
  return toSimplifiedFn;
}

function getToTraditional(): ((text: string) => string) | null {
  const Converter = resolveOpenCcConverter(openccModule);
  if (!Converter) return null;
  if (!toTraditionalFn) {
    toTraditionalFn = Converter({ from: 'cn', to: 'tw' });
  }
  return toTraditionalFn;
}

export function containsJapaneseKana(text: string): boolean {
  return /[\u3040-\u309F\u30A0-\u30FF\u31F0-\u31FF]/.test(text);
}

/**
 * 判定整首歌是否以日语为主（含假名行占比 >= 15%）。
 * 日语歌曲中的纯汉字歌词行（如「永遠」「約束」「世界」）也应整首跳过中文繁简转换，
 * 避免日文新字体被误转为台湾繁体或大陆简体；中文翻译行仍正常转换。
 */
export function isPredominantlyJapaneseLyrics(lines: LyricLine[]): boolean {
  let nonEmpty = 0;
  let kanaLines = 0;
  for (const line of lines) {
    const text = line.syllables.map((s) => s.text).join('').trim();
    if (!text) continue;
    nonEmpty += 1;
    if (containsJapaneseKana(text)) kanaLines += 1;
  }
  return nonEmpty > 0 && kanaLines / nonEmpty >= 0.15;
}

export function convertChineseScript(
  text: string,
  mode: ChineseScriptMode,
  protectJapanese = true
): string {
  if (!text || mode === 'original') return text;
  if (protectJapanese && containsJapaneseKana(text)) return text;
  const fn = mode === 'simplified' ? getToSimplified() : getToTraditional();
  return fn ? fn(text) : text;
}

export function nextChineseScriptMode(mode: ChineseScriptMode): ChineseScriptMode {
  if (mode === 'original') return 'traditional';
  if (mode === 'traditional') return 'simplified';
  return 'original';
}

export function scriptModeShortLabel(mode: ChineseScriptMode): string {
  if (mode === 'simplified') return '简';
  if (mode === 'traditional') return '繁';
  return '原';
}

export function scriptModeTooltip(mode: ChineseScriptMode): string {
  if (mode === 'traditional') return '繁简转换：已转为繁體中文（点击切换简体）';
  if (mode === 'simplified') return '繁简转换：已转为简体中文（点击恢复原样）';
  return '繁简转换：保持原样（点击转为繁體）';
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

  const protectWholeSongOriginal = isPredominantlyJapaneseLyrics(lines);

  const convertedLines = lines.map((line) => {
    const fullText = line.syllables.map((s) => s.text).join('');
    const skipOriginal = protectWholeSongOriginal || containsJapaneseKana(fullText);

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
