import { PlaybackClock, type ExternalSyncMeta } from '../core/clock';
import { FALLBACK_PALETTE, extractPaletteFromImage } from '../core/colorExtractor';
import { DEFAULT_ENGINE_CONFIG, type EngineConfig } from '../core/config';
import { CascadeSpringScrollEngine } from '../core/engine/physics';
import {
  decodeManualGlowMarks,
  EMPTY_MANUAL_GLOW_MARKS,
  getManualGlowLines,
  resolveManualGlowGlyphs,
} from '../core/lyrics/manualGlow';
import { attachTranslationLrc, parseLyricsAuto } from '../core/lyrics/parser';
import type { ExtractedPalette, LyricLine, RGBColor } from '../core/lyrics/types';
import { LyricEngineGL } from '../renderer/LyricEngineGL';

interface TrackPayload {
  id: string;
  title: string;
  artist: string;
  album?: string;
  durationSec: number;
  coverDataUrl?: string;
  lyricFormat: 'ttml' | 'yrc' | 'lrc';
  lyricContent: string;
  translationLrc?: string;
  manualGlowTrackKey?: string;
}

interface ClockPayload extends Required<ExternalSyncMeta> {
  positionSec: number;
  durationSec: number;
  isPlaying: boolean;
  discontinuity?: boolean;
}

interface StageOptions {
  showTranslation?: boolean;
  lyricOffsetSec?: number;
  topInsetPx?: number;
  bottomInsetPx?: number;
  leftInsetPx?: number;
  rightInsetPx?: number;
  config?: Partial<EngineConfig>;
  pausedVisual?: boolean;
  manualGlowBackup?: unknown;
}

type StageMessage =
  | { type: 'ready' }
  | { type: 'seek'; positionSec: number; trackKey: string }
  | { type: 'palette'; highlightHex: string; colors: string[] }
  | { type: 'browsingChanged'; isBrowsing: boolean }
  | { type: 'error'; code: 'webgl-unavailable' | 'lyrics-unavailable' };

declare global {
  interface Window {
    __AM_STAGE__?: {
      loadTrack(payload: TrackPayload): void;
      syncClock(payload: ClockPayload): void;
      updateOptions(payload: StageOptions): void;
    };
    webkit?: { messageHandlers?: { amBridge?: { postMessage(message: StageMessage): void } } };
  }
}

function post(message: StageMessage): void {
  window.webkit?.messageHandlers?.amBridge?.postMessage(message);
}

function rgbHex(color: RGBColor): string {
  return '#' + color.map((value) => Math.round(value * 255).toString(16).padStart(2, '0')).join('');
}

function mountStage(canvas: HTMLCanvasElement, status: HTMLParagraphElement): void {
  const clock = new PlaybackClock();
  const scroll = new CascadeSpringScrollEngine();
  let renderer: LyricEngineGL | undefined;
  let lines: LyricLine[] = [];
  let track: TrackPayload | undefined;
  let timelineSeq = -1;
  let needsClockAnchor = true;
  let palette = FALLBACK_PALETTE;
  let coverRevision = 0;
  let backup = decodeManualGlowMarks({});
  let glowLines = getManualGlowLines(lines);
  let manualGlowGlyphs = resolveManualGlowGlyphs(glowLines, EMPTY_MANUAL_GLOW_MARKS);
  let config = { ...DEFAULT_ENGINE_CONFIG };
  let options: StageOptions = {};
  let frameId = 0;
  let lastFrameMs: number | undefined;
  let browsing = false;
  let width = 240;
  let height = 320;
  let gesture: { id: number; x: number; y: number; lastY: number; dragged: boolean } | undefined;
  let pendingTap: { lineIndex: number; expiresAtMs: number } | undefined;
  let announcedReady = false;

  function syncGlow(): void {
    const marks = track ? backup[track.manualGlowTrackKey ?? track.id] : undefined;
    manualGlowGlyphs = resolveManualGlowGlyphs(glowLines, marks ?? EMPTY_MANUAL_GLOW_MARKS);
  }

  function publishBrowsing(): void {
    const isBrowsing = scroll.isBrowsing();
    if (browsing === isBrowsing) return;
    browsing = isBrowsing;
    post({ type: 'browsingChanged', isBrowsing });
  }

  function resetScroll(): void {
    pendingTap = undefined;
    if (!renderer) return;
    const time = clock.getTime();
    const layout = renderer.getPlaybackLayout(time);
    const active = renderer.findActiveLineIndex(time);
    scroll.reset(layout.lineYs, height, renderer.getTotalContentHeight(), layout.focus?.docY ?? layout.lineYs[active]);
    publishBrowsing();
  }

  function resize(): void {
    if (!renderer) return;
    // Match the renderer's logical size so hit testing stays correct in small embedded views.
    width = Math.max(240, canvas.clientWidth);
    height = Math.max(320, canvas.clientHeight);
    const left = Math.min(width * 0.4, Math.max(0, options.leftInsetPx ?? 0));
    const right = Math.min(width * 0.4, Math.max(0, options.rightInsetPx ?? 0));
    const top = Math.min(0.55, Math.max(0, (options.topInsetPx ?? 0) / height));
    const bottom = Math.min(0.86 - top, Math.max(0, (options.bottomInsetPx ?? 0) / height));
    scroll.setAnchorYRatio(Math.max(0.25, top + 0.08));
    renderer.resize(width, height, config);
    renderer.setStageLayout({
      contentLeftPx: left,
      contentWidthPx: width - left - right,
      edgeTopStart: top || undefined,
      edgeTopSolid: top ? top + 0.06 : undefined,
      edgeBotSolid: bottom ? 1 - bottom - 0.06 : undefined,
      edgeBotEnd: bottom ? 1 - bottom : undefined,
      showTranslation: options.showTranslation,
      mobileTypography: true,
    }, config);
    scroll.updateLayoutMetrics(renderer.getLineDocYs(), height, renderer.getTotalContentHeight());
  }

  function canRender(): boolean {
    return Boolean(renderer) && !options.pausedVisual && !document.hidden;
  }

  function syncFrames(): void {
    if (canRender()) {
      if (!frameId) frameId = requestAnimationFrame(render);
    } else {
      if (frameId) cancelAnimationFrame(frameId);
      frameId = 0;
      lastFrameMs = undefined;
    }
  }

  function render(nowMs: number): void {
    frameId = 0;
    if (!renderer || !canRender()) return;
    const dtSec = Math.min(0.05, Math.max(0.0005, (nowMs - (lastFrameMs ?? nowMs - 16)) * 0.001));
    lastFrameMs = nowMs;
    const elapsedPerfSec = nowMs * 0.001;
    const nowSec = clock.getTime(nowMs);
    const selection = renderer.resolveActiveLine(nowSec, clock.isPlaying());
    const activeLineIndex = selection.index;
    // Start scrolling to the tapped line while the native playback clock catches up.
    if (pendingTap && nowMs >= pendingTap.expiresAtMs) pendingTap = undefined;
    const layout = pendingTap ? undefined : renderer.getPlaybackLayout(nowSec);
    scroll.step(
      dtSec, elapsedPerfSec, pendingTap?.lineIndex ?? activeLineIndex,
      layout?.lineYs ?? renderer.getLineDocYs(), config, layout?.focus,
      selection.transitionGapSec, renderer.isWordSyncedTrack(),
    );
    renderer.renderFrame({ nowSec, elapsedPerfSec, dtSec, activeLineIndex, scrollEngine: scroll, config, manualGlowGlyphs });
    publishBrowsing();
    syncFrames();
  }

  function setPalette(value: ExtractedPalette): void {
    palette = value;
    renderer?.setPalette(palette);
    post({ type: 'palette', highlightHex: rgbHex(palette.highlightColor), colors: palette.colors.map(rgbHex) });
  }

  let lastLyricSignature = '';

  function loadTrack(payload: TrackPayload): void {
    const changed = track?.id !== payload.id;
    const coverChanged = changed || track?.coverDataUrl !== payload.coverDataUrl;
    const lyricSig = `${payload.lyricFormat}\0${payload.lyricContent}\0${payload.translationLrc ?? ''}`;
    const lyricsChanged = changed || lyricSig !== lastLyricSignature;
    track = payload;
    if (changed) {
      gesture = undefined;
      clock.loadExternal(payload.durationSec);
      needsClockAnchor = true;
    }
    if (lyricsChanged) {
      lastLyricSignature = lyricSig;
      lines = attachTranslationLrc(
        parseLyricsAuto(payload.lyricContent, 'lyrics.' + payload.lyricFormat),
        payload.translationLrc,
      );
      glowLines = getManualGlowLines(lines);
      syncGlow();
      renderer?.setLines(lines, config);
      if (changed) {
        resetScroll();
      } else if (renderer) {
        scroll.updateLayoutMetrics(renderer.getLineDocYs(), height, renderer.getTotalContentHeight());
      }
      if (!lines.length && payload.lyricContent.trim()) post({ type: 'error', code: 'lyrics-unavailable' });
    }

    if (coverChanged) {
      const revision = ++coverRevision;
      if (!payload.coverDataUrl) {
        renderer?.setArtworkUrl(null);
        setPalette(FALLBACK_PALETTE);
        return;
      }
      renderer?.setArtworkUrl(payload.coverDataUrl);
      void extractPaletteFromImage(payload.coverDataUrl).catch(() => FALLBACK_PALETTE).then((value) => {
        if (revision === coverRevision) setPalette(value);
      });
    }
  }

  function syncClock(payload: ClockPayload): void {
    if (!track || payload.trackKey !== track.id || !Number.isSafeInteger(payload.timelineSeq) ||
        payload.timelineSeq <= timelineSeq || !Number.isFinite(payload.positionSec)) return;
    const duration = Number.isFinite(payload.durationSec) && payload.durationSec > 0
      ? payload.durationSec
      : track.durationSec > 0 ? track.durationSec : Number.MAX_SAFE_INTEGER;
    const position = Math.max(0, Math.min(duration, payload.positionSec));
    const isInitialAnchor = needsClockAnchor;
    if (isInitialAnchor || payload.discontinuity) {
      clock.loadExternal(duration, position, payload.isPlaying);
      needsClockAnchor = false;
    }
    timelineSeq = payload.timelineSeq;
    clock.syncExternal(position, payload.isPlaying, duration, payload);
    if (isInitialAnchor) {
      resetScroll();
    } else if (payload.discontinuity) {
      pendingTap = undefined;
      scroll.exitBrowsing(renderer?.findActiveLineIndex(position));
      publishBrowsing();
    }
  }

  function updateOptions(payload: StageOptions): void {
    const { config: configPatch, manualGlowBackup, lyricOffsetSec, pausedVisual, ...geometry } = payload;
    if (pausedVisual !== undefined) options.pausedVisual = pausedVisual;
    if (configPatch) config = { ...config, ...configPatch };
    if (lyricOffsetSec !== undefined) clock.setTimeOffset(lyricOffsetSec);
    if (manualGlowBackup !== undefined) {
      backup = decodeManualGlowMarks(manualGlowBackup);
      syncGlow();
    }
    if (Object.keys(geometry).length) {
      options = { ...options, ...geometry };
      resize();
    }
    syncFrames();
  }

  function startRenderer(): void {
    try {
      renderer = new LyricEngineGL(canvas);
    } catch (error) {
      console.error('Unable to initialize the lyric renderer', error);
      status.hidden = false;
      status.textContent = '无法启动歌词渲染';
      post({ type: 'error', code: 'webgl-unavailable' });
      return;
    }
    status.hidden = true;
    renderer.setPalette(palette, true);
    if (track?.coverDataUrl) {
      renderer.setArtworkUrl(track.coverDataUrl, true);
    }
    resize();
    renderer.setLines(lines, config);
    resetScroll();
    syncFrames();
    if (!announcedReady) {
      announcedReady = true;
      post({ type: 'ready' });
    }
  }

  function isPointInControlsInset(clientY: number): boolean {
    const bounds = canvas.getBoundingClientRect();
    if (bounds.height <= 0) return false;
    const y = (clientY - bounds.top) * height / bounds.height;
    const bottomInset = Math.max(0, options.bottomInsetPx ?? 0);
    if (bottomInset > 0 && y >= height - bottomInset) return true;
    const topInset = Math.max(0, options.topInsetPx ?? 0);
    if (topInset > 0 && y <= topInset - 8) return true;
    return false;
  }

  canvas.addEventListener('pointerdown', (event) => {
    if (!event.isPrimary || event.button !== 0 || !lines.length || !canRender()) return;
    if (isPointInControlsInset(event.clientY)) return;
    gesture = { id: event.pointerId, x: event.clientX, y: event.clientY, lastY: event.clientY, dragged: false };
    canvas.setPointerCapture(event.pointerId);
  });
  canvas.addEventListener('pointermove', (event) => {
    if (gesture?.id !== event.pointerId) return;
    if (Math.hypot(event.clientX - gesture.x, event.clientY - gesture.y) >= 8) gesture.dragged = true;
    if (!gesture.dragged) return;
    const delta = gesture.lastY - event.clientY;
    gesture.lastY = event.clientY;
    if (delta) {
      pendingTap = undefined;
      scroll.applyUserScroll(delta, performance.now() * 0.001, true);
    }
  });
  canvas.addEventListener('pointerup', (event) => {
    if (gesture?.id !== event.pointerId) return;
    const dragged = gesture.dragged || Math.hypot(event.clientX - gesture.x, event.clientY - gesture.y) >= 8;
    gesture = undefined;
    if (dragged || !renderer || !track) return;
    if (isPointInControlsInset(event.clientY)) return;
    const bounds = canvas.getBoundingClientRect();
    const x = (event.clientX - bounds.left) * width / bounds.width;
    const y = (event.clientY - bounds.top) * height / bounds.height;
    const hitIndex = renderer.hitTestLine(y, scroll.getStates(), x);
    const line = lines[hitIndex];
    if (!line) return;
    pendingTap = { lineIndex: hitIndex, expiresAtMs: performance.now() + 1000 };
    scroll.exitBrowsing(hitIndex);
    publishBrowsing();
    post({ type: 'seek', positionSec: line.startTime, trackKey: track.id });
  });
  canvas.addEventListener('lostpointercapture', (event) => {
    if (gesture?.id === event.pointerId) gesture = undefined;
  });
  canvas.addEventListener('wheel', (event) => {
    if (!lines.length || !canRender()) return;
    const delta = event.deltaY * (event.deltaMode === 1 ? 16 : event.deltaMode === 2 ? height : 1);
    pendingTap = undefined;
    scroll.applyUserScroll(delta, performance.now() * 0.001, true);
  }, { passive: true });
  canvas.addEventListener('webglcontextlost', (event) => {
    event.preventDefault();
    gesture = undefined;
    renderer = undefined;
    syncFrames();
  });
  canvas.addEventListener('webglcontextrestored', () => { startRenderer(); });
  document.addEventListener('visibilitychange', syncFrames);
  new ResizeObserver(resize).observe(canvas);
  window.__AM_STAGE__ = { loadTrack, syncClock, updateOptions };
  startRenderer();
}

const canvas = document.querySelector<HTMLCanvasElement>('#lyrics');
const status = document.querySelector<HTMLParagraphElement>('#status');
if (canvas && status) {
  canvas.setAttribute('data-ios-lyric-stage', '');
  mountStage(canvas, status);
}
