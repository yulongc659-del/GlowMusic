import React, { forwardRef, useImperativeHandle, useRef, useState } from 'react';
import {
  ChevronDown,
  ChevronRight,
  Disc3,
  Languages,
  ListMusic,
  Maximize2,
  MessageSquareQuote,
  Mic2,
  Minus,
  MinusCircle,
  MoreHorizontal,
  Pause,
  Play,
  Plus,
  PlusCircle,
  Radio,
  RefreshCw,
  Repeat,
  Repeat1,
  Shuffle,
  SkipBack,
  SkipForward,
  SlidersHorizontal,
  Smartphone,
  Sparkles,
  Star,
  Type,
  Volume1,
  Volume2,
  VolumeX,
} from 'lucide-react';
import { FLUID_VELVET_PRESETS, type EngineConfig } from '../core/config';
import {
  scriptModeShortLabel,
  scriptModeTooltip,
  type ChineseScriptMode,
} from '../core/lyrics/chineseScript';
import {
  LYRIC_SOURCE_OPTIONS,
  type LiveSyncStatus,
  type LyricSourcePref,
  type RepeatMode,
} from '../core/liveSync';
import type { LyricTrack } from '../core/lyrics/types';

export type StageMode = 'lab' | 'dual' | 'phone';

export interface GlassControlsHandle {
  /** Direct DOM update called from rAF — zero React re-renders during playback! */
  syncClockDOM: (nowSec: number, duration: number) => void;
}

interface GlassControlsProps {
  track: LyricTrack;
  duration: number;
  isPlaying: boolean;
  controlsDimmed: boolean;
  synthEnabled: boolean;
  bgScrimStrength: number;
  bgSaturation: number;
  bgDepthContrast: number;
  stageMode: StageMode;
  showTranslation: boolean;
  liveStatus: LiveSyncStatus;
  streamQualityLabel?: string;
  volume: number;
  muted: boolean;
  isFavorited: boolean;
  isInLocalLibrary?: boolean;
  shuffleEnabled: boolean;
  repeatMode: RepeatMode;
  queueCount: number;
  queueOpen: boolean;
  playbackHint?: string;
  onTogglePlay: () => void;
  onSeek: (sec: number) => void;
  onPrevTrack: () => void;
  onNextTrack: () => void;
  onToggleSynth: () => void;
  onChangeVolume: (vol: number) => void;
  onToggleMute: () => void;
  onToggleFavorite: () => void;
  onToggleLocalLibrary?: () => void;
  onGoToArtist?: () => void;
  onGoToAlbum?: () => void;
  onOpenTuning?: () => void;
  onToggleShuffle: () => void;
  onCycleRepeat: () => void;
  onToggleQueue: () => void;
  onToggleTranslation: () => void;
  chineseScriptMode?: ChineseScriptMode;
  onCycleChineseScript?: () => void;
  onToggleLiveSync: () => void;
  onChangeLyricOffset: (offsetSec: number) => void;
  onChangeLyricSourcePref?: (pref: LyricSourcePref) => void;
  onChangeConfig: (patch: Partial<EngineConfig>) => void;
  onRefetchLiveLyrics: () => void;
  onSwitchStageMode: (mode: StageMode) => void;
  onReturnToPlayer?: () => void;
  onToggleLabDrawer?: () => void;
  onSheetDragMove?: (dy: number) => void;
  onSheetDragEnd?: (dy: number, velocityY: number) => void;
  onUserActivity: () => void;
}

function formatTime(sec: number): string {
  const s = Math.max(0, Math.floor(sec));
  const m = Math.floor(s / 60);
  const rem = s % 60;
  return `${m}:${rem.toString().padStart(2, '0')}`;
}

/** Minimal Apple Music Lossless twin-wave icon */
const LosslessIcon: React.FC = () => (
  <svg width="13" height="9" viewBox="0 0 18 12" fill="none" aria-hidden="true">
    <path
      d="M1 8.5C2.8 8.5 3.6 3.5 5.6 3.5C7.6 3.5 8.4 8.5 10.4 8.5C12.4 8.5 13.2 3.5 15.2 3.5C16.1 3.5 16.6 5.2 17 6.5"
      stroke="currentColor"
      strokeWidth="1.6"
      strokeLinecap="round"
    />
    <path
      d="M1 5.5C2.5 5.5 3.6 10 5.6 10C7.6 10 8.5 2 10.5 2C12.5 2 13.4 9.5 15.2 9.5C16.1 9.5 16.6 8 17 6.8"
      stroke="currentColor"
      strokeWidth="1.3"
      strokeLinecap="round"
      opacity="0.65"
    />
  </svg>
);

export const GlassControls = React.memo(
  forwardRef<GlassControlsHandle, GlassControlsProps>(
    (
      {
        track,
        duration,
        isPlaying,
        controlsDimmed,
        synthEnabled,
        bgScrimStrength,
        bgSaturation,
        bgDepthContrast,
        stageMode,
        showTranslation,
        liveStatus,
        streamQualityLabel,
        volume,
        muted,
        isFavorited,
        isInLocalLibrary = false,
        shuffleEnabled,
        repeatMode,
        queueCount,
        queueOpen,
        playbackHint = '',
        onTogglePlay,
        onSeek,
        onPrevTrack,
        onNextTrack,
        onToggleSynth,
        onChangeVolume,
        onToggleMute,
        onToggleFavorite,
        onToggleLocalLibrary,
        onGoToArtist,
        onGoToAlbum,
        onOpenTuning,
        onToggleShuffle,
        onCycleRepeat,
        onToggleQueue,
        onToggleTranslation,
        chineseScriptMode = 'original',
        onCycleChineseScript,
        onToggleLiveSync,
        onChangeLyricOffset,
        onChangeLyricSourcePref,
        onChangeConfig,
        onRefetchLiveLyrics,
        onSwitchStageMode,
        onReturnToPlayer,
        onToggleLabDrawer,
        onSheetDragMove,
        onSheetDragEnd,
        onUserActivity,
      },
      ref
    ) => {
      const [coverViewOpen, setCoverViewOpen] = useState(false);
      const [menuOpen, setMenuOpen] = useState(false);
      const [jumpPopoverOpen, setJumpPopoverOpen] = useState(false);
      const [sourceSubmenuOpen, setSourceSubmenuOpen] = useState(false);
      const [dragging, setDragging] = useState(false);
      const [volDragging, setVolDragging] = useState(false);

      const scrubRef = useRef<HTMLDivElement | null>(null);
      const fillRef = useRef<HTMLDivElement | null>(null);
      const elapsedRef = useRef<HTMLSpanElement | null>(null);
      const remainingRef = useRef<HTMLSpanElement | null>(null);
      const scrubDraggingRef = useRef<boolean>(false);
      const scrubPreviewSecRef = useRef<number>(0);
      const volTrackRef = useRef<HTMLDivElement | null>(null);

      // Interactive Apple Music swipe-down-to-dismiss gesture tracker (zero per-frame React state!)
      const sheetDragRef = useRef<{
        active: boolean;
        engaged: boolean;
        pointerId: number;
        startX: number;
        startY: number;
        lastY: number;
        lastTimeMs: number;
        vy: number;
        fromGrabber: boolean;
      } | null>(null);

      const handleSheetPointerDown = (e: React.PointerEvent<HTMLElement>, fromGrabber = false) => {
        if (!onReturnToPlayer || !onSheetDragMove || !onSheetDragEnd) return;
        if (e.button !== 0) return;
        const target = e.target as HTMLElement | null;
        if (
          !fromGrabber &&
          target?.closest('button, input, .am-scrub-zone, .am-quick-popover, .dual-ipad-menu, .dual-jump-popover, .dual-vol-zone, .dual-vol-track')
        ) {
          return;
        }
        e.stopPropagation();
        onUserActivity();
        sheetDragRef.current = {
          active: true,
          engaged: false,
          pointerId: e.pointerId,
          startX: e.clientX,
          startY: e.clientY,
          lastY: e.clientY,
          lastTimeMs: performance.now(),
          vy: 0,
          fromGrabber,
        };
      };

      const handleSheetPointerMove = (e: React.PointerEvent<HTMLElement>) => {
        const st = sheetDragRef.current;
        if (!st || !st.active || st.pointerId !== e.pointerId) return;
        const dx = e.clientX - st.startX;
        const dy = e.clientY - st.startY;
        if (!st.engaged) {
          if (dy > 8 && dy > Math.abs(dx) * 1.08) {
            st.engaged = true;
            try {
              e.currentTarget.setPointerCapture(e.pointerId);
            } catch {}
          } else if (Math.abs(dx) > 14 || dy < -14) {
            st.active = false;
            return;
          } else {
            return;
          }
        }
        e.stopPropagation();
        const now = performance.now();
        const dt = Math.max(1, now - st.lastTimeMs);
        const instVy = (e.clientY - st.lastY) / dt;
        st.vy = st.vy * 0.55 + instVy * 0.45;
        st.lastY = e.clientY;
        st.lastTimeMs = now;
        onSheetDragMove?.(Math.max(0, dy));
      };

      const handleSheetPointerUp = (e: React.PointerEvent<HTMLElement>) => {
        const st = sheetDragRef.current;
        if (!st || st.pointerId !== e.pointerId) return;
        sheetDragRef.current = null;
        if (st.engaged) {
          e.stopPropagation();
          try {
            e.currentTarget.releasePointerCapture(e.pointerId);
          } catch {}
          const dy = Math.max(0, e.clientY - st.startY);
          onSheetDragEnd?.(dy, st.vy);
        } else if (st.fromGrabber && Math.hypot(e.clientX - st.startX, e.clientY - st.startY) < 8) {
          e.stopPropagation();
          onReturnToPlayer?.();
        }
      };

      const handleSheetPointerCancel = (e: React.PointerEvent<HTMLElement>) => {
        const st = sheetDragRef.current;
        if (!st || st.pointerId !== e.pointerId) return;
        sheetDragRef.current = null;
        if (st.engaged) {
          onSheetDragEnd?.(0, 0);
        }
      };

      const lastWholeSecRef = useRef<number>(-1);
      const lastDurationRef = useRef<number>(duration);
      lastDurationRef.current = Math.max(0.1, duration);

      const paintScrubDOM = (sec: number, dur: number, forceText = false) => {
        const safeDur = Math.max(0.1, dur);
        const ratio = Math.max(0, Math.min(1, sec / safeDur));
        if (fillRef.current) {
          fillRef.current.style.transform = `scaleX(${ratio.toFixed(5)})`;
        }
        const whole = Math.floor(sec);
        if (forceText || whole !== lastWholeSecRef.current) {
          lastWholeSecRef.current = whole;
          if (elapsedRef.current) {
            elapsedRef.current.textContent = formatTime(sec);
          }
          if (remainingRef.current) {
            remainingRef.current.textContent = `-${formatTime(Math.max(0, safeDur - sec))}`;
          }
        }
      };

      useImperativeHandle(
        ref,
        () => ({
          syncClockDOM(nowSec: number, dur: number) {
            if (scrubDraggingRef.current) return;
            paintScrubDOM(nowSec, dur, false);
          },
        }),
        []
      );

      const computeScrubSec = (clientX: number): number | null => {
        const rect = scrubRef.current?.getBoundingClientRect();
        if (!rect || rect.width <= 0) return null;
        const ratio = Math.max(0, Math.min(1, (clientX - rect.left) / rect.width));
        return ratio * lastDurationRef.current;
      };

      const handleScrubPointerDown = (e: React.PointerEvent<HTMLDivElement>) => {
        e.stopPropagation();
        onUserActivity();
        const sec = computeScrubSec(e.clientX);
        if (sec === null) return;
        scrubDraggingRef.current = true;
        scrubPreviewSecRef.current = sec;
        setDragging(true);
        try {
          e.currentTarget.setPointerCapture(e.pointerId);
        } catch {}
        paintScrubDOM(sec, lastDurationRef.current, true);
      };

      const handleScrubPointerMove = (e: React.PointerEvent<HTMLDivElement>) => {
        if (!scrubDraggingRef.current) return;
        e.stopPropagation();
        const sec = computeScrubSec(e.clientX);
        if (sec === null) return;
        scrubPreviewSecRef.current = sec;
        paintScrubDOM(sec, lastDurationRef.current, true);
      };

      const handleScrubPointerUp = (e: React.PointerEvent<HTMLDivElement>) => {
        if (!scrubDraggingRef.current) return;
        e.stopPropagation();
        const sec = computeScrubSec(e.clientX) ?? scrubPreviewSecRef.current;
        scrubDraggingRef.current = false;
        setDragging(false);
        try {
          e.currentTarget.releasePointerCapture(e.pointerId);
        } catch {}
        lastWholeSecRef.current = -1;
        paintScrubDOM(sec, lastDurationRef.current, true);
        onSeek(sec);
      };

      const handleScrubPointerCancel = (e: React.PointerEvent<HTMLDivElement>) => {
        if (!scrubDraggingRef.current) return;
        scrubDraggingRef.current = false;
        setDragging(false);
        try {
          e.currentTarget.releasePointerCapture(e.pointerId);
        } catch {}
      };

      const updateVolumeFromClientX = (clientX: number) => {
        const rect = volTrackRef.current?.getBoundingClientRect();
        if (!rect || rect.width <= 0) return;
        const ratio = Math.max(0, Math.min(1, (clientX - rect.left) / rect.width));
        onChangeVolume(Math.round(ratio * 100) / 100);
      };

      const handleVolPointerDown = (e: React.PointerEvent<HTMLDivElement>) => {
        e.stopPropagation();
        onUserActivity();
        setVolDragging(true);
        try {
          e.currentTarget.setPointerCapture(e.pointerId);
        } catch {}
        updateVolumeFromClientX(e.clientX);
      };

      const handleVolPointerMove = (e: React.PointerEvent<HTMLDivElement>) => {
        if (!volDragging) return;
        e.stopPropagation();
        updateVolumeFromClientX(e.clientX);
      };

      const handleVolPointerUp = (e: React.PointerEvent<HTMLDivElement>) => {
        if (!volDragging) return;
        e.stopPropagation();
        setVolDragging(false);
        try {
          e.currentTarget.releasePointerCapture(e.pointerId);
        } catch {}
      };

      const effectiveVol = muted ? 0 : Math.max(0, Math.min(1, volume));
      const repeatTitle =
        repeatMode === 'one'
          ? '单曲循环（点击关闭循环）'
          : repeatMode === 'all'
            ? '列表循环（点击切换单曲循环）'
            : '顺序播放（点击开启列表循环）';

      const renderVolumeRow = () => (
        <div className="dual-volume-row" onClick={(e) => e.stopPropagation()}>
          <button
            type="button"
            className={`dual-vol-icon ${muted || effectiveVol <= 0.001 ? 'muted' : ''}`}
            onClick={() => {
              onUserActivity();
              onToggleMute();
            }}
            title={muted ? '取消静音' : '静音'}
            aria-label={muted ? '取消静音' : '静音'}
          >
            {muted || effectiveVol <= 0.001 ? <VolumeX size={15} /> : <Volume1 size={15} />}
          </button>
          <div
            ref={volTrackRef}
            className={`dual-vol-zone ${volDragging ? 'dragging' : ''}`}
            onPointerDown={handleVolPointerDown}
            onPointerMove={handleVolPointerMove}
            onPointerUp={handleVolPointerUp}
            onPointerCancel={handleVolPointerUp}
            role="slider"
            aria-label="音量"
            aria-valuemin={0}
            aria-valuemax={100}
            aria-valuenow={Math.round(effectiveVol * 100)}
            title={
              liveStatus.enabled
                ? `Apple Music 音量 ${Math.round(effectiveVol * 100)}%（拖动调节）`
                : `播放器音量 ${Math.round(effectiveVol * 100)}%（拖动调节）`
            }
          >
            <div className="dual-vol-track">
              <div
                className={`dual-vol-fill ${muted ? 'muted' : ''}`}
                style={{ width: `${(effectiveVol * 100).toFixed(1)}%` }}
              />
            </div>
          </div>
          <button
            type="button"
            className="dual-vol-icon"
            onClick={() => {
              onUserActivity();
              onChangeVolume(1);
            }}
            title="最大音量 (100%)"
            aria-label="最大音量"
          >
            <Volume2 size={15} />
          </button>
        </div>
      );

      const stepOffset = (delta: number) => {
        onUserActivity();
        const next = Math.max(-3.0, Math.min(3.0, Math.round((liveStatus.lyricOffsetSec + delta) * 20) / 20));
        onChangeLyricOffset(next);
      };

      const renderScrubBar = (showLosslessBadge: boolean) => (
        <div
          className={`am-scrub-zone ${dragging ? 'dragging' : ''}`}
          ref={scrubRef}
          onPointerDown={handleScrubPointerDown}
          onPointerMove={handleScrubPointerMove}
          onPointerUp={handleScrubPointerUp}
          onPointerCancel={handleScrubPointerCancel}
        >
          <div className="am-scrub-track">
            <div ref={fillRef} className="am-scrub-fill" />
          </div>
          <div className="am-time-row">
            <span ref={elapsedRef}>0:00</span>
            {showLosslessBadge && (
              <span
                className="am-lossless-badge"
                title={liveStatus.enabled ? 'Apple Music 无损联动' : streamQualityLabel || '高解析音频'}
              >
                <LosslessIcon />
                <span>
                  {liveStatus.enabled && liveStatus.isAppleMusic
                    ? '无损'
                    : streamQualityLabel || '无损'}
                </span>
              </span>
            )}
            <span ref={remainingRef}>-{formatTime(duration)}</span>
          </div>
        </div>
      );

      const renderLyricPopover = () =>
        menuOpen ? (
          <div
            className="am-quick-popover"
            onClick={(e) => e.stopPropagation()}
            onPointerDown={(e) => e.stopPropagation()}
          >
            <div className="am-popover-header">
              <span>歌词与联动快捷菜单</span>
              <button
                type="button"
                className="am-popover-close"
                onClick={() => setMenuOpen(false)}
              >
                完成
              </button>
            </div>

            <div className="am-popover-row">
              <span className="am-popover-label">当前词源</span>
              <span className="am-popover-val">
                {liveStatus.lyricSource ||
                  (liveStatus.lyricStatus === 'loading'
                    ? '匹配中…'
                    : liveStatus.lyricStatus === 'instrumental'
                      ? '纯音乐'
                      : track.isMock
                        ? '内置边界原型'
                        : '在线 / 本地歌词')}
              </span>
            </div>

            {onChangeLyricSourcePref && (() => {
              const effectiveSelectedSource =
                liveStatus.lyricSourcePref === 'auto' && liveStatus.matchedLyricSource
                  ? liveStatus.matchedLyricSource
                  : liveStatus.lyricSourcePref;
              return (
                <div className="am-popover-source-wrap">
                  <div className="am-popover-subhead">
                    <span>手动切换词源</span>
                  </div>
                  <div className="am-popover-source-chips">
                    {LYRIC_SOURCE_OPTIONS.map((opt) => (
                      <button
                        key={opt.id}
                        type="button"
                        className={`am-preset-chip ${effectiveSelectedSource === opt.id ? 'active' : ''}`}
                        onClick={() => {
                          onUserActivity();
                          onChangeLyricSourcePref(opt.id);
                        }}
                      >
                        {opt.shortLabel}
                      </button>
                    ))}
                  </div>
                </div>
              );
            })()}

            <div className="am-popover-row">
              <span className="am-popover-label">
                {liveStatus.enabled ? '联动时轴补偿' : '单曲时轴偏移'}
              </span>
              <div className="am-offset-stepper">
                <button
                  type="button"
                  className="am-step-btn"
                  onClick={() => stepOffset(-0.1)}
                  title="歌词延后 0.1s"
                >
                  <Minus size={12} />
                </button>
                <button
                  type="button"
                  className="am-step-val"
                  onClick={() => onChangeLyricOffset(0)}
                  title="点击归零（正值让歌词提前，负值让歌词延后）"
                >
                  {liveStatus.lyricOffsetSec >= 0 ? '+' : ''}
                  {liveStatus.lyricOffsetSec.toFixed(2)}s
                </button>
                <button
                  type="button"
                  className="am-step-btn"
                  onClick={() => stepOffset(0.1)}
                  title="歌词提前 0.1s"
                >
                  <Plus size={12} />
                </button>
              </div>
            </div>

            <div className="am-popover-divider" />

            <div className="am-popover-subhead">
              <span>流光暗丝绒背景</span>
              <div className="am-popover-presets">
                {FLUID_VELVET_PRESETS.map((preset) => {
                  const isActive =
                    Math.abs(bgScrimStrength - preset.scrimStrength) < 0.025 &&
                    Math.abs(bgSaturation - preset.bgSaturation) < 0.04 &&
                    Math.abs(bgDepthContrast - preset.bgDepthContrast) < 0.04;
                  return (
                    <button
                      key={preset.id}
                      type="button"
                      className={`am-preset-chip ${isActive ? 'active' : ''}`}
                      onClick={() => {
                        onUserActivity();
                        onChangeConfig({
                          scrimStrength: preset.scrimStrength,
                          bgSaturation: preset.bgSaturation,
                          bgDepthContrast: preset.bgDepthContrast,
                        });
                      }}
                    >
                      {preset.id === 'velvet' ? '暗丝绒' : preset.id === 'midnight' ? '极夜' : '鲜活'}
                    </button>
                  );
                })}
              </div>
            </div>

            <label className="am-mini-slider-row">
              <span className="am-mini-slider-label">暗度</span>
              <input
                type="range"
                className="am-mini-range"
                min={0}
                max={0.85}
                step={0.02}
                value={bgScrimStrength}
                onChange={(e) => {
                  onUserActivity();
                  onChangeConfig({ scrimStrength: Number(e.target.value) });
                }}
              />
              <span className="am-mini-slider-val">{Math.round(bgScrimStrength * 100)}%</span>
            </label>

            <label className="am-mini-slider-row">
              <span className="am-mini-slider-label">浓度</span>
              <input
                type="range"
                className="am-mini-range"
                min={0.2}
                max={1.4}
                step={0.02}
                value={bgSaturation}
                onChange={(e) => {
                  onUserActivity();
                  onChangeConfig({ bgSaturation: Number(e.target.value) });
                }}
              />
              <span className="am-mini-slider-val">{Math.round(bgSaturation * 100)}%</span>
            </label>

            <label className="am-mini-slider-row">
              <span className="am-mini-slider-label">层次</span>
              <input
                type="range"
                className="am-mini-range"
                min={0.5}
                max={1.5}
                step={0.02}
                value={bgDepthContrast}
                onChange={(e) => {
                  onUserActivity();
                  onChangeConfig({ bgDepthContrast: Number(e.target.value) });
                }}
              />
              <span className="am-mini-slider-val">{Math.round(bgDepthContrast * 100)}%</span>
            </label>

            <div className="am-popover-actions">
              <button
                type="button"
                className={`am-popover-pill ${liveStatus.enabled ? 'active' : ''}`}
                onClick={() => {
                  onUserActivity();
                  onToggleLiveSync();
                }}
              >
                <Radio size={13} />
                <span>{liveStatus.enabled ? '关闭联动' : 'Apple Music 联动'}</span>
              </button>

              {(liveStatus.hasSession || !track.isMock) && (
                <button
                  type="button"
                  className="am-popover-pill"
                  onClick={() => {
                    onUserActivity();
                    onRefetchLiveLyrics();
                  }}
                >
                  <RefreshCw size={13} />
                  <span>重新搜词</span>
                </button>
              )}
            </div>
          </div>
        ) : null;

      /* =====================================================================
         DUAL-PANE WIDESCREEN PLAYER UI (1:1 iPadOS 26 Now Playing Layout)
         ===================================================================== */
      if (stageMode === 'dual') {
        const cleanAlbum = (track.album || '').trim();
        const hasAlbumTarget =
          Boolean(cleanAlbum) &&
          cleanAlbum !== 'SMTC Live Sync' &&
          cleanAlbum !== '等待媒体会话';
        const matchedSourceShort = liveStatus.matchedLyricSource
          ? LYRIC_SOURCE_OPTIONS.find((o) => o.id === liveStatus.matchedLyricSource)?.shortLabel || ''
          : '';
        const activeSourceShort =
          liveStatus.lyricSourcePref === 'auto' && matchedSourceShort
            ? `自动 · ${matchedSourceShort}`
            : LYRIC_SOURCE_OPTIONS.find((o) => o.id === liveStatus.lyricSourcePref)?.shortLabel || '自动';
        const effectiveSelectedSource =
          liveStatus.lyricSourcePref === 'auto' && liveStatus.matchedLyricSource
            ? liveStatus.matchedLyricSource
            : liveStatus.lyricSourcePref;
        const scriptActionLabel =
          chineseScriptMode === 'traditional'
            ? '切换为简体'
            : chineseScriptMode === 'simplified'
              ? '恢复原样字体'
              : '切换为繁体';
        const outputLabel =
          liveStatus.enabled && liveStatus.isAppleMusic
            ? 'Apple Music 无损'
            : '扬声器';
        const lyricBadgeText =
          liveStatus.lyricSource ||
          (liveStatus.lyricStatus === 'loading'
            ? '正在匹配歌词…'
            : liveStatus.lyricStatus === 'instrumental'
              ? '纯音乐'
              : '');

        return (
          <div
            className="dual-overlay"
            onClick={() => {
              setMenuOpen(false);
              setJumpPopoverOpen(false);
              setSourceSubmenuOpen(false);
            }}
          >
            {playbackHint && <div className="stage-hint-toast">{playbackHint}</div>}
            <div
              className="dual-grabber-zone"
              onPointerDown={(e) => handleSheetPointerDown(e, true)}
              onPointerMove={handleSheetPointerMove}
              onPointerUp={handleSheetPointerUp}
              onPointerCancel={handleSheetPointerCancel}
              title="下滑或点击收起返回主页"
            >
              <div className="dual-top-grabber" />
            </div>

            {/* Top-Right Floating Circular Translation Button (1:1 iPad Screenshot 2 & 3) */}
            <button
              type="button"
              className={`dual-top-translate-btn ${showTranslation ? 'active' : ''}`}
              onClick={(e) => {
                e.stopPropagation();
                onUserActivity();
                onToggleTranslation();
              }}
              title={showTranslation ? '隐藏双语翻译' : '显示双语翻译'}
              aria-label="切换歌词翻译"
            >
              <Languages size={18} strokeWidth={2} />
            </button>

            {/* Left Column: Hero Album Art + Frameless Apple Transport (pull down anywhere to dismiss!) */}
            <aside
              className="dual-left-column"
              onClick={(e) => {
                e.stopPropagation();
                setMenuOpen(false);
                setJumpPopoverOpen(false);
                setSourceSubmenuOpen(false);
              }}
              onPointerDown={(e) => {
                e.stopPropagation();
                handleSheetPointerDown(e, false);
              }}
              onPointerMove={handleSheetPointerMove}
              onPointerUp={handleSheetPointerUp}
              onPointerCancel={handleSheetPointerCancel}
            >
              <div className="dual-left-inner">
                <div className="dual-artwork-stage">
                  <img
                    className={`dual-artwork-img ${isPlaying ? 'playing' : 'paused'}`}
                    src={track.coverDataUrl}
                    alt={track.title}
                    draggable={false}
                  />
                </div>

                <div className="dual-meta-row">
                  {/* Clickable Title & Artist -> Floating Glass Jump Popover (前往艺人 / 前往专辑) */}
                  <div className="dual-meta-anchor">
                    <button
                      type="button"
                      className="dual-meta-trigger"
                      onClick={(e) => {
                        e.stopPropagation();
                        onUserActivity();
                        setMenuOpen(false);
                        setJumpPopoverOpen((v) => !v);
                      }}
                      title="点击前往艺人主页或专辑页面"
                    >
                      <div className="dual-track-title" title={track.title}>
                        {track.title}
                      </div>
                      <div className="dual-track-artist" title={track.artist}>
                        {track.artist}
                      </div>
                    </button>

                    {jumpPopoverOpen && (
                      <div
                        className="dual-jump-popover"
                        onClick={(e) => e.stopPropagation()}
                        onPointerDown={(e) => e.stopPropagation()}
                      >
                        <button
                          type="button"
                          className="dual-jump-item"
                          onClick={() => {
                            setJumpPopoverOpen(false);
                            onGoToArtist?.();
                          }}
                        >
                          <Mic2 size={18} strokeWidth={1.85} className="dual-jump-icon" />
                          <div className="dual-jump-copy">
                            <span className="dual-jump-label">前往艺人</span>
                            <span className="dual-jump-sub">{track.artist}</span>
                          </div>
                        </button>

                        {hasAlbumTarget && (
                          <>
                            <div className="dual-jump-divider" />
                            <button
                              type="button"
                              className="dual-jump-item"
                              onClick={() => {
                                setJumpPopoverOpen(false);
                                onGoToAlbum?.();
                              }}
                            >
                              <Disc3 size={18} strokeWidth={1.85} className="dual-jump-icon" />
                              <div className="dual-jump-copy">
                                <span className="dual-jump-label">前往专辑</span>
                                <span className="dual-jump-sub">{cleanAlbum}</span>
                              </div>
                            </button>
                          </>
                        )}
                      </div>
                    )}
                  </div>

                  {/* Clean Frameless iPad Star & Ellipsis Buttons */}
                  <div className="dual-meta-actions">
                    <button
                      type="button"
                      className={`dual-clean-icon-btn ${isFavorited ? 'favorited' : ''}`}
                      onClick={(e) => {
                        e.stopPropagation();
                        onUserActivity();
                        onToggleFavorite();
                      }}
                      aria-label={isFavorited ? '取消收藏' : '收藏喜欢'}
                      title={isFavorited ? '已喜欢（点击取消收藏）' : '喜欢 / 收藏'}
                    >
                      <Star
                        size={19}
                        fill={isFavorited ? 'currentColor' : 'none'}
                        strokeWidth={1.9}
                      />
                    </button>

                    <div className="am-popover-anchor">
                      <button
                        type="button"
                        className={`dual-clean-icon-btn ${menuOpen ? 'active' : ''}`}
                        onClick={(e) => {
                          e.stopPropagation();
                          onUserActivity();
                          setJumpPopoverOpen(false);
                          setMenuOpen((v) => !v);
                        }}
                        aria-label="更多选项"
                        title="更多选项"
                      >
                        <MoreHorizontal size={20} strokeWidth={2.1} />
                      </button>

                      {/* 1:1 iPad Screenshot 3 Frosted Glass Ellipsis Menu */}
                      {menuOpen && (
                        <div
                          className="dual-ipad-menu"
                          onClick={(e) => e.stopPropagation()}
                          onPointerDown={(e) => e.stopPropagation()}
                        >
                          {onReturnToPlayer && (
                            <>
                              <button
                                type="button"
                                className="dual-menu-row"
                                onClick={() => {
                                  setMenuOpen(false);
                                  onReturnToPlayer();
                                }}
                              >
                                <ChevronDown size={16} strokeWidth={2} />
                                <span>收起到主界面</span>
                              </button>
                              <div className="dual-menu-divider" />
                            </>
                          )}

                          {hasAlbumTarget && onGoToAlbum && (
                            <button
                              type="button"
                              className="dual-menu-row"
                              onClick={() => {
                                setMenuOpen(false);
                                onGoToAlbum();
                              }}
                            >
                              <Disc3 size={16} strokeWidth={1.9} />
                              <span className="dual-menu-truncate">前往专辑 · {cleanAlbum}</span>
                            </button>
                          )}

                          {onGoToArtist && (
                            <button
                              type="button"
                              className="dual-menu-row"
                              onClick={() => {
                                setMenuOpen(false);
                                onGoToArtist();
                              }}
                            >
                              <Mic2 size={16} strokeWidth={1.9} />
                              <span className="dual-menu-truncate">前往艺人 · {track.artist}</span>
                            </button>
                          )}

                          <div className="dual-menu-divider" />

                          <button
                            type="button"
                            className="dual-menu-row"
                            onClick={() => {
                              onUserActivity();
                              onToggleTranslation();
                              setMenuOpen(false);
                            }}
                          >
                            <Languages size={16} strokeWidth={1.9} />
                            <span>{showTranslation ? '隐藏歌词翻译' : '显示歌词翻译'}</span>
                          </button>

                          <button
                            type="button"
                            className="dual-menu-row"
                            onClick={() => {
                              onUserActivity();
                              onRefetchLiveLyrics();
                              setMenuOpen(false);
                            }}
                          >
                            <RefreshCw size={15} strokeWidth={1.9} />
                            <span>重新强制匹配歌词</span>
                          </button>

                          {onChangeLyricSourcePref && (
                            <>
                              <button
                                type="button"
                                className="dual-menu-row"
                                onClick={() => setSourceSubmenuOpen((v) => !v)}
                              >
                                <MessageSquareQuote size={16} strokeWidth={1.9} />
                                <span>本曲词源（{activeSourceShort}）</span>
                                <ChevronRight
                                  size={14}
                                  className={`dual-menu-chevron ${sourceSubmenuOpen ? 'open' : ''}`}
                                />
                              </button>
                              {sourceSubmenuOpen && (
                                <div className="dual-menu-sources">
                                  {LYRIC_SOURCE_OPTIONS.map((opt) => (
                                    <button
                                      key={opt.id}
                                      type="button"
                                      className={`dual-menu-src-chip ${
                                        effectiveSelectedSource === opt.id ? 'active' : ''
                                      }`}
                                      onClick={() => {
                                        onUserActivity();
                                        onChangeLyricSourcePref(opt.id);
                                      }}
                                    >
                                      {opt.shortLabel}
                                    </button>
                                  ))}
                                </div>
                              )}
                            </>
                          )}

                          <div className="dual-menu-divider" />

                          {onCycleChineseScript && (
                            <button
                              type="button"
                              className="dual-menu-row"
                              onClick={() => {
                                onUserActivity();
                                onCycleChineseScript();
                                setMenuOpen(false);
                              }}
                              title={scriptModeTooltip(chineseScriptMode)}
                            >
                              <Type size={16} strokeWidth={1.9} />
                              <span>{scriptActionLabel}</span>
                            </button>
                          )}

                          <button
                            type="button"
                            className="dual-menu-row"
                            onClick={() => {
                              setMenuOpen(false);
                              if (onOpenTuning) onOpenTuning();
                              else if (onToggleLabDrawer) onToggleLabDrawer();
                            }}
                          >
                            <Sparkles size={16} strokeWidth={1.9} />
                            <span>手动长音特效 / 调参…</span>
                          </button>

                          {onToggleLocalLibrary && (
                            <button
                              type="button"
                              className="dual-menu-row"
                              onClick={() => {
                                onUserActivity();
                                onToggleLocalLibrary();
                                setMenuOpen(false);
                              }}
                            >
                              {isInLocalLibrary ? (
                                <MinusCircle size={16} strokeWidth={1.9} />
                              ) : (
                                <PlusCircle size={16} strokeWidth={1.9} />
                              )}
                              <span>{isInLocalLibrary ? '从资料库移除' : '添加到资料库'}</span>
                            </button>
                          )}

                          <div className="dual-menu-divider" />

                          <div className="dual-menu-offset-row">
                            <span className="dual-menu-offset-label">时轴微调</span>
                            <div className="am-offset-stepper">
                              <button
                                type="button"
                                className="am-step-btn"
                                onClick={() => stepOffset(-0.1)}
                                title="歌词延后 0.1s"
                              >
                                <Minus size={12} />
                              </button>
                              <button
                                type="button"
                                className="am-step-val"
                                onClick={() => onChangeLyricOffset(0)}
                                title="点击归零"
                              >
                                {liveStatus.lyricOffsetSec >= 0 ? '+' : ''}
                                {liveStatus.lyricOffsetSec.toFixed(2)}s
                              </button>
                              <button
                                type="button"
                                className="am-step-btn"
                                onClick={() => stepOffset(0.1)}
                                title="歌词提前 0.1s"
                              >
                                <Plus size={12} />
                              </button>
                            </div>
                          </div>
                        </div>
                      )}
                    </div>
                  </div>
                </div>

                <div className="dual-scrub-wrap">{renderScrubBar(true)}</div>

                <div className="dual-transport-row">
                  <button
                    type="button"
                    className={`dual-sub-btn ${shuffleEnabled ? 'active' : ''}`}
                    onClick={() => {
                      onUserActivity();
                      onToggleShuffle();
                    }}
                    aria-label="随机播放"
                    title={shuffleEnabled ? '随机播放：已开启' : '随机播放：已关闭'}
                  >
                    <Shuffle size={18} strokeWidth={2} />
                  </button>

                  <button
                    type="button"
                    className="am-transport-btn"
                    onClick={() => {
                      onUserActivity();
                      onPrevTrack();
                    }}
                    aria-label="上一首"
                  >
                    <SkipBack size={28} fill="currentColor" strokeWidth={1.6} />
                  </button>

                  <button
                    type="button"
                    className="am-transport-btn dual-play-btn"
                    onClick={() => {
                      onUserActivity();
                      onTogglePlay();
                    }}
                    aria-label="播放/暂停"
                  >
                    {isPlaying ? (
                      <Pause size={38} fill="currentColor" strokeWidth={1.6} />
                    ) : (
                      <Play
                        size={38}
                        fill="currentColor"
                        strokeWidth={1.6}
                        style={{ marginLeft: 3 }}
                      />
                    )}
                  </button>

                  <button
                    type="button"
                    className="am-transport-btn"
                    onClick={() => {
                      onUserActivity();
                      onNextTrack();
                    }}
                    aria-label="下一首"
                  >
                    <SkipForward size={28} fill="currentColor" strokeWidth={1.6} />
                  </button>

                  <button
                    type="button"
                    className={`dual-sub-btn ${repeatMode !== 'off' ? 'active' : ''}`}
                    onClick={() => {
                      onUserActivity();
                      onCycleRepeat();
                    }}
                    aria-label="循环模式"
                    title={repeatTitle}
                  >
                    {repeatMode === 'one' ? (
                      <Repeat1 size={18} strokeWidth={2} />
                    ) : (
                      <Repeat size={18} strokeWidth={2} />
                    )}
                  </button>
                </div>

                {renderVolumeRow()}

                {/* Subtle Audio Output Route Line (1:1 iPad Screenshot 2 & 3) */}
                <div className="dual-output-line">
                  <Radio size={15} strokeWidth={1.8} />
                  <span>{outputLabel}</span>
                </div>
              </div>
            </aside>

            {/* Bottom-Right Minimal iPad Utility Bar: Lyric Source Pill + Lyrics Bubble + Queue */}
            <div
              className={`dual-bottom-bar ${controlsDimmed && isPlaying && !dragging && !menuOpen && !jumpPopoverOpen ? 'dimmed' : ''}`}
              onClick={(e) => e.stopPropagation()}
              onPointerDown={(e) => e.stopPropagation()}
              onPointerEnter={onUserActivity}
            >
              <div className="dual-bottom-left" />
              <div className="dual-bottom-center" />
              <div className="dual-bottom-right dual-ipad-bottom-right">
                {lyricBadgeText && (
                  <button
                    type="button"
                    className="dual-source-pill-tag"
                    onClick={() => {
                      onUserActivity();
                      setMenuOpen(true);
                      setSourceSubmenuOpen(true);
                    }}
                    title="点击切换当前曲目歌词源"
                  >
                    {lyricBadgeText}
                  </button>
                )}

                <button
                  type="button"
                  className="dual-ipad-round-btn active"
                  onClick={() => {
                    onUserActivity();
                    onSwitchStageMode('phone');
                  }}
                  title="切换沉浸竖屏歌词视图"
                  aria-label="切换歌词视图"
                >
                  <MessageSquareQuote size={18} strokeWidth={2} />
                </button>

                <button
                  type="button"
                  className={`dual-ipad-round-btn ${queueOpen ? 'active' : ''}`}
                  onClick={() => {
                    onUserActivity();
                    onToggleQueue();
                  }}
                  title={queueCount > 0 ? `待播列表 (${queueCount} 首)` : '待播列表'}
                  aria-label="待播列表"
                >
                  <ListMusic size={19} strokeWidth={2} />
                </button>
              </div>
            </div>
          </div>
        );
      }

      /* =====================================================================
         PORTRAIT / MOBILE / LAB STAGE UI (Refined AM++ / iOS 26 Circular Polish)
         ===================================================================== */
      return (
        <div className="am-overlay" onClick={() => setMenuOpen(false)}>
          {playbackHint && <div className="stage-hint-toast">{playbackHint}</div>}
          {/* Top Apple Music Lyrics Header (drag down to dismiss sheet!) */}
          <div
            className="am-sheet-drag-header"
            onPointerDown={(e) => handleSheetPointerDown(e, false)}
            onPointerMove={handleSheetPointerMove}
            onPointerUp={handleSheetPointerUp}
            onPointerCancel={handleSheetPointerCancel}
          >
            <div
              className="am-grabber-hit"
              onPointerDown={(e) => handleSheetPointerDown(e, true)}
              onPointerMove={handleSheetPointerMove}
              onPointerUp={handleSheetPointerUp}
              onPointerCancel={handleSheetPointerCancel}
              title="下滑或点击收起返回主页"
            >
              <div className="am-top-grabber" />
            </div>
            <div className="am-header">
              <div
                className="am-header-left"
                onClick={(e) => {
                  e.stopPropagation();
                  onUserActivity();
                  lastWholeSecRef.current = -1;
                  setCoverViewOpen(true);
                }}
                title="点击切换封面视图"
              >
                <img className="am-cover-thumb" src={track.coverDataUrl} alt={track.title} />
                <div className="am-meta">
                  <div className="am-title">{track.title}</div>
                  <div className="am-artist">{track.artist}</div>
                </div>
              </div>

              <div className="am-header-actions">
                <button
                  type="button"
                  className={`am-circle-btn sm ${isFavorited ? 'favorited' : ''}`}
                  onClick={(e) => {
                    e.stopPropagation();
                    onUserActivity();
                    onToggleFavorite();
                  }}
                  aria-label={isFavorited ? '取消收藏' : '收藏喜欢'}
                  title={isFavorited ? '已喜欢' : '喜欢 / 收藏'}
                >
                  <Star size={15} fill={isFavorited ? 'currentColor' : 'none'} strokeWidth={2} />
                </button>
                <div className="am-popover-anchor">
                  <button
                    type="button"
                    className={`am-circle-btn sm ${menuOpen ? 'active' : ''}`}
                    onClick={(e) => {
                      e.stopPropagation();
                      onUserActivity();
                      setMenuOpen((v) => !v);
                    }}
                    aria-label="词源与时轴菜单"
                    title="词源与时轴菜单"
                  >
                    <MoreHorizontal size={16} strokeWidth={2.2} />
                  </button>
                  {renderLyricPopover()}
                </div>
              </div>
            </div>
          </div>

          {/* Optional Now Playing Cover View */}
          {coverViewOpen && (
            <div
              className="am-cover-view"
              onClick={(e) => {
                e.stopPropagation();
                onUserActivity();
              }}
              onPointerDown={(e) => handleSheetPointerDown(e, false)}
              onPointerMove={handleSheetPointerMove}
              onPointerUp={handleSheetPointerUp}
              onPointerCancel={handleSheetPointerCancel}
            >
              <div
                className="am-top-grabber"
                onClick={() => {
                  lastWholeSecRef.current = -1;
                  setCoverViewOpen(false);
                }}
              />

              <div
                className="am-cover-large-wrap"
                onClick={() => {
                  lastWholeSecRef.current = -1;
                  setCoverViewOpen(false);
                }}
              >
                <img
                  className={`am-cover-large ${isPlaying ? '' : 'paused'}`}
                  src={track.coverDataUrl}
                  alt={track.title}
                />
              </div>

              <div>
                <div
                  style={{
                    display: 'flex',
                    justifyContent: 'space-between',
                    alignItems: 'center',
                    marginBottom: 14,
                  }}
                >
                  <div className="am-meta">
                    <div className="am-title" style={{ fontSize: 20 }}>
                      {track.title}
                    </div>
                    <div className="am-artist" style={{ fontSize: 16 }}>
                      {track.artist}
                    </div>
                  </div>
                  <div className="am-header-actions">
                    <button
                      type="button"
                      className={`am-circle-btn ${isFavorited ? 'favorited' : ''}`}
                      onClick={onToggleFavorite}
                      aria-label={isFavorited ? '取消收藏' : '收藏喜欢'}
                    >
                      <Star size={16} fill={isFavorited ? 'currentColor' : 'none'} />
                    </button>
                  </div>
                </div>

                {renderScrubBar(true)}

                <div
                  className="am-transport-row"
                  style={{ marginTop: 18, justifyContent: 'center', gap: 38 }}
                >
                  <button
                    type="button"
                    className="am-transport-btn"
                    onClick={onPrevTrack}
                    aria-label="上一首"
                  >
                    <SkipBack size={30} fill="currentColor" strokeWidth={1.6} />
                  </button>
                  <button
                    type="button"
                    className="am-transport-btn"
                    onClick={onTogglePlay}
                    aria-label="播放/暂停"
                  >
                    {isPlaying ? (
                      <Pause size={38} fill="currentColor" strokeWidth={1.6} />
                    ) : (
                      <Play
                        size={38}
                        fill="currentColor"
                        strokeWidth={1.6}
                        style={{ marginLeft: 3 }}
                      />
                    )}
                  </button>
                  <button
                    type="button"
                    className="am-transport-btn"
                    onClick={onNextTrack}
                    aria-label="下一首"
                  >
                    <SkipForward size={30} fill="currentColor" strokeWidth={1.6} />
                  </button>
                </div>

                <div style={{ marginTop: 14 }}>{renderVolumeRow()}</div>

                <div style={{ display: 'flex', justifyContent: 'space-around', marginTop: 16 }}>
                  <button
                    type="button"
                    className="am-aux-btn active"
                    onClick={() => {
                      lastWholeSecRef.current = -1;
                      setCoverViewOpen(false);
                    }}
                    title="返回实时歌词"
                  >
                    <MessageSquareQuote size={20} />
                  </button>
                  <button
                    type="button"
                    className={`am-aux-btn ${showTranslation ? 'active' : ''}`}
                    onClick={onToggleTranslation}
                    title={showTranslation ? '隐藏翻译' : '显示翻译'}
                  >
                    <Languages size={19} />
                  </button>
                  <button
                    type="button"
                    className={`am-aux-btn ${queueOpen ? 'active' : ''}`}
                    onClick={onToggleQueue}
                    title="待播列表"
                  >
                    <ListMusic size={19} />
                  </button>
                </div>
              </div>
            </div>
          )}

          {/* Bottom Floating Liquid Glass Transport Dock */}
          {!coverViewOpen && (
            <div
              className={`am-bottom-dock ${controlsDimmed && isPlaying && !dragging && !menuOpen ? 'dimmed' : ''}`}
              onClick={(e) => e.stopPropagation()}
              onPointerEnter={onUserActivity}
            >
              {renderScrubBar(true)}

              <div className="am-transport-row">
                <div style={{ display: 'flex', alignItems: 'center', gap: 4 }}>
                  <button
                    type="button"
                    className="am-aux-btn active"
                    onClick={() => {
                      onUserActivity();
                      lastWholeSecRef.current = -1;
                      setCoverViewOpen(true);
                    }}
                    title="切换封面视图"
                  >
                    <MessageSquareQuote size={17} />
                  </button>
                  <button
                    type="button"
                    className={`am-aux-btn ${showTranslation ? 'active' : ''}`}
                    onClick={() => {
                      onUserActivity();
                      onToggleTranslation();
                    }}
                    title={showTranslation ? '隐藏翻译' : '显示翻译'}
                  >
                    <Languages size={17} />
                  </button>
                  {onCycleChineseScript && (
                    <button
                      type="button"
                      className={`am-aux-btn ${chineseScriptMode !== 'original' ? 'active' : ''}`}
                      onClick={() => {
                        onUserActivity();
                        onCycleChineseScript();
                      }}
                      title={scriptModeTooltip(chineseScriptMode)}
                      style={{ fontSize: 13, fontWeight: 700 }}
                    >
                      {scriptModeShortLabel(chineseScriptMode)}
                    </button>
                  )}
                </div>

                <div className="am-transport-center">
                  <button
                    type="button"
                    className="am-transport-btn"
                    onClick={() => {
                      onUserActivity();
                      onPrevTrack();
                    }}
                    aria-label="上一首"
                  >
                    <SkipBack size={22} fill="currentColor" strokeWidth={1.6} />
                  </button>

                  <button
                    type="button"
                    className="am-transport-btn"
                    onClick={() => {
                      onUserActivity();
                      onTogglePlay();
                    }}
                    aria-label="播放/暂停"
                  >
                    {isPlaying ? (
                      <Pause size={27} fill="currentColor" strokeWidth={1.6} />
                    ) : (
                      <Play
                        size={27}
                        fill="currentColor"
                        strokeWidth={1.6}
                        style={{ marginLeft: 2 }}
                      />
                    )}
                  </button>

                  <button
                    type="button"
                    className="am-transport-btn"
                    onClick={() => {
                      onUserActivity();
                      onNextTrack();
                    }}
                    aria-label="下一首"
                  >
                    <SkipForward size={22} fill="currentColor" strokeWidth={1.6} />
                  </button>
                </div>

                <div style={{ display: 'flex', alignItems: 'center', gap: 4 }}>
                  {stageMode === 'phone' && (
                    <button
                      type="button"
                      className="am-aux-btn"
                      onClick={() => {
                        onUserActivity();
                        onSwitchStageMode('dual');
                      }}
                      title="切换桌面双栏模式"
                    >
                      <Maximize2 size={16} />
                    </button>
                  )}
                  <button
                    type="button"
                    className={`am-aux-btn ${queueOpen ? 'active' : ''}`}
                    onClick={() => {
                      onUserActivity();
                      onToggleQueue();
                    }}
                    title="待播列表"
                  >
                    <ListMusic size={17} />
                  </button>
                  <button
                    type="button"
                    className={`am-aux-btn ${muted || effectiveVol <= 0.001 ? 'active' : ''}`}
                    onClick={() => {
                      onUserActivity();
                      if (track.isMock && !synthEnabled) onToggleSynth();
                      else onToggleMute();
                    }}
                    title={muted ? '取消静音' : `静音（当前音量 ${Math.round(effectiveVol * 100)}%）`}
                  >
                    {muted || effectiveVol <= 0.001 ? <VolumeX size={17} /> : <Volume2 size={17} />}
                  </button>
                </div>
              </div>
            </div>
          )}
        </div>
      );
    }
  )
);

GlassControls.displayName = 'GlassControls';
