import React, { forwardRef, useCallback, useEffect, useImperativeHandle, useRef, useState } from 'react';
import { Upload } from 'lucide-react';
import type { EngineConfig } from '../core/config';
import { PlaybackClock } from '../core/clock';
import { extractPaletteFromImage } from '../core/colorExtractor';
import { CascadeSpringScrollEngine } from '../core/engine/physics';
import type { LyricTrack } from '../core/lyrics/types';
import { LyricEngineGL, type RenderTelemetry } from '../renderer/LyricEngineGL';
import { GlassControls, type GlassControlsHandle } from './GlassControls';

export interface PhoneStageHandle {
  syncExternalClock: (positionSec: number, isPlaying: boolean, durationSec: number) => void;
}

interface PhoneStageProps {
  track: LyricTrack;
  config: EngineConfig;
  borderless: boolean;
  liveMode: boolean;
  lyricOffsetSec: number;
  onPrevTrack: () => void;
  onNextTrack: () => void;
  onToggleSynth: () => void;
  onExternalControl?: (action: 'toggle' | 'prev' | 'next' | 'seek', positionSec?: number) => void;
  onDropFiles: (files: FileList) => void;
  onTelemetry: (t: RenderTelemetry) => void;
}

export const PhoneStage = React.memo(
  forwardRef<PhoneStageHandle, PhoneStageProps>(
    (
      {
        track,
        config,
        borderless,
        liveMode,
        lyricOffsetSec,
        onPrevTrack,
        onNextTrack,
        onToggleSynth,
        onExternalControl,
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

      const liveModeRef = useRef<boolean>(liveMode);
      liveModeRef.current = liveMode;

      const onExternalControlRef = useRef(onExternalControl);
      onExternalControlRef.current = onExternalControl;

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
      const touchStartYRef = useRef<number | null>(null);
      const touchLastYRef = useRef<number | null>(null);
      const touchMovedRef = useRef<boolean>(false);

      // Preserve external playback position when lyrics arrive asynchronously for the same live song
      const lastExternalTrackIdRef = useRef<string>('');

      useImperativeHandle(
        ref,
        () => ({
          syncExternalClock(positionSec: number, playing: boolean, durationSec: number) {
            const clock = clockRef.current;
            if (!clock) return;
            clock.syncExternal(positionSec, playing, durationSec);
            if (durationSec > 1 && Math.abs(durationSec - durationRef.current) > 0.5) {
              durationRef.current = durationSec;
              setUiDuration(durationSec);
            }
            setIsPlaying((prev) => (prev === playing ? prev : playing));
          },
        }),
        []
      );

      const markUserActivity = useCallback(() => {
        setControlsDimmed(false);
        if (idleTimerRef.current !== null) {
          window.clearTimeout(idleTimerRef.current);
        }
        idleTimerRef.current = window.setTimeout(() => {
          setControlsDimmed(true);
        }, 3000);
      }, []);

      // Initialize single unified WebGL2 engine + playback clock once
      useEffect(() => {
        const clock = new PlaybackClock(() => {
          if (liveModeRef.current) return;
          clock.seek(0);
          clock.play();
          scrollEngineRef.current.exitBrowsing(0);
          setIsPlaying(true);
        });
        clockRef.current = clock;

        if (glCanvasRef.current) {
          glEngineRef.current = new LyricEngineGL(glCanvasRef.current);
        }

        const syncSizes = () => {
          const el = frameRef.current;
          const engine = glEngineRef.current;
          if (!el || !engine) return;
          const rect = el.getBoundingClientRect();
          const w = Math.max(240, rect.width);
          const h = Math.max(320, rect.height);
          const changed = engine.resize(w, h, configRef.current);
          if (changed) {
            scrollEngineRef.current.updateLayoutMetrics(
              engine.getLineDocYs(),
              h,
              engine.getTotalContentHeight()
            );
          }
        };

        const ro = new ResizeObserver(syncSizes);
        if (frameRef.current) ro.observe(frameRef.current);
        syncSizes();

        // Main 120Hz+ rAF render loop — ZERO React setState calls inside the hot path!
        let rafId = 0;
        let lastPerfMs = performance.now();
        const startPerfMs = lastPerfMs;
        let fpsFrames = 0;
        let fpsLastMs = lastPerfMs;
        let currentFps = 60;
        let lastTelemetryMs = 0;
        let lastActiveLine = -1;
        let lastBloomState = true;
        let lastConfigSig = '';

        const frame = (nowMs: number) => {
          const dtSec = Math.min(0.05, Math.max(0.0005, (nowMs - lastPerfMs) * 0.001));
          lastPerfMs = nowMs;
          const elapsedSec = (nowMs - startPerfMs) * 0.001;

          fpsFrames++;
          if (nowMs - fpsLastMs >= 450) {
            currentFps = Math.round((fpsFrames * 1000) / (nowMs - fpsLastMs));
            fpsFrames = 0;
            fpsLastMs = nowMs;
          }

          const cfg = configRef.current;
          const rawSec = clock.getRawTime(nowMs);
          const lyricSec = clock.getTime(nowMs);
          const engine = glEngineRef.current;
          const scrollEngine = scrollEngineRef.current;

          // Direct DOM scaleX + whole-second time update (ZERO React re-render!)
          controlsRef.current?.syncClockDOM(rawSec, durationRef.current);

          let activeLineIndex = 0;
          let bloomInfo = { activeBloomCount: 0, bloomSkipped: true };

          if (engine) {
            activeLineIndex = engine.findActiveLineIndex(lyricSec);
            scrollEngine.step(dtSec, elapsedSec, activeLineIndex, engine.getLineDocYs(), cfg);
            bloomInfo = engine.renderFrame({
              nowSec: lyricSec,
              elapsedPerfSec: elapsedSec,
              dtSec,
              activeLineIndex,
              scrollEngine,
              config: cfg,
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
          ro.disconnect();
          if (idleTimerRef.current !== null) window.clearTimeout(idleTimerRef.current);
          clock.destroy();
          glEngineRef.current?.destroy();
        };
      }, [markUserActivity]);

      // Sync synth mute toggle & lyric timing offset
      useEffect(() => {
        clockRef.current?.setSynthEnabled(config.synthAudioEnabled);
      }, [config.synthAudioEnabled]);

      useEffect(() => {
        clockRef.current?.setTimeOffset(liveMode ? lyricOffsetSec : 0);
      }, [liveMode, lyricOffsetSec]);

      // Load track, extract palette, build static GPU Glyph Atlas ONCE, and start/sync playback
      useEffect(() => {
        const clock = clockRef.current;
        const engine = glEngineRef.current;
        const el = frameRef.current;
        if (!clock || !engine || !el) return;

        let cancelled = false;

        const loadTrack = async () => {
          const pal = await extractPaletteFromImage(track.coverDataUrl);
          if (cancelled) return;
          engine.setPalette(pal, false);

          const rect = el.getBoundingClientRect();
          engine.resize(rect.width, rect.height, configRef.current);
          engine.setLines(track.lines, configRef.current);
          scrollEngineRef.current.reset(
            engine.getLineDocYs(),
            rect.height,
            engine.getTotalContentHeight()
          );

          if (liveMode) {
            const isSameLiveSong =
              lastExternalTrackIdRef.current === track.id && clock.getMode() === 'external';
            lastExternalTrackIdRef.current = track.id;
            if (!isSameLiveSong) {
              clock.loadExternal(track.duration, clock.getMode() === 'external' ? clock.getRawTime() : 0, clock.isPlaying());
            }
            durationRef.current = Math.max(1, track.duration);
            setUiDuration(durationRef.current);
            setIsPlaying(clock.isPlaying());
            const curLine = engine.findActiveLineIndex(clock.getTime());
            scrollEngineRef.current.exitBrowsing(curLine);
            onTelemetryRef.current({
              fps: 60,
              activeLineIndex: curLine,
              activeBloomCount: 0,
              bloomSkipped: true,
              isBrowsing: false,
              diagnostics: engine.getLineDiagnostics(curLine),
            });
            return;
          }

          lastExternalTrackIdRef.current = '';

          if (track.audioUrl) {
            const dur = await clock.loadAudio(track.audioUrl, track.duration);
            if (cancelled) return;
            durationRef.current = dur;
            setUiDuration(dur);
          } else {
            clock.loadMock(track.duration, track.bpm ?? 74, track.chordProgression);
            durationRef.current = track.duration;
            setUiDuration(track.duration);
          }

          clock.setSynthEnabled(configRef.current.synthAudioEnabled);
          controlsRef.current?.syncClockDOM(0, durationRef.current);
          clock.play();
          setIsPlaying(true);
          markUserActivity();

          onTelemetryRef.current({
            fps: 60,
            activeLineIndex: 0,
            activeBloomCount: 0,
            bloomSkipped: true,
            isBrowsing: false,
            diagnostics: engine.getLineDiagnostics(0),
          });
        };

        void loadTrack();
        return () => {
          cancelled = true;
        };
      }, [track, liveMode, markUserActivity]);

      // Spacebar play/pause
      useEffect(() => {
        const onKeyDown = (e: KeyboardEvent) => {
          if (e.code === 'Space' && !(e.target instanceof HTMLInputElement)) {
            e.preventDefault();
            if (liveModeRef.current) {
              onExternalControlRef.current?.('toggle');
              const playing = clockRef.current?.toggle() ?? false;
              setIsPlaying(playing);
            } else {
              const playing = clockRef.current?.toggle() ?? false;
              setIsPlaying(playing);
            }
            markUserActivity();
          }
        };
        window.addEventListener('keydown', onKeyDown);
        return () => window.removeEventListener('keydown', onKeyDown);
      }, [markUserActivity]);

      const handleWheel = (e: React.WheelEvent<HTMLDivElement>) => {
        e.preventDefault();
        markUserActivity();
        scrollEngineRef.current.applyUserScroll(e.deltaY * 0.85, performance.now() * 0.001);
      };

      const handleStagePointerDown = (e: React.PointerEvent<HTMLDivElement>) => {
        markUserActivity();
        touchStartYRef.current = e.clientY;
        touchLastYRef.current = e.clientY;
        touchMovedRef.current = false;
      };

      const handleStagePointerMove = (e: React.PointerEvent<HTMLDivElement>) => {
        if (touchLastYRef.current === null || touchStartYRef.current === null) return;
        const dy = touchLastYRef.current - e.clientY;
        if (Math.abs(e.clientY - touchStartYRef.current) > 8) {
          touchMovedRef.current = true;
        }
        if (touchMovedRef.current) {
          scrollEngineRef.current.applyUserScroll(dy * 1.15, performance.now() * 0.001);
          touchLastYRef.current = e.clientY;
        }
      };

      const handleStagePointerUp = (e: React.PointerEvent<HTMLDivElement>) => {
        const wasTap = !touchMovedRef.current;
        touchStartYRef.current = null;
        touchLastYRef.current = null;
        touchMovedRef.current = false;

        if (!wasTap) return;
        const el = frameRef.current;
        const engine = glEngineRef.current;
        const clock = clockRef.current;
        if (!el || !engine || !clock) return;

        const rect = el.getBoundingClientRect();
        const localY = e.clientY - rect.top;
        if (localY < 96 || localY > rect.height - 132) return;

        const hitIdx = engine.hitTestLine(localY, scrollEngineRef.current.getStates());
        if (hitIdx >= 0 && hitIdx < trackRef.current.lines.length) {
          const targetLine = trackRef.current.lines[hitIdx];
          const targetSec = Math.max(0, targetLine.startTime - (liveModeRef.current ? lyricOffsetSec : 0));
          if (liveModeRef.current) {
            onExternalControlRef.current?.('seek', targetSec);
          }
          clock.seek(targetSec);
          if (!clock.isPlaying() && !liveModeRef.current) {
            clock.play();
            setIsPlaying(true);
          }
          scrollEngineRef.current.exitBrowsing(hitIdx);
          controlsRef.current?.syncClockDOM(targetSec, durationRef.current);
        }
      };

      const handleTogglePlay = useCallback(() => {
        if (liveModeRef.current) {
          onExternalControlRef.current?.('toggle');
        }
        const playing = clockRef.current?.toggle() ?? false;
        setIsPlaying(playing);
      }, []);

      const handleSeek = useCallback((sec: number) => {
        if (liveModeRef.current) {
          onExternalControlRef.current?.('seek', sec);
        }
        clockRef.current?.seek(sec);
        controlsRef.current?.syncClockDOM(sec, durationRef.current);
        scrollEngineRef.current.exitBrowsing();
      }, []);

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
        <div className="phone-bezel-wrap">
          <div
            ref={frameRef}
            className={`phone-frame ${borderless ? 'borderless' : ''}`}
            onWheel={handleWheel}
            onPointerDown={handleStagePointerDown}
            onPointerMove={handleStagePointerMove}
            onPointerUp={handleStagePointerUp}
            onPointerCancel={() => {
              touchStartYRef.current = null;
              touchLastYRef.current = null;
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
            {/* Single Unified WebGL2 Canvas: Fluid Mesh + Glyph Atlas + DOF Mips + Dual-Kawase Bloom */}
            <canvas ref={glCanvasRef} className="stage-canvas-layer" />

            {/* Apple Music Header & Zero-Rerender Liquid Glass Controls */}
            <GlassControls
              ref={controlsRef}
              track={track}
              duration={uiDuration}
              isPlaying={isPlaying}
              controlsDimmed={controlsDimmed}
              synthEnabled={config.synthAudioEnabled}
              onTogglePlay={handleTogglePlay}
              onSeek={handleSeek}
              onPrevTrack={handlePrev}
              onNextTrack={handleNext}
              onToggleSynth={onToggleSynth}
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
