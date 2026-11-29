/**
 * High-precision playback clock supporting:
 * 1) Real HTMLAudioElement with 120Hz+ drift-corrected monotonic interpolation.
 * 2) External Windows SMTC live sync (Apple Music) with smooth 144Hz phase-locked interpolation.
 * 3) Virtual mock clock with optional gentle ambient Web Audio synthesizer pad.
 */
export class PlaybackClock {
  private mode: 'mock' | 'audio' | 'external' = 'mock';
  private audioEl: HTMLAudioElement | null = null;
  private duration = 30;
  private playing = false;
  private timeOffsetSec = 0;

  // Monotonic high-precision clock anchor
  private anchorMediaSec = 0;
  private anchorPerfMs = 0;
  private currentSec = 0;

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

  constructor(onEnded?: () => void) {
    this.onEndedCb = onEnded;
  }

  public setTimeOffset(offsetSec: number): void {
    this.timeOffsetSec = offsetSec;
  }

  public setSynthEnabled(enabled: boolean): void {
    this.synthEnabled = enabled;
    if (this.masterGain && this.audioCtx) {
      const now = this.audioCtx.currentTime;
      this.masterGain.gain.cancelScheduledValues(now);
      this.masterGain.gain.setTargetAtTime(enabled ? 0.14 : 0.0001, now, 0.06);
    }
  }

  public loadMock(duration: number, bpm = 76, chords?: number[][]): void {
    this.teardownAudio();
    this.mode = 'mock';
    this.duration = Math.max(1, duration);
    this.bpm = bpm;
    if (chords && chords.length > 0) this.chords = chords;
    this.playing = false;
    this.currentSec = 0;
    this.anchorMediaSec = 0;
    this.anchorPerfMs = performance.now();
    this.lastChordStep = -1;
    this.lastBeatStep = -1;
  }

  public loadExternal(durationSec: number, initialPositionSec = 0, isPlaying = false): void {
    this.teardownAudio();
    this.mode = 'external';
    this.duration = Math.max(1, durationSec || 180);
    this.playing = isPlaying;
    this.currentSec = Math.max(0, initialPositionSec);
    this.anchorMediaSec = this.currentSec;
    this.anchorPerfMs = performance.now();
  }

  /**
   * Phase-locks the smooth 144Hz local clock to incoming Windows SMTC snapshots.
   */
  public syncExternal(positionSec: number, isPlaying: boolean, durationSec: number): void {
    if (this.mode !== 'external') {
      this.loadExternal(durationSec, positionSec, isPlaying);
      return;
    }

    const nowMs = performance.now();
    if (durationSec > 1) {
      this.duration = durationSec;
    }

    const predicted = this.playing
      ? this.anchorMediaSec + (nowMs - this.anchorPerfMs) * 0.001
      : this.currentSec;
    const drift = positionSec - predicted;

    if (!isPlaying || !this.playing || Math.abs(drift) > 0.48) {
      // Immediate snap on play/pause state switch or user seek
      this.anchorMediaSec = Math.max(0, positionSec);
      this.anchorPerfMs = nowMs;
      this.currentSec = this.anchorMediaSec;
    } else {
      // Gentle phase lock to eliminate visible jitter while staying tight with Apple Music
      const corrected = predicted + drift * 0.28;
      this.anchorMediaSec = Math.max(0, corrected);
      this.anchorPerfMs = nowMs;
      this.currentSec = this.anchorMediaSec;
    }

    this.playing = isPlaying;
  }

  public loadAudio(objectUrl: string, fallbackDuration = 180): Promise<number> {
    this.teardownAudio();
    this.mode = 'audio';
    this.playing = false;
    this.currentSec = 0;
    this.anchorMediaSec = 0;
    this.anchorPerfMs = performance.now();

    const audio = new Audio();
    audio.src = objectUrl;
    audio.preload = 'auto';
    audio.crossOrigin = 'anonymous';
    audio.addEventListener('ended', () => {
      this.playing = false;
      this.currentSec = this.duration;
      this.onEndedCb?.();
    });
    this.audioEl = audio;

    return new Promise((resolve) => {
      const done = () => {
        const d = Number.isFinite(audio.duration) && audio.duration > 0 ? audio.duration : fallbackDuration;
        this.duration = d;
        resolve(d);
      };
      audio.addEventListener('loadedmetadata', done, { once: true });
      audio.addEventListener(
        'error',
        () => {
          this.duration = fallbackDuration;
          resolve(fallbackDuration);
        },
        { once: true }
      );
    });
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
    this.masterGain.gain.value = this.synthEnabled ? 0.14 : 0.0001;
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
    if (this.mode === 'external') {
      this.playing = true;
      this.anchorPerfMs = performance.now();
      this.anchorMediaSec = this.currentSec;
      return;
    }
    if (this.currentSec >= this.duration - 0.05) {
      this.seek(0);
    }
    this.playing = true;
    this.anchorPerfMs = performance.now();
    this.anchorMediaSec = this.currentSec;

    if (this.mode === 'audio' && this.audioEl) {
      this.audioEl.currentTime = this.currentSec;
      void this.audioEl.play().catch(() => {
        this.playing = false;
      });
    } else {
      this.ensureSynthContext();
      this.lastChordStep = -1;
      this.lastBeatStep = -1;
    }
  }

  public pause(): void {
    if (!this.playing) return;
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
    this.currentSec = clamped;
    this.anchorMediaSec = clamped;
    this.anchorPerfMs = performance.now();
    this.lastChordStep = -1;
    this.lastBeatStep = -1;
    if (this.mode === 'audio' && this.audioEl) {
      this.audioEl.currentTime = clamped;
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

  /**
   * Raw media playback time (used for progress bar display).
   */
  public getRawTime(nowPerfMs = performance.now()): number {
    if (!this.playing) return this.currentSec;

    if (this.mode === 'external') {
      const elapsed = (nowPerfMs - this.anchorPerfMs) * 0.001;
      const t = Math.max(0, Math.min(this.duration, this.anchorMediaSec + elapsed));
      this.currentSec = t;
      return t;
    }

    if (this.mode === 'audio' && this.audioEl) {
      const predicted = this.anchorMediaSec + (nowPerfMs - this.anchorPerfMs) * 0.001;
      const reported = this.audioEl.currentTime;
      const drift = reported - predicted;

      if (Math.abs(drift) > 0.14) {
        this.anchorMediaSec = reported;
        this.anchorPerfMs = nowPerfMs;
        this.currentSec = reported;
      } else {
        const corrected = predicted + drift * 0.08;
        this.anchorMediaSec = corrected;
        this.anchorPerfMs = nowPerfMs;
        this.currentSec = Math.max(0, Math.min(this.duration, corrected));
      }
      return this.currentSec;
    }

    const elapsed = (nowPerfMs - this.anchorPerfMs) * 0.001;
    const t = this.anchorMediaSec + elapsed;
    if (t >= this.duration) {
      this.currentSec = this.duration;
      this.playing = false;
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
  public getTime(nowPerfMs = performance.now()): number {
    return Math.max(0, this.getRawTime(nowPerfMs) + this.timeOffsetSec);
  }

  private teardownAudio(): void {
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
