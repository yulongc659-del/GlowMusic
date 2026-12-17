import { beginStageMeasure, endStageMeasure } from '../stagePerformance';
import type { LangTag, LyricLine, LyricRole, LyricSyllable, LyricTrack } from './types';

const CJK_REGEX = /[\u3400-\u9FFF\uF900-\uFAFF]/;
const LATIN_REGEX = /[A-Za-z0-9]/;
const SPACE_DELIMITED_OTHER_REGEX =
  /[\p{Script=Hangul}\p{Script=Cyrillic}\p{Script=Greek}\p{Script=Armenian}\p{Script=Georgian}\p{Script=Hebrew}\p{Script=Arabic}]/u;

export function containsSpaceDelimitedOther(text: string): boolean {
  return SPACE_DELIMITED_OTHER_REGEX.test(text);
}

export function detectLang(text: string): LangTag {
  const trimmed = text.trim();
  if (!trimmed) return 'other';
  if (CJK_REGEX.test(trimmed)) return 'zh';
  if (LATIN_REGEX.test(trimmed)) return 'en';
  return 'other';
}

function preserveLeadingEnglishSpace(syllables: LyricSyllable[], text: string): void {
  const previous = syllables.at(-1);
  if (
    previous &&
    (previous.lang === 'en' || containsSpaceDelimitedOther(previous.text)) &&
    /^\s/u.test(text)
  ) {
    previous.hasTrailingSpace = true;
  }
}

function parseClockTimeOptional(raw: string | null | undefined): number | null {
  if (!raw) return null;
  const s = raw.trim();
  if (!s) return null;
  if (/^\d+(\.\d+)?s$/i.test(s)) return parseFloat(s);
  if (/^\d+(\.\d+)?ms$/i.test(s)) return parseFloat(s) * 0.001;
  const parts = s.split(':').map((p) => parseFloat(p));
  if (parts.some((n) => Number.isNaN(n))) return null;
  if (parts.length === 3) return parts[0] * 3600 + parts[1] * 60 + parts[2];
  if (parts.length === 2) return parts[0] * 60 + parts[1];
  return Number.isFinite(parts[0]) ? parts[0] : null;
}

function parseClockTime(raw: string | null | undefined): number {
  return parseClockTimeOptional(raw) ?? 0;
}

function elementsByLocalName(root: Document | Element, localName: string): Element[] {
  const target = localName.toLowerCase();
  const suffix = `:${target}`;
  const all = root.getElementsByTagName('*');
  const out: Element[] = [];
  for (let i = 0; i < all.length; i++) {
    const el = all[i];
    const ln = (el.localName || '').toLowerCase();
    const tn = (el.tagName || '').toLowerCase();
    if (ln === target || tn === target || tn.endsWith(suffix)) {
      out.push(el);
    }
  }
  return out;
}

function isLocalName(el: Element, localName: string): boolean {
  const target = localName.toLowerCase();
  const ln = (el.localName || '').toLowerCase();
  const tn = (el.tagName || '').toLowerCase();
  return ln === target || tn === target || tn.endsWith(`:${target}`);
}

function directTextContent(el: Element): string {
  let out = '';
  for (let i = 0; i < el.childNodes.length; i++) {
    const node = el.childNodes[i];
    if (node.nodeType === Node.TEXT_NODE || node.nodeType === Node.CDATA_SECTION_NODE) {
      out += node.textContent || '';
    }
  }
  return out;
}

/**
 * Splits a plain text line into syllables with evenly interpolated times
 * (used as fallback when a file is line-synced LRC without per-word timings).
 */
function splitLineEvenly(
  text: string,
  lineStart: number,
  lineEnd: number,
  lineId: string
): LyricSyllable[] {
  const dur = Math.max(0.25, lineEnd - lineStart);
  const tokens: { text: string; hasTrailingSpace: boolean; lang: LangTag }[] = [];

  // Tokenize into CJK individual characters and Latin/word chunks
  const regex = /([\u3400-\u9FFF\uF900-\uFAFF])|([A-Za-z0-9'’-]+)|([^\s\u3400-\u9FFF\uF900-\uFAFFA-Za-z0-9'’-]+)|(\s+)/g;
  let match: RegExpExecArray | null;
  while ((match = regex.exec(text)) !== null) {
    if (match[4]) {
      if (tokens.length > 0) tokens[tokens.length - 1].hasTrailingSpace = true;
    } else {
      const tok = match[0];
      tokens.push({ text: tok, hasTrailingSpace: false, lang: detectLang(tok) });
    }
  }

  if (tokens.length === 0) return [];
  const totalWeight = tokens.reduce((acc, t) => acc + (t.lang === 'zh' ? 1.0 : Math.max(0.9, t.text.length * 0.35)), 0);
  let cursor = lineStart;

  return tokens.map((t, idx) => {
    const w = t.lang === 'zh' ? 1.0 : Math.max(0.9, t.text.length * 0.35);
    const slice = (dur * w) / totalWeight;
    const startTime = cursor;
    const endTime = idx === tokens.length - 1 ? lineEnd : cursor + slice;
    cursor = endTime;
    return {
      id: `${lineId}-s${idx}`,
      text: t.text,
      startTime,
      endTime,
      lang: t.lang,
      hasTrailingSpace: t.hasTrailingSpace,
    };
  });
}

/**
 * Parses Apple Music / AMLL standard TTML files.
 */
export function parseTTML(xmlText: string): LyricLine[] {
  const parser = new DOMParser();
  const doc = parser.parseFromString(xmlText, 'application/xml');
  const pNodes = elementsByLocalName(doc, 'p');
  const lines: LyricLine[] = [];

  const getAttr = (el: Element, localName: string): string | null => {
    for (let i = 0; i < el.attributes.length; i++) {
      const a = el.attributes[i];
      if (a.localName === localName || a.name === localName || a.name.endsWith(`:${localName}`)) {
        return a.value;
      }
    }
    return null;
  };

  // Parse Apple Music iTunesMetadata <translations><translation><text for="L1">...</text>
  // Supports both unprefixed and namespace-prefixed tags (e.g. <itunes:translation><itunes:text>).
  const itunesTranslations = new Map<string, string>();
  const translationBlocks = elementsByLocalName(doc, 'translation');
  if (translationBlocks.length > 0) {
    const preferred =
      translationBlocks.find((el) => /^zh/i.test(getAttr(el, 'lang') || '')) || translationBlocks[0];
    const textNodes = elementsByLocalName(preferred, 'text');
    for (const tn of textNodes) {
      const forKey = getAttr(tn, 'for');
      const txt = (tn.textContent || '').trim();
      if (forKey && txt) {
        itunesTranslations.set(forKey, txt);
      }
    }
  }

  pNodes.forEach((p, idx) => {
    const beginOpt = parseClockTimeOptional(getAttr(p, 'begin'));
    const endOpt = parseClockTimeOptional(getAttr(p, 'end'));
    const begin = beginOpt ?? 0;
    const end = endOpt ?? 0;
    const itunesKey = getAttr(p, 'key') || '';
    const agent = (getAttr(p, 'agent') || '').toLowerCase();
    const roleAttr = (getAttr(p, 'role') || '').toLowerCase();
    const role: LyricRole =
      roleAttr.includes('x-bg') || agent.includes('bg') ? 'backing' : 'lead';

    let translation: string | undefined = itunesKey ? itunesTranslations.get(itunesKey) : undefined;
    const syllables: LyricSyllable[] = [];
    const spans = Array.from(p.children).filter((c) => isLocalName(c, 'span'));
    let bgSeq = 0;

    if (spans.length > 0) {
      spans.forEach((span, sIdx) => {
        const sRole = (getAttr(span, 'role') || '').toLowerCase();
        if (sRole === 'x-translation') {
          const inlineTrans = (span.textContent || '').trim();
          if (inlineTrans) {
            translation = inlineTrans;
          }
          return;
        }
        if (sRole === 'x-roman') return;

        // Handle nested backing-vocal span inside lead <p>
        if (sRole === 'x-bg') {
          const curBgSeq = bgSeq++;
          const bgBegin = parseClockTimeOptional(getAttr(span, 'begin')) ?? begin;
          const bgEnd = parseClockTimeOptional(getAttr(span, 'end')) ?? end;
          const bgSpans = Array.from(span.children).filter((c) => isLocalName(c, 'span'));
          const bgSyllables: LyricSyllable[] = [];
          let bgTrans: string | undefined;

          if (bgSpans.length > 0) {
            bgSpans.forEach((bs, bIdx) => {
              const bsRole = (getAttr(bs, 'role') || '').toLowerCase();
              if (bsRole === 'x-translation') {
                const bt = (bs.textContent || '').trim();
                if (bt) bgTrans = bt;
                return;
              }
              if (bsRole === 'x-roman') return;
              const rawText = bs.textContent || '';
              preserveLeadingEnglishSpace(bgSyllables, rawText);
              const trimmed = rawText.trim();
              if (!trimmed) return;
              const nextSib = bs.nextSibling;
              const trailingSpace =
                /\s$/.test(rawText) ||
                (nextSib?.nodeType === Node.TEXT_NODE && /^\s+/.test(nextSib.textContent || ''));
              const sb = parseClockTimeOptional(getAttr(bs, 'begin')) ?? bgBegin;
              const se = parseClockTimeOptional(getAttr(bs, 'end')) ?? bgEnd;
              bgSyllables.push({
                id: `ttml-bg-${idx}-${curBgSeq}-${bIdx}`,
                text: trimmed,
                startTime: sb,
                endTime: Math.max(sb + 0.05, se),
                lang: detectLang(trimmed),
                hasTrailingSpace: trailingSpace,
              });
            });
          }

          if (bgSyllables.length === 0) {
            const raw = (bgSpans.length > 0 ? directTextContent(span) : (span.textContent || '')).trim();
            if (raw) {
              bgSyllables.push(
                ...splitLineEvenly(raw, bgBegin, Math.max(bgBegin + 0.4, bgEnd), `ttml-bg-${idx}-${curBgSeq}`)
              );
            }
          }

          if (bgSyllables.length > 0) {
            lines.push({
              id: `ttml-line-bg-${idx}-${curBgSeq}`,
              index: lines.length,
              startTime: bgSyllables[0].startTime,
              endTime: bgSyllables[bgSyllables.length - 1].endTime,
              role: 'backing',
              translation: bgTrans,
              syllables: bgSyllables,
            });
          }
          return;
        }

        const rawText = span.textContent || '';
        preserveLeadingEnglishSpace(syllables, rawText);
        const trimmed = rawText.trim();
        if (!trimmed) return;
        const nextSib = span.nextSibling;
        const trailingSpace =
          /\s$/.test(rawText) ||
          (nextSib?.nodeType === Node.TEXT_NODE && /^\s+/.test(nextSib.textContent || ''));

        const sb = parseClockTimeOptional(getAttr(span, 'begin')) ?? begin;
        const se = parseClockTimeOptional(getAttr(span, 'end')) ?? end;
        syllables.push({
          id: `ttml-${idx}-${sIdx}`,
          text: trimmed,
          startTime: sb,
          endTime: Math.max(sb + 0.05, se),
          lang: detectLang(trimmed),
          hasTrailingSpace: trailingSpace,
        });
      });
    }

    // F03: When <p> holds plain text alongside auxiliary spans (e.g. x-translation / x-bg),
    // recover the direct text nodes instead of dropping the line body.
    if (syllables.length === 0) {
      const raw = (spans.length > 0 ? directTextContent(p) : (p.textContent || '')).trim();
      if (raw) {
        syllables.push(...splitLineEvenly(raw, begin, Math.max(begin + 0.5, end), `ttml-${idx}`));
      }
    }

    if (syllables.length > 0) {
      lines.push({
        id: `ttml-line-${idx}`,
        index: lines.length,
        startTime: beginOpt !== null ? begin : syllables[0].startTime,
        endTime: endOpt !== null ? end : syllables[syllables.length - 1].endTime,
        role,
        alignment: agent === 'v2' ? 'right' : undefined,
        translation,
        syllables,
      });
    }
  });

  lines.sort((a, b) => a.startTime - b.startTime);
  lines.forEach((l, i) => {
    l.index = i;
  });
  return lines;
}

/**
 * Parses NetEase YRC syllable-synced format:
 * [lineStartMs,lineDurMs](wordStartMs,wordDurMs,0)Text
 */
export function parseYRC(text: string): LyricLine[] {
  const lines: LyricLine[] = [];
  const rawLines = text.split(/\r?\n/);

  for (const raw of rawLines) {
    const trimmed = raw.trim();
    if (!trimmed || trimmed.startsWith('{')) continue;

    const lineMatch = /^\[(\d+),(\d+)\](.*)$/.exec(trimmed);
    if (!lineMatch) continue;

    const lineStart = parseInt(lineMatch[1], 10) * 0.001;
    const lineDur = parseInt(lineMatch[2], 10) * 0.001;
    const body = lineMatch[3];

    const tagMatches = Array.from(body.matchAll(/\((\d+),(\d+),\d+\)/g));
    const syllables: LyricSyllable[] = [];
    let sIdx = 0;

    for (let tIdx = 0; tIdx < tagMatches.length; tIdx++) {
      const m = tagMatches[tIdx];
      const startTime = parseInt(m[1], 10) * 0.001;
      const dur = parseInt(m[2], 10) * 0.001;
      const chunkStart = (m.index ?? 0) + m[0].length;
      const chunkEnd = tIdx + 1 < tagMatches.length ? (tagMatches[tIdx + 1].index ?? body.length) : body.length;
      const chunk = body.slice(chunkStart, chunkEnd);
      if (!chunk) continue;

      preserveLeadingEnglishSpace(syllables, chunk);
      const hasTrailingSpace = /\s$/.test(chunk);
      const clean = chunk.trim();
      if (!clean) {
        if (syllables.length > 0) syllables[syllables.length - 1].hasTrailingSpace = true;
        continue;
      }

      syllables.push({
        id: `yrc-${lines.length}-${sIdx++}`,
        text: clean,
        startTime,
        endTime: startTime + Math.max(0.05, dur),
        lang: detectLang(clean),
        hasTrailingSpace,
      });
    }

    if (syllables.length > 0) {
      const plainLine = syllables.map((s) => s.text).join('').trim();
      // Skip leading YRC credit metadata lines (作词/作曲/编曲/制作人...) so intro stays clean like Apple Music
      const isLeadingCredit =
        lineStart < 12 &&
        /^(作词|作曲|编曲|制作人|混音|母带|和声|吉他|贝斯|鼓|录音|出品|统筹|监制|词|曲)\s*[:：]/.test(
          plainLine
        );
      if (isLeadingCredit) continue;

      lines.push({
        id: `yrc-line-${lines.length}`,
        index: lines.length,
        startTime: lineStart,
        endTime: Math.max(lineStart + lineDur, syllables[syllables.length - 1].endTime),
        role: 'lead',
        syllables,
      });
    }
  }

  lines.sort((a, b) => a.startTime - b.startTime);
  lines.forEach((l, i) => {
    l.index = i;
  });
  return lines;
}

/**
 * Parses standard LRC and Enhanced LRC (<mm:ss.xx>word).
 * Consecutive lines sharing the exact same timestamp are automatically linked as translation.
 */
export function parseLRC(text: string): LyricLine[] {
  const rawLines = text.split(/\r?\n/);
  interface RawEntry {
    time: number;
    content: string;
  }
  const entries: RawEntry[] = [];
  let offsetSec = 0;

  for (const raw of rawLines) {
    const offsetMatch = /^\s*\[offset:\s*([+-]?\d+(?:\.\d+)?)\s*\]\s*$/i.exec(raw);
    if (offsetMatch) {
      const ms = parseFloat(offsetMatch[1]);
      if (Number.isFinite(ms) && Math.abs(ms) <= 24 * 60 * 60 * 1000) {
        offsetSec = ms * 0.001;
      }
      continue;
    }

    const tagRegex = /\[(\d{1,2}):(\d{2})(?:\.(\d{1,3}))?\]/g;
    const times: number[] = [];
    let m: RegExpExecArray | null;
    let lastEnd = 0;

    while ((m = tagRegex.exec(raw)) !== null) {
      const min = parseInt(m[1], 10);
      const sec = parseInt(m[2], 10);
      const fracStr = m[3] || '0';
      const frac = parseInt(fracStr.padEnd(3, '0'), 10) * 0.001;
      times.push(min * 60 + sec + frac);
      lastEnd = tagRegex.lastIndex;
    }

    const content = raw.slice(lastEnd).trim();
    if (!content || times.length === 0) continue;
    for (const t of times) {
      entries.push({ time: Math.max(0, t + offsetSec), content });
    }
  }

  entries.sort((a, b) => a.time - b.time);

  // Merge duplicate timestamps as primary + translation
  const merged: { time: number; primary: string; translation?: string }[] = [];
  for (const e of entries) {
    const prev = merged[merged.length - 1];
    if (prev && Math.abs(prev.time - e.time) < 0.02 && !prev.translation) {
      prev.translation = e.content;
    } else {
      merged.push({ time: e.time, primary: e.content });
    }
  }

  const lines: LyricLine[] = [];
  for (let i = 0; i < merged.length; i++) {
    const item = merged[i];
    const nextTime = i < merged.length - 1 ? merged[i + 1].time : item.time + 4.0;
    const lineEnd = Math.max(item.time + 0.5, Math.min(nextTime, item.time + 9.0));

    // Check for Enhanced LRC <mm:ss.xx> inline timestamps
    const enhRegex = /<(\d{1,2}):(\d{2})(?:\.(\d{1,3}))?>([^<]*)/g;
    const enhMatches = Array.from(item.primary.matchAll(enhRegex));
    let syllables: LyricSyllable[] = [];

    if (enhMatches.length > 0) {
      const firstIndex = enhMatches[0].index ?? 0;
      const firstSt = Math.max(
        0,
        parseInt(enhMatches[0][1], 10) * 60 +
          parseInt(enhMatches[0][2], 10) +
          parseInt((enhMatches[0][3] || '0').padEnd(3, '0'), 10) * 0.001 +
          offsetSec
      );
      if (firstIndex > 0) {
        const prefixRaw = item.primary.slice(0, firstIndex);
        const prefixTrimmed = prefixRaw.trim();
        if (prefixTrimmed) {
          const prefixSyllables = splitLineEvenly(
            prefixTrimmed,
            item.time,
            Math.max(item.time + 0.06, firstSt),
            `elrc-${i}-pre`
          );
          if (prefixSyllables.length > 0) {
            const lastPre = prefixSyllables[prefixSyllables.length - 1];
            if (
              /\s$/.test(prefixRaw) ||
              ((lastPre.lang === 'en' || containsSpaceDelimitedOther(lastPre.text)) &&
                /^\s/u.test(enhMatches[0][4] ?? ''))
            ) {
              lastPre.hasTrailingSpace = true;
            }
            syllables.push(...prefixSyllables);
          }
        }
      }
      syllables.push(
        ...enhMatches
          .map((em, idx) => {
            const min = parseInt(em[1], 10);
            const sec = parseInt(em[2], 10);
            const frac = parseInt((em[3] || '0').padEnd(3, '0'), 10) * 0.001;
            const st = Math.max(0, min * 60 + sec + frac + offsetSec);
            const nextEm = enhMatches[idx + 1];
            const et = nextEm
              ? Math.max(
                  0,
                  parseInt(nextEm[1], 10) * 60 +
                    parseInt(nextEm[2], 10) +
                    parseInt((nextEm[3] || '0').padEnd(3, '0'), 10) * 0.001 +
                    offsetSec
                )
              : lineEnd;
            const rawTxt = em[4] || '';
            const clean = rawTxt.trim();
            const lang = detectLang(clean);
            return {
              id: `elrc-${i}-${idx}`,
              text: clean,
              startTime: st,
              endTime: Math.max(st + 0.06, et),
              lang,
              hasTrailingSpace:
                /\s$/.test(rawTxt) ||
                ((lang === 'en' || containsSpaceDelimitedOther(clean)) && /^\s/u.test(nextEm?.[4] ?? '')),
            };
          })
          .filter((s) => s.text.length > 0)
      );
    } else {
      syllables = splitLineEvenly(item.primary, item.time, lineEnd, `lrc-${i}`);
    }

    if (syllables.length > 0) {
      lines.push({
        id: `lrc-line-${i}`,
        index: lines.length,
        startTime: item.time,
        endTime: Math.max(lineEnd, syllables[syllables.length - 1].endTime),
        role: 'lead',
        translation: item.translation,
        syllables,
      });
    }
  }

  return lines;
}

/**
 * Auto-detects format by extension or content and returns parsed LyricLine[].
 */
export function parseLyricsAuto(content: string, filename = ''): LyricLine[] {
  const start = beginStageMeasure('lyrics.parse');
  try {
    return detectAndParseLyrics(content, filename);
  } finally {
    endStageMeasure('lyrics.parse', start);
  }
}

function detectAndParseLyrics(content: string, filename: string): LyricLine[] {
  const ext = filename.toLowerCase().split('.').pop() || '';
  const trimmed = content.trim();

  if (ext === 'ttml' || ext === 'xml' || trimmed.startsWith('<?xml') || trimmed.includes('<tt ')) {
    const parsed = parseTTML(trimmed);
    if (parsed.length > 0) return parsed;
  }

  if (ext === 'yrc' || /^\[\d+,\d+\]\(\d+,\d+,\d+\)/m.test(trimmed)) {
    const parsed = parseYRC(trimmed);
    if (parsed.length > 0) return parsed;
  }

  return parseLRC(trimmed);
}

/**
 * Attaches timestamp-matched translation lines from a separate LRC (e.g. NetEase tlyric)
 * onto parsed syllable-synced lines.
 */
export function attachTranslationLrc(lines: LyricLine[], translationLrc?: string): LyricLine[] {
  if (!translationLrc || lines.length === 0) return lines;
  const transLines = parseLRC(translationLrc);
  if (transLines.length === 0) return lines;

  // One-to-one nearest matching so a single translation timestamp is never consumed by two lines (F16)
  const used = new Set<number>();
  return lines.map((line) => {
    if (line.translation) return line;
    let bestIdx = -1;
    let bestDiff = 0.42;
    for (let tIdx = 0; tIdx < transLines.length; tIdx++) {
      if (used.has(tIdx)) continue;
      const diff = Math.abs(transLines[tIdx].startTime - line.startTime);
      if (diff < bestDiff) {
        bestDiff = diff;
        bestIdx = tIdx;
      }
    }
    if (bestIdx < 0) return line;
    used.add(bestIdx);
    const text = transLines[bestIdx].syllables
      .map((s) => s.text + (s.hasTrailingSpace ? ' ' : ''))
      .join('')
      .trim();
    return text ? { ...line, translation: text } : line;
  });
}

/**
 * Helper to create a custom track object from dropped local files.
 */
export function createLocalTrack(params: {
  title: string;
  artist?: string;
  lines: LyricLine[];
  duration: number;
  audioUrl?: string;
  coverDataUrl: string;
}): LyricTrack {
  return {
    id: `local-${Date.now()}`,
    title: params.title,
    artist: params.artist || '本地测试曲目',
    album: 'Local Drag & Drop Session',
    badge: 'LOCAL',
    description: '本地拖放音频与逐字歌词实测',
    duration: Math.max(params.duration, params.lines[params.lines.length - 1]?.endTime + 2 || 30),
    coverDataUrl: params.coverDataUrl,
    lines: params.lines,
    isMock: !params.audioUrl,
    audioUrl: params.audioUrl,
  };
}
