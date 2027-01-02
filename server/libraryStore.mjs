import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const RETRYABLE_WIN_CODES = new Set(['EPERM', 'EACCES', 'EBUSY']);

function writeFileAtomicSync(targetPath, content, encoding = 'utf8') {
  const resolved = path.resolve(targetPath);
  fs.mkdirSync(path.dirname(resolved), { recursive: true });
  try {
    if (fs.existsSync(resolved) && fs.statSync(resolved).isDirectory()) {
      const err = new Error(`EISDIR: illegal operation on a directory, open '${resolved}'`);
      err.code = 'EISDIR';
      throw err;
    }
  } catch (err) {
    if (err?.code === 'EISDIR') throw err;
  }
  const tmpPath = `${resolved}.${process.pid}.${Date.now()}.${Math.random().toString(36).slice(2, 7)}.tmp`;
  const bakPath = `${resolved}.bak`;
  try {
    fs.writeFileSync(tmpPath, content, encoding);
    if (fs.existsSync(resolved)) {
      try {
        fs.copyFileSync(resolved, bakPath);
      } catch {}
    }
    for (let attempt = 0; attempt < 5; attempt += 1) {
      try {
        fs.renameSync(tmpPath, resolved);
        return;
      } catch (err) {
        if (!RETRYABLE_WIN_CODES.has(err?.code) || attempt === 4) throw err;
        try {
          Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 20 * (attempt + 1));
        } catch {}
      }
    }
  } finally {
    try {
      if (fs.existsSync(tmpPath)) fs.unlinkSync(tmpPath);
    } catch {}
  }
}

function backupCorruptFileSync(targetPath) {
  const resolved = path.resolve(targetPath);
  if (!fs.existsSync(resolved)) return null;
  const backupPath = `${resolved}.corrupt.${Date.now()}.bak`;
  try {
    fs.copyFileSync(resolved, backupPath);
    return backupPath;
  } catch {
    return null;
  }
}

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

const MAX_FAVORITES = 20000;
const MAX_RECENT = 120;
const MAX_EXPORT_BYTES = 12 * 1024 * 1024;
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

/**
 * Normalizes Windows canonical keys and iOS 4-segment strictKeys
 * (e.g. "qq:song_mid::001abc" -> "qq:001abc", "netease:song_id::123" -> "netease:ne:123",
 *  "kugou:hash::abc" -> "kugou:abc", "itunes:catalog_id:cn:123" -> "itunes:123")
 * so backups round-trip seamlessly across iOS and Windows.
 */
export function normalizeStarredKey(rawKey) {
  const s = String(rawKey || '').trim();
  if (!s) return '';
  const mQq = s.match(/^qq:song_mid:[^:]*:(.+)$/i);
  if (mQq?.[1]) return `qq:${mQq[1].trim()}`;
  const mNe = s.match(/^netease:song_id:[^:]*:(.+)$/i);
  if (mNe?.[1]) return `netease:ne:${mNe[1].trim()}`;
  const mKg = s.match(/^kugou:hash:[^:]*:(.+)$/i);
  if (mKg?.[1]) return `kugou:${mKg[1].trim().toLowerCase()}`;
  const mAm = s.match(/^(?:itunes|apple_music):catalog_id:[^:]*:(.+)$/i);
  if (mAm?.[1]) return `itunes:${mAm[1].trim()}`;
  return s;
}

function sanitizeTrack(raw, { maxInlineArtLen = 180000 } = {}) {
  if (!raw || typeof raw !== 'object') return null;
  const title = String(raw.title || '').trim();
  if (!title) return null;
  const rawBackend = String(raw.backend || '').trim().toLowerCase();
  const backend = VALID_BACKENDS.has(rawBackend) ? rawBackend : 'local';
  const id = String(raw.id || buildLibraryTrackKey({ ...raw, backend, title }) || `trk:${Date.now()}`).trim();
  const artworkUrl = String(raw.artworkUrl || '').trim();
  // Avoid bloating JSON with giant base64 SMTC thumbnails
  const safeArtwork = artworkUrl.startsWith('data:') && artworkUrl.length > maxInlineArtLen ? '' : artworkUrl;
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

function persistLibrary(state, { allowCorruptRecovery = false } = {}) {
  if (corruptOnDisk) {
    if (allowCorruptRecovery) {
      backupCorruptFileSync(getLibraryPath());
      corruptOnDisk = false;
    } else {
      const err = new Error('[libraryStore] Refusing to overwrite corrupt library state JSON on disk');
      console.warn(err.message);
      throw err;
    }
  }
  try {
    writeFileAtomicSync(getLibraryPath(), JSON.stringify(state, null, 2), 'utf8');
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
  if (inLibrary && filtered.length + 1 > MAX_FAVORITES) {
    const err = new Error(`本地资料库已达上限 ${MAX_FAVORITES} 首，已拒绝写入以避免静默丢失旧曲目`);
    err.statusCode = 400;
    throw err;
  }
  const nextFavorites = inLibrary ? [{ ...clean, addedAt: Date.now() }, ...filtered] : filtered;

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
  const clean = sanitizeTrack(rawTrack, { maxInlineArtLen: 65536 });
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

function mergeTrackLists(existingList, incomingList, timeField, maxItems, mode, { rejectOnOverflow = false } = {}) {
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

  if (rejectOnOverflow && result.length > maxItems) {
    const err = new Error(`曲目数量（${result.length}）超过上限 ${maxItems}，已拒绝操作以避免静默丢失已有曲目`);
    err.statusCode = 400;
    throw err;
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
  const buildBundle = (stripInlineArt) => {
    const cleanList = (list) =>
      stripInlineArt
        ? list.map((item) =>
            item && typeof item.artworkUrl === 'string' && item.artworkUrl.startsWith('data:')
              ? { ...item, artworkUrl: '' }
              : item
          )
        : list;
    return {
      version: 1,
      app: 'apple-music-lyric-lab',
      exportedAt: new Date().toISOString(),
      favorites: cleanList(state.favorites),
      recent: cleanList(state.recent),
      starredKeys: Array.isArray(state.starredKeys) ? state.starredKeys : [],
      ...(stripInlineArt ? { inlineArtworkStripped: true } : {}),
    };
  };

  const full = buildBundle(false);
  if (Buffer.byteLength(JSON.stringify(full), 'utf8') > MAX_EXPORT_BYTES) {
    return buildBundle(true);
  }
  return full;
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
  let favMerged;
  try {
    favMerged = rawFavs
      ? mergeTrackLists(current.favorites, rawFavs, 'addedAt', MAX_FAVORITES, safeMode, {
          rejectOnOverflow: true,
        })
      : { items: current.favorites, addedCount: 0 };
  } catch (err) {
    return { ok: false, error: err?.message || '曲目数量超出资料库上限' };
  }
  const recMerged = rawRecent
    ? mergeTrackLists(current.recent, rawRecent, 'playedAt', MAX_RECENT, safeMode)
    : { items: current.recent, addedCount: 0 };

  // L02: For legacy backups lacking starredKeys, derive stars ONLY from validated incoming rawFavs,
  // never from already-existing library-only tracks! Also normalize iOS 4-segment strictKeys (L10).
  const incomingStars = rawStarred
    ? rawStarred.map((k) => normalizeStarredKey(k)).filter(Boolean)
    : rawFavs
      ? rawFavs
          .map((raw) => sanitizeTrack(raw))
          .filter(Boolean)
          .map((clean) => normalizeStarredKey(clean.key || buildLibraryTrackKey(clean)))
          .filter(Boolean)
      : [];
  const nextStarSet =
    safeMode === 'replace'
      ? new Set(incomingStars)
      : new Set([...(current.starredKeys || []).map((k) => normalizeStarredKey(k)).filter(Boolean), ...incomingStars]);

  const nextState = {
    favorites: favMerged.items,
    recent: recMerged.items,
    starredKeys: Array.from(nextStarSet),
  };
  persistLibrary(nextState, { allowCorruptRecovery: true });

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
