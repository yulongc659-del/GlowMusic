import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { writeFileAtomicSync } from './atomicFs.mjs';
import {
  backfillParsedTranslationsFromLrc,
  backfillTtmlTranslationsFromLrc,
  isEffectivelyInstrumentalOrEmpty,
  lyricsNeedChineseTranslation,
  lyricsPrecision,
  parseFallbackLyrics,
  rankFallbackCandidates,
  structuredLyricsToTtml,
  tcrrryLyricBody,
  ttmlHasTranslations,
} from './providers/fallbackParser.mjs';
import { nodeRequestJSON, PlatformLyricsProviders } from './providers/platformProviders.mjs';
import {
  coreTitle,
  hasMismatchedEditionTag,
  lookupItunesTrack,
  normalize,
  rankTcrrryCandidates,
  sameTcrrryRecording,
  tcrrrySearchPlans,
  textSimilarity,
  toSimplifiedChinese,
  versionTags,
} from './providers/tcrrryMatch.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
let activeCacheDir = process.env.GLOW_DATA_DIR
  ? path.join(path.resolve(process.env.GLOW_DATA_DIR), 'lyrics-cache')
  : path.join(__dirname, '.lyrics-cache');
const CACHE_VERSION = 'v6';
const FULL_CACHE_TTL_MS = 30 * 24 * 3600 * 1000;
const DEGRADED_CACHE_TTL_MS = 6 * 3600 * 1000;
const HOST_COOLDOWN_MS = 3 * 60 * 1000;
const failedHostUntil = new Map();

function getCacheDir() {
  try {
    fs.mkdirSync(activeCacheDir, { recursive: true });
  } catch {}
  return activeCacheDir;
}

function getLunaBeatCachePath() {
  return path.join(getCacheDir(), 'lunabeat-songs.json');
}

function getAmLyricsCachePath() {
  return path.join(getCacheDir(), 'zennmn-am-lyrics-index.json');
}

export function setLyricsCacheDir(dir) {
  if (!dir) return;
  activeCacheDir = path.join(path.resolve(dir), 'lyrics-cache');
  getCacheDir();
}

function getUrlHost(rawUrl) {
  try {
    return new URL(rawUrl).hostname.toLowerCase();
  } catch {
    return '';
  }
}

function isHostInCooldown(rawUrl) {
  const host = getUrlHost(rawUrl);
  if (!host) return false;
  const until = failedHostUntil.get(host) || 0;
  if (until > Date.now()) return true;
  if (until > 0) failedHostUntil.delete(host);
  return false;
}

function markHostCooldown(rawUrl) {
  const host = getUrlHost(rawUrl);
  if (host) failedHostUntil.set(host, Date.now() + HOST_COOLDOWN_MS);
}

const LUNABEAT_BASE = 'https://2755337087.github.io/ttml-hub/';

const AMLYRICS_INDEX_URLS = [
  'https://cdn.jsdelivr.net/gh/Zennmn/am-lyrics@main/index.json',
  'https://fastly.jsdelivr.net/gh/Zennmn/am-lyrics@main/index.json',
  'https://raw.githubusercontent.com/Zennmn/am-lyrics/main/index.json',
];
const AMLYRICS_RAW_BASES = [
  'https://cdn.jsdelivr.net/gh/Zennmn/am-lyrics@main/',
  'https://fastly.jsdelivr.net/gh/Zennmn/am-lyrics@main/',
  'https://raw.githubusercontent.com/Zennmn/am-lyrics/main/',
];

const AMLL_DB_BASES = [
  'https://fastly.jsdelivr.net/gh/Steve-xmh/amll-ttml-db@main/am-lyrics/',
  'https://cdn.jsdelivr.net/gh/Steve-xmh/amll-ttml-db@main/am-lyrics/',
];

export const LYRIC_SOURCE_PREFS = [
  { id: 'auto', label: '自动最优' },
  { id: 'ttml', label: 'TTML 精校' },
  { id: 'qq', label: 'QQ 音乐' },
  { id: 'kugou', label: '酷狗音乐' },
  { id: 'netease', label: '网易云' },
  { id: 'soda', label: '汽水音乐' },
  { id: 'lrclib', label: 'LRCLIB' },
];

const VALID_SOURCE_PREFS = new Set(LYRIC_SOURCE_PREFS.map((p) => p.id));

const platformProviders = new PlatformLyricsProviders({ requestJSON: nodeRequestJSON });

let lunaBeatSongs = null;
let lunaBeatIndex = null;
let lunaBeatLoading = null;
let lunaBeatRefreshing = false;
let amLyricsEntries = null;
let amLyricsIndex = null;
let amLyricsLoading = null;
let amLyricsRefreshing = false;

export function resetLyricsFetcherStateForTests() {
  failedHostUntil.clear();
  lunaBeatSongs = null;
  lunaBeatIndex = null;
  lunaBeatLoading = null;
  lunaBeatRefreshing = false;
  amLyricsEntries = null;
  amLyricsIndex = null;
  amLyricsLoading = null;
  amLyricsRefreshing = false;
}

/**
 * Builds the versioned, edition- and album-aware cache key so Studio vs Live/Remix
 * editions of the same title/artist/duration NEVER collide in disk cache.
 */
export function buildLyricsCacheKey({
  title = '',
  artist = '',
  album = '',
  durationSec = 0,
  sourcePref = 'auto',
  storefront = 'cn',
  trackId = '',
  qqSongId = '',
  autoBackfillTranslation = true,
} = {}) {
  const norm = normalizeTrackQuery(title, artist, album);
  const pref = VALID_SOURCE_PREFS.has(sourcePref) ? sourcePref : 'auto';
  const sf = String(storefront || 'cn').toLowerCase();
  const durBucket = durationSec > 10 ? Math.round(durationSec / 4) : 0;
  const editionTags = [...new Set([...versionTags(norm.title), ...versionTags(norm.album)])].sort().join(',');
  return `${CACHE_VERSION}|${pref}|${sf}|${trackId || ''}|${qqSongId || ''}|${autoBackfillTranslation ? '1' : '0'}|${normalize(norm.title)}|${normalize(norm.artist)}|${normalize(norm.album)}|${editionTags}|${durBucket}`;
}

/**
 * Windows Apple Music SMTC often formats artist as "G.E.M.邓紫棋 — 启示录" (Artist — Album).
 * Cleanly separates artist and album before lyric matching.
 */
export function normalizeTrackQuery(rawTitle = '', rawArtist = '', rawAlbum = '') {
  let title = String(rawTitle || '').trim();
  let artist = String(rawArtist || '').trim();
  let album = String(rawAlbum || '').trim();

  if (artist.includes(' — ')) {
    const [a, alb] = artist.split(' — ');
    artist = a.trim();
    if (!album && alb) album = alb.trim();
  } else if (artist.includes(' – ')) {
    const [a, alb] = artist.split(' – ');
    artist = a.trim();
    if (!album && alb) album = alb.trim();
  }

  return { title, artist, album };
}

function isHtmlErrorPage(text) {
  return /^\s*(?:<!doctype\s+html|<html\b|<head\b|<body\b)/i.test(String(text || ''));
}

function validateMirrorPayload(text, contentType, options = {}) {
  if (!text || !text.trim()) return false;
  if (typeof options.validate === 'function') {
    return Boolean(options.validate(text, contentType));
  }
  const expect = options.expect || 'text';
  if (expect === 'json') {
    if (isHtmlErrorPage(text)) return false;
    try {
      const parsed = JSON.parse(text);
      return parsed !== null && typeof parsed === 'object';
    } catch {
      return false;
    }
  }
  if (expect === 'ttml') {
    if (isHtmlErrorPage(text)) return false;
    return /<tt\b/i.test(text) || /<p\b/i.test(text);
  }
  return true;
}

export async function fetchTextWithMirrors(urls, timeoutMs = 7000, signal, options = {}) {
  if (!Array.isArray(urls) || urls.length === 0 || signal?.aborted) return '';
  const active = urls.filter((u) => !isHostInCooldown(u));
  const candidates = active.length > 0 ? active : urls;

  // Race non-cooled mirrors concurrently; first structurally valid HTTP 200 payload wins!
  const raceController = new AbortController();
  const onParentAbort = () => raceController.abort();
  signal?.addEventListener('abort', onParentAbort, { once: true });

  const tasks = candidates.map(async (url) => {
    const reqCtrl = new AbortController();
    const onRaceAbort = () => reqCtrl.abort();
    raceController.signal.addEventListener('abort', onRaceAbort, { once: true });
    const timer = setTimeout(() => reqCtrl.abort(), timeoutMs);
    try {
      const res = await fetch(url, {
        headers: { 'User-Agent': 'GlowMusic/3.0' },
        signal: reqCtrl.signal,
      });
      if (!res.ok) {
        // HTTP 404 is normal missing track — do NOT put host in cooldown!
        if (res.status >= 500 || res.status === 429) {
          markHostCooldown(url);
        }
        const err = new Error(`HTTP ${res.status}`);
        err.status = res.status;
        const ra = Number(res.headers?.get?.('retry-after') || 0);
        if (Number.isFinite(ra) && ra > 0) err.retryAfterSec = Math.round(ra);
        options.onError?.(err, url);
        throw err;
      }
      const text = await res.text();
      const contentType = res.headers?.get?.('content-type') || '';
      if (!validateMirrorPayload(text, contentType, options)) {
        markHostCooldown(url);
        const err = new Error('Invalid mirror payload');
        err.isInvalidPayload = true;
        options.onError?.(err, url);
        throw err;
      }
      raceController.abort();
      return text;
    } catch (err) {
      if (
        !signal?.aborted &&
        !raceController.signal.aborted &&
        !String(err?.message || '').startsWith('HTTP ') &&
        !err?.isInvalidPayload
      ) {
        markHostCooldown(url);
        options.onError?.(err, url);
      }
      throw err;
    } finally {
      clearTimeout(timer);
      raceController.signal.removeEventListener('abort', onRaceAbort);
    }
  });

  try {
    return await Promise.any(tasks);
  } catch {
    return '';
  } finally {
    signal?.removeEventListener('abort', onParentAbort);
  }
}

/**
 * Runs prioritized async tasks concurrently and returns early as soon as a high-priority
 * early winner arrives (or a lower-priority winner survives a short bounded grace window),
 * aborting slow lower-priority siblings instead of waiting for `Promise.allSettled`.
 */
export async function racePrioritized(taskFns, { isEarlyWinner, graceWindowMs = 450, signal } = {}) {
  if (!Array.isArray(taskFns) || taskFns.length === 0) {
    return { winnerIndex: -1, winner: null, outcomes: [] };
  }
  const raceCtrl = new AbortController();
  const onParentAbort = () => raceCtrl.abort();
  if (signal?.aborted) raceCtrl.abort();
  else signal?.addEventListener('abort', onParentAbort, { once: true });

  const outcomes = new Array(taskFns.length);
  let settledCount = 0;
  let resolved = false;
  let graceTimer = null;

  return new Promise((resolve) => {
    const finish = () => {
      if (resolved) return;
      resolved = true;
      if (graceTimer) {
        clearTimeout(graceTimer);
        graceTimer = null;
      }
      raceCtrl.abort();
      signal?.removeEventListener('abort', onParentAbort);

      let winnerIndex = -1;
      let winner = null;
      for (let i = 0; i < outcomes.length; i += 1) {
        const o = outcomes[i];
        if (o?.status === 'fulfilled' && o.value) {
          if (winnerIndex === -1 || (isEarlyWinner?.(o.value) && !isEarlyWinner?.(winner))) {
            winnerIndex = i;
            winner = o.value;
          }
          if (isEarlyWinner?.(o.value)) break;
        }
      }
      resolve({ winnerIndex, winner, outcomes });
    };

    const evaluateEarlyExit = () => {
      if (resolved) return;
      if (settledCount >= taskFns.length) {
        finish();
        return;
      }
      // Check highest-priority ready early winner
      let bestEarlyIdx = -1;
      for (let i = 0; i < outcomes.length; i += 1) {
        const o = outcomes[i];
        if (o?.status === 'fulfilled' && o.value && isEarlyWinner?.(o.value)) {
          bestEarlyIdx = i;
          break;
        }
      }
      if (bestEarlyIdx < 0) return;

      // If all higher-priority tasks [0 .. bestEarlyIdx - 1] have already settled, return IMMEDIATELY!
      let higherPending = false;
      for (let i = 0; i < bestEarlyIdx; i += 1) {
        if (!outcomes[i]) {
          higherPending = true;
          break;
        }
      }
      if (!higherPending) {
        finish();
      } else if (!graceTimer) {
        graceTimer = setTimeout(() => {
          graceTimer = null;
          finish();
        }, graceWindowMs);
      }
    };

    taskFns.forEach((fn, idx) => {
      Promise.resolve()
        .then(() => fn(raceCtrl.signal))
        .then(
          (value) => {
            outcomes[idx] = { status: 'fulfilled', value };
            settledCount += 1;
            evaluateEarlyExit();
          },
          (reason) => {
            outcomes[idx] = { status: 'rejected', reason };
            settledCount += 1;
            evaluateEarlyExit();
          }
        );
    });
  });
}

function equalVersionSets(a, b) {
  return a.size === b.size && [...a].every((v) => b.has(v));
}

function scoreCatalogEntry(query, entryTitle, entryArtists, entryAlbums = []) {
  const qTitle = query.title;
  const qArtist = query.artist;
  const qAlbum = query.album;

  if (!equalVersionSets(versionTags(qTitle), versionTags(entryTitle))) return 0;
  if (hasMismatchedEditionTag(qTitle, qAlbum || '', `${entryTitle} ${entryAlbums.join(' ')}`)) return 0;

  const tSim = Math.max(
    textSimilarity(qTitle, entryTitle),
    textSimilarity(coreTitle(qTitle) || qTitle, coreTitle(entryTitle) || entryTitle)
  );
  if (tSim < 0.85) return 0;

  const artistStr = Array.isArray(entryArtists) ? entryArtists.join(', ') : String(entryArtists || '');
  let aSim = 0;
  if (qArtist && artistStr) {
    const qa = normalize(qArtist);
    const ea = normalize(artistStr);
    if (qa === ea) aSim = 1;
    else if (qa && ea && (qa.includes(ea) || ea.includes(qa))) aSim = 0.92;
    else aSim = textSimilarity(qArtist, artistStr);
    if (aSim < 0.65) return 0;
  } else if (qArtist) {
    return 0;
  } else {
    aSim = 0.7;
  }

  let albBonus = 0;
  if (qAlbum && entryAlbums.length > 0) {
    const bestAlb = Math.max(...entryAlbums.map((al) => textSimilarity(qAlbum, al)));
    if (bestAlb >= 0.8) albBonus = 15;
  }

  return tSim * 65 + aSim * 35 + albBonus;
}

function ttmlIsSyllableSynced(ttmlXml) {
  const xml = String(ttmlXml || '');
  if (/itunes:timing=["']Word["']/i.test(xml)) return true;
  return /<span\b[^>]*\bbegin=["'][^"']+["'][^>]*>/i.test(xml);
}

function ttmlPlainLines(ttmlXml) {
  const xml = String(ttmlXml || '');
  const matches = [...xml.matchAll(/<p\b[^>]*>([\s\S]*?)<\/p>/gi)];
  return matches
    .map((m) =>
      m[1]
        .replace(/<span\b[^>]*ttm:role=["']x-translation["'][^>]*>[\s\S]*?<\/span>/gi, '')
        .replace(/<[^>]+>/g, '')
        .replace(/&amp;/g, '&')
        .replace(/&lt;/g, '<')
        .replace(/&gt;/g, '>')
        .replace(/&quot;/g, '"')
        .trim()
    )
    .filter(Boolean);
}

/* ==================== Source 1: LunaBeat TTML Hub ==================== */

function buildCatalogLookupIndex(items, getAppleIds, getTitle) {
  const byAppleId = new Map();
  const byNormTitle = new Map();
  const byFirstChar = new Map();
  for (const item of items) {
    for (const id of getAppleIds(item)) {
      const key = String(id || '').trim();
      if (key && !byAppleId.has(key)) byAppleId.set(key, item);
    }
    const rawTitle = String(getTitle(item) || '');
    const normCore = normalize(coreTitle(rawTitle) || rawTitle);
    if (normCore) {
      let bucket = byNormTitle.get(normCore);
      if (!bucket) {
        bucket = [];
        byNormTitle.set(normCore, bucket);
      }
      bucket.push(item);

      const firstChar = Array.from(normCore)[0];
      if (firstChar) {
        let fcBucket = byFirstChar.get(firstChar);
        if (!fcBucket) {
          fcBucket = [];
          byFirstChar.set(firstChar, fcBucket);
        }
        fcBucket.push(item);
      }
    }
  }
  return { items, byAppleId, byNormTitle, byFirstChar };
}

function selectIndexedCandidates(index, queryVariants) {
  const set = new Set();
  for (const q of queryVariants) {
    const normCore = normalize(coreTitle(q?.title || '') || q?.title || '');
    if (!normCore) return index.items;
    const exact = index.byNormTitle.get(normCore);
    if (exact) {
      for (const it of exact) set.add(it);
    }
    const firstChar = Array.from(normCore)[0];
    const fc = firstChar ? index.byFirstChar.get(firstChar) : null;
    if (fc) {
      for (const it of fc) set.add(it);
    }
  }
  return set.size > 0 ? [...set] : index.items;
}

async function fetchRemoteLunaBeatIndex(signal) {
  if (isHostInCooldown(LUNABEAT_BASE) || signal?.aborted) return null;
  try {
    const manifest = await nodeRequestJSON(`${LUNABEAT_BASE}api/v1/manifest.json`, {
      timeoutMs: 3800,
      signal,
    });
    if (manifest?.index) {
      const songsUrl = new URL(manifest.index, `${LUNABEAT_BASE}api/v1/`).href;
      const data = await nodeRequestJSON(songsUrl, { timeoutMs: 5500, signal });
      if (Array.isArray(data?.songs)) {
        try {
          writeFileAtomicSync(getLunaBeatCachePath(), JSON.stringify(data), 'utf8');
        } catch {}
        return data;
      }
    }
  } catch (err) {
    if (!signal?.aborted) {
      markHostCooldown(LUNABEAT_BASE);
      console.warn('[lyricsFetcher] Failed to load LunaBeat index:', err.message);
    }
  }
  return null;
}

function setLunaBeatSongs(songs) {
  lunaBeatSongs = songs;
  lunaBeatIndex = buildCatalogLookupIndex(
    songs,
    (s) => (Array.isArray(s.sourceIds?.appleMusicId) ? s.sourceIds.appleMusicId : []),
    (s) => s.title || ''
  );
}

async function ensureLunaBeatIndex(signal) {
  if (lunaBeatIndex && lunaBeatIndex.items.length > 0) return lunaBeatIndex;
  if (lunaBeatLoading) return lunaBeatLoading;

  lunaBeatLoading = (async () => {
    let parsed = null;
    let isStale = false;
    const lunaCachePath = getLunaBeatCachePath();
    try {
      if (fs.existsSync(lunaCachePath)) {
        const stat = fs.statSync(lunaCachePath);
        const ageHours = (Date.now() - stat.mtimeMs) / 3600000;
        if (stat.size > 100) {
          const disk = JSON.parse(fs.readFileSync(lunaCachePath, 'utf8'));
          if (Array.isArray(disk?.songs) && disk.songs.length > 0) {
            parsed = disk;
            isStale = ageHours >= 12;
          }
        }
      }
    } catch {
      parsed = null;
    }

    if (parsed && isStale && !lunaBeatRefreshing) {
      lunaBeatRefreshing = true;
      void fetchRemoteLunaBeatIndex()
        .then((fresh) => {
          if (Array.isArray(fresh?.songs) && fresh.songs.length > 0) {
            setLunaBeatSongs(fresh.songs);
          }
        })
        .catch(() => {})
        .finally(() => {
          lunaBeatRefreshing = false;
        });
    }

    if (!parsed) {
      parsed = await fetchRemoteLunaBeatIndex(signal);
    }

    const songs = Array.isArray(parsed?.songs) ? parsed.songs : [];
    setLunaBeatSongs(songs);
    console.log(`[lyricsFetcher] Loaded LunaBeat TTML index: ${songs.length} tracks${isStale ? ' (stale-while-revalidate)' : ''}`);
    return lunaBeatIndex;
  })();

  try {
    return await lunaBeatLoading;
  } finally {
    lunaBeatLoading = null;
  }
}

async function fetchFromLunaBeat(query, appleIds = [], altQueries = [], signal, diag = null) {
  const index = await ensureLunaBeatIndex(signal);
  if (!index?.items?.length || signal?.aborted) return null;

  let matched = null;
  for (const rawId of appleIds) {
    const hit = index.byAppleId.get(String(rawId));
    if (hit) {
      matched = hit;
      break;
    }
  }

  if (!matched) {
    const queryVariants = [query, ...altQueries];
    const pool = selectIndexedCandidates(index, queryVariants);
    let bestScore = 0;
    for (const s of pool) {
      const albums = [...new Set([s.album, ...(Array.isArray(s.albums) ? s.albums : [])].filter(Boolean))];
      for (const q of queryVariants) {
        const score = scoreCatalogEntry(q, s.title || '', s.artists || [], albums);
        if (score > bestScore && score >= 92) {
          bestScore = score;
          matched = s;
        }
      }
    }
  }

  if (!matched?.path) {
    if (diag) diag.cleanNoMatchCount += 1;
    return null;
  }

  const ttmlUrl = new URL(matched.path, LUNABEAT_BASE).href;
  const ttml = await fetchTextWithMirrors([ttmlUrl], 5500, signal, {
    expect: 'ttml',
    onError: (err) => {
      if (!diag || signal?.aborted) return;
      if (err?.status === 429) {
        diag.rateLimited = true;
        if (err.retryAfterSec) diag.retryAfterSec = Math.max(diag.retryAfterSec, err.retryAfterSec);
      } else if (err?.status !== 404) {
        diag.errorCount += 1;
      }
    },
  });
  if (!ttml || !ttml.includes('<p')) return null;
  if (isEffectivelyInstrumentalOrEmpty(ttmlPlainLines(ttml))) return null;

  return {
    sourceId: 'ttml',
    source: 'LunaBeat TTML (精校逐字)',
    format: 'ttml',
    syllableSynced: ttmlIsSyllableSynced(ttml),
    content: ttml,
    matchedTitle: matched.title || query.title,
    matchedArtist: Array.isArray(matched.artists) ? matched.artists.join(' / ') : query.artist,
  };
}

/* ==================== Source 2: Zennmn/am-lyrics ==================== */

async function fetchRemoteAmLyricsIndex(signal) {
  const raw = await fetchTextWithMirrors(AMLYRICS_INDEX_URLS, 6500, signal, { expect: 'json' });
  if (!raw) return null;
  try {
    const parsed = JSON.parse(raw);
    if (Array.isArray(parsed?.entries)) {
      try {
        writeFileAtomicSync(getAmLyricsCachePath(), raw, 'utf8');
      } catch {}
      return parsed;
    }
  } catch {}
  return null;
}

function setAmLyricsEntries(entries) {
  amLyricsEntries = entries;
  amLyricsIndex = buildCatalogLookupIndex(
    entries,
    (e) => [e.appleMusicId, ...(Array.isArray(e.alternateIds) ? e.alternateIds : [])].filter(Boolean),
    (e) => e.title || ''
  );
}

async function ensureAmLyricsIndex(signal) {
  if (amLyricsIndex && amLyricsIndex.items.length > 0) return amLyricsIndex;
  if (amLyricsLoading) return amLyricsLoading;

  amLyricsLoading = (async () => {
    let parsed = null;
    let isStale = false;
    const amCachePath = getAmLyricsCachePath();
    try {
      if (fs.existsSync(amCachePath)) {
        const stat = fs.statSync(amCachePath);
        const ageHours = (Date.now() - stat.mtimeMs) / 3600000;
        if (stat.size > 100) {
          const disk = JSON.parse(fs.readFileSync(amCachePath, 'utf8'));
          if (Array.isArray(disk?.entries) && disk.entries.length > 0) {
            parsed = disk;
            isStale = ageHours >= 12;
          }
        }
      }
    } catch {
      parsed = null;
    }

    if (parsed && isStale && !amLyricsRefreshing) {
      amLyricsRefreshing = true;
      void fetchRemoteAmLyricsIndex()
        .then((fresh) => {
          if (Array.isArray(fresh?.entries)) {
            const freshEntries = fresh.entries.filter((e) => e.enabled !== false);
            if (freshEntries.length > 0) setAmLyricsEntries(freshEntries);
          }
        })
        .catch(() => {})
        .finally(() => {
          amLyricsRefreshing = false;
        });
    }

    if (!parsed) {
      parsed = await fetchRemoteAmLyricsIndex(signal);
    }

    const entries = Array.isArray(parsed?.entries) ? parsed.entries.filter((e) => e.enabled !== false) : [];
    setAmLyricsEntries(entries);
    console.log(`[lyricsFetcher] Loaded Zennmn/am-lyrics index: ${entries.length} tracks${isStale ? ' (stale-while-revalidate)' : ''}`);
    return amLyricsIndex;
  })();

  try {
    return await amLyricsLoading;
  } finally {
    amLyricsLoading = null;
  }
}

async function fetchFromAmLyrics(query, appleIds = [], altQueries = [], signal, diag = null) {
  const index = await ensureAmLyricsIndex(signal);
  if (!index?.items?.length || signal?.aborted) return null;

  let matched = null;
  for (const rawId of appleIds) {
    const hit = index.byAppleId.get(String(rawId));
    if (hit) {
      matched = hit;
      break;
    }
  }

  if (!matched) {
    const queryVariants = [query, ...altQueries];
    const pool = selectIndexedCandidates(index, queryVariants);
    let bestScore = 0;
    for (const e of pool) {
      for (const q of queryVariants) {
        const score = scoreCatalogEntry(q, e.title || '', e.artist || '', e.album ? [e.album] : []);
        if (score > bestScore && score >= 92) {
          bestScore = score;
          matched = e;
        }
      }
    }
  }

  if (!matched?.path) {
    if (diag) diag.cleanNoMatchCount += 1;
    return null;
  }

  const encodedPath = matched.path
    .split('/')
    .map((seg) => encodeURIComponent(seg))
    .join('/');
  const ttml = await fetchTextWithMirrors(
    AMLYRICS_RAW_BASES.map((base) => `${base}${encodedPath}`),
    5500,
    signal,
    {
      expect: 'ttml',
      onError: (err) => {
        if (!diag || signal?.aborted) return;
        if (err?.status === 429) {
          diag.rateLimited = true;
          if (err.retryAfterSec) diag.retryAfterSec = Math.max(diag.retryAfterSec, err.retryAfterSec);
        } else if (err?.status !== 404) {
          diag.errorCount += 1;
        }
      },
    }
  );
  if (!ttml || !ttml.includes('<p')) return null;
  if (isEffectivelyInstrumentalOrEmpty(ttmlPlainLines(ttml))) return null;

  return {
    sourceId: 'ttml',
    source: 'am-lyrics TTML (精校逐字)',
    format: 'ttml',
    syllableSynced: ttmlIsSyllableSynced(ttml),
    content: ttml,
    matchedTitle: matched.title || query.title,
    matchedArtist: matched.artist || query.artist,
  };
}

/* ==================== Source 3: AMLL TTML DB (Direct Apple Music ID) ==================== */

async function fetchFromAmllDb(query, appleIds = [], signal, diag = null) {
  if (!appleIds.length || signal?.aborted) return null;
  for (const aid of appleIds.slice(0, 2)) {
    if (!/^\d+$/.test(String(aid))) continue;
    const urls = AMLL_DB_BASES.map((base) => `${base}${aid}.ttml`);
    const ttml = await fetchTextWithMirrors(urls, 1800, signal, {
      expect: 'ttml',
      onError: (err) => {
        if (!diag || signal?.aborted) return;
        if (err?.status === 429) {
          diag.rateLimited = true;
          if (err.retryAfterSec) diag.retryAfterSec = Math.max(diag.retryAfterSec, err.retryAfterSec);
        } else if (err?.status !== 404) {
          diag.errorCount += 1;
        }
      },
    });
    if (ttml && ttml.includes('<p') && !isEffectivelyInstrumentalOrEmpty(ttmlPlainLines(ttml))) {
      const syl = ttmlIsSyllableSynced(ttml);
      return {
        sourceId: 'ttml',
        source: syl ? 'AMLL TTML (精校逐字)' : 'AMLL 同步歌词',
        format: 'ttml',
        syllableSynced: syl,
        content: ttml,
        matchedTitle: query.title,
        matchedArtist: query.artist,
      };
    }
  }
  return null;
}

/* ==================== Source 4-7: QQ / Kugou / NetEase / Soda ==================== */

const PLATFORM_LABELS = {
  qq: 'QQ 音乐',
  kugou: '酷狗音乐',
  netease: '网易云音乐',
  soda: '汽水音乐',
};

const TCRRRY_PLATFORMS = new Set(['qq', 'kugou', 'netease']);

function isRichWordHit(hit) {
  if (!hit || hit.precision !== 3) return false;
  const lines = hit.parsed?.data || [];
  if (lines.length < 6) return false;
  const wordLines = lines.filter((l) => l.syllabus?.some((w) => w.text.trim() && w.duration > 0)).length;
  const totalWords = lines.reduce((sum, l) => sum + (l.syllabus?.length || 0), 0);
  return wordLines / lines.length >= 0.55 && totalWords >= 20;
}

function candidateQuality(parsed, matchScore) {
  if (!parsed) return 0;
  const precision = lyricsPrecision(parsed);
  const lines = parsed.data || [];
  const wordLines = lines.filter((l) => l.syllabus?.some((w) => w.text.trim() && w.duration > 0)).length;
  const wordCoverage = lines.length ? wordLines / lines.length : 0;
  const transCoverage = lines.length ? lines.filter((l) => l.translation?.text).length / lines.length : 0;
  const bodyBonus = Math.min(lines.length, 40) * 50;
  const effectivePrecision = precision === 3 && (lines.length < 6 || wordCoverage < 0.55) ? 1.5 : precision;
  return effectivePrecision * 100000 + wordCoverage * 10000 + transCoverage * 1500 + bodyBonus + (matchScore || 0) * 10;
}

async function fetchFromPlatform(provider, song, signal) {
  const attempted = new Set();
  let best = null;
  let sawInstrumental = false;
  let cleanSearches = 0;
  let hadError = false;
  let rateLimited = false;
  let retryAfterSec = 0;

  const noteErr = (err) => {
    if (signal?.aborted || err?.name === 'AbortError') return;
    if (err?.status === 429) {
      rateLimited = true;
      if (err.retryAfterSec) retryAfterSec = Math.max(retryAfterSec, err.retryAfterSec);
    } else {
      hadError = true;
    }
  };

  if (TCRRRY_PLATFORMS.has(provider)) {
    for (const plan of tcrrrySearchPlans(song)) {
      if (signal?.aborted) break;
      let rawResults = [];
      try {
        rawResults = await platformProviders.search(provider, plan.query, signal);
        cleanSearches += 1;
      } catch (err) {
        noteErr(err);
        if (!signal?.aborted) console.warn(`[lyricsFetcher] ${provider} search err:`, err.message);
        continue;
      }

      const candidates = rankTcrrryCandidates(song, rawResults, {
        searchTitle: plan.title,
        allowRankFallback: plan.includesArtist,
      })
        .filter((c) => !attempted.has(c.id))
        .slice(0, 4);

      for (const cand of candidates) {
        if (signal?.aborted) break;
        if (best && lyricsPrecision(best.parsed) === 3 && !sameTcrrryRecording(best.candidate, cand)) break;
        attempted.add(cand.id);
        try {
          const payload = await platformProviders.lyrics(provider, cand, song, signal);
          if (!payload) continue;
          const parsed = await parseFallbackLyrics(payload, song, cand);
          const prec = lyricsPrecision(parsed);
          if (prec < 2) continue;
          if (!tcrrryLyricBody(parsed.data.map((l) => l.text)).length || isEffectivelyInstrumentalOrEmpty(parsed.data)) {
            sawInstrumental = true;
            continue;
          }

          const q = candidateQuality(parsed, cand.matchScore);
          if (!best || q > best.quality) {
            best = { provider, candidate: cand, parsed, precision: prec, quality: q };
          }
          if (isRichWordHit(best) && best.parsed.data.some((l) => l.translation?.text)) break;
        } catch (err) {
          noteErr(err);
        }
      }
      if (isRichWordHit(best)) break;
    }
  } else {
    const queries = [...new Set([`${song.artist} ${song.title}`.trim(), song.title].filter(Boolean))];
    for (const q of queries) {
      if (signal?.aborted) break;
      let rawResults = [];
      try {
        rawResults = await platformProviders.search(provider, q, signal);
        cleanSearches += 1;
      } catch (err) {
        noteErr(err);
        continue;
      }
      const candidates = rankFallbackCandidates(song, rawResults).slice(0, 3);
      for (const cand of candidates) {
        if (signal?.aborted) break;
        try {
          const payload = await platformProviders.lyrics(provider, cand, song, signal);
          if (!payload) continue;
          const parsed = await parseFallbackLyrics(payload, song, cand);
          const prec = lyricsPrecision(parsed);
          if (prec < 2) continue;
          if (isEffectivelyInstrumentalOrEmpty(parsed.data)) {
            sawInstrumental = true;
            continue;
          }
          if (!best || prec > best.precision) {
            best = { provider, candidate: cand, parsed, precision: prec, quality: candidateQuality(parsed, cand.matchScore) };
          }
          if (prec === 3) break;
        } catch (err) {
          noteErr(err);
        }
      }
      if (best && best.precision === 3) break;
    }
  }

  if (best) {
    best.sawInstrumental = sawInstrumental;
    return best;
  }
  return {
    empty: true,
    sawInstrumental,
    rateLimited,
    retryAfterSec,
    errored: hadError,
    cleanNoMatch: cleanSearches > 0 && !hadError && !rateLimited,
  };
}

/* ==================== Direct Native Track-ID Fast-Path (ne:<id> / qq:<mid> / kugou:<hash>) ==================== */

async function fetchDirectByTrackId(trackId, qqSongId, songQuery, sourcePref, signal, diag = null) {
  const raw = String(trackId || '').trim();
  if (!raw || signal?.aborted) return null;

  const noteDirectErr = (err) => {
    if (!diag || signal?.aborted || err?.name === 'AbortError') return;
    if (err?.status === 429) {
      diag.rateLimited = true;
      if (err.retryAfterSec) diag.retryAfterSec = Math.max(diag.retryAfterSec, err.retryAfterSec);
    } else {
      diag.errorCount += 1;
    }
  };

  if (raw.startsWith('ne:') && (sourcePref === 'auto' || sourcePref === 'netease')) {
    const id = raw.slice(3).trim();
    if (/^\d+$/.test(id)) {
      try {
        const cand = { id, title: songQuery.title, artist: songQuery.artist, duration: songQuery.duration };
        const payload = await platformProviders.lyrics('netease', cand, songQuery, signal);
        if (payload) {
          const parsed = await parseFallbackLyrics(payload, songQuery, cand);
          const prec = lyricsPrecision(parsed);
          if (prec >= 2 && !isEffectivelyInstrumentalOrEmpty(parsed.data)) {
            return {
              provider: 'netease',
              candidate: cand,
              parsed,
              precision: prec,
              quality: candidateQuality(parsed, 110),
              directHit: true,
            };
          }
        }
      } catch (err) {
        noteDirectErr(err);
      }
    }
  }

  if (raw.startsWith('qq:') && (sourcePref === 'auto' || sourcePref === 'qq')) {
    const mid = raw.slice(3).trim();
    if (mid) {
      try {
        const cand = {
          id: mid,
          title: songQuery.title,
          artist: songQuery.artist,
          duration: songQuery.duration,
          ...(qqSongId ? { extra: { songId: String(qqSongId) } } : {}),
        };
        const payload = await platformProviders.lyrics('qq', cand, songQuery, signal);
        if (payload) {
          const parsed = await parseFallbackLyrics(payload, songQuery, cand);
          const prec = lyricsPrecision(parsed);
          if (prec >= 2 && !isEffectivelyInstrumentalOrEmpty(parsed.data)) {
            return {
              provider: 'qq',
              candidate: cand,
              parsed,
              precision: prec,
              quality: candidateQuality(parsed, 110),
              directHit: true,
            };
          }
        }
      } catch (err) {
        noteDirectErr(err);
      }
    }
  }

  if ((raw.startsWith('kugou:') || raw.startsWith('kg:')) && (sourcePref === 'auto' || sourcePref === 'kugou')) {
    const hash = raw.replace(/^(?:kugou|kg):/, '').trim();
    if (/^[a-f0-9]{32}$/i.test(hash)) {
      try {
        const cand = {
          id: hash.toLowerCase(),
          title: songQuery.title,
          artist: songQuery.artist,
          duration: songQuery.duration,
        };
        const payload = await platformProviders.lyrics('kugou', cand, songQuery, signal);
        if (payload) {
          const parsed = await parseFallbackLyrics(payload, songQuery, cand);
          const prec = lyricsPrecision(parsed);
          if (prec >= 2 && !isEffectivelyInstrumentalOrEmpty(parsed.data)) {
            return {
              provider: 'kugou',
              candidate: cand,
              parsed,
              precision: prec,
              quality: candidateQuality(parsed, 110),
              directHit: true,
            };
          }
        }
      } catch (err) {
        noteDirectErr(err);
      }
    }
  }

  return null;
}

/* ==================== Source 8: LRCLIB Synced Fallback ==================== */

async function fetchFromLrclib(song, signal) {
  if (!song.title || signal?.aborted) return null;
  try {
    const params = new URLSearchParams({ track_name: song.title });
    if (song.artist) params.set('artist_name', song.artist);
    if (song.album) params.set('album_name', song.album);
    const items = await nodeRequestJSON(`https://lrclib.net/api/search?${params.toString()}`, {
      signal,
      timeoutMs: 4500,
    });
    if (!Array.isArray(items) || !items.length) return { empty: true, cleanNoMatch: true };

    const candidates = items
      .filter((it) => typeof it?.syncedLyrics === 'string' && it.syncedLyrics.trim())
      .map((it, idx) => ({
        id: String(it.id || idx),
        title: String(it.trackName || ''),
        artist: String(it.artistName || ''),
        album: String(it.albumName || ''),
        duration: Number(it.duration) || 0,
        searchIndex: idx,
        syncedLyrics: it.syncedLyrics,
      }));

    const ranked = rankTcrrryCandidates(song, candidates, { allowRankFallback: false });
    for (const cand of ranked.slice(0, 2)) {
      const parsed = await parseFallbackLyrics(
        { format: 'lrc', content: cand.syncedLyrics, language: 'und' },
        song,
        cand
      );
      if (parsed && lyricsPrecision(parsed) >= 2 && !isEffectivelyInstrumentalOrEmpty(parsed.data)) {
        return {
          provider: 'lrclib',
          candidate: cand,
          parsed,
          precision: 2,
          quality: candidateQuality(parsed, cand.matchScore),
        };
      }
    }
    return { empty: true, cleanNoMatch: true };
  } catch (err) {
    if (signal?.aborted || err?.name === 'AbortError') return null;
    if (err?.status === 429) {
      return { empty: true, rateLimited: true, retryAfterSec: err.retryAfterSec || 0 };
    }
    return { empty: true, errored: true };
  }
}

/* ==================== Cross-Source NetEase Translation Backfill ==================== */

async function fetchNetEaseTranslationLrc(queries, signal) {
  if (signal?.aborted) return '';
  const controller = new AbortController();
  const onParentAbort = () => controller.abort();
  signal?.addEventListener('abort', onParentAbort, { once: true });
  const timer = setTimeout(() => controller.abort(), 2400);

  try {
    for (const song of queries.filter(Boolean)) {
      if (controller.signal.aborted) break;
      const plan = tcrrrySearchPlans(song)[0];
      if (!plan) continue;
      let rawResults = [];
      try {
        rawResults = await platformProviders.search('netease', plan.query, controller.signal);
      } catch {
        continue;
      }
      const candidates = rankTcrrryCandidates(song, rawResults, {
        searchTitle: plan.title,
        allowRankFallback: plan.includesArtist,
      }).slice(0, 2);

      for (const cand of candidates) {
        if (controller.signal.aborted) break;
        try {
          const payload = await platformProviders.lyrics('netease', cand, song, controller.signal);
          if (payload?.translation && payload.translation.trim()) {
            return payload.translation;
          }
        } catch {
          // try next
        }
      }
    }
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener('abort', onParentAbort);
  }
  return '';
}

function buildPlatformResult(hit) {
  const isWord = hit.precision === 3;
  const label = PLATFORM_LABELS[hit.provider] || (hit.provider === 'lrclib' ? 'LRCLIB' : hit.provider);
  const ttml = structuredLyricsToTtml(hit.parsed);
  return {
    sourceId: hit.provider,
    source: `${label} (${isWord ? '逐字' : '逐行'}${hit.directHit ? ' · 精确 ID' : ''})`,
    format: 'ttml',
    syllableSynced: isWord,
    content: ttml,
    matchedTitle: hit.candidate.title,
    matchedArtist: hit.candidate.artist,
    hasTranslation: hit.parsed.data.some((l) => Boolean(l.translation?.text)),
  };
}

function saveLyricsCacheAtomic(cachePath, payload, autoBackfillTranslation) {
  try {
    const hasTranslation = Boolean(payload.hasTranslation || ttmlHasTranslations(payload.content));
    const needsTranslation = Boolean(
      autoBackfillTranslation && lyricsNeedChineseTranslation(ttmlPlainLines(payload.content).join('\n'))
    );
    const cacheObj = {
      ...payload,
      savedAt: Date.now(),
      hasTranslation,
      needsTranslation,
    };
    writeFileAtomicSync(cachePath, JSON.stringify(cacheObj), 'utf8');
  } catch {}
}

/**
 * Multi-Source Syllable Lyrics Resolver (v6 — Versioned Cache, Timeout Isolation & Early Return):
 *   0. Direct Native ID Fast-Path (`ne:<id>` / `qq:<mid>` / `kugou:<hash>`)
 *   1. LunaBeat TTML Hub (Apple Music ID-indexed curated TTMLs)
 *   2. Zennmn/am-lyrics (curated Apple Music TTMLs)
 *   3. AMLL TTML DB (fastly jsDelivr direct Apple Music ID TTML)
 *   4. QQ 音乐 (QRC 逐字 + 翻译)
 *   5. 酷狗音乐 (KRC 逐字 + 翻译)
 *   6. 网易云音乐 (EAPI YRC 逐字 + 翻译)
 *   7. 汽水音乐 (Soda 逐字/逐行 + 翻译)
 *   8. LRCLIB (Synced LRC fallback)
 */
export async function resolveAutoLyrics({
  title,
  artist,
  album,
  durationSec = 0,
  force = false,
  sourcePref = 'auto',
  storefront = 'cn',
  trackId = '',
  qqSongId = '',
  autoBackfillTranslation = true,
}) {
  const norm = normalizeTrackQuery(title, artist, album);
  if (!norm.title) {
    return { found: false, reason: 'EMPTY_TITLE' };
  }

  const pref = VALID_SOURCE_PREFS.has(sourcePref) ? sourcePref : 'auto';
  const sf = String(storefront || 'cn').toLowerCase();
  const compositeKey = buildLyricsCacheKey({
    title: norm.title,
    artist: norm.artist,
    album: norm.album,
    durationSec,
    sourcePref: pref,
    storefront: sf,
    trackId,
    qqSongId,
    autoBackfillTranslation,
  });
  const cacheHash = crypto.createHash('sha1').update(compositeKey).digest('hex');
  const cachePath = path.join(getCacheDir(), `${CACHE_VERSION}-${cacheHash}.json`);

  let staleCachedEntry = null;
  if (!force && fs.existsSync(cachePath)) {
    try {
      const cached = JSON.parse(fs.readFileSync(cachePath, 'utf8'));
      if (cached?.found && cached?.content) {
        let savedAt = Number(cached.savedAt || 0);
        if (!savedAt) {
          try {
            savedAt = fs.statSync(cachePath).mtimeMs;
          } catch {
            savedAt = 0;
          }
        }
        const ageMs = savedAt > 0 ? Math.max(0, Date.now() - savedAt) : 0;
        const hasTrans = Boolean(cached.hasTranslation || ttmlHasTranslations(cached.content));
        const needsTrans = Boolean(
          typeof cached.needsTranslation === 'boolean'
            ? cached.needsTranslation
            : autoBackfillTranslation && lyricsNeedChineseTranslation(ttmlPlainLines(cached.content).join('\n'))
        );
        const isFullQuality = Boolean(cached.syllableSynced) && (!needsTrans || hasTrans);
        const ttlMs = isFullQuality ? FULL_CACHE_TTL_MS : DEGRADED_CACHE_TTL_MS;
        if (ageMs < ttlMs) {
          return { ...cached, fromCache: true };
        }
        staleCachedEntry = cached;
      }
    } catch {}
  }

  const controller = new AbortController();
  const globalTimer = setTimeout(() => controller.abort(), 16000);
  const songQuery = {
    title: norm.title,
    artist: norm.artist,
    album: norm.album,
    duration: Number(durationSec) || 0,
  };

  let sawInstrumental = false;
  const diag = {
    rateLimited: false,
    retryAfterSec: 0,
    errorCount: 0,
    cleanNoMatchCount: 0,
  };

  const absorbOutcome = (outcome) => {
    if (!outcome) return;
    if (outcome.sawInstrumental) sawInstrumental = true;
    if (outcome.rateLimited) {
      diag.rateLimited = true;
      if (outcome.retryAfterSec) diag.retryAfterSec = Math.max(diag.retryAfterSec, outcome.retryAfterSec);
    }
    if (outcome.errored) diag.errorCount += 1;
    if (outcome.cleanNoMatch) diag.cleanNoMatchCount += 1;
  };

  try {
    // 0. Direct Native ID Fast-Path (`ne:<id>` / `qq:<mid>` / `kugou:<hash>`)
    let directLineFallback = null;
    if (trackId) {
      const directHit = await fetchDirectByTrackId(trackId, qqSongId, songQuery, pref, controller.signal, diag);
      if (directHit) {
        if (directHit.precision === 3 || pref !== 'auto') {
          let result = buildPlatformResult(directHit);
          if (
            autoBackfillTranslation &&
            !result.hasTranslation &&
            directHit.provider !== 'netease' &&
            lyricsNeedChineseTranslation(directHit.parsed.data.map((l) => l.text).join('\n'))
          ) {
            const tLrc = await fetchNetEaseTranslationLrc([songQuery], controller.signal);
            if (tLrc) {
              const attached = backfillParsedTranslationsFromLrc(directHit.parsed, tLrc, 1.35);
              if (attached > 0) {
                result = {
                  ...buildPlatformResult(directHit),
                  source: `${result.source} + 网易云译`,
                  translationBackfilled: true,
                };
              }
            }
          }
          const payload = { found: true, fromCache: false, sourcePref: pref, query: norm, ...result };
          saveLyricsCacheAtomic(cachePath, payload, autoBackfillTranslation);
          return payload;
        }
        directLineFallback = directHit;
      }
    }

    // Independent overseas sub-timeout so blackholed GitHub/jsDelivr/iTunes NEVER starve domestic QQ/Kugou/NetEase!
    const overseasCtrl = new AbortController();
    const onGlobalAbortOverseas = () => overseasCtrl.abort();
    controller.signal.addEventListener('abort', onGlobalAbortOverseas, { once: true });
    const overseasTimeoutMs = pref === 'ttml' ? 8500 : 4500;
    let overseasTimedOut = false;
    const overseasTimer = setTimeout(() => {
      overseasTimedOut = true;
      overseasCtrl.abort();
    }, overseasTimeoutMs);

    let itunes = null;
    let result = null;
    let localizedQuery = null;
    let primaryQuery = songQuery;
    let secondaryQuery = null;

    try {
      const needItunes =
        pref === 'auto' ||
        pref === 'ttml' ||
        !/[\u3400-\u9fff]/u.test(`${songQuery.title} ${songQuery.artist}`);
      if (needItunes && !overseasCtrl.signal.aborted) {
        try {
          itunes = await lookupItunesTrack(nodeRequestJSON, songQuery, overseasCtrl.signal, sf);
        } catch (err) {
          if (!overseasCtrl.signal.aborted && !controller.signal.aborted) {
            if (err?.status === 429) diag.rateLimited = true;
            else diag.errorCount += 1;
          }
        }
      }
      const appleIds = itunes?.appleMusicIds || [];
      if (!songQuery.duration && itunes?.duration) {
        songQuery.duration = itunes.duration;
      }

      const localizedTitle = toSimplifiedChinese(itunes?.localizedTitle || itunes?.title || '');
      const localizedArtist = toSimplifiedChinese(itunes?.localizedArtist || itunes?.artist || '');
      const localizedAlbum = toSimplifiedChinese(itunes?.localizedAlbum || itunes?.album || '');
      const hasLocalizedVariant =
        !!localizedTitle &&
        (normalize(localizedTitle) !== normalize(songQuery.title) ||
          (!!localizedArtist && normalize(localizedArtist) !== normalize(songQuery.artist)));

      localizedQuery = hasLocalizedVariant
        ? {
            ...songQuery,
            title: localizedTitle,
            artist: localizedArtist || songQuery.artist,
            album: localizedAlbum || songQuery.album,
          }
        : null;

      const altQueries = localizedQuery ? [localizedQuery] : [];
      const hasCjk = (s) => /[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]/u.test(String(s || ''));
      const preferLocalizedFirst =
        !!localizedQuery &&
        (hasCjk(localizedQuery.title) || hasCjk(localizedQuery.artist)) &&
        (!hasCjk(songQuery.title) || (!!songQuery.artist && !hasCjk(songQuery.artist)));
      primaryQuery = preferLocalizedFirst ? localizedQuery : songQuery;
      secondaryQuery = preferLocalizedFirst ? songQuery : localizedQuery;

      // 1-3. TTML Tier (Prioritized early-return race across LunaBeat, Zennmn/am-lyrics, AMLL DB)
      if ((pref === 'auto' || pref === 'ttml') && !overseasCtrl.signal.aborted) {
        const raced = await racePrioritized(
          [
            (sig) => fetchFromLunaBeat(songQuery, appleIds, altQueries, sig, diag),
            (sig) => fetchFromAmLyrics(songQuery, appleIds, altQueries, sig, diag),
            (sig) => fetchFromAmllDb(songQuery, appleIds, sig, diag),
          ],
          {
            isEarlyWinner: (val) => Boolean(val?.content && val?.syllableSynced),
            graceWindowMs: 450,
            signal: overseasCtrl.signal,
          }
        );
        result = raced.winner || null;
      }
      if (overseasTimedOut && !result) {
        diag.errorCount += 1;
      }
    } finally {
      clearTimeout(overseasTimer);
      controller.signal.removeEventListener('abort', onGlobalAbortOverseas);
    }

    let bestHit = directLineFallback;

    // 4-7. Chinese Multi-Platform Tier (Early-return prioritized race across QQ / Kugou / NetEase / Soda)
    if (!result && pref !== 'ttml' && pref !== 'lrclib' && !controller.signal.aborted) {
      const platformOrder = pref === 'auto' ? ['qq', 'kugou', 'netease', 'soda'] : [pref];
      const runPlatformBatch = async (providers, queryObj) => {
        const raced = await racePrioritized(
          providers.map((provider) => (sig) => fetchFromPlatform(provider, queryObj, sig)),
          {
            isEarlyWinner: (hit) => Boolean(hit && !hit.empty && isRichWordHit(hit)),
            graceWindowMs: 600,
            signal: controller.signal,
          }
        );
        for (const item of raced.outcomes) {
          if (!item || item.status !== 'fulfilled') continue;
          const hit = item.value;
          absorbOutcome(hit);
          if (hit && !hit.empty && (!bestHit || hit.quality > bestHit.quality)) {
            bestHit = hit;
          }
        }
      };

      await runPlatformBatch(platformOrder, primaryQuery);

      if (!isRichWordHit(bestHit) && secondaryQuery && !controller.signal.aborted) {
        const secondOrder = pref === 'auto' ? ['qq', 'kugou', 'netease'] : [pref];
        await runPlatformBatch(secondOrder, secondaryQuery);
      }

      if (bestHit) {
        // Cross-source translation backfill for non-Chinese lyrics missing translations
        let backfilled = false;
        if (
          autoBackfillTranslation &&
          bestHit.provider !== 'netease' &&
          !bestHit.parsed.data.some((l) => l.translation?.text) &&
          lyricsNeedChineseTranslation(bestHit.parsed.data.map((l) => l.text).join('\n'))
        ) {
          const tLrc = await fetchNetEaseTranslationLrc([songQuery, localizedQuery], controller.signal);
          if (tLrc && backfillParsedTranslationsFromLrc(bestHit.parsed, tLrc, 1.35) > 0) {
            backfilled = true;
          }
        }
        result = buildPlatformResult(bestHit);
        if (backfilled) {
          result.source = `${result.source} + 网易云译`;
          result.translationBackfilled = true;
        }
      }
    }

    // 8. LRCLIB Fallback
    if (!result && (pref === 'auto' || pref === 'lrclib') && !controller.signal.aborted) {
      let lrcHit = await fetchFromLrclib(songQuery, controller.signal);
      if (lrcHit?.empty) {
        absorbOutcome(lrcHit);
        lrcHit = null;
      }
      if (!lrcHit && localizedQuery && !controller.signal.aborted) {
        const locHit = await fetchFromLrclib(localizedQuery, controller.signal);
        if (locHit?.empty) {
          absorbOutcome(locHit);
        } else if (locHit) {
          lrcHit = locHit;
        }
      }
      if (lrcHit) {
        let backfilled = false;
        if (
          autoBackfillTranslation &&
          lyricsNeedChineseTranslation(lrcHit.parsed.data.map((l) => l.text).join('\n'))
        ) {
          const tLrc = await fetchNetEaseTranslationLrc([songQuery, localizedQuery], controller.signal);
          if (tLrc && backfillParsedTranslationsFromLrc(lrcHit.parsed, tLrc, 1.35) > 0) {
            backfilled = true;
          }
        }
        result = buildPlatformResult(lrcHit);
        if (backfilled) {
          result.source = `${result.source} + 网易云译`;
          result.translationBackfilled = true;
        }
      }
    }

    // Cross-source translation backfill for TTML hits (LunaBeat / am-lyrics / AMLL)
    if (
      result &&
      result.format === 'ttml' &&
      result.sourceId === 'ttml' &&
      autoBackfillTranslation &&
      !ttmlHasTranslations(result.content) &&
      lyricsNeedChineseTranslation(ttmlPlainLines(result.content).join('\n'))
    ) {
      const tLrc = await fetchNetEaseTranslationLrc([songQuery, localizedQuery], controller.signal);
      if (tLrc) {
        const { xml, attachedCount } = backfillTtmlTranslationsFromLrc(result.content, tLrc, 1.35);
        if (attachedCount > 0) {
          result.content = xml;
          result.source = `${result.source} + 网易云译`;
          result.translationBackfilled = true;
        }
      }
    }

    if (!result) {
      if (staleCachedEntry && (diag.rateLimited || diag.errorCount > 0 || controller.signal.aborted)) {
        return { ...staleCachedEntry, fromCache: true, staleFallback: true };
      }
      if (sawInstrumental) {
        return {
          found: false,
          instrumental: true,
          sourcePref: pref,
          query: norm,
          reason: 'INSTRUMENTAL',
        };
      }
      if (diag.rateLimited) {
        return {
          found: false,
          instrumental: false,
          sourcePref: pref,
          query: norm,
          reason: 'RATE_LIMITED',
          ...(diag.retryAfterSec ? { retryAfterSec: diag.retryAfterSec } : {}),
        };
      }
      if (controller.signal.aborted || (diag.errorCount > 0 && diag.cleanNoMatchCount === 0)) {
        return {
          found: false,
          instrumental: false,
          sourcePref: pref,
          query: norm,
          reason: 'TEMPORARILY_UNAVAILABLE',
        };
      }
      return {
        found: false,
        instrumental: false,
        sourcePref: pref,
        query: norm,
        reason: 'NOT_FOUND',
      };
    }

    const payload = {
      found: true,
      fromCache: false,
      sourcePref: pref,
      query: norm,
      ...result,
    };

    saveLyricsCacheAtomic(cachePath, payload, autoBackfillTranslation);

    return payload;
  } finally {
    clearTimeout(globalTimer);
  }
}

export function prewarmLyricsIndexes() {
  void ensureLunaBeatIndex();
  void ensureAmLyricsIndex();
}
