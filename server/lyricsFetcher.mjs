import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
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
const CACHE_VERSION = 'v5';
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
let lunaBeatLoading = null;
let amLyricsEntries = null;
let amLyricsLoading = null;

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

async function fetchTextWithMirrors(urls, timeoutMs = 7000, signal) {
  if (!Array.isArray(urls) || urls.length === 0 || signal?.aborted) return '';
  const active = urls.filter((u) => !isHostInCooldown(u));
  const candidates = active.length > 0 ? active : urls;

  // Race non-cooled mirrors concurrently; first HTTP 200 non-empty body wins!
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
        throw new Error(`HTTP ${res.status}`);
      }
      const text = await res.text();
      if (!text) throw new Error('Empty body');
      raceController.abort();
      return text;
    } catch (err) {
      if (!signal?.aborted && !raceController.signal.aborted && !String(err?.message || '').startsWith('HTTP ')) {
        markHostCooldown(url);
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

async function ensureLunaBeatIndex() {
  if (lunaBeatSongs && lunaBeatSongs.length > 0) return lunaBeatSongs;
  if (lunaBeatLoading) return lunaBeatLoading;

  lunaBeatLoading = (async () => {
    let parsed = null;
    const lunaCachePath = getLunaBeatCachePath();
    try {
      if (fs.existsSync(lunaCachePath)) {
        const stat = fs.statSync(lunaCachePath);
        const ageHours = (Date.now() - stat.mtimeMs) / 3600000;
        if (ageHours < 12 && stat.size > 10000) {
          parsed = JSON.parse(fs.readFileSync(lunaCachePath, 'utf8'));
        }
      }
    } catch {
      parsed = null;
    }

    if (!parsed && !isHostInCooldown(LUNABEAT_BASE)) {
      try {
        const manifest = await nodeRequestJSON(`${LUNABEAT_BASE}api/v1/manifest.json`, { timeoutMs: 4500 });
        if (manifest?.index) {
          const songsUrl = new URL(manifest.index, `${LUNABEAT_BASE}api/v1/`).href;
          const data = await nodeRequestJSON(songsUrl, { timeoutMs: 7000 });
          if (Array.isArray(data?.songs)) {
            parsed = data;
            try {
              fs.writeFileSync(lunaCachePath, JSON.stringify(data), 'utf8');
            } catch {}
          }
        }
      } catch (err) {
        markHostCooldown(LUNABEAT_BASE);
        console.warn('[lyricsFetcher] Failed to load LunaBeat index:', err.message);
      }
    }

    const songs = Array.isArray(parsed?.songs) ? parsed.songs : [];
    lunaBeatSongs = songs;
    console.log(`[lyricsFetcher] Loaded LunaBeat TTML index: ${songs.length} tracks`);
    return songs;
  })();

  try {
    return await lunaBeatLoading;
  } finally {
    lunaBeatLoading = null;
  }
}

async function fetchFromLunaBeat(query, appleIds = [], altQueries = [], signal) {
  const songs = await ensureLunaBeatIndex();
  if (!songs.length || signal?.aborted) return null;

  let matched = null;
  const idSet = new Set(appleIds.map(String));

  if (idSet.size > 0) {
    matched = songs.find((s) => {
      const ids = s.sourceIds?.appleMusicId;
      return Array.isArray(ids) && ids.some((id) => idSet.has(String(id)));
    });
  }

  if (!matched) {
    const queryVariants = [query, ...altQueries];
    let bestScore = 0;
    for (const s of songs) {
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

  if (!matched?.path) return null;

  const ttmlUrl = new URL(matched.path, LUNABEAT_BASE).href;
  const ttml = await fetchTextWithMirrors([ttmlUrl], 8000, signal);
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

async function ensureAmLyricsIndex() {
  if (amLyricsEntries && amLyricsEntries.length > 0) return amLyricsEntries;
  if (amLyricsLoading) return amLyricsLoading;

  amLyricsLoading = (async () => {
    let parsed = null;
    const amCachePath = getAmLyricsCachePath();
    try {
      if (fs.existsSync(amCachePath)) {
        const stat = fs.statSync(amCachePath);
        const ageHours = (Date.now() - stat.mtimeMs) / 3600000;
        if (ageHours < 12 && stat.size > 1000) {
          parsed = JSON.parse(fs.readFileSync(amCachePath, 'utf8'));
        }
      }
    } catch {
      parsed = null;
    }

    if (!parsed) {
      const raw = await fetchTextWithMirrors(AMLYRICS_INDEX_URLS, 9000);
      if (raw) {
        try {
          parsed = JSON.parse(raw);
          fs.writeFileSync(amCachePath, raw, 'utf8');
        } catch {}
      }
    }

    const entries = Array.isArray(parsed?.entries) ? parsed.entries.filter((e) => e.enabled !== false) : [];
    amLyricsEntries = entries;
    console.log(`[lyricsFetcher] Loaded Zennmn/am-lyrics index: ${entries.length} tracks`);
    return entries;
  })();

  try {
    return await amLyricsLoading;
  } finally {
    amLyricsLoading = null;
  }
}

async function fetchFromAmLyrics(query, appleIds = [], altQueries = [], signal) {
  const entries = await ensureAmLyricsIndex();
  if (!entries.length || signal?.aborted) return null;

  let matched = null;
  const idSet = new Set(appleIds.map(String));

  if (idSet.size > 0) {
    matched = entries.find((e) => {
      const allIds = [e.appleMusicId, ...(Array.isArray(e.alternateIds) ? e.alternateIds : [])]
        .filter(Boolean)
        .map(String);
      return allIds.some((id) => idSet.has(id));
    });
  }

  if (!matched) {
    const queryVariants = [query, ...altQueries];
    let bestScore = 0;
    for (const e of entries) {
      for (const q of queryVariants) {
        const score = scoreCatalogEntry(q, e.title || '', e.artist || '', e.album ? [e.album] : []);
        if (score > bestScore && score >= 92) {
          bestScore = score;
          matched = e;
        }
      }
    }
  }

  if (!matched?.path) return null;

  const encodedPath = matched.path
    .split('/')
    .map((seg) => encodeURIComponent(seg))
    .join('/');
  const ttml = await fetchTextWithMirrors(
    AMLYRICS_RAW_BASES.map((base) => `${base}${encodedPath}`),
    8000,
    signal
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

async function fetchFromAmllDb(query, appleIds = [], signal) {
  if (!appleIds.length || signal?.aborted) return null;
  for (const aid of appleIds.slice(0, 2)) {
    if (!/^\d+$/.test(String(aid))) continue;
    const urls = AMLL_DB_BASES.map((base) => `${base}${aid}.ttml`);
    const ttml = await fetchTextWithMirrors(urls, 1600, signal);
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

  if (TCRRRY_PLATFORMS.has(provider)) {
    for (const plan of tcrrrySearchPlans(song)) {
      if (signal?.aborted) break;
      let rawResults = [];
      try {
        rawResults = await platformProviders.search(provider, plan.query, signal);
      } catch (err) {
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
        } catch {
          // try next candidate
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
      } catch {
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
        } catch {}
      }
      if (best && best.precision === 3) break;
    }
  }

  if (best) best.sawInstrumental = sawInstrumental;
  return best || (sawInstrumental ? { sawInstrumental: true, empty: true } : null);
}

/* ==================== Direct Native Track-ID Fast-Path (ne:<id> / qq:<mid>) ==================== */

async function fetchDirectByTrackId(trackId, qqSongId, songQuery, sourcePref, signal) {
  const raw = String(trackId || '').trim();
  if (!raw || signal?.aborted) return null;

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
      } catch {
        // fall through to standard multi-source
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
      } catch {
        // fall through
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
    if (!Array.isArray(items) || !items.length) return null;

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
  } catch {
    // ignore lrclib network failure
  }
  return null;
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

/**
 * Multi-Source Syllable Lyrics Resolver (v5 — AM Light + MuiscPlus grade):
 *   0. Direct Native ID Fast-Path (`ne:<id>` / `qq:<mid>`)
 *   1. LunaBeat TTML Hub (Apple Music ID-indexed curated TTMLs)
 *   2. Zennmn/am-lyrics (curated Apple Music TTMLs)
 *   3. AMLL TTML DB (fastly jsDelivr direct Apple Music ID TTML)
 *   4. QQ 音乐 (QRC 逐字 + 翻译)
 *   5. 酷狗音乐 (KRC 逐字 + 翻译)
 *   6. 网易云音乐 (EAPI YRC 逐字 + 翻译)
 *   7. 汽水音乐 (Soda 逐字/逐行 + 翻译)
 *   8. LRCLIB (Synced LRC fallback)
 *
 * Plus:
 *   - Word-boundary 37-tag timing-shift edition guard
 *   - Smart instrumental / credit-only classifier
 *   - Manual `sourcePref` switching & `storefront` preference
 *   - Automatic O(L+T) monotonic NetEase Chinese translation backfill for non-Chinese lyrics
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
  const durBucket = durationSec > 10 ? Math.round(durationSec / 4) : 0;
  const cacheHash = crypto
    .createHash('sha1')
    .update(
      `${CACHE_VERSION}|${pref}|${sf}|${trackId || ''}|${autoBackfillTranslation ? '1' : '0'}|${normalize(norm.title)}|${normalize(norm.artist)}|${durBucket}`
    )
    .digest('hex');
  const cachePath = path.join(getCacheDir(), `${CACHE_VERSION}-${cacheHash}.json`);

  if (!force && fs.existsSync(cachePath)) {
    try {
      const cached = JSON.parse(fs.readFileSync(cachePath, 'utf8'));
      if (cached?.found && cached?.content) {
        return { ...cached, fromCache: true };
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

  try {
    // 0. Direct Native ID Fast-Path (`ne:<id>` / `qq:<mid>`)
    let directLineFallback = null;
    if (trackId) {
      const directHit = await fetchDirectByTrackId(trackId, qqSongId, songQuery, pref, controller.signal);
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
          try {
            fs.writeFileSync(cachePath, JSON.stringify(payload), 'utf8');
          } catch {}
          return payload;
        }
        directLineFallback = directHit;
      }
    }

    // Resolve Apple Music ID + official Chinese localized metadata via public iTunes Search + Lookup
    const needItunes = pref === 'auto' || pref === 'ttml' || !/[\u3400-\u9fff]/u.test(`${songQuery.title} ${songQuery.artist}`);
    const itunes = needItunes
      ? await lookupItunesTrack(nodeRequestJSON, songQuery, controller.signal, sf)
      : null;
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

    const localizedQuery = hasLocalizedVariant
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
    const primaryQuery = preferLocalizedFirst ? localizedQuery : songQuery;
    const secondaryQuery = preferLocalizedFirst ? songQuery : localizedQuery;

    let result = null;
    let bestHit = directLineFallback;

    // 1-3. TTML Tier (Concurrent race across LunaBeat, Zennmn/am-lyrics, AMLL DB — keeping priority order)
    if (pref === 'auto' || pref === 'ttml') {
      const [lbRes, amRes, amllRes] = await Promise.allSettled([
        fetchFromLunaBeat(songQuery, appleIds, altQueries, controller.signal),
        fetchFromAmLyrics(songQuery, appleIds, altQueries, controller.signal),
        fetchFromAmllDb(songQuery, appleIds, controller.signal),
      ]);
      result =
        (lbRes.status === 'fulfilled' && lbRes.value) ||
        (amRes.status === 'fulfilled' && amRes.value) ||
        (amllRes.status === 'fulfilled' && amllRes.value) ||
        null;
    }

    // 4-7. Chinese Multi-Platform Tier (Concurrent race across QQ / Kugou / NetEase / Soda)
    if (!result && pref !== 'ttml' && pref !== 'lrclib') {
      const platformOrder = pref === 'auto' ? ['qq', 'kugou', 'netease', 'soda'] : [pref];
      const settled = await Promise.allSettled(
        platformOrder.map((provider) => fetchFromPlatform(provider, primaryQuery, controller.signal))
      );
      for (const item of settled) {
        if (item.status !== 'fulfilled') continue;
        const hit = item.value;
        if (hit?.sawInstrumental) sawInstrumental = true;
        if (hit && !hit.empty && (!bestHit || hit.quality > bestHit.quality)) {
          bestHit = hit;
        }
      }

      if (!isRichWordHit(bestHit) && secondaryQuery && !controller.signal.aborted) {
        const secondOrder = pref === 'auto' ? ['qq', 'kugou', 'netease'] : [pref];
        const settled2 = await Promise.allSettled(
          secondOrder.map((provider) => fetchFromPlatform(provider, secondaryQuery, controller.signal))
        );
        for (const item of settled2) {
          if (item.status !== 'fulfilled') continue;
          const hit = item.value;
          if (hit?.sawInstrumental) sawInstrumental = true;
          if (hit && !hit.empty && (!bestHit || hit.quality > bestHit.quality)) {
            bestHit = hit;
          }
        }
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
      const lrcHit =
        (await fetchFromLrclib(songQuery, controller.signal)) ||
        (localizedQuery ? await fetchFromLrclib(localizedQuery, controller.signal) : null);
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
      return {
        found: false,
        instrumental: sawInstrumental,
        sourcePref: pref,
        query: norm,
        reason: sawInstrumental ? 'INSTRUMENTAL' : 'NOT_FOUND',
      };
    }

    const payload = {
      found: true,
      fromCache: false,
      sourcePref: pref,
      query: norm,
      ...result,
    };

    try {
      fs.writeFileSync(cachePath, JSON.stringify(payload), 'utf8');
    } catch {}

    return payload;
  } finally {
    clearTimeout(globalTimer);
  }
}

export function prewarmLyricsIndexes() {
  void ensureLunaBeatIndex();
  void ensureAmLyricsIndex();
}
