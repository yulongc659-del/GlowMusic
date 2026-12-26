import React, { forwardRef, useEffect, useImperativeHandle, useRef, useState } from 'react';
import {
  ListMusic,
  MessageSquareQuote,
  Music2,
  Pause,
  Play,
  Repeat,
  Repeat1,
  Shuffle,
  SkipBack,
  SkipForward,
  SlidersHorizontal,
  Star,
  Volume1,
  Volume2,
  VolumeX,
} from 'lucide-react';
import type { LiveSyncStatus, RepeatMode } from '../core/liveSync';
import type { LyricTrack } from '../core/lyrics/types';

export interface MiniPlayerPillHandle {
  syncProgressDOM: (nowSec: number, duration: number) => void;
  getRect: () => DOMRect | null;
}

interface MiniPlayerPillProps {
  track: LyricTrack;
  isPlaying: boolean;
  liveStatus: LiveSyncStatus;
  streamQualityLabel?: string;
  hiddenForSheet?: boolean;
  volume: number;
  muted: boolean;
  isFavorited: boolean;
  shuffleEnabled: boolean;
  repeatMode: RepeatMode;
  queueCount: number;
  queueOpen: boolean;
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
  onOpenLyrics: () => void;
  onToggleLabDrawer: () => void;
}

export const MiniPlayerPill = React.memo(
  forwardRef<MiniPlayerPillHandle, MiniPlayerPillProps>(
    (
      {
        track,
        isPlaying,
        liveStatus,
        streamQualityLabel,
        hiddenForSheet = false,
        volume,
        muted,
        isFavorited,
        shuffleEnabled,
        repeatMode,
        queueCount,
        queueOpen,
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
        onOpenLyrics,
        onToggleLabDrawer,
      },
      ref
    ) => {
      const glassRef = useRef<HTMLDivElement | null>(null);
      const progressFillRef = useRef<HTMLDivElement | null>(null);
      const progressZoneRef = useRef<HTMLDivElement | null>(null);
      const volPopoverRef = useRef<HTMLDivElement | null>(null);
      const volBarRef = useRef<HTMLDivElement | null>(null);

      const durationRef = useRef<number>(Math.max(1, track.duration || 180));
      const scrubbingRef = useRef<boolean>(false);
      const scrubSecRef = useRef<number>(0);

      const [volPopoverOpen, setVolPopoverOpen] = useState(false);
      const [volDragging, setVolDragging] = useState(false);

      useEffect(() => {
        if (!volPopoverOpen) return;
        const onDocDown = (ev: MouseEvent) => {
          if (volPopoverRef.current && !volPopoverRef.current.contains(ev.target as Node)) {
            setVolPopoverOpen(false);
          }
        };
        window.addEventListener('mousedown', onDocDown);
        return () => window.removeEventListener('mousedown', onDocDown);
      }, [volPopoverOpen]);

      useImperativeHandle(
        ref,
        () => ({
          syncProgressDOM(nowSec: number, duration: number) {
            durationRef.current = Math.max(0.1, duration);
            if (scrubbingRef.current || !progressFillRef.current) return;
            const ratio = Math.max(0, Math.min(1, nowSec / durationRef.current));
            progressFillRef.current.style.transform = `scaleX(${ratio.toFixed(5)})`;
          },
          getRect() {
            return glassRef.current ? glassRef.current.getBoundingClientRect() : null;
          },
        }),
        []
      );

      const updateScrubFromX = (clientX: number) => {
        const rect = progressZoneRef.current?.getBoundingClientRect();
        if (!rect || rect.width <= 0) return null;
        const ratio = Math.max(0, Math.min(1, (clientX - rect.left) / rect.width));
        if (progressFillRef.current) {
          progressFillRef.current.style.transform = `scaleX(${ratio.toFixed(5)})`;
        }
        return ratio * durationRef.current;
      };

      const handleProgressDown = (e: React.PointerEvent<HTMLDivElement>) => {
        e.stopPropagation();
        const sec = updateScrubFromX(e.clientX);
        if (sec === null) return;
        scrubbingRef.current = true;
        scrubSecRef.current = sec;
        try {
          e.currentTarget.setPointerCapture(e.pointerId);
        } catch {}
      };

      const handleProgressMove = (e: React.PointerEvent<HTMLDivElement>) => {
        if (!scrubbingRef.current) return;
        e.stopPropagation();
        const sec = updateScrubFromX(e.clientX);
        if (sec !== null) scrubSecRef.current = sec;
      };

      const handleProgressUp = (e: React.PointerEvent<HTMLDivElement>) => {
        if (!scrubbingRef.current) return;
        e.stopPropagation();
        const sec = updateScrubFromX(e.clientX) ?? scrubSecRef.current;
        scrubbingRef.current = false;
        try {
          e.currentTarget.releasePointerCapture(e.pointerId);
        } catch {}
        onSeek(sec);
      };

      const updateVolFromX = (clientX: number) => {
        const rect = volBarRef.current?.getBoundingClientRect();
        if (!rect || rect.width <= 0) return;
        const ratio = Math.max(0, Math.min(1, (clientX - rect.left) / rect.width));
        onChangeVolume(Math.round(ratio * 100) / 100);
      };

      const effectiveVol = muted ? 0 : Math.max(0, Math.min(1, volume));
      const subtitle = [
        track.artist,
        track.album && track.album !== track.artist ? track.album : '',
      ]
        .filter(Boolean)
        .join(' — ');

      const badgeText = liveStatus.enabled
        ? liveStatus.isAppleMusic
          ? '无损'
          : ''
        : streamQualityLabel || '';

      const repeatTitle =
        repeatMode === 'one'
          ? '单曲循环（点击关闭循环）'
          : repeatMode === 'all'
            ? '列表循环（点击切换单曲循环）'
            : '顺序播放（点击开启列表循环）';

      return (
        <div className={`mini-pill-dock ${hiddenForSheet ? 'sheet-hidden' : ''}`}>
          <div ref={glassRef} className="mini-pill-glass">
            {/* Left Frameless Transport (Matching AM Light Crystal Glass Bar) */}
            <div className="mini-pill-transport">
              <button
                type="button"
                className={`mini-pill-sub-btn ${shuffleEnabled ? 'active' : ''}`}
                onClick={onToggleShuffle}
                aria-label="随机播放"
                title={shuffleEnabled ? '随机播放：已开启' : '随机播放：已关闭'}
              >
                <Shuffle size={13} strokeWidth={2} />
              </button>
              <button
                type="button"
                className="mini-pill-icon-btn"
                onClick={onPrevTrack}
                aria-label="上一首"
                title="上一首"
              >
                <SkipBack size={15} fill="currentColor" strokeWidth={1.6} />
              </button>
              <button
                type="button"
                className="mini-pill-play-btn"
                onClick={onTogglePlay}
                aria-label="播放/暂停"
                title="播放/暂停 (Space)"
              >
                {isPlaying ? (
                  <Pause size={18} fill="currentColor" strokeWidth={1.6} />
                ) : (
                  <Play size={18} fill="currentColor" strokeWidth={1.6} style={{ marginLeft: 2 }} />
                )}
              </button>
              <button
                type="button"
                className="mini-pill-icon-btn"
                onClick={onNextTrack}
                aria-label="下一首"
                title="下一首"
              >
                <SkipForward size={15} fill="currentColor" strokeWidth={1.6} />
              </button>
              <button
                type="button"
                className={`mini-pill-sub-btn ${repeatMode !== 'off' ? 'active' : ''}`}
                onClick={onCycleRepeat}
                aria-label="循环模式"
                title={repeatTitle}
              >
                {repeatMode === 'one' ? (
                  <Repeat1 size={13} strokeWidth={2} />
                ) : (
                  <Repeat size={13} strokeWidth={2} />
                )}
              </button>
            </div>

            {/* Center Frameless Cover + Track Info (Click to Bloom into Fullscreen Lyrics) */}
            <button
              type="button"
              className="mini-pill-track"
              onClick={onOpenLyrics}
              title="点击展开全屏逐字歌词（播放页可下滑收起）"
            >
              {track.coverDataUrl ? (
                <img className="mini-pill-cover" src={track.coverDataUrl} alt={track.title} />
              ) : (
                <div
                  className="mini-pill-cover"
                  style={{
                    display: 'flex',
                    alignItems: 'center',
                    justifyContent: 'center',
                    background: 'rgba(128, 128, 140, 0.16)',
                    color: 'rgba(128, 128, 140, 0.85)',
                  }}
                >
                  <Music2 size={18} />
                </div>
              )}
              <div className="mini-pill-meta">
                <div className="mini-pill-title-row">
                  <span className="mini-pill-title">{track.title}</span>
                  {badgeText && <span className="mini-pill-badge">{badgeText}</span>}
                </div>
                <div className="mini-pill-artist">{subtitle || track.artist}</div>
              </div>
            </button>

            {/* Right Clean Glass Utility Icons: Favorite, Volume Popover, Lyrics, Queue, Lab */}
            <div className="mini-pill-actions">
              <button
                type="button"
                className={`mini-pill-icon-btn ${isFavorited ? 'favorited' : ''}`}
                onClick={onToggleFavorite}
                title={isFavorited ? '已喜欢（点击取消收藏）' : '喜欢 / 收藏'}
                aria-label={isFavorited ? '取消收藏' : '收藏'}
              >
                <Star size={15} fill={isFavorited ? 'currentColor' : 'none'} strokeWidth={1.9} />
              </button>

              <div className="mini-pill-vol-anchor" ref={volPopoverRef}>
                <button
                  type="button"
                  className={`mini-pill-icon-btn ${volPopoverOpen || muted ? 'active' : ''}`}
                  onClick={() => setVolPopoverOpen((v) => !v)}
                  title={`音量 ${Math.round(effectiveVol * 100)}%（点击展开音量条）`}
                  aria-label="音量调节"
                >
                  {muted || effectiveVol <= 0.001 ? (
                    <VolumeX size={15} strokeWidth={1.9} />
                  ) : effectiveVol < 0.5 ? (
                    <Volume1 size={15} strokeWidth={1.9} />
                  ) : (
                    <Volume2 size={15} strokeWidth={1.9} />
                  )}
                </button>

                {volPopoverOpen && (
                  <div
                    className="mini-vol-popover"
                    onClick={(e) => e.stopPropagation()}
                    onPointerDown={(e) => e.stopPropagation()}
                  >
                    <button
                      type="button"
                      className="mini-vol-mute-btn"
                      onClick={onToggleMute}
                      title={muted ? '取消静音' : '静音'}
                    >
                      {muted || effectiveVol <= 0.001 ? (
                        <VolumeX size={14} />
                      ) : (
                        <Volume1 size={14} />
                      )}
                    </button>
                    <div
                      ref={volBarRef}
                      className={`mini-vol-slider-zone ${volDragging ? 'dragging' : ''}`}
                      onPointerDown={(e) => {
                        e.stopPropagation();
                        setVolDragging(true);
                        try {
                          e.currentTarget.setPointerCapture(e.pointerId);
                        } catch {}
                        updateVolFromX(e.clientX);
                      }}
                      onPointerMove={(e) => {
                        if (!volDragging) return;
                        e.stopPropagation();
                        updateVolFromX(e.clientX);
                      }}
                      onPointerUp={(e) => {
                        if (!volDragging) return;
                        e.stopPropagation();
                        setVolDragging(false);
                        try {
                          e.currentTarget.releasePointerCapture(e.pointerId);
                        } catch {}
                      }}
                      onPointerCancel={() => setVolDragging(false)}
                    >
                      <div className="mini-vol-track">
                        <div
                          className="mini-vol-fill"
                          style={{ width: `${(effectiveVol * 100).toFixed(1)}%` }}
                        />
                      </div>
                    </div>
                    <span className="mini-vol-pct">{Math.round(effectiveVol * 100)}%</span>
                  </div>
                )}
              </div>

              <button
                type="button"
                className="mini-pill-icon-btn"
                onClick={onOpenLyrics}
                title="展开全屏 WebGL2 逐字歌词"
                aria-label="展开歌词"
              >
                <MessageSquareQuote size={16} strokeWidth={1.9} />
              </button>

              <button
                type="button"
                className={`mini-pill-icon-btn ${queueOpen ? 'active' : ''}`}
                onClick={onToggleQueue}
                title={queueCount > 0 ? `待播列表 (${queueCount} 首)` : '待播列表'}
                aria-label="待播列表"
              >
                <ListMusic size={16} strokeWidth={1.9} />
              </button>

              <button
                type="button"
                className="mini-pill-icon-btn"
                onClick={onToggleLabDrawer}
                title="打开实时歌词调参抽屉"
                aria-label="打开调参实验室"
              >
                <SlidersHorizontal size={15} strokeWidth={1.9} />
              </button>
            </div>

            {/* Interactive Scrubbable Hairline Progress Track Along Bottom Glass Rim */}
            <div
              ref={progressZoneRef}
              className="mini-pill-hairline-progress"
              onPointerDown={handleProgressDown}
              onPointerMove={handleProgressMove}
              onPointerUp={handleProgressUp}
              onPointerCancel={() => {
                scrubbingRef.current = false;
              }}
              title="点击或拖动调整播放进度"
            >
              <div className="mini-pill-progress-rail">
                <div ref={progressFillRef} className="mini-pill-progress-fill" />
              </div>
            </div>
          </div>
        </div>
      );
    }
  )
);

MiniPlayerPill.displayName = 'MiniPlayerPill';
