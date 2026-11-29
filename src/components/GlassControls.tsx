import React, { forwardRef, useImperativeHandle, useRef, useState } from 'react';
import {
  Languages,
  Maximize2,
  MessageSquareQuote,
  Minus,
  MoreHorizontal,
  Pause,
  Play,
  Plus,
  Radio,
  RefreshCw,
  Repeat,
  Shuffle,
  SkipBack,
  SkipForward,
  SlidersHorizontal,
  Smartphone,
  Star,
  Volume1,
  Volume2,
  VolumeX,
} from 'lucide-react';
import type { LiveSyncStatus } from '../core/liveSync';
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
  stageMode: StageMode;
  showTranslation: boolean;
  liveStatus: LiveSyncStatus;
  onTogglePlay: () => void;
  onSeek: (sec: number) => void;
  onPrevTrack: () => void;
  onNextTrack: () => void;
  onToggleSynth: () => void;
  onToggleTranslation: () => void;
  onToggleLiveSync: () => void;
  onChangeLyricOffset: (offsetSec: number) => void;
  onRefetchLiveLyrics: () => void;
  onSwitchStageMode: (mode: StageMode) => void;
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
        stageMode,
        showTranslation,
        liveStatus,
        onTogglePlay,
        onSeek,
        onPrevTrack,
        onNextTrack,
        onToggleSynth,
        onToggleTranslation,
        onToggleLiveSync,
        onChangeLyricOffset,
        onRefetchLiveLyrics,
        onSwitchStageMode,
        onUserActivity,
      },
      ref
    ) => {
      const [favorited, setFavorited] = useState(false);
      const [coverViewOpen, setCoverViewOpen] = useState(false);
      const [menuOpen, setMenuOpen] = useState(false);
      const [shuffleOn, setShuffleOn] = useState(false);
      const [repeatOn, setRepeatOn] = useState(false);
      const [dragging, setDragging] = useState(false);

      const scrubRef = useRef<HTMLDivElement | null>(null);
      const fillRef = useRef<HTMLDivElement | null>(null);
      const elapsedRef = useRef<HTMLSpanElement | null>(null);
      const remainingRef = useRef<HTMLSpanElement | null>(null);

      const lastWholeSecRef = useRef<number>(-1);
      const lastDurationRef = useRef<number>(duration);
      lastDurationRef.current = Math.max(0.1, duration);

      useImperativeHandle(
        ref,
        () => ({
          syncClockDOM(nowSec: number, dur: number) {
            const safeDur = Math.max(0.1, dur);
            const ratio = Math.max(0, Math.min(1, nowSec / safeDur));
            if (fillRef.current) {
              fillRef.current.style.transform = `scaleX(${ratio.toFixed(5)})`;
            }

            const whole = Math.floor(nowSec);
            if (whole !== lastWholeSecRef.current) {
              lastWholeSecRef.current = whole;
              if (elapsedRef.current) {
                elapsedRef.current.textContent = formatTime(nowSec);
              }
              if (remainingRef.current) {
                remainingRef.current.textContent = `-${formatTime(Math.max(0, safeDur - nowSec))}`;
              }
            }
          },
        }),
        []
      );

      const seekFromClientX = (clientX: number) => {
        const rect = scrubRef.current?.getBoundingClientRect();
        if (!rect || rect.width <= 0) return;
        const ratio = Math.max(0, Math.min(1, (clientX - rect.left) / rect.width));
        lastWholeSecRef.current = -1;
        onSeek(ratio * lastDurationRef.current);
      };

      const handleScrubPointerDown = (e: React.PointerEvent<HTMLDivElement>) => {
        e.stopPropagation();
        onUserActivity();
        setDragging(true);
        e.currentTarget.setPointerCapture(e.pointerId);
        seekFromClientX(e.clientX);
      };

      const handleScrubPointerMove = (e: React.PointerEvent<HTMLDivElement>) => {
        if (!dragging) return;
        e.stopPropagation();
        seekFromClientX(e.clientX);
      };

      const handleScrubPointerUp = (e: React.PointerEvent<HTMLDivElement>) => {
        if (!dragging) return;
        e.stopPropagation();
        setDragging(false);
        e.currentTarget.releasePointerCapture(e.pointerId);
      };

      const stepOffset = (delta: number) => {
        onUserActivity();
        const next = Math.max(-2.0, Math.min(2.0, Math.round((liveStatus.lyricOffsetSec + delta) * 20) / 20));
        onChangeLyricOffset(next);
      };

      const renderScrubBar = (showLosslessBadge: boolean) => (
        <div
          className={`am-scrub-zone ${dragging ? 'dragging' : ''}`}
          ref={scrubRef}
          onPointerDown={handleScrubPointerDown}
          onPointerMove={handleScrubPointerMove}
          onPointerUp={handleScrubPointerUp}
        >
          <div className="am-scrub-track">
            <div ref={fillRef} className="am-scrub-fill" />
          </div>
          <div className="am-time-row">
            <span ref={elapsedRef}>0:00</span>
            {showLosslessBadge && (
              <span className="am-lossless-badge" title={liveStatus.enabled ? 'Apple Music 无损联动' : '高解析音频原型'}>
                <LosslessIcon />
                <span>{liveStatus.enabled && liveStatus.isAppleMusic ? '无损' : '无损'}</span>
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
                {liveStatus.enabled
                  ? liveStatus.lyricSource || (liveStatus.lyricStatus === 'loading' ? '匹配中…' : '等待曲目')
                  : track.isMock
                    ? '内置边界原型'
                    : '本地导入歌词'}
              </span>
            </div>

            <div className="am-popover-row">
              <span className="am-popover-label">时轴偏移</span>
              <div className="am-offset-stepper">
                <button
                  type="button"
                  className="am-step-btn"
                  onClick={() => stepOffset(-0.1)}
                  title="歌词提前 0.1s"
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
                  title="歌词延后 0.1s"
                >
                  <Plus size={12} />
                </button>
              </div>
            </div>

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

              {liveStatus.enabled && liveStatus.hasSession && (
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
         DUAL-PANE WIDESCREEN PLAYER UI (Inspired by iPadOS 26 / AM++ Dual-Pane)
         ===================================================================== */
      if (stageMode === 'dual') {
        return (
          <div className="dual-overlay" onClick={() => setMenuOpen(false)}>
            <div className="dual-top-grabber" />

            {/* Left Column: Hero Album Art + Frameless Apple Transport */}
            <aside
              className="dual-left-column"
              onClick={(e) => e.stopPropagation()}
              onPointerDown={(e) => e.stopPropagation()}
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
                  <div className="dual-meta-text">
                    <div className="dual-track-title" title={track.title}>
                      {track.title}
                    </div>
                    <div className="dual-track-artist" title={track.artist}>
                      {track.artist}
                    </div>
                  </div>

                  <div className="dual-meta-actions">
                    <button
                      type="button"
                      className={`am-circle-btn ${favorited ? 'favorited' : ''}`}
                      onClick={(e) => {
                        e.stopPropagation();
                        onUserActivity();
                        setFavorited((v) => !v);
                      }}
                      aria-label="收藏"
                      title="收藏"
                    >
                      <Star
                        size={16}
                        fill={favorited ? 'currentColor' : 'none'}
                        strokeWidth={2}
                      />
                    </button>

                    <div className="am-popover-anchor">
                      <button
                        type="button"
                        className={`am-circle-btn ${menuOpen ? 'active' : ''}`}
                        onClick={(e) => {
                          e.stopPropagation();
                          onUserActivity();
                          setMenuOpen((v) => !v);
                        }}
                        aria-label="更多歌词选项"
                        title="词源与时轴微调"
                      >
                        <MoreHorizontal size={17} strokeWidth={2.2} />
                      </button>
                      {renderLyricPopover()}
                    </div>
                  </div>
                </div>

                <div className="dual-scrub-wrap">{renderScrubBar(true)}</div>

                <div className="dual-transport-row">
                  <button
                    type="button"
                    className={`dual-sub-btn ${shuffleOn ? 'active' : ''}`}
                    onClick={() => {
                      onUserActivity();
                      setShuffleOn((v) => !v);
                    }}
                    aria-label="随机播放"
                    title="随机播放"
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
                    className={`dual-sub-btn ${repeatOn ? 'active' : ''}`}
                    onClick={() => {
                      onUserActivity();
                      setRepeatOn((v) => !v);
                    }}
                    aria-label="循环播放"
                    title="循环播放"
                  >
                    <Repeat size={18} strokeWidth={2} />
                  </button>
                </div>

                <div className="dual-volume-row">
                  <button
                    type="button"
                    className="dual-vol-icon"
                    onClick={() => {
                      onUserActivity();
                      onToggleSynth();
                    }}
                    title={synthEnabled ? '静音合成伴奏' : '开启合成伴奏'}
                  >
                    {synthEnabled ? <Volume1 size={15} /> : <VolumeX size={15} />}
                  </button>
                  <div
                    className="dual-vol-track"
                    onClick={() => {
                      onUserActivity();
                      onToggleSynth();
                    }}
                    title={track.isMock ? '点击切换预览伴奏静音' : '系统音频由 Apple Music 控制'}
                  >
                    <div className={`dual-vol-fill ${synthEnabled ? '' : 'muted'}`} />
                  </div>
                  <Volume2 size={15} className="dual-vol-icon static" />
                </div>
              </div>
            </aside>

            {/* Bottom Corner Utility Strip (iPadOS 26 / AM++ Floating Utility Icons) */}
            <div
              className={`dual-bottom-bar ${controlsDimmed && isPlaying && !dragging && !menuOpen ? 'dimmed' : ''}`}
              onClick={(e) => e.stopPropagation()}
              onPointerDown={(e) => e.stopPropagation()}
              onPointerEnter={onUserActivity}
            >
              <div className="dual-bottom-left">
                <button
                  type="button"
                  className={`dual-corner-pill ${liveStatus.enabled ? 'live' : ''}`}
                  onClick={() => {
                    onUserActivity();
                    onToggleLiveSync();
                  }}
                  title="切换 Windows Apple Music SMTC 实时联动"
                >
                  <span
                    className={`live-dot ${
                      liveStatus.enabled
                        ? liveStatus.bridgeOnline && liveStatus.hasSession
                          ? 'online'
                          : 'waiting'
                        : ''
                    }`}
                  />
                  <span>
                    {liveStatus.enabled
                      ? liveStatus.hasSession
                        ? liveStatus.lyricSource || liveStatus.appLabel
                        : '等待 Apple Music 播放'
                      : 'Apple Music 联动'}
                  </span>
                </button>
              </div>

              <div className="dual-bottom-center">
                <button
                  type="button"
                  className={`dual-trans-pill ${showTranslation ? 'active' : ''}`}
                  onClick={() => {
                    onUserActivity();
                    onToggleTranslation();
                  }}
                  title={showTranslation ? '隐藏翻译' : '显示翻译'}
                  aria-label="切换歌词翻译"
                >
                  <Languages size={18} strokeWidth={2} />
                </button>
              </div>

              <div className="dual-bottom-right">
                <button
                  type="button"
                  className="dual-corner-icon"
                  onClick={() => {
                    onUserActivity();
                    onSwitchStageMode('phone');
                  }}
                  title="切换竖屏沉浸视图"
                  aria-label="切换竖屏视图"
                >
                  <Smartphone size={18} strokeWidth={1.9} />
                </button>
                <button
                  type="button"
                  className="dual-corner-icon active"
                  onClick={() => {
                    onUserActivity();
                    onSwitchStageMode('lab');
                  }}
                  title="返回调参实验室 (快捷键 F)"
                  aria-label="返回调参实验室"
                >
                  <SlidersHorizontal size={18} strokeWidth={1.9} />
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
          {/* Top Apple Music Lyrics Header */}
          <div>
            <div className="am-top-grabber" />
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
                  className={`am-circle-btn sm ${favorited ? 'favorited' : ''}`}
                  onClick={(e) => {
                    e.stopPropagation();
                    onUserActivity();
                    setFavorited((v) => !v);
                  }}
                  aria-label="收藏"
                >
                  <Star size={15} fill={favorited ? 'currentColor' : 'none'} strokeWidth={2} />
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
                      className={`am-circle-btn ${favorited ? 'favorited' : ''}`}
                      onClick={() => setFavorited((v) => !v)}
                    >
                      <Star size={16} fill={favorited ? 'currentColor' : 'none'} />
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

                <div style={{ display: 'flex', justifyContent: 'space-around', marginTop: 22 }}>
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
                    className={`am-aux-btn ${synthEnabled ? 'active' : ''}`}
                    onClick={onToggleSynth}
                    title={synthEnabled ? '静音合成伴奏' : '开启合成伴奏'}
                  >
                    {synthEnabled ? <Volume2 size={20} /> : <VolumeX size={20} />}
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
                    className={`am-aux-btn ${synthEnabled ? '' : 'active'}`}
                    onClick={() => {
                      onUserActivity();
                      onToggleSynth();
                    }}
                    title={
                      track.isMock
                        ? synthEnabled
                          ? '静音合成伴奏'
                          : '开启合成伴奏'
                        : '音频输出'
                    }
                  >
                    {synthEnabled ? <Volume2 size={17} /> : <VolumeX size={17} />}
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
