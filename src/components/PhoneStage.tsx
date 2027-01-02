import React, { forwardRef, useCallback, useEffect, useImperativeHandle, useMemo, useRef, useState } from 'react';
import { Upload } from 'lucide-react';
import type { EngineConfig } from '../core/config';
import { PlaybackClock, type ExternalSyncMeta } from '../core/clock';
import { extractPaletteFromImage } from '../core/colorExtractor';
import {
  convertChineseScript,
  convertLyricsWithScript,
  ensureChineseScriptLoaded,
  isChineseScriptLoaded,
  loadTrackScriptModes,
  nextChineseScriptMode,
  saveTrackScriptModes,
  type ChineseScriptMode,
} from '../core/lyrics/chineseScript';
import { CascadeSpringScrollEngine } from '../core/engine/physics';
import type {
  LiveSyncStatus,
  LyricSourcePref,
  RepeatMode,
  SmtcControlAction,
  SmtcControlResult,
} from '../core/liveSync';
import type { ManualGlowGlyphs } from '../core/lyrics/manualGlow';
import type { LyricTrack } from '../core/lyrics/types';
import { LyricEngineGL, type LyricStageLayout, type RenderTelemetry } from '../renderer/LyricEngineGL';
import { GlassControls, type GlassControlsHandle, type StageMode } from './GlassControls';

export interface PhoneStageHandle {
  syncExternalClock: (
    positionSec: number,
    isPlaying: boolean,
    durationSec: number,
    meta?: ExternalSyncMeta
  ) => void;
  togglePlay: () => boolean;
  seek: (sec: number) => void;
  seekBy: (deltaSec: number) => void;
  restartFromZero: () => void;
}

interface PhoneStageProps {
  track: LyricTrack;
  config: EngineConfig;
  manualGlowGlyphs?: ManualGlowGlyphs;
  stageMode: StageMode;
  showTranslation: boolean;
  liveStatus: LiveSyncStatus;
  pausedVisual?: boolean;
  streamQualityLabel?: string;
  volume: number;
  muted: boolean;
  externalMixerActive?: boolean;
  isFavorited: boolean;
  isInLocalLibrary?: boolean;
  shuffleEnabled: boolean;
  repeatMode: RepeatMode;
  queueCount: number;
  queueOpen: boolean;
  playbackHint?: string;
  onPrevTrack: () => void;
  onNextTrack: () => void;
  onToggleSynth: () => void;
  onChangeVolume: (vol: number) => void;
  onToggleMute: () => void;
  onToggleFavorite: () => void;
  onToggleLocalLibrary?: () => void;
  onGoToArtist?: () => void;
  onGoToAlbum?: () => void;
  onOpenManualGlow?: () => void;
  onToggleShuffle: () => void;
  onCycleRepeat: () => void;
  onToggleQueue: () => void;
  onToggleTranslation: () => void;
  onToggleLiveSync: () => void;
  onChangeLyricOffset: (offsetSec: number) => void;
  onChangeLyricSourcePref?: (pref: LyricSourcePref) => void;
  onSetGlobalLyricSourcePref?: (pref: LyricSourcePref) => void;
  globalLyricSourcePref?: LyricSourcePref;
  onChangeConfig: (patch: Partial<EngineConfig>) => void;
  onRefetchLiveLyrics: () => void;
  onReturnToPlayer?: () => void;
  onSheetDragMove?: (dy: number) => void;
  onSheetDragEnd?: (dy: number, velocityY: number) => void;
  onExternalControl?: (
    action: SmtcControlAction,
    positionSec?: number
  ) => Promise<SmtcControlResult> | void;
  onPlaybackStateChange?: (playing: boolean) => void;
  onClockTick?: (nowSec: number, duration: number) => void;
  onTrackEnded?: () => void;
  onAudioError?: (audioUrl: string) => void;
  onRequestResumeTrack?: () => boolean;
  onDropFiles: (files: FileList) => void;
  onTelemetry: (t: RenderTelemetry) => void;
}

interface DualStageMetrics {
  layout: LyricStageLayout;
  outerPad: number;
  leftColW: number;
  artPx: number;
}

function computeStageMetrics(
  _stageMode: StageMode,
  width: number,
  height: number,
  showTranslation: boolean
): DualStageMetrics {
  // Balanced Apple Music centered two-column composition across laptops, 1080p, 2K & ultrawide displays
  const maxStageW = Math.min(1680, Math.max(1320, Math.round(height * 1.56)));
  const stageW = Math.min(width, maxStageW);
  const outerPad = Math.max(0, Math.round((width - stageW) * 0.5));
  const leftColW = Math.round(Math.min(stageW * 0.44, Math.max(260, stageW * 0.42)));
  const colGap = Math.round(Math.max(18, Math.min(68, stageW * 0.036)));
  const rightMargin = Math.max(18, outerPad + Math.round(stageW * 0.025));
  const contentLeftPx = outerPad + leftColW + colGap;
  const contentWidthPx = Math.max(240, width - contentLeftPx - rightMargin);
  const artPx = Math.round(Math.max(210, Math.min(leftColW - 48, height * 0.48, 520)));

  return {
    layout: {
      contentLeftPx,
      contentWidthPx,
      edgeTopStart: 0.03,
      edgeTopSolid: 0.14,
      edgeBotSolid: 0.84,
      edgeBotEnd: 0.96,
      showTranslation,
      widescreen: true,
    },
    outerPad,
    leftColW,
    artPx,
  };
}

export const PhoneStage = React.memo(
  forwardRef<PhoneStageHandle, PhoneStageProps>(
    (
      {
        track,
        config,
        manualGlowGlyphs,
        stageMode,
        showTranslation,
        liveStatus,
        pausedVisual = false,
        streamQualityLabel,
        volume,
        muted,
        externalMixerActive = false,
        isFavorited,
        isInLocalLibrary = false,
        shuffleEnabled,
        repeatMode,
        queueCount,
        queueOpen,
        playbackHint = '',
        onPrevTrack,
        onNextTrack,
        onToggleSynth,
        onChangeVolume,
        onToggleMute,
        onToggleFavorite,
        onToggleLocalLibrary,
        onGoToArtist,
        onGoToAlbum,
        onOpenManualGlow,
        onToggleShuffle,
        onCycleRepeat,
        onToggleQueue,
        onToggleTranslation,
        onToggleLiveSync,
        onChangeLyricOffset,
        onChangeLyricSourcePref,
        onSetGlobalLyricSourcePref,
        globalLyricSourcePref = 'auto',
        onChangeConfig,
        onRefetchLiveLyrics,
        onReturnToPlayer,
        onSheetDragMove,
        onSheetDragEnd,
        onExternalControl,
        onPlaybackStateChange,
        onClockTick,
        onTrackEnded,
        onAudioError,
        onRequestResumeTrack,
        onDropFiles,
        onTelemetry,
      },
      ref
    ) => {
      const frameRef = useRef<HTMLDivElement | null>(null);
      const glCanvasRef = useRef<HTMLCanvasElement | null>(null);
      const controlsRef = useRef<GlassControlsHandle | null>(null);

      const configRef = useRef<EngineConfig>(config);
      configRef.current = config;

      const trackRef = useRef<LyricTrack>(track);
      trackRef.current = track;

      const liveModeRef = useRef<boolean>(liveStatus.enabled);
      liveModeRef.current = liveStatus.enabled;

      const lyricOffsetRef = useRef<number>(liveStatus.lyricOffsetSec);
      lyricOffsetRef.current = liveStatus.lyricOffsetSec;

      const [scriptModeMap, setScriptModeMap] = useState<Record<string, ChineseScriptMode>>(() =>
        loadTrackScriptModes()
      );
      const currentScriptMode: ChineseScriptMode = scriptModeMap[track.id] ?? 'original';
      const [scriptConverterReady, setScriptConverterReady] = useState<boolean>(() =>
        isChineseScriptLoaded()
      );
      const [showLyricsLayer, setShowLyricsLayer] = useState<boolean>(true);
      const showLyricsLayerRef = useRef<boolean>(true);
      showLyricsLayerRef.current = showLyricsLayer;
      const [stageRenderError, setStageRenderError] = useState<string | null>(null);

      // Lazily pre-load opencc-js when the Now Playing stage opens so Traditional/Simplified switching is instantaneous
      useEffect(() => {
        if (scriptConverterReady || (pausedVisual && currentScriptMode === 'original')) return;
        let active = true;
        ensureChineseScriptLoaded()
          .then(() => {
            if (active) setScriptConverterReady(true);
          })
          .catch(() => {});
        return () => {
          active = false;
        };
      }, [currentScriptMode, pausedVisual, scriptConverterReady]);

      const handleCycleScriptMode = useCallback(() => {
        const next = nextChineseScriptMode(currentScriptMode);
        if (next !== 'original' && !isChineseScriptLoaded()) {
          ensureChineseScriptLoaded()
            .then(() => setScriptConverterReady(true))
            .catch(() => {});
        }
        setScriptModeMap((prev) => {
          const updated = { ...prev };
          if (next === 'original') {
            delete updated[track.id];
          } else {
            updated[track.id] = next;
          }
          saveTrackScriptModes(updated);
          return updated;
        });
      }, [currentScriptMode, track.id]);

      const convertedStageData = useMemo(
        () => convertLyricsWithScript(track.lines, currentScriptMode, manualGlowGlyphs),
        [track.lines, currentScriptMode, manualGlowGlyphs, scriptConverterReady]
      );

      const displayTrack = useMemo(() => {
        if (currentScriptMode === 'original' || !scriptConverterReady) return track;
        return {
          ...track,
          title: convertChineseScript(track.title, currentScriptMode, true),
          artist: convertChineseScript(track.artist, currentScriptMode, true),
          album: track.album ? convertChineseScript(track.album, currentScriptMode, true) : track.album,
          lines: convertedStageData.lines,
        };
      }, [track, currentScriptMode, scriptConverterReady, convertedStageData.lines]);

      const convertedLinesRef = useRef(convertedStageData.lines);
      convertedLinesRef.current = convertedStageData.lines;

      const manualGlowGlyphsRef = useRef(convertedStageData.manualGlowGlyphs);
      manualGlowGlyphsRef.current = convertedStageData.manualGlowGlyphs;

      const stageModeRef = useRef<StageMode>(stageMode);
      stageModeRef.current = stageMode;

      const showTranslationRef = useRef<boolean>(showTranslation);
      showTranslationRef.current = showTranslation;

      const pausedVisualRef = useRef<boolean>(pausedVisual);
      pausedVisualRef.current = pausedVisual;

      const onExternalControlRef = useRef(onExternalControl);
      onExternalControlRef.current = onExternalControl;

      const onPlaybackStateChangeRef = useRef(onPlaybackStateChange);
      onPlaybackStateChangeRef.current = onPlaybackStateChange;

      const onClockTickRef = useRef(onClockTick);
      onClockTickRef.current = onClockTick;

      const onTrackEndedRef = useRef(onTrackEnded);
      onTrackEndedRef.current = onTrackEnded;

      const onAudioErrorRef = useRef(onAudioError);
      onAudioErrorRef.current = onAudioError;

      const onRequestResumeTrackRef = useRef(onRequestResumeTrack);
      onRequestResumeTrackRef.current = onRequestResumeTrack;

      const onTelemetryRef = useRef(onTelemetry);
      onTelemetryRef.current = onTelemetry;

      const clockRef = useRef<PlaybackClock | null>(null);
      const scrollEngineRef = useRef<CascadeSpringScrollEngine>(new CascadeSpringScrollEngine());
      const glEngineRef = useRef<LyricEngineGL | null>(null);
      const durationRef = useRef<number>(track.duration);

      const [isPlaying, setIsPlaying] = useState(false);
      const [uiDuration, setUiDuration] = useState(track.duration);
      const [controlsDimmed, setControlsDimmed] = useState(false);
      const [dragOver, setDragOver] = useState(false);

      const idleTimerRef = useRef<number | null>(null);
      const startPerfMsRef = useRef<number>(performance.now());
      const touchStartYRef = useRef<number | null>(null);
      const touchLastYRef = useRef<number | null>(null);
      const touchMovedRef = useRef<boolean>(false);

      const lastExternalTrackIdRef = useRef<string>('');
      const lastAudioTrackKeyRef = useRef<string>('');
      const lastLoadedPaletteCoverRef = useRef<string>('');

      const updatePlayingState = useCallback((nextPlaying: boolean) => {
        setIsPlaying((prev) => (prev === nextPlaying ? prev : nextPlaying));
        onPlaybackStateChangeRef.current?.(nextPlaying);
      }, []);

      const dispatchSeek = useCallback((sec: number, targetLineIdx?: number) => {
        const clock = clockRef.current;
        if (!clock) return;
        const prevSec = clock.getRawTime();
        clock.seek(sec);
        controlsRef.current?.syncClockDOM(sec, durationRef.current);
        onClockTickRef.current?.(sec, durationRef.current);
        scrollEngineRef.current.exitBrowsing(targetLineIdx);

        if (liveModeRef.current) {
          const maybePromise = onExternalControlRef.current?.('seek', sec);
          if (maybePromise && typeof (maybePromise as Promise<SmtcControlResult>).then === 'function') {
            void (maybePromise as Promise<SmtcControlResult>).then((res) => {
              if (res && !res.ok && liveModeRef.current && clockRef.current === clock) {
                // External seek unsupported (e.g. Apple Music window minimized): revert optimistic jump cleanly
                clock.clearExternalSeekGuard();
                clock.seek(prevSec);
                clock.clearExternalSeekGuard();
                controlsRef.current?.syncClockDOM(prevSec, durationRef.current);
                onClockTickRef.current?.(prevSec, durationRef.current);
              }
            });
          }
        }
      }, []);

      const dispatchTogglePlay = useCallback(() => {
        if (!liveModeRef.current && !trackRef.current.audioUrl && onRequestResumeTrackRef.current?.()) {
          return true;
        }
        const clock = clockRef.current;
        if (!clock) return false;
        const wasPlaying = clock.isPlaying();
        if (liveModeRef.current) {
          // Send explicit play/pause intent so Apple Music never desyncs state
          void onExternalControlRef.current?.(wasPlaying ? 'pause' : 'play');
        }
        const playing = clock.toggle();
        updatePlayingState(playing);
        return playing;
      }, [updatePlayingState]);

      useImperativeHandle(
        ref,
        () => ({
          syncExternalClock(
            positionSec: number,
            playing: boolean,
            durationSec: number,
            meta?: ExternalSyncMeta
          ) {
            const clock = clockRef.current;
            if (!clock) return;
            clock.syncExternal(positionSec, playing, durationSec, meta);
            if (durationSec > 1 && Math.abs(durationSec - durationRef.current) > 0.5) {
              durationRef.current = durationSec;
              setUiDuration(durationSec);
            }
            updatePlayingState(playing);
          },
          togglePlay() {
            return dispatchTogglePlay();
          },
          seek(sec: number) {
            dispatchSeek(sec);
          },
          seekBy(deltaSec: number) {
            const clock = clockRef.current;
            if (!clock) return;
            const cur = clock.getRawTime();
            const dur = Math.max(0.1, durationRef.current || 0);
            const target = Math.max(0, Math.min(dur, cur + deltaSec));
            dispatchSeek(target);
          },
          restartFromZero() {
            const clock = clockRef.current;
            if (!clock) return;
            clock.seek(0);
            clock.play();
            scrollEngineRef.current.exitBrowsing(0);
            controlsRef.current?.syncClockDOM(0, durationRef.current);
            onClockTickRef.current?.(0, durationRef.current);
            updatePlayingState(true);
          },
        }),
        [dispatchSeek, dispatchTogglePlay, updatePlayingState]
      );

      const markUserActivity = useCallback(() => {
        setControlsDimmed(false);
        if (idleTimerRef.current !== null) {
          window.clearTimeout(idleTimerRef.current);
        }
        idleTimerRef.current = window.setTimeout(() => {
          setControlsDimmed(true);
        }, 3200);
      }, []);

      const syncEngineGeometry = useCallback(() => {
        const el = frameRef.current;
        const engine = glEngineRef.current;
        if (!el || !engine) return;
        const w = Math.max(240, el.clientWidth || window.innerWidth);
        const h = Math.max(320, el.clientHeight || window.innerHeight);
        const { layout, outerPad, leftColW, artPx } = computeStageMetrics(
          stageModeRef.current,
          w,
          h,
          showTranslationRef.current
        );
        if (layout.widescreen) {
          el.style.setProperty('--dual-outer-pad', `${outerPad}px`);
          el.style.setProperty('--dual-left-w', `${leftColW}px`);
          el.style.setProperty('--dual-art-size', `${artPx}px`);
        }
        scrollEngineRef.current.setAnchorYRatio(layout.widescreen ? 0.34 : 0.25);

        const resized = engine.resize(w, h, configRef.current);
        const relaid = engine.setStageLayout(layout, configRef.current);
        if (resized || relaid) {
          scrollEngineRef.current.updateLayoutMetrics(
            engine.getLineDocYs(),
            h,
            engine.getTotalContentHeight()
          );
        }
      }, []);

      // Initialize single unified WebGL2 engine + playback clock once
      useEffect(() => {
        const clock = new PlaybackClock(
          () => {
            if (liveModeRef.current) return;
            if (onTrackEndedRef.current && !trackRef.current.isMock) {
              onTrackEndedRef.current();
              return;
            }
            clock.seek(0);
            clock.play();
            scrollEngineRef.current.exitBrowsing(0);
            updatePlayingState(true);
          },
          (nextPlaying) => {
            updatePlayingState(nextPlaying);
          },
          (failedSrc) => {
            if (!liveModeRef.current && failedSrc) {
              onAudioErrorRef.current?.(failedSrc);
            }
          }
        );
        clockRef.current = clock;

        const canvasEl = glCanvasRef.current;
        const initGlEngine = () => {
          if (!canvasEl) return;
          try {
            glEngineRef.current = new LyricEngineGL(canvasEl);
            setStageRenderError(null);
          } catch (err) {
            glEngineRef.current = null;
            const msg = err instanceof Error ? err.message : 'WebGL2 不可用';
            console.warn('[PhoneStage] Failed to initialize LyricEngineGL:', msg);
            setStageRenderError(`歌词图形引擎初始化失败（${msg}），音乐播放与控件仍可正常使用`);
          }
        };
        initGlEngine();

        const handleContextLost = (e: Event) => {
          e.preventDefault();
          try {
            glEngineRef.current?.destroy();
          } catch {}
          glEngineRef.current = null;
          setStageRenderError('图形上下文暂时中断（睡眠唤醒或驱动重置），正在自动恢复…');
        };
        const handleContextRestored = () => {
          initGlEngine();
          const restored = glEngineRef.current;
          if (restored) {
            syncEngineGeometry();
            restored.setLines(convertedLinesRef.current, configRef.current);
            if (trackRef.current.coverDataUrl) {
              restored.setArtworkUrl(trackRef.current.coverDataUrl);
            }
          }
        };
        canvasEl?.addEventListener('webglcontextlost', handleContextLost);
        canvasEl?.addEventListener('webglcontextrestored', handleContextRestored);

        const ro = new ResizeObserver(syncEngineGeometry);
        if (frameRef.current) ro.observe(frameRef.current);
        syncEngineGeometry();

        // Main 120Hz+ rAF render loop — ZERO React setState calls inside the hot path!
        let rafId = 0;
        let lastPerfMs = performance.now();
        const startPerfMs = lastPerfMs;
        startPerfMsRef.current = startPerfMs;
        let fpsFrames = 0;
        let fpsLastMs = lastPerfMs;
        let currentFps = 60;
        let lastTelemetryMs = 0;
        let lastPausedTickMs = 0;
        let lastActiveLine = -1;
        let lastBloomState = true;
        let lastConfigSig = '';

        const reduceMotionMq =
          typeof window !== 'undefined' && typeof window.matchMedia === 'function'
            ? window.matchMedia('(prefers-reduced-motion: reduce)')
            : null;
        let isReduceMotion = Boolean(reduceMotionMq?.matches);
        const onReduceMotionChange = (e: MediaQueryListEvent) => {
          isReduceMotion = e.matches;
        };
        reduceMotionMq?.addEventListener?.('change', onReduceMotionChange);

        const frame = (nowMs: number) => {
          const dtSec = Math.min(0.05, Math.max(0.0005, (nowMs - lastPerfMs) * 0.001));
          lastPerfMs = nowMs;
          const elapsedSec = (nowMs - startPerfMs) * 0.001;

          // F29: 视觉暂停态避免反复双采样时钟，仅按 4Hz 节流同步底层播放进度供外部小控件使用；同时跳过音频频谱 FFT
          if (pausedVisualRef.current) {
            clock.sampleAudioSpectrum(dtSec, false);
            if (nowMs - lastPausedTickMs >= 250) {
              lastPausedTickMs = nowMs;
              const rawPausedSec = clock.getRawTime(nowMs);
              onClockTickRef.current?.(rawPausedSec, durationRef.current);
            }
            rafId = window.requestAnimationFrame(frame);
            return;
          }

          const cfg = configRef.current;
          const rawSec = clock.getRawTime(nowMs);
          const lyricSec = clock.getTime(nowMs);
          const audioBands = clock.sampleAudioSpectrum(dtSec, true);
          const engine = glEngineRef.current;
          const scrollEngine = scrollEngineRef.current;

          onClockTickRef.current?.(rawSec, durationRef.current);

          fpsFrames++;
          if (nowMs - fpsLastMs >= 450) {
            currentFps = Math.round((fpsFrames * 1000) / (nowMs - fpsLastMs));
            fpsFrames = 0;
            fpsLastMs = nowMs;
          }

          controlsRef.current?.syncClockDOM(rawSec, durationRef.current);

          let activeLineIndex = 0;
          let bloomInfo = { activeBloomCount: 0, bloomSkipped: true };

          if (engine) {
            const selection = engine.resolveActiveLine(lyricSec, clock.isPlaying());
            activeLineIndex = selection.index;
            const playbackLayout = engine.getPlaybackLayout(lyricSec);
            scrollEngine.step(
              dtSec,
              elapsedSec,
              activeLineIndex,
              playbackLayout.lineYs,
              cfg,
              playbackLayout.focus,
              selection.transitionGapSec,
              engine.isWordSyncedTrack()
            );
            bloomInfo = engine.renderFrame({
              nowSec: lyricSec,
              elapsedPerfSec: elapsedSec,
              dtSec,
              activeLineIndex,
              scrollEngine,
              config: cfg,
              manualGlowGlyphs: manualGlowGlyphsRef.current,
              audioBands,
              showLyricsLayer: showLyricsLayerRef.current,
              isPlayingBackdrop: clock.isPlaying(),
              isReduceMotion,
            });
          }

          const cfgSig = `${cfg.zhTriggerMode}|${cfg.zhBaseDurationSec}|${cfg.zhStepDurationSec}|${cfg.enWordDurationSec}`;
          const importantChange =
            activeLineIndex !== lastActiveLine ||
            bloomInfo.bloomSkipped !== lastBloomState ||
            cfgSig !== lastConfigSig;

          if (importantChange || nowMs - lastTelemetryMs >= 450) {
            lastTelemetryMs = nowMs;
            lastActiveLine = activeLineIndex;
            lastBloomState = bloomInfo.bloomSkipped;
            lastConfigSig = cfgSig;

            onTelemetryRef.current({
              fps: currentFps,
              activeLineIndex,
              activeBloomCount: bloomInfo.activeBloomCount,
              bloomSkipped: bloomInfo.bloomSkipped,
              isBrowsing: scrollEngine.isBrowsing(),
              diagnostics: engine ? engine.getLineDiagnostics(activeLineIndex) : [],
            });
          }

          rafId = window.requestAnimationFrame(frame);
        };

        rafId = window.requestAnimationFrame(frame);
        markUserActivity();

        return () => {
          window.cancelAnimationFrame(rafId);
          canvasEl?.removeEventListener('webglcontextlost', handleContextLost);
          canvasEl?.removeEventListener('webglcontextrestored', handleContextRestored);
          reduceMotionMq?.removeEventListener?.('change', onReduceMotionChange);
          ro.disconnect();
          if (idleTimerRef.current !== null) window.clearTimeout(idleTimerRef.current);
          clock.destroy();
          glEngineRef.current?.destroy();
        };
      }, [markUserActivity, syncEngineGeometry]);

      // Explicitly load bundled Latin + CJK lyric font weights, then rebuild the WebGL2 glyph atlas
      useEffect(() => {
        if (typeof document === 'undefined' || !document.fonts?.ready) return;
        let cancelled = false;
        const loadBundledFonts = async () => {
          try {
            await Promise.allSettled([
              document.fonts.load('750 44px "GlowSans Latin"', 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"\'?!,.-'),
              document.fonts.load('700 44px "GlowSans Latin"', 'Ag'),
              document.fonts.load('600 20px "GlowSans Latin"', 'Ag'),
              document.fonts.load('750 44px "GlowSans SC"', '微光歌词'),
              document.fonts.load('600 20px "GlowSans SC"', '微光歌词'),
            ]);
            await document.fonts.ready;
          } catch {
            // Fallback gracefully to system fonts if FontFaceSet API rejects
          }
          if (cancelled || !glEngineRef.current) return;
          const engine = glEngineRef.current;
          try {
            engine.rebuildAtlasForFonts(configRef.current);
            const h = Math.max(320, frameRef.current?.clientHeight || window.innerHeight);
            scrollEngineRef.current.updateLayoutMetrics(
              engine.getLineDocYs(),
              h,
              engine.getTotalContentHeight()
            );
          } catch (err) {
            const msg = err instanceof Error ? err.message : '字形图集重建失败';
            console.warn('[PhoneStage] Font atlas rebuild failed:', msg);
            setStageRenderError(`歌词渲染受限（${msg}），音乐播放与控件不受影响`);
          }
        };
        void loadBundledFonts();
        return () => {
          cancelled = true;
        };
      }, []);

      // Re-sync layout when switching between lab / dual / phone, showing lyrics, or toggling translations
      useEffect(() => {
        if (pausedVisual) return;
        const raf = window.requestAnimationFrame(syncEngineGeometry);
        return () => window.cancelAnimationFrame(raf);
      }, [stageMode, showTranslation, pausedVisual, syncEngineGeometry]);

      useEffect(() => {
        clockRef.current?.setSynthEnabled(config.synthAudioEnabled);
      }, [config.synthAudioEnabled]);

      useEffect(() => {
        clockRef.current?.setVolume(volume);
      }, [volume]);

      useEffect(() => {
        clockRef.current?.setMuted(muted);
      }, [muted]);

      useEffect(() => {
        clockRef.current?.setExternalMixerActive(externalMixerActive);
      }, [externalMixerActive]);

      useEffect(() => {
        clockRef.current?.setTimeOffset(liveStatus.lyricOffsetSec);
      }, [liveStatus.lyricOffsetSec]);

      // 1. Upload real album cover texture & extract fallback palette (never cancelled when async lyrics arrive)
      useEffect(() => {
        const engine = glEngineRef.current;
        if (!engine) return;
        if (!track.coverDataUrl) {
          engine.setArtworkUrl(null);
          return;
        }
        engine.setArtworkUrl(track.coverDataUrl, false);
        if (lastLoadedPaletteCoverRef.current === track.coverDataUrl) return;

        let cancelled = false;
        void extractPaletteFromImage(track.coverDataUrl).then((pal) => {
          if (cancelled || !glEngineRef.current) return;
          lastLoadedPaletteCoverRef.current = track.coverDataUrl;
          glEngineRef.current.setPalette(pal, false);
        });
        return () => {
          cancelled = true;
        };
      }, [track.coverDataUrl]);

      // 2. Build static GPU Glyph Atlas & sync scroll position whenever lyrics or script mode change
      useEffect(() => {
        const clock = clockRef.current;
        const engine = glEngineRef.current;
        const el = frameRef.current;
        if (!clock || !engine || !el) return;

        const w = Math.max(240, el.clientWidth || window.innerWidth);
        const h = Math.max(320, el.clientHeight || window.innerHeight);
        const { layout, outerPad, leftColW, artPx } = computeStageMetrics(
          stageModeRef.current,
          w,
          h,
          showTranslationRef.current
        );
        if (layout.widescreen) {
          el.style.setProperty('--dual-outer-pad', `${outerPad}px`);
          el.style.setProperty('--dual-left-w', `${leftColW}px`);
          el.style.setProperty('--dual-art-size', `${artPx}px`);
        }
        scrollEngineRef.current.setAnchorYRatio(layout.widescreen ? 0.34 : 0.25);
        try {
          engine.resize(w, h, configRef.current);
          engine.setStageLayout(layout, configRef.current);
          engine.setLines(convertedStageData.lines, configRef.current);
          setStageRenderError(null);
        } catch (err) {
          const msg = err instanceof Error ? err.message : '歌词字形超出图集上限';
          console.warn('[PhoneStage] setLines/atlas failed safely:', msg);
          setStageRenderError(`当前歌词字形超出显存图集上限（${msg}），音频与控件仍可正常操作`);
          try {
            engine.setLines(
              [
                {
                  id: 'atlas-fallback',
                  index: 0,
                  startTime: 0,
                  endTime: Math.max(10, track.duration || 180),
                  role: 'lead',
                  alignment: 'left',
                  translation: '当前歌词字符量过大，已保护音频与播放控件正常运作',
                  syllables: [
                    {
                      id: 'atlas-fallback-0',
                      text: track.title || '歌词渲染受限',
                      startTime: 0,
                      endTime: Math.max(10, track.duration || 180),
                      lang: 'zh',
                      hasTrailingSpace: false,
                    },
                  ],
                },
              ],
              configRef.current
            );
          } catch {}
        }
        scrollEngineRef.current.reset(
          engine.getLineDocYs(),
          h,
          engine.getTotalContentHeight()
        );

        const curLine = engine.findActiveLineIndex(clock.getTime());
        scrollEngineRef.current.exitBrowsing(curLine);
        if (track.duration > durationRef.current && clock.getMode() !== 'audio') {
          durationRef.current = track.duration;
          setUiDuration(track.duration);
        }
        onTelemetryRef.current({
          fps: 60,
          activeLineIndex: curLine,
          activeBloomCount: 0,
          bloomSkipped: true,
          isBrowsing: false,
          diagnostics: engine.getLineDiagnostics(curLine),
        });
      }, [track.id, convertedStageData.lines, track.duration]);

      // 3. Dedicated audio/clock lifecycle (ONLY runs when track identity, audioUrl, or live mode changes!)
      // Decoupled from track.lines so async cached lyrics can NEVER cancel loadAudio() before clock.play()!
      useEffect(() => {
        const clock = clockRef.current;
        if (!clock) return;

        let cancelled = false;
        const curTrack = trackRef.current;

        const initPlayback = async () => {
          if (liveStatus.enabled) {
            lastAudioTrackKeyRef.current = '';
            lastExternalTrackIdRef.current = curTrack.id;
            if (clock.getMode() !== 'external') {
              clock.loadExternal(curTrack.duration, 0, false);
            }
            durationRef.current = Math.max(1, curTrack.duration);
            setUiDuration(durationRef.current);
            updatePlayingState(clock.isPlaying());
            return;
          }

          lastExternalTrackIdRef.current = '';
          const audioTrackKey = curTrack.audioUrl ? `${curTrack.id}|${curTrack.audioUrl}` : '';

          if (
            audioTrackKey &&
            lastAudioTrackKeyRef.current === audioTrackKey &&
            clock.getMode() === 'audio' &&
            clock.getAudioSrc() === curTrack.audioUrl
          ) {
            return;
          }

          if (curTrack.audioUrl) {
            lastAudioTrackKeyRef.current = audioTrackKey;
            const dur = await clock.loadAudio(curTrack.audioUrl, curTrack.duration);
            if (cancelled) return;
            durationRef.current = dur;
            setUiDuration(dur);
          } else {
            lastAudioTrackKeyRef.current = '';
            clock.loadMock(curTrack.duration, curTrack.bpm ?? 74, curTrack.chordProgression);
            durationRef.current = curTrack.duration;
            setUiDuration(curTrack.duration);
          }

          clock.setSynthEnabled(configRef.current.synthAudioEnabled);
          controlsRef.current?.syncClockDOM(0, durationRef.current);
          onClockTickRef.current?.(0, durationRef.current);
          // Do not auto-blare mock synth audio when starting in Desktop Player browse view
          if (curTrack.audioUrl || !pausedVisualRef.current) {
            clock.play();
            updatePlayingState(true);
          } else {
            updatePlayingState(false);
          }
          markUserActivity();
        };

        void initPlayback();
        return () => {
          cancelled = true;
        };
      }, [track.id, track.audioUrl, track.isMock, liveStatus.enabled, markUserActivity, updatePlayingState]);

      // Spacebar play/pause
      useEffect(() => {
        const onKeyDown = (e: KeyboardEvent) => {
          if (
            e.code === 'Space' &&
            !(e.target instanceof HTMLInputElement) &&
            !(e.target instanceof HTMLTextAreaElement)
          ) {
            e.preventDefault();
            dispatchTogglePlay();
            markUserActivity();
          }
        };
        window.addEventListener('keydown', onKeyDown);
        return () => window.removeEventListener('keydown', onKeyDown);
      }, [dispatchTogglePlay, markUserActivity]);

      const handleWheel = (e: React.WheelEvent<HTMLDivElement>) => {
        e.preventDefault();
        markUserActivity();
        // MUST use identical elapsed timebase as scrollEngine.step() so 4.2s auto-return works!
        const elapsedSec = (performance.now() - startPerfMsRef.current) * 0.001;
        scrollEngineRef.current.applyUserScroll(e.deltaY * 0.85, elapsedSec);
      };

      const handleStagePointerDown = (e: React.PointerEvent<HTMLDivElement>) => {
        markUserActivity();
        touchStartYRef.current = e.clientY;
        touchLastYRef.current = e.clientY;
        touchMovedRef.current = false;
        const el = frameRef.current;
        const engine = glEngineRef.current;
        if (el && engine) {
          const rect = el.getBoundingClientRect();
          const localX = e.clientX - rect.left;
          const localY = e.clientY - rect.top;
          const inHitZone =
            stageModeRef.current === 'dual'
              ? localY >= 28 && localY <= rect.height - 68
              : localY >= 96 && localY <= rect.height - 132;
          if (inHitZone) {
            const hitIdx = engine.hitTestLine(localY, scrollEngineRef.current.getStates(), localX);
            engine.setPressedLine(hitIdx);
          } else {
            engine.setPressedLine(-1);
          }
        }
      };

      const handleStagePointerMove = (e: React.PointerEvent<HTMLDivElement>) => {
        if (touchLastYRef.current === null || touchStartYRef.current === null) return;
        const dy = touchLastYRef.current - e.clientY;
        if (Math.abs(e.clientY - touchStartYRef.current) > 8) {
          touchMovedRef.current = true;
          glEngineRef.current?.setPressedLine(-1);
        }
        if (touchMovedRef.current) {
          const elapsedSec = (performance.now() - startPerfMsRef.current) * 0.001;
          scrollEngineRef.current.applyUserScroll(dy * 1.15, elapsedSec);
          touchLastYRef.current = e.clientY;
        }
      };

      const handleStagePointerUp = (e: React.PointerEvent<HTMLDivElement>) => {
        const wasTap = !touchMovedRef.current;
        touchStartYRef.current = null;
        touchLastYRef.current = null;
        touchMovedRef.current = false;
        glEngineRef.current?.setPressedLine(-1);

        if (!wasTap) return;
        const el = frameRef.current;
        const engine = glEngineRef.current;
        const clock = clockRef.current;
        if (!el || !engine || !clock) return;

        const rect = el.getBoundingClientRect();
        const localX = e.clientX - rect.left;
        const localY = e.clientY - rect.top;

        if (stageModeRef.current === 'dual') {
          if (localY < 28 || localY > rect.height - 68) return;
        } else {
          if (localY < 96 || localY > rect.height - 132) return;
        }

        const hitIdx = engine.hitTestLine(localY, scrollEngineRef.current.getStates(), localX);
        if (hitIdx >= 0 && hitIdx < trackRef.current.lines.length) {
          const targetLine = trackRef.current.lines[hitIdx];
          const seekMargin = targetLine.startTime > 0 ? 0.025 : 0;
          const targetSec = Math.max(
            0,
            targetLine.startTime + seekMargin - lyricOffsetRef.current
          );
          dispatchSeek(targetSec, hitIdx);
          if (!clock.isPlaying() && !liveModeRef.current) {
            clock.play();
            updatePlayingState(true);
          }
        }
      };

      const handleTogglePlay = useCallback(() => {
        dispatchTogglePlay();
      }, [dispatchTogglePlay]);

      const handleSeek = useCallback(
        (sec: number) => {
          dispatchSeek(sec);
        },
        [dispatchSeek]
      );

      const handlePrev = useCallback(() => {
        if (liveModeRef.current) {
          onExternalControlRef.current?.('prev');
        } else {
          onPrevTrack();
        }
      }, [onPrevTrack]);

      const handleNext = useCallback(() => {
        if (liveModeRef.current) {
          onExternalControlRef.current?.('next');
        } else {
          onNextTrack();
        }
      }, [onNextTrack]);

      return (
        <div className="phone-bezel-wrap fullscreen-wrap">
          <div
            ref={frameRef}
            className="phone-frame borderless dual-pane"
            onWheel={handleWheel}
            onPointerDown={handleStagePointerDown}
            onPointerMove={handleStagePointerMove}
            onPointerUp={handleStagePointerUp}
            onPointerCancel={() => {
              touchStartYRef.current = null;
              touchLastYRef.current = null;
              touchMovedRef.current = false;
              glEngineRef.current?.setPressedLine(-1);
            }}
            onPointerLeave={() => {
              if (touchStartYRef.current !== null) {
                glEngineRef.current?.setPressedLine(-1);
              }
            }}
            onDragOver={(e) => {
              e.preventDefault();
              setDragOver(true);
            }}
            onDragLeave={() => setDragOver(false)}
            onDrop={(e) => {
              e.preventDefault();
              setDragOver(false);
              if (e.dataTransfer.files?.length) {
                onDropFiles(e.dataTransfer.files);
              }
            }}
          >
            {/* Single Unified WebGL2 Canvas: Seamless Aurora Fluid + Right-Column Lyrics + GPU DOF + Bloom */}
            <canvas ref={glCanvasRef} className="stage-canvas-layer" />

            {stageRenderError && (
              <div
                role="status"
                style={{
                  position: 'absolute',
                  top: 68,
                  right: 28,
                  zIndex: 45,
                  maxWidth: 360,
                  padding: '12px 14px',
                  borderRadius: 14,
                  background: 'rgba(18, 18, 22, 0.78)',
                  backdropFilter: 'blur(18px)',
                  border: '1px solid rgba(255,255,255,0.16)',
                  color: '#ffffff',
                  fontSize: 12.5,
                  lineHeight: 1.5,
                  display: 'flex',
                  flexDirection: 'column',
                  gap: 8,
                }}
              >
                <div>{stageRenderError}</div>
                <button
                  type="button"
                  onClick={() => {
                    if (!glCanvasRef.current) return;
                    try {
                      if (!glEngineRef.current) {
                        glEngineRef.current = new LyricEngineGL(glCanvasRef.current);
                      }
                      const engine = glEngineRef.current;
                      const el = frameRef.current;
                      const w = Math.max(240, el?.clientWidth || window.innerWidth);
                      const h = Math.max(320, el?.clientHeight || window.innerHeight);
                      const { layout } = computeStageMetrics(
                        stageModeRef.current,
                        w,
                        h,
                        showTranslationRef.current
                      );
                      engine.resize(w, h, configRef.current);
                      engine.setStageLayout(layout, configRef.current);
                      engine.setLines(convertedStageData.lines, configRef.current);
                      if (trackRef.current.coverDataUrl) {
                        engine.setArtworkUrl(trackRef.current.coverDataUrl);
                      }
                      setStageRenderError(null);
                    } catch (err) {
                      const msg = err instanceof Error ? err.message : '重试失败';
                      setStageRenderError(`图形引擎重试失败（${msg}），音乐播放不受影响`);
                    }
                  }}
                  style={{
                    alignSelf: 'flex-start',
                    padding: '5px 12px',
                    borderRadius: 999,
                    border: 'none',
                    background: 'rgba(255,255,255,0.9)',
                    color: '#111113',
                    fontSize: 12,
                    fontWeight: 600,
                    cursor: 'pointer',
                  }}
                >
                  重试歌词渲染
                </button>
              </div>
            )}

            {/* Dual-Pane Left Column / Portrait Liquid Glass Player UI */}
            <GlassControls
              ref={controlsRef}
              track={displayTrack}
              duration={uiDuration}
              isPlaying={isPlaying}
              controlsDimmed={controlsDimmed}
              synthEnabled={config.synthAudioEnabled}
              bgScrimStrength={config.scrimStrength}
              bgSaturation={config.bgSaturation}
              bgDepthContrast={config.bgDepthContrast}
              stageMode={stageMode}
              showTranslation={showTranslation}
              showLyricsLayer={showLyricsLayer}
              onToggleLyricsLayer={() => setShowLyricsLayer((v) => !v)}
              chineseScriptMode={currentScriptMode}
              onCycleChineseScript={handleCycleScriptMode}
              liveStatus={liveStatus}
              streamQualityLabel={streamQualityLabel}
              volume={volume}
              muted={muted}
              isFavorited={isFavorited}
              isInLocalLibrary={isInLocalLibrary}
              shuffleEnabled={shuffleEnabled}
              repeatMode={repeatMode}
              queueCount={queueCount}
              queueOpen={queueOpen}
              playbackHint={playbackHint}
              onTogglePlay={handleTogglePlay}
              onSeek={handleSeek}
              onPrevTrack={handlePrev}
              onNextTrack={handleNext}
              onToggleSynth={onToggleSynth}
              onChangeVolume={onChangeVolume}
              onToggleMute={onToggleMute}
              onToggleFavorite={onToggleFavorite}
              onToggleLocalLibrary={onToggleLocalLibrary}
              onGoToArtist={onGoToArtist}
              onGoToAlbum={onGoToAlbum}
              onOpenManualGlow={onOpenManualGlow}
              onToggleShuffle={onToggleShuffle}
              onCycleRepeat={onCycleRepeat}
              onToggleQueue={onToggleQueue}
              onToggleTranslation={onToggleTranslation}
              onToggleLiveSync={onToggleLiveSync}
              onChangeLyricOffset={onChangeLyricOffset}
              onChangeLyricSourcePref={onChangeLyricSourcePref}
              onSetGlobalLyricSourcePref={onSetGlobalLyricSourcePref}
              globalLyricSourcePref={globalLyricSourcePref}
              onChangeConfig={onChangeConfig}
              onRefetchLiveLyrics={onRefetchLiveLyrics}
              onReturnToPlayer={onReturnToPlayer}
              onSheetDragMove={onSheetDragMove}
              onSheetDragEnd={onSheetDragEnd}
              onUserActivity={markUserActivity}
            />

            {dragOver && (
              <div className="stage-drop-overlay">
                <Upload size={28} strokeWidth={1.8} />
                <div style={{ fontSize: 15, fontWeight: 600 }}>松开加载本地音频 / 逐字歌词</div>
                <div style={{ fontSize: 12, color: 'rgba(255,255,255,0.62)' }}>
                  支持 .mp3 / .m4a / .flac 与 .ttml / .yrc / .lrc
                </div>
              </div>
            )}
          </div>
        </div>
      );
    }
  )
);

PhoneStage.displayName = 'PhoneStage';
