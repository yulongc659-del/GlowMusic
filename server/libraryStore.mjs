import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const LIBRARY_PATH = path.join(__dirname, '.library-state.json');

const MAX_FAVORITES = 500;
const MAX_RECENT = 120;
const VALID_BACKENDS = new Set(['netease', 'qq', 'kugou', 'apple_music', 'itunes', 'smtc', 'local']);

let cachedLibrary = null;
let corruptOnDisk = false;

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
  if (id) {
    if (!backend || id.toLowerCase().startsWith(`${backend}:`)) {
      return id;
    }
    return `${backend}:${id}`;
  }
  const title = normalizeText(track.title);
  const artist = normalizeText(track.artist);
  if (title) {
    return backend ? `meta:${backend}:${title}|${artist}` : `meta:${title}|${artist}`;
  }
  return '';
}

function sanitizeTrack(raw) {
  if (!raw || typeof raw !== 'object') return null;
  const title = String(raw.title || '').trim();
  if (!title) return null;
  const rawBackend = String(raw.backend || '').trim().toLowerCase();
  const backend = VALID_BACKENDS.has(rawBackend) ? rawBackend : 'local';
  const id = String(raw.id || buildLibraryTrackKey({ ...raw, backend, title }) || `trk:${Date.now()}`).trim();
  const artworkUrl = String(raw.artworkUrl || '').trim();
  // Avoid bloating JSON with giant base64 SMTC thumbnails (> 180KB)
  const safeArtwork = artworkUrl.startsWith('data:') && artworkUrl.length > 180000 ? '' : artworkUrl;
  return {
    ...raw,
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
      corruptOnDisk = false;
      cachedLibrary = {
        favorites: Array.isArray(parsed?.favorites) ? parsed.favorites : [],
        recent: Array.isArray(parsed?.recent) ? parsed.recent : [],
      };
      return cachedLibrary;
    }
  } catch (err) {
    corruptOnDisk = true;
    console.warn('[libraryStore] Failed to load library state:', err.message);
  }
  cachedLibrary = { favorites: [], recent: [] };
  return cachedLibrary;
}

function persistLibrary(state) {
  if (corruptOnDisk) {
    const err = new Error('[libraryStore] Refusing to overwrite corrupt library state JSON on disk');
    console.warn(err.message);
    throw err;
  }
  try {
    fs.writeFileSync(LIBRARY_PATH, JSON.stringify(state, null, 2), 'utf8');
    cachedLibrary = state;
  } catch (err) {
    console.warn('[libraryStore] Failed to persist library state:', err.message);
    throw err;
  }
}

export function setFavoriteTrack(rawTrack, liked) {
  const state = loadLibraryState();
  const clean = sanitizeTrack(rawTrack);
  if (!clean) return { state, track: null, liked: false };

  const key = clean.key;
  const hasExplicitId = Boolean(String(rawTrack?.id || '').trim());
  const metaKey = `meta:${normalizeText(clean.title)}|${normalizeText(clean.artist)}`;
  const matches = (item) => {
    const itemKey = item.key || buildLibraryTrackKey(item);
    if (key && itemKey === key) return true;
    if (hasExplicitId && item.id === clean.id && (!item.backend || item.backend === clean.backend)) {
      return true;
    }
    if (!hasExplicitId && !item.id && clean.title) {
      return `meta:${normalizeText(item.title)}|${normalizeText(item.artist)}` === metaKey;
    }
    return false;
  };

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
  const filtered = state.recent.filter((item) => {
    const itemKey = item.key || buildLibraryTrackKey(item);
    return itemKey !== key && !(item.id === clean.id && item.backend === clean.backend);
  });
  const nextRecent = [{ ...clean, playedAt: Date.now() }, ...filtered].slice(0, MAX_RECENT);
  const nextState = { ...state, recent: nextRecent };
  persistLibrary(nextState);
  return nextState;
}

function getTrackMetaKey(track) {
  const title = normalizeText(track?.title);
  if (!title) return '';
  return `meta:${normalizeText(track?.backend)}:${title}|${normalizeText(track?.artist)}`;
}

function mergeTrackLists(existingList, incomingList, timeField, maxItems, mode) {
  const base = mode === 'replace' ? [] : existingList.map((item) => ({ ...item }));
  const result = [];
  const seenKeys = new Set();
  const seenBackendIds = new Set();
  const seenIdlessMeta = new Set();

  const register = (item, hasExplicitId) => {
    if (item.key) seenKeys.add(item.key);
    if (hasExplicitId && item.id) seenBackendIds.add(`${item.backend}|${item.id}`);
    if (!hasExplicitId) {
      const mk = getTrackMetaKey(item);
      if (mk) seenIdlessMeta.add(mk);
    }
  };

  for (const item of base) {
    const clean = sanitizeTrack(item);
    if (!clean) continue;
    const ts = Number(item[timeField]) || Date.now();
    const entry = { ...clean, [timeField]: ts };
    const hasExplicitId = Boolean(String(item?.id || '').trim());
    result.push(entry);
    register(entry, hasExplicitId);
  }

  let incomingAdded = 0;
  for (const raw of incomingList) {
    const clean = sanitizeTrack(raw);
    if (!clean) continue;
    const hasExplicitId = Boolean(String(raw?.id || '').trim());
    const mk = getTrackMetaKey(clean);
    const duplicate =
      (clean.key && seenKeys.has(clean.key)) ||
      (hasExplicitId && clean.id && seenBackendIds.has(`${clean.backend}|${clean.id}`)) ||
      (!hasExplicitId && mk && seenIdlessMeta.has(mk));
    if (duplicate) continue;

    const ts = Number(raw?.[timeField]) || Date.now();
    const entry = { ...clean, [timeField]: ts, __incoming: true };
    result.push(entry);
    register(entry, hasExplicitId);
  }

  result.sort((a, b) => (Number(b[timeField]) || 0) - (Number(a[timeField]) || 0));
  const sliced = result.slice(0, maxItems).map((item) => {
    if (item.__incoming) {
      incomingAdded += 1;
      const { __incoming, ...rest } = item;
      return rest;
    }
    return item;
  });
  return {
    items: sliced,
    addedCount: incomingAdded,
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
