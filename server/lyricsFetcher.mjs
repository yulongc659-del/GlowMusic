import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  lyricsPrecision,
  parseFallbackLyrics,
  rankFallbackCandidates,
  structuredLyricsToTtml,
  tcrrryLyricBody,
} from './providers/fallbackParser.mjs';
import { nodeRequestJSON, PlatformLyricsProviders } from './providers/platformProviders.mjs';
import {
  coreTitle,
  lookupItunesTrack,
  normalize,
  rankTcrrryCandidates,
  sameTcrrryRecording,
  tcrrrySearchPlans,
  textSimilarity,
  versionTags,
} from './providers/tcrrryMatch.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const CACHE_DIR = path.join(__dirname, '.lyrics-cache');
const CACHE_VERSION = 'v3';

const LUNABEAT_BASE = 'https://2755337087.github.io/ttml-hub/';
const LUNABEAT_CACHE = path.join(CACHE_DIR, 'lunabeat-songs.json');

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
const AMLYRICS_CACHE = path.join(CACHE_DIR, 'zennmn-am-lyrics-index.json');

fs.mkdirSync(CACHE_DIR, { recursive: true });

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

async function fetchTextWithMirrors(urls, timeoutMs = 12000) {
  for (const url of urls) {
    try {
      const res = await fetch(url, {
        headers: { 'User-Agent': 'AppleMusicLyricLab/2.3' },
        signal: AbortSignal.timeout(timeoutMs),
      });
      if (res.ok) return await res.text();
    } catch {
      // try next mirror
    }
  }
  return '';
}

function equalVersionSets(a, b) {
  return a.size === b.size && [...a].every((v) => b.has(v));
}

function scoreCatalogEntry(query, entryTitle, entryArtists, entryAlbums = []) {
  const qTitle = query.title;
  const qArtist = query.artist;
  const qAlbum = query.album;

  if (!equalVersionSets(versionTags(qTitle), versionTags(entryTitle))) return 0;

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

/* ==================== Source 1: LunaBeat TTML Hub ==================== */

async function ensureLunaBeatIndex() {
  if (lunaBeatSongs && lunaBeatSongs.length > 0) return lunaBeatSongs;
  if (lunaBeatLoading) return lunaBeatLoading;

  lunaBeatLoading = (async () => {
    let parsed = null;
    try {
      if (fs.existsSync(LUNABEAT_CACHE)) {
        const stat = fs.statSync(LUNABEAT_CACHE);
        const ageHours = (Date.now() - stat.mtimeMs) / 3600000;
        if (ageHours < 12 && stat.size > 10000) {
          parsed = JSON.parse(fs.readFileSync(LUNABEAT_CACHE, 'utf8'));
        }
      }
    } catch {
      parsed = null;
    }

    if (!parsed) {
      try {
        const manifest = await nodeRequestJSON(`${LUNABEAT_BASE}api/v1/manifest.json`, { timeoutMs: 10000 });
        if (manifest?.index) {
          const songsUrl = new URL(manifest.index, `${LUNABEAT_BASE}api/v1/`).href;
          const data = await nodeRequestJSON(songsUrl, { timeoutMs: 15000 });
          if (Array.isArray(data?.songs)) {
            parsed = data;
            try {
              fs.writeFileSync(LUNABEAT_CACHE, JSON.stringify(data), 'utf8');
            } catch {}
          }
        }
      } catch (err) {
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

async function fetchFromLunaBeat(query, appleIds = []) {
  const songs = await ensureLunaBeatIndex();
  if (!songs.length) return null;

  let matched = null;
  const idSet = new Set(appleIds.map(String));

  // Exact Apple Music ID match first (highest accuracy, guarantees identical release timing)
  if (idSet.size > 0) {
    matched = songs.find((s) => {
      const ids = s.sourceIds?.appleMusicId;
      return Array.isArray(ids) && ids.some((id) => idSet.has(String(id)));
    });
  }

  // Strict title + artist + album + version fallback
  if (!matched) {
    let bestScore = 0;
    for (const s of songs) {
      const albums = [...new Set([s.album, ...(Array.isArray(s.albums) ? s.albums : [])].filter(Boolean))];
      const score = scoreCatalogEntry(query, s.title || '', s.artists || [], albums);
      if (score > bestScore && score >= 92) {
        bestScore = score;
        matched = s;
      }
    }
  }

  if (!matched?.path) return null;

  const ttmlUrl = new URL(matched.path, LUNABEAT_BASE).href;
  const ttml = await fetchTextWithMirrors([ttmlUrl], 10000);
  if (!ttml || !ttml.includes('<p')) return null;

  return {
    source: 'LunaBeat TTML (精校逐字)',
    format: 'ttml',
    syllableSynced: true,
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
    try {
      if (fs.existsSync(AMLYRICS_CACHE)) {
        const stat = fs.statSync(AMLYRICS_CACHE);
        const ageHours = (Date.now() - stat.mtimeMs) / 3600000;
        if (ageHours < 12 && stat.size > 1000) {
          parsed = JSON.parse(fs.readFileSync(AMLYRICS_CACHE, 'utf8'));
        }
      }
    } catch {
      parsed = null;
    }

    if (!parsed) {
      const raw = await fetchTextWithMirrors(AMLYRICS_INDEX_URLS, 12000);
      if (raw) {
        try {
          parsed = JSON.parse(raw);
          fs.writeFileSync(AMLYRICS_CACHE, raw, 'utf8');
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

async function fetchFromAmLyrics(query, appleIds = []) {
  const entries = await ensureAmLyricsIndex();
  if (!entries.length) return null;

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
    let bestScore = 0;
    for (const e of entries) {
      const score = scoreCatalogEntry(query, e.title || '', e.artist || '', e.album ? [e.album] : []);
      if (score > bestScore && score >= 92) {
        bestScore = score;
        matched = e;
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
    10000
  );
  if (!ttml || !ttml.includes('<p')) return null;

  return {
    source: 'am-lyrics TTML (精校逐字)',
    format: 'ttml',
    syllableSynced: true,
    content: ttml,
    matchedTitle: matched.title || query.title,
    matchedArtist: matched.artist || query.artist,
  };
}

/* ==================== Source 3-6: QQ / Kugou / NetEase / Soda ==================== */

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
          if (!tcrrryLyricBody(parsed.data.map((l) => l.text)).length) continue;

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
    // Soda (汽水音乐)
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
          if (!best || prec > best.precision) {
            best = { provider, candidate: cand, parsed, precision: prec, quality: candidateQuality(parsed, cand.matchScore) };
          }
          if (prec === 3) break;
        } catch {}
      }
      if (best && best.precision === 3) break;
    }
  }

  return best;
}

/**
 * Clean Multi-Source Syllable Lyrics Resolver (v3 — MuiscPlus / AM++ grade):
 *   1. LunaBeat TTML Hub (2,796 Apple Music ID-indexed TTMLs)
 *   2. Zennmn/am-lyrics (curated Apple Music TTMLs)
 *   3. QQ 音乐 (QRC 逐字 + 翻译)
 *   4. 酷狗音乐 (KRC 逐字 + 翻译)
 *   5. 网易云音乐 (EAPI YRC 逐字 + 翻译)
 *   6. 汽水音乐 (Soda 逐字/逐行 + 翻译)
 *
 * Strictly enforces duration & version-tag matching (never mixes Live/Cover/Remix with Studio)
 * and upgrades line-synced hits whenever a later platform provides true syllable-synced lyrics.
 */
export async function resolveAutoLyrics({ title, artist, album, durationSec = 0, force = false }) {
  const norm = normalizeTrackQuery(title, artist, album);
  if (!norm.title) {
    return { found: false, reason: 'EMPTY_TITLE' };
  }

  const durBucket = durationSec > 10 ? Math.round(durationSec / 4) : 0;
  const cacheHash = crypto
    .createHash('sha1')
    .update(`${CACHE_VERSION}|${normalize(norm.title)}|${normalize(norm.artist)}|${durBucket}`)
    .digest('hex');
  const cachePath = path.join(CACHE_DIR, `${CACHE_VERSION}-${cacheHash}.json`);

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

  try {
    // Resolve Apple Music ID + localized metadata via public iTunes Search (fast, ~350ms, cached)
    const itunes = await lookupItunesTrack(nodeRequestJSON, songQuery, controller.signal);
    const appleIds = itunes?.appleMusicIds || [];
    if (!songQuery.duration && itunes?.duration) {
      songQuery.duration = itunes.duration;
    }

    // Priority 1: LunaBeat TTML
    let result = await fetchFromLunaBeat(songQuery, appleIds);

    // Priority 2: Zennmn/am-lyrics TTML
    if (!result) {
      result = await fetchFromAmLyrics(songQuery, appleIds);
    }

    // Priority 3-6: QQ -> Kugou -> NetEase -> Soda (preferring true syllable-synced precision === 3)
    if (!result) {
      let bestHit = null;
      const platformOrder = ['qq', 'kugou', 'netease', 'soda'];

      for (const provider of platformOrder) {
        if (controller.signal.aborted) break;
        const hit = await fetchFromPlatform(provider, songQuery, controller.signal);
        if (hit && (!bestHit || hit.quality > bestHit.quality)) {
          bestHit = hit;
        }
        if (isRichWordHit(bestHit)) break;
      }

      // If iTunes returned a localized title/artist (e.g. Traditional -> Simplified or EN -> JP) and we still lack rich word timing, retry QQ/Kugou/NetEase
      if (
        !isRichWordHit(bestHit) &&
        itunes?.title &&
        (normalize(itunes.title) !== normalize(songQuery.title) ||
          (itunes.artist && normalize(itunes.artist) !== normalize(songQuery.artist))) &&
        !controller.signal.aborted
      ) {
        const localizedQuery = {
          ...songQuery,
          title: itunes.title,
          artist: itunes.artist || songQuery.artist,
          album: itunes.album || songQuery.album,
        };
        for (const provider of ['qq', 'kugou', 'netease']) {
          if (controller.signal.aborted) break;
          const hit = await fetchFromPlatform(provider, localizedQuery, controller.signal);
          if (hit && (!bestHit || hit.quality > bestHit.quality)) {
            bestHit = hit;
          }
          if (isRichWordHit(bestHit)) break;
        }
      }

      if (bestHit) {
        const isWord = bestHit.precision === 3;
        const ttml = structuredLyricsToTtml(bestHit.parsed);
        result = {
          source: `${PLATFORM_LABELS[bestHit.provider]} (${isWord ? '逐字' : '逐行'})`,
          format: 'ttml',
          syllableSynced: isWord,
          content: ttml,
          matchedTitle: bestHit.candidate.title,
          matchedArtist: bestHit.candidate.artist,
        };
      }
    }

    if (!result) {
      return {
        found: false,
        query: norm,
        reason: 'NOT_FOUND',
      };
    }

    const payload = {
      found: true,
      fromCache: false,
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

// Warm up LunaBeat & am-lyrics indexes asynchronously on server boot
void ensureLunaBeatIndex();
void ensureAmLyricsIndex();
