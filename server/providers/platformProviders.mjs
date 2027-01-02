/**
 * Multi-platform syllable-synced lyrics providers for Node.js 24:
 *   - QQ Music (QRC 逐字 + 翻译)
 *   - Kugou Music (KRC 逐字 + 翻译)
 *   - NetEase Cloud Music (EAPI YRC 逐字 + 翻译)
 *   - Soda / 汽水音乐 (逐字 / 逐行 + 翻译)
 *
 * Adapted from Zennmn/MuiscPlus (qqLyricsProvider.js & lyricsFallbackProviders.js).
 */

import { decodeQqQrc } from './qqQrc.mjs';
import { lyricsPrecision, parseFallbackLyrics, tcrrryLyricBody } from './fallbackParser.mjs';
import { rankTcrrryCandidates } from './tcrrryMatch.mjs';

const SEARCH_LIMIT = 20;
const encoder = new TextEncoder();
const text = (value) => (typeof value === 'string' ? value : '');
const idText = (value) =>
  typeof value === 'string'
    ? value.trim()
    : Number.isSafeInteger(value) && value > 0
      ? String(value)
      : '';
const positive = (value) => (Number.isFinite(Number(value)) && Number(value) > 0 ? Number(value) : 0);
const list = (value) => (Array.isArray(value) ? value : []);
const names = (value) =>
  list(value)
    .map((artist) => text(artist?.name).trim())
    .filter(Boolean)
    .join(', ');
const seconds = (value, milliseconds = false) => positive(value) / (milliseconds ? 1000 : 1);
const lyricText = (value) => (typeof value === 'string' ? value : text(value?.content) || text(value?.lyric));
const hasText = (value) => typeof value === 'string' && value.trim().length > 0;
const numericId = (value) => (/^\d+$/.test(idText(value)) ? idText(value) : '');
const validHash = (value) => (/^[a-f0-9]{32}$/i.test(idText(value)) ? idText(value).toLowerCase() : '');
const apiURL = (base, params) => `${base}?${new URLSearchParams(params)}`;

const REFERRERS = new Map([
  ['https://music.163.com/api/cloudsearch/pc', 'https://music.163.com/'],
  ['https://music.163.com/api/song/lyric', 'https://music.163.com/'],
  ['https://interface.music.163.com/eapi/cloudsearch/pc', 'https://music.163.com/'],
  ['https://interface.music.163.com/eapi/song/lyric/v1', 'https://music.163.com/'],
  ['https://shc6.y.qq.com/soso/fcgi-bin/client_search_cp', 'https://y.qq.com/'],
  ['https://shc.y.qq.com/soso/fcgi-bin/client_search_cp', 'https://y.qq.com/'],
  ['https://shc6.y.qq.com/soso/fcgi-bin/search_for_qq_cp', 'https://y.qq.com/'],
  ['https://shc.y.qq.com/soso/fcgi-bin/search_for_qq_cp', 'https://y.qq.com/'],
  ['https://c.y.qq.com/soso/fcgi-bin/search_for_qq_cp', 'https://y.qq.com/'],
  ['https://c.y.qq.com/qqmusic/fcgi-bin/lyric_download.fcg', 'https://c.y.qq.com/'],
  ['https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg', 'https://y.qq.com/'],
]);

const DEFAULT_UA =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

export async function nodeRequestJSON(url, { responseType = 'json', timeoutMs = 7000, ...options } = {}) {
  const target = new URL(url);
  const controller = new AbortController();
  const abort = () => controller.abort();
  if (options.signal?.aborted) controller.abort();
  else options.signal?.addEventListener('abort', abort, { once: true });
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    controller.abort();
  }, timeoutMs);

  const headers = {
    'User-Agent': DEFAULT_UA,
    ...(options.headers || {}),
  };
  const ref = REFERRERS.get(target.origin + target.pathname);
  if (ref && !headers.Referer && !headers.referer) {
    headers.Referer = ref;
  }

  try {
    const response = await fetch(target.href, {
      ...options,
      headers,
      signal: controller.signal,
    });
    if (!response.ok) {
      const err = new Error(`HTTP ${response.status}`);
      err.status = response.status;
      const retryAfterRaw = response.headers?.get?.('retry-after');
      if (retryAfterRaw) {
        const sec = Number(retryAfterRaw);
        if (Number.isFinite(sec) && sec > 0) {
          err.retryAfterSec = Math.round(sec);
        } else {
          const parsedDate = Date.parse(retryAfterRaw);
          if (Number.isFinite(parsedDate) && parsedDate > Date.now()) {
            err.retryAfterSec = Math.max(1, Math.round((parsedDate - Date.now()) / 1000));
          }
        }
      }
      throw err;
    }
    if (responseType === 'bytes') {
      return new Uint8Array(await response.arrayBuffer());
    }
    const raw = await response.text();
    if (responseType === 'text') return raw;
    return JSON.parse(
      raw
        .replace(/^\uFEFF/, '')
        .replace(/"(?:\\.|[^"\\])*"|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g, (token) =>
          token[0] !== '"' && /^-?\d+$/.test(token) && !Number.isSafeInteger(Number(token)) ? `"${token}"` : token
        )
    );
  } catch (err) {
    if (timedOut && !options.signal?.aborted) {
      const timeoutErr = new Error(`Request timeout (${timeoutMs}ms)`);
      timeoutErr.isTimeout = true;
      timeoutErr.isNetwork = true;
      throw timeoutErr;
    }
    if (err && typeof err === 'object' && !err.status && err.name !== 'AbortError') {
      err.isNetwork = true;
    }
    throw err;
  } finally {
    clearTimeout(timer);
    options.signal?.removeEventListener('abort', abort);
  }
}

function checkAbort(signal) {
  if (signal?.aborted) throw signal.reason || new DOMException('Lyrics request aborted', 'AbortError');
}

function uniqueCandidates(candidates) {
  const seen = new Set();
  return candidates
    .filter((candidate) => {
      if (!candidate.id || !candidate.title || seen.has(candidate.id)) return false;
      seen.add(candidate.id);
      return true;
    })
    .slice(0, SEARCH_LIMIT);
}

function apiError(provider, data, field, success) {
  if (!data || typeof data !== 'object') throw new Error(provider + ' returned invalid JSON');
  if (data[field] != null && !success.includes(Number(data[field]))) {
    throw new Error(provider + ' API error: ' + String(data[field]));
  }
}

function decodeEntities(value) {
  const named = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: ' ' };
  return text(value).replace(/&(#x[0-9a-f]+|#\d+|amp|lt|gt|quot|apos|nbsp);/gi, (entity) => {
    const key = entity.slice(1, -1).toLowerCase();
    if (named[key]) return named[key];
    const hexadecimal = key.startsWith('#x');
    const point = Number.parseInt(key.slice(hexadecimal ? 2 : 1), hexadecimal ? 16 : 10);
    return point > 0 && point <= 0x10ffff && !(point >= 0xd800 && point <= 0xdfff)
      ? String.fromCodePoint(point)
      : entity;
  });
}

function cleanSongText(value) {
  return decodeEntities(text(value).replace(/<[^>]*>/g, '')).trim();
}

/* ==================== QQ Music (QRC) ==================== */

const QQ_SEARCH_ENDPOINTS = [
  { base: 'https://shc6.y.qq.com/soso/fcgi-bin/client_search_cp', extra: { new_json: '1' } },
  { base: 'https://shc.y.qq.com/soso/fcgi-bin/client_search_cp', extra: { new_json: '1' } },
  { base: 'https://shc6.y.qq.com/soso/fcgi-bin/search_for_qq_cp', extra: {} },
];
const QQ_RICH = 'https://c.y.qq.com/qqmusic/fcgi-bin/lyric_download.fcg';
const QQ_PLAIN = 'https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg';
const QRC_LINE = /^\[(\d+),(\d+)\](.*)$/;

function qqSingerNames(value) {
  if (!Array.isArray(value)) return cleanSongText(value?.name || value);
  return value.map((s) => cleanSongText(s?.name || s)).filter(Boolean).join(', ');
}

function qqSongId(value) {
  const id = typeof value === 'number' && Number.isSafeInteger(value) && value > 0 ? String(value) : text(value).trim();
  return /^\d+$/.test(id) ? id : '';
}

function qqSongMid(value) {
  const mid = text(value).trim();
  return /^[a-z0-9_-]{1,64}$/i.test(mid) && mid !== '0' ? mid : '';
}

function formatLrcTime(ms) {
  const safe = Math.max(0, Number(ms) || 0);
  const m = Math.floor(safe / 60000);
  const s = Math.floor(safe / 1000) % 60;
  const r = Math.floor(safe % 1000);
  return `[${String(m).padStart(2, '0')}:${String(s).padStart(2, '0')}.${String(r).padStart(3, '0')}]`;
}

function qrcToLineLrc(payload) {
  if (!hasText(payload)) return '';
  return text(payload)
    .replace(/\r/g, '')
    .split('\n')
    .flatMap((raw) => {
      const line = raw.trim();
      const match = QRC_LINE.exec(line);
      if (!match) return /^\[\d{1,3}:\d{2}(?:[.:]\d+)?\]/.test(line) ? [line] : [];
      const start = Number(match[1]);
      const lyric = match[3].replace(/\(\d+,\d+(?:,\d+)?\)/g, '').trim();
      return Number.isFinite(start) && lyric ? [`${formatLrcTime(start)}${lyric}`] : [];
    })
    .join('\n');
}

function qrcToWordYrc(payload) {
  if (!hasText(payload)) return '';
  return text(payload)
    .replace(/\r/g, '')
    .split('\n')
    .flatMap((raw) => {
      const line = QRC_LINE.exec(raw.trim());
      if (!line) return [];
      const body = line[3];
      const markers = [...body.matchAll(/\((\d+),(\d+)(?:,\d+)?\)/g)];
      if (!markers.length) return [];
      let cursor = 0;
      let words = '';
      for (const marker of markers) {
        words += `(${marker[1]},${marker[2]})${body.slice(cursor, marker.index)}`;
        cursor = marker.index + marker[0].length;
      }
      words += body.slice(cursor);
      return [`[${line[1]},${line[2]}]${words}`];
    })
    .join('\n');
}

function hasQrcWordTiming(payload) {
  return /^\[\d+,\d+\]/m.test(payload) && /\(\d+,\d+(?:,\d+)?\)/.test(payload);
}

function extractQqTrack(response, tag) {
  const expression = new RegExp(`<${tag}(?:\\s[^>]*)?><!\\[CDATA\\[([\\s\\S]*?)]]></${tag}>`, 'i');
  return expression.exec(text(response))?.[1]?.trim() || '';
}

async function decodeQqTrack(payload) {
  const normalized = text(payload).trim();
  if (normalized.length >= 16 && normalized.length % 2 === 0 && /^[0-9a-f]+$/i.test(normalized)) {
    return decodeQqQrc(normalized);
  }
  return normalized;
}

function extractQqLyricContent(payload) {
  const match = /LyricContent="([\s\S]*?)"/i.exec(text(payload));
  return decodeEntities(match?.[1] || payload)
    .replace(/&#10;/g, '\n')
    .replace(/&#13;/g, '');
}

function cleanQqTranslation(lyrics) {
  return text(lyrics)
    .split('\n')
    .filter((line) => {
      const body = line.replace(/^(\[[^\]]+\])+/, '').trim();
      return (
        body !== '//' &&
        !body.includes('QQ音乐享有本翻译作品的著作权') &&
        !body.includes('TME享有本翻译作品的著作权')
      );
    })
    .join('\n');
}

function isUsableQqLyrics(lyrics, title) {
  const lines = tcrrryLyricBody(text(lyrics).replace(/\r/g, '').split('\n'));
  if (!lines.length) return false;
  if (lines.length !== 1) return true;
  const candidateTitle = lines[0].split(/\s+[-–—]\s+/, 1)[0];
  const norm = (s) => cleanSongText(s).normalize('NFKC').toLowerCase().replace(/[^\p{L}\p{N}]/gu, '');
  return norm(candidateTitle) !== norm(title);
}

function parseJsonBytes(bytes) {
  const parse = (enc) => JSON.parse(new TextDecoder(enc, { fatal: true }).decode(bytes).replace(/^\uFEFF/, ''));
  try {
    return parse('utf-8');
  } catch {
    return parse('gbk');
  }
}

export function parseQqSearchCandidates(data) {
  const songs = data?.data?.song?.list;
  if (!Array.isArray(songs)) return [];
  const seen = new Set();
  return songs.flatMap((song, searchIndex) => {
    const id = qqSongMid(song?.mid || song?.songmid);
    const title = cleanSongText(song?.name || song?.title || song?.songname || song?.songorig);
    const artist = qqSingerNames(song?.singer) || cleanSongText(song?.singername);
    if (!id || !title || !artist || seen.has(id)) return [];
    seen.add(id);
    const richId = qqSongId(song?.id ?? song?.songid);
    const album = cleanSongText(song?.album?.name || song?.album?.title || song?.albumname);
    return [
      {
        id,
        title,
        artist,
        album,
        duration: positive(song?.interval),
        searchIndex,
        ...(richId ? { extra: { songId: richId } } : {}),
      },
    ];
  });
}

async function searchQqSongs(requestJSON, keyword, signal) {
  checkAbort(signal);
  const q = text(keyword).trim();
  if (!q) return [];
  let anySucceeded = false;
  let lastErr = null;
  let rateLimitErr = null;
  for (const endpoint of QQ_SEARCH_ENDPOINTS) {
    checkAbort(signal);
    const url = apiURL(endpoint.base, {
      ...endpoint.extra,
      format: 'json',
      inCharset: 'utf8',
      outCharset: 'utf-8',
      p: '1',
      n: String(SEARCH_LIMIT),
      w: q,
    });
    try {
      const data = await requestJSON(url, { signal, headers: { Accept: 'application/json' } });
      anySucceeded = true;
      const candidates = parseQqSearchCandidates(data);
      if (candidates.length > 0) return candidates;
    } catch (err) {
      if (signal?.aborted || err?.name === 'AbortError') throw err;
      lastErr = err;
      if (err?.status === 429 && !rateLimitErr) rateLimitErr = err;
    }
  }
  if (!anySucceeded && (rateLimitErr || lastErr)) {
    throw rateLimitErr || lastErr;
  }
  return [];
}

async function resolveQqNumericSongId(requestJSON, mid, signal) {
  const cleanMid = qqSongMid(mid);
  if (!cleanMid) return '';
  checkAbort(signal);
  try {
    const data = await requestJSON('https://u.y.qq.com/cgi-bin/musicu.fcg', {
      method: 'POST',
      signal,
      timeoutMs: 3200,
      headers: {
        'Content-Type': 'application/json; charset=UTF-8',
        Referer: 'https://y.qq.com/',
        Accept: 'application/json',
      },
      body: JSON.stringify({
        comm: { ct: 24, cv: 0 },
        songinfo: {
          method: 'get_song_detail_yqq',
          module: 'music.pf_song_detail_svr',
          param: { song_mid: cleanMid, song_type: 0 },
        },
      }),
    });
    const trackInfo = data?.songinfo?.data?.track_info || data?.songinfo?.data?.info;
    return qqSongId(trackInfo?.id ?? trackInfo?.songid);
  } catch (err) {
    if (signal?.aborted || err?.name === 'AbortError') throw err;
    return '';
  }
}

async function fetchQqLyrics(requestJSON, candidate, signal) {
  checkAbort(signal);
  let richId = qqSongId(candidate.extra?.songId ?? candidate.songId);
  const mid = qqSongMid(candidate.id);
  if (!richId && mid) {
    richId = await resolveQqNumericSongId(requestJSON, mid, signal);
  }
  let richErr = null;
  if (richId) {
    try {
      const xml = await requestJSON(QQ_RICH, {
        method: 'POST',
        signal,
        responseType: 'text',
        headers: {
          Accept: 'text/plain, application/xml;q=0.9, */*;q=0.1',
          'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8',
        },
        body: new URLSearchParams({
          version: '15',
          miniversion: '82',
          lrctype: '4',
          roma: '1',
          musicid: richId,
        }).toString(),
      });
      if (/<result>\s*0\s*<\/result>/.test(text(xml))) {
        const encrypted = extractQqTrack(xml, 'content');
        if (encrypted) {
          const original = extractQqLyricContent(await decodeQqTrack(encrypted));
          const lineContent = qrcToLineLrc(original);
          if (isUsableQqLyrics(lineContent, candidate.title)) {
            let translation = '';
            const tsRaw = extractQqTrack(xml, 'contentts');
            if (tsRaw) {
              try {
                translation = qrcToLineLrc(extractQqLyricContent(await decodeQqTrack(tsRaw)));
              } catch {}
            }
            const words = hasQrcWordTiming(original) ? qrcToWordYrc(original) : '';
            const hasWords = hasText(words);
            return {
              format: hasWords ? 'yrc' : 'lrc',
              content: hasWords ? words : lineContent,
              translation: cleanQqTranslation(translation),
              lineContent: hasWords ? lineContent : '',
              language: 'zh',
            };
          }
        }
      }
    } catch (err) {
      checkAbort(signal);
      richErr = err;
    }
  }

  const midForPlain = mid || qqSongMid(candidate.id);
  if (!midForPlain) {
    if (richErr) throw richErr;
    return null;
  }
  try {
    const url = apiURL(QQ_PLAIN, { songmid: midForPlain, format: 'json', nobase64: '1', trans: '1' });
    const bytes = await requestJSON(url, { signal, responseType: 'bytes', headers: { Accept: 'application/json' } });
    const data = parseJsonBytes(bytes);
    const lineContent = decodeEntities(data?.lyric);
    if (!isUsableQqLyrics(lineContent, candidate.title)) return null;
    return {
      format: 'lrc',
      content: lineContent,
      translation: cleanQqTranslation(decodeEntities(data?.trans)),
      language: 'zh',
    };
  } catch (err) {
    checkAbort(signal);
    if (err?.status === 429 || richErr?.status === 429) {
      throw err?.status === 429 ? err : richErr;
    }
    if (err?.status >= 500 || err?.isNetwork || err?.isTimeout) {
      throw err;
    }
    return null;
  }
}

/* ==================== NetEase EAPI Crypto ==================== */

function hex(bytes) {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

function md5(value) {
  const bytes = encoder.encode(value);
  const buffer = new Uint8Array(Math.ceil((bytes.length + 9) / 64) * 64);
  buffer.set(bytes);
  buffer[bytes.length] = 0x80;
  const view = new DataView(buffer.buffer);
  view.setUint32(buffer.length - 8, (bytes.length * 8) >>> 0, true);
  view.setUint32(buffer.length - 4, Math.floor(bytes.length / 0x20000000), true);
  const shifts = [
    [7, 12, 17, 22],
    [5, 9, 14, 20],
    [4, 11, 16, 23],
    [6, 10, 15, 21],
  ];
  let a0 = 0x67452301;
  let b0 = 0xefcdab89;
  let c0 = 0x98badcfe;
  let d0 = 0x10325476;
  for (let offset = 0; offset < buffer.length; offset += 64) {
    let a = a0;
    let b = b0;
    let c = c0;
    let d = d0;
    for (let i = 0; i < 64; i++) {
      const round = i >>> 4;
      const f =
        round === 0
          ? (b & c) | (~b & d)
          : round === 1
            ? (d & b) | (~d & c)
            : round === 2
              ? b ^ c ^ d
              : c ^ (b | ~d);
      const g = round === 0 ? i : round === 1 ? (5 * i + 1) % 16 : round === 2 ? (3 * i + 5) % 16 : (7 * i) % 16;
      const sum = (a + f + Math.floor(Math.abs(Math.sin(i + 1)) * 0x100000000) + view.getUint32(offset + g * 4, true)) | 0;
      const shift = shifts[round][i % 4];
      const next = (b + ((sum << shift) | (sum >>> (32 - shift)))) | 0;
      a = d;
      d = c;
      c = b;
      b = next;
    }
    a0 = (a0 + a) | 0;
    b0 = (b0 + b) | 0;
    c0 = (c0 + c) | 0;
    d0 = (d0 + d) | 0;
  }
  const result = new Uint8Array(16);
  const digest = new DataView(result.buffer);
  [a0, b0, c0, d0].forEach((word, index) => digest.setUint32(index * 4, word, true));
  return hex(result);
}

async function aesEcb(value, keyText, signal) {
  checkAbort(signal);
  const subtle = globalThis.crypto?.subtle;
  const key = await subtle.importKey('raw', encoder.encode(keyText), 'AES-CBC', false, ['encrypt']);
  const bytes = encoder.encode(value);
  const padding = 16 - (bytes.length % 16);
  const padded = new Uint8Array(bytes.length + padding);
  padded.set(bytes);
  padded.fill(padding, bytes.length);
  const output = new Uint8Array(padded.length);
  for (let start = 0; start < padded.length; start += 256) {
    checkAbort(signal);
    const blocks = [];
    for (let offset = start; offset < Math.min(start + 256, padded.length); offset += 16) {
      blocks.push(
        subtle
          .encrypt({ name: 'AES-CBC', iv: new Uint8Array(16) }, key, padded.slice(offset, offset + 16))
          .then((result) => output.set(new Uint8Array(result, 0, 16), offset))
      );
    }
    await Promise.all(blocks);
  }
  return hex(output).toUpperCase();
}

function lyricFormat(content) {
  if (/(?:^|\n)\s*\[\d+,\d+\].*?<\d+,\d+,\d+>/m.test(content)) return 'krc';
  return /\[\d+:\d{2}(?:[.:]\d+)?\]/.test(content) ? 'lrc' : 'text';
}

function neteaseTrackFormat(content) {
  return /^\s*\[\d+,\d+\]/m.test(content) ? 'yrc' : lyricFormat(content);
}

function neteaseLyricsPayload(data) {
  const lrc = lyricText(data?.lrc);
  const yrc = lyricText(data?.yrc);
  const klyric = lyricText(data?.klyric);
  const word = hasText(yrc) ? yrc : hasText(klyric) ? klyric : '';
  const content = word || lrc;
  if (!hasText(content)) return null;
  const translation = lyricText(data?.ytlrc) || lyricText(data?.ytlyric) || lyricText(data?.tlyric);
  return {
    format: hasText(word) ? 'yrc' : lyricFormat(lrc),
    content,
    translation,
    translationFormat: neteaseTrackFormat(translation),
    lineContent: hasText(word) ? lrc : '',
    language: 'zh',
  };
}

function mergeNeteaseTracks(primary, other) {
  if (!other) return primary;
  const translationSource = primary.translation ? primary : other;
  return {
    ...primary,
    translation: translationSource.translation,
    translationFormat: translationSource.translationFormat,
    lineContent:
      primary.lineContent ||
      other.lineContent ||
      (primary.format === 'yrc' && other.format !== 'yrc' ? other.content : ''),
  };
}

function decodeBase64Text(content) {
  if (typeof content !== 'string' || content.length > 3 * 1024 * 1024) return '';
  return Buffer.from(content, 'base64').toString('utf8');
}

/* ==================== Unified Provider Class ==================== */

export class PlatformLyricsProviders {
  constructor({ requestJSON = nodeRequestJSON } = {}) {
    this.requestJSON = requestJSON;
  }

  async eapi(endpointPath, params, signal) {
    const body = JSON.stringify({
      ...params,
      e_r: false,
      header: JSON.stringify({ os: 'pc', appver: '3.0.18', requestId: `${Date.now()}_0` }),
    });
    const apiPath = endpointPath.replace(/^\/eapi\//, '/api/');
    const checksum = md5(`nobody${apiPath}use${body}md5forencrypt`);
    const encrypted = await aesEcb(`${apiPath}-36cd479b6b5-${body}-36cd479b6b5-${checksum}`, 'e82ckenh8dichen8', signal);
    const data = await this.requestJSON(`https://interface.music.163.com${endpointPath}`, {
      method: 'POST',
      signal,
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ params: encrypted }).toString(),
    });
    apiError('NetEase', data, 'code', [200]);
    return data;
  }

  async neteaseDirect(endpointPath, params, signal, post = false) {
    const endpoint = `https://music.163.com${endpointPath}`;
    const url = post ? endpoint : apiURL(endpoint, params);
    const options = { signal, headers: { Accept: 'application/json' } };
    if (post) {
      options.method = 'POST';
      options.headers['Content-Type'] = 'application/x-www-form-urlencoded; charset=UTF-8';
      options.body = new URLSearchParams(params).toString();
    }
    const data = await this.requestJSON(url, options);
    apiError('NetEase', data, 'code', [200]);
    return data;
  }

  async neteaseSearch(keyword, signal) {
    const params = { s: keyword, type: 1, limit: SEARCH_LIMIT, offset: 0 };
    try {
      const data = await this.neteaseDirect('/api/cloudsearch/pc', params, signal, true);
      if (Array.isArray(data.result?.songs)) return data;
    } catch {
      checkAbort(signal);
    }
    return this.eapi('/eapi/cloudsearch/pc', params, signal);
  }

  async neteaseLyrics(id, songInfo, candidate, signal) {
    const params = { os: 'pc', id, lv: -1, kv: -1, tv: -1, yv: -1, rv: -1 };
    let direct = null;
    let directPrecision = 0;
    try {
      const data = await this.neteaseDirect('/api/song/lyric', params, signal);
      direct = neteaseLyricsPayload(data);
      directPrecision = lyricsPrecision(await parseFallbackLyrics(direct, songInfo, candidate));
      if (directPrecision === 3) return direct;
    } catch {
      checkAbort(signal);
    }
    try {
      const data = await this.eapi(
        '/eapi/song/lyric/v1',
        { id, lv: -1, tv: -1, rv: -1, yv: -1, ytv: -1, yrv: -1 },
        signal
      );
      const fallback = neteaseLyricsPayload(data);
      const fallbackPrecision = lyricsPrecision(await parseFallbackLyrics(fallback, songInfo, candidate));
      if (fallbackPrecision > directPrecision) return mergeNeteaseTracks(fallback, direct);
      return directPrecision > 0 ? mergeNeteaseTracks(direct, fallback) : fallback || direct;
    } catch {
      checkAbort(signal);
      return direct;
    }
  }

  async search(provider, keyword, signal) {
    checkAbort(signal);
    if (!hasText(keyword) || keyword.length > 1024) return [];
    let candidates = [];
    if (provider === 'qq') {
      candidates = await searchQqSongs(this.requestJSON, keyword, signal);
    } else if (provider === 'kugou') {
      const data = await this.requestJSON(
        apiURL('https://songsearch.kugou.com/song_search_v2', {
          keyword,
          platform: 'WebFilter',
          format: 'json',
          page: '1',
          pagesize: String(SEARCH_LIMIT),
          userid: '-1',
          clientver: '',
          tag: 'em',
          filter: '2',
          iscorrection: '1',
          privilege_filter: '0',
        }),
        { signal }
      );
      apiError('Kugou', data, 'status', [1]);
      candidates = list(data.data?.lists).map((song, searchIndex) => ({
        id: validHash(song.FileHash || song.SQFileHash || song.HQFileHash),
        title: cleanSongText(song.SongName),
        artist: cleanSongText(song.SingerName) || names(song.Singers),
        album: cleanSongText(song.AlbumName),
        duration: seconds(song.Duration),
        searchIndex,
        extra: { albumAudioId: idText(song.AlbumAudioId ?? song.album_audio_id) },
      }));
    } else if (provider === 'netease') {
      const data = await this.neteaseSearch(keyword, signal);
      candidates = list(data.result?.songs).map((song, searchIndex) => ({
        id: numericId(song.id),
        title: text(song.name),
        artist: names(song.ar || song.artists),
        album: text((song.al || song.album)?.name),
        duration: seconds(song.dt ?? song.duration, true),
        searchIndex,
      }));
    } else if (provider === 'soda') {
      const data = await this.requestJSON(
        apiURL('https://api.qishui.com/luna/search/track', {
          q: keyword,
          cursor: '0',
          count: String(SEARCH_LIMIT),
          aid: '386088',
          device_platform: 'android',
          os: 'android',
          ssmix: 'a',
          cdid: '46556f98-1720-4248-83da-62b74b60b46a',
          channel: 'xiaomi_8478_64',
          app_name: 'luna',
          version_code: '100198030',
          version_name: '19.8.0',
          manifest_version_code: '100198030',
          update_version_code: '100198030',
          resolution: '1080*1920',
          dpi: '480',
          device_type: 'ABR-AL80',
          device_brand: 'HUAWEI',
          language: 'zh',
          os_api: '35',
          os_version: '15',
          ac: 'wifi',
          device_model: 'ABR-AL80',
          package: 'com.luna.music',
          sim_region: 'cn',
          iid: '2204957404569386',
          device_id: '2204957404565290',
          _rticket: String(Date.now()),
        }),
        { signal }
      );
      apiError('Soda', data, 'status_code', [0]);
      const root = data.data?.result_groups ? data.data : data;
      candidates = list(root.result_groups)
        .flatMap((group) => list(group.data))
        .map((item, searchIndex) => {
          const song = item?.entity?.track || {};
          return {
            id: numericId(song.id),
            title: text(song.name),
            artist: names(song.artists),
            album: text(song.album?.name),
            duration: seconds(song.duration, true),
            searchIndex,
          };
        });
    }
    checkAbort(signal);
    return uniqueCandidates(candidates);
  }

  async lyrics(provider, candidate, songInfo = {}, signal) {
    checkAbort(signal);
    if (provider === 'qq') return fetchQqLyrics(this.requestJSON, candidate, signal);
    if (provider === 'netease') {
      const id = numericId(candidate?.id);
      if (!id) return null;
      const payload = await this.neteaseLyrics(id, songInfo, candidate, signal);
      if (!payload) return null;
      if (
        payload.format === 'yrc' &&
        hasText(payload.lineContent) &&
        !lyricsPrecision(await parseFallbackLyrics(payload, songInfo, candidate))
      ) {
        return { ...payload, format: lyricFormat(payload.lineContent), content: payload.lineContent, lineContent: '' };
      }
      return payload;
    }
    if (provider === 'soda') {
      const id = numericId(candidate?.id);
      if (!id) return null;
      const data = await this.requestJSON(
        apiURL('https://beta-luna.douyin.com/luna/h5/seo_track', {
          track_id: id,
          device_platform: 'web',
        }),
        { signal }
      );
      apiError('Soda', data, 'status_code', [0]);
      const lyric = data.seo_track?.lyric || data.lyric || data.data?.seo_track?.lyric || data.data?.lyric;
      const content = lyricText(lyric);
      if (!hasText(content)) return null;
      return {
        format: lyricFormat(content),
        content,
        translation: lyricText(lyric?.translations?.cn) || lyricText(lyric?.translations?.zh),
        language: 'zh',
      };
    }
    if (provider === 'kugou') {
      if (!validHash(candidate?.id)) return null;
      const data = await this.requestJSON(
        apiURL('https://krcs.kugou.com/search', {
          ver: '1',
          client: 'mobi',
          hash: candidate.id,
          duration: String(Math.round(positive(candidate.duration || songInfo.duration) * 1000)),
          album_audio_id: candidate.extra?.albumAudioId || '',
        }),
        { signal }
      );
      apiError('Kugou lyrics', data, 'status', [200, 1]);
      let best = null;
      let bestPrecision = 0;
      const items = list(data.candidates).filter((item) => {
        if (!numericId(item.id) || !hasText(item.accesskey)) return false;
        return (
          !item.song ||
          !item.singer ||
          rankTcrrryCandidates(
            candidate,
            [
              {
                title: cleanSongText(item.song),
                artist: cleanSongText(item.singer),
                duration: seconds(item.duration, true),
              },
            ],
            { allowRankFallback: false }
          ).length > 0
        );
      });
      for (const item of items.slice(0, 3)) {
        checkAbort(signal);
        try {
          const download = await this.requestJSON(
            apiURL('https://lyrics.kugou.com/download', {
              ver: '1',
              client: 'pc',
              id: idText(item.id),
              accesskey: item.accesskey,
              fmt: 'krc',
              charset: 'utf8',
            }),
            { signal }
          );
          if (!hasText(download.content)) continue;
          const isLrc = download.fmt === 'lrc' || Number(download.contenttype) === 2;
          const content = isLrc ? decodeBase64Text(download.content) : download.content;
          const payload = { format: isLrc ? lyricFormat(content) : 'krc-base64', content, language: 'zh' };
          const precision = lyricsPrecision(await parseFallbackLyrics(payload, songInfo, candidate));
          if (precision > bestPrecision) {
            best = payload;
            bestPrecision = precision;
          }
          if (precision === 3) break;
        } catch {
          checkAbort(signal);
        }
      }
      return best;
    }
    return null;
  }
}
