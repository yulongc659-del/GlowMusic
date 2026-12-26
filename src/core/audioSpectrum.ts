/**
 * 全频谱三段背景律动分析核心（与 iOS Metal 引擎保持同源数学流水线）：
 * - 三分频：Bass (20–300 Hz) / Mid (300–3500 Hz) / Hi (3500–24000 Hz)
 * - 4 帧加权滑窗 FIR：[0.1, 0.2, 0.3, 0.4]
 * - 60Hz 归一化分频段非对称峰值保持衰减：Bass /50、Mid /100、Hi /1000 + 0.5 EMA
 * - Perlin 五次 smootherstep 输出曲线：x³(6x² - 15x + 10)
 */

export interface AudioSpectrumBands {
  bass: number;
  mid: number;
  hi: number;
  isLive: boolean;
}

export const ZERO_AUDIO_BANDS: AudioSpectrumBands = {
  bass: 0,
  mid: 0,
  hi: 0,
  isLive: false,
};

export function quinticSmootherstep(value: number): number {
  const x = Math.max(0, Math.min(1, Number.isFinite(value) ? value : 0));
  return x * x * x * (x * (6 * x - 15) + 10);
}

function normalizeBandRms(rms: number, refRms: number, floorRms = 0.0018): number {
  if (!(rms > floorRms)) return 0;
  const active = (rms - floorRms) / Math.max(1e-6, refRms - floorRms);
  return Math.max(0, Math.min(1, Math.pow(active, 0.72)));
}

/**
 * 从 Web Audio `AnalyserNode.getFloatFrequencyData()`（单位 dBFS）提取精确三频段能量 [0..1]：
 * - 利用 Parseval 能量守恒对各频段内所有 FFT 频点线性功率求和再开方，无 8-bit 量化损失；
 * - 对高频段（3500–24000 Hz）做粉红噪声斜率补偿，使镲片与空气感能自然拉起色彩饱和度。
 */
export function extractThreeBandsFromFloatSpectrum(
  freqDb: Float32Array,
  sampleRate: number,
  fftSize: number
): AudioSpectrumBands {
  if (!freqDb.length || !(sampleRate >= 8000) || !(fftSize >= 64)) {
    return ZERO_AUDIO_BANDS;
  }
  const binHz = sampleRate / fftSize;
  const maxBin = freqDb.length - 1;

  const bassStart = Math.max(1, Math.floor(20 / binHz));
  const bassEnd = Math.min(maxBin, Math.floor(300 / binHz));
  const midStart = Math.max(bassEnd + 1, Math.floor(300 / binHz));
  const midEnd = Math.min(maxBin, Math.floor(3500 / binHz));
  const hiStart = Math.max(midEnd + 1, Math.floor(3500 / binHz));
  const hiEnd = Math.min(maxBin, Math.floor(24000 / binHz));

  let bassPower = 0;
  let midPower = 0;
  let hiPower = 0;

  for (let i = bassStart; i <= bassEnd; i++) {
    const db = freqDb[i];
    if (db > -95 && Number.isFinite(db)) bassPower += Math.pow(10, db * 0.1);
  }
  for (let i = midStart; i <= midEnd; i++) {
    const db = freqDb[i];
    if (db > -95 && Number.isFinite(db)) midPower += Math.pow(10, db * 0.1);
  }
  for (let i = hiStart; i <= hiEnd; i++) {
    const db = freqDb[i];
    if (db > -95 && Number.isFinite(db)) hiPower += Math.pow(10, db * 0.1);
  }

  return {
    bass: normalizeBandRms(Math.sqrt(bassPower), 0.30),
    mid: normalizeBandRms(Math.sqrt(midPower), 0.26),
    hi: normalizeBandRms(Math.sqrt(hiPower), 0.14),
    isLive: true,
  };
}

export class SpectrumReactivityProcessor {
  private recentBass: [number, number, number, number] = [0, 0, 0, 0];
  private recentMid: [number, number, number, number] = [0, 0, 0, 0];
  private recentHi: [number, number, number, number] = [0, 0, 0, 0];

  private peakBass = 0;
  private peakMid = 0;
  private peakHi = 0;

  private rawBass = 0;
  private rawMid = 0;
  private rawHi = 0;

  private readonly output: AudioSpectrumBands = { bass: 0, mid: 0, hi: 0, isLive: false };

  public reset(): void {
    this.recentBass = [0, 0, 0, 0];
    this.recentMid = [0, 0, 0, 0];
    this.recentHi = [0, 0, 0, 0];
    this.peakBass = 0;
    this.peakMid = 0;
    this.peakHi = 0;
    this.rawBass = 0;
    this.rawMid = 0;
    this.rawHi = 0;
    this.output.bass = 0;
    this.output.mid = 0;
    this.output.hi = 0;
    this.output.isLive = false;
  }

  private static pushRamp4(buf: [number, number, number, number], value: number): number {
    buf[0] = buf[1];
    buf[1] = buf[2];
    buf[2] = buf[3];
    buf[3] = value;
    return buf[0] * 0.1 + buf[1] * 0.2 + buf[2] * 0.3 + buf[3] * 0.4;
  }

  public step(dtSec: number, incoming: AudioSpectrumBands | null, isPlaying: boolean): AudioSpectrumBands {
    const safeDt = Math.max(0.001, Math.min(0.05, Number.isFinite(dtSec) ? dtSec : 1 / 60));
    const frames60 = Math.max(0.06, Math.min(3.0, safeDt * 60));

    if (isPlaying && incoming && incoming.isLive) {
      const wBass = SpectrumReactivityProcessor.pushRamp4(this.recentBass, incoming.bass);
      const wMid = SpectrumReactivityProcessor.pushRamp4(this.recentMid, incoming.mid);
      const wHi = SpectrumReactivityProcessor.pushRamp4(this.recentHi, incoming.hi);

      this.peakBass = Math.max(this.peakBass * Math.pow(49 / 50, frames60), wBass);
      this.peakMid = Math.max(this.peakMid * Math.pow(99 / 100, frames60), wMid);
      this.peakHi = Math.max(this.peakHi * Math.pow(999 / 1000, frames60), wHi);

      const followAlpha = 1 - Math.pow(0.5, frames60);
      this.rawBass += (this.peakBass - this.rawBass) * followAlpha;
      this.rawMid += (this.peakMid - this.rawMid) * followAlpha;
      this.rawHi += (this.peakHi - this.rawHi) * followAlpha;
      this.output.isLive = true;
    } else {
      const settle = Math.exp(-6.0 * safeDt);
      this.peakBass *= settle;
      this.peakMid *= settle;
      this.peakHi *= settle;
      this.rawBass *= settle;
      this.rawMid *= settle;
      this.rawHi *= settle;
      if (this.peakBass < 0.0005) this.peakBass = 0;
      if (this.peakMid < 0.0005) this.peakMid = 0;
      if (this.peakHi < 0.0005) this.peakHi = 0;
      if (this.rawBass < 0.0005) this.rawBass = 0;
      if (this.rawMid < 0.0005) this.rawMid = 0;
      if (this.rawHi < 0.0005) this.rawHi = 0;
      this.output.isLive = false;
    }

    this.output.bass = quinticSmootherstep(this.rawBass);
    this.output.mid = quinticSmootherstep(this.rawMid);
    this.output.hi = quinticSmootherstep(this.rawHi);
    return this.output;
  }
}
