import React, { useEffect, useState } from 'react';
import {
  ChevronDown,
  ChevronRight,
  Clock,
  Headphones,
  Heart,
  History,
  Home,
  ListMusic,
  PanelLeftClose,
  PanelLeftOpen,
  Search,
  Settings,
  SlidersHorizontal,
  Star,
} from 'lucide-react';
import type { EngineConfig } from '../core/config';
import type { LiveSyncStatus, RepeatMode } from '../core/liveSync';
import type { ManualGlowLine, ManualGlowMark } from '../core/lyrics/manualGlow';
import type { LyricTrack } from '../core/lyrics/types';
import {
  type AccountsState,
  type AppSettings,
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
import { AlbumDetailView, type AlbumRouteTarget } from './AlbumDetailView';
import { ArtistDetailView, type ArtistRouteTarget } from './ArtistDetailView';
import { CatalogBrowser, type ShellTab } from './CatalogBrowser';
import { ErrorBoundary } from './ErrorBoundary';
import { MiniPlayerPill, type MiniPlayerPillHandle } from './MiniPlayerPill';
import { SettingsView } from './SettingsView';
import { TuningPage } from './TuningPage';

interface PlayerShellProps {
  tab: ShellTab;
  settings: AppSettings;
  accounts: AccountsState;
  liveStatus: LiveSyncStatus;
  liveTrack: LyricTrack | null;
  displayedTrack: LyricTrack;
  isPlaying: boolean;
  streamQualityLabel?: string;
  showTranslation: boolean;
  browsePlatform: 'netease' | 'qq';
  shelves: CatalogShelf[];
  loadingHome: boolean;
  homeError: string;
  userPlaylists: { netease: CatalogCard[]; qq: CatalogCard[] };
  platformLibraries?: PlatformLibrariesMap;
  refreshingPlatforms?: boolean;
  localTracks: LyricTrack[];
  favorites: LibraryTrackItem[];
  starredKeys?: string[];
  recentTracks: LibraryTrackItem[];
  detail: CatalogDetail | null;
  loadingDetail: boolean;
  detailError: string;
  artistTarget?: ArtistRouteTarget | null;
  albumTarget?: AlbumRouteTarget | null;
  searchQuery: string;
  searchFilter: SearchSourceFilter;
  searchResult: CatalogSearchResult | null;
  searching: boolean;
  playbackHint: string;
  miniPillRef: React.RefObject<MiniPlayerPillHandle | null>;
  sheetOpenOrTransitioning?: boolean;
  volume: number;
  muted: boolean;
  isFavorited: boolean;
  shuffleEnabled: boolean;
  repeatMode: RepeatMode;
  queueCount: number;
  queueOpen: boolean;
  // Tuning page props (dedicated full page matching iPad v4.0.1)
  engineConfig?: EngineConfig;
  activeLocalTrackId?: string;
  manualGlowTrackKey?: string;
  manualGlowLines?: ReadonlyMap<string, ManualGlowLine>;
  manualGlowMarks?: readonly ManualGlowMark[];
  dropHint?: string | null;
  diagnosticSlot?: React.ReactNode;
  onChangeEngineConfig?: (patch: Partial<EngineConfig>) => void;
  onResetEngineConfig?: () => void;
  onChangeLyricOffset?: (offsetSec: number) => void;
  onRefetchLiveLyrics?: () => void;
  onManualGlowMark?: (mark: ManualGlowMark, enabled: boolean) => void;
  onOpenManualGlowModal?: () => void;
  isTrackFavorited: (track: { id?: string; rawId?: string; title?: string; artist?: string; backend?: string }) => boolean;
  isTrackInLocalLibrary?: (track: { id?: string; title?: string; artist?: string; backend?: string }) => boolean;
  onChangeTab: (tab: ShellTab) => void;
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
  onSelectBackend: (b: MusicBackend) => void;
  onSwitchBrowsePlatform: (p: 'netease' | 'qq') => void;
  onRefreshHome: () => void;
  onOpenCard: (card: CatalogCard) => void;
  onBackFromDetail: () => void;
  onOpenArtist?: (target: ArtistRouteTarget) => void;
  onOpenAlbum?: (target: AlbumRouteTarget) => void;
  onBackFromProfile?: () => void;
  onAddAlbumToQueue?: (tracks: CatalogTrack[], albumTitle: string) => void;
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
  onTogglePlay: () => void;
  onPrevTrack: () => void;
  onNextTrack: () => void;
  onSeek: (sec: number) => void;
  onChangeVolume: (vol: number) => void;
  onToggleMute: () => void;
  onToggleFavorite: () => void;
  onToggleShuffle: () => void;
  onCycleRepeat: () => void;
  onToggleQueue: () => void;
  onOpenLyricsView: () => void;
  onOpenStageMode: (mode: 'dual') => void;
  onToggleLiveSync: () => void;
  onToggleShowTranslation: () => void;
  onUpdateSettings: (patch: Partial<AppSettings>) => Promise<void>;
  onRefreshAccounts: () => Promise<void>;
  onRefreshLibrary: () => Promise<void>;
  onRefreshPlatformLibraries?: (platform?: SyncPlatform, force?: boolean) => Promise<void>;
  onDropFiles: (files: FileList) => void;
}

export const PlayerShell: React.FC<PlayerShellProps> = ({
  tab,
  settings,
  accounts,
  liveStatus,
  liveTrack,
  displayedTrack,
  isPlaying,
  streamQualityLabel,
  showTranslation,
  browsePlatform,
  shelves,
  loadingHome,
  homeError,
  userPlaylists,
  platformLibraries,
  refreshingPlatforms,
  localTracks,
  favorites,
  starredKeys = [],
  recentTracks,
  detail,
  loadingDetail,
  detailError,
  artistTarget = null,
  albumTarget = null,
  searchQuery,
  searchFilter,
  searchResult,
  searching,
  playbackHint,
  miniPillRef,
  sheetOpenOrTransitioning = false,
  volume,
  muted,
  isFavorited,
  shuffleEnabled,
  repeatMode,
  queueCount,
  queueOpen,
  engineConfig,
  activeLocalTrackId = '',
  manualGlowTrackKey = '',
  manualGlowLines,
  manualGlowMarks = [],
  dropHint = null,
  diagnosticSlot = null,
  onChangeEngineConfig,
  onResetEngineConfig,
  onChangeLyricOffset,
  onRefetchLiveLyrics,
  onManualGlowMark,
  onOpenManualGlowModal,
  isTrackFavorited,
  isTrackInLocalLibrary,
  onChangeTab,
  onSearchSubmit,
  onChangeSearchFilter,
  onOpenInAppleMusic,
  onSelectBackend,
  onSwitchBrowsePlatform,
  onRefreshHome,
  onOpenCard,
  onBackFromDetail,
  onOpenArtist,
  onOpenAlbum,
  onBackFromProfile,
  onAddAlbumToQueue,
  onPlayCatalogTrack,
  onPlayNext,
  onToggleFavoriteItem,
  onToggleLocalLibraryItem,
  onPlayLibraryItem,
  onSelectLocalTrack,
  onTogglePlay,
  onPrevTrack,
  onNextTrack,
  onSeek,
  onChangeVolume,
  onToggleMute,
  onToggleFavorite,
  onToggleShuffle,
  onCycleRepeat,
  onToggleQueue,
  onOpenLyricsView,
  onOpenStageMode,
  onToggleLiveSync,
  onToggleShowTranslation,
  onUpdateSettings,
  onRefreshAccounts,
  onRefreshLibrary,
  onRefreshPlatformLibraries,
  onDropFiles,
}) => {
  const SIDEBAR_PREF_KEY = 'glow_sidebar_collapsed_v1';
  const [isCompactViewport, setIsCompactViewport] = useState<boolean>(() =>
    typeof window !== 'undefined' ? window.innerWidth <= 960 : false
  );
  const [wideCollapsed, setWideCollapsed] = useState<boolean>(() => {
    try {
      return window.localStorage.getItem(SIDEBAR_PREF_KEY) === '1';
    } catch {
      return false;
    }
  });
  const [compactExpanded, setCompactExpanded] = useState<boolean>(false);
  const [librarySectionOpen, setLibrarySectionOpen] = useState(true);
  const [platformsSectionOpen, setPlatformsSectionOpen] = useState(true);

  useEffect(() => {
    if (typeof window === 'undefined') return;
    const onResize = () => {
      const compact = window.innerWidth <= 960;
      setIsCompactViewport((prev) => {
        if (prev !== compact) {
          setCompactExpanded(false);
        }
        return compact;
      });
    };
    onResize();
    window.addEventListener('resize', onResize);
    return () => window.removeEventListener('resize', onResize);
  }, []);

  const collapsed = isCompactViewport ? !compactExpanded : wideCollapsed;

  const handleToggleSidebar = () => {
    if (isCompactViewport) {
      setCompactExpanded((v) => !v);
    } else {
      setWideCollapsed((v) => {
        const next = !v;
        try {
          window.localStorage.setItem(SIDEBAR_PREF_KEY, next ? '1' : '0');
        } catch {}
        return next;
      });
    }
  };

  const anyAccountLoggedIn = Boolean(
    accounts.netease.loggedIn || accounts.qq.loggedIn || accounts.kugou?.loggedIn
  );

  const isImmersiveProfileRoute =
    (tab === 'artist' && Boolean(artistTarget)) || (tab === 'album' && Boolean(albumTarget));

  return (
    <div
      className={`player-shell ipad-light-shell ${collapsed ? 'sidebar-collapsed' : ''} ${
        isImmersiveProfileRoute ? 'is-immersive-route' : ''
      }`}
    >
      {/* 1:1 iPad Collapsible Light Sidebar */}
      <aside className="pl-sidebar">
        <div className="pl-sidebar-top">
          {!collapsed && <span className="pl-brand-wordmark">Glow Music</span>}
          <button
            type="button"
            className="pl-collapse-btn"
            onClick={handleToggleSidebar}
            title={collapsed ? '展开侧边栏' : '收起侧边栏'}
            aria-label={collapsed ? '展开侧边栏' : '收起侧边栏'}
          >
            {collapsed ? <PanelLeftOpen size={17} /> : <PanelLeftClose size={17} />}
          </button>
        </div>

        <nav className="pl-nav-scroll" aria-label="主导航">
          {/* Primary 3 iPad tabs: 搜索 / 主页 / 调参 */}
          <div className="pl-nav-group">
            <button
              type="button"
              className={`pl-nav-item ${tab === 'search' ? 'active' : ''}`}
              onClick={() => onChangeTab('search')}
              title="搜索"
            >
              <Search size={18} className="pl-nav-icon" />
              {!collapsed && <span>搜索</span>}
            </button>

            <button
              type="button"
              className={`pl-nav-item ${tab === 'home' ? 'active' : ''}`}
              onClick={() => onChangeTab('home')}
              title="主页"
            >
              <Home size={18} className="pl-nav-icon" />
              {!collapsed && <span>主页</span>}
            </button>

            <button
              type="button"
              className={`pl-nav-item ${tab === 'tuning' ? 'active' : ''}`}
              onClick={() => onChangeTab('tuning')}
              title="调参"
            >
              <SlidersHorizontal size={18} className="pl-nav-icon" />
              {!collapsed && <span>调参</span>}
            </button>
          </div>

          {/* Collapsible Section: 资料库 */}
          <div className="pl-nav-group section-group">
            {!collapsed && (
              <button
                type="button"
                className="pl-section-toggle"
                onClick={() => setLibrarySectionOpen((v) => !v)}
                aria-expanded={librarySectionOpen}
              >
                <span>资料库</span>
                {librarySectionOpen ? <ChevronDown size={14} /> : <ChevronRight size={14} />}
              </button>
            )}
            {(collapsed || librarySectionOpen) && (
              <>
                <button
                  type="button"
                  className={`pl-nav-item ${tab === 'recently-added' || tab === 'library' ? 'active' : ''}`}
                  onClick={() => onChangeTab('recently-added')}
                  title="最近添加"
                >
                  <Clock size={18} className="pl-nav-icon" />
                  {!collapsed && <span>最近添加</span>}
                </button>
                <button
                  type="button"
                  className={`pl-nav-item ${tab === 'recently-played' ? 'active' : ''}`}
                  onClick={() => onChangeTab('recently-played')}
                  title="最近播放"
                >
                  <History size={18} className="pl-nav-icon" />
                  {!collapsed && <span>最近播放</span>}
                </button>
                <button
                  type="button"
                  className={`pl-nav-item ${tab === 'favorites' ? 'active' : ''}`}
                  onClick={() => onChangeTab('favorites')}
                  title="喜爱歌曲"
                >
                  <Star size={18} className="pl-nav-icon" fill="currentColor" />
                  {!collapsed && <span>喜爱歌曲</span>}
                </button>
              </>
            )}
          </div>

          {/* Collapsible Section: 平台歌单 */}
          <div className="pl-nav-group section-group">
            {!collapsed && (
              <button
                type="button"
                className="pl-section-toggle"
                onClick={() => setPlatformsSectionOpen((v) => !v)}
                aria-expanded={platformsSectionOpen}
              >
                <span>平台歌单</span>
                {platformsSectionOpen ? <ChevronDown size={14} /> : <ChevronRight size={14} />}
              </button>
            )}
            {(collapsed || platformsSectionOpen) && (
              <>
                <button
                  type="button"
                  className={`pl-nav-item ${tab === 'platform-netease' ? 'active' : ''}`}
                  onClick={() => onChangeTab('platform-netease')}
                  title="网易云"
                >
                  <Heart size={18} className="pl-nav-icon" fill="currentColor" />
                  {!collapsed && <span>网易云</span>}
                  {!collapsed && accounts.netease.loggedIn && (
                    <span className="pl-nav-count">
                      {platformLibraries?.netease?.snapshot?.likedTracks?.length ?? ''}
                    </span>
                  )}
                </button>

                <button
                  type="button"
                  className={`pl-nav-item ${tab === 'platform-qq' ? 'active' : ''}`}
                  onClick={() => onChangeTab('platform-qq')}
                  title="QQ 音乐"
                >
                  <ListMusic size={18} className="pl-nav-icon" />
                  {!collapsed && <span>QQ 音乐</span>}
                  {!collapsed && accounts.qq.loggedIn && (
                    <span className="pl-nav-count">
                      {platformLibraries?.qq?.snapshot?.likedTracks?.length ?? ''}
                    </span>
                  )}
                </button>

                <button
                  type="button"
                  className={`pl-nav-item ${tab === 'platform-kugou' ? 'active' : ''}`}
                  onClick={() => onChangeTab('platform-kugou')}
                  title="酷狗"
                >
                  <Headphones size={18} className="pl-nav-icon" />
                  {!collapsed && <span>酷狗</span>}
                  {!collapsed && accounts.kugou?.loggedIn && (
                    <span className="pl-nav-count">
                      {platformLibraries?.kugou?.snapshot?.likedTracks?.length ?? ''}
                    </span>
                  )}
                </button>
              </>
            )}
          </div>
        </nav>

        <div className="pl-sidebar-footer">
          <button
            type="button"
            className={`pl-nav-item pl-sidebar-settings-btn ${tab === 'settings' ? 'active' : ''}`}
            onClick={() => onChangeTab('settings')}
            title="设置与账号管理"
            aria-label="设置"
          >
            <Settings size={18} className="pl-nav-icon" />
            {!collapsed && <span>设置</span>}
            {anyAccountLoggedIn && (
              <span
                className="pl-sidebar-settings-dot"
                title="已登录音乐平台账号"
                aria-hidden="true"
              />
            )}
          </button>
        </div>
      </aside>

      {/* Main Content Area + Floating Light Frosted Mini Player Capsule */}
      <main className="pl-main-area">
        <ErrorBoundary
          compact
          resetKey={`${tab}|${artistTarget?.backend || ''}:${artistTarget?.id || artistTarget?.name || ''}|${albumTarget?.backend || ''}:${albumTarget?.id || albumTarget?.title || ''}|${detail?.id || ''}`}
          title="该页面暂时无法显示"
          description="接口返回了异常数据结构或渲染失败，音频播放与侧边栏不受影响。"
          onRetry={tab === 'home' ? onRefreshHome : undefined}
        >
        {tab === 'artist' && artistTarget ? (
          <ArtistDetailView
            target={artistTarget}
            storefront={settings.storefront}
            currentTrackId={displayedTrack.id}
            isPlaying={isPlaying}
            playbackHint={playbackHint}
            isTrackFavorited={isTrackFavorited}
            onBack={() => (onBackFromProfile ? onBackFromProfile() : onBackFromDetail())}
            onPlayTrack={(tr, q) => onPlayCatalogTrack(tr, q)}
            onPlayNext={onPlayNext}
            onToggleFavoriteItem={onToggleFavoriteItem}
            onOpenAlbum={(alb) => onOpenAlbum?.(alb)}
          />
        ) : tab === 'album' && albumTarget ? (
          <AlbumDetailView
            target={albumTarget}
            storefront={settings.storefront}
            currentTrackId={displayedTrack.id}
            isPlaying={isPlaying}
            playbackHint={playbackHint}
            isTrackFavorited={isTrackFavorited}
            isTrackInLocalLibrary={isTrackInLocalLibrary}
            onBack={() => (onBackFromProfile ? onBackFromProfile() : onBackFromDetail())}
            onPlayTrack={(tr, q) => onPlayCatalogTrack(tr, q)}
            onPlayNext={onPlayNext}
            onAddAlbumToQueue={(trs, title) => onAddAlbumToQueue?.(trs, title)}
            onToggleFavoriteItem={onToggleFavoriteItem}
            onToggleLocalLibraryItem={onToggleLocalLibraryItem}
            onOpenArtist={(art) => onOpenArtist?.(art)}
          />
        ) : tab === 'settings' ? (
          <SettingsView
            settings={settings}
            accounts={accounts}
            showTranslation={showTranslation}
            favoritesCount={favorites.length}
            recentCount={recentTracks.length}
            platformLibraries={platformLibraries}
            refreshingPlatforms={refreshingPlatforms}
            playbackHint={playbackHint}
            onUpdateSettings={onUpdateSettings}
            onToggleShowTranslation={onToggleShowTranslation}
            onRefreshAccounts={onRefreshAccounts}
            onRefreshLibrary={onRefreshLibrary}
            onRefreshPlatformLibraries={onRefreshPlatformLibraries}
            onOpenStageMode={onOpenStageMode}
          />
        ) : tab === 'tuning' && engineConfig && onChangeEngineConfig && onResetEngineConfig ? (
          <TuningPage
            config={engineConfig}
            showTranslation={showTranslation}
            liveStatus={liveStatus}
            tracks={localTracks}
            activeTrackId={activeLocalTrackId}
            manualGlowTrackKey={manualGlowTrackKey}
            manualGlowLines={manualGlowLines ?? new Map()}
            manualGlowMarks={manualGlowMarks}
            dropHint={dropHint}
            diagnosticSlot={diagnosticSlot}
            onChangeConfig={onChangeEngineConfig}
            onResetConfig={onResetEngineConfig}
            onToggleShowTranslation={onToggleShowTranslation}
            onChangeLyricOffset={(sec) => onChangeLyricOffset?.(sec)}
            onToggleLiveSync={onToggleLiveSync}
            onRefetchLiveLyrics={() => onRefetchLiveLyrics?.()}
            onSelectTrack={onSelectLocalTrack}
            onDropFiles={onDropFiles}
            onManualGlowMark={(m, en) => onManualGlowMark?.(m, en)}
            onOpenManualGlowModal={onOpenManualGlowModal}
            onOpenLyricsPreview={onOpenLyricsView}
            onOpenSettings={() => onChangeTab('settings')}
          />
        ) : (
          <CatalogBrowser
            tab={tab}
            activeBackend={settings.activeBackend}
            browsePlatform={browsePlatform}
            accounts={accounts}
            liveStatus={liveStatus}
            liveTrack={liveTrack}
            currentTrackId={displayedTrack.id}
            isPlaying={isPlaying}
            shelves={shelves}
            loadingHome={loadingHome}
            homeError={homeError}
            userPlaylists={userPlaylists}
            platformLibraries={platformLibraries}
            refreshingPlatforms={refreshingPlatforms}
            onRefreshPlatformLibraries={onRefreshPlatformLibraries}
            localTracks={localTracks}
            favorites={favorites}
            starredKeys={starredKeys}
            recentTracks={recentTracks}
            detail={detail}
            loadingDetail={loadingDetail}
            detailError={detailError}
            searchQuery={searchQuery}
            searchFilter={searchFilter}
            searchResult={searchResult}
            searching={searching}
            playbackHint={playbackHint}
            isTrackFavorited={isTrackFavorited}
            isTrackInLocalLibrary={isTrackInLocalLibrary}
            onSelectBackend={onSelectBackend}
            onSwitchBrowsePlatform={onSwitchBrowsePlatform}
            onSearchSubmit={onSearchSubmit}
            onChangeSearchFilter={onChangeSearchFilter}
            onOpenInAppleMusic={onOpenInAppleMusic}
            onRefreshHome={onRefreshHome}
            onOpenCard={onOpenCard}
            onBackFromDetail={onBackFromDetail}
            onOpenArtist={onOpenArtist}
            onOpenAlbum={onOpenAlbum}
            onPlayCatalogTrack={onPlayCatalogTrack}
            onPlayNext={onPlayNext}
            onToggleFavoriteItem={onToggleFavoriteItem}
            onToggleLocalLibraryItem={onToggleLocalLibraryItem}
            onPlayLibraryItem={onPlayLibraryItem}
            onSelectLocalTrack={onSelectLocalTrack}
            onOpenLyricsView={onOpenLyricsView}
            onToggleLiveSync={onToggleLiveSync}
            onOpenSettings={() => onChangeTab('settings')}
            onOpenSearchTab={() => onChangeTab('search')}
            onDropFiles={onDropFiles}
          />
        )}
        </ErrorBoundary>

        <MiniPlayerPill
          ref={miniPillRef}
          track={displayedTrack}
          isPlaying={isPlaying}
          liveStatus={liveStatus}
          streamQualityLabel={streamQualityLabel}
          hiddenForSheet={sheetOpenOrTransitioning}
          volume={volume}
          muted={muted}
          isFavorited={isFavorited}
          shuffleEnabled={shuffleEnabled}
          repeatMode={repeatMode}
          queueCount={queueCount}
          queueOpen={queueOpen}
          onTogglePlay={onTogglePlay}
          onPrevTrack={onPrevTrack}
          onNextTrack={onNextTrack}
          onSeek={onSeek}
          onChangeVolume={onChangeVolume}
          onToggleMute={onToggleMute}
          onToggleFavorite={onToggleFavorite}
          onToggleShuffle={onToggleShuffle}
          onCycleRepeat={onCycleRepeat}
          onToggleQueue={onToggleQueue}
          onOpenLyrics={onOpenLyricsView}
          onToggleLabDrawer={() => {
            if (tab === 'tuning') onOpenLyricsView();
            else onChangeTab('tuning');
          }}
        />
      </main>
    </div>
  );
};
