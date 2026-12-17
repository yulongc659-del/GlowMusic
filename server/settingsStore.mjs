import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const SETTINGS_PATH = path.join(__dirname, '.app-settings.json');

export const VALID_STOREFRONTS = ['cn', 'hk', 'tw', 'jp', 'kr', 'us', 'gb', 'sg'];
export const VALID_BACKENDS = ['smtc', 'netease', 'qq'];
export const VALID_NE_QUALITIES = ['standard', 'exhigh', 'lossless', 'hires'];
export const VALID_QQ_QUALITIES = ['m4a', 'mp3_128', 'mp3_320', 'flac'];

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
};

let cachedSettings = null;
let corruptOnDisk = false;

export function loadSettings() {
  if (cachedSettings) return cachedSettings;
  try {
    if (fs.existsSync(SETTINGS_PATH)) {
      const parsed = JSON.parse(fs.readFileSync(SETTINGS_PATH, 'utf8'));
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

  if (corruptOnDisk) {
    const err = new Error('[settingsStore] Refusing to overwrite corrupt settings JSON on disk');
    console.warn(err.message);
    throw err;
  }
  try {
    fs.writeFileSync(SETTINGS_PATH, JSON.stringify(next, null, 2), 'utf8');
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
    hasNeteaseCookie: Boolean(s.neteaseCookie),
    hasQqCookie: Boolean(s.qqCookie),
  };
}
