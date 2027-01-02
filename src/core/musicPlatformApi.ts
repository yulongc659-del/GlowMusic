import type { LyricSourcePref } from './liveSync';

export type MusicBackend = 'smtc' | 'netease' | 'qq';
export type SyncPlatform = 'netease' | 'qq' | 'kugou';
export type SearchSourceFilter = 'all' | 'netease' | 'qq' | 'kugou' | 'itunes';
export type StorefrontCode = 'cn' | 'hk' | 'tw' | 'jp' | 'kr' | 'us' | 'gb' | 'sg';
export type NetEaseQuality = 'standard' | 'exhigh' | 'lossless' | 'hires';
export type QQQuality = 'm4a' | 'mp3_128' | 'mp3_320' | 'flac';
export type KugouQuality = 'mp3_128' | 'mp3_320' | 'flac';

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

export interface FavoriteSyncPrefs {
  netease: boolean;
  qq: boolean;
  kugou: boolean;
}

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
  kugouQuality?: KugouQuality;
  hasNeteaseCookie: boolean;
  hasQqCookie: boolean;
  hasKugouAuth?: boolean;
  favoriteSync?: FavoriteSyncPrefs;
  favoriteSyncNetease?: boolean;
  favoriteSyncQq?: boolean;
  favoriteSyncKugou?: boolean;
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
  kugouQuality: 'flac',
  hasNeteaseCookie: false,
  hasQqCookie: false,
  hasKugouAuth: false,
  favoriteSync: { netease: true, qq: true, kugou: true },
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

export interface KugouAccountInfo {
  loggedIn: boolean;
  userid: string;
  nickname: string;
  avatarUrl: string;
  isVip: boolean;
  vipLabel: string;
  message: string;
}

export interface AccountsState {
  netease: NetEaseAccountInfo;
  qq: QQAccountInfo;
  kugou?: KugouAccountInfo;
}

export interface CatalogCard {
  id: string;
  kind: string;
  backend: 'netease' | 'qq' | 'kugou' | 'itunes';
  title: string;
  subtitle: string;
  description?: string;
  badge?: string;
  artworkUrl: string;
  trackCount?: number;
  appleMusicUrl?: string;
  releaseDate?: string;
  releaseYear?: string;
  artistId?: string;
}

export interface CatalogTrack {
  id: string; // e.g. ne:12345 or qq:001abc or kugou:hash or am:999
  /** Unique queue slot identifier so duplicate songs in the queue step/remove/reorder independently */
  queueEntryId?: string;
  rawId: string;
  mediaMid?: string;
  qqSongId?: string;
  kugouFileId?: string;
  kugouHqHash?: string;
  kugouSqHash?: string;
  kugouAlbumId?: string;
  kugouAlbumAudioId?: string;
  backend: 'netease' | 'qq' | 'kugou' | 'itunes';
  title: string;
  artist: string;
  artistId?: string;
  album: string;
  albumId?: string;
  discNumber?: number;
  trackNumber?: number;
  durationSec: number;
  artworkUrl: string;
  previewUrl?: string;
  appleMusicUrl?: string;
  trackViewUrl?: string;
  traits?: string[];
}

export interface ArtistProfile {
  id: string;
  backend: string;
  name: string;
  artworkUrl: string;
  originPlace?: string | null;
  birthDate?: string | null;
  genre?: string | null;
  biography?: string | null;
  latestRelease?: CatalogCard | null;
  topSongs: CatalogTrack[];
  essentialAlbums: CatalogCard[];
  albums: CatalogCard[];
  singlesAndEPs: CatalogCard[];
}

export interface AlbumProfile {
  id: string;
  backend: string;
  title: string;
  artist: string;
  artistId?: string | null;
  artworkUrl: string;
  genre?: string | null;
  releaseYear?: string | null;
  releaseDate?: string | null;
  recordLabel?: string | null;
  copyright?: string | null;
  editorialNotes?: string | null;
  isLossless: boolean;
  isHiRes: boolean;
  trackCount: number;
  tracks: CatalogTrack[];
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
  backend: 'netease' | 'qq' | 'kugou';
  title: string;
  subtitle: string;
  description: string;
  artworkUrl: string;
  tracks: CatalogTrack[];
}

export interface PlatformLibrarySnapshot {
  provider: SyncPlatform;
  accountKey: string;
  generation: number;
  snapshotVersion: number;
  likedContainerId: string | null;
  likedDirId: number | null;
  likedListVer: number | null;
  likedTracks: CatalogTrack[];
  createdPlaylists: CatalogCard[];
  collectedPlaylists: CatalogCard[];
  likedSongKeys: string[];
  kugouFileIdByHash?: Record<string, string>;
  coverage: 'complete' | 'partial' | 'capped' | 'unknown' | 'unsupported';
  lastSyncedAt: number;
}

export interface PlatformSyncEntry {
  platform: SyncPlatform;
  loggedIn: boolean;
  accountKey: string;
  loading: boolean;
  error: string;
  snapshot: PlatformLibrarySnapshot | null;
}

export type PlatformLibrariesMap = Partial<Record<SyncPlatform, PlatformSyncEntry>>;

export interface CatalogSearchResult {
  backend: SearchSourceFilter;
  songs: CatalogTrack[];
  playlists: CatalogCard[];
  albums: CatalogCard[];
  artists: CatalogCard[];
  byPlatform?: {
    netease: CatalogSearchResult;
    qq: CatalogSearchResult;
    kugou?: CatalogSearchResult;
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
  resolvedBackend?: 'netease' | 'qq' | 'kugou';
  resolvedId?: string;
  matchedAlbum?: string;
  matchedDurationSec?: number;
  matchedQqSongId?: string;
  fallbackReason?: string;
  error?: string;
}

export interface KugouQrStartResponse {
  ok: boolean;
  key?: string;
  unikey?: string;
  mode?: string;
  qrUrl?: string;
  qrDataUrl?: string;
  message?: string;
  error?: string;
}

export interface KugouQrPollResponse {
  ok: boolean;
  code: number;
  message: string;
  loggedIn?: boolean;
  account?: KugouAccountInfo | null;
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

async function reqJsonStrict<T>(url: string, init?: RequestInit): Promise<T> {
  const res = await fetch(url, init);
  let data: unknown = null;
  try {
    data = await res.json();
  } catch {
    throw new Error(`接口返回了无效的 JSON 响应 (HTTP ${res.status})`);
  }
  const obj = data && typeof data === 'object' ? (data as Record<string, unknown>) : null;
  if (!res.ok || obj?.ok === false) {
    const msg =
      (typeof obj?.error === 'string' && obj.error.trim()) ||
      `请求失败 (HTTP ${res.status})`;
    throw new Error(msg);
  }
  if (!obj) {
    throw new Error(`接口返回了空响应 (HTTP ${res.status})`);
  }
  return data as T;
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
  const data = await reqJsonStrict<{ ok?: boolean; settings?: AppSettings; error?: string }>(
    '/api/settings',
    {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(patch),
    }
  );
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

export async function startKugouQr(): Promise<KugouQrStartResponse> {
  return reqJson<KugouQrStartResponse>('/api/account/kugou/qr/start', { method: 'POST' });
}

export async function pollKugouQr(key: string): Promise<KugouQrPollResponse> {
  return reqJson<KugouQrPollResponse>(`/api/account/kugou/qr/poll?key=${encodeURIComponent(key)}`);
}

export async function saveKugouCredentials(cookie: string): Promise<{
  ok: boolean;
  account?: KugouAccountInfo;
  settings?: AppSettings;
  error?: string;
}> {
  return reqJson('/api/account/kugou/cookie', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ cookie }),
  });
}

export async function logoutKugou(): Promise<{
  ok: boolean;
  account?: KugouAccountInfo;
  settings?: AppSettings;
}> {
  return reqJson('/api/account/kugou/logout', { method: 'POST' });
}

export async function fetchPlatformLibraries(): Promise<{
  ok: boolean;
  platforms: PlatformLibrariesMap;
  favoriteSync?: FavoriteSyncPrefs;
}> {
  try {
    return await reqJson('/api/library/platforms');
  } catch {
    return { ok: false, platforms: {}, favoriteSync: { netease: true, qq: true, kugou: true } };
  }
}

export async function refreshPlatformLibraries(opts?: {
  platform?: SyncPlatform;
  force?: boolean;
}): Promise<{
  ok: boolean;
  platforms: PlatformLibrariesMap;
  favoriteSync?: FavoriteSyncPrefs;
}> {
  try {
    return await reqJson('/api/library/platforms/refresh', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(opts || {}),
    });
  } catch {
    return { ok: false, platforms: {}, favoriteSync: { netease: true, qq: true, kugou: true } };
  }
}

export async function fetchCatalogHome(backend: 'netease' | 'qq'): Promise<{
  backend: 'netease' | 'qq';
  shelves: CatalogShelf[];
}> {
  const data = await reqJsonStrict<{ backend: 'netease' | 'qq'; shelves?: CatalogShelf[] }>(
    `/api/catalog/home?backend=${encodeURIComponent(backend)}`
  );
  if (!Array.isArray(data.shelves)) {
    throw new Error('主页目录响应缺少 shelves 数据');
  }
  return { backend: data.backend || backend, shelves: data.shelves };
}

export async function fetchUserPlaylists(backend: 'all' | 'netease' | 'qq' = 'all'): Promise<{
  netease: CatalogCard[];
  qq: CatalogCard[];
}> {
  const data = await reqJsonStrict<{ netease?: CatalogCard[]; qq?: CatalogCard[] }>(
    `/api/catalog/playlists?backend=${encodeURIComponent(backend)}`
  );
  return {
    netease: Array.isArray(data.netease) ? data.netease : [],
    qq: Array.isArray(data.qq) ? data.qq : [],
  };
}

export async function fetchCatalogDetail(
  backend: 'netease' | 'qq' | 'kugou',
  kind: string,
  id: string,
  titleHint = ''
): Promise<CatalogDetail> {
  const qs = new URLSearchParams({ backend, kind, id, title: titleHint });
  const data = await reqJsonStrict<CatalogDetail>(`/api/catalog/detail?${qs.toString()}`);
  if (!Array.isArray(data.tracks)) {
    throw new Error('歌单/榜单详情响应缺少曲目列表');
  }
  return data;
}

const artistProfileCache = new Map<string, { ts: number; data: ArtistProfile }>();
const albumProfileCache = new Map<string, { ts: number; data: AlbumProfile }>();
const artistProfileInFlight = new Map<string, Promise<ArtistProfile>>();
const albumProfileInFlight = new Map<string, Promise<AlbumProfile>>();
const PROFILE_CACHE_TTL_MS = 5 * 60 * 1000;
const PROFILE_CACHE_MAX_ENTRIES = 60;

function readLruCache<T>(cache: Map<string, { ts: number; data: T }>, key: string): T | null {
  const entry = cache.get(key);
  if (!entry) return null;
  if (Date.now() - entry.ts >= PROFILE_CACHE_TTL_MS) {
    cache.delete(key);
    return null;
  }
  // Touch entry to maintain LRU recency order
  cache.delete(key);
  cache.set(key, entry);
  return entry.data;
}

function writeLruCache<T>(cache: Map<string, { ts: number; data: T }>, key: string, data: T): void {
  const now = Date.now();
  for (const [k, v] of cache) {
    if (now - v.ts >= PROFILE_CACHE_TTL_MS) cache.delete(k);
  }
  cache.delete(key);
  cache.set(key, { ts: now, data });
  while (cache.size > PROFILE_CACHE_MAX_ENTRIES) {
    const oldestKey = cache.keys().next().value;
    if (oldestKey === undefined) break;
    cache.delete(oldestKey);
  }
}

export function clearProfileCaches(): void {
  artistProfileCache.clear();
  albumProfileCache.clear();
  artistProfileInFlight.clear();
  albumProfileInFlight.clear();
}

export async function fetchArtistProfile(
  opts: { backend: string; id?: string; name?: string; storefront?: string },
  force = false
): Promise<ArtistProfile> {
  const key = `${opts.backend}|${opts.id || ''}|${(opts.name || '').toLowerCase()}|${opts.storefront || ''}`;
  if (!force) {
    const cached = readLruCache(artistProfileCache, key);
    if (cached) return cached;
    const inflight = artistProfileInFlight.get(key);
    if (inflight) return inflight;
  }
  const qs = new URLSearchParams({
    backend: opts.backend || 'netease',
    ...(opts.id ? { id: opts.id } : {}),
    ...(opts.name ? { name: opts.name } : {}),
    ...(opts.storefront ? { storefront: opts.storefront } : {}),
  });
  const req = reqJsonStrict<ArtistProfile>(`/api/catalog/artist?${qs.toString()}`)
    .then((raw) => {
      if (!raw || typeof raw.name !== 'string' || !Array.isArray(raw.topSongs)) {
        throw new Error('艺人主页返回数据不完整');
      }
      const normalized: ArtistProfile = {
        ...raw,
        topSongs: Array.isArray(raw.topSongs) ? raw.topSongs : [],
        essentialAlbums: Array.isArray(raw.essentialAlbums) ? raw.essentialAlbums : [],
        albums: Array.isArray(raw.albums) ? raw.albums : [],
        singlesAndEPs: Array.isArray(raw.singlesAndEPs) ? raw.singlesAndEPs : [],
      };
      writeLruCache(artistProfileCache, key, normalized);
      return normalized;
    })
    .finally(() => {
      if (artistProfileInFlight.get(key) === req) {
        artistProfileInFlight.delete(key);
      }
    });
  artistProfileInFlight.set(key, req);
  return req;
}

export async function fetchAlbumProfile(
  opts: { backend: string; id?: string; title?: string; artist?: string; storefront?: string },
  force = false
): Promise<AlbumProfile> {
  const key = `${opts.backend}|${opts.id || ''}|${(opts.title || '').toLowerCase()}|${(opts.artist || '').toLowerCase()}|${opts.storefront || ''}`;
  if (!force) {
    const cached = readLruCache(albumProfileCache, key);
    if (cached) return cached;
    const inflight = albumProfileInFlight.get(key);
    if (inflight) return inflight;
  }
  const qs = new URLSearchParams({
    backend: opts.backend || 'netease',
    ...(opts.id ? { id: opts.id } : {}),
    ...(opts.title ? { title: opts.title } : {}),
    ...(opts.artist ? { artist: opts.artist } : {}),
    ...(opts.storefront ? { storefront: opts.storefront } : {}),
  });
  const req = reqJsonStrict<AlbumProfile>(`/api/catalog/album?${qs.toString()}`)
    .then((raw) => {
      if (!raw || typeof raw.title !== 'string' || !Array.isArray(raw.tracks)) {
        throw new Error('专辑详情返回数据不完整');
      }
      writeLruCache(albumProfileCache, key, raw);
      return raw;
    })
    .finally(() => {
      if (albumProfileInFlight.get(key) === req) {
        albumProfileInFlight.delete(key);
      }
    });
  albumProfileInFlight.set(key, req);
  return req;
}

export async function searchCatalog(
  backend: SearchSourceFilter,
  q: string,
  storefront?: string,
  signal?: AbortSignal
): Promise<CatalogSearchResult> {
  const qs = new URLSearchParams({ backend, q, ...(storefront ? { storefront } : {}) });
  const data = await reqJsonStrict<CatalogSearchResult>(
    `/api/catalog/search?${qs.toString()}`,
    signal ? { signal } : undefined
  );
  return {
    ...data,
    songs: Array.isArray(data.songs) ? data.songs : [],
    playlists: Array.isArray(data.playlists) ? data.playlists : [],
    albums: Array.isArray(data.albums) ? data.albums : [],
    artists: Array.isArray(data.artists) ? data.artists : [],
  };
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

const inFlightStreamResolveMap = new Map<string, Promise<ResolvedStreamInfo>>();

export async function resolveTrackStream(
  backend: 'netease' | 'qq' | 'kugou' | 'itunes',
  rawId: string,
  opts?:
    | string
    | {
        mediaMid?: string;
        hqHash?: string;
        sqHash?: string;
        albumId?: string;
        albumAudioId?: string;
        title?: string;
        artist?: string;
        album?: string;
        durationSec?: number;
        allowFallback?: boolean;
        excludeBackends?: string[];
      }
): Promise<ResolvedStreamInfo> {
  const normalized = typeof opts === 'string' ? { mediaMid: opts } : opts || {};
  const excludeList = Array.isArray(normalized.excludeBackends)
    ? normalized.excludeBackends.map((b) => String(b || '').trim().toLowerCase()).filter(Boolean)
    : [];
  const qs = new URLSearchParams({
    backend,
    id: rawId,
    ...(normalized.mediaMid ? { mediaMid: normalized.mediaMid } : {}),
    ...(normalized.hqHash ? { hqHash: normalized.hqHash } : {}),
    ...(normalized.sqHash ? { sqHash: normalized.sqHash } : {}),
    ...(normalized.albumId ? { albumId: normalized.albumId } : {}),
    ...(normalized.albumAudioId ? { albumAudioId: normalized.albumAudioId } : {}),
    ...(normalized.title ? { title: normalized.title } : {}),
    ...(normalized.artist ? { artist: normalized.artist } : {}),
    ...(normalized.album ? { album: normalized.album } : {}),
    ...(normalized.durationSec ? { duration: String(Math.round(normalized.durationSec)) } : {}),
    ...(normalized.allowFallback === false ? { fallback: '0' } : {}),
    ...(excludeList.length ? { excludeBackends: excludeList.join(',') } : {}),
  });
  const key = qs.toString();
  const existing = inFlightStreamResolveMap.get(key);
  if (existing) return existing;
  let req!: Promise<ResolvedStreamInfo>;
  req = (async (): Promise<ResolvedStreamInfo> => {
    try {
      return await reqJson<ResolvedStreamInfo>(`/api/stream/resolve?${key}`);
    } finally {
      if (inFlightStreamResolveMap.get(key) === req) {
        inFlightStreamResolveMap.delete(key);
      }
    }
  })();
  inFlightStreamResolveMap.set(key, req);
  return req;
}

export interface LibraryTrackItem {
  id: string;
  rawId: string;
  mediaMid?: string;
  qqSongId?: string;
  kugouFileId?: string;
  kugouHqHash?: string;
  kugouSqHash?: string;
  kugouAlbumId?: string;
  kugouAlbumAudioId?: string;
  backend: 'netease' | 'qq' | 'kugou' | 'itunes' | 'smtc' | 'local';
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
  starredKeys?: string[];
  neteaseLikedIds: string[];
}

export async function fetchLibraryState(): Promise<LibraryStateResponse> {
  try {
    return await reqJson<LibraryStateResponse>('/api/library/state');
  } catch {
    return { ok: false, favorites: [], recent: [], starredKeys: [], neteaseLikedIds: [] };
  }
}

/** 仅操作本机资料库归属（+ / ✓），不改写远端平台红心 */
export async function setLocalLibraryMembershipApi(
  track: LibraryTrackItem,
  inLibrary: boolean
): Promise<{
  ok: boolean;
  inLibrary: boolean;
  favorites?: LibraryTrackItem[];
  starredKeys?: string[];
}> {
  return reqJson('/api/library/membership', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ track, inLibrary }),
  });
}

/** 仅操作星标喜欢（★）并按来源平台同步远端红心，不强行增删本机资料库 */
export async function setStarredTrackApi(
  track: LibraryTrackItem,
  liked: boolean
): Promise<{
  ok: boolean;
  liked: boolean;
  cloudSynced?: boolean;
  cloudMessage?: string;
  starredKeys?: string[];
  platforms?: PlatformLibrariesMap;
}> {
  return reqJson('/api/library/star', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ track, liked }),
  });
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
  starredKeys?: string[];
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
