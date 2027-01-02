/**
 * Multi-format fallback lyric parser (KRC / YRC / QRC / LRC) + standard Apple TTML serializer.
 * Adapted from Zennmn/MuiscPlus (fallbackLyrics.js) for Node.js 24.
 */

const MAX_CONTENT = 2 * 1024 * 1024;
const MAX_LINES = 10000;
const MAX_WORDS = 100000;
const MAX_TIME = 24 * 60 * 60 * 1000;
const AUX_WINDOW = 1200;
const BRIDGE_WINDOW = 12000;
const TCRRRY_CREDIT_LINE =
  /^(?:作词|作詞|作曲|编曲|編曲|词|詞|曲|制作人|製作人|混音|母带|录音|演唱|歌手|和声|吉他|贝斯|鼓|弦乐|监制|出品|发行|统筹|企划|文案|封面|OP|SP|composer|lyricist|arranger|producer)\s*[:：]/i;
const TCRRRY_PLACEHOLDER_LYRICS = [
  /^(?:此|该)?歌曲(?:为)?(?:一首)?(?:没有填词的|无歌词的)?纯音乐请您?欣赏$/,
  /^纯音乐请您?欣赏$/,
  /^(?:暂无|暂未匹配到|没有|无)歌词$/,
  /^歌词暂无$/,
];
const KRC_KEY = [
  0x40, 0x47, 0x61, 0x77, 0x5e, 0x32, 0x74, 0x47, 0x51, 0x36, 0x31, 0x2d, 0xce, 0xd2, 0x6e, 0x69,
];

const finite = (value) => typeof value === 'number' && Number.isFinite(value);
const timed = (value) => finite(value) && value >= 0 && value <= MAX_TIME;
const hasText = (value) => typeof value === 'string' && value.trim().length > 0;
const normalized = (value) =>
  String(value || '')
    .normalize('NFKC')
    .toLowerCase()
    .replace(/[^\p{L}\p{N}\p{M}]/gu, '');

export function tcrrryLyricBody(lines) {
  const meaningful = lines
    .map((line) => line.replace(/^(\[[^\]]+\])+/, '').trim())
    .filter((line) => line && !TCRRRY_CREDIT_LINE.test(line));
  const body = meaningful.join('').replace(/[\s,，。.!！?？、]/g, '');
  if (
    /^(?:null|undefined)$/i.test(body) ||
    (body.length <= 48 && TCRRRY_PLACEHOLDER_LYRICS.some((pattern) => pattern.test(body)))
  ) {
    return [];
  }
  return meaningful;
}

export function lyricsPrecision(lyrics) {
  const lines = Array.isArray(lyrics?.data) ? lyrics.data.filter((line) => hasText(line?.text)) : [];
  if (!lines.length) return 0;
  if (lyrics.type === 'None') return 1;
  const trustedWords = lyrics.metadata?.wordTiming === true;
  for (const line of lines) {
    const words = Array.isArray(line.syllabus)
      ? line.syllabus.filter(
          (word) =>
            hasText(word?.text) &&
            timed(word.time) &&
            finite(word.duration) &&
            word.duration > 0 &&
            timed(word.time + word.duration)
        )
      : [];
    if (!words.length) continue;
    if (trustedWords) return 3;
    if (words.length > 1 && words.some((word) => word.time !== words[0].time)) return 3;
    const word = words[0];
    if (
      words.length === 1 &&
      finite(line.startTime) &&
      finite(line.endTime) &&
      normalized(word.text) === normalized(line.text) &&
      (word.time > line.startTime * 1000 + 20 || word.time + word.duration < line.endTime * 1000 - 20)
    ) {
      return 3;
    }
  }
  return lines.some(
    (line) =>
      finite(line.startTime) &&
      line.startTime >= 0 &&
      (line.startTime > 0 || line.endTime > 0 || lyrics.type === 'Line' || lyrics.metadata?.lineTiming === true)
  )
    ? 2
    : 1;
}

function similarity(first, second) {
  if (!first || !second) return 0;
  if (first === second) return 1;
  if (Math.min(first.length, second.length) / Math.max(first.length, second.length) < 0.9) return 0;
  const a = Array.from(first);
  const b = Array.from(second);
  let previous = Array.from({ length: b.length + 1 }, (_, index) => index);
  for (let i = 0; i < a.length; i++) {
    const current = [i + 1];
    for (let j = 0; j < b.length; j++) {
      current[j + 1] = Math.min(
        current[j] + 1,
        previous[j + 1] + 1,
        previous[j] + (a[i] === b[j] ? 0 : 1)
      );
    }
    previous = current;
  }
  return 1 - previous[b.length] / Math.max(a.length, b.length);
}

function artistString(value) {
  return Array.isArray(value)
    ? value.map((item) => (typeof item === 'string' ? item : item?.name || '')).join(' / ')
    : typeof value === 'string'
      ? value
      : '';
}

function artistScore(first, second) {
  const a = normalized(first);
  const b = normalized(second);
  const unknown = /^(unknown|unknownartist|variousartists|佚名|未知歌手|群星)$/;
  if (!a || !b || unknown.test(a) || unknown.test(b)) return 0;
  if (a === b) return 1;
  const split = (value) => [
    ...new Set(
      value
        .normalize('NFKC')
        .split(/\s+(?:feat\.?|ft\.?|featuring|with|x)\s+|[、,;\/&\\]/i)
        .map(normalized)
        .filter(Boolean)
    ),
  ];
  const left = split(first);
  const right = split(second);
  if (left.length !== right.length || !left.length) return 0;
  const used = new Set();
  let total = 0;
  for (const name of left) {
    let best = -1;
    let score = 0;
    right.forEach((other, index) => {
      const match = used.has(index) ? 0 : similarity(name, other);
      if (match > score) {
        score = match;
        best = index;
      }
    });
    if (score < 0.94) return 0;
    used.add(best);
    total += score;
  }
  return total / left.length;
}

function versions(title) {
  const value = String(title || '').normalize('NFKC').toLowerCase();
  return [
    /\blive\b|现场|現場|演唱会|演唱會/,
    /\bremix\b|\b(?:re|club|dance)[ -]?mix\b|混音/,
    /\b(?:instrumental|karaoke|off[ -]?vocal|accompaniment)\b|伴奏|纯音乐|純音樂/,
    /\bcover\b|翻唱|翻奏/,
    /\bsped[ -]?up\b|\bspeed[ -]?up\b|加速/,
    /\bslowed\b|\bslow[ -]?down\b|减速|減速|慢速/,
    /\bacoustic\b|不插电|不插電/,
  ]
    .map((pattern) => pattern.test(value))
    .join(',');
}

export function rankFallbackCandidates(songInfo = {}, candidates = []) {
  const title = String(songInfo?.title || '');
  const artist = artistString(songInfo?.artist);
  if (!hasText(title) || !hasText(artist) || title.length > 512 || artist.length > 512 || !Array.isArray(candidates)) {
    return [];
  }
  const targetTitle = normalized(title);
  const targetVersion = versions(title);
  const targetDuration = Number(songInfo.duration);
  return candidates
    .flatMap((candidate, index) => {
      if (!candidate || !hasText(candidate.title)) return [];
      const otherArtist = artistString(candidate.artist);
      if (
        !hasText(otherArtist) ||
        candidate.title.length > 512 ||
        otherArtist.length > 512 ||
        versions(candidate.title) !== targetVersion
      ) {
        return [];
      }
      const duration = Number(candidate.duration);
      const knownDuration = finite(targetDuration) && targetDuration > 0 && finite(duration) && duration > 0;
      const difference = knownDuration ? Math.abs(targetDuration - duration) : 0;
      if (difference > 4) return [];
      const titleMatch = similarity(targetTitle, normalized(candidate.title));
      const artistMatch = artistScore(artist, otherArtist);
      if (titleMatch < 0.94 || artistMatch < 0.94 || titleMatch * 0.6 + artistMatch * 0.4 < 0.965) return [];
      if (!knownDuration && (titleMatch !== 1 || artistMatch < 0.97)) return [];
      const albumMatch =
        songInfo.album && candidate.album
          ? similarity(normalized(String(songInfo.album).slice(0, 512)), normalized(String(candidate.album).slice(0, 512)))
          : null;
      const score =
        (albumMatch == null
          ? titleMatch * 0.6 + artistMatch * 0.4
          : Math.max(titleMatch * 0.6 + artistMatch * 0.4, titleMatch * 0.55 + artistMatch * 0.35 + albumMatch * 0.1)) *
          100 -
        difference * 0.25;
      return [{ candidate: { ...candidate, matchScore: Math.round(score * 100) / 100 }, difference, albumMatch: albumMatch || 0, index }];
    })
    .sort(
      (a, b) =>
        b.candidate.matchScore - a.candidate.matchScore ||
        b.albumMatch - a.albumMatch ||
        a.difference - b.difference ||
        a.index - b.index
    )
    .map((item) => item.candidate);
}

function sourceLines(content) {
  if (typeof content !== 'string' || content.length > MAX_CONTENT) throw new Error('Lyrics content limit');
  const lines = content.replace(/^\uFEFF/, '').split(/\r\n|\n|\r/);
  if (lines.length > MAX_LINES) throw new Error('Lyrics line limit');
  return lines;
}

function tagOf(line) {
  const match = /^\s*\[([a-z][\w-]*):([^\]]*)\]\s*$/i.exec(line);
  return match ? [match[1].toLowerCase(), match[2]] : null;
}

function timestamp(value, compact = false) {
  const match = /^(\d{1,4}):(\d{1,2})(?:[.:](\d{1,9}))?$/.exec(value);
  if (match && Number(match[2]) < 60) {
    const result =
      Number(match[1]) * 60000 +
      Number(match[2]) * 1000 +
      Math.floor(Number('0.' + (match[3] || '0')) * 1000 + 0.00001);
    return timed(result) ? result : null;
  }
  const packed = compact && /^(\d{1,4}):(\d{3,4})$/.exec(value);
  if (packed && Number(packed[2]) < 6000) {
    const result = Number(packed[1]) * 60000 + Number(packed[2]) * 10;
    return timed(result) ? result : null;
  }
  return null;
}

function boundaryWords(body, start, compact) {
  const matches = [...body.matchAll(/<([\d:.]+)>|\[([\d:.]+)\]/g)].map((match) => ({
    index: match.index,
    length: match[0].length,
    time: timestamp(match[1] || match[2], compact),
  }));
  if (!matches.length || matches.some((match) => match.time == null)) return { text: body, words: [] };
  let cursor = 0;
  let previous = start;
  let valid = true;
  const words = [];
  for (const match of matches) {
    const chunk = body.slice(cursor, match.index);
    if (match.time < previous) valid = false;
    if (chunk) words.push({ text: chunk, start: previous, end: match.time });
    previous = match.time;
    cursor = match.index + match.length;
  }
  if (cursor < body.length) words.push({ text: body.slice(cursor), start: previous, end: null });
  return { text: words.map((word) => word.text).join(''), words: valid ? words : [] };
}

function applyOffset(parsed) {
  const offset = Number(parsed.tags.offset || 0);
  if (!finite(offset) || Math.abs(offset) > MAX_TIME) return parsed;
  for (const line of parsed.lines) {
    if (line.start == null) continue;
    line.start = Math.max(0, line.start + offset);
    if (line.end != null) line.end = Math.max(line.start, line.end + offset);
    for (const word of line.words) {
      word.start = Math.max(0, word.start + offset);
      if (word.end != null) word.end = Math.max(word.start, word.end + offset);
    }
  }
  return parsed;
}

function parseLrc(content, compact = false) {
  const lines = [];
  const tags = {};
  let wordCount = 0;
  for (const raw of sourceLines(content)) {
    const tag = tagOf(raw);
    if (tag) {
      tags[tag[0]] = tag[1];
      continue;
    }
    let body = raw.replace(/^\s*(?=\[)/, '');
    const starts = [];
    while (true) {
      const match = /^\[([\d:.]+)\]/.exec(body);
      if (!match) break;
      const value = timestamp(match[1], compact);
      if (value == null) break;
      starts.push(value);
      body = body.slice(match[0].length);
    }
    if (!starts.length) {
      if (hasText(raw) && !/^\s*\[/.test(raw)) lines.push({ text: raw, start: null, end: null, words: [] });
      continue;
    }
    const parsed = boundaryWords(body, starts[0], compact);
    for (const start of starts) {
      if (lines.length >= MAX_LINES || wordCount + parsed.words.length > MAX_WORDS) {
        throw new Error('Lyrics timing limit');
      }
      const shift = start - starts[0];
      const words = parsed.words.map((word) => ({
        ...word,
        start: word.start + shift,
        end: word.end == null ? null : word.end + shift,
      }));
      lines.push({ text: parsed.text, start, end: null, words });
      wordCount += words.length;
    }
  }
  return applyOffset({ lines, tags });
}

const ALLOWED_WORD_PREFIX = /^[\s"'“”‘’「」『』《》〈〉(（[【—\-♪♫]*$/u;
const DUET_PREFIX_ONLY = /^(?:男|女|合|合唱)\s*[:：]\s*$/;
const DUET_LINE_PREFIX = /^(男|女|合|合唱)\s*[:：]\s*/;

function parseWordFormat(content, format) {
  const lines = [];
  const tags = {};
  let wordCount = 0;
  for (const raw of sourceLines(content)) {
    const tag = tagOf(raw);
    if (tag) {
      tags[tag[0]] = tag[1];
      continue;
    }
    const match = /^\s*\[(\d+),(\d+)\](.*)$/.exec(raw);
    if (!match) continue;
    const rawStart = Number(match[1]);
    const end = rawStart + Number(match[2]);
    const body = match[3];
    if (!timed(rawStart) || !timed(end)) continue;
    const pattern =
      format === 'krc'
        ? /(?:\[\d+,\d+\])?<([0-9]+),([0-9]+),[0-9]+>/g
        : /(?:\[\d+,\d+\])?\(([0-9]+),([0-9]+)(?:,[0-9]+)?\)/g;
    const tokens = [...body.matchAll(pattern)];
    const prefix = tokens.length ? body.slice(0, tokens[0].index) : body;
    const prefixAllowed =
      prefix.length === 0 || ALLOWED_WORD_PREFIX.test(prefix) || DUET_PREFIX_ONLY.test(prefix);
    let valid = tokens.length > 0 && prefixAllowed;
    let effectiveStart = rawStart;
    const words = tokens.map((token, index) => {
      const wordStart = Number(token[1]) + (format === 'krc' ? rawStart : 0);
      const wordEnd = wordStart + Number(token[2]);
      // Allow up to 500ms early word start relative to line timestamp (common in KRC/QRC/YRC)
      if (!timed(wordStart) || !timed(wordEnd) || wordStart < rawStart - 500 || (end > rawStart && wordEnd > end + 2000)) {
        valid = false;
      } else if (wordStart < effectiveStart) {
        effectiveStart = wordStart;
      }
      const chunk = body.slice(token.index + token[0].length, tokens[index + 1]?.index ?? body.length);
      return {
        text: index === 0 && prefix.length > 0 && prefixAllowed ? prefix + chunk : chunk,
        start: wordStart,
        end: wordEnd,
      };
    });
    const lineText = valid && words.length > 0
      ? words.map((word) => word.text).join('')
      : prefix + words.map((word) => word.text).join('');
    lines.push({
      text: lineText,
      start: valid ? effectiveStart : rawStart,
      end: Math.max(valid ? effectiveStart : rawStart, end),
      words: valid ? words : [],
      explicitWords: valid && words.some((word) => hasText(word.text) && word.end > word.start),
    });
    wordCount += words.length;
    if (wordCount > MAX_WORDS) throw new Error('Lyrics word limit');
  }
  if (!lines.length && /^\s*\[\d+:\d{1,2}(?:[.:]\d+)?\]/m.test(content)) return parseLrc(content);
  return applyOffset({ lines, tags });
}

function base64Bytes(encoded) {
  if (typeof encoded !== 'string' || encoded.length > MAX_CONTENT * 1.5) throw new Error('Lyrics base64 limit');
  const buf = Buffer.from(encoded.replace(/\s/g, ''), 'base64');
  if (buf.length > MAX_CONTENT) throw new Error('Lyrics byte limit');
  return new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
}

async function decodeKrc(encoded) {
  const bytes = base64Bytes(encoded);
  if (bytes.length <= 4 || String.fromCharCode(...bytes.subarray(0, 4)) !== 'krc1') return null;
  const compressed = bytes.slice(4);
  for (let i = 0; i < compressed.length; i++) compressed[i] ^= KRC_KEY[i % KRC_KEY.length];
  const reader = new Blob([compressed]).stream().pipeThrough(new DecompressionStream('deflate')).getReader();
  const decoder = new TextDecoder('utf-8', { fatal: true });
  const parts = [];
  let size = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > MAX_CONTENT) {
        await reader.cancel();
        return null;
      }
      parts.push(decoder.decode(value, { stream: true }));
    }
    parts.push(decoder.decode());
    return parts.join('');
  } finally {
    reader.releaseLock();
  }
}

function finalize(lines, duration) {
  const ordered = lines.slice().sort((a, b) => (a.start ?? Infinity) - (b.start ?? Infinity));
  let next = null;
  let lastStart = null;
  for (let i = ordered.length - 1; i >= 0; i--) {
    const line = ordered[i];
    if (line.start == null) continue;
    if (lastStart != null && lastStart > line.start) next = lastStart;
    const wordEnd = Math.max(line.start, ...line.words.map((word) => word.end ?? word.start));
    if (line.end == null) line.end = next ?? (timed(duration) && duration > line.start ? duration : wordEnd);
    line.end = Math.max(line.end, wordEnd);
    for (const word of line.words) if (word.end == null) word.end = Math.max(word.start, line.end);
    lastStart = line.start;
  }
  return ordered.filter((line) => hasText(line.text));
}

function lowerBound(lines, time) {
  let low = 0;
  let high = lines.length;
  while (low < high) {
    const middle = (low + high) >>> 1;
    if (lines[middle].start < time) low = middle + 1;
    else high = middle;
  }
  return low;
}

function timeMatches(targets, auxiliary) {
  const matched = new Map();
  const timedTargets = targets.map((line, index) => ({ ...line, index })).filter((line) => line.start != null);
  auxiliary.forEach((line, index) => {
    if (line.start == null) return;
    const position = lowerBound(timedTargets, line.start);
    const options = [timedTargets[position - 1], timedTargets[position]].filter(Boolean);
    options.sort((a, b) => Math.abs(a.start - line.start) - Math.abs(b.start - line.start));
    const target = options[0];
    if (!target) return;
    const difference = Math.abs(target.start - line.start);
    const previous = matched.get(target.index);
    if (difference <= AUX_WINDOW && (!previous || difference < previous.difference)) {
      matched.set(target.index, { index, difference });
    }
  });
  return matched;
}

function bridgeMatches(lines, bridge) {
  const buckets = new Map();
  const matched = new Map();
  const used = new Set();
  bridge.forEach((line, index) => {
    const key = normalized(line.text);
    if (key && line.start != null) {
      if (!buckets.has(key)) buckets.set(key, []);
      buckets.get(key).push(index);
    }
  });
  let last = -1;
  lines.forEach((line, index) => {
    if (line.start == null) return;
    let best = -1;
    let difference = BRIDGE_WINDOW + 1;
    for (const other of buckets.get(normalized(line.text)) || []) {
      const distance = Math.abs(line.start - bridge[other].start);
      if (other > last && !used.has(other) && distance < difference) {
        best = other;
        difference = distance;
      }
    }
    if (best >= 0 && difference <= BRIDGE_WINDOW) {
      matched.set(index, best);
      used.add(best);
      last = best;
    }
  });
  return matched;
}

function attachAxis(lines, content, field, language, bridge, compact, format) {
  if (!hasText(content)) return;
  const parsed = format === 'yrc' ? parseWordFormat(content, 'yrc') : parseLrc(content, compact);
  const auxiliary = finalize(parsed.lines, null).filter((line) => line.start != null);
  if (!auxiliary.length) return;
  const direct = timeMatches(lines, auxiliary);
  const viaBridge = bridge.length ? timeMatches(bridge, auxiliary) : new Map();
  const mainToBridge = bridge.length ? bridgeMatches(lines, bridge) : new Map();
  lines.forEach((line, index) => {
    const match = mainToBridge.has(index) ? viaBridge.get(mainToBridge.get(index)) : direct.get(index);
    if (!match) return;
    const chunk = auxiliary[match.index].text;
    if (field === 'translation') line.translation = { text: chunk, lang: language || 'und' };
    else line.romanizedText = chunk;
  });
}

function attachKrcLanguages(parsed, language) {
  if (!parsed.tags.language) return;
  let content;
  try {
    content = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(base64Bytes(parsed.tags.language))).content;
  } catch {
    return;
  }
  if (!Array.isArray(content)) return;
  for (const axis of content) {
    const rows = axis?.lyricContent;
    if (!Array.isArray(rows)) continue;
    const lines = axis.type === 0 ? parsed.lines.filter((line) => hasText(line.text)) : parsed.lines;
    if (rows.length !== lines.length) continue;
    lines.forEach((line, index) => {
      const row = rows[index];
      if (!Array.isArray(row) || !row.every((item) => typeof item === 'string')) return;
      if (axis.type === 1 && row.length === 1 && hasText(row[0])) {
        line.translation = { text: row[0], lang: language || 'und' };
      }
      if (axis.type === 0 && row.length === line.words.length && row.length) {
        line.romanizedText = row.join(' ');
        line.words.forEach((word, wordIndex) => {
          word.romanizedText = row[wordIndex];
        });
      }
    });
  }
}

export async function parseFallbackLyrics(payload, songInfo = {}, candidate = {}) {
  try {
    if (!payload || typeof payload.content !== 'string' || !hasText(payload.content)) return null;
    const format = String(payload.format || '').toLowerCase();
    if (!['krc', 'krc-base64', 'yrc', 'lrc', 'text'].includes(format)) return null;
    for (const field of ['content', 'translation', 'romanization', 'lineContent', 'wordRomanization']) {
      if (
        payload[field] != null &&
        (typeof payload[field] !== 'string' ||
          payload[field].length > MAX_CONTENT * (field === 'content' && format === 'krc-base64' ? 1.5 : 1))
      ) {
        return null;
      }
    }
    const content = format === 'krc-base64' ? await decodeKrc(payload.content) : payload.content;
    if (!content) return null;
    let parsed;
    if (format === 'text') {
      parsed = {
        tags: {},
        lines: sourceLines(content)
          .filter(hasText)
          .map((lineText) => ({ text: lineText, start: null, end: null, words: [] })),
      };
    } else if (format === 'lrc') {
      parsed = parseLrc(content);
    } else {
      parsed = parseWordFormat(content, format === 'yrc' ? 'yrc' : 'krc');
    }
    if (!parsed.lines.some((line) => hasText(line.text))) return null;
    if (format === 'krc' || format === 'krc-base64') attachKrcLanguages(parsed, payload.language);
    const duration = Number(songInfo?.duration || candidate?.duration) * 1000;
    const lines = finalize(parsed.lines, duration);
    const bridge = hasText(payload.lineContent)
      ? finalize(parseLrc(payload.lineContent).lines, duration).filter((line) => line.start != null)
      : [];
    const translationIsWordTimed = payload.translationFormat === 'yrc';
    attachAxis(
      lines,
      payload.translation,
      'translation',
      payload.language,
      translationIsWordTimed ? [] : bridge,
      format === 'krc' || format === 'krc-base64',
      payload.translationFormat
    );
    attachAxis(lines, payload.romanization, 'romanizedText', '', bridge, false);

    // Filter leading credit metadata lines (作词/作曲/编曲/etc.)
    const filtered = lines.filter((line, idx) => {
      if (idx < 12 && TCRRRY_CREDIT_LINE.test(line.text.trim())) return false;
      return true;
    });

    const data = filtered.map((line) => ({
      text: line.text,
      startTime: (line.start ?? 0) / 1000,
      endTime: (line.end ?? 0) / 1000,
      duration: line.start == null ? 0 : Math.max(0, line.end - line.start) / 1000,
      syllabus: line.words
        .filter((word) => word.text.length > 0)
        .map((word) => ({
          text: word.text,
          time: word.start,
          duration: Math.max(0, word.end - word.start),
        })),
      ...(line.translation ? { translation: line.translation } : {}),
    }));

    const lineTiming = filtered.some((line) => line.start != null);
    const result = {
      type: lineTiming ? 'Line' : 'None',
      data,
      metadata: {
        format,
        lineTiming,
        wordTiming: filtered.some(
          (line) => line.explicitWords === true && line.words.some((word) => hasText(word.text) && word.end > word.start)
        ),
      },
    };
    const precision = lyricsPrecision(result);
    if (!precision) return null;
    result.type = precision === 3 ? 'Word' : precision === 2 ? 'Line' : 'None';
    return result;
  } catch {
    return null;
  }
}

function escapeXml(str) {
  return String(str || '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function fmtSec(sec) {
  return Math.max(0, Number(sec) || 0).toFixed(3);
}

function stripLeadingCharsFromSyllabus(syllabus, charsToStrip) {
  let remaining = charsToStrip;
  const out = [];
  for (const word of syllabus) {
    const raw = String(word?.text || '');
    if (remaining <= 0) {
      out.push(word);
      continue;
    }
    if (raw.length <= remaining) {
      remaining -= raw.length;
      continue;
    }
    out.push({ ...word, text: raw.slice(remaining) });
    remaining = 0;
  }
  return out;
}

/**
 * Converts parsed structured lyrics (from QQ QRC / Kugou KRC / NetEase YRC / Soda)
 * into clean standard Apple TTML so the frontend engine renders every source identically
 * with full syllable timing + translations + duet alignment (`v1`/`v2`).
 */
export function structuredLyricsToTtml(parsed) {
  const lines = Array.isArray(parsed?.data) ? parsed.data : [];
  const isWord = lyricsPrecision(parsed) === 3;
  const rows = [];

  // Detect whether the track contains explicit duet voice markers (男/女/合)
  const roleMatches = lines.map((line) => DUET_LINE_PREFIX.exec(String(line?.text || '').trimStart()));
  const hasFemaleMarker = roleMatches.some((m) => m?.[1] === '女');
  const hasMaleOrChorusMarker = roleMatches.some((m) => m && m[1] !== '女');
  const trackHasDuet = hasFemaleMarker && hasMaleOrChorusMarker;
  let currentAgent = 'v1';

  lines.forEach((line, idx) => {
    const startSec = Number(line.startTime) || 0;
    const endSec = Math.max(startSec + 0.15, Number(line.endTime) || startSec + 1.5);
    const transXml = line.translation?.text
      ? `<span ttm:role="x-translation">${escapeXml(line.translation.text.trim())}</span>`
      : '';

    const rawLineText = String(line.text || '');
    const leadWsLen = rawLineText.length - rawLineText.trimStart().length;
    const roleMatch = roleMatches[idx];
    let agent = 'v1';
    let stripLen = 0;
    if (roleMatch) {
      agent = roleMatch[1] === '女' ? 'v2' : 'v1';
      currentAgent = agent;
      stripLen = leadWsLen + roleMatch[0].length;
    } else if (trackHasDuet) {
      agent = currentAgent;
    }

    const effectiveText = stripLen > 0 ? rawLineText.slice(stripLen) : rawLineText;
    const effectiveSyllabus =
      stripLen > 0 && Array.isArray(line.syllabus)
        ? stripLeadingCharsFromSyllabus(line.syllabus, stripLen)
        : line.syllabus;

    if (isWord && Array.isArray(effectiveSyllabus) && effectiveSyllabus.length > 0) {
      const spans = [];
      for (const word of effectiveSyllabus) {
        const raw = String(word.text || '');
        if (!raw) continue;
        // Preserve leading/trailing spaces cleanly between spans
        if (!raw.trim()) {
          spans.push(raw);
          continue;
        }
        const ws = Math.max(0, Number(word.time) / 1000);
        const we = Math.max(ws + 0.04, (Number(word.time) + Number(word.duration)) / 1000);
        const leadSpace = /^\s+/.exec(raw)?.[0] || '';
        const trailSpace = /\s+$/.exec(raw)?.[0] || '';
        const core = raw.trim();
        spans.push(`${leadSpace}<span begin="${fmtSec(ws)}" end="${fmtSec(we)}">${escapeXml(core)}</span>${trailSpace}`);
      }
      if (spans.length > 0) {
        rows.push(
          `      <p begin="${fmtSec(startSec)}" end="${fmtSec(endSec)}" itunes:key="L${idx + 1}" ttm:agent="${agent}">${spans.join('')}${transXml}</p>`
        );
        return;
      }
    }

    rows.push(
      `      <p begin="${fmtSec(startSec)}" end="${fmtSec(endSec)}" itunes:key="L${idx + 1}" ttm:agent="${agent}">${escapeXml(effectiveText.trim())}${transXml}</p>`
    );
  });

  const timingMode = isWord ? 'Word' : 'Line';
  return [
    `<?xml version="1.0" encoding="UTF-8"?>`,
    `<tt xmlns="http://www.w3.org/ns/ttml" xmlns:itunes="http://music.apple.com/lyric-ttml-internal" xmlns:ttm="http://www.w3.org/ns/ttml#metadata" itunes:timing="${timingMode}">`,
    `  <body>`,
    `    <div>`,
    ...rows,
    `    </div>`,
    `  </body>`,
    `</tt>`,
  ].join('\n');
}

/* ==================== Instrumental Classifier & O(L+T) Translation Backfill ==================== */

const CREDIT_PREFIXES = [
  '作词',
  '作詞',
  '作曲',
  '编曲',
  '編曲',
  '制作人',
  '製作人',
  '制作',
  '混音',
  '母带',
  '录音',
  '錄音',
  '监制',
  '出品',
  '统筹',
  '企划',
  '演唱',
  '原唱',
  '和声',
  '吉他',
  '贝斯',
  '弦乐',
  '鼓',
  '词',
  '曲',
  '编',
  'lyricist',
  'lyrics by',
  'composer',
  'composed by',
  'arranged by',
  'arranger',
  'produced by',
  'producer',
  'written by',
  'mixed by',
  'mastered by',
];

export function isInstrumentalMarkerLine(raw) {
  const low = String(raw || '').trim().toLowerCase();
  if (!low) return false;
  const compact = low.replace(/[\s,，。.!！()（）[\]【】\-—~·]/g, '');
  if (!compact) return false;
  return (
    compact.includes('纯音乐') ||
    compact.includes('純音樂') ||
    compact.includes('纯伴奏') ||
    compact.includes('纯器乐') ||
    compact.includes('没有填词') ||
    compact.includes('暂无歌词') ||
    compact.includes('没有歌词') ||
    compact === '伴奏' ||
    compact === '请欣赏' ||
    (compact.includes('请欣赏') && compact.length <= 16) ||
    compact === 'instrumental' ||
    compact === 'musiconly' ||
    compact === 'nolyrics' ||
    low.includes('[instrumental]') ||
    low.includes('(instrumental)') ||
    (low.includes('instrumental') && low.length <= 28)
  );
}

export function isCreditOrMetaLine(raw) {
  const t = String(raw || '').trim();
  if (!t) return true;
  const low = t.toLowerCase();
  if (/^[\s♪♫♬.…\-~/*—]+$/u.test(low)) return true;
  const colonIdx = low.search(/[:：]/);
  if (colonIdx > 0 && colonIdx <= 14) {
    const head = low.slice(0, colonIdx).trim();
    if (CREDIT_PREFIXES.some((kw) => head === kw || head.startsWith(kw) || head.endsWith(kw))) {
      return true;
    }
  }
  return false;
}

/**
 * Returns true if the parsed lines have no vocal lyrics, only explicit instrumental prompts
 * ("纯音乐，请欣赏", "[Instrumental]"), or only 1-3 production credit lines.
 */
export function isEffectivelyInstrumentalOrEmpty(lines = []) {
  if (!Array.isArray(lines) || lines.length === 0) return true;
  let instMarkers = 0;
  let creditLines = 0;
  let vocalLines = 0;

  for (const item of lines) {
    const txt = String(typeof item === 'string' ? item : item?.text || '').trim();
    if (!txt) continue;
    if (isInstrumentalMarkerLine(txt)) instMarkers += 1;
    else if (isCreditOrMetaLine(txt)) creditLines += 1;
    else vocalLines += 1;

    const tr = typeof item === 'object' ? String(item?.translation?.text || item?.translation || '') : '';
    if (tr && isInstrumentalMarkerLine(tr)) instMarkers += 1;
  }

  if (vocalLines === 0) return true;
  if (instMarkers > 0 && vocalLines <= 2) return true;
  if (lines.length <= 3 && creditLines >= 1 && vocalLines <= 1) return true;
  return false;
}

/**
 * Parses an LRC translation string into sorted [{ timeSec, text }] entries.
 */
export function parseTranslationLrcEntries(tlyric) {
  if (!hasText(tlyric)) return [];
  const parsed = parseLrc(tlyric);
  const out = [];
  for (const line of parsed.lines) {
    if (line.start == null) continue;
    const body = String(line.text || '').trim();
    if (!body || body === '//' || isCreditOrMetaLine(body) || isInstrumentalMarkerLine(body)) continue;
    out.push({ timeSec: line.start / 1000, text: body });
  }
  out.sort((a, b) => a.timeSec - b.timeSec);
  return out;
}

/**
 * O(L + T) monotonic two-pointer alignment from sorted translation entries onto sorted lyric lines.
 * Matches each line to the closest unused translation within toleranceSec (default ±1.35s).
 */
export function matchMonotonicTranslations(lineTimesSec, transEntries, toleranceSec = 1.35) {
  const results = new Array(lineTimesSec.length).fill('');
  if (!lineTimesSec.length || !transEntries.length) return results;

  const used = new Uint8Array(transEntries.length);
  let cursor = 0;
  let prevT = -Infinity;

  for (let i = 0; i < lineTimesSec.length; i++) {
    const t = lineTimesSec[i];
    if (!Number.isFinite(t)) continue;
    const minT = t - toleranceSec;
    const maxT = t + toleranceSec;

    if (t < prevT) {
      // Binary search lower bound for non-monotonic lines (e.g. overlapping vocals)
      let lo = 0;
      let hi = transEntries.length;
      while (lo < hi) {
        const mid = (lo + hi) >>> 1;
        if (transEntries[mid].timeSec < minT) lo = mid + 1;
        else hi = mid;
      }
      cursor = lo;
    } else {
      while (cursor < transEntries.length && (used[cursor] || transEntries[cursor].timeSec < minT)) {
        cursor += 1;
      }
    }
    prevT = t;

    let bestIdx = -1;
    let bestDiff = toleranceSec + 1;
    for (let j = cursor; j < transEntries.length && transEntries[j].timeSec <= maxT; j++) {
      if (used[j]) continue;
      const diff = Math.abs(transEntries[j].timeSec - t);
      if (diff <= toleranceSec && diff < bestDiff) {
        bestDiff = diff;
        bestIdx = j;
      }
    }

    if (bestIdx >= 0) {
      used[bestIdx] = 1;
      while (cursor < transEntries.length && used[cursor]) cursor += 1;
      results[i] = transEntries[bestIdx].text;
    }
  }

  return results;
}

/**
 * Attaches sorted LRC translations onto structured parsed lyrics via O(L+T) monotonic matching.
 * Returns count of newly attached translation lines.
 */
export function backfillParsedTranslationsFromLrc(parsed, translationLrc, toleranceSec = 1.35) {
  const lines = Array.isArray(parsed?.data) ? parsed.data : [];
  if (!lines.length || lines.some((l) => l.translation?.text)) return 0;
  const entries = parseTranslationLrcEntries(translationLrc);
  if (!entries.length) return 0;

  const times = lines.map((l) => Number(l.startTime) || 0);
  const matched = matchMonotonicTranslations(times, entries, toleranceSec);
  let count = 0;
  for (let i = 0; i < lines.length; i++) {
    const tr = matched[i];
    if (tr && tr.trim() !== String(lines[i].text || '').trim()) {
      lines[i].translation = { text: tr, lang: 'zh' };
      count += 1;
    }
  }
  return count;
}

function parseTtmlClockSec(raw) {
  const s = String(raw || '').trim();
  if (!s) return NaN;
  if (/^\d+(\.\d+)?s$/i.test(s)) return parseFloat(s);
  if (/^\d+(\.\d+)?ms$/i.test(s)) return parseFloat(s) * 0.001;
  const parts = s.split(':').map((p) => parseFloat(p));
  if (parts.some((n) => !Number.isFinite(n))) return NaN;
  if (parts.length === 3) return parts[0] * 3600 + parts[1] * 60 + parts[2];
  if (parts.length === 2) return parts[0] * 60 + parts[1];
  return parts[0];
}

export function ttmlHasTranslations(ttmlXml) {
  const xml = String(ttmlXml || '');
  return (
    /ttm:role=["']x-translation["']/i.test(xml) ||
    /<translations\b/i.test(xml) ||
    /<translation\b/i.test(xml)
  );
}

/**
 * Inspects plain text extracted from TTML or structured lines to check whether
 * the song lyrics are predominantly non-Chinese (so Chinese translation backfill is helpful).
 */
export function lyricsNeedChineseTranslation(rawText) {
  const stripped = String(rawText || '')
    .replace(/<[^>]+>/g, ' ')
    .replace(/&[a-z#0-9]+;/gi, ' ');
  const hanCount = (stripped.match(/[\u4e00-\u9fff]/g) || []).length;
  const foreignCount = (stripped.match(/[A-Za-z\u3040-\u30ff\uac00-\ud7af]/g) || []).length;
  if (foreignCount < 24) return false;
  return hanCount / (hanCount + foreignCount) < 0.25;
}

/**
 * Injects `<span ttm:role="x-translation">...</span>` into TTML `<p begin="...">...</p>` lines
 * using O(L+T) monotonic alignment (±1.35s) when the TTML lacks built-in translations.
 */
export function backfillTtmlTranslationsFromLrc(ttmlXml, translationLrc, toleranceSec = 1.35) {
  const xml = String(ttmlXml || '');
  if (!xml || ttmlHasTranslations(xml)) return { xml, attachedCount: 0 };
  const entries = parseTranslationLrcEntries(translationLrc);
  if (!entries.length) return { xml, attachedCount: 0 };

  const pRegex = /(<p\b[^>]*\bbegin=["']([^"']+)["'][^>]*>)([\s\S]*?)(<\/p>)/gi;
  const matches = [...xml.matchAll(pRegex)];
  if (!matches.length) return { xml, attachedCount: 0 };

  const times = matches.map((m) => parseTtmlClockSec(m[2]));
  const matched = matchMonotonicTranslations(times, entries, toleranceSec);

  let attachedCount = 0;
  let out = '';
  let lastIdx = 0;
  for (let i = 0; i < matches.length; i++) {
    const m = matches[i];
    const startIdx = m.index;
    const endIdx = startIdx + m[0].length;
    out += xml.slice(lastIdx, startIdx);
    const tr = matched[i];
    const plainLine = m[3].replace(/<[^>]+>/g, '').trim();
    if (tr && plainLine && tr !== plainLine && !isCreditOrMetaLine(plainLine)) {
      out += `${m[1]}${m[3]}<span ttm:role="x-translation">${escapeXml(tr)}</span>${m[4]}`;
      attachedCount += 1;
    } else {
      out += m[0];
    }
    lastIdx = endIdx;
  }
  out += xml.slice(lastIdx);

  // Ensure xmlns:ttm is declared on <tt ...> if missing
  if (attachedCount > 0 && !/xmlns:ttm=/i.test(out)) {
    out = out.replace(/<tt\b/i, '<tt xmlns:ttm="http://www.w3.org/ns/ttml#metadata"');
  }

  return { xml: out, attachedCount };
}
