import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { Maximize2, Minimize2, Radio } from 'lucide-react';
import { ControlLab, DiagnosticReadout } from './components/ControlLab';
import { PhoneStage, type PhoneStageHandle } from './components/PhoneStage';
import { DEFAULT_ENGINE_CONFIG, type EngineConfig } from './core/config';
import {
  fetchAutoLyrics,
  formatAppLabel,
  sendSmtcControl,
  subscribeSmtc,
  type LiveSyncStatus,
  type SmtcSnapshot,
} from './core/liveSync';
import { buildMockTracks, createArtworkDataUrl } from './core/lyrics/mockTracks';
import { attachTranslationLrc, createLocalTrack, parseLyricsAuto } from './core/lyrics/parser';
import type { LyricLine, LyricTrack } from './core/lyrics/types';
import type { RenderTelemetry } from './renderer/LyricEngineGL';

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

const TelemetryPillView: React.FC<{ bus: TelemetryBus }> = React.memo(({ bus }) => {
  const [t, setT] = useState<RenderTelemetry>(bus.get);
  useEffect(() => bus.subscribe(() => setT(bus.get())), [bus]);

  return (
    <div className="telemetry-pill" title="实时 WebGL2 GPU 图集渲染与 Bloom 通道状态">
      <span className={`telemetry-dot ${!t.bloomSkipped ? 'active' : ''}`} />
      <span>{t.fps} FPS</span>
      <span>·</span>
      <span>
        {t.bloomSkipped ? 'Bloom 休眠 (0 GPU)' : `Bloom 发光 (${t.activeBloomCount} 字)`}
      </span>
    </div>
  );
});
TelemetryPillView.displayName = 'TelemetryPillView';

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

export const App: React.FC = () => {
  const initialTracks = useMemo(() => buildMockTracks(), []);
  const telemetryBus = useMemo(() => new TelemetryBus(), []);
  const stageRef = useRef<PhoneStageHandle | null>(null);

  const [tracks, setTracks] = useState<LyricTrack[]>(initialTracks);
  const [activeTrackId, setActiveTrackId] = useState<string>(initialTracks[0].id);
  const [config, setConfig] = useState<EngineConfig>(DEFAULT_ENGINE_CONFIG);
  const [immersive, setImmersive] = useState(false);
  const [dropHint, setDropHint] = useState<string | null>(null);

  // Live Windows Apple Music SMTC Sync state (auto-enabled when opening with ?live=1, e.g. iPhone second screen)
  const [liveStatus, setLiveStatus] = useState<LiveSyncStatus>(() => ({
    enabled: new URLSearchParams(window.location.search).get('live') === '1',
    bridgeOnline: false,
    hasSession: false,
    isAppleMusic: false,
    appLabel: '等待媒体播放',
    lyricStatus: 'idle',
    lyricSource: '',
    syllableSynced: false,
    lyricOffsetSec: 0,
  }));

  const [liveTrack, setLiveTrack] = useState<LyricTrack | null>(null);
  const lastLiveKeyRef = useRef<string>('');
  const lastLiveSnapRef = useRef<SmtcSnapshot | null>(null);
  const liveCoverCacheRef = useRef<string>('');
  const lyricRequestSeqRef = useRef<number>(0);

  const stagedAudioRef = useRef<{ url: string; name: string } | null>(null);
  const stagedLyricsRef = useRef<{ lines: LyricLine[]; name: string } | null>(null);

  const activeTrackIndex = Math.max(
    0,
    tracks.findIndex((t) => t.id === activeTrackId)
  );
  const activeMockOrLocalTrack = tracks[activeTrackIndex] ?? tracks[0];
  const displayedTrack = liveStatus.enabled && liveTrack ? liveTrack : activeMockOrLocalTrack;

  const loadLyricsForLiveSnap = useCallback(async (snap: SmtcSnapshot, force = false) => {
    const title = snap.cleanTitle || snap.title || '';
    const artist = snap.cleanArtist || snap.artist || '';
    const album = snap.cleanAlbum || snap.album || '';
    const durationSec = snap.durationSec || 210;
    const trackId = `live-${snap.trackKey || title}`;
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
      syllableSynced: false,
    }));

    setLiveTrack({
      id: trackId,
      title: title || '正在播放',
      artist: artist || formatAppLabel(snap.appId, snap.isAppleMusic),
      album: album || formatAppLabel(snap.appId, snap.isAppleMusic),
      badge: 'LIVE',
      description: 'Windows SMTC 实时同步',
      duration: Math.max(10, durationSec),
      coverDataUrl: cover,
      lines: makePlaceholderLines(title || '正在同步曲目…', '正在自动检索逐字歌词（AMLL-TTML-DB / YRC）…'),
      isMock: false,
    });

    const res = await fetchAutoLyrics({ title, artist, album, durationSec, force });
    if (reqSeq !== lyricRequestSeqRef.current) return;

    if (res.found && res.content) {
      let parsed = parseLyricsAuto(res.content, `auto.${res.format || 'ttml'}`);
      if (res.translationLrc) {
        parsed = attachTranslationLrc(parsed, res.translationLrc);
      }

      if (parsed.length > 0) {
        setLiveStatus((prev) => ({
          ...prev,
          lyricStatus: 'matched',
          lyricSource: `${res.source || '在线歌词'}${res.fromCache ? ' · 缓存' : ''}`,
          syllableSynced: Boolean(res.syllableSynced),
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

    setLiveStatus((prev) => ({
      ...prev,
      lyricStatus: 'not_found',
      lyricSource: '',
      syllableSynced: false,
    }));
    setLiveTrack((prev) =>
      prev && prev.id === trackId
        ? {
            ...prev,
            lines: makePlaceholderLines(
              title || '纯音乐 / 暂无匹配歌词',
              '未在 AMLL-TTML-DB / YRC / LRCLIB 中找到歌词，可直接拖入 .ttml/.yrc 覆盖'
            ),
          }
        : prev
    );
  }, []);

  // Subscribe to Windows SMTC bridge SSE stream when Live Sync is enabled
  useEffect(() => {
    if (!liveStatus.enabled) {
      lastLiveKeyRef.current = '';
      return;
    }

    const unsubscribe = subscribeSmtc(
      (snap) => {
        if (!snap.hasSession) {
          lastLiveKeyRef.current = '';
          lastLiveSnapRef.current = null;
          setLiveStatus((prev) => ({
            ...prev,
            bridgeOnline: true,
            hasSession: false,
            isAppleMusic: false,
            appLabel: '等待媒体播放',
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

        // Update 144Hz external clock smoothly without re-rendering React
        const netDelaySec = snap.serverTimeMs
          ? Math.max(0, Math.min(0.35, (Date.now() - snap.serverTimeMs) * 0.001))
          : 0;
        const livePos = (snap.positionSec || 0) + (snap.isPlaying ? netDelaySec : 0);
        stageRef.current?.syncExternalClock(livePos, Boolean(snap.isPlaying), snap.durationSec || 210);

        const trackKey = snap.trackKey || `${snap.title}|${snap.artist}`;
        if (trackKey !== lastLiveKeyRef.current) {
          lastLiveKeyRef.current = trackKey;
          liveCoverCacheRef.current = snap.coverDataUrl || '';
          void loadLyricsForLiveSnap(snap, false);
        }
      },
      (online) => {
        setLiveStatus((prev) => (prev.bridgeOnline === online ? prev : { ...prev, bridgeOnline: online }));
      }
    );

    return unsubscribe;
  }, [liveStatus.enabled, loadLyricsForLiveSnap]);

  const handleToggleLiveSync = useCallback(() => {
    setLiveStatus((prev) => ({
      ...prev,
      enabled: !prev.enabled,
    }));
  }, []);

  const handleSelectTrack = useCallback((trackId: string) => {
    // Selecting a mock/local track exits Live Sync cleanly
    setLiveStatus((prev) => (prev.enabled ? { ...prev, enabled: false } : prev));
    setActiveTrackId(trackId);
  }, []);

  const handleChangeLyricOffset = useCallback((offsetSec: number) => {
    setLiveStatus((prev) => ({ ...prev, lyricOffsetSec: offsetSec }));
  }, []);

  const handleRefetchLiveLyrics = useCallback(() => {
    if (lastLiveSnapRef.current) {
      void loadLyricsForLiveSnap(lastLiveSnapRef.current, true);
    }
  }, [loadLyricsForLiveSnap]);

  const handleExternalControl = useCallback(
    (action: 'toggle' | 'prev' | 'next' | 'seek', positionSec?: number) => {
      void sendSmtcControl(action, positionSec);
    },
    []
  );

  const handleChangeConfig = useCallback((patch: Partial<EngineConfig>) => {
    setConfig((prev) => ({ ...prev, ...patch }));
  }, []);

  const handleResetConfig = useCallback(() => {
    setConfig(DEFAULT_ENGINE_CONFIG);
  }, []);

  const handlePrevTrack = useCallback(() => {
    const idx = tracks.findIndex((t) => t.id === activeTrackId);
    const nextIdx = (idx - 1 + tracks.length) % tracks.length;
    setActiveTrackId(tracks[nextIdx].id);
  }, [tracks, activeTrackId]);

  const handleNextTrack = useCallback(() => {
    const idx = tracks.findIndex((t) => t.id === activeTrackId);
    const nextIdx = (idx + 1) % tracks.length;
    setActiveTrackId(tracks[nextIdx].id);
  }, [tracks, activeTrackId]);

  const handleToggleSynth = useCallback(() => {
    setConfig((prev) => ({ ...prev, synthAudioEnabled: !prev.synthAudioEnabled }));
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

      // If user drops a lyric file while in Live Sync mode (without audio), override live lyrics directly!
      if (liveStatus.enabled && foundLyric && !foundAudio && liveTrack) {
        const text = await foundLyric.text();
        const parsed = parseLyricsAuto(text, foundLyric.name);
        if (parsed.length > 0) {
          setLiveTrack((prev) => (prev ? { ...prev, lines: parsed } : prev));
          setLiveStatus((prev) => ({
            ...prev,
            lyricStatus: 'matched',
            lyricSource: `本地覆盖 · ${foundLyric.name}`,
            syllableSynced: true,
          }));
          setDropHint(`已覆盖当前实时歌词：${foundLyric.name}`);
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
      const lines = stagedLyricsRef.current?.lines || activeMockOrLocalTrack.lines;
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

      setLiveStatus((prev) => (prev.enabled ? { ...prev, enabled: false } : prev));
      setTracks((prev) => {
        const withoutPrevLocal = prev.filter((t) => !t.id.startsWith('local-'));
        return [localTrack, ...withoutPrevLocal];
      });
      setActiveTrackId(localTrack.id);
      setDropHint(`已加载：${title}`);
    },
    [activeMockOrLocalTrack.lines, liveStatus.enabled, liveTrack]
  );

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key.toLowerCase() === 'f' && !(e.target instanceof HTMLInputElement)) {
        setImmersive((v) => !v);
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, []);

  const diagnosticNode = useMemo(() => <DiagnosticSlotView bus={telemetryBus} />, [telemetryBus]);

  return (
    <div className={`studio-shell ${immersive ? 'immersive' : ''}`}>
      <main className="stage-column">
        <div className="stage-top-bar">
          <button
            type="button"
            className="studio-pill-btn"
            onClick={() => setImmersive((v) => !v)}
            title="快捷键 F 切换无边框沉浸模式"
          >
            {immersive ? <Minimize2 size={13} /> : <Maximize2 size={13} />}
            <span>{immersive ? '退出沉浸' : '沉浸预览'}</span>
          </button>

          <button
            type="button"
            className={`studio-pill-btn ${liveStatus.enabled ? 'live-pill-active' : ''}`}
            onClick={handleToggleLiveSync}
            title="实时同步本机 Windows 官方 Apple Music 并自动匹配逐字歌词"
          >
            <Radio size={13} />
            <span>
              {liveStatus.enabled
                ? liveStatus.hasSession
                  ? `联动中 · ${liveStatus.appLabel}`
                  : '联动中 · 等待播放'
                : 'Apple Music 联动'}
            </span>
          </button>

          <TelemetryPillView bus={telemetryBus} />
        </div>

        <PhoneStage
          ref={stageRef}
          track={displayedTrack}
          config={config}
          borderless={immersive}
          liveMode={liveStatus.enabled}
          lyricOffsetSec={liveStatus.lyricOffsetSec}
          onPrevTrack={handlePrevTrack}
          onNextTrack={handleNextTrack}
          onToggleSynth={handleToggleSynth}
          onExternalControl={handleExternalControl}
          onDropFiles={handleDropFiles}
          onTelemetry={telemetryBus.publish}
        />
      </main>

      {!immersive && (
        <ControlLab
          config={config}
          tracks={tracks}
          activeTrackId={liveStatus.enabled ? '' : activeMockOrLocalTrack.id}
          liveStatus={liveStatus}
          onToggleLiveSync={handleToggleLiveSync}
          onChangeLyricOffset={handleChangeLyricOffset}
          onRefetchLiveLyrics={handleRefetchLiveLyrics}
          onChangeConfig={handleChangeConfig}
          onResetConfig={handleResetConfig}
          onSelectTrack={handleSelectTrack}
          onDropFiles={handleDropFiles}
          dropHint={dropHint}
          diagnosticSlot={diagnosticNode}
        />
      )}
    </div>
  );
};
