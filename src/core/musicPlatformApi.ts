import type { LyricSourcePref } from './liveSync';

export type MusicBackend = 'smtc' | 'netease' | 'qq';
export type SearchSourceFilter = 'all' | 'netease' | 'qq' | 'itunes';
export type StorefrontCode = 'cn' | 'hk' | 'tw' | 'jp' | 'kr' | 'us' | 'gb' | 'sg';
export type NetEaseQuality = 'standard' | 'exhigh' | 'lossless' | 'hires';
export type QQQuality = 'm4a' | 'mp3_128' | 'mp3_320' | 'flac';

export const STOREFRONT_OPTIONS: { code: StorefrontCode; label: string }[] = [
  { code: 'cn', label: 'CN' },
  { code: 'hk', label: 'HK' },
  { code: 'tw', label: 'TW' },
  { code: 'jp', label: 'JP' },
  { code: 'kr', label: 'KR' },
  { code: 'us', label: 'US' },
  { code: 'gb', label: 'GB' },
  { code: 'sg', label: 'SG' },
];

export interface AppSettings {
  activeBackend: MusicBackend;
  storefront: StorefrontCode;
  lyricSourcePref: LyricSourcePref;
  autoBackfillTranslation: boolean;
  smtcLyricOffsetSec: number;
  playbackVolume: number;
  playbackMuted: boolean;
  neteaseQuality: NetEaseQuality;
  qqQuality: QQQuality;
  hasNeteaseCookie: boolean;
  hasQqCookie: boolean;
}

export const DEFAULT_APP_SETTINGS: AppSettings = {
  activeBackend: 'smtc',
  storefront: 'cn',
  lyricSourcePref: 'auto',
  autoBackfillTranslation: true,
  smtcLyricOffsetSec: 0,
  playbackVolume: 0.85,
  playbackMuted: false,
  neteaseQuality: 'lossless',
  qqQuality: 'mp3_320',
  hasNeteaseCookie: false,
  hasQqCookie: false,
};

export interface NetEaseAccountInfo {
  loggedIn: boolean;
  uid: number;
  nickname: string;
  avatarUrl: string;
  isVip: boolean;
  vipLevel?: number;
  vipLabel: string;
  message: string;
}

export interface QQAccountInfo {
  loggedIn: boolean;
  uin: string;
  nickname: string;
  avatarUrl: string;
  hasKey: boolean;
  message: string;
}

export interface AccountsState {
  netease: NetEaseAccountInfo;
  qq: QQAccountInfo;
}

export interface CatalogCard {
  id: string;
  kind: string;
  backend: 'netease' | 'qq' | 'itunes';
  title: string;
  subtitle: string;
  description?: string;
  badge?: string;
  artworkUrl: string;
  trackCount?: number;
  appleMusicUrl?: string;
}

export interface CatalogTrack {
  id: string; // e.g. ne:12345 or qq:001abc or am:999
  rawId: string;
  mediaMid?: string;
  qqSongId?: string;
  backend: 'netease' | 'qq' | 'itunes';
  title: string;
  artist: string;
  album: string;
  durationSec: number;
  artworkUrl: string;
  previewUrl?: string;
  appleMusicUrl?: string;
  trackViewUrl?: string;
  traits?: string[];
}

export interface CatalogShelf {
  id: string;
  title: string;
  subtitle?: string;
  layout: 'hero' | 'cards' | 'tracks';
  items?: CatalogCard[];
  tracks?: CatalogTrack[];
}

export interface CatalogDetail {
  id: string;
  kind: string;
  backend: 'netease' | 'qq';
  title: string;
  subtitle: string;
  description: string;
  artworkUrl: string;
  tracks: CatalogTrack[];
}

export interface CatalogSearchResult {
  backend: SearchSourceFilter;
  songs: CatalogTrack[];
  playlists: CatalogCard[];
  albums: CatalogCard[];
  artists: CatalogCard[];
  byPlatform?: {
    netease: CatalogSearchResult;
    qq: CatalogSearchResult;
    itunes: CatalogSearchResult;
  };
}

export interface ResolvedStreamInfo {
  ok: boolean;
  audioUrl?: string;
  qualityLabel?: string;
  bitrateKbps?: number;
  ext?: string;
  isTrial?: boolean;
  fallbackUsed?: boolean;
  resolvedBackend?: 'netease' | 'qq';
  resolvedId?: string;
  fallbackReason?: string;
  error?: string;
}

export interface QQQrStartResponse {
  ok: boolean;
  key?: string;
  mode?: 'qq' | 'wx';
  qrDataUrl?: string;
  message?: string;
  error?: string;
}

export interface QQQrPollResponse {
  ok: boolean;
  code: number;
  message: string;
  loggedIn?: boolean;
  account?: QQAccountInfo | null;
  error?: string;
}

export interface NetEaseQrStartResponse {
  ok: boolean;
  unikey?: string;
  qrUrl?: string;
  qrDataUrl?: string;
  code?: number;
  message?: string;
  error?: string;
}

export interface NetEaseQrPollResponse {
  ok: boolean;
  code: number;
  message: string;
  loggedIn?: boolean;
  account?: NetEaseAccountInfo | null;
  error?: string;
}

/**
 * Proxies external NetEase / QQ / iTunes artwork URLs through our local bridge
 * so WebGL2 canvas `extractPaletteFromImage()` can read pixels without CORS taint.
 */
export function getArtworkProxyUrl(url?: string): string {
  const raw = String(url || '').trim();
  if (!raw) return '';
  if (raw.startsWith('data:') || raw.startsWith('blob:') || raw.startsWith('/api/')) return raw;
  return `/api/artwork?url=${encodeURIComponent(raw)}`;
}

async function reqJson<T>(url: string, init?: RequestInit): Promise<T> {
  const res = await fetch(url, init);
  const data = (await res.json()) as T;
  return data;
}

export async function fetchAppSettings(): Promise<AppSettings> {
  try {
    const data = await reqJson<{ settings?: AppSettings }>('/api/settings');
    return { ...DEFAULT_APP_SETTINGS, ...(data.settings || {}) };
  } catch {
    return DEFAULT_APP_SETTINGS;
  }
}

export async function updateAppSettings(patch: Partial<AppSettings>): Promise<AppSettings> {
  const data = await reqJson<{ ok?: boolean; settings?: AppSettings }>('/api/settings', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(patch),
  });
  return { ...DEFAULT_APP_SETTINGS, ...(data.settings || patch) };
}

export async function fetchAccountStatus(force = false): Promise<{
  settings: AppSettings;
  accounts: AccountsState;
}> {
  const data = await reqJson<{ settings?: AppSettings; accounts?: AccountsState }>(
    `/api/account/status${force ? '?force=1' : ''}`
  );
  return {
    settings: { ...DEFAULT_APP_SETTINGS, ...(data.settings || {}) },
    accounts: data.accounts || {
      netease: {
        loggedIn: false,
        uid: 0,
        nickname: '',
        avatarUrl: '',
        isVip: false,
        vipLabel: '',
        message: '未登录网易云账号',
      },
      qq: {
        loggedIn: false,
        uin: '',
        nickname: '',
        avatarUrl: '',
        hasKey: false,
        message: '未配置 QQ 音乐 Cookie',
      },
    },
  };
}

export async function startNeteaseQr(): Promise<NetEaseQrStartResponse> {
  return reqJson<NetEaseQrStartResponse>('/api/account/netease/qr/start', { method: 'POST' });
}

export async function pollNeteaseQr(unikey: string): Promise<NetEaseQrPollResponse> {
  return reqJson<NetEaseQrPollResponse>(`/api/account/netease/qr/poll?key=${encodeURIComponent(unikey)}`);
}

export async function saveNeteaseCookie(cookie: string): Promise<{
  ok: boolean;
  account?: NetEaseAccountInfo;
  settings?: AppSettings;
  error?: string;
}> {
  return reqJson('/api/account/netease/cookie', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ cookie }),
  });
}

export async function logoutNetease(): Promise<{
  ok: boolean;
  account?: NetEaseAccountInfo;
  settings?: AppSettings;
}> {
  return reqJson('/api/account/netease/logout', { method: 'POST' });
}

export async function startQqQr(mode: 'qq' | 'wx' = 'qq'): Promise<QQQrStartResponse> {
  return reqJson<QQQrStartResponse>('/api/account/qq/qr/start', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ mode }),
  });
}

export async function pollQqQr(key: string): Promise<QQQrPollResponse> {
  return reqJson<QQQrPollResponse>(`/api/account/qq/qr/poll?key=${encodeURIComponent(key)}`);
}

export async function saveQqCookie(cookie: string): Promise<{
  ok: boolean;
  account?: QQAccountInfo;
  settings?: AppSettings;
  error?: string;
}> {
  return reqJson('/api/account/qq/cookie', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ cookie }),
  });
}

export async function logoutQq(): Promise<{
  ok: boolean;
  account?: QQAccountInfo;
  settings?: AppSettings;
}> {
  return reqJson('/api/account/qq/logout', { method: 'POST' });
}

export async function fetchCatalogHome(backend: 'netease' | 'qq'): Promise<{
  backend: 'netease' | 'qq';
  shelves: CatalogShelf[];
}> {
  return reqJson(`/api/catalog/home?backend=${encodeURIComponent(backend)}`);
}

export async function fetchUserPlaylists(backend: 'all' | 'netease' | 'qq' = 'all'): Promise<{
  netease: CatalogCard[];
  qq: CatalogCard[];
}> {
  return reqJson(`/api/catalog/playlists?backend=${encodeURIComponent(backend)}`);
}

export async function fetchCatalogDetail(
  backend: 'netease' | 'qq',
  kind: string,
  id: string,
  titleHint = ''
): Promise<CatalogDetail> {
  const qs = new URLSearchParams({ backend, kind, id, title: titleHint });
  return reqJson(`/api/catalog/detail?${qs.toString()}`);
}

export async function searchCatalog(
  backend: SearchSourceFilter,
  q: string,
  storefront?: string,
  signal?: AbortSignal
): Promise<CatalogSearchResult> {
  const qs = new URLSearchParams({ backend, q, ...(storefront ? { storefront } : {}) });
  return reqJson(`/api/catalog/search?${qs.toString()}`, signal ? { signal } : undefined);
}

export async function openInAppleMusic(opts: {
  url?: string;
  trackId?: string;
  title?: string;
  artist?: string;
  album?: string;
  durationSec?: number;
  storefront?: string;
  autoPlay?: boolean;
}): Promise<{
  ok: boolean;
  uri?: string;
  autoPlayed?: boolean;
  method?: string;
  reason?: string;
  detail?: string;
  error?: string;
}> {
  return reqJson('/api/apple-music/open', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(opts),
  });
}

export async function resolveTrackStream(
  backend: 'netease' | 'qq' | 'itunes',
  rawId: string,
  opts?:
    | string
    | {
        mediaMid?: string;
        title?: string;
        artist?: string;
        album?: string;
        durationSec?: number;
        allowFallback?: boolean;
      }
): Promise<ResolvedStreamInfo> {
  const normalized = typeof opts === 'string' ? { mediaMid: opts } : opts || {};
  const qs = new URLSearchParams({
    backend,
    id: rawId,
    ...(normalized.mediaMid ? { mediaMid: normalized.mediaMid } : {}),
    ...(normalized.title ? { title: normalized.title } : {}),
    ...(normalized.artist ? { artist: normalized.artist } : {}),
    ...(normalized.album ? { album: normalized.album } : {}),
    ...(normalized.durationSec ? { duration: String(Math.round(normalized.durationSec)) } : {}),
    ...(normalized.allowFallback === false ? { fallback: '0' } : {}),
  });
  return reqJson(`/api/stream/resolve?${qs.toString()}`);
}

export interface LibraryTrackItem {
  id: string;
  rawId: string;
  mediaMid?: string;
  qqSongId?: string;
  backend: 'netease' | 'qq' | 'itunes' | 'smtc' | 'local';
  title: string;
  artist: string;
  album: string;
  durationSec: number;
  artworkUrl: string;
  previewUrl?: string;
  traits?: string[];
  key?: string;
  addedAt?: number;
  playedAt?: number;
}

export interface LibraryStateResponse {
  ok: boolean;
  favorites: LibraryTrackItem[];
  recent: LibraryTrackItem[];
  neteaseLikedIds: string[];
}

export async function fetchLibraryState(): Promise<LibraryStateResponse> {
  try {
    return await reqJson<LibraryStateResponse>('/api/library/state');
  } catch {
    return { ok: false, favorites: [], recent: [], neteaseLikedIds: [] };
  }
}

export async function setFavoriteTrackApi(
  track: LibraryTrackItem,
  liked: boolean
): Promise<{
  ok: boolean;
  liked: boolean;
  cloudSynced?: boolean;
  cloudMessage?: string;
  favorites?: LibraryTrackItem[];
}> {
  return reqJson('/api/library/favorite', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ track, liked }),
  });
}

export async function recordRecentTrackApi(track: LibraryTrackItem): Promise<{
  ok: boolean;
  recent?: LibraryTrackItem[];
}> {
  try {
    return await reqJson('/api/library/recent', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ track }),
    });
  } catch {
    return { ok: false };
  }
}

export interface LibraryBackupBundle {
  version: number;
  app?: string;
  exportedAt: string;
  favorites: LibraryTrackItem[];
  recent: LibraryTrackItem[];
}

export async function exportLibraryBackup(): Promise<LibraryBackupBundle> {
  return reqJson<LibraryBackupBundle>('/api/library/export');
}

export async function importLibraryBackup(
  bundle: Partial<LibraryBackupBundle>,
  mode: 'merge' | 'replace' = 'merge'
): Promise<{
  ok: boolean;
  mode?: 'merge' | 'replace';
  addedFavorites?: number;
  addedRecent?: number;
  totalFavorites?: number;
  totalRecent?: number;
  favorites?: LibraryTrackItem[];
  recent?: LibraryTrackItem[];
  error?: string;
}> {
  return reqJson('/api/library/import', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ bundle, mode }),
  });
}
