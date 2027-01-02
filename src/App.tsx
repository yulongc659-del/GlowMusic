import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { DiagnosticReadout } from './components/ControlLab';
import type { StageMode } from './components/GlassControls';
import { ManualGlowModal } from './components/ManualGlowModal';
import type { MiniPlayerPillHandle } from './components/MiniPlayerPill';
import { PhoneStage, type PhoneStageHandle } from './components/PhoneStage';
import { PlayerShell } from './components/PlayerShell';
import type { AlbumRouteTarget } from './components/AlbumDetailView';
import type { ArtistRouteTarget } from './components/ArtistDetailView';
import { QueueDrawer } from './components/QueueDrawer';
import type { ShellTab } from './components/CatalogBrowser';
import { DEFAULT_ENGINE_CONFIG, type EngineConfig } from './core/config';
import {
  fetchAutoLyrics,
  formatAppLabel,
  inferMatchedLyricSource,
  sendSmtcControl,
  subscribeSmtc,
  type LiveSyncStatus,
  type LyricSourcePref,
  type RepeatMode,
  type SmtcControlAction,
  type SmtcControlResult,
  type SmtcSnapshot,
} from './core/liveSync';
import {
  DEFAULT_APP_SETTINGS,
  fetchAccountStatus,
  fetchCatalogDetail,
  fetchCatalogHome,
  fetchLibraryState,
  fetchPlatformLibraries,
  fetchUserPlaylists,
  getArtworkProxyUrl,
  openInAppleMusic,
  recordRecentTrackApi,
  refreshPlatformLibraries,
  resolveTrackStream,
  searchCatalog,
  setLocalLibraryMembershipApi,
  setStarredTrackApi,
  updateAppSettings,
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
} from './core/musicPlatformApi';
import { createArtworkDataUrl } from './core/lyrics/mockTracks';
import {
  EMPTY_MANUAL_GLOW_MARKS,
  getManualGlowLines,
  readManualGlowMarks,
  resolveManualGlowGlyphs,
  saveManualGlowMarks,
  type ManualGlowMark,
} from './core/lyrics/manualGlow';
import { attachTranslationLrc, createLocalTrack, parseLyricsAuto } from './core/lyrics/parser';
import type { LyricLine, LyricTrack } from './core/lyrics/types';
import type { RenderTelemetry } from './renderer/LyricEngineGL';

type SurfaceMode = 'player' | 'dual';

class TelemetryBus {
  private latest: RenderTelemetry = {
    fps: 60,
    activeLineIndex: 0,
    activeBloomCount: 0,
    bloomSkipped: true,
    isBrowsing: false,
    diagnostics: [],
  };
  private listeners = new Set<() => void>();

  public publish = (next: RenderTelemetry) => {
    this.latest = next;
    for (const fn of this.listeners) fn();
  };

  public get = () => this.latest;

  public subscribe = (fn: () => void) => {
    this.listeners.add(fn);
    return () => {
      this.listeners.delete(fn);
    };
  };
}

const DiagnosticSlotView: React.FC<{ bus: TelemetryBus }> = React.memo(({ bus }) => {
  const [diags, setDiags] = useState(() => bus.get().diagnostics);
  useEffect(() => bus.subscribe(() => setDiags(bus.get().diagnostics)), [bus]);
  return <DiagnosticReadout diagnostics={diags} />;
});
DiagnosticSlotView.displayName = 'DiagnosticSlotView';

function makePlaceholderLines(primary: string, sub: string): LyricLine[] {
  return [
    {
      id: 'placeholder-0',
      index: 0,
      startTime: 0,
      endTime: 3600,
      role: 'lead',
      translation: sub,
      syllables: [
        {
          id: 'placeholder-0-s0',
          text: primary,
          startTime: 0,
          endTime: 0.4,
          lang: 'zh',
          hasTrailingSpace: false,
        },
      ],
    },
  ];
}

const EMPTY_ACCOUNTS: AccountsState = {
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
  kugou: {
    loggedIn: false,
    userid: '',
    nickname: '',
    avatarUrl: '',
    isVip: false,
    vipLabel: '未登录',
    message: '未登录酷狗概念版账号',
  },
};

const ENGINE_CONFIG_STORAGE_KEY = 'glow_engine_config_v2';
const LAST_PLAYED_STORAGE_KEY = 'glow_last_played_track_v1';

function readPersistedEngineConfig(): EngineConfig {
  try {
    const raw = window.localStorage.getItem(ENGINE_CONFIG_STORAGE_KEY);
    if (!raw) return DEFAULT_ENGINE_CONFIG;
    const parsed = JSON.parse(raw);
    if (parsed && typeof parsed === 'object') {
      return { ...DEFAULT_ENGINE_CONFIG, ...parsed };
    }
  } catch {}
  return DEFAULT_ENGINE_CONFIG;
}

function savePersistedEngineConfig(cfg: EngineConfig): void {
  try {
    window.localStorage.setItem(ENGINE_CONFIG_STORAGE_KEY, JSON.stringify(cfg));
  } catch {}
}

function readLastPlayedTrack(): LibraryTrackItem | null {
  try {
    const raw = window.localStorage.getItem(LAST_PLAYED_STORAGE_KEY);
    if (!raw) return null;
    const parsed = JSON.parse(raw);
    if (parsed && typeof parsed === 'object' && typeof parsed.title === 'string' && parsed.title.trim()) {
      return parsed as LibraryTrackItem;
    }
  } catch {}
  return null;
}

function saveLastPlayedTrack(item: LibraryTrackItem): void {
  try {
    const artwork =
      typeof item.artworkUrl === 'string' && item.artworkUrl.startsWith('data:') && item.artworkUrl.length > 90000
        ? ''
        : item.artworkUrl || '';
    const compact: LibraryTrackItem = {
      id: item.id,
      rawId: item.rawId,
      mediaMid: item.mediaMid,
      qqSongId: item.qqSongId,
      kugouFileId: item.kugouFileId,
      kugouHqHash: item.kugouHqHash,
      kugouSqHash: item.kugouSqHash,
      kugouAlbumId: item.kugouAlbumId,
      kugouAlbumAudioId: item.kugouAlbumAudioId,
      backend: item.backend,
      title: item.title,
      artist: item.artist,
      album: item.album,
      durationSec: item.durationSec,
      artworkUrl: artwork,
      previewUrl: item.previewUrl,
      traits: item.traits,
    };
    window.localStorage.setItem(LAST_PLAYED_STORAGE_KEY, JSON.stringify(compact));
  } catch {}
}

function buildRestoredLyricTrack(item: LibraryTrackItem): LyricTrack {
  const cover = getArtworkProxyUrl(item.artworkUrl);
  return {
    id: item.id || `restored:${item.title}`,
    title: item.title,
    artist: item.artist || '未知艺人',
    album: item.album || '',
    badge: '',
    description: '上次播放',
    duration: Math.max(15, item.durationSec || 210),
    coverDataUrl: cover,
    lines: makePlaceholderLines(item.title, '点击播放继续欣赏上次听的歌曲'),
    isMock: false,
  };
}

const EMPTY_IDLE_TRACK: LyricTrack = {
  id: 'idle-empty',
  title: '未在播放',
  artist: '从搜索、主页或资料库点播歌曲',
  album: '',
  badge: '',
  description: '',
  duration: 0,
  coverDataUrl: '',
  lines: makePlaceholderLines('未在播放', '点播任意歌曲或打开 Apple Music 即可开始同步逐字歌词'),
  isMock: true,
};

export const App: React.FC = () => {
  const telemetryBus = useMemo(() => new TelemetryBus(), []);
  const stageRef = useRef<PhoneStageHandle | null>(null);
  const miniPillRef = useRef<MiniPlayerPillHandle | null>(null);
  const sheetShellRef = useRef<HTMLDivElement | null>(null);
  const playerBackdropRef = useRef<HTMLDivElement | null>(null);
  const sheetTimerRef = useRef<number | null>(null);

  const [tracks, setTracks] = useState<LyricTrack[]>([]);
  const [activeTrackId, setActiveTrackId] = useState<string>('');
  const [restoredLastTrack, setRestoredLastTrack] = useState<LibraryTrackItem | null>(() =>
    readLastPlayedTrack()
  );
  const [config, setConfig] = useState<EngineConfig>(() => readPersistedEngineConfig());
  const [manualGlowByTrack, setManualGlowByTrack] = useState(readManualGlowMarks);

  const [surfaceMode, setSurfaceMode] = useState<SurfaceMode>(() => {
    const params = new URLSearchParams(window.location.search);
    const mode = params.get('mode');
    if (mode === 'dual' || mode === 'player') return mode;
    if (params.get('live') === '1') return 'dual';
    return 'player';
  });
  const [sheetPhase, setSheetPhase] = useState<'closed' | 'opening' | 'open' | 'closing'>(() => {
    const params = new URLSearchParams(window.location.search);
    const mode = params.get('mode');
    if (mode === 'dual') return 'open';
    if (mode === 'player') return 'closed';
    if (params.get('live') === '1') return 'open';
    return 'closed';
  });
  const [manualGlowModalOpen, setManualGlowModalOpen] = useState(false);
  const [queueOpen, setQueueOpen] = useState(false);
  const [showTranslation, setShowTranslation] = useState(true);
  const [dropHint, setDropHint] = useState<string | null>(null);
  const [isPlaying, setIsPlaying] = useState(false);
  const [volume, setVolume] = useState<number>(DEFAULT_APP_SETTINGS.playbackVolume);
  const [muted, setMuted] = useState<boolean>(false);
  const [shuffleEnabled, setShuffleEnabled] = useState<boolean>(false);
  const [repeatMode, setRepeatMode] = useState<RepeatMode>('all');
  const [favorites, setFavorites] = useState<LibraryTrackItem[]>([]);
  const [starredKeys, setStarredKeys] = useState<string[]>([]);
  const [recentTracks, setRecentTracks] = useState<LibraryTrackItem[]>([]);
  const [neteaseLikedIds, setNeteaseLikedIds] = useState<string[]>([]);
  const [platformLibraries, setPlatformLibraries] = useState<PlatformLibrariesMap>({});
  const [refreshingPlatforms, setRefreshingPlatforms] = useState<boolean>(false);
  const [browserMixerActive, setBrowserMixerActive] = useState<boolean>(false);

  const shuffleHistoryRef = useRef<string[]>([]);
  const volPersistTimerRef = useRef<number | null>(null);
  const smtcVolSendTimerRef = useRef<number | null>(null);
  const smtcVolPendingRef = useRef<number | null>(null);
  const smtcVolLockUntilRef = useRef<number>(0);
  const latestAudioVolRef = useRef<{ volume: number; muted: boolean }>({
    volume: DEFAULT_APP_SETTINGS.playbackVolume,
    muted: false,
  });
  const liveEnabledRef = useRef<boolean>(false);
  const homeRequestSeqRef = useRef<number>(0);
  const detailRequestSeqRef = useRef<number>(0);
  const accountEpochRef = useRef<number>(0);
  const isElectronApp = Boolean(window.glowDesktop?.isElectron);

  // Desktop Player Shell & Platform Accounts State
  const [appSettings, setAppSettings] = useState<AppSettings>(DEFAULT_APP_SETTINGS);
  const [accounts, setAccounts] = useState<AccountsState>(EMPTY_ACCOUNTS);
  const [shellTab, setShellTab] = useState<ShellTab>('home');
  const [prevTabBeforeDetail, setPrevTabBeforeDetail] = useState<ShellTab>('home');
  const [browsePlatform, setBrowsePlatform] = useState<'netease' | 'qq'>('netease');
  const [homeShelves, setHomeShelves] = useState<CatalogShelf[]>([]);
  const [loadingHome, setLoadingHome] = useState(false);
  const [homeError, setHomeError] = useState('');
  const [userPlaylists, setUserPlaylists] = useState<{ netease: CatalogCard[]; qq: CatalogCard[] }>({
    netease: [],
    qq: [],
  });
  const [detail, setDetail] = useState<CatalogDetail | null>(null);
  const [loadingDetail, setLoadingDetail] = useState(false);
  const [detailError, setDetailError] = useState('');
  const [artistTarget, setArtistTarget] = useState<ArtistRouteTarget | null>(null);
  const [albumTarget, setAlbumTarget] = useState<AlbumRouteTarget | null>(null);
  const [profileNavStack, setProfileNavStack] = useState<
    Array<{
      tab: ShellTab;
      artistTarget: ArtistRouteTarget | null;
      albumTarget: AlbumRouteTarget | null;
    }>
  >([]);
  const [searchQuery, setSearchQuery] = useState('');
  const [searchFilter, setSearchFilter] = useState<SearchSourceFilter>('all');
  const [searchResult, setSearchResult] = useState<CatalogSearchResult | null>(null);
  const [searching, setSearching] = useState(false);
  const [playbackHint, setPlaybackHint] = useState('');

  // Online NetEase / QQ / iTunes Playback Queue
  const [catalogTrack, setCatalogTrack] = useState<LyricTrack | null>(null);
  const [activeCatalogSource, setActiveCatalogSource] = useState<CatalogTrack | null>(null);
  const [catalogQueue, setCatalogQueue] = useState<CatalogTrack[]>([]);
  const [streamQualityLabel, setStreamQualityLabel] = useState<string>('');

  // Live Windows Apple Music SMTC Sync state
  const [liveStatus, setLiveStatus] = useState<LiveSyncStatus>(() => ({
    enabled: new URLSearchParams(window.location.search).get('live') === '1',
    bridgeOnline: false,
    hasSession: false,
    isAppleMusic: false,
    appLabel: '等待媒体播放',
    lyricStatus: 'idle',
    lyricSource: '',
    lyricSourcePref: 'auto',
    syllableSynced: false,
    lyricOffsetSec: 0,
  }));

  const [liveTrack, setLiveTrack] = useState<LyricTrack | null>(null);
  const [localLyricOffsetSec, setLocalLyricOffsetSec] = useState<number>(0);
  const lastLiveKeyRef = useRef<string>('');
  const lastLiveSnapRef = useRef<SmtcSnapshot | null>(null);
  const liveCoverCacheRef = useRef<string>('');
  const lyricRequestSeqRef = useRef<number>(0);
  const settingsRef = useRef<AppSettings>(appSettings);
  settingsRef.current = appSettings;

  const stagedAudioRef = useRef<{ url: string; name: string } | null>(null);
  const stagedLyricsRef = useRef<{ lines: LyricLine[]; name: string } | null>(null);

  const activeLocalTrack = useMemo(() => {
    if (!tracks.length) return null;
    return tracks.find((t) => t.id === activeTrackId) ?? tracks[0] ?? null;
  }, [activeTrackId, tracks]);

  const restoredLyricTrack = useMemo(
    () => (restoredLastTrack ? buildRestoredLyricTrack(restoredLastTrack) : null),
    [restoredLastTrack]
  );

  const displayedTrack =
    liveStatus.enabled && liveTrack
      ? liveTrack
      : catalogTrack || activeLocalTrack || restoredLyricTrack || EMPTY_IDLE_TRACK;
  const manualGlowTrackKey = displayedTrack.id.startsWith('local-')
    ? JSON.stringify(['local', displayedTrack.title, displayedTrack.artist])
    : displayedTrack === catalogTrack && activeCatalogSource
      ? `${activeCatalogSource.backend}:${displayedTrack.id}`
      : displayedTrack.id;
  const manualGlowLines = useMemo(() => getManualGlowLines(displayedTrack.lines), [displayedTrack.lines]);
  const manualGlowMarks = manualGlowByTrack[manualGlowTrackKey] ?? EMPTY_MANUAL_GLOW_MARKS;
  const manualGlowGlyphs = useMemo(() => resolveManualGlowGlyphs(manualGlowLines, manualGlowMarks),
    [manualGlowLines, manualGlowMarks]);
  const handleManualGlowMark = useCallback((mark: ManualGlowMark, enabled: boolean) => {
    setManualGlowByTrack((previous) => {
      const remaining = (previous[manualGlowTrackKey] ?? []).filter((item) =>
        item.lineKey !== mark.lineKey || item.phrase !== mark.phrase);
      return { ...previous, [manualGlowTrackKey]: enabled ? [...remaining, mark] : remaining };
    });
  }, [manualGlowTrackKey]);
  const handleImportManualGlowMarks = useCallback(
    (imported: Partial<Record<string, ManualGlowMark[]>>): number => {
      let addedCount = 0;
      setManualGlowByTrack((previous) => {
        const next = { ...previous };
        for (const [k, entries] of Object.entries(imported)) {
          if (!Array.isArray(entries) || entries.length === 0) continue;
          const existing = next[k] ?? [];
          const merged = new Map<string, ManualGlowMark>();
          for (const item of existing) merged.set(`${item.lineKey}|${item.phrase}`, item);
          for (const item of entries) {
            const sig = `${item.lineKey}|${item.phrase}`;
            if (!merged.has(sig)) {
              merged.set(sig, item);
              addedCount += 1;
            }
          }
          next[k] = Array.from(merged.values());
        }
        return next;
      });
      return addedCount;
    },
    []
  );
  useEffect(() => saveManualGlowMarks(manualGlowByTrack), [manualGlowByTrack]);

  const showHintBriefly = useCallback((msg: string) => {
    setPlaybackHint(msg);
    window.setTimeout(() => {
      setPlaybackHint((cur) => (cur === msg ? '' : cur));
    }, 3600);
  }, []);

  /* ==================== Account & Catalog Loaders ==================== */

  const loadLibrary = useCallback(async (expectedEpoch?: number) => {
    const epoch = expectedEpoch ?? accountEpochRef.current;
    const [lib, plat] = await Promise.all([fetchLibraryState(), fetchPlatformLibraries()]);
    if (epoch !== accountEpochRef.current) return;
    if (lib.ok) {
      setFavorites(lib.favorites || []);
      setStarredKeys(lib.starredKeys || []);
      const recents = lib.recent || [];
      setRecentTracks(recents);
      setNeteaseLikedIds(lib.neteaseLikedIds || []);
      if (recents.length > 0) {
        setRestoredLastTrack((cur) => {
          if (cur) return cur;
          saveLastPlayedTrack(recents[0]);
          return recents[0];
        });
      }
    }
    if (plat.ok && plat.platforms) {
      setPlatformLibraries(plat.platforms);
    }
  }, []);

  const handleRefreshPlatformLibraries = useCallback(
    async (platform?: SyncPlatform, force = true) => {
      const epoch = accountEpochRef.current;
      setRefreshingPlatforms(true);
      try {
        const res = await refreshPlatformLibraries({ platform, force });
        if (epoch !== accountEpochRef.current) return;
        if (res.ok && res.platforms) {
          setPlatformLibraries(res.platforms);
        }
        if (force) {
          const label =
            platform === 'netease'
              ? '网易云音乐'
              : platform === 'qq'
                ? 'QQ 音乐'
                : platform === 'kugou'
                  ? '酷狗概念版'
                  : '三端平台';
          const failedPlatforms = (['netease', 'qq', 'kugou'] as const).filter((p) => {
            if (platform && platform !== p) return false;
            const entry = res.platforms?.[p];
            return Boolean(entry?.loggedIn && entry.error);
          });
          if (!res.ok) {
            showHintBriefly(`${label}喜欢歌单同步失败`);
          } else if (failedPlatforms.length > 0) {
            showHintBriefly(`${label}部分同步失败：${res.platforms?.[failedPlatforms[0]]?.error || '请稍后重试'}`);
          } else {
            showHintBriefly(`已完成${label}喜欢歌单同步`);
          }
        }
      } finally {
        if (epoch === accountEpochRef.current) {
          setRefreshingPlatforms(false);
        }
      }
    },
    [showHintBriefly]
  );

  const loadAccountAndSettings = useCallback(async (force = false) => {
    const epoch = force ? ++accountEpochRef.current : accountEpochRef.current;
    try {
      const { settings, accounts: accs } = await fetchAccountStatus(force);
      if (epoch !== accountEpochRef.current) return;
      setAppSettings(settings);
      setAccounts({
        ...EMPTY_ACCOUNTS,
        ...accs,
        kugou: accs.kugou ?? EMPTY_ACCOUNTS.kugou,
      });
      if (typeof settings.playbackVolume === 'number') {
        setVolume(settings.playbackVolume);
        latestAudioVolRef.current.volume = settings.playbackVolume;
      }
      if (typeof settings.playbackMuted === 'boolean') {
        setMuted(settings.playbackMuted);
        latestAudioVolRef.current.muted = settings.playbackMuted;
      }
      setLiveStatus((prev) => ({
        ...prev,
        lyricSourcePref: settings.lyricSourcePref || 'auto',
        lyricOffsetSec:
          prev.enabled ||
          settings.activeBackend === 'smtc' ||
          new URLSearchParams(window.location.search).get('live') === '1'
            ? settings.smtcLyricOffsetSec || 0
            : prev.lyricOffsetSec,
        enabled:
          new URLSearchParams(window.location.search).get('live') === '1'
            ? true
            : prev.enabled || settings.activeBackend === 'smtc',
      }));
      if (settings.activeBackend === 'qq') setBrowsePlatform('qq');
      else if (settings.activeBackend === 'netease') setBrowsePlatform('netease');

      if (accs.netease.loggedIn || accs.qq.loggedIn) {
        const pls = await fetchUserPlaylists('all');
        if (epoch !== accountEpochRef.current) return;
        setUserPlaylists(pls);
      } else {
        setUserPlaylists({ netease: [], qq: [] });
      }
      void loadLibrary(epoch);
      if (accs.netease.loggedIn || accs.qq.loggedIn || accs.kugou?.loggedIn) {
        void refreshPlatformLibraries({ force }).then((res) => {
          if (epoch !== accountEpochRef.current) return;
          if (res.ok && res.platforms) {
            setPlatformLibraries(res.platforms);
          }
        });
      } else {
        setPlatformLibraries({});
      }
    } catch {
      // bridge might still be booting
    }
  }, [loadLibrary]);

  useEffect(() => {
    void loadAccountAndSettings(false);
  }, [loadAccountAndSettings]);

  const effectiveHomeBackend: 'netease' | 'qq' = browsePlatform;

  const loadHomeCatalog = useCallback(async (backend: 'netease' | 'qq') => {
    const reqSeq = ++homeRequestSeqRef.current;
    setLoadingHome(true);
    setHomeError('');
    try {
      const data = await fetchCatalogHome(backend);
      if (reqSeq !== homeRequestSeqRef.current) return;
      setHomeShelves(data.shelves || []);
    } catch (err) {
      if (reqSeq !== homeRequestSeqRef.current) return;
      setHomeError((err as Error).message || '加载精选内容失败');
    } finally {
      if (reqSeq === homeRequestSeqRef.current) {
        setLoadingHome(false);
      }
    }
  }, []);

  useEffect(() => {
    void loadHomeCatalog(effectiveHomeBackend);
  }, [effectiveHomeBackend, loadHomeCatalog]);

  const handleUpdateSettings = useCallback(
    async (patch: Partial<AppSettings>) => {
      try {
        const next = await updateAppSettings(patch);
        setAppSettings(next);
        if (patch.lyricSourcePref) {
          setLiveStatus((prev) => ({ ...prev, lyricSourcePref: next.lyricSourcePref }));
        }
        if (typeof patch.smtcLyricOffsetSec === 'number') {
          setLiveStatus((prev) =>
            prev.enabled ? { ...prev, lyricOffsetSec: next.smtcLyricOffsetSec || 0 } : prev
          );
        }
        if (patch.activeBackend) {
          if (patch.activeBackend === 'smtc') {
            setCatalogTrack(null);
            setActiveCatalogSource(null);
            setStreamQualityLabel('');
            setLiveStatus((prev) => ({
              ...prev,
              enabled: true,
              lyricOffsetSec: next.smtcLyricOffsetSec || 0,
            }));
          } else {
            setBrowsePlatform(patch.activeBackend);
            lyricRequestSeqRef.current += 1;
            setLocalLyricOffsetSec(0);
            setLiveStatus((prev) => ({ ...prev, enabled: false, lyricOffsetSec: 0 }));
          }
        }
      } catch (err) {
        const msg = err instanceof Error ? err.message : '保存设置失败';
        showHintBriefly(`保存设置失败：${msg}`);
      }
    },
    [showHintBriefly]
  );

  /* ==================== Lyrics Loading (SMTC + Online Direct-ID Fast-Path) ==================== */

  const loadLyricsForLiveSnap = useCallback(
    async (snap: SmtcSnapshot, force = false, sourcePrefOverride?: LyricSourcePref) => {
      const title = snap.cleanTitle || snap.title || '';
      const artist = snap.cleanArtist || snap.artist || '';
      const album = snap.cleanAlbum || snap.album || '';
      const durationSec = snap.durationSec || 210;
      const trackId = `live-${snap.trackKey || title}`;
      const pref = sourcePrefOverride || settingsRef.current.lyricSourcePref || 'auto';

      const cover =
        snap.coverDataUrl ||
        liveCoverCacheRef.current ||
        createArtworkDataUrl(
          ['#141b36', '#331d4a', '#0f1629', '#5c92ff'],
          (title || '♪').slice(0, 1).toUpperCase(),
          formatAppLabel(snap.appId, snap.isAppleMusic)
        );

      if (snap.coverDataUrl) {
        liveCoverCacheRef.current = snap.coverDataUrl;
      }

      const reqSeq = ++lyricRequestSeqRef.current;

      setLiveStatus((prev) => ({
        ...prev,
        lyricStatus: 'loading',
        lyricSource: '',
        lyricSourcePref: pref,
        matchedLyricSource: null,
        syllableSynced: false,
        translationBackfilled: false,
      }));

      setLiveTrack((prev) =>
        prev && prev.id === trackId && prev.lines.length > 1
          ? prev
          : {
              id: trackId,
              title: title || '正在播放',
              artist: artist || formatAppLabel(snap.appId, snap.isAppleMusic),
              album: album || formatAppLabel(snap.appId, snap.isAppleMusic),
              badge: 'LIVE',
              description: 'Windows SMTC 实时同步',
              duration: Math.max(10, durationSec),
              coverDataUrl: cover,
              lines: makePlaceholderLines(
                title || '正在同步曲目…',
                '正在自动检索逐字歌词（TTML 精校 / QQ / 酷狗 / 网易云 / LRCLIB）…'
              ),
              isMock: false,
            }
      );

      const res = await fetchAutoLyrics({
        title,
        artist,
        album,
        durationSec,
        force,
        sourcePref: pref,
        storefront: settingsRef.current.storefront,
        autoBackfillTranslation: settingsRef.current.autoBackfillTranslation,
      });
      if (reqSeq !== lyricRequestSeqRef.current) return;

      if (res.found && res.content) {
        let parsed = parseLyricsAuto(res.content, `auto.${res.format || 'ttml'}`);
        if (res.translationLrc) {
          parsed = attachTranslationLrc(parsed, res.translationLrc);
        }

        if (parsed.length > 0) {
          const matchedSource =
            inferMatchedLyricSource(res.sourceId, res.source) ?? (pref !== 'auto' ? pref : null);
          setLiveStatus((prev) => ({
            ...prev,
            lyricStatus: 'matched',
            lyricSource: `${res.source || '在线歌词'}${res.fromCache ? ' · 缓存' : ''}`,
            matchedLyricSource: matchedSource,
            syllableSynced: Boolean(res.syllableSynced),
            translationBackfilled: Boolean(res.translationBackfilled),
          }));
          setLiveTrack((prev) =>
            prev && prev.id === trackId
              ? {
                  ...prev,
                  duration: Math.max(prev.duration, parsed[parsed.length - 1].endTime + 2),
                  lines: parsed,
                }
              : prev
          );
          return;
        }
      }

      const nextStatus = res.instrumental
        ? 'instrumental'
        : res.reason === 'RATE_LIMITED'
          ? 'rate_limited'
          : res.reason === 'TEMPORARILY_UNAVAILABLE' ||
              res.reason === 'NETWORK_ERROR' ||
              res.reason === 'HTTP_ERROR'
            ? 'error'
            : 'not_found';
      const placeholderHead =
        nextStatus === 'instrumental'
          ? '纯音乐，请欣赏'
          : nextStatus === 'rate_limited'
            ? '词源请求频繁，请稍后重试'
            : nextStatus === 'error'
              ? '词源连接暂时不可用'
              : '暂未找到歌词';
      const placeholderSub =
        nextStatus === 'instrumental'
          ? '检测到该曲目为器乐 / 纯音乐'
          : nextStatus === 'rate_limited'
            ? '上游歌词接口触发限流，请稍候片刻或点击 ••• 切换其他词源'
            : nextStatus === 'error'
              ? '网络或上游歌词服务暂时异常，可点击下方按钮重试或换源'
              : '可点击下方快捷按钮或 ••• 菜单切换词源，也可拖入 .ttml / .yrc / .lrc 覆盖';

      setLiveStatus((prev) => ({
        ...prev,
        lyricStatus: nextStatus,
        lyricSource: nextStatus === 'instrumental' ? '纯音乐' : '',
        matchedLyricSource: null,
        syllableSynced: false,
      }));
      setLiveTrack((prev) =>
        prev && prev.id === trackId
          ? {
              ...prev,
              lines: makePlaceholderLines(placeholderHead, placeholderSub),
            }
          : prev
      );
    },
    []
  );

  const activeStreamRecordingRef = useRef<{
    sourceId: string;
    trackId: string;
    qqSongId: string;
    album: string;
    durationSec: number;
  } | null>(null);

  const loadLyricsForCatalogTrack = useCallback(
    async (
      src: CatalogTrack,
      force = false,
      sourcePrefOverride?: LyricSourcePref,
      recordingOverride?: {
        trackId?: string;
        qqSongId?: string;
        album?: string;
        durationSec?: number;
      }
    ) => {
      const reqSeq = ++lyricRequestSeqRef.current;
      const pref = sourcePrefOverride || settingsRef.current.lyricSourcePref || 'auto';

      const storedRec =
        activeStreamRecordingRef.current?.sourceId === src.id ? activeStreamRecordingRef.current : null;
      const defaultTrackId =
        src.backend === 'netease' || src.backend === 'qq' || src.backend === 'kugou' ? src.id : '';
      const effectiveTrackId =
        recordingOverride?.trackId ?? storedRec?.trackId ?? defaultTrackId;
      const effectiveQqSongId =
        recordingOverride?.qqSongId ?? storedRec?.qqSongId ?? (src.qqSongId || '');
      const effectiveAlbum =
        recordingOverride?.album || storedRec?.album || src.album || '';
      const effectiveDurationSec =
        Number(recordingOverride?.durationSec || storedRec?.durationSec || src.durationSec || 0) || 0;

      setLiveStatus((prev) => ({
        ...prev,
        lyricStatus: 'loading',
        lyricSource: '',
        lyricSourcePref: pref,
        matchedLyricSource: null,
        syllableSynced: false,
        translationBackfilled: false,
      }));

      const res = await fetchAutoLyrics({
        title: src.title,
        artist: src.artist,
        album: effectiveAlbum,
        durationSec: effectiveDurationSec,
        force,
        sourcePref: pref,
        storefront: settingsRef.current.storefront,
        trackId: effectiveTrackId,
        qqSongId: effectiveQqSongId,
        autoBackfillTranslation: settingsRef.current.autoBackfillTranslation,
      });
      if (reqSeq !== lyricRequestSeqRef.current) return;

      if (res.found && res.content) {
        let parsed = parseLyricsAuto(res.content, `auto.${res.format || 'ttml'}`);
        if (res.translationLrc) {
          parsed = attachTranslationLrc(parsed, res.translationLrc);
        }
        if (parsed.length > 0) {
          const matchedSource =
            inferMatchedLyricSource(res.sourceId, res.source) ?? (pref !== 'auto' ? pref : null);
          setLiveStatus((prev) => ({
            ...prev,
            lyricStatus: 'matched',
            lyricSource: `${res.source || '在线歌词'}${res.fromCache ? ' · 缓存' : ''}`,
            matchedLyricSource: matchedSource,
            syllableSynced: Boolean(res.syllableSynced),
            translationBackfilled: Boolean(res.translationBackfilled),
          }));
          setCatalogTrack((prev) =>
            prev && prev.id === src.id
              ? {
                  ...prev,
                  duration: Math.max(prev.duration, parsed[parsed.length - 1].endTime + 2),
                  lines: parsed,
                }
              : prev
          );
          return;
        }
      }

      const nextStatus = res.instrumental
        ? 'instrumental'
        : res.reason === 'RATE_LIMITED'
          ? 'rate_limited'
          : res.reason === 'TEMPORARILY_UNAVAILABLE' ||
              res.reason === 'NETWORK_ERROR' ||
              res.reason === 'HTTP_ERROR'
            ? 'error'
            : 'not_found';
      const placeholderHead =
        nextStatus === 'instrumental'
          ? '纯音乐，请欣赏'
          : nextStatus === 'rate_limited'
            ? '词源请求频繁，请稍后重试'
            : nextStatus === 'error'
              ? '词源连接暂时不可用'
              : '暂未找到歌词';
      const placeholderSub =
        nextStatus === 'instrumental'
          ? '该曲目为纯音乐，享受氛围流光'
          : nextStatus === 'rate_limited'
            ? '上游歌词接口触发限流，请稍候片刻或切换其他词源'
            : nextStatus === 'error'
              ? '网络或上游歌词服务暂时异常，可点击下方按钮重试或换源'
              : '可点击下方快捷按钮或 ••• 菜单切换词源，也可拖入本地歌词文件';

      setLiveStatus((prev) => ({
        ...prev,
        lyricStatus: nextStatus,
        lyricSource: nextStatus === 'instrumental' ? '纯音乐' : '',
        matchedLyricSource: null,
        syllableSynced: false,
      }));
      setCatalogTrack((prev) =>
        prev && prev.id === src.id
          ? {
              ...prev,
              lines: makePlaceholderLines(placeholderHead, placeholderSub),
            }
          : prev
      );
    },
    []
  );

  /* ==================== Open Track / Album in Desktop Apple Music (music://) ==================== */

  const handleOpenInAppleMusic = useCallback(
    async (target: {
      appleMusicUrl?: string;
      trackId?: string;
      title: string;
      artist?: string;
      album?: string;
      durationSec?: number;
      autoPlay?: boolean;
    }) => {
      showHintBriefly(`正在直连 Apple Music 客户端点播：${target.title}…`);
      // Stop any in-app catalog audio & enable SMTC sync right away so Apple Music takes over cleanly
      liveEnabledRef.current = true;
      setCatalogTrack(null);
      setActiveCatalogSource(null);
      setStreamQualityLabel('');
      setLiveStatus((prev) => ({
        ...prev,
        enabled: true,
        lyricOffsetSec: settingsRef.current.smtcLyricOffsetSec || 0,
      }));
      try {
        const res = await openInAppleMusic({
          url: target.appleMusicUrl,
          trackId: target.trackId,
          title: target.title,
          artist: target.artist,
          album: target.album,
          durationSec: target.durationSec,
          storefront: settingsRef.current.storefront,
          autoPlay: target.autoPlay !== false,
        });
        if (res.ok) {
          if (res.autoPlayed) {
            showHintBriefly(`已在 Apple Music 无损开始播放《${target.title}》，正在同步逐字歌词`);
          } else {
            showHintBriefly(
              `已在 Apple Music 客户端定位到《${target.title}》（若未自动开播，请点击客户端播放，并确认设置地区与账号一致）`
            );
          }
        } else {
          showHintBriefly(res.error || '未能唤起 Apple Music 客户端');
        }
      } catch (err) {
        showHintBriefly((err as Error).message || '唤起 Apple Music 客户端失败');
      }
    },
    [showHintBriefly]
  );

  /* ==================== Play Catalog Track (NetEase / QQ / Apple Music Direct) ==================== */

  const playRequestSeqRef = useRef(0);
  const queueEntrySeqRef = useRef(0);
  const searchRequestSeqRef = useRef(0);
  const searchAbortRef = useRef<AbortController | null>(null);
  const activeStreamBackendRef = useRef<string>('');
  const failedBackendsForTrackRef = useRef<{ trackId: string; backends: Set<string> }>({
    trackId: '',
    backends: new Set(),
  });
  const prefetchedNextKeyRef = useRef<string>('');

  const ensureQueueEntry = useCallback((tr: CatalogTrack, forceNew = false): CatalogTrack => {
    if (tr.queueEntryId && !forceNew) return tr;
    queueEntrySeqRef.current += 1;
    return { ...tr, queueEntryId: `qe-${queueEntrySeqRef.current}-${tr.id}` };
  }, []);

  const findActiveQueueIndex = useCallback(
    (queue: CatalogTrack[], active: CatalogTrack | null): number => {
      if (!active || queue.length === 0) return -1;
      if (active.queueEntryId) {
        const byEntry = queue.findIndex((t) => t.queueEntryId === active.queueEntryId);
        if (byEntry >= 0) return byEntry;
      }
      return queue.findIndex((t) => t.id === active.id);
    },
    []
  );

  const handlePlayCatalogTrack = useCallback(
    async (
      src: CatalogTrack,
      queue?: CatalogTrack[],
      opts?: { forceCrossSource?: boolean; excludeBackends?: string[] }
    ) => {
      const requestSeq = ++playRequestSeqRef.current;
      let activeEntry = src;
      if (queue && queue.length > 0) {
        const stampedQueue = queue.map((item) => ensureQueueEntry(item));
        const matchIdx = src.queueEntryId
          ? stampedQueue.findIndex((t) => t.queueEntryId === src.queueEntryId)
          : stampedQueue.findIndex((t) => t.id === src.id);
        activeEntry = matchIdx >= 0 ? stampedQueue[matchIdx] : ensureQueueEntry(src);
        setCatalogQueue(stampedQueue);
      } else {
        activeEntry = ensureQueueEntry(src);
      }

      const excludeBackends = opts?.excludeBackends || [];
      if (excludeBackends.length === 0) {
        failedBackendsForTrackRef.current = { trackId: src.id, backends: new Set() };
      }

      // Apple Music catalog tracks play DIRECTLY via Windows Apple Music lossless client by default
      // (unless user explicitly requests cross-platform NetEase/QQ fallback playback).
      if (src.backend === 'itunes' && !opts?.forceCrossSource && excludeBackends.length === 0) {
        await handleOpenInAppleMusic({
          appleMusicUrl: src.appleMusicUrl,
          trackId: src.rawId,
          title: src.title,
          artist: src.artist,
          album: src.album,
          durationSec: src.durationSec,
          autoPlay: true,
        });
        return;
      }

      showHintBriefly(
        excludeBackends.length > 0
          ? `原播放节点异常，正在自动切换备用音源：${src.title}…`
          : `正在解析音源：${src.title}…`
      );

      let audioUrl = '';
      let qualityLabel = '';
      let fallbackNote = '';
      let resolvedBackend = src.backend;
      let resolvedRecording: {
        trackId: string;
        qqSongId: string;
        album: string;
        durationSec: number;
      } = {
        trackId:
          src.backend === 'netease' || src.backend === 'qq' || src.backend === 'kugou' ? src.id : '',
        qqSongId: src.qqSongId || '',
        album: src.album || '',
        durationSec: Number(src.durationSec || 0) || 0,
      };

      try {
        const stream = await resolveTrackStream(src.backend, src.rawId, {
          mediaMid: src.mediaMid,
          hqHash: src.kugouHqHash,
          sqHash: src.kugouSqHash,
          albumId: src.kugouAlbumId,
          albumAudioId: src.kugouAlbumAudioId,
          title: src.title,
          artist: src.artist,
          album: src.album,
          durationSec: src.durationSec,
          allowFallback: true,
          excludeBackends,
        });
        if (requestSeq !== playRequestSeqRef.current) return;

        if (stream.ok && stream.audioUrl) {
          audioUrl = stream.audioUrl;
          resolvedBackend = (stream.resolvedBackend as typeof src.backend) || src.backend;
          if (stream.fallbackUsed && stream.resolvedBackend && stream.resolvedId) {
            const prefix =
              stream.resolvedBackend === 'netease'
                ? 'ne'
                : stream.resolvedBackend === 'qq'
                  ? 'qq'
                  : 'kugou';
            resolvedRecording = {
              trackId: `${prefix}:${stream.resolvedId}`,
              qqSongId: stream.matchedQqSongId || '',
              album: stream.matchedAlbum || src.album || '',
              durationSec: Number(stream.matchedDurationSec || src.durationSec || 0) || 0,
            };
          }
          qualityLabel =
            stream.qualityLabel ||
            (src.backend === 'qq'
              ? 'QQ 音频'
              : src.backend === 'kugou'
                ? '酷狗音频'
                : src.backend === 'itunes'
                  ? '跨源音频'
                  : '网易云音频');
          if (stream.isTrial && !qualityLabel.includes('试听')) {
            qualityLabel = `${qualityLabel} · 试听`;
          }
          if (stream.fallbackUsed && stream.fallbackReason) {
            fallbackNote = stream.fallbackReason;
          }
        } else if (src.backend === 'itunes' && src.previewUrl) {
          audioUrl = src.previewUrl;
          qualityLabel = 'Apple 试听 30s';
          fallbackNote = '未匹配到完整跨源，已播 Apple 官方 30s 试听（点 ↗ 可在客户端播无损）';
        } else if (src.backend === 'itunes' && src.appleMusicUrl) {
          await handleOpenInAppleMusic({
            appleMusicUrl: src.appleMusicUrl,
            title: src.title,
            artist: src.artist,
            album: src.album,
            durationSec: src.durationSec,
          });
          return;
        } else {
          showHintBriefly(stream.error || '音源解析失败，请先在设置中扫码登录对应音乐平台');
          return;
        }
      } catch (err) {
        if (requestSeq !== playRequestSeqRef.current) return;
        if (src.backend === 'itunes' && src.previewUrl) {
          audioUrl = src.previewUrl;
          qualityLabel = 'Apple 试听 30s';
          fallbackNote = '已切换 Apple 官方 30s 试听（点 ↗ 可在客户端无损播放）';
        } else {
          showHintBriefly((err as Error).message || '音源解析失败');
          return;
        }
      }
      if (requestSeq !== playRequestSeqRef.current) return;

      activeStreamBackendRef.current = resolvedBackend;
      activeStreamRecordingRef.current = {
        sourceId: src.id,
        ...resolvedRecording,
      };

      const coverDataUrl =
        getArtworkProxyUrl(src.artworkUrl) ||
        createArtworkDataUrl(
          ['#1c162b', '#3a1a2c', '#101422', '#ff6482'],
          src.title.slice(0, 1).toUpperCase(),
          src.backend === 'qq'
            ? 'QQ MUSIC'
            : src.backend === 'kugou'
              ? 'KUGOU'
              : src.backend === 'itunes'
                ? 'APPLE MUSIC'
                : 'NETEASE'
        );

      const platformLabel =
        src.backend === 'qq'
          ? 'QQ 音乐'
          : src.backend === 'kugou'
            ? '酷狗概念版'
            : src.backend === 'itunes'
              ? 'Apple Music'
              : '网易云音乐';

      // If Windows Apple Music was actively playing via SMTC, pause it cleanly so sources don't overlap
      if (
        liveEnabledRef.current &&
        lastLiveSnapRef.current?.isAppleMusic &&
        lastLiveSnapRef.current?.status === 'Playing'
      ) {
        const amKey = `${lastLiveSnapRef.current.title || ''}|${lastLiveSnapRef.current.artist || ''}`;
        lastAutoAppleMusicRef.current = { playing: true, key: amKey };
        void sendSmtcControl('pause');
      }

      lyricRequestSeqRef.current += 1;
      setLocalLyricOffsetSec(0);
      liveEnabledRef.current = false;
      setLiveStatus((prev) =>
        prev.enabled || prev.lyricOffsetSec !== 0
          ? { ...prev, enabled: false, lyricOffsetSec: 0 }
          : prev
      );
      setActiveCatalogSource(activeEntry);
      setStreamQualityLabel(qualityLabel);
      setCatalogTrack({
        id: src.id,
        title: src.title,
        artist: src.artist,
        album: src.album || platformLabel,
        badge: qualityLabel,
        description: `${platformLabel} · ${qualityLabel}`,
        duration: Math.max(15, src.durationSec || 210),
        coverDataUrl,
        audioUrl,
        lines: makePlaceholderLines(src.title, '正在精准拉取逐字歌词与翻译…'),
        isMock: false,
      });

      showHintBriefly(fallbackNote || `正在播放：${src.title} (${qualityLabel})`);
      const recentItem: LibraryTrackItem = {
        id: src.id,
        rawId: src.rawId,
        mediaMid: src.mediaMid,
        qqSongId: src.qqSongId,
        kugouFileId: src.kugouFileId,
        kugouHqHash: src.kugouHqHash,
        kugouSqHash: src.kugouSqHash,
        kugouAlbumId: src.kugouAlbumId,
        kugouAlbumAudioId: src.kugouAlbumAudioId,
        backend: src.backend,
        title: src.title,
        artist: src.artist,
        album: src.album,
        durationSec: src.durationSec,
        artworkUrl: src.artworkUrl,
        previewUrl: src.previewUrl,
        traits: src.traits,
      };
      setRestoredLastTrack(recentItem);
      saveLastPlayedTrack(recentItem);
      void recordRecentTrackApi(recentItem).then((res) => {
        if (res.ok && res.recent) setRecentTracks(res.recent);
      });
      void loadLyricsForCatalogTrack(src, false, undefined, resolvedRecording);
    },
    [handleOpenInAppleMusic, loadLyricsForCatalogTrack, showHintBriefly]
  );

  // 播放节点运行时失败容灾（1:1 iOS v4.1.2）：排除故障平台后自动切换至其他可用平台续播
  const handleAudioPlaybackError = useCallback(
    (failedUrl: string) => {
      if (liveEnabledRef.current || !activeCatalogSource) return;
      const cur = activeCatalogSource;
      const failedBackend = activeStreamBackendRef.current || cur.backend;
      if (!failedBackend || failedBackend === 'itunes') return;
      if (failedBackendsForTrackRef.current.trackId !== cur.id) {
        failedBackendsForTrackRef.current = { trackId: cur.id, backends: new Set() };
      }
      if (failedBackendsForTrackRef.current.backends.has(failedBackend)) return;
      failedBackendsForTrackRef.current.backends.add(failedBackend);
      if (failedBackendsForTrackRef.current.backends.size >= 3) {
        showHintBriefly(`《${cur.title}》播放失败，所有平台音源均暂不可用`);
        return;
      }
      console.warn('[App] Runtime audio error, failing over from', failedBackend, failedUrl);
      void handlePlayCatalogTrack(cur, undefined, {
        forceCrossSource: true,
        excludeBackends: Array.from(failedBackendsForTrackRef.current.backends),
      });
    },
    [activeCatalogSource, handlePlayCatalogTrack, showHintBriefly]
  );

  // 下一首音频直链后台预热（1:1 iOS v4.1 / v4.1.1：随机播放模式跳过盲目顺序预取）
  useEffect(() => {
    if (liveStatus.enabled || shuffleEnabled || repeatMode === 'one') return;
    if (!activeCatalogSource || catalogQueue.length <= 1) return;
    const idx = findActiveQueueIndex(catalogQueue, activeCatalogSource);
    if (idx < 0) return;
    const isLast = idx === catalogQueue.length - 1;
    if (isLast && repeatMode === 'off') return;
    const nextTrack = catalogQueue[(idx + 1) % catalogQueue.length];
    if (!nextTrack || nextTrack.backend === 'itunes') return;
    const prefetchKey = `${nextTrack.queueEntryId || nextTrack.id}|${nextTrack.backend}|${nextTrack.rawId}|${nextTrack.mediaMid || ''}`;
    if (prefetchedNextKeyRef.current === prefetchKey) return;

    const timer = window.setTimeout(() => {
      prefetchedNextKeyRef.current = prefetchKey;
      void resolveTrackStream(nextTrack.backend, nextTrack.rawId, {
        mediaMid: nextTrack.mediaMid,
        hqHash: nextTrack.kugouHqHash,
        sqHash: nextTrack.kugouSqHash,
        albumId: nextTrack.kugouAlbumId,
        albumAudioId: nextTrack.kugouAlbumAudioId,
        title: nextTrack.title,
        artist: nextTrack.artist,
        album: nextTrack.album,
        durationSec: nextTrack.durationSec,
        allowFallback: true,
      }).catch(() => {});
    }, 1200);
    return () => window.clearTimeout(timer);
  }, [activeCatalogSource, catalogQueue, liveStatus.enabled, repeatMode, shuffleEnabled]);

  /* ==================== Subscribe to Windows SMTC & Per-App Mixer Bridge SSE ==================== */

  const lastAutoAppleMusicRef = useRef<{ playing: boolean; key: string }>({ playing: false, key: '' });
  liveEnabledRef.current = liveStatus.enabled;

  useEffect(() => {
    if (!liveStatus.enabled) {
      lastLiveKeyRef.current = '';
    }
  }, [liveStatus.enabled]);

  useEffect(() => {
    const unsubscribe = subscribeSmtc(
      (snap) => {
        // Electron desktop manages its own Web Audio GainNode directly; never bind to external Chrome/Edge system mixer
        const hasBrowserMixer = !isElectronApp && Boolean(snap.browserAudioFound);
        setBrowserMixerActive(hasBrowserMixer);

        const isAppleMusicPlaying = Boolean(
          snap.hasSession && snap.isAppleMusic && snap.status === 'Playing'
        );
        const amTrackKey = isAppleMusicPlaying ? `${snap.title || ''}|${snap.artist || ''}` : '';

        // 非 SMTC 直连模式：若检测到本机 Apple Music 新开始播放，自动无缝切回无损联动；否则保持浏览器音量双向同步
        if (!liveEnabledRef.current) {
          const prevAm = lastAutoAppleMusicRef.current;
          const appleMusicJustStarted =
            isAppleMusicPlaying && (!prevAm.playing || prevAm.key !== amTrackKey);
          lastAutoAppleMusicRef.current = { playing: isAppleMusicPlaying, key: amTrackKey };

          if (appleMusicJustStarted) {
            liveEnabledRef.current = true;
            setCatalogTrack(null);
            setActiveCatalogSource(null);
            setStreamQualityLabel('');
            setLiveStatus((prev) => ({
              ...prev,
              enabled: true,
              bridgeOnline: true,
              lyricOffsetSec: settingsRef.current.smtcLyricOffsetSec || 0,
            }));
          } else {
            if (hasBrowserMixer && Date.now() > smtcVolLockUntilRef.current) {
              if (typeof snap.browserVolume === 'number' && Number.isFinite(snap.browserVolume)) {
                setVolume(snap.browserVolume);
              }
              if (typeof snap.browserMuted === 'boolean') {
                setMuted(snap.browserMuted);
              }
            }
            setLiveStatus((prev) => (prev.bridgeOnline ? prev : { ...prev, bridgeOnline: true }));
            return;
          }
        } else {
          lastAutoAppleMusicRef.current = { playing: isAppleMusicPlaying, key: amTrackKey };
        }

        if (!snap.hasSession || !snap.isAppleMusic) {
          lastLiveKeyRef.current = '';
          lastLiveSnapRef.current = null;
          setLiveStatus((prev) => ({
            ...prev,
            bridgeOnline: true,
            hasSession: false,
            isAppleMusic: false,
            appLabel: '等待 Apple Music',
            lyricStatus: 'idle',
          }));
          setLiveTrack({
            id: 'live-waiting',
            title: '等待 Apple Music 播放',
            artist: '打开 Windows 官方 Apple Music 点播任意歌曲',
            album: 'SMTC Live Sync',
            badge: 'LIVE',
            description: '等待媒体会话',
            duration: 180,
            coverDataUrl: createArtworkDataUrl(
              ['#111827', '#1e1b4b', '#090d1a', '#6366f1'],
              '♪',
              'SMTC READY'
            ),
            lines: makePlaceholderLines(
              '请打开 Apple Music 播放歌曲',
              '切歌后将自动提取封面流体色并匹配逐字歌词'
            ),
            isMock: false,
          });
          return;
        }

        lastLiveSnapRef.current = snap;
        const appLabel = formatAppLabel(snap.appId, snap.isAppleMusic);

        setLiveStatus((prev) => {
          if (
            prev.bridgeOnline &&
            prev.hasSession &&
            prev.isAppleMusic === Boolean(snap.isAppleMusic) &&
            prev.appLabel === appLabel
          ) {
            return prev;
          }
          return {
            ...prev,
            bridgeOnline: true,
            hasSession: true,
            isAppleMusic: Boolean(snap.isAppleMusic),
            appLabel,
          };
        });

        const netDelaySec = snap.serverTimeMs
          ? Math.max(0, Math.min(1.2, (Date.now() - snap.serverTimeMs) * 0.001))
          : 0;
        const livePos = (snap.positionSec || 0) + (snap.isPlaying ? netDelaySec : 0);
        stageRef.current?.syncExternalClock(livePos, Boolean(snap.isPlaying), snap.durationSec || 210, {
          timelineSeq: snap.timelineSeq,
          positionCalibrated: snap.positionCalibrated,
          trackKey: snap.trackKey,
        });

        // Sync live Apple Music Core Audio per-app mixer volume & shuffle/repeat back into player UI
        if (Date.now() > smtcVolLockUntilRef.current) {
          if (typeof snap.volume === 'number' && Number.isFinite(snap.volume)) {
            setVolume(snap.volume);
          }
          if (typeof snap.muted === 'boolean') {
            setMuted(snap.muted);
          }
        }
        if (typeof snap.shuffleActive === 'boolean') {
          setShuffleEnabled(snap.shuffleActive);
        }
        if (snap.repeatMode === 'off' || snap.repeatMode === 'all' || snap.repeatMode === 'one') {
          setRepeatMode(snap.repeatMode);
        }

        const trackKey = snap.trackKey || `${snap.title}|${snap.artist}`;
        if (trackKey !== lastLiveKeyRef.current) {
          lastLiveKeyRef.current = trackKey;
          liveCoverCacheRef.current = snap.coverDataUrl || '';
          const cleanLiveTitle = (snap.cleanTitle || snap.title || '').trim();
          const isPlaceholderTitle =
            !cleanLiveTitle ||
            /^(正在连接|正在加载|connecting|loading|waiting)/i.test(cleanLiveTitle);
          if (!isPlaceholderTitle) {
            const liveRecentItem: LibraryTrackItem = {
              id: `smtc:${trackKey}`,
              rawId: trackKey,
              backend: 'smtc',
              title: cleanLiveTitle,
              artist: snap.cleanArtist || snap.artist || '',
              album: snap.cleanAlbum || snap.album || '',
              durationSec: Math.round(snap.durationSec || 0),
              artworkUrl: snap.coverDataUrl || '',
            };
            setRestoredLastTrack(liveRecentItem);
            saveLastPlayedTrack(liveRecentItem);
            void recordRecentTrackApi(liveRecentItem).then((res) => {
              if (res.ok && res.recent) setRecentTracks(res.recent);
            });
          }
          void loadLyricsForLiveSnap(snap, false);
        } else if (snap.coverChanged && snap.coverDataUrl) {
          // Delayed fresh thumbnail arrived from Apple Music SMTC -> update cover cleanly
          liveCoverCacheRef.current = snap.coverDataUrl;
          const liveId = `live-${snap.trackKey || snap.cleanTitle || snap.title || ''}`;
          setLiveTrack((prev) =>
            prev && prev.id === liveId ? { ...prev, coverDataUrl: snap.coverDataUrl || prev.coverDataUrl } : prev
          );
        }
      },
      (online) => {
        if (!online) setBrowserMixerActive(false);
        setLiveStatus((prev) => (prev.bridgeOnline === online ? prev : { ...prev, bridgeOnline: online }));
      }
    );

    return unsubscribe;
  }, [loadLyricsForLiveSnap]);

  /* ==================== Catalog Navigation Handlers ==================== */

  const pushProfileBackSnapshot = useCallback(() => {
    setProfileNavStack((prev) => [
      ...prev.slice(-14),
      { tab: shellTab, artistTarget, albumTarget },
    ]);
  }, [albumTarget, artistTarget, shellTab]);

  const handleOpenArtist = useCallback(
    (target: ArtistRouteTarget) => {
      const cleanName = String(target.name || '').trim();
      const cleanId = String(target.id || '').trim();
      if (!cleanName && !cleanId) {
        showHintBriefly('当前曲目缺少艺人信息');
        return;
      }
      pushProfileBackSnapshot();
      setArtistTarget({
        backend: target.backend || browsePlatform,
        id: cleanId,
        name: cleanName || '艺人',
        artworkUrl: target.artworkUrl,
      });
      setShellTab('artist');
    },
    [browsePlatform, pushProfileBackSnapshot, showHintBriefly]
  );

  const handleOpenAlbum = useCallback(
    (target: AlbumRouteTarget) => {
      const cleanTitle = String(target.title || '').trim();
      const cleanId = String(target.id || '').trim();
      if (!cleanTitle && !cleanId) {
        showHintBriefly('当前曲目缺少专辑信息');
        return;
      }
      pushProfileBackSnapshot();
      setAlbumTarget({
        backend: target.backend || browsePlatform,
        id: cleanId,
        title: cleanTitle || '专辑',
        artist: String(target.artist || '').trim(),
        artworkUrl: target.artworkUrl,
      });
      setShellTab('album');
    },
    [browsePlatform, pushProfileBackSnapshot, showHintBriefly]
  );

  const handleBackFromProfile = useCallback(() => {
    setProfileNavStack((prev) => {
      if (prev.length === 0) {
        setShellTab(prevTabBeforeDetail || 'home');
        return prev;
      }
      const nextStack = prev.slice(0, -1);
      const last = prev[prev.length - 1];
      setArtistTarget(last.artistTarget);
      setAlbumTarget(last.albumTarget);
      setShellTab(last.tab);
      return nextStack;
    });
  }, [prevTabBeforeDetail]);

  const handleOpenCard = useCallback(
    async (card: CatalogCard) => {
      const kindLower = String(card.kind || '').toLowerCase();
      if (kindLower.includes('artist')) {
        handleOpenArtist({
          backend: card.backend,
          id: card.id,
          name: card.title,
          artworkUrl: card.artworkUrl,
        });
        return;
      }
      if (kindLower.includes('album')) {
        handleOpenAlbum({
          backend: card.backend,
          id: card.id,
          title: card.title,
          artist: card.subtitle || '',
          artworkUrl: card.artworkUrl,
        });
        return;
      }
      if (card.backend === 'itunes') {
        await handleOpenInAppleMusic({
          appleMusicUrl: card.appleMusicUrl,
          title: card.title,
          artist: card.subtitle,
          album: card.title,
          autoPlay: true,
        });
        return;
      }
      const reqSeq = ++detailRequestSeqRef.current;
      setPrevTabBeforeDetail(shellTab === 'detail' ? prevTabBeforeDetail : shellTab);
      setShellTab('detail');
      setLoadingDetail(true);
      setDetailError('');
      try {
        const d = await fetchCatalogDetail(card.backend, card.kind, card.id, card.title);
        if (reqSeq !== detailRequestSeqRef.current) return;
        setDetail(d);
      } catch (err) {
        if (reqSeq !== detailRequestSeqRef.current) return;
        setDetailError((err as Error).message || '加载详情失败');
      } finally {
        if (reqSeq === detailRequestSeqRef.current) {
          setLoadingDetail(false);
        }
      }
    },
    [handleOpenAlbum, handleOpenArtist, handleOpenInAppleMusic, prevTabBeforeDetail, shellTab]
  );

  const handleSearchSubmit = useCallback(
    async (q: string) => {
      const requestSeq = ++searchRequestSeqRef.current;
      searchAbortRef.current?.abort();
      searchAbortRef.current = null;
      setSearchQuery(q);
      if (!q) {
        setSearching(false);
        return;
      }
      const controller = new AbortController();
      searchAbortRef.current = controller;
      setShellTab('search');
      setSearching(true);
      try {
        // Always fetch aggregated results across QQ Music + NetEase + Apple Music in parallel
        // so switching platform tabs in the Search page is instant!
        const res = await searchCatalog('all', q, appSettings.storefront, controller.signal);
        if (requestSeq !== searchRequestSeqRef.current) return;
        setSearchResult(res);
      } catch (err) {
        if (controller.signal.aborted || requestSeq !== searchRequestSeqRef.current) return;
        showHintBriefly((err as Error).message || '搜索失败');
      } finally {
        if (requestSeq === searchRequestSeqRef.current) {
          setSearching(false);
        }
      }
    },
    [appSettings.storefront, showHintBriefly]
  );

  const handleChangeSearchFilter = useCallback(
    (filter: SearchSourceFilter) => {
      setSearchFilter(filter);
      if (searchQuery && (!searchResult || (!searchResult.byPlatform && searchResult.backend !== filter))) {
        const requestSeq = ++searchRequestSeqRef.current;
        searchAbortRef.current?.abort();
        const controller = new AbortController();
        searchAbortRef.current = controller;
        setSearching(true);
        void searchCatalog(filter === 'all' ? 'all' : filter, searchQuery, appSettings.storefront, controller.signal)
          .then((res) => {
            if (requestSeq === searchRequestSeqRef.current) setSearchResult(res);
          })
          .catch((err) => {
            if (!controller.signal.aborted && requestSeq === searchRequestSeqRef.current) {
              showHintBriefly((err as Error).message || '切换搜索源失败');
            }
          })
          .finally(() => {
            if (requestSeq === searchRequestSeqRef.current) setSearching(false);
          });
      }
    },
    [appSettings.storefront, searchQuery, searchResult, showHintBriefly]
  );

  /* ==================== Playback, Lyric Switching & File Drop Handlers ==================== */

  const handleToggleLiveSync = useCallback(() => {
    setLiveStatus((prev) => {
      const nextEnabled = !prev.enabled;
      if (nextEnabled) {
        setCatalogTrack(null);
        setActiveCatalogSource(null);
        setStreamQualityLabel('');
        return {
          ...prev,
          enabled: true,
          lyricOffsetSec: settingsRef.current.smtcLyricOffsetSec || 0,
        };
      }
      return {
        ...prev,
        enabled: false,
        lyricOffsetSec: localLyricOffsetSec,
      };
    });
  }, [localLyricOffsetSec]);

  const handleSelectTrack = useCallback((trackId: string) => {
    if (
      liveEnabledRef.current &&
      lastLiveSnapRef.current?.isAppleMusic &&
      lastLiveSnapRef.current?.status === 'Playing'
    ) {
      const amKey = `${lastLiveSnapRef.current.title || ''}|${lastLiveSnapRef.current.artist || ''}`;
      lastAutoAppleMusicRef.current = { playing: true, key: amKey };
      void sendSmtcControl('pause');
    }
    setLocalLyricOffsetSec(0);
    liveEnabledRef.current = false;
    setLiveStatus((prev) =>
      prev.enabled || prev.lyricOffsetSec !== 0
        ? { ...prev, enabled: false, lyricOffsetSec: 0 }
        : prev
    );
    setCatalogTrack(null);
    setActiveCatalogSource(null);
    setStreamQualityLabel('');
    setActiveTrackId(trackId);
  }, []);

  const handleChangeLyricOffset = useCallback((offsetSec: number) => {
    const clamped = Math.max(-3.0, Math.min(3.0, Math.round(offsetSec * 100) / 100));
    setLiveStatus((prev) => {
      if (prev.enabled) {
        setAppSettings((s) => ({ ...s, smtcLyricOffsetSec: clamped }));
        void updateAppSettings({ smtcLyricOffsetSec: clamped }).catch(() => {});
      } else {
        setLocalLyricOffsetSec(clamped);
      }
      return { ...prev, lyricOffsetSec: clamped };
    });
  }, []);

  /** 仅切换当前曲目词源（切歌自动恢复全局默认，绝不偷偷覆写全局设置） */
  const handleChangeLyricSourcePref = useCallback(
    (pref: LyricSourcePref) => {
      setLiveStatus((prev) => ({ ...prev, lyricSourcePref: pref }));

      if (liveStatus.enabled && lastLiveSnapRef.current) {
        void loadLyricsForLiveSnap(lastLiveSnapRef.current, true, pref);
      } else if (activeCatalogSource) {
        void loadLyricsForCatalogTrack(activeCatalogSource, true, pref);
      }
    },
    [activeCatalogSource, liveStatus.enabled, loadLyricsForCatalogTrack, loadLyricsForLiveSnap]
  );

  /** 显式将指定词源保存为全局默认偏好（失败时诚实回滚并提示） */
  const handleSetGlobalLyricSourcePref = useCallback(
    async (pref: LyricSourcePref) => {
      const prevPref = settingsRef.current.lyricSourcePref;
      try {
        const saved = await updateAppSettings({ lyricSourcePref: pref });
        setAppSettings(saved);
        setLiveStatus((prev) => ({ ...prev, lyricSourcePref: saved.lyricSourcePref }));
        showHintBriefly('已保存为全局默认词源偏好');
      } catch (err) {
        setAppSettings((s) => ({ ...s, lyricSourcePref: prevPref }));
        const msg = err instanceof Error ? err.message : '网络或桥接异常';
        showHintBriefly(`保存全局词源失败：${msg}`);
      }
    },
    [showHintBriefly]
  );

  const handleRefetchLiveLyrics = useCallback(() => {
    if (liveStatus.enabled && lastLiveSnapRef.current) {
      void loadLyricsForLiveSnap(lastLiveSnapRef.current, true);
    } else if (activeCatalogSource) {
      void loadLyricsForCatalogTrack(activeCatalogSource, true);
    }
  }, [activeCatalogSource, liveStatus.enabled, loadLyricsForCatalogTrack, loadLyricsForLiveSnap]);

  const handleChangeConfig = useCallback((patch: Partial<EngineConfig>) => {
    setConfig((prev) => {
      const next = { ...prev, ...patch };
      savePersistedEngineConfig(next);
      return next;
    });
  }, []);

  const handleResetConfig = useCallback(() => {
    setConfig(DEFAULT_ENGINE_CONFIG);
    try {
      window.localStorage.removeItem(ENGINE_CONFIG_STORAGE_KEY);
    } catch {}
  }, []);

  const handleExternalControl = useCallback(
    async (action: SmtcControlAction, positionSec?: number): Promise<SmtcControlResult> => {
      const res = await sendSmtcControl(action, positionSec);
      if (action === 'seek' && !res.ok) {
        if (res.reason === 'ISOLATED_DESKTOP') {
          showHintBriefly('桥接服务当前在隔离桌面中运行，请双击项目根目录的 start-live.cmd 启动以解锁进度跳转');
        } else if (res.reason === 'WINDOW_MINIMIZED' || res.reason === 'NO_WINDOW') {
          showHintBriefly('Apple Music 最小化或窗口关闭时无法跳转进度，请保持 Apple Music 窗口展开（可放后台）');
        } else if (res.reason === 'NO_SLIDER') {
          showHintBriefly('未检测到 Apple Music 进度条控件（请确保窗口未折叠为极简模式）');
        } else {
          showHintBriefly('当前外部播放器未开放远程进度跳转接口');
        }
      }
      return res;
    },
    [showHintBriefly]
  );

  const handleChangeVolume = useCallback(
    (vol: number) => {
      const clamped = Math.max(0, Math.min(1, Math.round(vol * 100) / 100));
      const nextMuted = clamped > 0.001 ? false : latestAudioVolRef.current.muted;
      latestAudioVolRef.current = { volume: clamped, muted: nextMuted };
      setVolume(clamped);
      if (clamped > 0.001 && muted) {
        setMuted(false);
      }
      const useExternalBrowserMixer = !isElectronApp && browserMixerActive;
      if (liveStatus.enabled || useExternalBrowserMixer) {
        const mixerAction = liveStatus.enabled ? 'volume' : 'browser_volume';
        smtcVolLockUntilRef.current = Date.now() + 380;
        smtcVolPendingRef.current = clamped;
        if (smtcVolSendTimerRef.current === null) {
          smtcVolSendTimerRef.current = window.setTimeout(() => {
            smtcVolSendTimerRef.current = null;
            const target = smtcVolPendingRef.current;
            smtcVolPendingRef.current = null;
            if (typeof target === 'number') {
              void sendSmtcControl({ action: mixerAction, volume: target });
            }
          }, 36);
        }
      }
      if (!liveStatus.enabled) {
        setAppSettings((s) => ({
          ...s,
          playbackVolume: clamped,
          playbackMuted: clamped > 0.001 ? false : s.playbackMuted,
        }));
        if (volPersistTimerRef.current !== null) window.clearTimeout(volPersistTimerRef.current);
        volPersistTimerRef.current = window.setTimeout(() => {
          volPersistTimerRef.current = null;
          const latest = latestAudioVolRef.current;
          void updateAppSettings({
            playbackVolume: latest.volume,
            playbackMuted: latest.muted,
          }).catch(() => {});
        }, 320);
      }
    },
    [browserMixerActive, isElectronApp, liveStatus.enabled, muted]
  );

  const handleToggleMute = useCallback(() => {
    const nextMuted = !latestAudioVolRef.current.muted;
    latestAudioVolRef.current = { ...latestAudioVolRef.current, muted: nextMuted };
    setMuted(nextMuted);

    // Cancel any queued debounced volume write / mixer command so it cannot overwrite the newer mute state
    if (volPersistTimerRef.current !== null) {
      window.clearTimeout(volPersistTimerRef.current);
      volPersistTimerRef.current = null;
    }
    if (smtcVolSendTimerRef.current !== null) {
      window.clearTimeout(smtcVolSendTimerRef.current);
      smtcVolSendTimerRef.current = null;
      smtcVolPendingRef.current = null;
    }

    const useExternalBrowserMixer = !isElectronApp && browserMixerActive;
    if (liveStatus.enabled) {
      smtcVolLockUntilRef.current = Date.now() + 380;
      void sendSmtcControl({ action: 'mute', muted: nextMuted });
    } else {
      if (useExternalBrowserMixer) {
        smtcVolLockUntilRef.current = Date.now() + 380;
        void sendSmtcControl({ action: 'browser_mute', muted: nextMuted });
      }
      setAppSettings((s) => ({ ...s, playbackMuted: nextMuted }));
      void updateAppSettings({
        playbackVolume: latestAudioVolRef.current.volume,
        playbackMuted: nextMuted,
      }).catch(() => {});
    }
  }, [browserMixerActive, isElectronApp, liveStatus.enabled]);

  const normFavKey = useCallback((title?: string, artist?: string) => {
    const t = String(title || '').trim().toLowerCase().replace(/\s+/g, ' ');
    const a = String(artist || '').trim().toLowerCase().replace(/\s+/g, ' ');
    return t ? `meta:${t}|${a}` : '';
  }, []);

  const buildCanonicalTrackKey = useCallback(
    (tr: { id?: string; title?: string; artist?: string; backend?: string }) => {
      const backend = String(tr.backend || '').trim().toLowerCase();
      const id = String(tr.id || '').trim();
      if (id) {
        if (!backend || id.toLowerCase().startsWith(`${backend}:`)) return id;
        return `${backend}:${id}`;
      }
      const t = String(tr.title || '').trim().toLowerCase().replace(/\s+/g, ' ');
      const a = String(tr.artist || '').trim().toLowerCase().replace(/\s+/g, ' ');
      if (t) return backend ? `meta:${backend}:${t}|${a}` : `meta:${t}|${a}`;
      return '';
    },
    []
  );

  /** 本地资料库归属（`+` / `✓`），与平台红心 / 星标独立 */
  const isTrackInLocalLibrary = useCallback(
    (tr: { id?: string; title?: string; artist?: string; backend?: string }) => {
      if (!tr) return false;
      const key = buildCanonicalTrackKey(tr);
      const metaKey = normFavKey(tr.title, tr.artist);
      return favorites.some((f) => {
        if (key && (f.key === key || buildCanonicalTrackKey(f) === key)) return true;
        if (tr.id && f.id === tr.id && (!tr.backend || f.backend === tr.backend)) return true;
        if (!tr.id && metaKey && normFavKey(f.title, f.artist) === metaKey) return true;
        return false;
      });
    },
    [buildCanonicalTrackKey, favorites, normFavKey]
  );

  /** 星标喜欢状态（`★`），对齐 iOS FavoriteCoordinator：三端已同步镜像 + 本机星标，与本地资料库归属解耦 */
  const isTrackFavorited = useCallback(
    (tr: { id?: string; rawId?: string; title?: string; artist?: string; backend?: string }) => {
      if (!tr) return false;
      const backend = String(tr.backend || '').toLowerCase();
      const raw = String(tr.rawId || tr.id || '').trim();
      const syncPrefs = appSettings.favoriteSync || { netease: true, qq: true, kugou: true };

      if (backend === 'netease' || raw.startsWith('ne:') || raw.startsWith('netease:')) {
        const sid = raw.replace(/^(?:ne-song:|ne:|netease:)/i, '');
        const entry = platformLibraries.netease;
        if (entry?.loggedIn && syncPrefs.netease !== false && entry.snapshot) {
          if (entry.snapshot.likedSongKeys.includes(`netease:song_id:${sid}`)) return true;
          if (entry.snapshot.coverage === 'complete') return false;
        }
        if (tr.id && neteaseLikedIds.includes(tr.id)) return true;
      } else if (backend === 'qq' || raw.startsWith('qq:')) {
        const mid = raw.replace(/^(?:qq-song:|qq:)/i, '');
        const entry = platformLibraries.qq;
        if (entry?.loggedIn && syncPrefs.qq !== false && entry.snapshot) {
          if (entry.snapshot.likedSongKeys.includes(`qq:song_mid:${mid}`)) return true;
          if (entry.snapshot.coverage === 'complete') return false;
        }
      } else if (backend === 'kugou' || raw.startsWith('kugou:') || raw.startsWith('kg:')) {
        const hash = raw.replace(/^(?:kugou:|kg:)/i, '').toLowerCase();
        const entry = platformLibraries.kugou;
        if (entry?.loggedIn && syncPrefs.kugou !== false && entry.snapshot) {
          if (entry.snapshot.likedSongKeys.includes(`kugou:hash:${hash}`)) return true;
          if (entry.snapshot.coverage === 'complete') return false;
        }
      }

      const key = buildCanonicalTrackKey(tr);
      if (key && starredKeys.includes(key)) return true;
      if (tr.id && starredKeys.includes(tr.id)) return true;
      // Compatibility with iOS 4-segment strictKey (e.g. qq:song_mid::MID, netease:song_id::ID, itunes:catalog_id:cn:ID)
      const strippedRaw = raw.replace(/^(?:qq-song:|ne-song:|ne:|netease:|qq:|kugou:|kg:|itunes:|am:|apple_music:)/i, '');
      if (strippedRaw) {
        const altKeys = [
          backend ? `${backend}:${strippedRaw}` : '',
          backend === 'qq' ? `qq:song_mid::${strippedRaw}` : '',
          backend === 'netease' ? `netease:song_id::${strippedRaw}` : '',
          backend === 'kugou' ? `kugou:hash::${strippedRaw.toLowerCase()}` : '',
          backend === 'itunes' || backend === 'apple_music' ? `itunes:${strippedRaw}` : '',
          backend === 'itunes' || backend === 'apple_music' ? `itunes:am:${strippedRaw}` : '',
        ].filter(Boolean);
        if (altKeys.some((k) => starredKeys.includes(k))) return true;
        if (
          (backend === 'itunes' || backend === 'apple_music') &&
          starredKeys.some(
            (k) =>
              (k.startsWith('itunes:catalog_id:') || k.startsWith('apple_music:catalog_id:')) &&
              k.endsWith(`:${strippedRaw}`)
          )
        ) {
          return true;
        }
      }
      return false;
    },
    [appSettings.favoriteSync, buildCanonicalTrackKey, neteaseLikedIds, platformLibraries, starredKeys]
  );

  const currentLibraryTrack = useMemo<LibraryTrackItem>(() => {
    if (liveStatus.enabled && lastLiveSnapRef.current?.hasSession) {
      const snap = lastLiveSnapRef.current;
      const key = snap.trackKey || `${snap.title}|${snap.artist}`;
      return {
        id: `smtc:${key}`,
        rawId: key,
        backend: 'smtc',
        title: snap.cleanTitle || snap.title || displayedTrack.title,
        artist: snap.cleanArtist || snap.artist || displayedTrack.artist,
        album: snap.cleanAlbum || snap.album || displayedTrack.album,
        durationSec: Math.round(snap.durationSec || displayedTrack.duration || 0),
        artworkUrl: displayedTrack.coverDataUrl || '',
      };
    }
    if (activeCatalogSource) {
      return {
        id: activeCatalogSource.id,
        rawId: activeCatalogSource.rawId,
        mediaMid: activeCatalogSource.mediaMid,
        qqSongId: activeCatalogSource.qqSongId,
        kugouFileId: activeCatalogSource.kugouFileId,
        kugouHqHash: activeCatalogSource.kugouHqHash,
        kugouSqHash: activeCatalogSource.kugouSqHash,
        kugouAlbumId: activeCatalogSource.kugouAlbumId,
        kugouAlbumAudioId: activeCatalogSource.kugouAlbumAudioId,
        backend: activeCatalogSource.backend,
        title: activeCatalogSource.title,
        artist: activeCatalogSource.artist,
        album: activeCatalogSource.album,
        durationSec: activeCatalogSource.durationSec,
        artworkUrl: activeCatalogSource.artworkUrl,
        previewUrl: activeCatalogSource.previewUrl,
        traits: activeCatalogSource.traits,
      };
    }
    if (!activeLocalTrack && restoredLastTrack) {
      return restoredLastTrack;
    }
    return {
      id: displayedTrack.id,
      rawId: displayedTrack.id,
      backend: 'local',
      title: displayedTrack.title,
      artist: displayedTrack.artist,
      album: displayedTrack.album,
      durationSec: Math.round(displayedTrack.duration || 0),
      artworkUrl: displayedTrack.coverDataUrl || '',
    };
  }, [activeCatalogSource, activeLocalTrack, displayedTrack, liveStatus.enabled, restoredLastTrack]);

  const currentTrackFavorited = useMemo(
    () => isTrackFavorited(currentLibraryTrack),
    [currentLibraryTrack, isTrackFavorited]
  );

  const currentTrackInLocalLibrary = useMemo(
    () => isTrackInLocalLibrary(currentLibraryTrack),
    [currentLibraryTrack, isTrackInLocalLibrary]
  );

  /** 仅增删本机资料库（`+` / `✓`），绝不改写星标或远端平台红心 */
  const handleToggleLocalLibraryItem = useCallback(
    async (item: LibraryTrackItem) => {
      const currentlyInLib = isTrackInLocalLibrary(item);
      const nextInLib = !currentlyInLib;
      const key = buildCanonicalTrackKey(item);
      const metaKey = normFavKey(item.title, item.artist);

      setFavorites((prev) => {
        const filtered = prev.filter((f) => {
          if (key && (f.key === key || buildCanonicalTrackKey(f) === key)) return false;
          if (item.id && f.id === item.id && f.backend === item.backend) return false;
          if (!item.id && metaKey && normFavKey(f.title, f.artist) === metaKey) return false;
          return true;
        });
        return nextInLib ? [{ ...item, key, addedAt: Date.now() }, ...filtered] : filtered;
      });

      try {
        const res = await setLocalLibraryMembershipApi(item, nextInLib);
        if (res.ok && res.favorites) {
          setFavorites(res.favorites);
        }
        showHintBriefly(nextInLib ? `已添加到本地资料库：${item.title}` : `已从本地资料库移除：${item.title}`);
      } catch {
        showHintBriefly(nextInLib ? `已添加到本地资料库：${item.title}` : `已从本地资料库移除：${item.title}`);
      }
    },
    [buildCanonicalTrackKey, isTrackInLocalLibrary, normFavKey, showHintBriefly]
  );

  /** 仅切换星标喜欢（`★`）并按原曲来源平台同步红心，与本地资料库独立 */
  const handleToggleFavoriteItem = useCallback(
    async (item: LibraryTrackItem) => {
      const currentlyLiked = isTrackFavorited(item);
      const nextLiked = !currentlyLiked;
      const key = buildCanonicalTrackKey(item);

      setStarredKeys((prev) => {
        const nextSet = new Set(prev);
        if (nextLiked) {
          if (key) nextSet.add(key);
        } else {
          if (key) nextSet.delete(key);
          if (item.id) nextSet.delete(item.id);
        }
        return Array.from(nextSet);
      });
      if (item.backend === 'netease' && item.id) {
        setNeteaseLikedIds((prev) =>
          nextLiked
            ? prev.includes(item.id)
              ? prev
              : [item.id, ...prev]
            : prev.filter((id) => id !== item.id)
        );
      }

      try {
        const res = await setStarredTrackApi(item, nextLiked);
        if (res.ok && res.starredKeys) {
          setStarredKeys(res.starredKeys);
        }
        if (res.platforms) {
          setPlatformLibraries(res.platforms);
        }
        if (res.cloudMessage) {
          showHintBriefly(res.cloudMessage);
        } else {
          showHintBriefly(nextLiked ? `已点亮星标：${item.title}` : `已取消星标：${item.title}`);
        }
      } catch {
        showHintBriefly(nextLiked ? `已点亮星标：${item.title}` : `已取消星标：${item.title}`);
      }
    },
    [buildCanonicalTrackKey, isTrackFavorited, showHintBriefly]
  );

  const handleToggleCurrentFavorite = useCallback(() => {
    if (liveStatus.enabled && !liveStatus.hasSession) {
      showHintBriefly('请先在 Apple Music 中播放歌曲');
      return;
    }
    void handleToggleFavoriteItem(currentLibraryTrack);
  }, [currentLibraryTrack, handleToggleFavoriteItem, liveStatus.enabled, liveStatus.hasSession, showHintBriefly]);

  const handleToggleCurrentLocalLibrary = useCallback(() => {
    if (liveStatus.enabled && !liveStatus.hasSession) {
      showHintBriefly('请先在 Apple Music 中播放歌曲');
      return;
    }
    void handleToggleLocalLibraryItem(currentLibraryTrack);
  }, [
    currentLibraryTrack,
    handleToggleLocalLibraryItem,
    liveStatus.enabled,
    liveStatus.hasSession,
    showHintBriefly,
  ]);

  const handleAddAlbumToQueue = useCallback(
    (albumTracks: CatalogTrack[], albumTitle: string) => {
      if (!albumTracks || albumTracks.length === 0) return;
      const stampedAdditions = albumTracks.map((t) => ensureQueueEntry(t, true));
      setCatalogQueue((prev) => {
        if (!activeCatalogSource) return [...prev, ...stampedAdditions];
        const curIdx = findActiveQueueIndex(prev, activeCatalogSource);
        if (curIdx < 0) return [...prev, ...stampedAdditions];
        const copy = [...prev];
        copy.splice(curIdx + 1, 0, ...stampedAdditions);
        return copy;
      });
      showHintBriefly(`已将专辑《${albumTitle}》共 ${albumTracks.length} 首加入待播清单`);
    },
    [activeCatalogSource, ensureQueueEntry, findActiveQueueIndex, showHintBriefly]
  );

  const handleToggleShuffle = useCallback(() => {
    const next = !shuffleEnabled;
    setShuffleEnabled(next);
    if (liveStatus.enabled) {
      void sendSmtcControl({ action: 'shuffle', shuffle: next }).then((res) => {
        if (!res.ok) {
          showHintBriefly(
            res.reason === 'ISOLATED_DESKTOP'
              ? '请通过 start-live.cmd 在本机桌面启动桥接服务以支持联动切换随机模式'
              : 'Apple Music 最小化时无法切换随机模式，请保持窗口展开'
          );
        }
      });
    } else {
      showHintBriefly(next ? '已开启随机播放' : '已关闭随机播放');
    }
  }, [liveStatus.enabled, showHintBriefly, shuffleEnabled]);

  const handleCycleRepeat = useCallback(() => {
    const next: RepeatMode = repeatMode === 'off' ? 'all' : repeatMode === 'all' ? 'one' : 'off';
    setRepeatMode(next);
    const label = next === 'one' ? '单曲循环' : next === 'all' ? '列表循环' : '顺序播放';
    if (liveStatus.enabled) {
      void sendSmtcControl({ action: 'repeat', repeatMode: next }).then((res) => {
        if (!res.ok) {
          showHintBriefly(
            res.reason === 'ISOLATED_DESKTOP'
              ? '请通过 start-live.cmd 在本机桌面启动桥接服务以支持联动切换循环模式'
              : 'Apple Music 最小化时无法切换循环模式，请保持窗口展开'
          );
        }
      });
    } else {
      showHintBriefly(`播放模式：${label}`);
    }
  }, [liveStatus.enabled, repeatMode, showHintBriefly]);

  const handlePlayNext = useCallback(
    (track: CatalogTrack) => {
      const nextEntry = ensureQueueEntry(track, true);
      setCatalogQueue((prev) => {
        if (!activeCatalogSource) {
          return [nextEntry, ...prev];
        }
        const curIdx = findActiveQueueIndex(prev, activeCatalogSource);
        if (curIdx < 0) return [ensureQueueEntry(activeCatalogSource), nextEntry, ...prev];
        const copy = [...prev];
        copy.splice(curIdx + 1, 0, nextEntry);
        return copy;
      });
      showHintBriefly(`已添加为下一首播放：${track.title}`);
    },
    [activeCatalogSource, ensureQueueEntry, findActiveQueueIndex, showHintBriefly]
  );

  const handleRemoveQueueTrack = useCallback((entryIdOrTrackId: string) => {
    setCatalogQueue((prev) => {
      const hasEntryMatch = prev.some((t) => t.queueEntryId === entryIdOrTrackId);
      if (hasEntryMatch) {
        return prev.filter((t) => t.queueEntryId !== entryIdOrTrackId);
      }
      return prev.filter((t) => t.id !== entryIdOrTrackId);
    });
  }, []);

  /** 待播清单拖拽重排：按 upNext 展示顺序移动，同时保持当前播放曲目不中断 */
  const handleReorderQueue = useCallback(
    (fromUpNextIdx: number, toUpNextIdx: number) => {
      if (fromUpNextIdx === toUpNextIdx) return;
      setCatalogQueue((prev) => {
        if (prev.length < 2) return prev;
        const curIdx = findActiveQueueIndex(prev, activeCatalogSource);
        const upNext =
          curIdx >= 0
            ? [...prev.slice(curIdx + 1), ...prev.slice(0, curIdx)]
            : [...prev];
        if (
          fromUpNextIdx < 0 ||
          toUpNextIdx < 0 ||
          fromUpNextIdx >= upNext.length ||
          toUpNextIdx >= upNext.length
        ) {
          return prev;
        }
        const [moved] = upNext.splice(fromUpNextIdx, 1);
        upNext.splice(toUpNextIdx, 0, moved);
        return curIdx >= 0 ? [prev[curIdx], ...upNext] : upNext;
      });
    },
    [activeCatalogSource, findActiveQueueIndex]
  );

  const handleClearQueue = useCallback(() => {
    setCatalogQueue(activeCatalogSource ? [activeCatalogSource] : []);
    showHintBriefly('已清空待播列表');
  }, [activeCatalogSource, showHintBriefly]);

  const handlePlayLibraryItem = useCallback(
    async (item: LibraryTrackItem, list?: LibraryTrackItem[]) => {
      if (
        item.backend === 'netease' ||
        item.backend === 'qq' ||
        item.backend === 'kugou' ||
        item.backend === 'itunes'
      ) {
        const toCatalog = (it: LibraryTrackItem): CatalogTrack => ({
          id: it.id,
          rawId: it.rawId,
          mediaMid: it.mediaMid,
          qqSongId: it.qqSongId,
          kugouFileId: it.kugouFileId,
          kugouHqHash: it.kugouHqHash,
          kugouSqHash: it.kugouSqHash,
          kugouAlbumId: it.kugouAlbumId,
          kugouAlbumAudioId: it.kugouAlbumAudioId,
          backend: it.backend as 'netease' | 'qq' | 'kugou' | 'itunes',
          title: it.title,
          artist: it.artist,
          album: it.album,
          durationSec: it.durationSec,
          artworkUrl: it.artworkUrl,
          previewUrl: it.previewUrl,
          traits: it.traits,
        });
        const playableQueue = (list || [item])
          .filter(
            (it) =>
              it.backend === 'netease' ||
              it.backend === 'qq' ||
              it.backend === 'kugou' ||
              it.backend === 'itunes'
          )
          .map(toCatalog);
        await handlePlayCatalogTrack(toCatalog(item), playableQueue.length ? playableQueue : undefined);
        return;
      }

      if (item.backend === 'local') {
        const existing = tracks.find((t) => t.id === item.id);
        if (existing) {
          handleSelectTrack(existing.id);
          return;
        }
      }

      // Saved Apple Music SMTC track -> search across all platforms and play best match
      const query = `${item.title} ${item.artist}`.trim();
      showHintBriefly(`正在全平台匹配：${item.title}…`);
      try {
        const res = await searchCatalog('all', query, appSettings.storefront);
        if (res.songs && res.songs.length > 0) {
          await handlePlayCatalogTrack(res.songs[0], res.songs);
        } else {
          void handleSearchSubmit(query);
        }
      } catch {
        void handleSearchSubmit(query);
      }
    },
    [
      appSettings.storefront,
      browsePlatform,
      handlePlayCatalogTrack,
      handleSearchSubmit,
      handleSelectTrack,
      showHintBriefly,
      tracks,
    ]
  );

  const handlePrevTrack = useCallback(() => {
    if (liveStatus.enabled) {
      void sendSmtcControl('prev');
      return;
    }
    if (activeCatalogSource && catalogQueue.length > 1) {
      if (shuffleEnabled && shuffleHistoryRef.current.length > 0) {
        const prevKey = shuffleHistoryRef.current.pop();
        const found =
          catalogQueue.find((t) => t.queueEntryId === prevKey) ||
          catalogQueue.find((t) => t.id === prevKey);
        if (found) {
          void handlePlayCatalogTrack(found, catalogQueue);
          return;
        }
      }
      const idx = findActiveQueueIndex(catalogQueue, activeCatalogSource);
      if (idx >= 0) {
        const prevItem = catalogQueue[(idx - 1 + catalogQueue.length) % catalogQueue.length];
        void handlePlayCatalogTrack(prevItem, catalogQueue);
        return;
      }
    }
    if (tracks.length === 0) return;
    const idx = tracks.findIndex((t) => t.id === activeTrackId);
    const nextIdx = (idx - 1 + tracks.length) % tracks.length;
    handleSelectTrack(tracks[nextIdx].id);
  }, [
    activeCatalogSource,
    activeTrackId,
    catalogQueue,
    findActiveQueueIndex,
    handlePlayCatalogTrack,
    handleSelectTrack,
    liveStatus.enabled,
    shuffleEnabled,
    tracks,
  ]);

  const advanceQueueTrack = useCallback(
    (fromEnded: boolean) => {
      if (liveStatus.enabled) {
        if (!fromEnded) void sendSmtcControl('next');
        return;
      }
      if (fromEnded && repeatMode === 'one') {
        stageRef.current?.restartFromZero();
        return;
      }
      if (activeCatalogSource && catalogQueue.length > 0) {
        if (catalogQueue.length === 1) {
          if (repeatMode === 'all' || repeatMode === 'one' || !fromEnded) {
            stageRef.current?.restartFromZero();
          }
          return;
        }
        const idx = findActiveQueueIndex(catalogQueue, activeCatalogSource);
        if (shuffleEnabled) {
          const curSlotKey = activeCatalogSource.queueEntryId || activeCatalogSource.id;
          shuffleHistoryRef.current = [...shuffleHistoryRef.current.slice(-40), curSlotKey];
          const candidates = catalogQueue.filter((t, i) => i !== idx);
          const pick = candidates[Math.floor(Math.random() * candidates.length)] || catalogQueue[0];
          void handlePlayCatalogTrack(pick, catalogQueue);
          return;
        }
        if (idx >= 0) {
          const isLast = idx === catalogQueue.length - 1;
          if (fromEnded && isLast && repeatMode === 'off') {
            showHintBriefly('播放队列已播完');
            return;
          }
          const nextItem = catalogQueue[(idx + 1) % catalogQueue.length];
          void handlePlayCatalogTrack(nextItem, catalogQueue);
          return;
        }
      }
      if (tracks.length === 0) return;
      const idx = tracks.findIndex((t) => t.id === activeTrackId);
      const nextIdx = (idx + 1) % tracks.length;
      handleSelectTrack(tracks[nextIdx].id);
    },
    [
      activeCatalogSource,
      activeTrackId,
      catalogQueue,
      findActiveQueueIndex,
      handlePlayCatalogTrack,
      handleSelectTrack,
      liveStatus.enabled,
      repeatMode,
      showHintBriefly,
      shuffleEnabled,
      tracks,
    ]
  );

  const handleNextTrack = useCallback(() => {
    advanceQueueTrack(false);
  }, [advanceQueueTrack]);

  const handleTrackEnded = useCallback(() => {
    advanceQueueTrack(true);
  }, [advanceQueueTrack]);

  const handleSeekGlobal = useCallback((sec: number) => {
    stageRef.current?.seek(sec);
  }, []);

  const handleToggleSynth = useCallback(() => {
    setConfig((prev) => ({ ...prev, synthAudioEnabled: !prev.synthAudioEnabled }));
  }, []);

  const handleRequestResumeLastTrack = useCallback((): boolean => {
    if (!liveStatus.enabled && !catalogTrack && !activeLocalTrack && restoredLastTrack) {
      void handlePlayLibraryItem(restoredLastTrack, recentTracks.length ? recentTracks : [restoredLastTrack]);
      return true;
    }
    return false;
  }, [activeLocalTrack, catalogTrack, handlePlayLibraryItem, liveStatus.enabled, recentTracks, restoredLastTrack]);

  const handleTogglePlayGlobal = useCallback(() => {
    if (handleRequestResumeLastTrack()) return;
    stageRef.current?.togglePlay();
  }, [handleRequestResumeLastTrack]);

  const handleClockTick = useCallback((nowSec: number, duration: number) => {
    miniPillRef.current?.syncProgressDOM(nowSec, duration);
  }, []);

  const handleDropFiles = useCallback(
    async (fileList: FileList) => {
      const files = Array.from(fileList);
      let foundAudio: File | null = null;
      let foundLyric: File | null = null;

      for (const f of files) {
        const lower = f.name.toLowerCase();
        if (/\.(mp3|m4a|flac|wav|ogg|aac)$/.test(lower) || f.type.startsWith('audio/')) {
          foundAudio = f;
        } else if (/\.(ttml|xml|yrc|lrc|txt)$/.test(lower)) {
          foundLyric = f;
        }
      }

      if (foundLyric && !foundAudio && (liveStatus.enabled ? liveTrack : catalogTrack)) {
        const text = await foundLyric.text();
        const parsed = parseLyricsAuto(text, foundLyric.name);
        if (parsed.length > 0) {
          // Invalidate any in-flight network lyric request so it can never overwrite user-dropped lyrics
          lyricRequestSeqRef.current += 1;
          if (liveStatus.enabled && liveTrack) {
            setLiveTrack((prev) => (prev ? { ...prev, lines: parsed } : prev));
          } else if (catalogTrack) {
            setCatalogTrack((prev) => (prev ? { ...prev, lines: parsed } : prev));
          }
          setLiveStatus((prev) => ({
            ...prev,
            lyricStatus: 'matched',
            lyricSource: `本地覆盖 · ${foundLyric.name}`,
            matchedLyricSource: null,
            syllableSynced: true,
          }));
          setDropHint(`已覆盖当前歌词：${foundLyric.name}`);
          showHintBriefly(`已覆盖当前歌词：${foundLyric.name}`);
          return;
        }
      }

      if (foundAudio) {
        if (stagedAudioRef.current?.url) {
          URL.revokeObjectURL(stagedAudioRef.current.url);
        }
        stagedAudioRef.current = {
          url: URL.createObjectURL(foundAudio),
          name: foundAudio.name.replace(/\.[^.]+$/, ''),
        };
      }

      if (foundLyric) {
        const text = await foundLyric.text();
        const parsed = parseLyricsAuto(text, foundLyric.name);
        if (parsed.length > 0) {
          stagedLyricsRef.current = {
            lines: parsed,
            name: foundLyric.name.replace(/\.[^.]+$/, ''),
          };
        } else {
          setDropHint(`未能从 ${foundLyric.name} 解析出有效歌词`);
          return;
        }
      }

      if (!stagedAudioRef.current && !stagedLyricsRef.current) {
        setDropHint('请拖入音频 (.mp3/.m4a/.flac) 或歌词 (.ttml/.yrc/.lrc)');
        return;
      }

      const title =
        stagedAudioRef.current?.name || stagedLyricsRef.current?.name || '本地测试曲目';
      const lines = stagedLyricsRef.current?.lines || activeLocalTrack?.lines || EMPTY_IDLE_TRACK.lines;
      const coverDataUrl = createArtworkDataUrl(
        ['#152238', '#41295a', '#1c1b29', '#70a1ff'],
        title.slice(0, 1).toUpperCase(),
        'LOCAL SESSION'
      );

      const localTrack = createLocalTrack({
        title,
        artist: stagedAudioRef.current
          ? stagedLyricsRef.current
            ? '本地音频 + 本地逐字歌词'
            : '本地音频（可再拖入歌词文件）'
          : '本地逐字歌词（虚拟时钟驱动）',
        lines,
        duration: Math.max(30, (lines[lines.length - 1]?.endTime ?? 25) + 3),
        audioUrl: stagedAudioRef.current?.url,
        coverDataUrl,
      });

      // If Windows Apple Music was actively playing via SMTC, pause it cleanly so sources don't overlap
      if (
        liveEnabledRef.current &&
        lastLiveSnapRef.current?.isAppleMusic &&
        lastLiveSnapRef.current?.status === 'Playing'
      ) {
        const amKey = `${lastLiveSnapRef.current.title || ''}|${lastLiveSnapRef.current.artist || ''}`;
        lastAutoAppleMusicRef.current = { playing: true, key: amKey };
        void sendSmtcControl('pause');
      }

      lyricRequestSeqRef.current += 1;
      setLocalLyricOffsetSec(0);
      liveEnabledRef.current = false;
      setLiveStatus((prev) =>
        prev.enabled || prev.lyricOffsetSec !== 0
          ? { ...prev, enabled: false, lyricOffsetSec: 0 }
          : prev
      );
      setCatalogTrack(null);
      setActiveCatalogSource(null);
      setStreamQualityLabel('');
      setTracks((prev) => {
        const withoutPrevLocal = prev.filter((t) => !t.id.startsWith('local-'));
        return [localTrack, ...withoutPrevLocal];
      });
      setActiveTrackId(localTrack.id);
      setDropHint(`已加载：${title}`);
      showHintBriefly(`已加载本地曲目：${title}`);
    },
    [activeLocalTrack?.lines, catalogTrack, liveStatus.enabled, liveTrack, showHintBriefly]
  );

  const handleToggleTranslation = useCallback(() => {
    setShowTranslation((v) => !v);
  }, []);

  /* ==================== Apple Music Fluid Sheet Open / Swipe-Down Dismiss ==================== */

  const clearSheetTimer = useCallback(() => {
    if (sheetTimerRef.current !== null) {
      window.clearTimeout(sheetTimerRef.current);
      sheetTimerRef.current = null;
    }
  }, []);

  const getCollapsedPillStyle = useCallback(() => {
    const vw = Math.max(320, window.innerWidth);
    const vh = Math.max(320, window.innerHeight);
    const rect = miniPillRef.current?.getRect();
    if (rect && rect.width > 40) {
      const tx = rect.left + rect.width * 0.5 - vw * 0.5;
      const ty = rect.top + rect.height * 0.5 - vh * 0.5;
      const scale = Math.max(0.28, Math.min(0.46, rect.width / vw));
      return { tx, ty, scale };
    }
    return { tx: 0, ty: vh * 0.43, scale: 0.36 };
  }, []);

  const openNowPlayingSheet = useCallback(
    (targetMode: 'dual' = 'dual') => {
      clearSheetTimer();
      const { tx, ty, scale } = getCollapsedPillStyle();
      setSurfaceMode(targetMode);
      setSheetPhase('opening');

      const sheetEl = sheetShellRef.current;
      const homeEl = playerBackdropRef.current;

      if (sheetEl) {
        sheetEl.style.transition = 'none';
        sheetEl.style.transform = `translate3d(${tx.toFixed(1)}px, ${ty.toFixed(1)}px, 0) scale(${scale.toFixed(4)})`;
        sheetEl.style.borderRadius = '52px';
        sheetEl.style.opacity = '0.22';
        sheetEl.style.boxShadow = '0 28px 90px rgba(0, 0, 0, 0.62), 0 0 0 1px rgba(255, 255, 255, 0.22)';
      }
      if (homeEl) {
        homeEl.style.transition = 'none';
        homeEl.style.transform = 'scale(1)';
        homeEl.style.filter = 'brightness(1)';
        homeEl.style.borderRadius = '0px';
      }

      window.requestAnimationFrame(() => {
        if (sheetEl) void sheetEl.offsetWidth;
        window.requestAnimationFrame(() => {
          if (sheetEl) {
            sheetEl.style.transition =
              'transform 480ms cubic-bezier(0.22, 1.03, 0.36, 1), border-radius 440ms cubic-bezier(0.22, 1, 0.36, 1), opacity 210ms ease-out, box-shadow 420ms ease';
            sheetEl.style.transform = 'translate3d(0px, 0px, 0) scale(1)';
            sheetEl.style.borderRadius = '0px';
            sheetEl.style.opacity = '1';
            sheetEl.style.boxShadow = '0 0 0 rgba(0, 0, 0, 0)';
          }
          if (homeEl) {
            homeEl.style.transition =
              'transform 460ms cubic-bezier(0.22, 1, 0.36, 1), filter 420ms ease, border-radius 420ms ease';
            homeEl.style.transform = 'scale(0.955)';
            homeEl.style.filter = 'brightness(0.54)';
            homeEl.style.borderRadius = '18px';
          }
        });
      });

      sheetTimerRef.current = window.setTimeout(() => {
        if (sheetEl) {
          sheetEl.style.transition = '';
          sheetEl.style.transform = '';
          sheetEl.style.borderRadius = '';
          sheetEl.style.opacity = '';
          sheetEl.style.boxShadow = '';
        }
        setSheetPhase('open');
      }, 500);
    },
    [clearSheetTimer, getCollapsedPillStyle]
  );

  const dismissNowPlayingSheet = useCallback(() => {
    if (surfaceMode !== 'dual') {
      setSurfaceMode('player');
      setSheetPhase('closed');
      return;
    }
    clearSheetTimer();
    const { tx, ty, scale } = getCollapsedPillStyle();
    setManualGlowModalOpen(false);
    setSheetPhase('closing');

    const sheetEl = sheetShellRef.current;
    const homeEl = playerBackdropRef.current;

    window.requestAnimationFrame(() => {
      if (sheetEl) {
        sheetEl.style.transition =
          'transform 410ms cubic-bezier(0.32, 0.72, 0, 1), border-radius 360ms cubic-bezier(0.32, 0.72, 0, 1), opacity 310ms cubic-bezier(0.4, 0, 0.2, 1), box-shadow 360ms ease';
        sheetEl.style.transform = `translate3d(${tx.toFixed(1)}px, ${ty.toFixed(1)}px, 0) scale(${scale.toFixed(4)})`;
        sheetEl.style.borderRadius = '56px';
        sheetEl.style.opacity = '0';
        sheetEl.style.boxShadow = '0 26px 80px rgba(0, 0, 0, 0.55), 0 0 0 1px rgba(255, 255, 255, 0.24)';
      }
      if (homeEl) {
        homeEl.style.transition =
          'transform 420ms cubic-bezier(0.22, 1, 0.36, 1), filter 380ms ease, border-radius 380ms ease';
        homeEl.style.transform = 'scale(1)';
        homeEl.style.filter = 'brightness(1)';
        homeEl.style.borderRadius = '0px';
      }
    });

    sheetTimerRef.current = window.setTimeout(() => {
      if (sheetEl) {
        sheetEl.style.transition = '';
        sheetEl.style.transform = '';
        sheetEl.style.borderRadius = '';
        sheetEl.style.opacity = '';
        sheetEl.style.boxShadow = '';
      }
      if (homeEl) {
        homeEl.style.transition = '';
        homeEl.style.transform = '';
        homeEl.style.filter = '';
        homeEl.style.borderRadius = '';
      }
      setSurfaceMode('player');
      setSheetPhase('closed');
    }, 420);
  }, [clearSheetTimer, getCollapsedPillStyle, surfaceMode]);

  const handleSheetDragMove = useCallback((dy: number) => {
    const sheetEl = sheetShellRef.current;
    const homeEl = playerBackdropRef.current;
    const vh = Math.max(360, window.innerHeight);
    const p = Math.max(0, Math.min(1, dy / (vh * 0.56)));
    const scale = 1 - p * 0.16;
    const radius = Math.min(44, Math.pow(p, 0.72) * 54);

    if (sheetEl) {
      sheetEl.style.transition = 'none';
      sheetEl.style.transform = `translate3d(0px, ${dy.toFixed(1)}px, 0) scale(${scale.toFixed(4)})`;
      sheetEl.style.borderRadius = `${radius.toFixed(1)}px`;
      sheetEl.style.opacity = `${(1 - p * 0.16).toFixed(3)}`;
      sheetEl.style.boxShadow =
        '0 32px 96px rgba(0, 0, 0, 0.62), 0 0 0 1px rgba(255, 255, 255, 0.18)';
    }
    if (homeEl) {
      homeEl.style.transition = 'none';
      homeEl.style.transform = `scale(${(0.955 + p * 0.045).toFixed(4)})`;
      homeEl.style.filter = `brightness(${(0.54 + p * 0.46).toFixed(3)})`;
      homeEl.style.borderRadius = `${((1 - p) * 18).toFixed(1)}px`;
    }
  }, []);

  const handleSheetDragEnd = useCallback(
    (dy: number, velocityY: number) => {
      if (dy > 112 || velocityY > 0.5) {
        dismissNowPlayingSheet();
        return;
      }
      // Spring cleanly back to full-screen
      const sheetEl = sheetShellRef.current;
      const homeEl = playerBackdropRef.current;
      if (sheetEl) {
        sheetEl.style.transition =
          'transform 380ms cubic-bezier(0.22, 1.08, 0.36, 1), border-radius 340ms ease, opacity 240ms ease, box-shadow 340ms ease';
        sheetEl.style.transform = 'translate3d(0px, 0px, 0) scale(1)';
        sheetEl.style.borderRadius = '0px';
        sheetEl.style.opacity = '1';
        sheetEl.style.boxShadow = '0 0 0 rgba(0, 0, 0, 0)';
      }
      if (homeEl) {
        homeEl.style.transition =
          'transform 360ms cubic-bezier(0.22, 1, 0.36, 1), filter 320ms ease, border-radius 320ms ease';
        homeEl.style.transform = 'scale(0.955)';
        homeEl.style.filter = 'brightness(0.54)';
        homeEl.style.borderRadius = '18px';
      }
      clearSheetTimer();
      sheetTimerRef.current = window.setTimeout(() => {
        if (sheetEl) {
          sheetEl.style.transition = '';
          sheetEl.style.transform = '';
          sheetEl.style.borderRadius = '';
          sheetEl.style.opacity = '';
          sheetEl.style.boxShadow = '';
        }
      }, 390);
    },
    [clearSheetTimer, dismissNowPlayingSheet]
  );

  useEffect(() => () => clearSheetTimer(), [clearSheetTimer]);

  // Electron Windows 11 frameless fluid titlebar + dynamic light/dark caption symbols + system tray media controls
  useEffect(() => {
    const desktop = window.glowDesktop;
    if (!desktop?.isElectron) return;
    document.documentElement.classList.add('electron-frameless');
    const unsub = desktop.onTrayAction((action) => {
      if (action === 'toggle-play') handleTogglePlayGlobal();
      else if (action === 'prev') handlePrevTrack();
      else if (action === 'next') handleNextTrack();
    });
    return () => {
      unsub();
      document.documentElement.classList.remove('electron-frameless');
    };
  }, [handleNextTrack, handlePrevTrack, handleTogglePlayGlobal]);

  useEffect(() => {
    const desktop = window.glowDesktop;
    if (!desktop?.isElectron) return;
    const isDarkSurface =
      (surfaceMode === 'dual' && sheetPhase !== 'closed') ||
      (surfaceMode === 'player' && (shellTab === 'artist' || shellTab === 'album'));
    void desktop.setTitlebarTheme?.(isDarkSurface ? 'dark' : 'light');
  }, [sheetPhase, shellTab, surfaceMode]);

  const handleGoToCurrentArtist = useCallback(() => {
    const rawArtist = String(displayedTrack.artist || '').trim();
    const artistId = !liveStatus.enabled && activeCatalogSource?.artistId ? activeCatalogSource.artistId : '';
    const primaryArtist = artistId
      ? rawArtist
      : rawArtist.split(/\s*[\/、]\s*/)[0]?.trim() || rawArtist;
    if (!primaryArtist && !artistId) {
      showHintBriefly('当前曲目缺少艺人信息');
      return;
    }
    const backend =
      !liveStatus.enabled && activeCatalogSource?.backend
        ? activeCatalogSource.backend
        : liveStatus.enabled
          ? 'smtc'
          : 'local';
    handleOpenArtist({
      backend,
      id: artistId,
      name: primaryArtist,
    });
    dismissNowPlayingSheet();
  }, [
    activeCatalogSource,
    dismissNowPlayingSheet,
    displayedTrack.artist,
    handleOpenArtist,
    liveStatus.enabled,
    showHintBriefly,
  ]);

  const handleGoToCurrentAlbum = useCallback(() => {
    const rawAlbum = String(displayedTrack.album || '').trim();
    const albumId = !liveStatus.enabled && activeCatalogSource?.albumId ? activeCatalogSource.albumId : '';
    const isGenericPlatformLabel = /^(网易云音乐|QQ\s*音乐|酷狗概念版|Apple\s*Music|Windows\s*SMTC)$/i.test(rawAlbum);
    const effectiveAlbum = isGenericPlatformLabel && !albumId ? displayedTrack.title : rawAlbum;
    if (!effectiveAlbum && !albumId) {
      showHintBriefly('当前曲目缺少专辑信息');
      return;
    }
    const backend =
      !liveStatus.enabled && activeCatalogSource?.backend
        ? activeCatalogSource.backend
        : liveStatus.enabled
          ? 'smtc'
          : 'local';
    handleOpenAlbum({
      backend,
      id: albumId,
      title: effectiveAlbum,
      artist: String(displayedTrack.artist || '').trim(),
      artworkUrl:
        (!liveStatus.enabled && activeCatalogSource?.artworkUrl) || displayedTrack.coverDataUrl || '',
    });
    dismissNowPlayingSheet();
  }, [
    activeCatalogSource,
    dismissNowPlayingSheet,
    displayedTrack.album,
    displayedTrack.artist,
    displayedTrack.coverDataUrl,
    displayedTrack.title,
    handleOpenAlbum,
    liveStatus.enabled,
    showHintBriefly,
  ]);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      // Ctrl+K / Cmd+K -> jump to Search and focus search input from anywhere
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        if (manualGlowModalOpen) setManualGlowModalOpen(false);
        if (surfaceMode === 'dual') dismissNowPlayingSheet();
        setShellTab('search');
        window.requestAnimationFrame(() => {
          const input = document.querySelector<HTMLInputElement>('.pl-top-search-pill input');
          input?.focus();
          input?.select();
        });
        return;
      }

      const target = e.target as HTMLElement | null;
      if (
        target instanceof HTMLInputElement ||
        target instanceof HTMLTextAreaElement ||
        target instanceof HTMLSelectElement ||
        target?.isContentEditable
      ) {
        return;
      }

      if (e.key === 'Escape') {
        if (manualGlowModalOpen) {
          setManualGlowModalOpen(false);
        } else if (queueOpen) {
          setQueueOpen(false);
        } else if (surfaceMode === 'dual') {
          dismissNowPlayingSheet();
        } else if (surfaceMode === 'player' && (shellTab === 'artist' || shellTab === 'album')) {
          handleBackFromProfile();
        }
        return;
      }

      if (manualGlowModalOpen) return;

      if ((e.ctrlKey || e.metaKey) && e.key === 'ArrowLeft') {
        e.preventDefault();
        handlePrevTrack();
      } else if ((e.ctrlKey || e.metaKey) && e.key === 'ArrowRight') {
        e.preventDefault();
        handleNextTrack();
      } else if (!e.ctrlKey && !e.metaKey && !e.altKey) {
        const lower = e.key.toLowerCase();
        if (lower === 'f') {
          if (surfaceMode === 'dual') {
            dismissNowPlayingSheet();
          } else {
            openNowPlayingSheet('dual');
          }
        } else if (lower === 'm') {
          e.preventDefault();
          handleToggleMute();
        } else if (e.key === 'ArrowLeft') {
          e.preventDefault();
          stageRef.current?.seekBy(-5);
        } else if (e.key === 'ArrowRight') {
          e.preventDefault();
          stageRef.current?.seekBy(5);
        } else if (e.key === 'ArrowUp') {
          e.preventDefault();
          handleChangeVolume(Math.min(1, Math.round((latestAudioVolRef.current.volume + 0.05) * 100) / 100));
        } else if (e.key === 'ArrowDown') {
          e.preventDefault();
          handleChangeVolume(Math.max(0, Math.round((latestAudioVolRef.current.volume - 0.05) * 100) / 100));
        } else if (e.key === ' ' && !(target instanceof HTMLButtonElement) && !(target instanceof HTMLAnchorElement)) {
          e.preventDefault();
          handleTogglePlayGlobal();
        }
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [
    dismissNowPlayingSheet,
    handleBackFromProfile,
    handleChangeVolume,
    handleNextTrack,
    handlePrevTrack,
    handleToggleMute,
    handleTogglePlayGlobal,
    manualGlowModalOpen,
    openNowPlayingSheet,
    queueOpen,
    shellTab,
    surfaceMode,
  ]);

  const diagnosticNode = useMemo(() => <DiagnosticSlotView bus={telemetryBus} />, [telemetryBus]);

  const effectiveStageMode: StageMode = 'dual';
  const isSheetActive = surfaceMode === 'dual' && sheetPhase !== 'closed';
  const isStageParked = surfaceMode === 'player' && sheetPhase === 'closed';

  return (
    <div className={`app-root-frame mode-${surfaceMode}`}>
      {window.glowDesktop?.isElectron && <div className="electron-drag-bar" aria-hidden="true" />}
      {/* Desktop Music Player Shell (Always mounted behind Now Playing sheet so swipe-down reveals it seamlessly!) */}
      <div
        ref={playerBackdropRef}
        className={`player-backdrop-layer ${
          sheetPhase === 'open' && surfaceMode === 'dual' ? 'receded' : ''
        }`}
      >
          <PlayerShell
            tab={shellTab}
            settings={appSettings}
            accounts={accounts}
            liveStatus={liveStatus}
            liveTrack={liveTrack}
            displayedTrack={displayedTrack}
            isPlaying={isPlaying}
            streamQualityLabel={streamQualityLabel}
            showTranslation={showTranslation}
            browsePlatform={browsePlatform}
            shelves={homeShelves}
            loadingHome={loadingHome}
            homeError={homeError}
            userPlaylists={userPlaylists}
            platformLibraries={platformLibraries}
            refreshingPlatforms={refreshingPlatforms}
            localTracks={tracks}
            favorites={favorites}
            starredKeys={starredKeys}
            recentTracks={recentTracks}
            detail={detail}
            loadingDetail={loadingDetail}
            detailError={detailError}
            artistTarget={artistTarget}
            albumTarget={albumTarget}
            searchQuery={searchQuery}
            searchFilter={searchFilter}
            searchResult={searchResult}
            searching={searching}
            playbackHint={playbackHint}
            miniPillRef={miniPillRef}
            sheetOpenOrTransitioning={sheetPhase === 'opening' || sheetPhase === 'open'}
            volume={volume}
            muted={muted}
            isFavorited={currentTrackFavorited}
            shuffleEnabled={shuffleEnabled}
            repeatMode={repeatMode}
            queueCount={catalogQueue.length}
            queueOpen={queueOpen}
            engineConfig={config}
            activeLocalTrackId={liveStatus.enabled || catalogTrack ? '' : (activeLocalTrack?.id || '')}
            manualGlowTrackKey={manualGlowTrackKey}
            manualGlowLines={manualGlowLines}
            manualGlowMarks={manualGlowMarks}
            dropHint={dropHint}
            diagnosticSlot={diagnosticNode}
            onChangeEngineConfig={handleChangeConfig}
            onResetEngineConfig={handleResetConfig}
            onChangeLyricOffset={handleChangeLyricOffset}
            onRefetchLiveLyrics={handleRefetchLiveLyrics}
            onManualGlowMark={handleManualGlowMark}
            onOpenManualGlowModal={() => setManualGlowModalOpen(true)}
            isTrackFavorited={isTrackFavorited}
            isTrackInLocalLibrary={isTrackInLocalLibrary}
            onChangeTab={(nextTab) => {
              if (nextTab !== 'artist' && nextTab !== 'album') {
                setProfileNavStack([]);
              }
              setShellTab(nextTab);
            }}
            onSearchSubmit={(q) => void handleSearchSubmit(q)}
            onChangeSearchFilter={handleChangeSearchFilter}
            onOpenInAppleMusic={(t) => void handleOpenInAppleMusic(t)}
            onSelectBackend={(b: MusicBackend) => void handleUpdateSettings({ activeBackend: b })}
            onSwitchBrowsePlatform={setBrowsePlatform}
            onRefreshHome={() => void loadHomeCatalog(effectiveHomeBackend)}
            onOpenCard={(c) => void handleOpenCard(c)}
            onBackFromDetail={() => setShellTab(prevTabBeforeDetail)}
            onOpenArtist={handleOpenArtist}
            onOpenAlbum={handleOpenAlbum}
            onBackFromProfile={handleBackFromProfile}
            onAddAlbumToQueue={handleAddAlbumToQueue}
            onPlayCatalogTrack={(tr, q, opts) => void handlePlayCatalogTrack(tr, q, opts)}
            onPlayNext={handlePlayNext}
            onToggleFavoriteItem={(it) => void handleToggleFavoriteItem(it)}
            onToggleLocalLibraryItem={(it) => void handleToggleLocalLibraryItem(it)}
            onPlayLibraryItem={(it, list) => void handlePlayLibraryItem(it, list)}
            onSelectLocalTrack={(id) => {
              handleSelectTrack(id);
              openNowPlayingSheet('dual');
            }}
            onTogglePlay={handleTogglePlayGlobal}
            onPrevTrack={handlePrevTrack}
            onNextTrack={handleNextTrack}
            onSeek={handleSeekGlobal}
            onChangeVolume={handleChangeVolume}
            onToggleMute={handleToggleMute}
            onToggleFavorite={handleToggleCurrentFavorite}
            onToggleShuffle={handleToggleShuffle}
            onCycleRepeat={handleCycleRepeat}
            onToggleQueue={() => setQueueOpen((v) => !v)}
            onOpenLyricsView={() => openNowPlayingSheet('dual')}
            onOpenStageMode={() => openNowPlayingSheet('dual')}
            onToggleLiveSync={handleToggleLiveSync}
            onToggleShowTranslation={handleToggleTranslation}
            onUpdateSettings={handleUpdateSettings}
            onRefreshAccounts={() => loadAccountAndSettings(true)}
            onRefreshLibrary={loadLibrary}
            onRefreshPlatformLibraries={handleRefreshPlatformLibraries}
            onDropFiles={handleDropFiles}
          />
      </div>

      {/* Always-mounted WebGL2 Lyric Stage Sheet & Continuous Audio Clock (0% GPU while closed) */}
      <div
        ref={sheetShellRef}
        className={`studio-shell immersive mode-dual ${
          isStageParked ? 'stage-parked' : ''
        } ${isSheetActive ? 'sheet-overlay-layer' : ''}`}
        aria-hidden={isStageParked}
      >
        <main className="stage-column">
          <PhoneStage
            ref={stageRef}
            track={displayedTrack}
            config={config}
            manualGlowGlyphs={manualGlowGlyphs}
            stageMode={effectiveStageMode}
            showTranslation={showTranslation}
            liveStatus={liveStatus}
            pausedVisual={isStageParked}
            streamQualityLabel={streamQualityLabel}
            volume={volume}
            muted={muted}
            externalMixerActive={!isElectronApp && !liveStatus.enabled && browserMixerActive}
            isFavorited={currentTrackFavorited}
            isInLocalLibrary={currentTrackInLocalLibrary}
            shuffleEnabled={shuffleEnabled}
            repeatMode={repeatMode}
            queueCount={catalogQueue.length}
            queueOpen={queueOpen}
            playbackHint={playbackHint}
            onPrevTrack={handlePrevTrack}
            onNextTrack={handleNextTrack}
            onToggleSynth={handleToggleSynth}
            onChangeVolume={handleChangeVolume}
            onToggleMute={handleToggleMute}
            onToggleFavorite={handleToggleCurrentFavorite}
            onToggleLocalLibrary={handleToggleCurrentLocalLibrary}
            onGoToArtist={handleGoToCurrentArtist}
            onGoToAlbum={handleGoToCurrentAlbum}
            onOpenManualGlow={() => setManualGlowModalOpen(true)}
            onToggleShuffle={handleToggleShuffle}
            onCycleRepeat={handleCycleRepeat}
            onToggleQueue={() => setQueueOpen((v) => !v)}
            onToggleTranslation={handleToggleTranslation}
            onToggleLiveSync={handleToggleLiveSync}
            onChangeLyricOffset={handleChangeLyricOffset}
            onChangeLyricSourcePref={handleChangeLyricSourcePref}
            onSetGlobalLyricSourcePref={(p) => void handleSetGlobalLyricSourcePref(p)}
            globalLyricSourcePref={appSettings.lyricSourcePref}
            onChangeConfig={handleChangeConfig}
            onRefetchLiveLyrics={handleRefetchLiveLyrics}
            onReturnToPlayer={dismissNowPlayingSheet}
            onSheetDragMove={handleSheetDragMove}
            onSheetDragEnd={handleSheetDragEnd}
            onExternalControl={handleExternalControl}
            onPlaybackStateChange={setIsPlaying}
            onClockTick={handleClockTick}
            onTrackEnded={handleTrackEnded}
            onAudioError={handleAudioPlaybackError}
            onRequestResumeTrack={handleRequestResumeLastTrack}
            onDropFiles={handleDropFiles}
            onTelemetry={telemetryBus.publish}
          />
        </main>
      </div>

      {/* In-Stage iPad-Style Frosted Glass Manual Glow Editor Modal */}
      <ManualGlowModal
        open={manualGlowModalOpen}
        trackTitle={displayedTrack.title}
        trackKey={manualGlowTrackKey}
        lines={manualGlowLines}
        marks={manualGlowMarks}
        allMarksByTrack={manualGlowByTrack}
        onMark={handleManualGlowMark}
        onImportMarks={handleImportManualGlowMarks}
        onClose={() => setManualGlowModalOpen(false)}
      />

      {/* Slide-over Up Next / Play Queue Drawer (accessible from Home Mini Pill & Fullscreen Stage) */}
      <QueueDrawer
        open={queueOpen}
        displayedTrack={displayedTrack}
        isPlaying={isPlaying}
        liveStatus={liveStatus}
        queue={catalogQueue}
        activeCatalogId={activeCatalogSource?.id || ''}
        activeQueueEntryId={activeCatalogSource?.queueEntryId || ''}
        recentTracks={recentTracks}
        shuffleEnabled={shuffleEnabled}
        repeatMode={repeatMode}
        onClose={() => setQueueOpen(false)}
        onToggleShuffle={handleToggleShuffle}
        onCycleRepeat={handleCycleRepeat}
        onPlayQueueTrack={(tr) => {
          void handlePlayCatalogTrack(tr, catalogQueue);
        }}
        onRemoveQueueTrack={handleRemoveQueueTrack}
        onReorderQueue={handleReorderQueue}
        onClearQueue={handleClearQueue}
        onPlayLibraryItem={(it) => {
          void handlePlayLibraryItem(it, recentTracks);
        }}
      />
    </div>
  );
};
