import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const LIBRARY_PATH = path.join(__dirname, '.library-state.json');

const MAX_FAVORITES = 500;
const MAX_RECENT = 80;

let cachedLibrary = null;

function normalizeText(s) {
  return String(s || '')
    .trim()
    .toLowerCase()
    .replace(/\s+/g, ' ');
}

export function buildLibraryTrackKey(track) {
  if (!track || typeof track !== 'object') return '';
  const backend = String(track.backend || '').trim().toLowerCase();
  const id = String(track.id || '').trim();
  if ((backend === 'netease' || backend === 'qq') && id) {
    return id;
  }
  const title = normalizeText(track.title);
  const artist = normalizeText(track.artist);
  if (title) {
    return `meta:${title}|${artist}`;
  }
  return id;
}

function sanitizeTrack(raw) {
  if (!raw || typeof raw !== 'object') return null;
  const title = String(raw.title || '').trim();
  if (!title) return null;
  const backend = ['netease', 'qq', 'itunes', 'smtc', 'local'].includes(raw.backend)
    ? raw.backend
    : 'local';
  const id = String(raw.id || buildLibraryTrackKey(raw) || `trk:${Date.now()}`).trim();
  const artworkUrl = String(raw.artworkUrl || '').trim();
  // Avoid bloating JSON with giant base64 SMTC thumbnails (> 180KB)
  const safeArtwork = artworkUrl.startsWith('data:') && artworkUrl.length > 180000 ? '' : artworkUrl;
  return {
    id,
    rawId: String(raw.rawId || '').trim(),
    mediaMid: raw.mediaMid ? String(raw.mediaMid).trim() : undefined,
    qqSongId: raw.qqSongId ? String(raw.qqSongId).trim() : undefined,
    backend,
    title,
    artist: String(raw.artist || '').trim(),
    album: String(raw.album || '').trim(),
    durationSec: Math.max(0, Math.round(Number(raw.durationSec) || 0)),
    artworkUrl: safeArtwork,
    previewUrl: raw.previewUrl ? String(raw.previewUrl).trim() : undefined,
    traits: Array.isArray(raw.traits) ? raw.traits.slice(0, 4).map(String) : undefined,
    key: buildLibraryTrackKey({ ...raw, id, backend, title }),
  };
}

export function loadLibraryState() {
  if (cachedLibrary) return cachedLibrary;
  try {
    if (fs.existsSync(LIBRARY_PATH)) {
      const parsed = JSON.parse(fs.readFileSync(LIBRARY_PATH, 'utf8'));
      cachedLibrary = {
        favorites: Array.isArray(parsed?.favorites) ? parsed.favorites : [],
        recent: Array.isArray(parsed?.recent) ? parsed.recent : [],
      };
      return cachedLibrary;
    }
  } catch (err) {
    console.warn('[libraryStore] Failed to load library state:', err.message);
  }
  cachedLibrary = { favorites: [], recent: [] };
  return cachedLibrary;
}

function persistLibrary(state) {
  cachedLibrary = state;
  try {
    fs.writeFileSync(LIBRARY_PATH, JSON.stringify(state, null, 2), 'utf8');
  } catch (err) {
    console.warn('[libraryStore] Failed to persist library state:', err.message);
  }
}

export function setFavoriteTrack(rawTrack, liked) {
  const state = loadLibraryState();
  const clean = sanitizeTrack(rawTrack);
  if (!clean) return { state, track: null, liked: false };

  const key = clean.key;
  const metaKey = `meta:${normalizeText(clean.title)}|${normalizeText(clean.artist)}`;
  const matches = (item) =>
    item.key === key ||
    item.id === clean.id ||
    (clean.title && `meta:${normalizeText(item.title)}|${normalizeText(item.artist)}` === metaKey);

  const filtered = state.favorites.filter((item) => !matches(item));
  const nextFavorites = liked
    ? [{ ...clean, addedAt: Date.now() }, ...filtered].slice(0, MAX_FAVORITES)
    : filtered;

  const nextState = { ...state, favorites: nextFavorites };
  persistLibrary(nextState);
  return { state: nextState, track: clean, liked: Boolean(liked) };
}

export function recordRecentTrack(rawTrack) {
  const state = loadLibraryState();
  const clean = sanitizeTrack(rawTrack);
  if (!clean) return state;

  const key = clean.key;
  const filtered = state.recent.filter((item) => item.key !== key && item.id !== clean.id);
  const nextRecent = [{ ...clean, playedAt: Date.now() }, ...filtered].slice(0, MAX_RECENT);
  const nextState = { ...state, recent: nextRecent };
  persistLibrary(nextState);
  return nextState;
}

function getTrackMetaKey(track) {
  const title = normalizeText(track?.title);
  if (!title) return '';
  return `meta:${title}|${normalizeText(track?.artist)}`;
}

function mergeTrackLists(existingList, incomingList, timeField, maxItems, mode) {
  const base = mode === 'replace' ? [] : existingList.map((item) => ({ ...item }));
  const result = [];
  const seenKeys = new Set();
  const seenIds = new Set();
  const seenMeta = new Set();

  const register = (item) => {
    if (item.key) seenKeys.add(item.key);
    if (item.id) seenIds.add(item.id);
    const mk = getTrackMetaKey(item);
    if (mk) seenMeta.add(mk);
  };

  for (const item of base) {
    const clean = sanitizeTrack(item);
    if (!clean) continue;
    const ts = Number(item[timeField]) || Date.now();
    const entry = { ...clean, [timeField]: ts };
    result.push(entry);
    register(entry);
  }

  let addedCount = 0;
  for (const raw of incomingList) {
    const clean = sanitizeTrack(raw);
    if (!clean) continue;
    const mk = getTrackMetaKey(clean);
    const duplicate =
      (clean.key && seenKeys.has(clean.key)) ||
      (clean.id && seenIds.has(clean.id)) ||
      (mk && seenMeta.has(mk));
    if (duplicate) continue;

    const ts = Number(raw?.[timeField]) || Date.now();
    const entry = { ...clean, [timeField]: ts };
    result.push(entry);
    register(entry);
    addedCount += 1;
  }

  result.sort((a, b) => (Number(b[timeField]) || 0) - (Number(a[timeField]) || 0));
  return {
    items: result.slice(0, maxItems),
    addedCount,
  };
}

export function exportLibraryBundle() {
  const state = loadLibraryState();
  return {
    version: 1,
    app: 'apple-music-lyric-lab',
    exportedAt: new Date().toISOString(),
    favorites: state.favorites,
    recent: state.recent,
  };
}

export function importLibraryBundle(bundle, mode = 'merge') {
  const safeMode = mode === 'replace' ? 'replace' : 'merge';
  const payload = bundle && typeof bundle === 'object' ? bundle : null;
  const rawFavs = Array.isArray(payload?.favorites) ? payload.favorites : null;
  const rawRecent = Array.isArray(payload?.recent) ? payload.recent : null;

  if (!rawFavs && !rawRecent) {
    return {
      ok: false,
      error: '无效的备份文件：缺少 favorites 或 recent 曲目列表',
    };
  }

  const current = loadLibraryState();
  const favMerged = rawFavs
    ? mergeTrackLists(current.favorites, rawFavs, 'addedAt', MAX_FAVORITES, safeMode)
    : { items: current.favorites, addedCount: 0 };
  const recMerged = rawRecent
    ? mergeTrackLists(current.recent, rawRecent, 'playedAt', MAX_RECENT, safeMode)
    : { items: current.recent, addedCount: 0 };

  const nextState = {
    favorites: favMerged.items,
    recent: recMerged.items,
  };
  persistLibrary(nextState);

  return {
    ok: true,
    mode: safeMode,
    addedFavorites: favMerged.addedCount,
    addedRecent: recMerged.addedCount,
    totalFavorites: nextState.favorites.length,
    totalRecent: nextState.recent.length,
    state: nextState,
  };
}
