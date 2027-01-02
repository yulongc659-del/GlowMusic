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

const __dirname = path.dirname(fileURLToPath(import.meta.url));
let activeDataDir = process.env.GLOW_DATA_DIR ? path.resolve(process.env.GLOW_DATA_DIR) : __dirname;

function getSettingsPath() {
  return path.join(activeDataDir, '.app-settings.json');
}

export function setSettingsDataDir(dir) {
  if (!dir) return;
  const resolved = path.resolve(dir);
  if (resolved === activeDataDir) return;
  activeDataDir = resolved;
  cachedSettings = null;
  corruptOnDisk = false;
  try {
    fs.mkdirSync(activeDataDir, { recursive: true });
    const targetPath = getSettingsPath();
    const legacyPath = path.join(__dirname, '.app-settings.json');
    if (!fs.existsSync(targetPath) && fs.existsSync(legacyPath)) {
      fs.copyFileSync(legacyPath, targetPath);
    }
  } catch (err) {
    console.warn('[settingsStore] Failed to initialize data dir:', err.message);
  }
}

export const VALID_STOREFRONTS = ['cn', 'hk', 'tw', 'jp', 'kr', 'us', 'gb', 'sg'];
export const VALID_BACKENDS = ['smtc', 'netease', 'qq', 'kugou'];
export const VALID_NE_QUALITIES = ['standard', 'exhigh', 'lossless', 'hires'];
export const VALID_QQ_QUALITIES = ['m4a', 'mp3_128', 'mp3_320', 'flac'];
export const VALID_KG_QUALITIES = ['mp3_128', 'mp3_320', 'flac'];

const DEFAULT_SETTINGS = {
  activeBackend: 'smtc',
  storefront: 'cn',
  lyricSourcePref: 'auto',
  autoBackfillTranslation: true,
  smtcLyricOffsetSec: 0,
  playbackVolume: 0.85,
  playbackMuted: false,
  neteaseCookie: '',
  neteaseQuality: 'lossless',
  qqCookie: '',
  qqQuality: 'mp3_320',
  kugouToken: '',
  kugouUserId: '',
  kugouNickname: '',
  kugouAvatarUrl: '',
  kugouDfid: '',
  kugouMid: '',
  kugouQuality: 'flac',
  favoriteSyncNetease: true,
  favoriteSyncQq: true,
  favoriteSyncKugou: true,
};

let cachedSettings = null;
let corruptOnDisk = false;

export function loadSettings() {
  if (cachedSettings) return cachedSettings;
  const settingsPath = getSettingsPath();
  try {
    if (fs.existsSync(settingsPath)) {
      const parsed = JSON.parse(fs.readFileSync(settingsPath, 'utf8'));
      corruptOnDisk = false;
      cachedSettings = {
        ...DEFAULT_SETTINGS,
        ...(parsed && typeof parsed === 'object' ? parsed : {}),
      };
      return cachedSettings;
    }
  } catch (err) {
    corruptOnDisk = true;
    console.warn('[settingsStore] Failed to load settings, using defaults:', err.message);
  }
  cachedSettings = { ...DEFAULT_SETTINGS };
  return cachedSettings;
}

export function saveSettings(patch = {}) {
  const current = loadSettings();
  const next = { ...current };

  if (typeof patch.activeBackend === 'string' && VALID_BACKENDS.includes(patch.activeBackend)) {
    next.activeBackend = patch.activeBackend;
  }
  if (typeof patch.storefront === 'string' && VALID_STOREFRONTS.includes(patch.storefront.toLowerCase())) {
    next.storefront = patch.storefront.toLowerCase();
  }
  if (typeof patch.lyricSourcePref === 'string') {
    next.lyricSourcePref = patch.lyricSourcePref;
  }
  if (typeof patch.autoBackfillTranslation === 'boolean') {
    next.autoBackfillTranslation = patch.autoBackfillTranslation;
  }
  if (typeof patch.smtcLyricOffsetSec === 'number' && Number.isFinite(patch.smtcLyricOffsetSec)) {
    const clamped = Math.max(-3.0, Math.min(3.0, Math.round(patch.smtcLyricOffsetSec * 100) / 100));
    next.smtcLyricOffsetSec = clamped;
  }
  if (typeof patch.playbackVolume === 'number' && Number.isFinite(patch.playbackVolume)) {
    next.playbackVolume = Math.max(0, Math.min(1, Math.round(patch.playbackVolume * 1000) / 1000));
  }
  if (typeof patch.playbackMuted === 'boolean') {
    next.playbackMuted = patch.playbackMuted;
  }
  if (typeof patch.neteaseCookie === 'string') {
    next.neteaseCookie = patch.neteaseCookie.trim();
  }
  if (typeof patch.neteaseQuality === 'string' && VALID_NE_QUALITIES.includes(patch.neteaseQuality)) {
    next.neteaseQuality = patch.neteaseQuality;
  }
  if (typeof patch.qqCookie === 'string') {
    next.qqCookie = patch.qqCookie.trim();
  }
  if (typeof patch.qqQuality === 'string' && VALID_QQ_QUALITIES.includes(patch.qqQuality)) {
    next.qqQuality = patch.qqQuality;
  }
  if (typeof patch.kugouToken === 'string') {
    next.kugouToken = patch.kugouToken.trim();
  }
  if (typeof patch.kugouUserId === 'string') {
    next.kugouUserId = patch.kugouUserId.trim();
  }
  if (typeof patch.kugouNickname === 'string') {
    next.kugouNickname = patch.kugouNickname.trim();
  }
  if (typeof patch.kugouAvatarUrl === 'string') {
    next.kugouAvatarUrl = patch.kugouAvatarUrl.trim();
  }
  if (typeof patch.kugouDfid === 'string') {
    next.kugouDfid = patch.kugouDfid.trim();
  }
  if (typeof patch.kugouMid === 'string') {
    next.kugouMid = patch.kugouMid.trim();
  }
  if (typeof patch.kugouQuality === 'string' && VALID_KG_QUALITIES.includes(patch.kugouQuality)) {
    next.kugouQuality = patch.kugouQuality;
  }
  if (typeof patch.favoriteSyncNetease === 'boolean') {
    next.favoriteSyncNetease = patch.favoriteSyncNetease;
  }
  if (typeof patch.favoriteSyncQq === 'boolean') {
    next.favoriteSyncQq = patch.favoriteSyncQq;
  }
  if (typeof patch.favoriteSyncKugou === 'boolean') {
    next.favoriteSyncKugou = patch.favoriteSyncKugou;
  }

  if (corruptOnDisk) {
    const err = new Error('[settingsStore] Refusing to overwrite corrupt settings JSON on disk');
    console.warn(err.message);
    throw err;
  }
  try {
    writeFileAtomicSync(getSettingsPath(), JSON.stringify(next, null, 2), 'utf8');
    cachedSettings = next;
  } catch (err) {
    console.warn('[settingsStore] Failed to persist settings:', err.message);
    throw err;
  }
  return next;
}

export function getPublicSettings() {
  const s = loadSettings();
  return {
    activeBackend: s.activeBackend,
    storefront: s.storefront,
    lyricSourcePref: s.lyricSourcePref,
    autoBackfillTranslation: s.autoBackfillTranslation,
    smtcLyricOffsetSec: typeof s.smtcLyricOffsetSec === 'number' ? s.smtcLyricOffsetSec : 0,
    playbackVolume: typeof s.playbackVolume === 'number' ? s.playbackVolume : 0.85,
    playbackMuted: Boolean(s.playbackMuted),
    neteaseQuality: s.neteaseQuality,
    qqQuality: s.qqQuality,
    kugouQuality: s.kugouQuality || 'flac',
    hasNeteaseCookie: Boolean(s.neteaseCookie),
    hasQqCookie: Boolean(s.qqCookie),
    hasKugouAuth: Boolean(s.kugouToken && s.kugouUserId),
    favoriteSync: {
      netease: s.favoriteSyncNetease !== false,
      qq: s.favoriteSyncQq !== false,
      kugou: s.favoriteSyncKugou !== false,
    },
  };
}
