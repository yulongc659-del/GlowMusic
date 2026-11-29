import React, { forwardRef, useImperativeHandle, useRef, useState } from 'react';
import {
  MessageSquareQuote,
  MoreHorizontal,
  Pause,
  Play,
  SkipBack,
  SkipForward,
  Star,
  Volume2,
  VolumeX,
} from 'lucide-react';
import type { LyricTrack } from '../core/lyrics/types';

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
  onTogglePlay: () => void;
  onSeek: (sec: number) => void;
  onPrevTrack: () => void;
  onNextTrack: () => void;
  onToggleSynth: () => void;
  onUserActivity: () => void;
}

function formatTime(sec: number): string {
  const s = Math.max(0, Math.floor(sec));
  const m = Math.floor(s / 60);
  const rem = s % 60;
  return `${m}:${rem.toString().padStart(2, '0')}`;
}

export const GlassControls = React.memo(
  forwardRef<GlassControlsHandle, GlassControlsProps>(
    (
      {
        track,
        duration,
        isPlaying,
        controlsDimmed,
        synthEnabled,
        onTogglePlay,
        onSeek,
        onPrevTrack,
        onNextTrack,
        onToggleSynth,
        onUserActivity,
      },
      ref
    ) => {
      const [favorited, setFavorited] = useState(false);
      const [coverViewOpen, setCoverViewOpen] = useState(false);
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

            // Only touch DOM text nodes when the whole-second integer changes (1x/sec!)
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
        lastWholeSecRef.current = -1; // Force immediate text update on scrub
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

      const renderScrubBar = () => (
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
            <span ref={remainingRef}>-{formatTime(duration)}</span>
          </div>
        </div>
      );

      return (
        <div className="am-overlay">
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
                  className={`am-icon-btn ${favorited ? 'favorited' : ''}`}
                  onClick={(e) => {
                    e.stopPropagation();
                    onUserActivity();
                    setFavorited((v) => !v);
                  }}
                  aria-label="收藏"
                >
                  <Star size={20} fill={favorited ? 'currentColor' : 'none'} strokeWidth={1.9} />
                </button>
                <button
                  type="button"
                  className="am-icon-btn"
                  onClick={(e) => {
                    e.stopPropagation();
                    onUserActivity();
                    lastWholeSecRef.current = -1;
                    setCoverViewOpen((v) => !v);
                  }}
                  aria-label="切换封面/歌词视图"
                  title="切换封面/歌词视图"
                >
                  <MoreHorizontal size={21} strokeWidth={2.2} />
                </button>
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
                      className={`am-icon-btn ${favorited ? 'favorited' : ''}`}
                      onClick={() => setFavorited((v) => !v)}
                    >
                      <Star size={21} fill={favorited ? 'currentColor' : 'none'} />
                    </button>
                  </div>
                </div>

                {renderScrubBar()}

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
              className={`am-bottom-dock ${controlsDimmed && isPlaying && !dragging ? 'dimmed' : ''}`}
              onClick={(e) => e.stopPropagation()}
              onPointerEnter={onUserActivity}
            >
              {renderScrubBar()}

              <div className="am-transport-row">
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
                  <MessageSquareQuote size={18} />
                </button>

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
                  {synthEnabled ? <Volume2 size={18} /> : <VolumeX size={18} />}
                </button>
              </div>
            </div>
          )}
        </div>
      );
    }
  )
);

GlassControls.displayName = 'GlassControls';
