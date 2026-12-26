import React, { useState } from 'react';
import {
  Compass,
  Home,
  Library,
  ListMusic,
  MessageSquareQuote,
  PanelLeftClose,
  PanelLeftOpen,
  Search,
  Settings,
  SlidersHorizontal,
  X,
} from 'lucide-react';
import type { LiveSyncStatus, RepeatMode } from '../core/liveSync';
import type { LyricTrack } from '../core/lyrics/types';
import {
  getArtworkProxyUrl,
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
import { CatalogBrowser, type ShellTab } from './CatalogBrowser';
import { MiniPlayerPill, type MiniPlayerPillHandle } from './MiniPlayerPill';
import { SettingsView } from './SettingsView';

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
  recentTracks: LibraryTrackItem[];
  detail: CatalogDetail | null;
  loadingDetail: boolean;
  detailError: string;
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
  isTrackFavorited: (track: { id?: string; title?: string; artist?: string; backend?: string }) => boolean;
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
  onOpenStageMode: (mode: 'dual' | 'phone' | 'lab') => void;
  onToggleLabDrawer: () => void;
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
  recentTracks,
  detail,
  loadingDetail,
  detailError,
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
  onToggleLabDrawer,
  onToggleLiveSync,
  onToggleShowTranslation,
  onUpdateSettings,
  onRefreshAccounts,
  onRefreshLibrary,
  onRefreshPlatformLibraries,
  onDropFiles,
}) => {
  const [collapsed, setCollapsed] = useState(false);
  const [searchDraft, setSearchDraft] = useState(searchQuery);

  const pinnedPlaylists = [
    ...(userPlaylists.netease || []).slice(0, 6),
    ...(userPlaylists.qq || []).slice(0, 4),
  ];

  const activeAccountLabel =
    settings.activeBackend === 'netease'
      ? accounts.netease.loggedIn
        ? accounts.netease.nickname
        : '网易云 · 游客'
      : settings.activeBackend === 'qq'
        ? accounts.qq.loggedIn
          ? accounts.qq.nickname
          : 'QQ 音乐 · 游客'
        : `Apple Music (${settings.storefront.toUpperCase()})`;

  const activeAvatar =
    settings.activeBackend === 'netease'
      ? accounts.netease.avatarUrl
      : settings.activeBackend === 'qq'
        ? accounts.qq.avatarUrl
        : '';

  return (
    <div className={`player-shell ${collapsed ? 'sidebar-collapsed' : ''}`}>
      {/* Left Collapsible Navigation Rail (AM Light inspired) */}
      <aside className="pl-sidebar">
        <div className="pl-sidebar-top">
          {!collapsed && (
            <div className="pl-brand">
              <span className="pl-brand-dot" />
              <span className="pl-brand-name">Glow Music</span>
            </div>
          )}
          <button
            type="button"
            className="pl-collapse-btn"
            onClick={() => setCollapsed((v) => !v)}
            title={collapsed ? '展开侧边栏' : '收起侧边栏'}
          >
            {collapsed ? <PanelLeftOpen size={16} /> : <PanelLeftClose size={16} />}
          </button>
        </div>

        {!collapsed && (
          <form
            className="pl-search-box"
            onSubmit={(e) => {
              e.preventDefault();
              onSearchSubmit(searchDraft.trim());
            }}
          >
            <Search size={14} className="pl-search-icon" />
            <input
              type="text"
              className="pl-search-input"
              placeholder="搜全平台歌曲 / 艺人…"
              value={searchDraft}
              onChange={(e) => setSearchDraft(e.target.value)}
            />
            {searchDraft && (
              <button
                type="button"
                className="pl-search-clear"
                onClick={() => {
                  setSearchDraft('');
                  if (tab === 'search') onChangeTab('home');
                }}
                aria-label="清空搜索"
              >
                <X size={12} />
              </button>
            )}
          </form>
        )}

        <nav className="pl-nav-scroll">
          <div className="pl-nav-group">
            <button
              type="button"
              className={`pl-nav-item ${tab === 'home' ? 'active' : ''}`}
              onClick={() => onChangeTab('home')}
              title="主页"
            >
              <Home size={16} />
              {!collapsed && <span>主页</span>}
            </button>
            <button
              type="button"
              className={`pl-nav-item ${tab === 'discover' ? 'active' : ''}`}
              onClick={() => onChangeTab('discover')}
              title="新发现与榜单"
            >
              <Compass size={16} />
              {!collapsed && <span>新发现</span>}
            </button>
            <button
              type="button"
              className="pl-nav-item"
              onClick={onOpenLyricsView}
              title="进入沉浸双栏 WebGL2 歌词舞台"
            >
              <MessageSquareQuote size={16} />
              {!collapsed && <span>逐字歌词舞台</span>}
            </button>
            <button
              type="button"
              className={`pl-nav-item ${tab === 'library' ? 'active' : ''}`}
              onClick={() => onChangeTab('library')}
              title="我的资料库与歌单"
            >
              <Library size={16} />
              {!collapsed && <span>资料库</span>}
            </button>
            <button
              type="button"
              className="pl-nav-item"
              onClick={onToggleLabDrawer}
              title="打开歌词物理与视觉调参抽屉"
            >
              <SlidersHorizontal size={16} />
              {!collapsed && <span>引擎调参</span>}
            </button>
          </div>

          {!collapsed && pinnedPlaylists.length > 0 && (
            <div className="pl-nav-group playlists">
              <div className="pl-nav-section-label">播放列表</div>
              {pinnedPlaylists.map((pl) => {
                const isActive = tab === 'detail' && detail?.id === pl.id;
                return (
                  <button
                    key={`${pl.backend}-${pl.id}`}
                    type="button"
                    className={`pl-sidebar-pl ${isActive ? 'active' : ''}`}
                    onClick={() => onOpenCard(pl)}
                    title={pl.title}
                  >
                    {pl.artworkUrl ? (
                      <img
                        className="pl-sidebar-pl-art"
                        src={getArtworkProxyUrl(pl.artworkUrl)}
                        alt={pl.title}
                      />
                    ) : (
                      <span className="pl-sidebar-pl-art placeholder">
                        <ListMusic size={12} />
                      </span>
                    )}
                    <span className="pl-sidebar-pl-title">{pl.title}</span>
                  </button>
                );
              })}
            </div>
          )}
        </nav>

        <div className="pl-sidebar-footer">
          <button
            type="button"
            className={`pl-account-btn ${tab === 'settings' ? 'active' : ''}`}
            onClick={() => onChangeTab('settings')}
            title="账号与播放设置"
          >
            {activeAvatar ? (
              <img
                className="pl-account-avatar"
                src={getArtworkProxyUrl(activeAvatar)}
                alt={activeAccountLabel}
              />
            ) : (
              <span className="pl-account-avatar placeholder">
                {settings.activeBackend === 'netease'
                  ? '网'
                  : settings.activeBackend === 'qq'
                    ? 'Q'
                    : ''}
              </span>
            )}
            {!collapsed && (
              <>
                <span className="pl-account-label">{activeAccountLabel}</span>
                <Settings size={14} className="pl-account-gear" />
              </>
            )}
          </button>
        </div>
      </aside>

      {/* Main Content Area + Floating Mini Player Pill */}
      <main className="pl-main-area">
        {tab === 'settings' ? (
          <SettingsView
            settings={settings}
            accounts={accounts}
            showTranslation={showTranslation}
            favoritesCount={favorites.length}
            recentCount={recentTracks.length}
            onUpdateSettings={onUpdateSettings}
            onToggleShowTranslation={onToggleShowTranslation}
            onRefreshAccounts={onRefreshAccounts}
            onRefreshLibrary={onRefreshLibrary}
            platformLibraries={platformLibraries}
            refreshingPlatforms={refreshingPlatforms}
            onRefreshPlatformLibraries={onRefreshPlatformLibraries}
            onOpenStageMode={onOpenStageMode}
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
            onChangeSearchFilter={onChangeSearchFilter}
            onOpenInAppleMusic={onOpenInAppleMusic}
            onRefreshHome={onRefreshHome}
            onOpenCard={onOpenCard}
            onBackFromDetail={onBackFromDetail}
            onPlayCatalogTrack={onPlayCatalogTrack}
            onPlayNext={onPlayNext}
            onToggleFavoriteItem={onToggleFavoriteItem}
            onToggleLocalLibraryItem={onToggleLocalLibraryItem}
            onPlayLibraryItem={onPlayLibraryItem}
            onSelectLocalTrack={onSelectLocalTrack}
            onOpenLyricsView={onOpenLyricsView}
            onToggleLiveSync={onToggleLiveSync}
            onOpenSettings={() => onChangeTab('settings')}
            onDropFiles={onDropFiles}
          />
        )}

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
          onToggleLabDrawer={onToggleLabDrawer}
        />
      </main>
    </div>
  );
};
