import React, { useEffect, useMemo, useRef, useState } from 'react';
import {
  ArrowLeft,
  Check,
  ChevronLeft,
  ChevronRight,
  Clock,
  Disc3,
  ExternalLink,
  Headphones,
  Heart,
  History,
  ListMusic,
  ListPlus,
  Loader2,
  Music2,
  Play,
  Plus,
  Radio,
  RefreshCw,
  Search,
  Settings,
  Sparkles,
  Star,
  Upload,
  X,
} from 'lucide-react';
import type { LiveSyncStatus } from '../core/liveSync';
import type { LyricTrack } from '../core/lyrics/types';
import {
  getArtworkProxyUrl,
  type AccountsState,
  type CatalogCard,
  type CatalogDetail,
  type CatalogSearchResult,
  type CatalogShelf,
  type CatalogTrack,
  type LibraryTrackItem,
  type MusicBackend,
  type PlatformLibrariesMap,
  type SearchSourceFilter,
  type SyncPlatform,
} from '../core/musicPlatformApi';

export type ShellTab =
  | 'search'
  | 'home'
  | 'tuning'
  | 'recently-added'
  | 'recently-played'
  | 'favorites'
  | 'platform-netease'
  | 'platform-qq'
  | 'platform-kugou'
  | 'artist'
  | 'album'
  | 'detail'
  | 'settings'
  | 'discover'
  | 'library';

const SEARCH_HISTORY_KEY = 'glow_search_history_v1';

interface OfficialChartPreset {
  id: string;
  kind: string;
  backend: 'netease' | 'qq' | 'kugou';
  title: string;
  kicker: string;
  gradient: [string, string];
}

const OFFICIAL_CHARTS: OfficialChartPreset[] = [
  { id: '19723756', kind: 'ne-playlist', backend: 'netease', title: '飙升榜', kicker: '网易云', gradient: ['#d4a100', '#9f7500'] },
  { id: '62', kind: 'qq-toplist', backend: 'qq', title: '巅峰飙升榜', kicker: 'QQ 音乐', gradient: ['#df3a7c', '#9c174d'] },
  { id: '8888', kind: 'kg-toplist', backend: 'kugou', title: '酷狗 TOP500', kicker: '酷狗榜', gradient: ['#0ea564', '#086c40'] },
  { id: '3779629', kind: 'ne-playlist', backend: 'netease', title: '新歌榜', kicker: '网易云', gradient: ['#b93632', '#781f1c'] },
  { id: '26', kind: 'qq-toplist', backend: 'qq', title: '巅峰热歌榜', kicker: 'QQ 音乐', gradient: ['#3d73dd', '#1e4299'] },
  { id: '6666', kind: 'kg-toplist', backend: 'kugou', title: '酷狗 飙升榜', kicker: '酷狗榜', gradient: ['#d97719', '#994c09'] },
  { id: '2884035', kind: 'ne-playlist', backend: 'netease', title: '原创榜', kicker: '网易云', gradient: ['#dc5430', '#992d14'] },
  { id: '4', kind: 'qq-toplist', backend: 'qq', title: '流行指数榜', kicker: 'QQ 音乐', gradient: ['#7c58cc', '#4b2d92'] },
];

function loadSearchHistory(): string[] {
  try {
    const raw = window.localStorage.getItem(SEARCH_HISTORY_KEY);
    if (!raw) return [];
    const arr = JSON.parse(raw);
    return Array.isArray(arr) ? arr.map(String).filter(Boolean).slice(0, 12) : [];
  } catch {
    return [];
  }
}

function saveSearchHistory(items: string[]): void {
  try {
    window.localStorage.setItem(SEARCH_HISTORY_KEY, JSON.stringify(items.slice(0, 12)));
  } catch {}
}

interface CatalogBrowserProps {
  tab: ShellTab;
  activeBackend: MusicBackend;
  browsePlatform: 'netease' | 'qq';
  accounts: AccountsState;
  liveStatus: LiveSyncStatus;
  liveTrack: LyricTrack | null;
  currentTrackId: string;
  isPlaying: boolean;
  shelves: CatalogShelf[];
  loadingHome: boolean;
  homeError: string;
  userPlaylists: { netease: CatalogCard[]; qq: CatalogCard[] };
  platformLibraries?: PlatformLibrariesMap;
  refreshingPlatforms?: boolean;
  onRefreshPlatformLibraries?: (platform?: SyncPlatform, force?: boolean) => Promise<void>;
  localTracks: LyricTrack[];
  favorites: LibraryTrackItem[];
  starredKeys?: string[];
  recentTracks: LibraryTrackItem[];
  detail: CatalogDetail | null;
  loadingDetail: boolean;
  detailError: string;
  searchQuery: string;
  searchFilter: SearchSourceFilter;
  searchResult: CatalogSearchResult | null;
  searching: boolean;
  playbackHint: string;
  isTrackFavorited: (track: { id?: string; title?: string; artist?: string; backend?: string }) => boolean;
  isTrackInLocalLibrary?: (track: { id?: string; title?: string; artist?: string; backend?: string }) => boolean;
  onSelectBackend: (b: MusicBackend) => void;
  onSwitchBrowsePlatform: (p: 'netease' | 'qq') => void;
  onSearchSubmit: (q: string) => void;
  onChangeSearchFilter: (filter: SearchSourceFilter) => void;
  onOpenInAppleMusic: (target: {
    appleMusicUrl?: string;
    trackId?: string;
    title: string;
    artist?: string;
    album?: string;
    durationSec?: number;
  }) => void;
  onRefreshHome: () => void;
  onOpenCard: (card: CatalogCard) => void;
  onBackFromDetail: () => void;
  onOpenArtist?: (target: { backend: string; id: string; name: string; artworkUrl?: string }) => void;
  onOpenAlbum?: (target: {
    backend: string;
    id: string;
    title: string;
    artist: string;
    artworkUrl?: string;
  }) => void;
  onPlayCatalogTrack: (
    track: CatalogTrack,
    queue?: CatalogTrack[],
    opts?: { forceCrossSource?: boolean }
  ) => void;
  onPlayNext: (track: CatalogTrack) => void;
  onToggleFavoriteItem: (item: LibraryTrackItem) => void;
  onToggleLocalLibraryItem?: (item: LibraryTrackItem) => void;
  onPlayLibraryItem: (item: LibraryTrackItem, list?: LibraryTrackItem[]) => void;
  onSelectLocalTrack: (trackId: string) => void;
  onOpenLyricsView: () => void;
  onToggleLiveSync: () => void;
  onOpenSettings: () => void;
  onOpenSearchTab?: () => void;
  onDropFiles: (files: FileList) => void;
}

function fmtDur(sec: number): string {
  const s = Math.max(0, Math.floor(sec || 0));
  if (!s) return '--:--';
  const m = Math.floor(s / 60);
  const r = s % 60;
  return `${m}:${String(r).padStart(2, '0')}`;
}

const HorizontalShelfRow: React.FC<{
  className: string;
  children: React.ReactNode;
}> = ({ className, children }) => {
  const rowRef = useRef<HTMLDivElement | null>(null);
  const scrollShelf = (dir: -1 | 1) => {
    const el = rowRef.current;
    if (!el) return;
    const step = Math.max(240, Math.round(el.clientWidth * 0.78));
    if (typeof el.scrollBy === 'function') {
      el.scrollBy({ left: dir * step, behavior: 'smooth' });
    } else {
      el.scrollLeft += dir * step;
    }
  };
  return (
    <div className="pl-shelf-scroll-wrap">
      <button
        type="button"
        className="pl-shelf-nav-btn is-left"
        onClick={() => scrollShelf(-1)}
        aria-label="向左滚动货架"
        title="向左浏览"
      >
        <ChevronLeft size={16} strokeWidth={2.4} />
      </button>
      <div ref={rowRef} className={className}>
        {children}
      </div>
      <button
        type="button"
        className="pl-shelf-nav-btn is-right"
        onClick={() => scrollShelf(1)}
        aria-label="向右滚动货架"
        title="向右浏览"
      >
        <ChevronRight size={16} strokeWidth={2.4} />
      </button>
    </div>
  );
};

const TraitBadge: React.FC<{ trait: string }> = ({ trait }) => {
  const map: Record<string, { text: string; cls: string }> = {
    'hi-res': { text: 'Hi-Res', cls: 'hi-res' },
    lossless: { text: '无损', cls: 'lossless' },
    vip: { text: 'VIP', cls: 'vip' },
    preview: { text: '试听', cls: 'preview' },
  };
  const info = map[trait];
  if (!info) return null;
  return <span className={`pl-trait-badge ${info.cls}`}>{info.text}</span>;
};

function normalizeStarMatchKey(title?: string, artist?: string): string {
  const t = String(title || '').trim().toLowerCase().replace(/\s+/g, ' ');
  const a = String(artist || '').trim().toLowerCase().replace(/\s+/g, ' ');
  return t ? `meta:${t}|${a}` : '';
}

function canonicalAggKey(item: {
  id?: string;
  rawId?: string;
  backend?: string;
  title?: string;
  artist?: string;
}): string {
  const b = String(item.backend || '').trim().toLowerCase();
  const raw = String(item.rawId || item.id || '')
    .trim()
    .replace(/^(?:ne|netease|qq|kugou|kg|itunes|smtc):/i, '');
  if (raw) return b ? `${b}:${raw}` : raw;
  return normalizeStarMatchKey(item.title, item.artist);
}

/**
 * 聚合「喜爱歌曲 ★」数据源：
 * - 本机星标（starredKeys 匹配的本机/最近播放曲目）
 * - 已登录的网易云 / QQ / 酷狗平台我喜欢曲目
 * 与「最近添加」（仅本地 + 资料库）明确区隔，并按规范键去重。
 */
export function buildStarredFavoritesList({
  favorites,
  recentTracks,
  starredKeys,
  platformLibraries,
}: {
  favorites: LibraryTrackItem[];
  recentTracks: LibraryTrackItem[];
  starredKeys: string[];
  platformLibraries?: PlatformLibrariesMap;
}): {
  all: LibraryTrackItem[];
  bySource: Record<'local' | 'netease' | 'qq' | 'kugou', LibraryTrackItem[]>;
} {
  const starSet = new Set(starredKeys.map((k) => String(k || '').trim()).filter(Boolean));
  const matchesLocalStar = (item: LibraryTrackItem): boolean => {
    if (starSet.size === 0) return false;
    const b = String(item.backend || '').trim().toLowerCase();
    const id = String(item.id || '').trim();
    const rawId = String(item.rawId || '').trim();
    const meta = normalizeStarMatchKey(item.title, item.artist);
    const metaWithBackend = b && meta ? `meta:${b}:${meta.slice(5)}` : '';
    const candidates = [
      item.key,
      id,
      rawId,
      b && id ? `${b}:${id}` : '',
      b && rawId ? `${b}:${rawId}` : '',
      meta,
      metaWithBackend,
    ].filter(Boolean) as string[];
    return candidates.some((c) => starSet.has(c));
  };

  const localList: LibraryTrackItem[] = [];
  const localSeen = new Set<string>();
  for (const item of [...favorites, ...recentTracks]) {
    if (!matchesLocalStar(item)) continue;
    const ck = canonicalAggKey(item);
    if (!ck || localSeen.has(ck)) continue;
    localSeen.add(ck);
    localList.push(item);
  }

  const mapPlatformTracks = (platform: SyncPlatform): LibraryTrackItem[] => {
    const rawList = platformLibraries?.[platform]?.snapshot?.likedTracks || [];
    const out: LibraryTrackItem[] = [];
    const seen = new Set<string>();
    for (const tr of rawList) {
      const item: LibraryTrackItem = {
        key: `${platform}:${tr.rawId || tr.id}`,
        id: tr.id,
        rawId: tr.rawId || tr.id,
        mediaMid: tr.mediaMid,
        qqSongId: tr.qqSongId,
        kugouHqHash: tr.kugouHqHash,
        kugouSqHash: tr.kugouSqHash,
        kugouAlbumId: tr.kugouAlbumId,
        kugouAlbumAudioId: tr.kugouAlbumAudioId,
        backend: platform,
        title: tr.title,
        artist: tr.artist,
        album: tr.album || '',
        durationSec: tr.durationSec || 0,
        artworkUrl: tr.artworkUrl || '',
      };
      const ck = canonicalAggKey(item);
      if (!ck || seen.has(ck)) continue;
      seen.add(ck);
      out.push(item);
    }
    return out;
  };

  const neteaseList = mapPlatformTracks('netease');
  const qqList = mapPlatformTracks('qq');
  const kugouList = mapPlatformTracks('kugou');

  const all: LibraryTrackItem[] = [];
  const allSeen = new Set<string>();
  for (const item of [...localList, ...neteaseList, ...qqList, ...kugouList]) {
    const ck = canonicalAggKey(item);
    if (!ck || allSeen.has(ck)) continue;
    allSeen.add(ck);
    all.push(item);
  }

  return {
    all,
    bySource: {
      local: localList,
      netease: neteaseList,
      qq: qqList,
      kugou: kugouList,
    },
  };
}

export const CatalogBrowser: React.FC<CatalogBrowserProps> = React.memo(
  ({
    tab,
    browsePlatform,
    accounts,
    liveStatus,
    liveTrack,
    currentTrackId,
    isPlaying,
    shelves,
    loadingHome,
    homeError,
    userPlaylists,
    platformLibraries,
    refreshingPlatforms = false,
    onRefreshPlatformLibraries,
    localTracks,
    favorites,
    starredKeys = [],
    recentTracks,
    detail,
    loadingDetail,
    detailError,
    searchQuery,
    searchFilter,
    searchResult,
    searching,
    playbackHint,
    isTrackFavorited,
    isTrackInLocalLibrary,
    onSwitchBrowsePlatform,
    onSearchSubmit,
    onChangeSearchFilter,
    onOpenInAppleMusic,
    onRefreshHome,
    onOpenCard,
    onBackFromDetail,
    onOpenArtist,
    onOpenAlbum,
    onPlayCatalogTrack,
    onPlayNext,
    onToggleFavoriteItem,
    onToggleLocalLibraryItem,
    onPlayLibraryItem,
    onSelectLocalTrack,
    onOpenLyricsView,
    onOpenSettings,
    onOpenSearchTab,
    onDropFiles,
  }) => {
    const fileInputRef = React.useRef<HTMLInputElement | null>(null);
    const [activeSyncPlatform, setActiveSyncPlatform] = useState<SyncPlatform>('netease');
    const [expandedSyncList, setExpandedSyncList] = useState<boolean>(false);
    const [showAllSearchSongs, setShowAllSearchSongs] = React.useState(false);
    const [searchInput, setSearchInput] = useState(searchQuery);
    const [searchHistory, setSearchHistory] = useState<string[]>(() => loadSearchHistory());
    const [browseFilter, setBrowseFilter] = useState<'all' | 'netease' | 'qq' | 'kugou'>('all');
    const [favSourceFilter, setFavSourceFilter] = useState<'all' | 'local' | 'netease' | 'qq' | 'kugou'>('all');

    const aggregatedFavorites = useMemo(
      () =>
        buildStarredFavoritesList({
          favorites,
          recentTracks,
          starredKeys,
          platformLibraries,
        }),
      [favorites, recentTracks, starredKeys, platformLibraries]
    );

    useEffect(() => {
      setSearchInput(searchQuery);
    }, [searchQuery]);

    React.useEffect(() => {
      setShowAllSearchSongs(false);
    }, [searchQuery, searchFilter]);

    const triggerSearchWithHistory = (raw: string) => {
      const q = raw.trim();
      setSearchInput(q);
      if (q) {
        setSearchHistory((prev) => {
          const next = [q, ...prev.filter((item) => item !== q)].slice(0, 12);
          saveSearchHistory(next);
          return next;
        });
      }
      onSearchSubmit(q);
    };

    const removeSearchHistoryItem = (item: string) => {
      setSearchHistory((prev) => {
        const next = prev.filter((x) => x !== item);
        saveSearchHistory(next);
        return next;
      });
    };

    const clearSearchHistory = () => {
      setSearchHistory([]);
      saveSearchHistory([]);
    };

    const renderTopSearchCapsule = (placeholder = '艺人、歌曲、歌单以及更多内容', expanded = false) => (
      <form
        className={`pl-top-search-pill ${expanded ? 'is-expanded' : ''}`}
        onSubmit={(e) => {
          e.preventDefault();
          triggerSearchWithHistory(searchInput);
        }}
      >
        <Search size={16} className="pl-top-search-icon" />
        <input
          type="text"
          value={searchInput}
          onChange={(e) => {
            const val = e.target.value;
            setSearchInput(val);
            if (!val.trim() && tab === 'search') {
              onSearchSubmit('');
            }
          }}
          onFocus={() => {
            if (tab !== 'search' && onOpenSearchTab && !searchInput) {
              // Keep inline typing smooth without forcing jump until submit
            }
          }}
          placeholder={placeholder}
          aria-label="搜索歌曲、艺人、歌单"
        />
        {searchInput && (
          <button
            type="button"
            className="pl-top-search-clear"
            onClick={() => {
              setSearchInput('');
              onSearchSubmit('');
            }}
            aria-label="清除搜索词"
          >
            <X size={13} />
          </button>
        )}
      </form>
    );

    const renderSettingsGearBtn = () => (
      <button
        type="button"
        className="pl-gear-circle-btn"
        onClick={onOpenSettings}
        title="账号与播放器设置"
        aria-label="播放器设置"
      >
        <Settings size={18} />
      </button>
    );

    const renderTrackRow = (
      tr: CatalogTrack,
      idx: number,
      queue: CatalogTrack[],
      opts: { showSourceBadge?: boolean; layout?: 'table' | 'compact' } = {}
    ) => {
      const { showSourceBadge = false, layout = 'compact' } = opts;
      const active = currentTrackId === tr.id;
      const fav = isTrackFavorited(tr);
      const inLocalLib = isTrackInLocalLibrary ? isTrackInLocalLibrary(tr) : false;
      const toLibraryItem = (): LibraryTrackItem => ({
        id: tr.id,
        rawId: tr.rawId,
        mediaMid: tr.mediaMid,
        qqSongId: tr.qqSongId,
        kugouFileId: tr.kugouFileId,
        kugouHqHash: tr.kugouHqHash,
        kugouSqHash: tr.kugouSqHash,
        kugouAlbumId: tr.kugouAlbumId,
        kugouAlbumAudioId: tr.kugouAlbumAudioId,
        backend: tr.backend,
        title: tr.title,
        artist: tr.artist,
        album: tr.album,
        durationSec: tr.durationSec,
        artworkUrl: tr.artworkUrl,
        previewUrl: tr.previewUrl,
        traits: tr.traits,
      });
      const art = getArtworkProxyUrl(tr.artworkUrl);
      const srcTag =
        tr.backend === 'qq'
          ? { text: 'QQ 音乐', cls: 'src-qq' }
          : tr.backend === 'kugou'
            ? { text: '酷狗', cls: 'src-kg' }
            : tr.backend === 'itunes'
              ? { text: 'Apple Music', cls: 'src-am' }
              : { text: '网易云', cls: 'src-ne' };

      const primaryTrait = (tr.traits || []).find((t) => t === 'hi-res' || t === 'lossless') || tr.traits?.[0];
      const hasVip = (tr.traits || []).includes('vip');

      return (
        <div
          key={`${tr.id}-${idx}`}
          className={`pl-track-row ${layout === 'table' ? 'is-table' : 'is-compact'} ${active ? 'active' : ''}`}
          onClick={() => onPlayCatalogTrack(tr, queue)}
        >
          <span className="pl-track-idx">{active && isPlaying ? '▶' : idx + 1}</span>
          <div className="pl-track-thumb-wrap">
            {art ? (
              <img className="pl-track-thumb" src={art} alt={tr.title} loading="lazy" />
            ) : (
              <div className="pl-track-thumb placeholder">
                <Music2 size={16} />
              </div>
            )}
            <div className="pl-track-play-mask">
              <Play size={14} fill="currentColor" />
            </div>
          </div>
          <div className="pl-track-main">
            <div className="pl-track-title-line">
              <button
                type="button"
                className="pl-track-play-btn"
                onClick={(e) => {
                  e.stopPropagation();
                  onPlayCatalogTrack(tr, queue);
                }}
                aria-label={`播放 ${tr.title}${tr.artist ? ` - ${tr.artist}` : ''}`}
                title={tr.title}
              >
                <span className="pl-track-name">{tr.title}</span>
              </button>
            </div>
            <div className="pl-track-sub" title={`${tr.artist}${tr.album ? ` · ${tr.album}` : ''}`}>
              {layout === 'compact' && showSourceBadge && (
                <span className={`pl-trait-badge ${srcTag.cls}`}>{srcTag.text}</span>
              )}
              {layout === 'compact' && primaryTrait && <TraitBadge trait={primaryTrait} />}
              <span className="pl-track-sub-text">
                {onOpenArtist && tr.artist ? (
                  <button
                    type="button"
                    className="pl-inline-link"
                    onClick={(e) => {
                      e.stopPropagation();
                      const primary = tr.artistId
                        ? tr.artist
                        : tr.artist.split(/\s*[\/、]\s*/)[0]?.trim() || tr.artist;
                      onOpenArtist({
                        backend: tr.backend,
                        id: tr.artistId || '',
                        name: primary,
                      });
                    }}
                    title={`前往艺人：${tr.artist}`}
                  >
                    {tr.artist}
                  </button>
                ) : (
                  tr.artist
                )}
                {layout === 'compact' && tr.album && (
                  <>
                    {' · '}
                    {onOpenAlbum ? (
                      <button
                        type="button"
                        className="pl-inline-link"
                        onClick={(e) => {
                          e.stopPropagation();
                          onOpenAlbum({
                            backend: tr.backend,
                            id: tr.albumId || '',
                            title: tr.album,
                            artist: tr.artist,
                            artworkUrl: tr.artworkUrl,
                          });
                        }}
                        title={`前往专辑：${tr.album}`}
                      >
                        {tr.album}
                      </button>
                    ) : (
                      tr.album
                    )}
                  </>
                )}
              </span>
            </div>
          </div>

          {layout === 'table' && (
            <div className="pl-track-album" title={tr.album || ''}>
              {tr.album && onOpenAlbum ? (
                <button
                  type="button"
                  className="pl-inline-link"
                  onClick={(e) => {
                    e.stopPropagation();
                    onOpenAlbum({
                      backend: tr.backend,
                      id: tr.albumId || '',
                      title: tr.album,
                      artist: tr.artist,
                      artworkUrl: tr.artworkUrl,
                    });
                  }}
                  title={`前往专辑：${tr.album}`}
                >
                  {tr.album}
                </button>
              ) : (
                tr.album || '—'
              )}
            </div>
          )}

          {layout === 'table' && (
            <div className="pl-track-badges-col">
              {showSourceBadge && (
                <span className={`pl-trait-badge ${srcTag.cls}`}>{srcTag.text}</span>
              )}
              {primaryTrait && <TraitBadge trait={primaryTrait} />}
              {hasVip && primaryTrait !== 'vip' && <TraitBadge trait="vip" />}
            </div>
          )}

          <div className="pl-track-actions" onClick={(e) => e.stopPropagation()}>
            {tr.backend === 'itunes' ? (
              <button
                type="button"
                className="pl-row-btn"
                onClick={() => onPlayCatalogTrack(tr, queue, { forceCrossSource: true })}
                title="跨源匹配网易云/QQ 在本播放器内直接播"
                aria-label="跨源直接播放"
              >
                <Radio size={13} strokeWidth={2} />
              </button>
            ) : (
              <button
                type="button"
                className="pl-row-btn"
                onClick={() =>
                  onOpenInAppleMusic({
                    appleMusicUrl: tr.appleMusicUrl,
                    trackId: tr.backend === 'itunes' ? tr.rawId : undefined,
                    title: tr.title,
                    artist: tr.artist,
                    album: tr.album,
                    durationSec: tr.durationSec,
                  })
                }
                title="在 Apple Music 客户端中无损点播"
                aria-label="在 Apple Music 客户端中点播"
              >
                <ExternalLink size={13} strokeWidth={2} />
              </button>
            )}
            {onToggleLocalLibraryItem && (
              <button
                type="button"
                className={`pl-row-btn ${inLocalLib ? 'in-library' : ''}`}
                onClick={() => onToggleLocalLibraryItem(toLibraryItem())}
                title={inLocalLib ? '已在本地资料库（点击移出，不影响平台红心）' : '添加到本地资料库（只影响本机）'}
                aria-label={inLocalLib ? '从本地资料库移除' : '添加到本地资料库'}
              >
                {inLocalLib ? <Check size={14} strokeWidth={2.4} /> : <Plus size={14} strokeWidth={2.2} />}
              </button>
            )}
            <button
              type="button"
              className={`pl-row-btn ${fav ? 'favorited' : ''}`}
              onClick={() => onToggleFavoriteItem(toLibraryItem())}
              title={fav ? '已星标喜欢（点击取消，独立于本地资料库）' : '星标喜欢 / 同步平台红心'}
              aria-label={fav ? '取消星标喜欢' : '星标喜欢'}
            >
              <Star size={14} fill={fav ? 'currentColor' : 'none'} strokeWidth={2} />
            </button>
            <button
              type="button"
              className="pl-row-btn"
              onClick={() => onPlayNext(tr)}
              title="下一首播放"
              aria-label="下一首播放"
            >
              <ListPlus size={14} strokeWidth={2} />
            </button>
          </div>
          <span className="pl-track-dur">{fmtDur(tr.durationSec)}</span>
        </div>
      );
    };

    const renderLibraryRow = (item: LibraryTrackItem, idx: number, list: LibraryTrackItem[]) => {
      const active = currentTrackId === item.id;
      const fav = isTrackFavorited(item);
      const inLocalLib = isTrackInLocalLibrary ? isTrackInLocalLibrary(item) : true;
      const art = getArtworkProxyUrl(item.artworkUrl);
      const sourceLabel =
        item.backend === 'netease'
          ? '网易云'
          : item.backend === 'qq'
            ? 'QQ音乐'
            : item.backend === 'kugou'
              ? '酷狗'
              : item.backend === 'smtc'
                ? 'Apple Music'
                : '本地';
      return (
        <div
          key={`${item.id}-${idx}`}
          className={`pl-track-row ${active ? 'active' : ''}`}
          onClick={() => onPlayLibraryItem(item, list)}
        >
          <span className="pl-track-idx">{active && isPlaying ? '▶' : idx + 1}</span>
          <div className="pl-track-thumb-wrap">
            {art ? (
              <img className="pl-track-thumb" src={art} alt={item.title} loading="lazy" />
            ) : (
              <div className="pl-track-thumb placeholder">
                <Music2 size={16} />
              </div>
            )}
            <div className="pl-track-play-mask">
              <Play size={14} fill="currentColor" />
            </div>
          </div>
          <div className="pl-track-main">
            <div className="pl-track-title-line">
              <button
                type="button"
                className="pl-track-play-btn"
                onClick={(e) => {
                  e.stopPropagation();
                  onPlayLibraryItem(item, list);
                }}
                aria-label={`播放 ${item.title}${item.artist ? ` - ${item.artist}` : ''}`}
                title={item.title}
              >
                <span className="pl-track-name">{item.title}</span>
              </button>
            </div>
            <div className="pl-track-sub">
              <span className="pl-trait-badge source">{sourceLabel}</span>
              <span className="pl-track-sub-text">
                {item.artist}
                {item.album ? ` · ${item.album}` : ''}
              </span>
            </div>
          </div>
          <div className="pl-track-actions" onClick={(e) => e.stopPropagation()}>
            {onToggleLocalLibraryItem && (
              <button
                type="button"
                className={`pl-row-btn ${inLocalLib ? 'in-library' : ''}`}
                onClick={() => onToggleLocalLibraryItem(item)}
                title={inLocalLib ? '已在本地资料库（点击移出，不影响平台红心）' : '添加到本地资料库'}
              >
                {inLocalLib ? <Check size={14} strokeWidth={2.4} /> : <Plus size={14} strokeWidth={2.2} />}
              </button>
            )}
            <button
              type="button"
              className={`pl-row-btn ${fav ? 'favorited' : ''}`}
              onClick={() => onToggleFavoriteItem(item)}
              title={fav ? '已星标喜欢（点击取消）' : '星标喜欢 / 同步平台红心'}
            >
              <Star size={14} fill={fav ? 'currentColor' : 'none'} strokeWidth={2} />
            </button>
          </div>
          <span className="pl-track-dur">{fmtDur(item.durationSec)}</span>
        </div>
      );
    };

    const renderCard = (card: CatalogCard, variant: 'hero' | 'square') => {
      const art = getArtworkProxyUrl(card.artworkUrl);
      return (
        <button
          key={`${card.kind}-${card.id}`}
          type="button"
          className={`pl-card ${variant}`}
          onClick={() => onOpenCard(card)}
        >
          <div className="pl-card-cover-wrap">
            {art ? (
              <img className="pl-card-cover" src={art} alt={card.title} loading="lazy" />
            ) : (
              <div className="pl-card-cover placeholder">
                <Disc3 size={34} />
              </div>
            )}
            {card.badge && <span className="pl-card-badge">{card.badge}</span>}
            <span className="pl-card-hover-play">
              <Play size={16} fill="currentColor" style={{ marginLeft: 2 }} />
            </span>
          </div>
          <div className="pl-card-title" title={card.title}>
            {card.title}
          </div>
          <div className="pl-card-sub" title={card.subtitle}>
            {card.subtitle}
          </div>
        </button>
      );
    };

    /* ================= Detail Page (Playlist / Album / Artist / Daily) ================= */
    if (tab === 'detail') {
      return (
        <div className="pl-content-scroll">
          <div className="pl-detail-topbar">
            <button type="button" className="pl-ghost-pill" onClick={onBackFromDetail}>
              <ArrowLeft size={14} />
              <span>返回</span>
            </button>
            {playbackHint && <span className="pl-inline-toast">{playbackHint}</span>}
          </div>

          {loadingDetail ? (
            <div className="pl-empty-state">
              <Loader2 size={24} className="pl-spin" />
              <div>正在加载歌单与曲目列表…</div>
            </div>
          ) : detailError ? (
            <div className="pl-empty-state">
              <div className="pl-error-text">{detailError}</div>
              <button type="button" className="pl-accent-btn" onClick={onOpenSettings}>
                前往账号设置
              </button>
            </div>
          ) : detail ? (
            <>
              <div className="pl-detail-hero">
                {detail.artworkUrl ? (
                  <img
                    className="pl-detail-cover"
                    src={getArtworkProxyUrl(detail.artworkUrl)}
                    alt={detail.title}
                  />
                ) : (
                  <div className="pl-detail-cover placeholder">
                    <ListMusic size={46} />
                  </div>
                )}
                <div className="pl-detail-meta">
                  <span className="pl-detail-tag">
                    {detail.backend === 'qq'
                      ? 'QQ 音乐'
                      : detail.backend === 'kugou'
                        ? '酷狗音乐'
                        : '网易云音乐'}
                  </span>
                  <h1 className="pl-detail-title">{detail.title}</h1>
                  <div className="pl-detail-sub">{detail.subtitle}</div>
                  {detail.description && (
                    <p className="pl-detail-desc">
                      {detail.description
                        .replace(/<br\s*\/?>/gi, ' · ')
                        .replace(/<[^>]+>/g, '')
                        .replace(/\s{2,}/g, ' ')
                        .trim()}
                    </p>
                  )}
                  <div className="pl-detail-actions">
                    <button
                      type="button"
                      className="pl-accent-btn"
                      disabled={detail.tracks.length === 0}
                      onClick={() => {
                        if (detail.tracks[0]) {
                          onPlayCatalogTrack(detail.tracks[0], detail.tracks);
                        }
                      }}
                    >
                      <Play size={15} fill="currentColor" />
                      <span>播放全部 ({detail.tracks.length})</span>
                    </button>
                    <button type="button" className="pl-ghost-pill" onClick={onOpenLyricsView}>
                      <Sparkles size={14} />
                      <span>进入歌词舞台</span>
                    </button>
                  </div>
                </div>
              </div>

              <div className="pl-track-table">
                {detail.tracks.map((tr, i) =>
                  renderTrackRow(tr, i, detail.tracks, { layout: 'table' })
                )}
              </div>
            </>
          ) : null}
        </div>
      );
    }

    /* ================= Search Page ================= */
    if (tab === 'search') {
      const scopedResult: CatalogSearchResult | null =
        !searchResult
          ? null
          : searchFilter === 'all'
            ? searchResult
            : searchResult.byPlatform?.[searchFilter] ||
              (searchResult.backend === searchFilter ? searchResult : null);

      const songs = scopedResult?.songs || [];
      const playlists = scopedResult?.playlists || [];
      const albums = scopedResult?.albums || [];
      const artists = scopedResult?.artists || [];

      const counts = {
        all: searchResult?.songs?.length || 0,
        netease: searchResult?.byPlatform?.netease?.songs?.length ?? (searchResult?.backend === 'netease' ? searchResult.songs.length : 0),
        qq: searchResult?.byPlatform?.qq?.songs?.length ?? (searchResult?.backend === 'qq' ? searchResult.songs.length : 0),
        kugou: searchResult?.byPlatform?.kugou?.songs?.length ?? (searchResult?.backend === 'kugou' ? searchResult.songs.length : 0),
        itunes: searchResult?.byPlatform?.itunes?.songs?.length ?? (searchResult?.backend === 'itunes' ? searchResult.songs.length : 0),
      };

      const sourceLabelMap: Record<SearchSourceFilter, string> = {
        all: '全平台聚合（QQ 音乐 · 网易云 · 酷狗 · Apple Music）',
        netease: '网易云音乐',
        qq: 'QQ 音乐',
        kugou: '酷狗概念版',
        itunes: 'Apple Music 曲库',
      };

      const curatedBrowsePlaylists: CatalogCard[] = shelves
        .flatMap((sh) => sh.items || [])
        .filter((card) => browseFilter === 'all' || card.backend === browseFilter)
        .slice(0, 12);

      const visibleCharts = OFFICIAL_CHARTS.filter(
        (c) => browseFilter === 'all' || c.backend === browseFilter
      );

      return (
        <div className="pl-content-scroll">
          {/* 1:1 iPad Screenshot Top Bar: Elongated Capsule Search + Settings Gear */}
          <div className="pl-ipad-search-topbar">
            {renderTopSearchCapsule('艺人、歌曲、歌单以及更多内容', true)}
            {renderSettingsGearBtn()}
          </div>

          {playbackHint && <div className="pl-toast-bar">{playbackHint}</div>}

          {!searchQuery ? (
            <div className="pl-shelves-stack">
              {/* 最近搜索 */}
              {searchHistory.length > 0 && (
                <section className="pl-shelf">
                  <div className="pl-shelf-head">
                    <h2>最近搜索</h2>
                    <button
                      type="button"
                      className="pl-text-red-btn"
                      onClick={clearSearchHistory}
                    >
                      清除
                    </button>
                  </div>
                  <div className="pl-history-chips">
                    {searchHistory.map((item) => (
                      <div key={item} className="pl-history-chip">
                        <button
                          type="button"
                          className="pl-history-chip-main"
                          onClick={() => triggerSearchWithHistory(item)}
                        >
                          <Clock size={12} />
                          <span>{item}</span>
                        </button>
                        <button
                          type="button"
                          className="pl-history-chip-del"
                          onClick={() => removeSearchHistoryItem(item)}
                          aria-label={`移除 ${item}`}
                        >
                          <X size={11} />
                        </button>
                      </div>
                    ))}
                  </div>
                </section>
              )}

              {/* 平台筛选胶囊：全部 / 网易云 / QQ 音乐 / 酷狗 */}
              <div className="pl-filter-pill-row">
                {(
                  [
                    { id: 'all', label: '全部' },
                    { id: 'netease', label: '网易云' },
                    { id: 'qq', label: 'QQ 音乐' },
                    { id: 'kugou', label: '酷狗' },
                  ] as const
                ).map((f) => (
                  <button
                    key={f.id}
                    type="button"
                    className={`pl-red-filter-pill ${browseFilter === f.id ? 'active' : ''}`}
                    onClick={() => setBrowseFilter(f.id)}
                  >
                    {f.label}
                  </button>
                ))}
              </div>

              {/* 精选歌单横栏 */}
              {curatedBrowsePlaylists.length > 0 && (
                <section className="pl-shelf">
                  <div className="pl-shelf-head">
                    <h2>精选歌单</h2>
                    <span>网易云 · QQ · 酷狗</span>
                  </div>
                  <HorizontalShelfRow className="pl-card-row">
                    {curatedBrowsePlaylists.map((c) => renderCard(c, 'square'))}
                  </HorizontalShelfRow>
                </section>
              )}

              {/* 官方排行榜彩色渐变网格 (1:1 iPad Screenshot 2) */}
              <section className="pl-shelf">
                <div className="pl-shelf-head">
                  <h2>官方排行榜</h2>
                  <span>点击直达实时榜单曲目</span>
                </div>
                <div className="pl-chart-grid">
                  {visibleCharts.map((ch) => (
                    <button
                      key={`${ch.backend}-${ch.id}`}
                      type="button"
                      className="pl-chart-card"
                      style={{
                        background: `linear-gradient(135deg, ${ch.gradient[0]} 0%, ${ch.gradient[1]} 100%)`,
                      }}
                      onClick={() =>
                        onOpenCard({
                          id: ch.id,
                          kind: ch.kind,
                          backend: ch.backend,
                          title: ch.title,
                          subtitle: `${ch.kicker} · 每日更新`,
                          artworkUrl: '',
                        })
                      }
                    >
                      <span className="pl-chart-watermark" aria-hidden="true">
                        {ch.title}
                      </span>
                      <div className="pl-chart-footer">
                        <span className="pl-chart-kicker">{ch.kicker}</span>
                        <span className="pl-chart-title">{ch.title}</span>
                      </div>
                    </button>
                  ))}
                </div>
              </section>
            </div>
          ) : (
            <>
              <div className="pl-search-results-head">
                <div className="pl-page-sub">
                  关键词 “{searchQuery}” · {sourceLabelMap[searchFilter]}
                </div>
                <div className="pl-filter-pill-row">
                  {(
                    [
                      { id: 'all', label: '全部聚合', count: counts.all },
                      { id: 'qq', label: 'QQ 音乐', count: counts.qq },
                      { id: 'netease', label: '网易云', count: counts.netease },
                      { id: 'kugou', label: '酷狗', count: counts.kugou },
                      { id: 'itunes', label: 'Apple Music', count: counts.itunes },
                    ] as const
                  ).map((item) => (
                    <button
                      key={item.id}
                      type="button"
                      className={`pl-red-filter-pill ${searchFilter === item.id ? 'active' : ''}`}
                      onClick={() => onChangeSearchFilter(item.id)}
                    >
                      <span>{item.label}</span>
                      {searchQuery && !searching && item.count > 0 && (
                        <span className="pl-seg-count">{item.count}</span>
                      )}
                    </button>
                  ))}
                </div>
              </div>

              {searchFilter === 'itunes' && searchQuery && !searching && (
                <div className="pl-search-tip-bar">
                  <span>
                    点击 Apple Music 歌曲将直接通过本机 Apple Music 客户端无损点播并同步逐字歌词；行尾无线电图标可按需跨源播网易云/QQ。
                  </span>
                </div>
              )}

              {searching ? (
                <div className="pl-empty-state">
                  <Loader2 size={24} className="pl-spin" />
                  <div>正在全平台并行检索（QQ 音乐 · 网易云 · 酷狗 · Apple Music）…</div>
                </div>
              ) : songs.length === 0 && playlists.length === 0 && albums.length === 0 ? (
                <div className="pl-empty-state">
                  <div>未在当前平台找到与 “{searchQuery}” 匹配的结果</div>
                  {searchFilter !== 'all' && (
                    <button
                      type="button"
                      className="pl-ghost-pill"
                      onClick={() => onChangeSearchFilter('all')}
                    >
                      查看全平台聚合结果
                    </button>
                  )}
                </div>
              ) : (
            <div className="pl-shelves-stack">
              {songs.length > 0 && (() => {
                const topHit = songs[0];
                const topArt = getArtworkProxyUrl(topHit.artworkUrl);
                const topSrcLabel =
                  topHit.backend === 'qq'
                    ? 'QQ 音乐'
                    : topHit.backend === 'kugou'
                      ? '酷狗概念版'
                      : topHit.backend === 'itunes'
                        ? 'Apple Music'
                        : '网易云音乐';
                const visibleSongs = showAllSearchSongs ? songs : songs.slice(0, 12);
                return (
                  <>
                    {/* Top Result Spotlight */}
                    <section className="pl-top-hit-card" onClick={() => onPlayCatalogTrack(topHit, songs)}>
                      <div className="pl-top-hit-left">
                        <div className="pl-top-hit-cover-wrap">
                          {topArt ? (
                            <img className="pl-top-hit-cover" src={topArt} alt={topHit.title} />
                          ) : (
                            <div className="pl-top-hit-cover placeholder">
                              <Music2 size={28} />
                            </div>
                          )}
                          <span className="pl-top-hit-play-overlay">
                            <Play size={22} fill="currentColor" style={{ marginLeft: 2 }} />
                          </span>
                        </div>
                        <div className="pl-top-hit-meta">
                          <div className="pl-top-hit-kicker">
                            <span>最佳匹配</span>
                            <span
                              className={`pl-trait-badge ${
                                topHit.backend === 'qq'
                                  ? 'src-qq'
                                  : topHit.backend === 'kugou'
                                    ? 'src-kg'
                                    : topHit.backend === 'itunes'
                                      ? 'src-am'
                                      : 'src-ne'
                              }`}
                            >
                              {topSrcLabel}
                            </span>
                            {(topHit.traits || []).slice(0, 2).map((t) => (
                              <TraitBadge key={t} trait={t} />
                            ))}
                          </div>
                          <div className="pl-top-hit-title" title={topHit.title}>
                            {topHit.title}
                          </div>
                          <div className="pl-top-hit-sub">
                            {onOpenArtist && topHit.artist ? (
                              <button
                                type="button"
                                className="pl-inline-link"
                                onClick={(e) => {
                                  e.stopPropagation();
                                  const primary = topHit.artistId
                                    ? topHit.artist
                                    : topHit.artist.split(/\s*[\/、]\s*/)[0]?.trim() || topHit.artist;
                                  onOpenArtist({
                                    backend: topHit.backend,
                                    id: topHit.artistId || '',
                                    name: primary,
                                  });
                                }}
                              >
                                {topHit.artist}
                              </button>
                            ) : (
                              topHit.artist
                            )}
                            {topHit.album ? (
                              <>
                                {' · '}
                                {onOpenAlbum ? (
                                  <button
                                    type="button"
                                    className="pl-inline-link"
                                    onClick={(e) => {
                                      e.stopPropagation();
                                      onOpenAlbum({
                                        backend: topHit.backend,
                                        id: topHit.albumId || '',
                                        title: topHit.album,
                                        artist: topHit.artist,
                                        artworkUrl: topHit.artworkUrl,
                                      });
                                    }}
                                  >
                                    {topHit.album}
                                  </button>
                                ) : (
                                  topHit.album
                                )}
                              </>
                            ) : (
                              ''
                            )}
                            {topHit.durationSec ? ` · ${fmtDur(topHit.durationSec)}` : ''}
                          </div>
                        </div>
                      </div>
                      <div className="pl-top-hit-actions" onClick={(e) => e.stopPropagation()}>
                        <button
                          type="button"
                          className="pl-accent-btn"
                          onClick={() => onPlayCatalogTrack(topHit, songs)}
                        >
                          <Play size={14} fill="currentColor" />
                          <span>
                            {topHit.backend === 'itunes' ? 'Apple Music 无损播放' : '立即播放'}
                          </span>
                        </button>
                        {topHit.backend === 'itunes' ? (
                          <button
                            type="button"
                            className="pl-ghost-pill"
                            onClick={() =>
                              onPlayCatalogTrack(topHit, songs, { forceCrossSource: true })
                            }
                          >
                            <Radio size={14} />
                            <span>跨源站内播</span>
                          </button>
                        ) : (
                          <button
                            type="button"
                            className="pl-ghost-pill"
                            onClick={() =>
                              onOpenInAppleMusic({
                                appleMusicUrl: topHit.appleMusicUrl,
                                title: topHit.title,
                                artist: topHit.artist,
                                album: topHit.album,
                                durationSec: topHit.durationSec,
                              })
                            }
                          >
                            <ExternalLink size={14} />
                            <span>Apple Music 无损</span>
                          </button>
                        )}
                      </div>
                    </section>

                    {/* Clean Full-Width Single-Column Song Table */}
                    <section className="pl-shelf">
                      <div className="pl-shelf-head">
                        <h2>单曲 ({songs.length})</h2>
                        <span>点击即播（受限自动跨源替补） · 悬停行右侧可收藏 / 下一首 / 直达 Apple Music</span>
                      </div>
                      <div className="pl-track-table-head" aria-hidden="true">
                        <span>#</span>
                        <span></span>
                        <span>歌曲 / 艺人</span>
                        <span className="pl-th-album">专辑</span>
                        <span className="pl-th-source">来源与音质</span>
                        <span></span>
                        <span className="pl-th-dur">时长</span>
                      </div>
                      <div className="pl-track-table">
                        {visibleSongs.map((tr, idx) =>
                          renderTrackRow(tr, idx, songs, { showSourceBadge: true, layout: 'table' })
                        )}
                      </div>
                      {songs.length > 12 && (
                        <div className="pl-expand-row">
                          <button
                            type="button"
                            className="pl-ghost-pill"
                            onClick={() => setShowAllSearchSongs((v) => !v)}
                          >
                            {showAllSearchSongs
                              ? '收起部分单曲'
                              : `展开全部 ${songs.length} 首单曲`}
                          </button>
                        </div>
                      )}
                    </section>
                  </>
                );
              })()}

              {playlists.length > 0 && (
                <section className="pl-shelf">
                  <div className="pl-shelf-head">
                    <h2>歌单</h2>
                    <span>{playlists.length} 个相关歌单 · 左右滑动浏览</span>
                  </div>
                  <HorizontalShelfRow className="pl-card-row">
                    {playlists.map((c) => renderCard(c, 'square'))}
                  </HorizontalShelfRow>
                </section>
              )}

              {albums.length > 0 && (
                <section className="pl-shelf">
                  <div className="pl-shelf-head">
                    <h2>专辑</h2>
                    <span>{albums.length} 张专辑</span>
                  </div>
                  <HorizontalShelfRow className="pl-card-row">
                    {albums.map((c) => renderCard(c, 'square'))}
                  </HorizontalShelfRow>
                </section>
              )}

              {artists.length > 0 && (
                <section className="pl-shelf">
                  <div className="pl-shelf-head">
                    <h2>艺人</h2>
                    <span>{artists.length} 位艺人</span>
                  </div>
                  <HorizontalShelfRow className="pl-card-row">
                    {artists.map((c) => renderCard(c, 'square'))}
                  </HorizontalShelfRow>
                </section>
              )}
            </div>
              )}
            </>
          )}
        </div>
      );
    }

    /* ================= iPad Sidebar: 最近添加 (Recently Added) ================= */
    if (tab === 'recently-added') {
      return (
        <div className="pl-content-scroll">
          <div className="pl-page-header">
            <div>
              <h1 className="pl-page-title">最近添加</h1>
              <div className="pl-page-sub">已加入本地资料库的曲目与本地导入音频</div>
            </div>
            <div className="pl-header-actions">
              <button
                type="button"
                className="pl-ghost-pill"
                onClick={() => fileInputRef.current?.click()}
              >
                <Upload size={14} />
                <span>导入本地音频/歌词</span>
              </button>
              <input
                ref={fileInputRef}
                type="file"
                multiple
                accept=".mp3,.m4a,.flac,.wav,.ogg,.ttml,.xml,.yrc,.lrc,audio/*"
                style={{ display: 'none' }}
                onChange={(e) => {
                  if (e.target.files?.length) {
                    onDropFiles(e.target.files);
                    e.target.value = '';
                  }
                }}
              />
              {renderSettingsGearBtn()}
            </div>
          </div>

          {playbackHint && <div className="pl-toast-bar">{playbackHint}</div>}

          <section className="pl-shelf">
            <div className="pl-shelf-head">
              <h2>已添加到资料库</h2>
              <div className="pl-shelf-head-right">
                <span>{favorites.length} 首</span>
                {favorites.length > 0 && (
                  <button
                    type="button"
                    className="pl-accent-btn"
                    onClick={() => onPlayLibraryItem(favorites[0], favorites)}
                  >
                    <Play size={14} fill="currentColor" />
                    <span>播放全部</span>
                  </button>
                )}
              </div>
            </div>
            {favorites.length > 0 ? (
              <div className="pl-card-grid">
                {favorites.map((item) => {
                  const art = getArtworkProxyUrl(item.artworkUrl);
                  return (
                    <button
                      key={item.key || item.id}
                      type="button"
                      className="pl-card is-square"
                      onClick={() => onPlayLibraryItem(item, favorites)}
                    >
                      <div className="pl-card-cover-wrap">
                        {art ? (
                          <img className="pl-card-cover" src={art} alt={item.title} loading="lazy" />
                        ) : (
                          <div className="pl-card-cover placeholder">
                            <Disc3 size={28} />
                          </div>
                        )}
                        <span className="pl-card-hover-play">
                          <Play size={16} fill="currentColor" style={{ marginLeft: 2 }} />
                        </span>
                      </div>
                      <div className="pl-card-title" title={item.title}>
                        {item.title}
                      </div>
                      <div className="pl-card-sub" title={item.artist}>
                        {item.artist}
                      </div>
                    </button>
                  );
                })}
              </div>
            ) : (
              <div className="pl-mini-empty">
                在任意歌曲列表点击 ＋ 即可添加到本地资料库（仅保存在本机，与 ★ 平台红心互相独立）。
              </div>
            )}
          </section>

          {localTracks.length > 0 && (
            <section className="pl-shelf">
              <div className="pl-shelf-head">
                <h2>已导入本地曲目</h2>
                <span>离线可用 · 点击即播</span>
              </div>
              <div className="pl-local-grid">
                {localTracks.map((t) => {
                  const active = !liveStatus.enabled && currentTrackId === t.id;
                  return (
                    <button
                      key={t.id}
                      type="button"
                      className={`pl-local-card ${active ? 'active' : ''}`}
                      onClick={() => onSelectLocalTrack(t.id)}
                    >
                      <img className="pl-local-thumb" src={t.coverDataUrl} alt={t.title} />
                      <div className="pl-local-meta">
                        <div className="pl-local-title">{t.title}</div>
                        <div className="pl-local-sub">
                          {t.artist} · {t.badge}
                        </div>
                      </div>
                    </button>
                  );
                })}
              </div>
            </section>
          )}
        </div>
      );
    }

    /* ================= iPad Sidebar: 最近播放 (Recently Played) ================= */
    if (tab === 'recently-played') {
      return (
        <div className="pl-content-scroll">
          <div className="pl-page-header">
            <div>
              <h1 className="pl-page-title">最近播放</h1>
              <div className="pl-page-sub">最近播放过的 {recentTracks.length} 首歌曲记录</div>
            </div>
            <div className="pl-header-actions">
              {recentTracks.length > 0 && (
                <button
                  type="button"
                  className="pl-accent-btn"
                  onClick={() => onPlayLibraryItem(recentTracks[0], recentTracks)}
                >
                  <Play size={14} fill="currentColor" />
                  <span>播放全部</span>
                </button>
              )}
              {renderSettingsGearBtn()}
            </div>
          </div>

          {playbackHint && <div className="pl-toast-bar">{playbackHint}</div>}

          {recentTracks.length > 0 ? (
            <div className="pl-track-grid">
              {recentTracks.map((item, idx) => renderLibraryRow(item, idx, recentTracks))}
            </div>
          ) : (
            <div className="pl-empty-state">
              <History size={28} opacity={0.45} />
              <div>播放过的歌曲会自动记录在这里</div>
            </div>
          )}
        </div>
      );
    }

    /* ================= iPad Sidebar: 喜爱歌曲 (Favorites ★ Aggregated) ================= */
    if (tab === 'favorites') {
      const visibleFavList =
        favSourceFilter === 'all'
          ? aggregatedFavorites.all
          : aggregatedFavorites.bySource[favSourceFilter];
      const favFilterChips: {
        id: 'all' | 'local' | 'netease' | 'qq' | 'kugou';
        label: string;
        count: number;
      }[] = [
        { id: 'all', label: '全部', count: aggregatedFavorites.all.length },
        { id: 'local', label: '本机星标', count: aggregatedFavorites.bySource.local.length },
        { id: 'netease', label: '网易云', count: aggregatedFavorites.bySource.netease.length },
        { id: 'qq', label: 'QQ 音乐', count: aggregatedFavorites.bySource.qq.length },
        { id: 'kugou', label: '酷狗', count: aggregatedFavorites.bySource.kugou.length },
      ];

      return (
        <div className="pl-content-scroll">
          <div className="pl-page-header">
            <div>
              <h1 className="pl-page-title">喜爱歌曲</h1>
              <div className="pl-page-sub">
                聚合本机 ★ 星标与已登录平台红心喜欢曲目（本地 ＋ 资料库请见「最近添加」）
              </div>
            </div>
            <div className="pl-header-actions">
              {visibleFavList.length > 0 && (
                <button
                  type="button"
                  className="pl-accent-btn"
                  onClick={() => onPlayLibraryItem(visibleFavList[0], visibleFavList)}
                >
                  <Play size={14} fill="currentColor" />
                  <span>播放全部 ({visibleFavList.length})</span>
                </button>
              )}
              {renderSettingsGearBtn()}
            </div>
          </div>

          <div className="pl-fav-filter-row" role="tablist" aria-label="喜爱歌曲来源筛选">
            {favFilterChips.map((chip) => (
              <button
                key={chip.id}
                type="button"
                role="tab"
                aria-selected={favSourceFilter === chip.id}
                className={`pl-fav-filter-chip ${favSourceFilter === chip.id ? 'active' : ''}`}
                onClick={() => setFavSourceFilter(chip.id)}
              >
                <span>{chip.label}</span>
                <span className="pl-fav-filter-count">{chip.count}</span>
              </button>
            ))}
          </div>

          {playbackHint && <div className="pl-toast-bar">{playbackHint}</div>}

          {visibleFavList.length > 0 ? (
            <div className="pl-track-grid">
              {visibleFavList.map((item, idx) => renderLibraryRow(item, idx, visibleFavList))}
            </div>
          ) : (
            <div className="pl-empty-state">
              <Star size={28} opacity={0.45} />
              <div>
                {favSourceFilter === 'all'
                  ? '还没有喜爱歌曲，点击歌曲右侧 ★ 标星或在设置中登录网易云 / QQ / 酷狗同步红心'
                  : '该来源暂无喜爱歌曲'}
              </div>
            </div>
          )}
        </div>
      );
    }

    /* ================= iPad Sidebar: 平台歌单 (网易云 / QQ 音乐 / 酷狗) ================= */
    if (tab === 'platform-netease' || tab === 'platform-qq' || tab === 'platform-kugou') {
      const platform: SyncPlatform =
        tab === 'platform-netease' ? 'netease' : tab === 'platform-qq' ? 'qq' : 'kugou';
      const meta =
        platform === 'netease'
          ? {
              title: '网易云音乐',
              likedTitle: '网易云 · 我喜欢的音乐',
              loggedIn: accounts.netease.loggedIn,
              nick: accounts.netease.nickname || '网易云账号',
              vip: accounts.netease.vipLabel,
              fallbackPlaylists: userPlaylists.netease || [],
            }
          : platform === 'qq'
            ? {
                title: 'QQ 音乐',
                likedTitle: 'QQ 音乐 · 我喜欢',
                loggedIn: accounts.qq.loggedIn,
                nick: accounts.qq.nickname || accounts.qq.uin || 'QQ 音乐账号',
                vip: accounts.qq.hasKey ? '已鉴权' : '',
                fallbackPlaylists: userPlaylists.qq || [],
              }
            : {
                title: '酷狗概念版',
                likedTitle: '酷狗 · 我喜欢',
                loggedIn: Boolean(accounts.kugou?.loggedIn),
                nick: accounts.kugou?.nickname || accounts.kugou?.userid || '酷狗概念版账号',
                vip: accounts.kugou?.vipLabel || '',
                fallbackPlaylists: [] as CatalogCard[],
              };

      const entry = platformLibraries?.[platform];
      const snap = entry?.snapshot;
      const likedTracks = snap?.likedTracks || [];
      const createdPlaylists = snap?.createdPlaylists || meta.fallbackPlaylists;
      const collectedPlaylists = snap?.collectedPlaylists || [];
      const visibleLiked = expandedSyncList ? likedTracks : likedTracks.slice(0, 40);

      return (
        <div className="pl-content-scroll">
          <div className="pl-page-header">
            <div>
              <h1 className="pl-page-title">{meta.title}</h1>
              <div className="pl-page-sub">
                {meta.loggedIn
                  ? `${meta.nick}${meta.vip ? ` · ${meta.vip}` : ''}${
                      snap
                        ? ` · 已同步 ${likedTracks.length} 首喜欢${
                            snap.coverage === 'complete'
                              ? '（完整）'
                              : snap.coverage === 'capped'
                                ? '（上限 5000）'
                                : ''
                          }`
                        : ''
                    }`
                  : `登录 ${meta.title} 账号后自动同步「我喜欢」全量曲目与自建/收藏歌单`}
              </div>
            </div>
            <div className="pl-header-actions">
              {meta.loggedIn && onRefreshPlatformLibraries && (
                <button
                  type="button"
                  className="pl-ghost-pill"
                  disabled={refreshingPlatforms || Boolean(entry?.loading)}
                  onClick={() => void onRefreshPlatformLibraries(platform, true)}
                >
                  <RefreshCw
                    size={14}
                    className={refreshingPlatforms || entry?.loading ? 'pl-spin' : ''}
                  />
                  <span>{refreshingPlatforms || entry?.loading ? '同步中…' : '刷新同步'}</span>
                </button>
              )}
              {likedTracks.length > 0 && (
                <button
                  type="button"
                  className="pl-accent-btn"
                  onClick={() => onPlayCatalogTrack(likedTracks[0], likedTracks)}
                >
                  <Play size={14} fill="currentColor" />
                  <span>播放全部 ({likedTracks.length})</span>
                </button>
              )}
              {renderSettingsGearBtn()}
            </div>
          </div>

          {playbackHint && <div className="pl-toast-bar">{playbackHint}</div>}

          {!meta.loggedIn ? (
            <div className="pl-bind-callout">
              <div>
                <div className="pl-callout-title">登录 {meta.title} 同步喜欢歌单</div>
                <div className="pl-callout-sub">
                  支持一键扫码登录与 Cookie/凭证绑定，登录后即可浏览并直接播放全部「我喜欢」曲目与个人歌单，点亮 ★ 实时写回原 App。
                </div>
              </div>
              <button type="button" className="pl-accent-btn" onClick={onOpenSettings}>
                前往设置登录
              </button>
            </div>
          ) : (
            <div className="pl-shelves-stack">
              {/* 我喜欢全量同步曲目 */}
              <section className="pl-shelf">
                <div className="pl-shelf-head">
                  <h2 className="pl-shelf-icon-title">
                    {platform === 'kugou' ? (
                      <Headphones size={17} style={{ color: '#fa233b' }} />
                    ) : (
                      <Heart size={17} fill="currentColor" style={{ color: '#fa233b' }} />
                    )}
                    <span>{meta.likedTitle}</span>
                  </h2>
                  <span>{likedTracks.length} 首曲目 · 支持 ★ 红心双向同步</span>
                </div>

                {entry?.error && likedTracks.length === 0 ? (
                  <div className="pl-mini-empty">同步失败：{entry.error}</div>
                ) : likedTracks.length === 0 ? (
                  <div className="pl-mini-empty">
                    {entry?.loading || refreshingPlatforms
                      ? `正在拉取 ${meta.title} 喜欢列表…`
                      : '暂无喜欢曲目，点击右上角「刷新同步」重新拉取'}
                  </div>
                ) : (
                  <>
                    <div className="pl-track-table">
                      {visibleLiked.map((tr, idx) =>
                        renderTrackRow(tr, idx, likedTracks, { showSourceBadge: false, layout: 'table' })
                      )}
                    </div>
                    {likedTracks.length > 40 && (
                      <div className="pl-expand-row">
                        <button
                          type="button"
                          className="pl-ghost-pill"
                          onClick={() => setExpandedSyncList((v) => !v)}
                        >
                          {expandedSyncList ? '收起列表' : `展开全部 ${likedTracks.length} 首`}
                        </button>
                      </div>
                    )}
                  </>
                )}
              </section>

              {/* 自建歌单 */}
              {createdPlaylists.length > 0 && (
                <section className="pl-shelf">
                  <div className="pl-shelf-head">
                    <h2>自建歌单</h2>
                    <span>{createdPlaylists.length} 个歌单</span>
                  </div>
                  <div className="pl-card-grid">
                    {createdPlaylists.map((c) => renderCard(c, 'square'))}
                  </div>
                </section>
              )}

              {/* 收藏歌单 */}
              {collectedPlaylists.length > 0 && (
                <section className="pl-shelf">
                  <div className="pl-shelf-head">
                    <h2>收藏歌单</h2>
                    <span>{collectedPlaylists.length} 个歌单</span>
                  </div>
                  <div className="pl-card-grid">
                    {collectedPlaylists.map((c) => renderCard(c, 'square'))}
                  </div>
                </section>
              )}
            </div>
          )}
        </div>
      );
    }

    /* ================= Library / Personal Playlists Page ================= */
    if (tab === 'library') {
      const neSnap = platformLibraries?.netease?.snapshot;
      const qqSnap = platformLibraries?.qq?.snapshot;
      const kgSnap = platformLibraries?.kugou?.snapshot;

      const neLists =
        neSnap && (neSnap.createdPlaylists.length > 0 || neSnap.collectedPlaylists.length > 0)
          ? [...neSnap.createdPlaylists, ...neSnap.collectedPlaylists]
          : userPlaylists.netease || [];
      const qqLists =
        qqSnap && (qqSnap.createdPlaylists.length > 0 || qqSnap.collectedPlaylists.length > 0)
          ? [...qqSnap.createdPlaylists, ...qqSnap.collectedPlaylists]
          : userPlaylists.qq || [];
      const kgLists = kgSnap ? [...kgSnap.createdPlaylists, ...kgSnap.collectedPlaylists] : [];
      const hasAnyCloud =
        accounts.netease.loggedIn ||
        accounts.qq.loggedIn ||
        Boolean(accounts.kugou?.loggedIn) ||
        neLists.length > 0 ||
        qqLists.length > 0 ||
        kgLists.length > 0;

      const platformTabs: { id: SyncPlatform; label: string; loggedIn: boolean; count: number }[] = [
        {
          id: 'netease',
          label: '网易云 · 我喜欢',
          loggedIn: accounts.netease.loggedIn,
          count: neSnap?.likedTracks.length || 0,
        },
        {
          id: 'qq',
          label: 'QQ 音乐 · 我喜欢',
          loggedIn: accounts.qq.loggedIn,
          count: qqSnap?.likedTracks.length || 0,
        },
        {
          id: 'kugou',
          label: '酷狗 · 我喜欢',
          loggedIn: Boolean(accounts.kugou?.loggedIn),
          count: kgSnap?.likedTracks.length || 0,
        },
      ];
      const activeSyncEntry = platformLibraries?.[activeSyncPlatform];
      const activeSyncTracks = activeSyncEntry?.snapshot?.likedTracks || [];
      const activeTabMeta = platformTabs.find((t) => t.id === activeSyncPlatform) || platformTabs[0];
      const visibleSyncTracks = expandedSyncList ? activeSyncTracks : activeSyncTracks.slice(0, 30);

      return (
        <div className="pl-content-scroll">
          <div className="pl-page-header">
            <div>
              <h1 className="pl-page-title">我的资料库</h1>
              <div className="pl-page-sub">已绑定音乐平台个人歌单、本地导入音频与内置测试曲库</div>
            </div>
            <div className="pl-header-actions">
              <button
                type="button"
                className="pl-ghost-pill"
                onClick={() => fileInputRef.current?.click()}
              >
                <Upload size={14} />
                <span>导入本地音频/歌词</span>
              </button>
              <input
                ref={fileInputRef}
                type="file"
                multiple
                accept=".mp3,.m4a,.flac,.wav,.ogg,.ttml,.xml,.yrc,.lrc,audio/*"
                style={{ display: 'none' }}
                onChange={(e) => {
                  if (e.target.files?.length) {
                    onDropFiles(e.target.files);
                    e.target.value = '';
                  }
                }}
              />
            </div>
          </div>

          {playbackHint && <div className="pl-toast-bar">{playbackHint}</div>}

          {/* Local Library Shelf (Decoupled from platform ★ stars) */}
          <section className="pl-shelf">
            <div className="pl-shelf-head">
              <h2 className="pl-shelf-icon-title">
                <Heart size={17} className="pl-fav-heart-icon" fill="currentColor" />
                <span>本地资料库</span>
              </h2>
              <div className="pl-shelf-head-right">
                <span>{favorites.length} 首已入库</span>
                {favorites.length > 0 && (
                  <button
                    type="button"
                    className="pl-mini-chip active"
                    onClick={() => onPlayLibraryItem(favorites[0], favorites)}
                  >
                    播放全部
                  </button>
                )}
              </div>
            </div>
            {favorites.length > 0 ? (
              <div className="pl-track-grid">
                {favorites.slice(0, 24).map((item, idx) => renderLibraryRow(item, idx, favorites))}
              </div>
            ) : (
              <div className="pl-mini-empty">
                在任意歌曲列表点击 ＋ 可加入本地资料库（仅保存在本机，与 ★ 平台星标喜欢互不干扰）
              </div>
            )}
          </section>

          {/* Recently Played Shelf */}
          {recentTracks.length > 0 && (
            <section className="pl-shelf">
              <div className="pl-shelf-head">
                <h2 className="pl-shelf-icon-title">
                  <Clock size={16} opacity={0.78} />
                  <span>最近播放</span>
                </h2>
                <span>{recentTracks.length} 首记录</span>
              </div>
              <div className="pl-track-grid">
                {recentTracks.slice(0, 12).map((item, idx) => renderLibraryRow(item, idx, recentTracks))}
              </div>
            </section>
          )}

          {/* Tri-Platform Synced Liked Playlists (NetEase / QQ / Kugou, 1:1 iOS v4.0.1 parity) */}
          <section className="pl-shelf">
            <div className="pl-shelf-head">
              <h2 className="pl-shelf-icon-title">
                <Star size={17} fill="currentColor" style={{ color: '#ff375f' }} />
                <span>三端喜欢歌单同步（网易云 · QQ 音乐 · 酷狗）</span>
              </h2>
              <div className="pl-shelf-head-right">
                {onRefreshPlatformLibraries && (
                  <button
                    type="button"
                    className="pl-mini-chip"
                    disabled={refreshingPlatforms || Boolean(activeSyncEntry?.loading)}
                    onClick={() => void onRefreshPlatformLibraries(activeSyncPlatform, true)}
                  >
                    <RefreshCw
                      size={12}
                      className={refreshingPlatforms || activeSyncEntry?.loading ? 'pl-spin' : ''}
                    />
                    <span>{refreshingPlatforms || activeSyncEntry?.loading ? '同步中…' : '刷新同步'}</span>
                  </button>
                )}
                {activeSyncTracks.length > 0 && (
                  <button
                    type="button"
                    className="pl-mini-chip active"
                    onClick={() => onPlayCatalogTrack(activeSyncTracks[0], activeSyncTracks)}
                  >
                    播放全部 ({activeSyncTracks.length})
                  </button>
                )}
              </div>
            </div>

            <div className="pl-chip-row" style={{ display: 'flex', gap: 8, flexWrap: 'wrap', marginBottom: 12 }}>
              {platformTabs.map((pt) => (
                <button
                  key={pt.id}
                  type="button"
                  className={`pl-mini-chip ${activeSyncPlatform === pt.id ? 'active' : ''}`}
                  onClick={() => {
                    setActiveSyncPlatform(pt.id);
                    setExpandedSyncList(false);
                  }}
                >
                  <span>{pt.label}</span>
                  <span style={{ opacity: 0.72, marginLeft: 4 }}>
                    {pt.loggedIn ? `${pt.count} 首` : '未登录'}
                  </span>
                </button>
              ))}
            </div>

            {!activeTabMeta.loggedIn ? (
              <div className="pl-mini-empty">
                尚未登录 {activeTabMeta.label.split(' · ')[0]} 账号。
                <button
                  type="button"
                  className="pl-mini-chip active"
                  style={{ marginLeft: 10 }}
                  onClick={onOpenSettings}
                >
                  前往设置扫码登录
                </button>
              </div>
            ) : activeSyncEntry?.error && activeSyncTracks.length === 0 ? (
              <div className="pl-mini-empty">同步异常：{activeSyncEntry.error}</div>
            ) : activeSyncTracks.length === 0 ? (
              <div className="pl-mini-empty">
                {activeSyncEntry?.loading || refreshingPlatforms
                  ? '正在从平台拉取「我喜欢」全量歌单…'
                  : '暂无已同步曲目，点击右上角「刷新同步」拉取全量喜欢歌单'}
              </div>
            ) : (
              <>
                <div className="pl-track-grid">
                  {visibleSyncTracks.map((tr, idx) =>
                    renderTrackRow(tr, idx, activeSyncTracks, { showSourceBadge: false, layout: 'compact' })
                  )}
                </div>
                {activeSyncTracks.length > 30 && (
                  <div style={{ marginTop: 10, display: 'flex', justifyContent: 'center' }}>
                    <button
                      type="button"
                      className="pl-ghost-pill"
                      onClick={() => setExpandedSyncList((v) => !v)}
                    >
                      {expandedSyncList
                        ? '收起列表'
                        : `展开全部 ${activeSyncTracks.length} 首已同步喜欢曲目`}
                    </button>
                  </div>
                )}
              </>
            )}
          </section>

          {!hasAnyCloud && (
            <div className="pl-bind-callout">
              <div>
                <div className="pl-callout-title">绑定网易云音乐、QQ 音乐或酷狗概念版账号</div>
                <div className="pl-callout-sub">
                  支持三端一键扫码登录与 Cookie/凭证绑定，登录后自动同步各自「我喜欢」全量歌单与自建/收藏歌单，并支持 ★ 红心双向同步。
                </div>
              </div>
              <button type="button" className="pl-accent-btn" onClick={onOpenSettings}>
                前往绑定账号
              </button>
            </div>
          )}

          {neLists.length > 0 && (
            <section className="pl-shelf">
              <div className="pl-shelf-head">
                <h2>网易云歌单 · {accounts.netease.nickname || '已登录'}</h2>
                <span>{neLists.length} 个歌单</span>
              </div>
              <div className="pl-card-grid">
                {neLists.map((c) => renderCard(c, 'square'))}
              </div>
            </section>
          )}

          {qqLists.length > 0 && (
            <section className="pl-shelf">
              <div className="pl-shelf-head">
                <h2>QQ 音乐歌单 · {accounts.qq.nickname || accounts.qq.uin}</h2>
                <span>{qqLists.length} 个歌单</span>
              </div>
              <div className="pl-card-grid">
                {qqLists.map((c) => renderCard(c, 'square'))}
              </div>
            </section>
          )}

          {kgLists.length > 0 && (
            <section className="pl-shelf">
              <div className="pl-shelf-head">
                <h2>酷狗概念版歌单 · {accounts.kugou?.nickname || accounts.kugou?.userid}</h2>
                <span>{kgLists.length} 个歌单</span>
              </div>
              <div className="pl-card-grid">
                {kgLists.map((c) => renderCard(c, 'square'))}
              </div>
            </section>
          )}

          {localTracks.length > 0 && (
            <section className="pl-shelf">
              <div className="pl-shelf-head">
                <h2>已导入本地曲目</h2>
                <span>支持拖放 .mp3/.flac 与 .ttml/.yrc/.lrc</span>
              </div>
              <div className="pl-local-grid">
                {localTracks.map((t) => {
                  const active = !liveStatus.enabled && currentTrackId === t.id;
                  return (
                    <button
                      key={t.id}
                      type="button"
                      className={`pl-local-card ${active ? 'active' : ''}`}
                      onClick={() => onSelectLocalTrack(t.id)}
                    >
                      <img className="pl-local-thumb" src={t.coverDataUrl} alt={t.title} />
                      <div className="pl-local-meta">
                        <div className="pl-local-title">{t.title}</div>
                        <div className="pl-local-sub">
                          {t.artist} · {t.badge}
                        </div>
                      </div>
                    </button>
                  );
                })}
              </div>
            </section>
          )}
        </div>
      );
    }

    /* ================= Home & Discover Views ================= */
    const visibleShelves =
      tab === 'discover' ? shelves.slice(1).concat(shelves.slice(0, 1)) : shelves;

    return (
      <div className="pl-content-scroll">
        <div className="pl-page-header">
          <div>
            <h1 className="pl-page-title">{tab === 'discover' ? '新发现与榜单' : '主页'}</h1>
          </div>

          <div className="pl-header-actions pl-home-top-right">
            {renderTopSearchCapsule('搜索艺人、歌曲、歌单…', false)}
            <button
              type="button"
              className="pl-icon-pill"
              onClick={onRefreshHome}
              title="刷新推荐内容"
            >
              <RefreshCw size={15} className={loadingHome ? 'pl-spin' : ''} />
            </button>
            {renderSettingsGearBtn()}
          </div>
        </div>

        {playbackHint && <div className="pl-toast-bar">{playbackHint}</div>}

        {/* Live Apple Music Status Card — only shown when Apple Music is actively syncing */}
        {liveStatus.enabled && liveStatus.hasSession && liveStatus.isAppleMusic && (
          <div className="pl-smtc-banner live">
            <div className="pl-smtc-left">
              {liveTrack?.coverDataUrl ? (
                <img className="pl-smtc-art" src={liveTrack.coverDataUrl} alt={liveTrack.title} />
              ) : (
                <div className="pl-smtc-icon-box">
                  <Radio size={20} />
                </div>
              )}
              <div className="pl-smtc-copy">
                <div className="pl-smtc-kicker">
                  <span className="live-dot online" />
                  <span>正在联动 · {liveStatus.appLabel} 无损音频</span>
                </div>
                <div className="pl-smtc-title">
                  {liveTrack ? `${liveTrack.title} — ${liveTrack.artist}` : '已自动接入 Apple Music 无损歌词'}
                </div>
              </div>
            </div>

            <div className="pl-smtc-actions">
              <button type="button" className="pl-accent-btn" onClick={onOpenLyricsView}>
                <ExternalLink size={14} />
                <span>展开双栏歌词</span>
              </button>
            </div>
          </div>
        )}

        {/* Recently Played Horizontal Strip (matches iPad HomeView) */}
        {recentTracks.length > 0 && (
          <section className="pl-shelf" style={{ marginBottom: 24 }}>
            <div className="pl-shelf-head">
              <h2>最近播放</h2>
              <span>{recentTracks.length} 首记录</span>
            </div>
            <HorizontalShelfRow className="pl-card-row">
              {recentTracks.slice(0, 12).map((item) => {
                const art = getArtworkProxyUrl(item.artworkUrl);
                return (
                  <button
                    key={item.key || item.id}
                    type="button"
                    className="pl-card is-square"
                    onClick={() => onPlayLibraryItem(item, recentTracks)}
                  >
                    <div className="pl-card-cover-wrap">
                      {art ? (
                        <img className="pl-card-cover" src={art} alt={item.title} loading="lazy" />
                      ) : (
                        <div className="pl-card-cover placeholder">
                          <Disc3 size={28} />
                        </div>
                      )}
                      <span className="pl-card-hover-play">
                        <Play size={16} fill="currentColor" style={{ marginLeft: 2 }} />
                      </span>
                    </div>
                    <div className="pl-card-title" title={item.title}>
                      {item.title}
                    </div>
                    <div className="pl-card-sub" title={item.artist}>
                      {item.artist}
                    </div>
                  </button>
                );
              })}
            </HorizontalShelfRow>
          </section>
        )}

        {/* Curated Recommendations Platform Filter Pills (browse feed only — playback switches automatically per track) */}
        <div className="pl-home-rec-header">
          <h2 className="pl-section-h2">为你推荐</h2>
          <div className="pl-filter-pill-row">
            <button
              type="button"
              className={`pl-red-filter-pill ${browsePlatform === 'netease' ? 'active' : ''}`}
              onClick={() => onSwitchBrowsePlatform('netease')}
            >
              网易云精选
            </button>
            <button
              type="button"
              className={`pl-red-filter-pill ${browsePlatform === 'qq' ? 'active' : ''}`}
              onClick={() => onSwitchBrowsePlatform('qq')}
            >
              QQ 音乐巅峰榜
            </button>
          </div>
        </div>

        {loadingHome && shelves.length === 0 ? (
          <div className="pl-empty-state">
            <Loader2 size={24} className="pl-spin" />
            <div>正在加载精选歌单与榜单…</div>
          </div>
        ) : homeError && shelves.length === 0 ? (
          <div className="pl-empty-state">
            <div className="pl-error-text">{homeError}</div>
            <button type="button" className="pl-ghost-pill" onClick={onRefreshHome}>
              重试加载
            </button>
          </div>
        ) : (
          <div className="pl-shelves-stack">
            {visibleShelves.map((shelf) => (
              <section key={shelf.id} className="pl-shelf">
                <div className="pl-shelf-head">
                  <h2>{shelf.title}</h2>
                  {shelf.subtitle && <span>{shelf.subtitle}</span>}
                </div>

                {shelf.layout === 'tracks' && shelf.tracks ? (
                  <div className="pl-track-grid">
                    {shelf.tracks.map((tr, idx) => renderTrackRow(tr, idx, shelf.tracks || []))}
                  </div>
                ) : (
                  <HorizontalShelfRow className={shelf.layout === 'hero' ? 'pl-hero-row' : 'pl-card-row'}>
                    {(shelf.items || []).map((item) =>
                      renderCard(item, shelf.layout === 'hero' ? 'hero' : 'square')
                    )}
                  </HorizontalShelfRow>
                )}
              </section>
            ))}
          </div>
        )}
      </div>
    );
  }
);

CatalogBrowser.displayName = 'CatalogBrowser';
