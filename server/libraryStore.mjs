import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
let activeDataDir = process.env.GLOW_DATA_DIR ? path.resolve(process.env.GLOW_DATA_DIR) : __dirname;

function getLibraryPath() {
  return path.join(activeDataDir, '.library-state.json');
}

export function setLibraryDataDir(dir) {
  if (!dir) return;
  const resolved = path.resolve(dir);
  if (resolved === activeDataDir) return;
  activeDataDir = resolved;
  cachedLibrary = null;
  corruptOnDisk = false;
  try {
    fs.mkdirSync(activeDataDir, { recursive: true });
    const targetPath = getLibraryPath();
    const legacyPath = path.join(__dirname, '.library-state.json');
    if (!fs.existsSync(targetPath) && fs.existsSync(legacyPath)) {
      fs.copyFileSync(legacyPath, targetPath);
    }
  } catch (err) {
    console.warn('[libraryStore] Failed to initialize data dir:', err.message);
  }
}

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
  const libraryPath = getLibraryPath();
  try {
    if (fs.existsSync(libraryPath)) {
      const parsed = JSON.parse(fs.readFileSync(libraryPath, 'utf8'));
      corruptOnDisk = false;
      const favorites = Array.isArray(parsed?.favorites) ? parsed.favorites : [];
      const recent = Array.isArray(parsed?.recent) ? parsed.recent : [];
      // 缺省 starredKeys 表示旧版数据（当时所有入库曲目均为本地点过红心的歌曲），自动无损迁移并独立持久化
      const starredKeys = Array.isArray(parsed?.starredKeys)
        ? Array.from(new Set(parsed.starredKeys.map((k) => String(k || '').trim()).filter(Boolean)))
        : Array.from(new Set(favorites.map((item) => item?.key || buildLibraryTrackKey(item)).filter(Boolean)));
      cachedLibrary = {
        favorites,
        recent,
        starredKeys,
      };
      return cachedLibrary;
    }
  } catch (err) {
    corruptOnDisk = true;
    console.warn('[libraryStore] Failed to load library state:', err.message);
  }
  cachedLibrary = { favorites: [], recent: [], starredKeys: [] };
  return cachedLibrary;
}

function persistLibrary(state) {
  if (corruptOnDisk) {
    const err = new Error('[libraryStore] Refusing to overwrite corrupt library state JSON on disk');
    console.warn(err.message);
    throw err;
  }
  try {
    fs.mkdirSync(activeDataDir, { recursive: true });
    const target = getLibraryPath();
    const tmp = `${target}.${process.pid}.${Date.now()}.tmp`;
    const bak = `${target}.bak`;
    const payload = JSON.stringify(state, null, 2);
    fs.writeFileSync(tmp, payload, 'utf8');
    if (fs.existsSync(target)) {
      try {
        fs.copyFileSync(target, bak);
      } catch {
        // ignore backup failure
      }
    }
    try {
      fs.renameSync(tmp, target);
    } catch (renameErr) {
      try {
        fs.unlinkSync(tmp);
      } catch {
        // ignore cleanup failure
      }
      throw renameErr;
    }
    cachedLibrary = state;
  } catch (err) {
    console.warn('[libraryStore] Failed to persist library state:', err.message);
    throw err;
  }
}

/**
 * 仅修改本机资料库归属（`+` / `✓`），保留 v1 JSON `favorites` 字段兼容性，绝不改写星标 `starredKeys` 或远端平台红心。
 */
export function setLocalLibraryTrack(rawTrack, inLibrary) {
  const state = loadLibraryState();
  const clean = sanitizeTrack(rawTrack);
  if (!clean) return { state, track: null, inLibrary: false };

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
  const nextFavorites = inLibrary
    ? [{ ...clean, addedAt: Date.now() }, ...filtered].slice(0, MAX_FAVORITES)
    : filtered;

  const nextState = { ...state, favorites: nextFavorites };
  persistLibrary(nextState);
  return { state: nextState, track: clean, inLibrary: Boolean(inLibrary) };
}

/**
 * 仅修改本地星标状态（`★`），与本地资料库归属（`favorites`）彻底解耦，允许只点星标不入库或入库不点星标。
 */
export function setStarredTrack(rawTrack, starred) {
  const state = loadLibraryState();
  const clean = sanitizeTrack(rawTrack);
  if (!clean) return { state, track: null, starred: false };

  const key = clean.key;
  const existing = Array.isArray(state.starredKeys) ? state.starredKeys : [];
  const nextSet = new Set(existing);
  if (starred) {
    if (key) nextSet.add(key);
  } else {
    if (key) nextSet.delete(key);
    if (clean.id) nextSet.delete(clean.id);
  }

  const nextState = { ...state, starredKeys: Array.from(nextSet) };
  persistLibrary(nextState);
  return { state: nextState, track: clean, starred: Boolean(starred) };
}

/** 兼容旧版调用：同时维护本地资料库与星标集合 */
export function setFavoriteTrack(rawTrack, liked) {
  const libRes = setLocalLibraryTrack(rawTrack, liked);
  if (!libRes.track) return { state: libRes.state, track: null, liked: false };
  const starRes = setStarredTrack(rawTrack, liked);
  return { state: starRes.state, track: libRes.track, liked: Boolean(liked) };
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
    starredKeys: Array.isArray(state.starredKeys) ? state.starredKeys : [],
  };
}

export function importLibraryBundle(bundle, mode = 'merge') {
  const safeMode = mode === 'replace' ? 'replace' : 'merge';
  const payload = bundle && typeof bundle === 'object' ? bundle : null;
  const rawFavs = Array.isArray(payload?.favorites) ? payload.favorites : null;
  const rawRecent = Array.isArray(payload?.recent) ? payload.recent : null;
  const rawStarred = Array.isArray(payload?.starredKeys) ? payload.starredKeys : null;

  if (!rawFavs && !rawRecent && !rawStarred) {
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

  const incomingStars = rawStarred
    ? rawStarred.map((k) => String(k || '').trim()).filter(Boolean)
    : (rawFavs ? favMerged.items.map((item) => item?.key || buildLibraryTrackKey(item)).filter(Boolean) : []);
  const nextStarSet = safeMode === 'replace'
    ? new Set(incomingStars)
    : new Set([...(current.starredKeys || []), ...incomingStars]);

  const nextState = {
    favorites: favMerged.items,
    recent: recMerged.items,
    starredKeys: Array.from(nextStarSet),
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
