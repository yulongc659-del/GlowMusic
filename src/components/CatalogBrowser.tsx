import React, { useState } from 'react';
import {
  ArrowLeft,
  Check,
  Clock,
  Disc3,
  ExternalLink,
  Heart,
  ListMusic,
  ListPlus,
  Loader2,
  Music2,
  Play,
  Plus,
  Radio,
  RefreshCw,
  Search,
  Sparkles,
  Star,
  Upload,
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

export type ShellTab = 'home' | 'discover' | 'library' | 'search' | 'detail' | 'settings';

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
  onDropFiles: (files: FileList) => void;
}

function fmtDur(sec: number): string {
  const s = Math.max(0, Math.floor(sec || 0));
  if (!s) return '--:--';
  const m = Math.floor(s / 60);
  const r = s % 60;
  return `${m}:${String(r).padStart(2, '0')}`;
}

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

export const CatalogBrowser: React.FC<CatalogBrowserProps> = React.memo(
  ({
    tab,
    activeBackend,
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
    onSelectBackend,
    onSwitchBrowsePlatform,
    onChangeSearchFilter,
    onOpenInAppleMusic,
    onRefreshHome,
    onOpenCard,
    onBackFromDetail,
    onPlayCatalogTrack,
    onPlayNext,
    onToggleFavoriteItem,
    onToggleLocalLibraryItem,
    onPlayLibraryItem,
    onSelectLocalTrack,
    onOpenLyricsView,
    onToggleLiveSync,
    onOpenSettings,
    onDropFiles,
  }) => {
    const fileInputRef = React.useRef<HTMLInputElement | null>(null);
    const [activeSyncPlatform, setActiveSyncPlatform] = useState<SyncPlatform>('netease');
    const [expandedSyncList, setExpandedSyncList] = useState<boolean>(false);
    const [showAllSearchSongs, setShowAllSearchSongs] = React.useState(false);

    React.useEffect(() => {
      setShowAllSearchSongs(false);
    }, [searchQuery, searchFilter]);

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
              <span className="pl-track-name" title={tr.title}>
                {tr.title}
              </span>
            </div>
            <div className="pl-track-sub" title={`${tr.artist}${tr.album ? ` · ${tr.album}` : ''}`}>
              {layout === 'compact' && showSourceBadge && (
                <span className={`pl-trait-badge ${srcTag.cls}`}>{srcTag.text}</span>
              )}
              {layout === 'compact' && primaryTrait && <TraitBadge trait={primaryTrait} />}
              <span className="pl-track-sub-text">
                {tr.artist}
                {layout === 'compact' && tr.album ? ` · ${tr.album}` : ''}
              </span>
            </div>
          </div>

          {layout === 'table' && (
            <div className="pl-track-album" title={tr.album || ''}>
              {tr.album || '—'}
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
              <span className="pl-track-name" title={item.title}>
                {item.title}
              </span>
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
                    {detail.backend === 'qq' ? 'QQ 音乐' : '网易云音乐'}
                  </span>
                  <h1 className="pl-detail-title">{detail.title}</h1>
                  <div className="pl-detail-sub">{detail.subtitle}</div>
                  {detail.description && (
                    <p className="pl-detail-desc">{detail.description}</p>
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
        itunes: searchResult?.byPlatform?.itunes?.songs?.length ?? (searchResult?.backend === 'itunes' ? searchResult.songs.length : 0),
      };

      const sourceLabelMap: Record<SearchSourceFilter, string> = {
        all: '全平台聚合（QQ 音乐 · 网易云 · Apple Music）',
        netease: '网易云音乐',
        qq: 'QQ 音乐',
        itunes: 'Apple Music 曲库',
      };

      return (
        <div className="pl-content-scroll">
          <div className="pl-page-header">
            <div>
              <h1 className="pl-page-title">搜索结果</h1>
              <div className="pl-page-sub">
                {searchQuery
                  ? `关键词 “${searchQuery}” · ${sourceLabelMap[searchFilter]}`
                  : '在左侧搜索栏输入歌名、艺人或专辑，支持全平台聚合搜索'}
              </div>
            </div>

            <div className="pl-header-actions">
              <div className="pl-backend-switcher" role="tablist" aria-label="切换搜索平台">
                {(
                  [
                    { id: 'all', label: '全部聚合', count: counts.all },
                    { id: 'qq', label: 'QQ 音乐', count: counts.qq },
                    { id: 'netease', label: '网易云', count: counts.netease },
                    { id: 'itunes', label: 'Apple Music', count: counts.itunes },
                  ] as const
                ).map((item) => (
                  <button
                    key={item.id}
                    type="button"
                    className={`pl-seg-pill ${searchFilter === item.id ? 'active' : ''}`}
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
          </div>

          {playbackHint && <div className="pl-toast-bar">{playbackHint}</div>}

          {searchFilter === 'itunes' && searchQuery && !searching && (
            <div className="pl-search-tip-bar">
              <span>
                点击 Apple Music 歌曲将直接通过本机 Apple Music 客户端无损点播并同步逐字歌词（请确保设置页「内容地区」与你的账号地区一致，如美区选 US）；行尾无线电图标可按需跨源播网易云/QQ。
              </span>
            </div>
          )}

          {searching ? (
            <div className="pl-empty-state">
              <Loader2 size={24} className="pl-spin" />
              <div>正在全平台并行检索（QQ 音乐 · 网易云 · Apple Music）…</div>
            </div>
          ) : !searchQuery ? (
            <div className="pl-empty-state">
              <Search size={28} opacity={0.45} />
              <div>输入任意歌曲、歌手或专辑名即可一次检索全平台并无缝播放</div>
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
                            {topHit.artist}
                            {topHit.album ? ` · ${topHit.album}` : ''}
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
                  <div className="pl-card-row">
                    {playlists.map((c) => renderCard(c, 'square'))}
                  </div>
                </section>
              )}

              {albums.length > 0 && (
                <section className="pl-shelf">
                  <div className="pl-shelf-head">
                    <h2>专辑</h2>
                    <span>{albums.length} 张专辑</span>
                  </div>
                  <div className="pl-card-row">
                    {albums.map((c) => renderCard(c, 'square'))}
                  </div>
                </section>
              )}

              {artists.length > 0 && (
                <section className="pl-shelf">
                  <div className="pl-shelf-head">
                    <h2>艺人</h2>
                    <span>{artists.length} 位艺人</span>
                  </div>
                  <div className="pl-card-row">
                    {artists.map((c) => renderCard(c, 'square'))}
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

          <section className="pl-shelf">
            <div className="pl-shelf-head">
              <h2>内置逐字引擎测试曲库 & 本地曲目</h2>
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
            <div className="pl-page-sub">
              {activeBackend === 'smtc'
                ? 'Apple Music 无损联动模式 · 同步官方客户端并畅享 WebGL2 逐字歌词'
                : activeBackend === 'qq'
                  ? 'QQ 音乐在线曲库 · 巅峰榜、推荐歌单与 QRC 逐字直连'
                  : '网易云音乐在线曲库 · 每日推荐、官方榜单与 YRC 逐字直连'}
            </div>
          </div>

          <div className="pl-header-actions">
            <div className="pl-backend-switcher" role="tablist" aria-label="切换音乐平台">
              <button
                type="button"
                className={`pl-seg-pill ${activeBackend === 'smtc' ? 'active' : ''}`}
                onClick={() => onSelectBackend('smtc')}
              >
                Apple Music 联动
              </button>
              <button
                type="button"
                className={`pl-seg-pill ${activeBackend === 'netease' ? 'active' : ''}`}
                onClick={() => onSelectBackend('netease')}
              >
                网易云音乐
              </button>
              <button
                type="button"
                className={`pl-seg-pill ${activeBackend === 'qq' ? 'active' : ''}`}
                onClick={() => onSelectBackend('qq')}
              >
                QQ 音乐
              </button>
            </div>
            <button
              type="button"
              className="pl-icon-pill"
              onClick={onRefreshHome}
              title="刷新推荐内容"
            >
              <RefreshCw size={14} className={loadingHome ? 'pl-spin' : ''} />
            </button>
          </div>
        </div>

        {playbackHint && <div className="pl-toast-bar">{playbackHint}</div>}

        {/* Apple Music Windows SMTC Live Hero Banner */}
        <div className={`pl-smtc-banner ${liveStatus.enabled && liveStatus.hasSession ? 'live' : ''}`}>
          <div className="pl-smtc-left">
            {liveStatus.enabled && liveStatus.hasSession && liveTrack?.coverDataUrl ? (
              <img className="pl-smtc-art" src={liveTrack.coverDataUrl} alt={liveTrack.title} />
            ) : (
              <div className="pl-smtc-icon-box">
                <Radio size={22} />
              </div>
            )}
            <div className="pl-smtc-copy">
              <div className="pl-smtc-kicker">
                <span
                  className={`live-dot ${
                    liveStatus.enabled
                      ? liveStatus.hasSession
                        ? 'online'
                        : 'waiting'
                      : ''
                  }`}
                />
                <span>
                  {liveStatus.enabled
                    ? liveStatus.hasSession
                      ? `正在联动 · ${liveStatus.appLabel} 无损音频`
                      : 'SMTC 联动已开启 · 等待本机 Apple Music 播放'
                    : 'Windows Apple Music 无损直连 (SMTC)'}
                </span>
              </div>
              <div className="pl-smtc-title">
                {liveStatus.enabled && liveStatus.hasSession && liveTrack
                  ? `${liveTrack.title} — ${liveTrack.artist}`
                  : '保留官方 Apple Music 无损音质，接管逐字动态歌词'}
              </div>
              <div className="pl-smtc-sub">
                {liveStatus.enabled && liveStatus.hasSession
                  ? liveStatus.lyricSource
                    ? `当前词源：${liveStatus.lyricSource}`
                    : '正在自动匹配多源逐字歌词与跨源中文翻译…'
                  : '开启后自动读取 Windows Apple Music 正在播放曲目、封面流光与高精度进度'}
              </div>
            </div>
          </div>

          <div className="pl-smtc-actions">
            <button
              type="button"
              className={`pl-ghost-pill ${liveStatus.enabled ? 'active-green' : ''}`}
              onClick={onToggleLiveSync}
            >
              <Radio size={14} />
              <span>{liveStatus.enabled ? '联动中' : '开启联动'}</span>
            </button>
            <button type="button" className="pl-accent-btn" onClick={onOpenLyricsView}>
              <ExternalLink size={14} />
              <span>展开双栏歌词</span>
            </button>
          </div>
        </div>

        {/* When in SMTC mode, let user browse NetEase or QQ editorial shelves right below */}
        {activeBackend === 'smtc' && (
          <div className="pl-browse-subbar">
            <span className="pl-browse-sublabel">在线曲库探索</span>
            <div className="pl-browse-subtabs">
              <button
                type="button"
                className={`pl-mini-chip ${browsePlatform === 'netease' ? 'active' : ''}`}
                onClick={() => onSwitchBrowsePlatform('netease')}
              >
                网易云精选
              </button>
              <button
                type="button"
                className={`pl-mini-chip ${browsePlatform === 'qq' ? 'active' : ''}`}
                onClick={() => onSwitchBrowsePlatform('qq')}
              >
                QQ 音乐巅峰榜
              </button>
            </div>
          </div>
        )}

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
                  <div className={shelf.layout === 'hero' ? 'pl-hero-row' : 'pl-card-row'}>
                    {(shelf.items || []).map((item) =>
                      renderCard(item, shelf.layout === 'hero' ? 'hero' : 'square')
                    )}
                  </div>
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
