import {
  extractThreeBandsFromFloatSpectrum,
  SpectrumReactivityProcessor,
  ZERO_AUDIO_BANDS,
  type AudioSpectrumBands,
} from './audioSpectrum';

export interface ExternalSyncMeta {
  timelineSeq?: number;
  positionCalibrated?: boolean;
  trackKey?: string;
}

/**
 * High-precision playback clock supporting:
 * 1) Real HTMLAudioElement with strictly monotonic 120Hz+ PLL rate-slewing + stall auto-recovery.
 * 2) External Windows SMTC live sync (Apple Music) with timelineSeq dedup, seek guard, and strictly
 *    monotonic PLL rate-slewing (ZERO backward jumps / ZERO syllable twitching during playback!).
 * 3) Virtual mock clock with optional gentle ambient Web Audio synthesizer pad.
 */
export class PlaybackClock {
  private mode: 'mock' | 'audio' | 'external' = 'mock';
  private audioEl: HTMLAudioElement | null = null;
  private audioSrc = '';
  private audioBuffering = false;
  private stallWatchdogTimer: number | null = null;
  private stallRetryCount = 0;

  private duration = 30;
  private playing = false;
  private timeOffsetSec = 0;
  private volume = 0.85;
  private muted = false;
  /** True when Windows per-app mixer (ISimpleAudioVolume) directly controls browser volume -> keep internal WebAudio gain at 1.0 */
  private externalMixerActive = false;

  // Web Audio real-time 3-band spectrum tap (unity gain pre-fader so low volume still breathes!)
  private mediaSourceNode: MediaElementAudioSourceNode | null = null;
  private mediaAnalyser: AnalyserNode | null = null;
  private mediaGainNode: GainNode | null = null;
  private spectrumFreqBuf: Float32Array<ArrayBuffer> | null = null;
  private readonly spectrumProcessor = new SpectrumReactivityProcessor();

  // Monotonic high-precision clock state
  private anchorMediaSec = 0;
  private anchorPerfMs = 0;
  private lastTickPerfMs = 0;
  private currentSec = 0;

  // External SMTC strictly monotonic PLL target & seek-guard state
  private externalTargetAnchorSec = 0;
  private externalTargetAnchorPerfMs = 0;
  private hasExternalTarget = false;
  private lastExternalSeq = -1;
  private lastExternalTrackKey = '';
  private externalCalibrated = false;
  private seekGuardTargetSec = 0;
  private seekGuardStartPerfMs = 0;
  private seekGuardUntilPerfMs = 0;
  private seekGuardPreSeq = -1;

  // Ambient Web Audio synth for mock tracks
  private audioCtx: AudioContext | null = null;
  private masterGain: GainNode | null = null;
  private synthEnabled = true;
  private bpm = 76;
  private chords: number[][] = [
    [57, 60, 64, 69],
    [53, 57, 60, 65],
    [55, 59, 62, 67],
    [52, 55, 59, 64],
  ];
  private lastChordStep = -1;
  private lastBeatStep = -1;

  private onEndedCb?: () => void;
  private onPlayingChangeCb?: (playing: boolean) => void;
  private onAudioErrorCb?: (src: string) => void;
  private audioErrorReported = false;

  constructor(
    onEnded?: () => void,
    onPlayingChange?: (playing: boolean) => void,
    onAudioError?: (src: string) => void
  ) {
    this.onEndedCb = onEnded;
    this.onPlayingChangeCb = onPlayingChange;
    this.onAudioErrorCb = onAudioError;
    this.lastTickPerfMs = performance.now();
  }

  public setTimeOffset(offsetSec: number): void {
    this.timeOffsetSec = Number.isFinite(offsetSec) ? offsetSec : 0;
  }

  private applySynthGain(): void {
    if (this.masterGain && this.audioCtx) {
      const now = this.audioCtx.currentTime;
      const target =
        this.synthEnabled && !this.muted ? Math.max(0.0001, 0.16 * this.volume) : 0.0001;
      this.masterGain.gain.cancelScheduledValues(now);
      this.masterGain.gain.setTargetAtTime(target, now, 0.04);
    }
  }

  private applyAudioOutputGain(): void {
    const effectiveVol = this.muted ? 0 : (this.externalMixerActive ? 1.0 : this.volume);
    if (this.mediaGainNode && this.audioCtx) {
      const now = this.audioCtx.currentTime;
      this.mediaGainNode.gain.cancelScheduledValues(now);
      this.mediaGainNode.gain.setTargetAtTime(effectiveVol, now, 0.015);
      if (this.audioEl) {
        // Keep HTMLAudioElement at unity 1.0 so AnalyserNode always receives full dynamic range
        this.audioEl.volume = 1.0;
        this.audioEl.muted = false;
      }
    } else if (this.audioEl) {
      this.audioEl.volume = this.externalMixerActive ? 1.0 : this.volume;
      this.audioEl.muted = this.muted;
    }
  }

  public setExternalMixerActive(active: boolean): void {
    const next = Boolean(active);
    if (this.externalMixerActive === next) return;
    this.externalMixerActive = next;
    this.applyAudioOutputGain();
    this.applySynthGain();
  }

  public setVolume(vol: number): void {
    const clamped = Number.isFinite(vol) ? Math.max(0, Math.min(1, vol)) : 0.85;
    this.volume = clamped;
    this.applyAudioOutputGain();
    this.applySynthGain();
  }

  public setMuted(muted: boolean): void {
    this.muted = Boolean(muted);
    this.applyAudioOutputGain();
    this.applySynthGain();
  }

  /**
   * 采样当前帧全频谱三段背景律动（20–300Hz / 300–3500Hz / 3500–24000Hz）：
   * - 视觉隐藏态（visualActive=false）零 FFT 开销并清零状态；
   * - 外部 SMTC 联动模式保持纯净背景（isLive=false），与 iOS 端一致；
   * - 网页直连音频流实时读取 pre-fader AnalyserNode 频谱并走 4 帧滑窗 + 非对称峰值衰减 + 五次曲线。
   */
  public sampleAudioSpectrum(dtSec: number, visualActive = true): AudioSpectrumBands {
    if (!visualActive) {
      this.spectrumProcessor.reset();
      return ZERO_AUDIO_BANDS;
    }
    if (
      this.mode === 'audio' &&
      this.playing &&
      !this.audioBuffering &&
      this.mediaAnalyser &&
      this.spectrumFreqBuf &&
      this.audioCtx &&
      this.audioCtx.state === 'running'
    ) {
      this.mediaAnalyser.getFloatFrequencyData(this.spectrumFreqBuf);
      const rawBands = extractThreeBandsFromFloatSpectrum(
        this.spectrumFreqBuf,
        this.audioCtx.sampleRate,
        this.mediaAnalyser.fftSize
      );
      return this.spectrumProcessor.step(dtSec, rawBands, true);
    }
    return this.spectrumProcessor.step(dtSec, null, false);
  }

  public getVolume(): number {
    return this.volume;
  }

  public isMuted(): boolean {
    return this.muted;
  }

  public clearExternalSeekGuard(): void {
    this.seekGuardUntilPerfMs = 0;
  }

  public setSynthEnabled(enabled: boolean): void {
    this.synthEnabled = enabled;
    this.applySynthGain();
  }

  public loadMock(duration: number, bpm = 76, chords?: number[][]): void {
    this.teardownAudio();
    const nowMs = performance.now();
    this.mode = 'mock';
    this.duration = Math.max(1, duration);
    this.bpm = bpm;
    if (chords && chords.length > 0) this.chords = chords;
    this.playing = false;
    this.currentSec = 0;
    this.anchorMediaSec = 0;
    this.anchorPerfMs = nowMs;
    this.lastTickPerfMs = nowMs;
    this.lastChordStep = -1;
    this.lastBeatStep = -1;
  }

  public loadExternal(durationSec: number, initialPositionSec = 0, isPlaying = false): void {
    this.teardownAudio();
    const nowMs = performance.now();
    this.mode = 'external';
    this.duration = Math.max(1, durationSec || 180);
    this.playing = isPlaying;
    this.currentSec = Math.max(0, initialPositionSec);
    this.anchorMediaSec = this.currentSec;
    this.anchorPerfMs = nowMs;
    this.lastTickPerfMs = nowMs;
    this.externalTargetAnchorSec = this.currentSec;
    this.externalTargetAnchorPerfMs = nowMs;
    this.hasExternalTarget = false;
    this.lastExternalSeq = -1;
    this.externalCalibrated = false;
    this.seekGuardUntilPerfMs = 0;
  }

  private hardSnapExternal(positionSec: number, nowMs: number, calibrated: boolean): void {
    const pos = Math.max(0, Math.min(this.duration, positionSec));
    this.currentSec = pos;
    this.anchorMediaSec = pos;
    this.anchorPerfMs = nowMs;
    this.lastTickPerfMs = nowMs;
    this.externalTargetAnchorSec = pos;
    this.externalTargetAnchorPerfMs = nowMs;
    this.hasExternalTarget = true;
    this.externalCalibrated = calibrated;
  }

  /**
   * Phase-locks the smooth 144Hz local clock to incoming Windows SMTC snapshots using
   * strictly monotonic PLL rate-slewing (no backward teleports, no syllable twitching!).
   */
  public syncExternal(
    positionSec: number,
    isPlaying: boolean,
    durationSec: number,
    meta?: ExternalSyncMeta
  ): void {
    if (this.mode !== 'external') {
      this.loadExternal(durationSec, positionSec, isPlaying);
    }

    const nowMs = performance.now();
    if (durationSec > 1) {
      this.duration = durationSec;
    }

    const seq = typeof meta?.timelineSeq === 'number' ? meta.timelineSeq : -1;
    const calibrated = Boolean(meta?.positionCalibrated);
    const trackKey = meta?.trackKey || '';

    // Advance currentSec cleanly up to nowMs before evaluating drift
    if (this.playing) {
      this.getRawTime(nowMs);
    }

    if (trackKey && trackKey !== this.lastExternalTrackKey) {
      this.lastExternalTrackKey = trackKey;
      this.lastExternalSeq = seq;
      this.seekGuardUntilPerfMs = 0;
      this.hardSnapExternal(positionSec, nowMs, calibrated);
      this.playing = isPlaying;
      return;
    }

    // 1. Optimistic seek guard: suppress stale pre-seek SMTC snapshots for up to 2.2s
    if (this.seekGuardUntilPerfMs > nowMs) {
      const seekElapsed = (nowMs - this.seekGuardStartPerfMs) * 0.001;
      const expected = isPlaying ? this.seekGuardTargetSec + seekElapsed : this.seekGuardTargetSec;
      const seqMoved = seq >= 0 && seq !== this.seekGuardPreSeq;
      const tol = calibrated ? 0.65 : 1.25;
      if (seqMoved && Math.abs(positionSec - expected) <= tol) {
        this.seekGuardUntilPerfMs = 0;
        this.externalTargetAnchorSec = Math.max(0, positionSec);
        this.externalTargetAnchorPerfMs = nowMs;
        this.hasExternalTarget = true;
        this.externalCalibrated = calibrated;
        this.lastExternalSeq = seq;
      } else {
        this.playing = isPlaying;
        return;
      }
    }

    // 2. Identical SMTC timelineSeq while continuously playing -> leave PLL target untouched!
    if (isPlaying && this.playing && seq >= 0 && seq === this.lastExternalSeq && this.hasExternalTarget) {
      return;
    }

    const drift = positionSec - this.currentSec;

    if (!isPlaying || !this.playing) {
      // Immediate snap on play/pause state transition (or initial start)
      this.hardSnapExternal(positionSec, nowMs, calibrated);
    } else if (Math.abs(drift) > 1.85) {
      // Genuine user seek in Apple Music -> snap immediately
      this.hardSnapExternal(positionSec, nowMs, calibrated);
    } else if (calibrated) {
      // Update PLL reference target ONLY — getRawTime() smoothly rate-slews with zero backward jump!
      this.externalTargetAnchorSec = Math.max(0, positionSec);
      this.externalTargetAnchorPerfMs = nowMs;
      this.hasExternalTarget = true;
      this.externalCalibrated = true;
    } else if (!this.externalCalibrated) {
      // Uncalibrated initial convergence: update PLL target smoothly (never hard-snap backwards!)
      this.externalTargetAnchorSec = Math.max(0, positionSec);
      this.externalTargetAnchorPerfMs = nowMs;
      this.hasExternalTarget = true;
    }
    // If already calibrated and incoming update is uncalibrated within 1.85s: ignore coarse sample

    if (seq >= 0) {
      this.lastExternalSeq = seq;
    }
    this.playing = isPlaying;
  }

  private clearStallWatchdog(): void {
    if (this.stallWatchdogTimer !== null) {
      window.clearTimeout(this.stallWatchdogTimer);
      this.stallWatchdogTimer = null;
    }
  }

  private scheduleStallRecovery(audio: HTMLAudioElement): void {
    this.clearStallWatchdog();
    if (!this.playing || this.mode !== 'audio' || this.audioEl !== audio) return;
    if (this.stallRetryCount >= 3) return;

    const stuckTime = audio.currentTime;
    this.stallWatchdogTimer = window.setTimeout(() => {
      this.stallWatchdogTimer = null;
      if (!this.playing || this.mode !== 'audio' || this.audioEl !== audio) return;
      if (Math.abs(audio.currentTime - stuckTime) > 0.08 && !audio.paused && audio.readyState >= 3) {
        this.audioBuffering = false;
        this.stallRetryCount = 0;
        return;
      }
      this.stallRetryCount++;
      const resumeAt = Math.max(0, Math.min(Math.max(0, this.duration - 0.5), audio.currentTime + 0.02));
      try {
        audio.currentTime = resumeAt;
        void audio.play().catch(() => {});
      } catch {
        // ignore
      }
    }, 2800);
  }

  public loadAudio(objectUrl: string, fallbackDuration = 180): Promise<number> {
    this.teardownAudio();
    const nowMs = performance.now();
    this.mode = 'audio';
    this.audioSrc = objectUrl;
    this.audioBuffering = false;
    this.stallRetryCount = 0;
    this.audioErrorReported = false;
    this.playing = false;
    this.currentSec = 0;
    this.anchorMediaSec = 0;
    this.anchorPerfMs = nowMs;
    this.lastTickPerfMs = nowMs;

    const audio = new Audio();
    audio.src = objectUrl;
    audio.preload = 'auto';
    audio.crossOrigin = 'anonymous';
    audio.volume = this.volume;
    audio.muted = this.muted;

    audio.addEventListener('durationchange', () => {
      if (this.audioEl !== audio) return;
      if (Number.isFinite(audio.duration) && audio.duration > 1) {
        this.duration = audio.duration;
      }
    });

    audio.addEventListener('playing', () => {
      if (this.audioEl !== audio) return;
      this.audioBuffering = false;
      this.stallRetryCount = 0;
      this.clearStallWatchdog();
      const t = audio.currentTime;
      const now = performance.now();
      this.anchorMediaSec = t;
      this.anchorPerfMs = now;
      this.lastTickPerfMs = now;
      this.currentSec = t;
      if (!this.playing) {
        this.playing = true;
        this.onPlayingChangeCb?.(true);
      }
    });

    audio.addEventListener('waiting', () => {
      if (this.audioEl !== audio) return;
      this.audioBuffering = true;
      const now = performance.now();
      this.currentSec = audio.currentTime;
      this.anchorMediaSec = audio.currentTime;
      this.anchorPerfMs = now;
      this.lastTickPerfMs = now;
      this.scheduleStallRecovery(audio);
    });

    audio.addEventListener('stalled', () => {
      if (this.audioEl !== audio) return;
      if (this.playing && audio.readyState < 3) {
        this.audioBuffering = true;
        this.scheduleStallRecovery(audio);
      }
    });

    audio.addEventListener('canplay', () => {
      if (this.audioEl !== audio) return;
      if (this.playing && audio.paused) {
        void audio.play().catch(() => {});
      }
    });

    audio.addEventListener('error', () => {
      if (this.audioEl !== audio) return;
      if (this.playing && this.stallRetryCount < 2 && this.audioSrc) {
        this.stallRetryCount++;
        const attempt = this.stallRetryCount;
        const resumeAt = Math.max(0, this.currentSec);
        window.setTimeout(() => {
          if (this.audioEl !== audio || !this.playing) return;
          try {
            // Append _retry query param for local audio proxy URLs so Chromium bypasses any cached error
            // and bridge.mjs force-refreshes expired signed CDN links.
            if (this.audioSrc.includes('/api/stream/audio')) {
              const sep = this.audioSrc.includes('?') ? '&' : '?';
              const stripped = this.audioSrc.replace(/([?&])_retry=\d+(&?)/, (_, p1, p2) =>
                p1 === '?' && p2 ? '?' : p2 ? p1 : ''
              );
              const nextUrl = `${stripped}${stripped.includes('?') ? '&' : sep}_retry=${attempt}`;
              audio.src = nextUrl;
            }
            audio.load();
            audio.currentTime = resumeAt;
            void audio.play().catch(() => {});
          } catch {}
        }, 650);
      } else if (!this.audioErrorReported && this.audioSrc) {
        this.audioErrorReported = true;
        this.onAudioErrorCb?.(this.audioSrc);
      }
    });

    audio.addEventListener('ended', () => {
      if (this.audioEl !== audio) return;
      this.clearStallWatchdog();
      this.audioBuffering = false;
      this.playing = false;
      this.currentSec = this.duration;
      this.onPlayingChangeCb?.(false);
      this.onEndedCb?.();
    });

    this.audioEl = audio;
    this.attachMediaSpectrumGraph(audio);
    this.applyAudioOutputGain();

    return new Promise((resolve) => {
      let settled = false;
      const finish = (dur: number) => {
        if (settled) return;
        settled = true;
        window.clearTimeout(metaTimer);
        if (this.audioEl === audio) {
          this.duration = dur;
        }
        resolve(this.audioEl === audio ? dur : this.duration);
      };
      const done = () => {
        const d = Number.isFinite(audio.duration) && audio.duration > 0 ? audio.duration : fallbackDuration;
        finish(d);
      };
      const metaTimer = window.setTimeout(() => finish(fallbackDuration), 4000);
      if (audio.readyState >= 1) {
        done();
        return;
      }
      audio.addEventListener('loadedmetadata', done, { once: true });
      audio.addEventListener('error', () => finish(fallbackDuration), { once: true });
    });
  }

  private attachMediaSpectrumGraph(audio: HTMLAudioElement): void {
    this.detachMediaSpectrumGraph();
    if (typeof window === 'undefined') return;
    const AudioCtx =
      window.AudioContext ||
      (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext;
    if (!AudioCtx) return;
    try {
      if (!this.audioCtx) {
        this.audioCtx = new AudioCtx();
      }
      if (typeof this.audioCtx.createMediaElementSource !== 'function') return;
      const source = this.audioCtx.createMediaElementSource(audio);
      const analyser = this.audioCtx.createAnalyser();
      analyser.fftSize = 2048;
      analyser.smoothingTimeConstant = 0;

      const gain = this.audioCtx.createGain();
      const effectiveVol = this.muted ? 0 : (this.externalMixerActive ? 1.0 : this.volume);
      gain.gain.value = effectiveVol;

      // Pre-fader tap: analyser sees unity signal even when playback volume is lowered
      source.connect(analyser);
      source.connect(gain);
      gain.connect(this.audioCtx.destination);

      this.mediaSourceNode = source;
      this.mediaAnalyser = analyser;
      this.mediaGainNode = gain;
      if (!this.spectrumFreqBuf || this.spectrumFreqBuf.length !== analyser.frequencyBinCount) {
        this.spectrumFreqBuf = new Float32Array(new ArrayBuffer(analyser.frequencyBinCount * 4));
      }
      this.spectrumProcessor.reset();
    } catch {
      this.detachMediaSpectrumGraph();
    }
  }

  private detachMediaSpectrumGraph(): void {
    try {
      this.mediaSourceNode?.disconnect();
    } catch {}
    try {
      this.mediaAnalyser?.disconnect();
    } catch {}
    try {
      this.mediaGainNode?.disconnect();
    } catch {}
    this.mediaSourceNode = null;
    this.mediaAnalyser = null;
    this.mediaGainNode = null;
    this.spectrumProcessor.reset();
  }

  private ensureSynthContext(): void {
    if (this.audioCtx) {
      if (this.audioCtx.state === 'suspended') {
        void this.audioCtx.resume();
      }
      return;
    }
    const AudioCtx =
      window.AudioContext ||
      (window as unknown as { webkitAudioContext: typeof AudioContext }).webkitAudioContext;
    if (!AudioCtx) return;
    this.audioCtx = new AudioCtx();
    this.masterGain = this.audioCtx.createGain();
    this.masterGain.gain.value =
      this.synthEnabled && !this.muted ? Math.max(0.0001, 0.16 * this.volume) : 0.0001;
    this.masterGain.connect(this.audioCtx.destination);
  }

  private triggerChord(midiNotes: number[], chordDurSec: number): void {
    if (!this.synthEnabled || !this.audioCtx || !this.masterGain) return;
    const now = this.audioCtx.currentTime;

    const filter = this.audioCtx.createBiquadFilter();
    filter.type = 'lowpass';
    filter.frequency.setValueAtTime(920, now);
    filter.frequency.exponentialRampToValueAtTime(420, now + chordDurSec);
    filter.connect(this.masterGain);

    for (const midi of midiNotes) {
      const freq = 440 * Math.pow(2, (midi - 69) / 12);
      const osc = this.audioCtx.createOscillator();
      const gain = this.audioCtx.createGain();

      osc.type = 'triangle';
      osc.frequency.setValueAtTime(freq, now);
      osc.detune.setValueAtTime((Math.random() - 0.5) * 6, now);

      gain.gain.setValueAtTime(0.0001, now);
      gain.gain.linearRampToValueAtTime(0.22 / midiNotes.length, now + 0.18);
      gain.gain.exponentialRampToValueAtTime(0.0005, now + chordDurSec + 0.35);

      osc.connect(gain);
      gain.connect(filter);
      osc.start(now);
      osc.stop(now + chordDurSec + 0.4);
    }
  }

  private triggerSoftPulse(): void {
    if (!this.synthEnabled || !this.audioCtx || !this.masterGain) return;
    const now = this.audioCtx.currentTime;
    const osc = this.audioCtx.createOscillator();
    const gain = this.audioCtx.createGain();
    osc.type = 'sine';
    osc.frequency.setValueAtTime(118, now);
    osc.frequency.exponentialRampToValueAtTime(52, now + 0.09);
    gain.gain.setValueAtTime(0.09, now);
    gain.gain.exponentialRampToValueAtTime(0.0005, now + 0.11);
    osc.connect(gain);
    gain.connect(this.masterGain);
    osc.start(now);
    osc.stop(now + 0.12);
  }

  public play(): void {
    const nowMs = performance.now();
    if (this.mode === 'external') {
      this.playing = true;
      this.anchorPerfMs = nowMs;
      this.lastTickPerfMs = nowMs;
      this.anchorMediaSec = this.currentSec;
      this.externalTargetAnchorSec = this.currentSec;
      this.externalTargetAnchorPerfMs = nowMs;
      return;
    }
    if (this.currentSec >= this.duration - 0.05) {
      this.seek(0);
    }
    this.playing = true;
    this.anchorPerfMs = nowMs;
    this.lastTickPerfMs = nowMs;
    this.anchorMediaSec = this.currentSec;

    if (this.mode === 'audio' && this.audioEl) {
      const audio = this.audioEl;
      if (this.audioCtx && this.audioCtx.state === 'suspended') {
        void this.audioCtx.resume().catch(() => {});
      }
      if (Math.abs(audio.currentTime - this.currentSec) > 0.08) {
        try {
          audio.currentTime = this.currentSec;
        } catch {}
      }
      void audio.play().catch(() => {
        if (this.audioEl === audio) {
          this.playing = false;
          this.onPlayingChangeCb?.(false);
        }
      });
    } else {
      this.ensureSynthContext();
      this.lastChordStep = -1;
      this.lastBeatStep = -1;
    }
  }

  public pause(): void {
    if (!this.playing) return;
    this.clearStallWatchdog();
    this.audioBuffering = false;
    this.currentSec = this.getRawTime();
    this.playing = false;
    if (this.mode === 'audio' && this.audioEl) {
      this.audioEl.pause();
    }
  }

  public toggle(): boolean {
    if (this.playing) {
      this.pause();
    } else {
      this.play();
    }
    return this.playing;
  }

  public seek(sec: number): void {
    const clamped = Math.max(0, Math.min(this.duration, sec));
    const nowMs = performance.now();
    this.currentSec = clamped;
    this.anchorMediaSec = clamped;
    this.anchorPerfMs = nowMs;
    this.lastTickPerfMs = nowMs;
    this.lastChordStep = -1;
    this.lastBeatStep = -1;
    if (this.mode === 'external') {
      this.externalTargetAnchorSec = clamped;
      this.externalTargetAnchorPerfMs = nowMs;
      this.hasExternalTarget = true;
      this.seekGuardTargetSec = clamped;
      this.seekGuardStartPerfMs = nowMs;
      this.seekGuardUntilPerfMs = nowMs + 2200;
      this.seekGuardPreSeq = this.lastExternalSeq;
      this.externalCalibrated = false;
    }
    if (this.mode === 'audio' && this.audioEl) {
      this.stallRetryCount = 0;
      this.audioBuffering = false;
      this.clearStallWatchdog();
      try {
        this.audioEl.currentTime = clamped;
      } catch {}
      if (this.playing && this.audioEl.paused) {
        void this.audioEl.play().catch(() => {});
      }
    }
  }

  public isPlaying(): boolean {
    return this.playing;
  }

  public getDuration(): number {
    return this.duration;
  }

  public getMode(): 'mock' | 'audio' | 'external' {
    return this.mode;
  }

  public getAudioSrc(): string {
    return this.mode === 'audio' ? this.audioSrc : '';
  }

  /**
   * Raw media playback time (strictly monotonic during continuous playback -> zero lyric twitching).
   */
  public getRawTime(nowPerfMs = performance.now()): number {
    if (!this.playing) {
      this.lastTickPerfMs = nowPerfMs;
      return this.currentSec;
    }

    const dtSec = Math.max(0, Math.min(0.12, (nowPerfMs - this.lastTickPerfMs) * 0.001));
    this.lastTickPerfMs = nowPerfMs;

    if (this.mode === 'external') {
      let rate = 1.0;
      if (this.hasExternalTarget) {
        const targetNow =
          this.externalTargetAnchorSec + (nowPerfMs - this.externalTargetAnchorPerfMs) * 0.001;
        const err = targetNow - this.currentSec;
        if (Math.abs(err) > 0.025) {
          // Smooth strictly-positive PLL rate slewing [0.84x .. 1.22x]:
          // gently catches up or yields without EVER stepping backwards!
          rate = Math.max(0.84, Math.min(1.22, 1.0 + err * 0.72));
        }
      }
      const next = Math.max(this.currentSec, Math.min(this.duration, this.currentSec + dtSec * rate));
      this.currentSec = next;
      return next;
    }

    if (this.mode === 'audio' && this.audioEl) {
      const reported = this.audioEl.currentTime;
      if (this.audioBuffering || this.audioEl.paused || this.audioEl.readyState < 2) {
        this.anchorMediaSec = reported;
        this.anchorPerfMs = nowPerfMs;
        this.currentSec = reported;
        return reported;
      }

      const drift = reported - this.currentSec;
      if (Math.abs(drift) > 0.22) {
        this.currentSec = reported;
        this.anchorMediaSec = reported;
        this.anchorPerfMs = nowPerfMs;
      } else {
        // Strictly monotonic smooth rate lock to HTMLAudioElement (zero sub-frame micro-twitch)
        const rate = Math.abs(drift) > 0.015 ? Math.max(0.9, Math.min(1.12, 1.0 + drift * 2.2)) : 1.0;
        const next = Math.max(this.currentSec, Math.min(this.duration, this.currentSec + dtSec * rate));
        this.currentSec = next;
        this.anchorMediaSec = next;
        this.anchorPerfMs = nowPerfMs;
      }
      return this.currentSec;
    }

    const elapsed = (nowPerfMs - this.anchorPerfMs) * 0.001;
    const t = this.anchorMediaSec + elapsed;
    if (t >= this.duration) {
      this.currentSec = this.duration;
      this.playing = false;
      this.onPlayingChangeCb?.(false);
      this.onEndedCb?.();
      return this.duration;
    }

    this.currentSec = t;

    const beatDur = 60 / this.bpm;
    const chordDur = beatDur * 4;
    const chordStep = Math.floor(t / chordDur);
    if (chordStep !== this.lastChordStep) {
      this.lastChordStep = chordStep;
      const notes = this.chords[chordStep % this.chords.length];
      this.triggerChord(notes, chordDur);
    }
    const beatStep = Math.floor(t / beatDur);
    if (beatStep !== this.lastBeatStep) {
      this.lastBeatStep = beatStep;
      if (beatStep % 2 === 0) this.triggerSoftPulse();
    }

    return t;
  }

  /**
   * Lyric render time with optional user offset applied (for fine-tuning external lyrics).
   */
  // 对齐 Apple Music (iOS 26.1) 逐字歌词原生提前量 +0.10s（仅作用于歌词渲染时间，不影响进度条）
  private static readonly NATIVE_LYRIC_LEAD_SEC = 0.10;

  public getTime(nowPerfMs = performance.now()): number {
    return Math.max(0, this.getRawTime(nowPerfMs) + this.timeOffsetSec + PlaybackClock.NATIVE_LYRIC_LEAD_SEC);
  }

  private teardownAudio(): void {
    this.clearStallWatchdog();
    this.detachMediaSpectrumGraph();
    this.audioBuffering = false;
    this.stallRetryCount = 0;
    this.audioSrc = '';
    if (this.audioEl) {
      this.audioEl.pause();
      this.audioEl.src = '';
      this.audioEl = null;
    }
  }

  public destroy(): void {
    this.teardownAudio();
    if (this.audioCtx) {
      void this.audioCtx.close();
      this.audioCtx = null;
    }
  }
}
