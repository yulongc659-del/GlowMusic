import type { EngineConfig } from '../core/config';
import { FALLBACK_PALETTE } from '../core/colorExtractor';
import {
  computeUnitCursor,
  describeLongNoteUnit,
  resolveLineLongNoteUnits,
  sampleCharLongNote,
  type LongNoteGlyph,
  type LongNoteUnit,
  type UnitDiagnostic,
} from '../core/engine/longNote';
import type { CascadeSpringScrollEngine, LineSpringState } from '../core/engine/physics';
import type { ExtractedPalette, LyricLine, LyricSyllable, RGBColor } from '../core/lyrics/types';
import { GLYPH_FONT_FAMILY, GlyphAtlasGL, type GlyphMetric, type GlyphRequest } from './GlyphAtlasGL';

import fullVertSrc from './shaders/fullscreen.vert.glsl?raw';
import fluidFragSrc from './shaders/fluid.frag.glsl?raw';
import glyphVertSrc from './shaders/glyph.vert.glsl?raw';
import glyphFragSrc from './shaders/glyph.frag.glsl?raw';
import downFragSrc from './shaders/kawaseDown.frag.glsl?raw';
import upFragSrc from './shaders/kawaseUp.frag.glsl?raw';
import bloomCompFragSrc from './shaders/bloomComposite.frag.glsl?raw';
import { buildLyricSweep, updateLyricSweep, type LyricSweep, type SweepSpan } from './lyricSweep';

interface LaidOutChar {
  char: string;
  /** Exact kerning-preserved X offset via measureText(word.slice(0, k)) */
  offsetX: number;
  advance: number;
  startTime: number;
  endTime: number;
  indexInSyllable: number;
}

interface LaidOutSyllable {
  syl: LyricSyllable;
  x: number;
  rowY: number;
  sweepOffsetX: number;
  firstSweepGlyph: number;
  width: number;
  spaceWidth: number;
  chars: LaidOutChar[];
}

interface LaidOutTransChar {
  char: string;
  x: number;
  y: number;
}

interface LaidOutLine {
  line: LyricLine;
  fontSize: number;
  fontWeight: number;
  lineHeight: number;
  isBacking: boolean;
  docY: number;
  height: number;
  syllables: LaidOutSyllable[];
  sweep: LyricSweep;
  transFontSize: number;
  transChars: LaidOutTransChar[];
  longNoteGlyphs: Map<string, LongNoteGlyph[]>;
  unitList: LongNoteUnit[];
}

interface MipTarget {
  fbo: WebGLFramebuffer;
  tex: WebGLTexture;
  width: number;
  height: number;
}

export interface RenderTelemetry {
  fps: number;
  activeLineIndex: number;
  activeBloomCount: number;
  bloomSkipped: boolean;
  isBrowsing: boolean;
  diagnostics: UnitDiagnostic[];
}

export interface LyricStageLayout {
  /** Horizontal start X of the lyric column in CSS px (default: 0) */
  contentLeftPx: number;
  /** Width of the lyric column in CSS px (default: full canvas cssWidth) */
  contentWidthPx: number;
  /** Optional normalized vertical fade mask overrides [0..1] */
  edgeTopStart?: number;
  edgeTopSolid?: number;
  edgeBotSolid?: number;
  edgeBotEnd?: number;
  /** Whether to render translation subtitles (default: true) */
  showTranslation?: boolean;
  /** Widescreen dual-pane typography: larger airy font sizes & generous line gaps */
  widescreen?: boolean;
}

const FLOATS_PER_INSTANCE = 16; // aRect(4) + aUvRect(4) + aAnim(4) + aSweep(4)
const MAX_INSTANCES = 4096;
const DOF_PX_PER_LEVEL = 2.4;
const EDGE_BLUR_MARGIN = 0.08;
const MIN_EDGE_FADE_SPAN = 0.0001;

function clamp01(value: number): number {
  return Math.min(1, Math.max(0, value));
}

function edgeMaskPosition(override: number | undefined, fallback: number): number {
  return override === undefined || Number.isNaN(override) ? fallback : clamp01(override);
}

function compileProgram(gl: WebGL2RenderingContext, vsSrc: string, fsSrc: string): WebGLProgram {
  const compile = (type: number, src: string) => {
    const sh = gl.createShader(type)!;
    gl.shaderSource(sh, src);
    gl.compileShader(sh);
    if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
      const log = gl.getShaderInfoLog(sh);
      gl.deleteShader(sh);
      throw new Error(`LyricEngineGL shader error: ${log}`);
    }
    return sh;
  };
  const vs = compile(gl.VERTEX_SHADER, vsSrc);
  const fs = compile(gl.FRAGMENT_SHADER, fsSrc);
  const prog = gl.createProgram()!;
  gl.attachShader(prog, vs);
  gl.attachShader(prog, fs);
  gl.linkProgram(prog);
  gl.deleteShader(vs);
  gl.deleteShader(fs);
  if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
    throw new Error(`LyricEngineGL link error: ${gl.getProgramInfoLog(prog)}`);
  }
  return prog;
}

function createLinearTex(gl: WebGL2RenderingContext, w: number, h: number): WebGLTexture {
  const tex = gl.createTexture()!;
  gl.bindTexture(gl.TEXTURE_2D, tex);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, w, h, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
  return tex;
}

/**
 * Unified Single-Canvas WebGL2 Renderer:
 *  - Fluid Mesh Background + Instanced GPU Glyph Atlas + Pre-baked 3-Level DOF Blur
 *    + Direct GPU Emissive FBO -> 4-Level Dual-Kawase Optical Bloom -> Additive Composite.
 *  - ZERO ctx.fillText() and ZERO texImage2D(canvas) during requestAnimationFrame!
 *  - 100% floating-point glyph geometry eliminates DirectWrite sub-pixel hinting jitter.
 */
export class LyricEngineGL {
  private gl: WebGL2RenderingContext;
  private atlas: GlyphAtlasGL;
  private measureCtx: CanvasRenderingContext2D;

  // Programs
  private fluidProg: WebGLProgram;
  private glyphProg: WebGLProgram;
  private downProg: WebGLProgram;
  private upProg: WebGLProgram;
  private bloomCompProg: WebGLProgram;

  // VAOs / VBOs
  private fullscreenVao: WebGLVertexArrayObject;
  private glyphVao: WebGLVertexArrayObject;
  private quadVbo: WebGLBuffer;
  private instanceVbo: WebGLBuffer;

  // Pre-allocated dynamic CPU instance arrays (zero GC pressure per frame)
  private mainInstances = new Float32Array(MAX_INSTANCES * FLOATS_PER_INSTANCE);
  private emissiveInstances = new Float32Array(MAX_INSTANCES * FLOATS_PER_INSTANCE);

  // Uniforms: Fluid
  private uFluidTime: WebGLUniformLocation | null;
  private uFluidRes: WebGLUniformLocation | null;
  private uFluidColors: WebGLUniformLocation | null;
  private uFluidScrim: WebGLUniformLocation | null;

  // Uniforms: Glyph
  private uGlyphViewport: WebGLUniformLocation | null;
  private uGlyphAtlas0: WebGLUniformLocation | null;
  private uGlyphAtlas1: WebGLUniformLocation | null;
  private uGlyphAtlas2: WebGLUniformLocation | null;
  private uGlyphAtlas3: WebGLUniformLocation | null;
  private uGlyphEdgeMask: WebGLUniformLocation | null;

  // Uniforms: Kawase & Bloom Composite
  private uDownTex: WebGLUniformLocation | null;
  private uDownHalfPixel: WebGLUniformLocation | null;
  private uDownOffset: WebGLUniformLocation | null;

  private uUpTex: WebGLUniformLocation | null;
  private uUpHalfPixel: WebGLUniformLocation | null;
  private uUpOffset: WebGLUniformLocation | null;

  private uCompTight: WebGLUniformLocation | null;
  private uCompWide: WebGLUniformLocation | null;
  private uCompIntensity: WebGLUniformLocation | null;
  private uCompHighlight: WebGLUniformLocation | null;
  private uCompTintMix: WebGLUniformLocation | null;
  private uCompEdgeMask: WebGLUniformLocation | null;

  // GPU Bloom FBO chain (runs strictly GPU-to-GPU)
  private emissiveTarget: MipTarget | null = null;
  private downMips: MipTarget[] = [];
  private upMips: MipTarget[] = [];

  // Palette smooth transition state
  private currentColors: RGBColor[] = FALLBACK_PALETTE.colors.map((c) => [...c]);
  private targetColors: RGBColor[] = FALLBACK_PALETTE.colors.map((c) => [...c]);
  private currentHighlight: RGBColor = [...FALLBACK_PALETTE.highlightColor];
  private targetHighlight: RGBColor = [...FALLBACK_PALETTE.highlightColor];
  private colorUniformBuf = new Float32Array(18);

  // Viewport & Layout state
  private cssWidth = 402;
  private cssHeight = 874;
  private dpr = 2;
  private fbWidth = 804;
  private fbHeight = 1748;
  private stageLayout: LyricStageLayout | null = null;
  private contentLeftPx = 0;
  private contentWidthPx = this.cssWidth;

  private get paddingX(): number {
    return Math.min(Math.max(22, this.contentWidthPx * 0.072), this.contentWidthPx * 0.25);
  }

  private lines: LyricLine[] = [];
  private laidOut: LaidOutLine[] = [];
  private lineDocYs: number[] = [];
  private totalContentHeight = 0;

  private cachedLongNoteSig = '';

  constructor(canvas: HTMLCanvasElement) {
    const gl = canvas.getContext('webgl2', {
      alpha: false,
      antialias: false,
      depth: false,
      stencil: false,
      powerPreference: 'high-performance',
    });
    if (!gl) throw new Error('WebGL2 context unavailable');
    this.gl = gl;

    const scratch = document.createElement('canvas');
    scratch.width = 16;
    scratch.height = 16;
    this.measureCtx = scratch.getContext('2d')!;

    this.atlas = new GlyphAtlasGL(gl);

    this.fluidProg = compileProgram(gl, fullVertSrc, fluidFragSrc);
    this.glyphProg = compileProgram(gl, glyphVertSrc, glyphFragSrc);
    this.downProg = compileProgram(gl, fullVertSrc, downFragSrc);
    this.upProg = compileProgram(gl, fullVertSrc, upFragSrc);
    this.bloomCompProg = compileProgram(gl, fullVertSrc, bloomCompFragSrc);

    this.fullscreenVao = gl.createVertexArray()!;
    this.glyphVao = gl.createVertexArray()!;

    // Static unit quad (2 triangles)
    const quadVerts = new Float32Array([0, 0, 1, 0, 0, 1, 1, 0, 1, 1, 0, 1]);
    this.quadVbo = gl.createBuffer()!;
    this.instanceVbo = gl.createBuffer()!;

    gl.bindVertexArray(this.glyphVao);

    gl.bindBuffer(gl.ARRAY_BUFFER, this.quadVbo);
    gl.bufferData(gl.ARRAY_BUFFER, quadVerts, gl.STATIC_DRAW);
    gl.enableVertexAttribArray(0);
    gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);

    gl.bindBuffer(gl.ARRAY_BUFFER, this.instanceVbo);
    gl.bufferData(gl.ARRAY_BUFFER, MAX_INSTANCES * FLOATS_PER_INSTANCE * 4, gl.DYNAMIC_DRAW);

    const stride = FLOATS_PER_INSTANCE * 4;
    for (let loc = 1; loc <= 4; loc++) {
      gl.enableVertexAttribArray(loc);
      gl.vertexAttribPointer(loc, 4, gl.FLOAT, false, stride, (loc - 1) * 16);
      gl.vertexAttribDivisor(loc, 1);
    }

    gl.bindVertexArray(null);

    // Cache uniform locations
    this.uFluidTime = gl.getUniformLocation(this.fluidProg, 'uTime');
    this.uFluidRes = gl.getUniformLocation(this.fluidProg, 'uResolution');
    this.uFluidColors = gl.getUniformLocation(this.fluidProg, 'uColors[0]');
    this.uFluidScrim = gl.getUniformLocation(this.fluidProg, 'uScrimStrength');

    this.uGlyphViewport = gl.getUniformLocation(this.glyphProg, 'uViewport');
    this.uGlyphAtlas0 = gl.getUniformLocation(this.glyphProg, 'uAtlas0');
    this.uGlyphAtlas1 = gl.getUniformLocation(this.glyphProg, 'uAtlas1');
    this.uGlyphAtlas2 = gl.getUniformLocation(this.glyphProg, 'uAtlas2');
    this.uGlyphAtlas3 = gl.getUniformLocation(this.glyphProg, 'uAtlas3');
    this.uGlyphEdgeMask = gl.getUniformLocation(this.glyphProg, 'uEdgeMask');

    this.uDownTex = gl.getUniformLocation(this.downProg, 'uTexture');
    this.uDownHalfPixel = gl.getUniformLocation(this.downProg, 'uHalfPixel');
    this.uDownOffset = gl.getUniformLocation(this.downProg, 'uOffset');

    this.uUpTex = gl.getUniformLocation(this.upProg, 'uTexture');
    this.uUpHalfPixel = gl.getUniformLocation(this.upProg, 'uHalfPixel');
    this.uUpOffset = gl.getUniformLocation(this.upProg, 'uOffset');

    this.uCompTight = gl.getUniformLocation(this.bloomCompProg, 'uBloomTight');
    this.uCompWide = gl.getUniformLocation(this.bloomCompProg, 'uBloomWide');
    this.uCompIntensity = gl.getUniformLocation(this.bloomCompProg, 'uIntensity');
    this.uCompHighlight = gl.getUniformLocation(this.bloomCompProg, 'uHighlightColor');
    this.uCompTintMix = gl.getUniformLocation(this.bloomCompProg, 'uTintMix');
    this.uCompEdgeMask = gl.getUniformLocation(this.bloomCompProg, 'uEdgeMask');
  }

  public setPalette(palette: ExtractedPalette, immediate = false): void {
    this.targetColors = palette.colors.map((c) => [...c]);
    this.targetHighlight = [...palette.highlightColor];
    if (immediate) {
      this.currentColors = palette.colors.map((c) => [...c]);
      this.currentHighlight = [...palette.highlightColor];
    }
  }

  public getLineDocYs(): number[] {
    return this.lineDocYs;
  }

  public getTotalContentHeight(): number {
    return this.totalContentHeight;
  }

  public getLineDiagnostics(lineIndex: number): UnitDiagnostic[] {
    const item = this.laidOut[lineIndex];
    if (!item) return [];
    return item.unitList.map(describeLongNoteUnit);
  }

  public setStageLayout(layout: LyricStageLayout | null, config: EngineConfig): boolean {
    const prevLeft = this.contentLeftPx;
    const prevWidth = this.contentWidthPx;
    const prevWidescreen = this.stageLayout?.widescreen ?? false;
    const prevShowTranslation = this.stageLayout?.showTranslation ?? true;

    this.stageLayout = layout ? { ...layout } : null;
    this.updateContentBounds();
    const changed =
      prevLeft !== this.contentLeftPx || prevWidth !== this.contentWidthPx ||
      prevWidescreen !== (layout?.widescreen ?? false) ||
      prevShowTranslation !== (layout?.showTranslation ?? true);
    if (changed) this.relayout(config);
    return changed;
  }

  private updateContentBounds(): void {
    const left = this.stageLayout?.contentLeftPx ?? 0;
    const width = this.stageLayout?.contentWidthPx ?? this.cssWidth;
    this.contentLeftPx = Math.max(0, Math.min(this.cssWidth, Number.isNaN(left) ? 0 : left));
    const availableWidth = this.cssWidth - this.contentLeftPx;
    this.contentWidthPx = Math.max(0, Math.min(availableWidth, Number.isNaN(width) ? availableWidth : width));
  }

  public resize(cssWidth: number, cssHeight: number, config: EngineConfig): boolean {
    const gl = this.gl;
    const dpr = Math.min(window.devicePixelRatio || 1, 2.5);
    const w = Math.max(240, cssWidth);
    const h = Math.max(320, cssHeight);
    const fbW = Math.max(2, Math.round(w * dpr));
    const fbH = Math.max(2, Math.round(h * dpr));

    const layoutChanged = Math.abs(w - this.cssWidth) > 0.5 || Math.abs(h - this.cssHeight) > 0.5;
    const fbChanged = fbW !== this.fbWidth || fbH !== this.fbHeight || !this.emissiveTarget;

    if (!layoutChanged && !fbChanged) return false;

    this.cssWidth = w;
    this.cssHeight = h;
    this.dpr = dpr;
    this.fbWidth = fbW;
    this.fbHeight = fbH;
    this.updateContentBounds();

    gl.canvas.width = fbW;
    gl.canvas.height = fbH;

    if (fbChanged) {
      this.rebuildBloomTargets(Math.max(4, Math.round(w * 0.6)), Math.max(4, Math.round(h * 0.6)));
    }

    if (layoutChanged && this.lines.length > 0) {
      this.relayout(config);
    }

    return layoutChanged || fbChanged;
  }

  private rebuildBloomTargets(emW: number, emH: number): void {
    const gl = this.gl;
    this.destroyBloomTargets();

    const make = (w: number, h: number): MipTarget => {
      const tex = createLinearTex(gl, w, h);
      const fbo = gl.createFramebuffer()!;
      gl.bindFramebuffer(gl.FRAMEBUFFER, fbo);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0);
      gl.bindFramebuffer(gl.FRAMEBUFFER, null);
      return { fbo, tex, width: w, height: h };
    };

    this.emissiveTarget = make(emW, emH);

    let w = emW;
    let h = emH;
    for (let i = 0; i < 4; i++) {
      w = Math.max(2, Math.floor(w * 0.5));
      h = Math.max(2, Math.floor(h * 0.5));
      this.downMips.push(make(w, h));
    }

    const upSizes: [number, number][] = [
      [this.downMips[2].width, this.downMips[2].height],
      [this.downMips[1].width, this.downMips[1].height],
      [this.downMips[0].width, this.downMips[0].height],
      [emW, emH],
    ];
    for (const [uw, uh] of upSizes) {
      this.upMips.push(make(uw, uh));
    }
  }

  private destroyBloomTargets(): void {
    const gl = this.gl;
    const all = [
      ...(this.emissiveTarget ? [this.emissiveTarget] : []),
      ...this.downMips,
      ...this.upMips,
    ];
    for (const t of all) {
      gl.deleteFramebuffer(t.fbo);
      gl.deleteTexture(t.tex);
    }
    this.emissiveTarget = null;
    this.downMips = [];
    this.upMips = [];
  }

  public setLines(lines: LyricLine[], config: EngineConfig): void {
    this.lines = lines;
    this.relayout(config);
  }

  public syncLongNoteConfig(config: EngineConfig): boolean {
    const sig = `${config.zhTriggerMode}|${config.zhBaseDurationSec.toFixed(3)}|${config.zhStepDurationSec.toFixed(3)}|${config.enWordDurationSec.toFixed(3)}`;
    if (sig === this.cachedLongNoteSig) return false;
    this.cachedLongNoteSig = sig;
    for (const item of this.laidOut) {
      const resolved = resolveLineLongNoteUnits(item.line, config);
      item.longNoteGlyphs = resolved.map;
      item.unitList = resolved.list;
    }
    return true;
  }

  /**
   * Computes exact kerning positions using measureText(word.slice(0, k))
   * and builds the static GPU Glyph Atlas ONCE.
   */
  public relayout(config: EngineConfig): void {
    const ctx = this.measureCtx;
    const contentWidth = this.contentWidthPx;
    const paddingX = this.paddingX;
    const leadX = this.contentLeftPx + paddingX;
    const backingX = this.contentLeftPx + contentWidth - paddingX;
    const maxLineWidth = contentWidth - paddingX * 2;
    const widescreen = this.stageLayout?.widescreen ?? false;
    const showTranslation = this.stageLayout?.showTranslation ?? true;

    const leadFontSize = widescreen
      ? Math.round(Math.min(44, Math.max(34, contentWidth * 0.058)))
      : contentWidth < 360 ? 28 : 33;
    const backingFontSize = widescreen
      ? Math.round(leadFontSize * 0.68)
      : contentWidth < 360 ? 19 : 22;
    const transFontSize = widescreen ? Math.round(Math.min(20, Math.max(16, leadFontSize * 0.46))) : 16;
    const transLineHeight = widescreen ? Math.ceil(transFontSize * 1.3) : 21;

    this.cachedLongNoteSig = `${config.zhTriggerMode}|${config.zhBaseDurationSec.toFixed(3)}|${config.zhStepDurationSec.toFixed(3)}|${config.enWordDurationSec.toFixed(3)}`;

    const glyphRequests: GlyphRequest[] = [];
    const results: LaidOutLine[] = [];
    const docYs: number[] = [];
    let cursorY = 12;

    for (const line of this.lines) {
      const isBacking = line.role === 'backing';
      const fontSize = isBacking ? backingFontSize : leadFontSize;
      const fontWeight = 700;
      const lineHeight = fontSize * (isBacking ? 1.24 : 1.18);
      const maxWidthForLine = isBacking ? maxLineWidth * 0.86 : maxLineWidth;

      ctx.font = `${fontWeight} ${fontSize}px ${GLYPH_FONT_FAMILY}`;
      const spaceWidth = ctx.measureText(' ').width;

      interface TempRow {
        items: { syl: LyricSyllable; width: number; trailSpace: number; chars: LaidOutChar[] }[];
        totalWidth: number;
      }

      const rows: TempRow[] = [];
      let currentRow: TempRow = { items: [], totalWidth: 0 };

      for (let sIdx = 0; sIdx < line.syllables.length; sIdx++) {
        const syl = line.syllables[sIdx];
        const wordW = ctx.measureText(syl.text).width;
        const trail = syl.hasTrailingSpace && sIdx < line.syllables.length - 1 ? spaceWidth : 0;

        const graphemes = Array.from(syl.text);
        const chars: LaidOutChar[] = [];
        const sylDur = Math.max(0.04, syl.endTime - syl.startTime);

        for (let k = 0; k < graphemes.length; k++) {
          const ch = graphemes[k];
          glyphRequests.push({ char: ch, fontSize, fontWeight });

          // Exact kerning via full-word prefix width
          const prefixW = k === 0 ? 0 : ctx.measureText(graphemes.slice(0, k).join('')).width;
          const nextPrefixW =
            k === graphemes.length - 1
              ? wordW
              : ctx.measureText(graphemes.slice(0, k + 1).join('')).width;
          const advance = Math.max(1, nextPrefixW - prefixW);

          // Proportional time interpolation across character advances inside multi-char words
          const fracStart = wordW > 0 ? prefixW / wordW : k / graphemes.length;
          const fracEnd = wordW > 0 ? nextPrefixW / wordW : (k + 1) / graphemes.length;

          chars.push({
            char: ch,
            offsetX: prefixW,
            advance,
            startTime: syl.startTime + sylDur * fracStart,
            endTime: syl.startTime + sylDur * fracEnd,
            indexInSyllable: k,
          });
        }

        if (currentRow.items.length > 0 && currentRow.totalWidth + wordW > maxWidthForLine) {
          rows.push(currentRow);
          currentRow = { items: [], totalWidth: 0 };
        }

        currentRow.items.push({ syl, width: wordW, trailSpace: trail, chars });
        currentRow.totalWidth += wordW + trail;
      }

      if (currentRow.items.length > 0) {
        const last = currentRow.items[currentRow.items.length - 1];
        currentRow.totalWidth -= last.trailSpace;
        last.trailSpace = 0;
        rows.push(currentRow);
      }

      const syllables: LaidOutSyllable[] = [];
      const sweepSpans: SweepSpan[] = [];
      let readingX = 0;
      rows.forEach((row, rIdx) => {
        const baselineY = rIdx * lineHeight + fontSize * 0.88;
        const rowInkWidth = row.totalWidth - (row.items.at(-1)?.trailSpace ?? 0);
        let x = isBacking ? backingX - rowInkWidth : leadX;
        // Consecutive wrapped rows share one reading coordinate, regardless of their visual alignment.
        const sweepOffsetX = readingX - x;
        for (const item of row.items) {
          syllables.push({
            syl: item.syl,
            x,
            rowY: baselineY,
            sweepOffsetX,
            firstSweepGlyph: sweepSpans.length,
            width: item.width,
            spaceWidth: item.trailSpace,
            chars: item.chars,
          });
          for (const char of item.chars) {
            const startX = readingX + char.offsetX;
            sweepSpans.push({
              startTime: char.startTime,
              endTime: char.endTime,
              startX,
              endX: startX + char.advance,
            });
          }
          const advance = item.width + item.trailSpace;
          x += advance;
          readingX += advance;
        }
      });

      let lineTotalHeight = Math.max(lineHeight, rows.length * lineHeight);

      // Lay out translation subtitle character-by-character with exact prefix kerning
      const transChars: LaidOutTransChar[] = [];
      if (showTranslation && line.translation) {
        ctx.font = `600 ${transFontSize}px ${GLYPH_FONT_FAMILY}`;
        const wrappedTrans = this.wrapPlainText(ctx, line.translation, maxWidthForLine);
        const transStartY = lineTotalHeight + 6 + transFontSize * 0.85;

        wrappedTrans.forEach((txt, tIdx) => {
          const rowW = ctx.measureText(txt).width;
          const rowX = isBacking ? backingX - rowW : leadX;
          const rowY = transStartY + tIdx * transLineHeight;
          const gs = Array.from(txt);
          for (let k = 0; k < gs.length; k++) {
            const ch = gs[k];
            if (/^\s+$/.test(ch)) continue;
            glyphRequests.push({ char: ch, fontSize: transFontSize, fontWeight: 600 });
            const px = k === 0 ? 0 : ctx.measureText(gs.slice(0, k).join('')).width;
            transChars.push({ char: ch, x: rowX + px, y: rowY });
          }
        });
        lineTotalHeight += 8 + wrappedTrans.length * transLineHeight;
      }

      const resolved = resolveLineLongNoteUnits(line, config);
      results.push({
        line,
        fontSize,
        fontWeight,
        lineHeight,
        isBacking,
        docY: cursorY,
        height: lineTotalHeight,
        syllables,
        sweep: buildLyricSweep(sweepSpans, fontSize),
        transFontSize,
        transChars,
        longNoteGlyphs: resolved.map,
        unitList: resolved.list,
      });
      docYs.push(cursorY);

      const gapAfter = isBacking ? (widescreen ? 26 : 22) : (widescreen ? 42 : 34);
      cursorY += lineTotalHeight + gapAfter;
    }

    this.laidOut = results;
    this.lineDocYs = docYs;
    this.totalContentHeight = cursorY + this.cssHeight * 0.55;

    // Build static High-DPI GPU Glyph Atlas + pre-baked 3-level DOF blur textures ONCE
    this.atlas.build(glyphRequests);
  }

  private wrapPlainText(ctx: CanvasRenderingContext2D, text: string, maxWidth: number): string[] {
    if (ctx.measureText(text).width <= maxWidth) return [text];
    const parts = text.split(/(\s+)/);
    const out: string[] = [];
    let cur = '';
    for (const part of parts) {
      if (ctx.measureText(cur + part).width <= maxWidth) {
        cur += part;
        continue;
      }
      if (cur.trim()) out.push(cur.trim());
      cur = '';
      for (const ch of part.trimStart()) {
        if (cur && ctx.measureText(cur + ch).width > maxWidth) {
          out.push(cur);
          cur = '';
        }
        cur += ch;
      }
    }
    if (cur.trim().length > 0) out.push(cur.trim());
    return out;
  }

  public hitTestLine(
    yInCanvasCss: number,
    springStates: readonly LineSpringState[],
    xInCanvasCss?: number
  ): number {
    if (xInCanvasCss !== undefined &&
      !(xInCanvasCss >= this.contentLeftPx && xInCanvasCss <= this.contentLeftPx + this.contentWidthPx)) {
      return -1;
    }
    for (let i = 0; i < this.laidOut.length; i++) {
      const st = springStates[i];
      if (!st) continue;
      if (yInCanvasCss >= st.y - 10 && yInCanvasCss <= st.y + this.laidOut[i].height + 16) {
        return i;
      }
    }
    return -1;
  }

  public findActiveLineIndex(nowSec: number): number {
    if (this.laidOut.length === 0) return 0;

    let activeLead = -1;
    let activeAny = -1;
    for (let i = 0; i < this.laidOut.length; i++) {
      const l = this.laidOut[i].line;
      if (nowSec >= l.startTime - 0.12 && nowSec <= l.endTime + 0.18) {
        activeAny = i;
        if (l.role === 'lead') activeLead = i;
      }
    }
    if (activeLead !== -1) return activeLead;
    if (activeAny !== -1) return activeAny;

    for (let i = 0; i < this.laidOut.length; i++) {
      if (nowSec < this.laidOut[i].line.startTime) {
        if (this.laidOut[i].line.startTime - nowSec < 0.45) return i;
        return Math.max(0, i - 1);
      }
    }
    return this.laidOut.length - 1;
  }

  private pushInstance(
    buf: Float32Array,
    count: number,
    x: number,
    y: number,
    w: number,
    h: number,
    u0: number,
    v0: number,
    u1: number,
    v1: number,
    sweepEnabled: number,
    baseAlpha: number,
    hiAlpha: number,
    dofLevel: number,
    sweepDistanceLeft: number,
    sweepDistanceRight: number,
    feather: number,
    flags: number
  ): number {
    if (count >= MAX_INSTANCES) return count;
    const o = count * FLOATS_PER_INSTANCE;
    buf[o] = x;
    buf[o + 1] = y;
    buf[o + 2] = w;
    buf[o + 3] = h;
    buf[o + 4] = u0;
    buf[o + 5] = v0;
    buf[o + 6] = u1;
    buf[o + 7] = v1;
    buf[o + 8] = sweepEnabled;
    buf[o + 9] = baseAlpha;
    buf[o + 10] = hiAlpha;
    buf[o + 11] = dofLevel;
    buf[o + 12] = sweepDistanceLeft;
    buf[o + 13] = sweepDistanceRight;
    buf[o + 14] = feather;
    buf[o + 15] = flags;
    return count + 1;
  }

  private emitGlyphQuad(
    buf: Float32Array,
    count: number,
    g: GlyphMetric,
    penX: number,
    baselineY: number,
    charCenterX: number,
    charCenterY: number,
    charScale: number,
    charLiftY: number,
    linePivotX: number,
    linePivotY: number,
    lineScale: number,
    sweepFrontX: number | null,
    baseAlpha: number,
    hiAlpha: number,
    dofLevel: number,
    feather: number,
    flags: number,
    sweepOffsetX = 0
  ): number {
    // Each blend needs the complete footprint of its wider atlas, even at a small blend weight.
    const expandCss = dofLevel <= 0.002 ? 1.5 : dofLevel <= 1 ? 10 : dofLevel <= 2 ? 18 : g.padCss;

    const rawX = penX - g.bearingLeft - expandCss;
    const rawY = baselineY - g.ascent - expandCss;
    const rawW = g.inkWidth + expandCss * 2;
    const rawH = g.inkHeight + expandCss * 2;

    // Apply per-character long-note scale & floating-point liftY around character center
    let x0 = charCenterX + (rawX - charCenterX) * charScale;
    let y0 = charCenterY + charLiftY + (rawY - charCenterY) * charScale;
    let w = rawW * charScale;
    let h = rawH * charScale;

    // Apply per-line scale around line pivot
    if (Math.abs(lineScale - 1.0) > 0.0005) {
      x0 = linePivotX + (x0 - linePivotX) * lineScale;
      y0 = linePivotY + (y0 - linePivotY) * lineScale;
      w *= lineScale;
      h *= lineScale;
    }

    const u0 = Math.max(g.cellU0, g.inkU0 - expandCss * g.uvPerCssX);
    const v0 = Math.max(g.cellV0, g.inkV0 - expandCss * g.uvPerCssY);
    const u1 = Math.min(g.cellU1, g.inkU1 + expandCss * g.uvPerCssX);
    const v1 = Math.min(g.cellV1, g.inkV1 + expandCss * g.uvPerCssY);

    // Sample the mask in layout space, so lift, scale and the emissive quad stay aligned.
    const sweepDistanceLeft = sweepFrontX === null ? 0 : rawX + sweepOffsetX - sweepFrontX;

    return this.pushInstance(
      buf,
      count,
      x0,
      y0,
      w,
      h,
      u0,
      v0,
      u1,
      v1,
      sweepFrontX === null ? 0 : 1,
      baseAlpha,
      hiAlpha,
      dofLevel,
      sweepDistanceLeft,
      sweepDistanceLeft + rawW,
      feather,
      flags
    );
  }

  public renderFrame(params: {
    nowSec: number;
    elapsedPerfSec: number;
    dtSec: number;
    activeLineIndex: number;
    scrollEngine: CascadeSpringScrollEngine;
    config: EngineConfig;
  }): { activeBloomCount: number; bloomSkipped: boolean } {
    const { nowSec, elapsedPerfSec, dtSec, activeLineIndex, scrollEngine, config } = params;
    const gl = this.gl;

    this.syncLongNoteConfig(config);

    // Smooth crossfade palette & highlight color on track switch
    const palAlpha = 1 - Math.exp(-3.4 * Math.min(0.05, Math.max(0.001, dtSec)));
    for (let i = 0; i < 6; i++) {
      for (let c = 0; c < 3; c++) {
        this.currentColors[i][c] += (this.targetColors[i][c] - this.currentColors[i][c]) * palAlpha;
        this.colorUniformBuf[i * 3 + c] = this.currentColors[i][c];
      }
    }
    for (let c = 0; c < 3; c++) {
      this.currentHighlight[c] += (this.targetHighlight[c] - this.currentHighlight[c]) * palAlpha;
    }

    const states = scrollEngine.getStates();
    const isBrowsing = scrollEngine.isBrowsing();

    // Keep smoothstep endpoints distinct, including when a layout disables an edge fade.
    const edgeTopStart = Math.min(1 - MIN_EDGE_FADE_SPAN,
      edgeMaskPosition(this.stageLayout?.edgeTopStart, Math.min(0.13, 92 / this.cssHeight)));
    const edgeTopSolid = Math.max(edgeTopStart + MIN_EDGE_FADE_SPAN,
      edgeMaskPosition(this.stageLayout?.edgeTopSolid, Math.min(0.22, 158 / this.cssHeight)));
    const edgeBotEnd = Math.max(MIN_EDGE_FADE_SPAN,
      edgeMaskPosition(this.stageLayout?.edgeBotEnd, Math.max(0.93, 1 - 50 / this.cssHeight)));
    const edgeBotSolid = Math.min(edgeBotEnd - MIN_EDGE_FADE_SPAN,
      edgeMaskPosition(this.stageLayout?.edgeBotSolid, Math.max(0.79, 1 - 146 / this.cssHeight)));
    const topBlurStart = edgeTopSolid + EDGE_BLUR_MARGIN;
    const botBlurStart = edgeBotSolid - EDGE_BLUR_MARGIN;
    const maxEdgeBlurPx = Math.max(config.maxDofBlurPx * 1.15, 7.5);
    const lineCount = this.contentWidthPx > 0 ? this.laidOut.length : 0;
    const paddingX = this.paddingX;
    const leadX = this.contentLeftPx + paddingX;
    const backingX = this.contentLeftPx + this.contentWidthPx - paddingX;
    const transOpacity = this.stageLayout?.widescreen ? 0.64 : 0.58;

    let mainCount = 0;
    let emissiveCount = 0;

    // 1. Build GPU instance buffers (pure floating-point math, zero DOM/Canvas text calls!)
    // Interlude 3-dot indicator
    if (lineCount > 0) {
      mainCount = this.appendInterludeDots(mainCount, nowSec, elapsedPerfSec, states);
    }

    const bloomEnabled = config.bloomIntensity > 0.005;

    for (let i = 0; i < lineCount; i++) {
      const item = this.laidOut[i];
      const st = states[i];
      if (!st) continue;

      if (st.y + item.height < -90 || st.y > this.cssHeight + 100) continue;

      const line = item.line;
      const linePivotX = item.isBacking ? backingX : leadX;
      const lineCenterY = st.y + item.height * 0.5;
      let edgeBlurPx = 0;
      if (!isBrowsing && i !== activeLineIndex) {
        const yNorm = lineCenterY / this.cssHeight;
        const top = clamp01((topBlurStart - yNorm) / (topBlurStart - edgeTopStart));
        const bottom = clamp01((yNorm - botBlurStart) / (edgeBotEnd - botBlurStart));
        const edge = Math.max(top, bottom);
        edgeBlurPx = edge * edge * (3 - 2 * edge) * maxEdgeBlurPx;
      }
      const effectiveBlur = Math.max(st.blur, edgeBlurPx);
      const dofLevel = Math.max(0, Math.min(3, effectiveBlur / DOF_PX_PER_LEVEL));

      const releaseWindow = Math.max(1.8, config.releaseTailSec * 2.4);
      const isLineNearPlayback =
        i === activeLineIndex ||
        (nowSec >= line.startTime - 0.3 && nowSec <= line.endTime + releaseWindow);
      const lineAlpha = st.opacity;
      const showLongNotes = isLineNearPlayback || isBrowsing || st.blur < DOF_PX_PER_LEVEL * 0.25;

      // The dim part of a glyph follows the continuous focus animation across the
      // sweep handoff. Keep the previous endpoints for pending and fully focused text.
      const baseAlpha = Math.min(0.52 * lineAlpha, 0.17 + 0.17 * lineAlpha);
      const releaseProgress = Math.min(1, Math.max(0, (nowSec - line.endTime) / releaseWindow));
      const releaseFade = releaseProgress ** 2 * (3 - 2 * releaseProgress);
      const focusHold = Math.min(1, Math.max(0, (lineAlpha - 0.76) / 0.24));
      const sweepWeight = 1 - releaseFade * (1 - focusHold);
      const showSweep = nowSec >= item.sweep.startTime && sweepWeight > 0;
      if (showSweep) updateLyricSweep(item.sweep, nowSec);
      const hiAlpha = baseAlpha + (0.99 * lineAlpha - baseAlpha) * sweepWeight;

      const unitCursors = new Map<LongNoteUnit, number>();
      if (showLongNotes) {
        for (const unit of item.unitList) {
          if (unit.isLongNote) unitCursors.set(unit, computeUnitCursor(unit, nowSec));
        }
      }

      for (const s of item.syllables) {
        const glyphEffects = showLongNotes ? item.longNoteGlyphs.get(s.syl.id) : undefined;
        const baseBaselineY = st.y + s.rowY;

        for (const ch of s.chars) {
          const g = this.atlas.get(ch.char, item.fontSize, item.fontWeight);
          if (!g) continue;

          const charPenX = s.x + ch.offsetX;
          const cx = charPenX + ch.advance * 0.5;
          const cy = baseBaselineY - item.fontSize * 0.34;

          let liftY = 0;
          let charScale = 1.0;
          let glowWeight = 0;
          const effect = glyphEffects?.[ch.indexInSyllable];
          if (effect) {
            const sample = sampleCharLongNote(
              effect.unit,
              effect.unitCharIndex,
              ch.startTime,
              ch.endTime,
              nowSec,
              unitCursors.get(effect.unit) ?? 0,
              config
            );
            liftY = sample.liftY;
            charScale = sample.scale;
            glowWeight = sample.glowWeight;
          }

          const sweepFrontX = showSweep
            ? item.sweep.runs[item.sweep.glyphRuns[s.firstSweepGlyph + ch.indexInSyllable]].frontX
            : null;

          mainCount = this.emitGlyphQuad(
            this.mainInstances,
            mainCount,
            g,
            charPenX,
            baseBaselineY,
            cx,
            cy,
            charScale,
            liftY,
            linePivotX,
            lineCenterY,
            st.scale,
            sweepFrontX,
            baseAlpha,
            hiAlpha,
            dofLevel,
            item.sweep.feather,
            0.0,
            s.sweepOffsetX
          );

          // Direct GPU emissive quad for long-note characters (full luminous radiance)
          if (bloomEnabled && glowWeight > 0.006) {
            const emBase = Math.min(1.0, glowWeight * 0.28 * lineAlpha);
            const emHi = Math.min(1.0, glowWeight * (0.28 + 0.68 * sweepWeight) * lineAlpha);
            emissiveCount = this.emitGlyphQuad(
              this.emissiveInstances,
              emissiveCount,
              g,
              charPenX,
              baseBaselineY,
              cx,
              cy,
              charScale * 1.015,
              liftY,
              linePivotX,
              lineCenterY,
              st.scale,
              sweepFrontX,
              emBase,
              emHi,
              0.0,
              item.sweep.feather,
              1.0,
              s.sweepOffsetX
            );
          }
        }
      }

      // Translation subtitle glyphs (rendered with identical GPU DOF & float coords)
      if (item.transChars.length > 0) {
        const transAlpha = transOpacity * lineAlpha;
        for (const tc of item.transChars) {
          const g = this.atlas.get(tc.char, item.transFontSize, 600);
          if (!g) continue;
          const ty = st.y + tc.y;
          mainCount = this.emitGlyphQuad(
            this.mainInstances,
            mainCount,
            g,
            tc.x,
            ty,
            tc.x + g.inkWidth * 0.5,
            ty - 5,
            1.0,
            0,
            linePivotX,
            lineCenterY,
            st.scale,
            null,
            transAlpha,
            transAlpha,
            dofLevel,
            0,
            0.0
          );
        }
      }
    }

    // Slim translucent right-edge browse scrollbar pill
    if (isBrowsing && lineCount > 0 && states.length > 0) {
      mainCount = this.appendBrowseScrollbar(mainCount, states);
    }

    // =========================================================================
    // PASS 1 (Optional — Skipped completely when emissiveCount === 0!):
    // Direct GPU Emissive FBO + 4-Level Dual-Kawase Pyramid
    // =========================================================================
    const bloomSkipped = emissiveCount === 0 || !bloomEnabled || !this.emissiveTarget;
    if (!bloomSkipped && this.emissiveTarget && this.downMips.length === 4) {
      // 1a. Render glowing characters directly into half-res emissive FBO
      gl.bindFramebuffer(gl.FRAMEBUFFER, this.emissiveTarget.fbo);
      gl.viewport(0, 0, this.emissiveTarget.width, this.emissiveTarget.height);
      gl.clearColor(0, 0, 0, 0);
      gl.clear(gl.COLOR_BUFFER_BIT);

      gl.enable(gl.BLEND);
      gl.blendFunc(gl.ONE, gl.ONE);

      this.drawGlyphInstances(
        this.emissiveInstances,
        emissiveCount,
        edgeTopStart,
        edgeTopSolid,
        edgeBotSolid,
        edgeBotEnd
      );

      // 1b. 4-Level Dual-Kawase Downsample (GPU-to-GPU)
      gl.disable(gl.BLEND);
      gl.bindVertexArray(this.fullscreenVao);
      gl.useProgram(this.downProg);
      gl.uniform1i(this.uDownTex, 0);
      gl.activeTexture(gl.TEXTURE0);

      let prevTex = this.emissiveTarget.tex;
      let prevW = this.emissiveTarget.width;
      let prevH = this.emissiveTarget.height;
      const baseOffset = Math.max(0.35, config.bloomRadius);

      for (let i = 0; i < this.downMips.length; i++) {
        const dst = this.downMips[i];
        gl.bindFramebuffer(gl.FRAMEBUFFER, dst.fbo);
        gl.viewport(0, 0, dst.width, dst.height);
        gl.bindTexture(gl.TEXTURE_2D, prevTex);
        gl.uniform2f(this.uDownHalfPixel, 0.5 / prevW, 0.5 / prevH);
        gl.uniform1f(this.uDownOffset, baseOffset * (0.9 + i * 0.16));
        gl.drawArrays(gl.TRIANGLES, 0, 3);
        prevTex = dst.tex;
        prevW = dst.width;
        prevH = dst.height;
      }

      // 1c. 4-Level Dual-Kawase Upsample (GPU-to-GPU)
      gl.useProgram(this.upProg);
      gl.uniform1i(this.uUpTex, 0);
      for (let i = 0; i < this.upMips.length; i++) {
        const dst = this.upMips[i];
        gl.bindFramebuffer(gl.FRAMEBUFFER, dst.fbo);
        gl.viewport(0, 0, dst.width, dst.height);
        gl.bindTexture(gl.TEXTURE_2D, prevTex);
        gl.uniform2f(this.uUpHalfPixel, 0.5 / prevW, 0.5 / prevH);
        gl.uniform1f(this.uUpOffset, baseOffset * (1.05 - i * 0.08));
        gl.drawArrays(gl.TRIANGLES, 0, 3);
        prevTex = dst.tex;
        prevW = dst.width;
        prevH = dst.height;
      }
    }

    // =========================================================================
    // PASS 2: Single Synchronized Main Screen Composition
    // =========================================================================
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    gl.viewport(0, 0, this.fbWidth, this.fbHeight);

    // 2a. WebGL2 Fluid Mesh Background
    gl.disable(gl.BLEND);
    gl.useProgram(this.fluidProg);
    gl.bindVertexArray(this.fullscreenVao);
    gl.uniform1f(this.uFluidTime, elapsedPerfSec);
    gl.uniform2f(this.uFluidRes, this.fbWidth, this.fbHeight);
    gl.uniform3fv(this.uFluidColors, this.colorUniformBuf);
    gl.uniform1f(this.uFluidScrim, config.scrimStrength);
    gl.drawArrays(gl.TRIANGLES, 0, 3);

    // 2b. Additive Optical Bloom Composite (frame-locked to lyrics, zero stutter!)
    if (!bloomSkipped && this.downMips.length === 4 && this.upMips.length === 4) {
      gl.enable(gl.BLEND);
      gl.blendFunc(gl.ONE, gl.ONE);
      gl.useProgram(this.bloomCompProg);
      gl.bindVertexArray(this.fullscreenVao);

      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, this.downMips[0].tex);
      gl.uniform1i(this.uCompTight, 0);

      gl.activeTexture(gl.TEXTURE1);
      gl.bindTexture(gl.TEXTURE_2D, this.upMips[this.upMips.length - 1].tex);
      gl.uniform1i(this.uCompWide, 1);

      gl.uniform1f(this.uCompIntensity, config.bloomIntensity);
      gl.uniform3f(
        this.uCompHighlight,
        this.currentHighlight[0],
        this.currentHighlight[1],
        this.currentHighlight[2]
      );
      gl.uniform1f(this.uCompTintMix, config.bloomTintMix);
      gl.uniform4f(this.uCompEdgeMask, edgeTopStart, edgeTopSolid, edgeBotSolid, edgeBotEnd);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
    }

    // 2c. Single Batched Instanced Draw Call for ALL Lyrics + Translations + DOF Blur!
    if (mainCount > 0) {
      gl.enable(gl.BLEND);
      gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
      this.drawGlyphInstances(
        this.mainInstances,
        mainCount,
        edgeTopStart,
        edgeTopSolid,
        edgeBotSolid,
        edgeBotEnd
      );
    }

    return {
      activeBloomCount: emissiveCount,
      bloomSkipped,
    };
  }

  private drawGlyphInstances(
    data: Float32Array,
    count: number,
    topStart: number,
    topSolid: number,
    botSolid: number,
    botEnd: number
  ): void {
    const gl = this.gl;
    if (!this.atlas.textures[0]) return;

    gl.useProgram(this.glyphProg);
    gl.bindVertexArray(this.glyphVao);

    gl.bindBuffer(gl.ARRAY_BUFFER, this.instanceVbo);
    gl.bufferSubData(gl.ARRAY_BUFFER, 0, data.subarray(0, count * FLOATS_PER_INSTANCE));

    for (let t = 0; t < 4; t++) {
      gl.activeTexture(gl.TEXTURE0 + t);
      gl.bindTexture(gl.TEXTURE_2D, this.atlas.textures[t] ?? this.atlas.textures[0]);
    }

    gl.uniform2f(this.uGlyphViewport, this.cssWidth, this.cssHeight);
    gl.uniform1i(this.uGlyphAtlas0, 0);
    gl.uniform1i(this.uGlyphAtlas1, 1);
    gl.uniform1i(this.uGlyphAtlas2, 2);
    gl.uniform1i(this.uGlyphAtlas3, 3);
    gl.uniform4f(this.uGlyphEdgeMask, topStart, topSolid, botSolid, botEnd);

    gl.drawArraysInstanced(gl.TRIANGLES, 0, 6, count);
  }

  private appendInterludeDots(
    count: number,
    nowSec: number,
    elapsedPerfSec: number,
    states: readonly LineSpringState[]
  ): number {
    const dot = this.atlas.getSpecial('__DOT__');
    if (!dot || this.laidOut.length === 0) return count;

    // 1. Never show interlude dots while ANY vocal line (lead or overlapping duet/backing) is singing
    let lastEndedSec = 0;
    let nextLineIdx = -1;
    let nextStartSec = Infinity;

    for (let i = 0; i < this.laidOut.length; i++) {
      const l = this.laidOut[i].line;
      if (nowSec >= l.startTime - 0.15 && nowSec <= l.endTime + 0.35) {
        return count;
      }
      if (l.endTime <= nowSec && l.endTime > lastEndedSec) {
        lastEndedSec = l.endTime;
      }
      if (l.startTime > nowSec && l.startTime < nextStartSec) {
        nextStartSec = l.startTime;
        nextLineIdx = i;
      }
    }

    if (nextLineIdx === -1) return count;

    // 2. Only trigger on true intros (>= 4.0s) or genuine instrumental interludes (>= 5.0s)
    const isIntro = lastEndedSec === 0;
    const minInterludeDur = isIntro ? 4.0 : 5.0;
    const totalSilence = nextStartSec - lastEndedSec;
    if (totalSilence < minInterludeDur) return count;

    const showStart = isIntro ? 0.35 : lastEndedSec + 0.65;
    const showEnd = nextStartSec - 0.25;
    if (nowSec < showStart || nowSec > showEnd || showEnd <= showStart + 0.4) return count;

    const span = showEnd - showStart;
    const progress = Math.max(0, Math.min(1, (nowSec - showStart) / span));

    const fadeIn = Math.min(1, (nowSec - showStart) / 0.45);
    const fadeOut = Math.min(1, (showEnd - nowSec) / 0.40);
    const envelope = fadeIn * fadeOut;
    if (envelope <= 0.005) return count;

    const anchorY = (states[nextLineIdx]?.y ?? this.cssHeight * 0.25) - 24;
    const startX = this.contentLeftPx + this.paddingX;

    let c = count;
    for (let d = 0; d < 3; d++) {
      const lit = Math.max(0, Math.min(1, (progress - d / 3) * 3.1));
      const pulse = 0.92 + 0.10 * Math.sin(elapsedPerfSec * 3.0 - d * 0.85);
      const size = 11.2 * pulse;
      const alpha = (0.26 + 0.68 * lit) * envelope;
      const x = startX + d * 21;
      c = this.pushInstance(
        this.mainInstances,
        c,
        x,
        anchorY - size * 0.5,
        size,
        size,
        dot.inkU0,
        dot.inkV0,
        dot.inkU1,
        dot.inkV1,
        0,
        alpha,
        alpha,
        0,
        0,
        0,
        0,
        0.0
      );
    }
    return c;
  }

  private appendBrowseScrollbar(count: number, states: readonly LineSpringState[]): number {
    const pill = this.atlas.getSpecial('__PILL__');
    if (!pill || this.totalContentHeight <= this.cssHeight || this.contentWidthPx <= 8) return count;

    const firstY = states[0].y;
    const scrolled = Math.max(0, -firstY + this.cssHeight * 0.25);
    const maxScroll = Math.max(1, this.totalContentHeight - this.cssHeight * 0.7);
    const ratio = Math.max(0, Math.min(1, scrolled / maxScroll));

    const trackTop = 148;
    const trackHeight = this.cssHeight - 290;
    const thumbHeight = Math.max(
      46,
      Math.min(140, (this.cssHeight / this.totalContentHeight) * trackHeight)
    );
    const thumbY = trackTop + ratio * (trackHeight - thumbHeight);

    return this.pushInstance(
      this.mainInstances,
      count,
      this.contentLeftPx + this.contentWidthPx - 8,
      thumbY,
      3.2,
      thumbHeight,
      pill.inkU0,
      pill.inkV0,
      pill.inkU1,
      pill.inkV1,
      0,
      0.38,
      0.38,
      0,
      0,
      1,
      0.3,
      2.0 // solidNoMask
    );
  }

  public destroy(): void {
    const gl = this.gl;
    this.destroyBloomTargets();
    this.atlas.destroy();
    gl.deleteProgram(this.fluidProg);
    gl.deleteProgram(this.glyphProg);
    gl.deleteProgram(this.downProg);
    gl.deleteProgram(this.upProg);
    gl.deleteProgram(this.bloomCompProg);
    gl.deleteVertexArray(this.fullscreenVao);
    gl.deleteVertexArray(this.glyphVao);
    gl.deleteBuffer(this.quadVbo);
    gl.deleteBuffer(this.instanceVbo);
  }
}
