import { beginStageMeasure, endStageMeasure } from '../core/stagePerformance';
import gaussianSrc from './shaders/gaussianBlur1D.frag.glsl?raw';
import vertSrc from './shaders/fullscreen.vert.glsl?raw';

const DEFAULT_FONT_FAMILY =
  "'SF Pro Display', 'GlowSans Latin', 'PingFang SC', 'GlowSans SC', -apple-system, 'Hiragino Sans GB', 'MiSans', 'Microsoft YaHei UI', sans-serif";
const MAC_LYRIC_FONT_FAMILY =
  "'Avenir Next', 'Hiragino Sans GB', 'PingFang SC', 'GlowSans SC', -apple-system, sans-serif";

// iPadOS can report MacIntel in desktop mode.
const isMacDesktop = typeof navigator !== 'undefined'
  && navigator.platform.startsWith('Mac')
  && navigator.maxTouchPoints === 0;

export function getGlyphFont(fontSize: number, fontWeight: number, mobileTypography = false): string {
  const family = fontWeight < 700 ? DEFAULT_FONT_FAMILY
    : mobileTypography ? `system-ui, ${DEFAULT_FONT_FAMILY}`
    : isMacDesktop ? MAC_LYRIC_FONT_FAMILY : DEFAULT_FONT_FAMILY;
  // Windows Chromium 2D Canvas lacks macOS/iOS CoreGraphics white-on-dark stem thickening;
  // lifting bold lyrics slightly (700 -> 750) matches Apple Music SF Pro Display Bold optical weight.
  const resolvedWeight = !isMacDesktop && !mobileTypography && fontWeight >= 700
    ? Math.max(fontWeight, 750)
    : fontWeight;
  return `${resolvedWeight} ${fontSize}px ${family}`;
}

export interface GlyphMetric {
  key: string;
  /** Typographic left bearing: quadX = penX - bearingLeft - expand */
  bearingLeft: number;
  /** Typographic ascent above baseline: quadY = baselineY - ascent - expand */
  ascent: number;
  /** Ink bounding box width in CSS px */
  inkWidth: number;
  /** Ink bounding box height in CSS px */
  inkHeight: number;
  /** Tight text bounds relative to the pen and baseline, independent of atlas padding. */
  textBounds?: { left: number; right: number; top: number; bottom: number };
  /** Guaranteed padding around ink inside atlas cell (CSS px) */
  padCss: number;
  /** Tight ink UV rectangle inside atlas [0..1] */
  inkU0: number;
  inkV0: number;
  inkU1: number;
  inkV1: number;
  /** Full padded cell UV rectangle inside atlas [0..1] */
  cellU0: number;
  cellV0: number;
  cellU1: number;
  cellV1: number;
  /** Atlas UV delta per CSS pixel (for dynamic padding expansion on blurred lines) */
  uvPerCssX: number;
  uvPerCssY: number;
}

export interface GlyphRequest {
  char: string;
  fontSize: number;
  fontWeight: number;
}

function readRasterInkBounds(
  ctx: CanvasRenderingContext2D,
  x: number,
  y: number,
  width: number,
  height: number
): GlyphMetric['textBounds'] {
  const x0 = Math.floor(x);
  const y0 = Math.floor(y);
  const w = Math.ceil(x + width) - x0;
  const h = Math.ceil(y + height) - y0;
  const { data } = ctx.getImageData(x0, y0, w, h);
  let left = w;
  let top = h;
  let right = 0;
  let bottom = 0;
  for (let row = 0; row < h; row++) {
    for (let column = 0; column < w; column++) {
      // Ignore faint antialiasing pixels when measuring the visible ink.
      if (data[(row * w + column) * 4 + 3] < 32) continue;
      left = Math.min(left, column);
      right = Math.max(right, column + 1);
      top = Math.min(top, row);
      bottom = row + 1;
    }
  }
  return right > left ? { left: x0 + left, right: x0 + right, top: y0 + top, bottom: y0 + bottom } : undefined;
}

interface TempFbo {
  fbo: WebGLFramebuffer;
  tex: WebGLTexture;
  width: number;
  height: number;
}

function compileProgram(gl: WebGL2RenderingContext, vsSrc: string, fsSrc: string): WebGLProgram {
  const compile = (type: number, src: string) => {
    const sh = gl.createShader(type)!;
    gl.shaderSource(sh, src);
    gl.compileShader(sh);
    if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
      const log = gl.getShaderInfoLog(sh);
      gl.deleteShader(sh);
      throw new Error(`GlyphAtlasGL shader compile error: ${log}`);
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
    throw new Error(`GlyphAtlasGL link error: ${gl.getProgramInfoLog(prog)}`);
  }
  return prog;
}

function createLinearR8Texture(
  gl: WebGL2RenderingContext,
  width: number,
  height: number,
  useRgbaFallback = false
): WebGLTexture {
  const tex = gl.createTexture()!;
  gl.bindTexture(gl.TEXTURE_2D, tex);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
  if (useRgbaFallback) {
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, width, height, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
  } else {
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.R8, width, height, 0, gl.RED, gl.UNSIGNED_BYTE, null);
  }
  return tex;
}

/**
 * High-DPI GPU Glyph Atlas built ONCE per track / font-size change:
 *  - Rasterizes all unique characters at up to 2.5x oversampling with generous padding into R8.
 *  - Uploads once to WebGL2 with LINEAR_MIPMAP_LINEAR trilinear filtering (75% less VRAM than RGBA8).
 *  - Pre-bakes 3 full-resolution separable continuous Gaussian DOF blur maps (1.75 / 3.60 / 5.80 pt)
 *    matching iOS v3.0 MPSImageGaussianBlur with zero mosaic artifacts.
 */
export class GlyphAtlasGL {
  private gl: WebGL2RenderingContext;
  private gaussianProg: WebGLProgram;
  private quadVao: WebGLVertexArrayObject;

  private uGaussTex: WebGLUniformLocation | null;
  private uGaussTexelStep: WebGLUniformLocation | null;
  private uGaussSigmaPx: WebGLUniformLocation | null;

  private glyphs = new Map<string, GlyphMetric>();
  public textures: [WebGLTexture | null, WebGLTexture | null, WebGLTexture | null, WebGLTexture | null] = [
    null,
    null,
    null,
    null,
  ];
  private atlasWidth = 0;
  private atlasHeight = 0;
  private mobileTypography = false;

  constructor(gl: WebGL2RenderingContext) {
    this.gl = gl;
    this.quadVao = gl.createVertexArray()!;
    this.gaussianProg = compileProgram(gl, vertSrc, gaussianSrc);

    this.uGaussTex = gl.getUniformLocation(this.gaussianProg, 'uTexture');
    this.uGaussTexelStep = gl.getUniformLocation(this.gaussianProg, 'uTexelStep');
    this.uGaussSigmaPx = gl.getUniformLocation(this.gaussianProg, 'uSigmaPx');
  }

  public static keyOf(char: string, fontSize: number, fontWeight: number): string {
    return `${fontWeight}:${fontSize}:${char}`;
  }

  public get(char: string, fontSize: number, fontWeight: number): GlyphMetric | undefined {
    return this.glyphs.get(GlyphAtlasGL.keyOf(char, fontSize, fontWeight));
  }

  public getSpecial(name: '__DOT__' | '__PILL__'): GlyphMetric | undefined {
    return this.glyphs.get(name);
  }

  /**
   * Builds the glyph atlas and pre-bakes 3 GPU DOF blur maps.
   * Called ONLY on track change or viewport font-size change — NEVER per frame.
   */
  public build(requests: GlyphRequest[], mobileTypography = false): void {
    const start = beginStageMeasure('atlas.build');
    try {
      this.buildAtlas(requests, mobileTypography);
    } finally {
      endStageMeasure('atlas.build', start);
    }
  }

  get estimatedTextureBytes(): number {
    const texels = this.atlasWidth * this.atlasHeight;
    return texels * this.textures.filter(Boolean).length + (this.textures[0] ? Math.ceil(texels / 3) : 0);
  }

  private buildAtlas(requests: GlyphRequest[], mobileTypography = false): void {
    const gl = this.gl;

    // Deduplicate requests
    const uniqueMap = new Map<string, GlyphRequest>();
    for (const r of requests) {
      if (!r.char || /^\s+$/.test(r.char)) continue;
      const k = GlyphAtlasGL.keyOf(r.char, r.fontSize, r.fontWeight);
      if (!uniqueMap.has(k)) uniqueMap.set(k, r);
    }
    const items = Array.from(uniqueMap.entries());
    // The stage can start before lyrics arrive. Defer the atlas and its blur textures until there is ink.
    if (items.length === 0) {
      this.releaseTextures();
      this.glyphs.clear();
      return;
    }
    if (this.textures[0] && this.mobileTypography === mobileTypography &&
        this.glyphs.size === items.length + 2 && items.every(([key]) => this.glyphs.has(key))) {
      return;
    }

    // Choose high-DPI oversampling scale & atlas texture size cleanly within GPU limits
    const maxTexSize = Math.min(4096, gl.getParameter(gl.MAX_TEXTURE_SIZE) || 2048);
    const padCss = 24;

    const measureCanvas = document.createElement('canvas');
    measureCanvas.width = 64;
    measureCanvas.height = 64;
    // iOS Simulator WebKit can return transparent glyphs from GPU-backed 2D canvases.
    const mCtx = measureCanvas.getContext('2d', { willReadFrequently: true })!;

    interface MeasuredGlyph {
      key: string;
      special?: '__DOT__' | '__PILL__';
      req?: GlyphRequest;
      bearingLeft: number;
      ascent: number;
      inkWidth: number;
      inkHeight: number;
      textBounds?: GlyphMetric['textBounds'];
      cellW: number;
      cellH: number;
      x: number;
      y: number;
    }

    const measured: MeasuredGlyph[] = [];

    // Special sprites for Apple Music 3-dot interlude indicator & slim browse scrollbar
    measured.push({
      key: '__DOT__',
      special: '__DOT__',
      bearingLeft: 14,
      ascent: 14,
      inkWidth: 28,
      inkHeight: 28,
      cellW: 0,
      cellH: 0,
      x: 0,
      y: 0,
    });
    measured.push({
      key: '__PILL__',
      special: '__PILL__',
      bearingLeft: 0,
      ascent: 0,
      inkWidth: 16,
      inkHeight: 16,
      cellW: 0,
      cellH: 0,
      x: 0,
      y: 0,
    });

    for (const [key, req] of items) {
      mCtx.font = getGlyphFont(req.fontSize, req.fontWeight, mobileTypography);
      const tm = mCtx.measureText(req.char);
      const left = Math.max(0, Math.ceil(tm.actualBoundingBoxLeft ?? 1)) + 1.5;
      const right = Math.max(tm.width, Math.ceil(tm.actualBoundingBoxRight ?? tm.width)) + 1.5;
      const ascent = Math.max(req.fontSize * 0.85, Math.ceil(tm.actualBoundingBoxAscent ?? req.fontSize * 0.88)) + 2;
      const descent = Math.max(req.fontSize * 0.25, Math.ceil(tm.actualBoundingBoxDescent ?? req.fontSize * 0.28)) + 2;

      measured.push({
        key,
        req,
        bearingLeft: left,
        ascent,
        inkWidth: Math.max(2, left + right),
        inkHeight: Math.max(2, ascent + descent),
        textBounds: {
          left: -(tm.actualBoundingBoxLeft ?? 0),
          right: tm.actualBoundingBoxRight ?? tm.width,
          top: -(tm.actualBoundingBoxAscent ?? req.fontSize * 0.85),
          bottom: tm.actualBoundingBoxDescent ?? 0,
        },
        cellW: 0,
        cellH: 0,
        x: 0,
        y: 0,
      });
    }

    measureCanvas.width = 0;
    measureCanvas.height = 0;

    // Sort tallest first for compact shelf packing
    measured.sort((a, b) => b.inkHeight - a.inkHeight);

    const tryPack = (texW: number, texH: number, scale: number): boolean => {
      let curX = 2;
      let curY = 2;
      let shelfH = 0;

      for (const g of measured) {
        const cw = Math.ceil((g.inkWidth + padCss * 2) * scale);
        const ch = Math.ceil((g.inkHeight + padCss * 2) * scale);
        if (cw + 4 > texW) return false;
        if (curX + cw + 2 > texW) {
          curX = 2;
          curY += shelfH + 2;
          shelfH = 0;
        }
        if (curY + ch + 2 > texH) {
          return false;
        }
        g.cellW = cw;
        g.cellH = ch;
        g.x = curX;
        g.y = curY;
        curX += cw + 2;
        if (ch > shelfH) shelfH = ch;
      }
      return true;
    };

    const sizes = [[2048, 1024], [2048, 2048], [4096, 2048], [maxTexSize, maxTexSize]]
      .filter(([w, h]) => w <= maxTexSize && h <= maxTexSize);
    let atlasScale = 2.5;
    let size: number[] | undefined;
    for (const scale of [2.5, 2.25, 2, 1.75, 1.5, 1.25, 1, 0.75]) {
      size = sizes.find(([w, h]) => tryPack(w, h, scale));
      if (!size) continue;
      atlasScale = scale;
      break;
    }
    if (!size) throw new Error(`GlyphAtlasGL: ${items.length} distinct glyphs exceed the atlas capacity`);
    const [chosenW, chosenH] = size;

    this.releaseTextures();
    this.glyphs.clear();
    this.atlasWidth = chosenW;
    this.atlasHeight = chosenH;

    // Rasterize all unique glyphs ONCE onto an offscreen 2D canvas
    const canvas = document.createElement('canvas');
    canvas.width = chosenW;
    canvas.height = chosenH;
    const ctx = canvas.getContext('2d', { willReadFrequently: true })!;
    ctx.clearRect(0, 0, chosenW, chosenH);
    ctx.textBaseline = 'alphabetic';

    const padPx = padCss * atlasScale;

    for (const g of measured) {
      if (g.special === '__DOT__') {
        const cx = g.x + padPx + (g.inkWidth * 0.5) * atlasScale;
        const cy = g.y + padPx + (g.inkHeight * 0.5) * atlasScale;
        const r = (g.inkWidth * 0.45) * atlasScale;
        ctx.fillStyle = '#ffffff';
        ctx.beginPath();
        ctx.arc(cx, cy, r, 0, Math.PI * 2);
        ctx.fill();
      } else if (g.special === '__PILL__') {
        ctx.fillStyle = '#ffffff';
        ctx.beginPath();
        ctx.roundRect(
          g.x + padPx,
          g.y + padPx,
          g.inkWidth * atlasScale,
          g.inkHeight * atlasScale,
          4 * atlasScale
        );
        ctx.fill();
      } else if (g.req) {
        ctx.save();
        ctx.scale(atlasScale, atlasScale);
        ctx.font = getGlyphFont(g.req.fontSize, g.req.fontWeight, mobileTypography);
        ctx.fillStyle = '#ffffff';
        const drawX = g.x / atlasScale + padCss + g.bearingLeft;
        const drawY = g.y / atlasScale + padCss + g.ascent;
        ctx.fillText(g.req.char, drawX, drawY);
        ctx.restore();
      }

      const inkPxX = g.x + padPx;
      const inkPxY = g.y + padPx;
      const inkPxW = g.inkWidth * atlasScale;
      const inkPxH = g.inkHeight * atlasScale;

      let textBounds = g.textBounds;
      // Measure visible ink once on the atlas for bold Han glyphs across all platforms
      // so optical scale/stretch anchors stay centered on real ink (macOS PingFang & Windows YaHei).
      if (g.req && g.req.fontWeight >= 700 && /\p{Script=Han}/u.test(g.req.char)) {
        const raster = readRasterInkBounds(ctx, inkPxX, inkPxY, inkPxW, inkPxH);
        if (raster) {
          const penX = inkPxX + g.bearingLeft * atlasScale;
          const baselineY = inkPxY + g.ascent * atlasScale;
          textBounds = {
            left: (raster.left - penX) / atlasScale,
            right: (raster.right - penX) / atlasScale,
            top: (raster.top - baselineY) / atlasScale,
            bottom: (raster.bottom - baselineY) / atlasScale,
          };
        }
      }

      this.glyphs.set(g.key, {
        key: g.key,
        bearingLeft: g.bearingLeft,
        ascent: g.ascent,
        inkWidth: g.inkWidth,
        inkHeight: g.inkHeight,
        textBounds,
        padCss,
        inkU0: inkPxX / chosenW,
        inkV0: inkPxY / chosenH,
        inkU1: (inkPxX + inkPxW) / chosenW,
        inkV1: (inkPxY + inkPxH) / chosenH,
        cellU0: g.x / chosenW,
        cellV0: g.y / chosenH,
        cellU1: (g.x + g.cellW) / chosenW,
        cellV1: (g.y + g.cellH) / chosenH,
        uvPerCssX: atlasScale / chosenW,
        uvPerCssY: atlasScale / chosenH,
      });
    }

    // Bake from the base R8 texture so implicit mip selection cannot widen the blur kernels.
    gl.activeTexture(gl.TEXTURE0);
    const sharpTex = createLinearR8Texture(gl, chosenW, chosenH);
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
    try {
      // Canvas draws white (#fff) glyphs on transparent background; premultiplied R == alpha
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.R8, gl.RED, gl.UNSIGNED_BYTE, canvas);
    } finally {
      canvas.width = 0;
      canvas.height = 0;
    }

    // 1:1 with iOS v3.0 MPSImageGaussianBlur: full-res cascaded separable Gaussian (1.75 / 3.60 / 5.80 pt)
    const blurStart = beginStageMeasure('blur.atlas.submit');
    const [blur1, blur2, blur3] = this.bakeGaussianPyramid(sharpTex, chosenW, chosenH, atlasScale);
    endStageMeasure('blur.atlas.submit', blurStart);

    gl.bindTexture(gl.TEXTURE_2D, sharpTex);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
    gl.generateMipmap(gl.TEXTURE_2D);
    this.textures = [sharpTex, blur1, blur2, blur3];
    this.mobileTypography = mobileTypography;
  }

  /**
   * Runs 3 cascaded full-resolution 2-pass separable Gaussian blurs ONCE at track load,
   * eliminating Dual-Kawase downsampling mosaics while using 75% less VRAM via R8.
   */
  private bakeGaussianPyramid(
    sharpTex: WebGLTexture,
    width: number,
    height: number,
    atlasScale: number
  ): [WebGLTexture, WebGLTexture, WebGLTexture] {
    const gl = this.gl;
    const makeTarget = (): TempFbo => {
      let tex = createLinearR8Texture(gl, width, height, false);
      const fbo = gl.createFramebuffer()!;
      gl.bindFramebuffer(gl.FRAMEBUFFER, fbo);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0);
      if (gl.checkFramebufferStatus(gl.FRAMEBUFFER) !== gl.FRAMEBUFFER_COMPLETE) {
        gl.deleteTexture(tex);
        tex = createLinearR8Texture(gl, width, height, true);
        gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0);
      }
      return { fbo, tex, width, height };
    };

    const temp = makeTarget();
    const b1 = makeTarget();
    const b2 = makeTarget();
    const b3 = makeTarget();

    gl.disable(gl.BLEND);
    gl.bindVertexArray(this.quadVao);
    gl.useProgram(this.gaussianProg);
    gl.uniform1i(this.uGaussTex, 0);
    gl.activeTexture(gl.TEXTURE0);
    gl.viewport(0, 0, width, height);

    const runSeparable = (srcTex: WebGLTexture, dst: TempFbo, sigmaPx: number) => {
      // Horizontal pass: srcTex -> temp
      gl.bindFramebuffer(gl.FRAMEBUFFER, temp.fbo);
      gl.bindTexture(gl.TEXTURE_2D, srcTex);
      gl.uniform2f(this.uGaussTexelStep, 1.0 / width, 0.0);
      gl.uniform1f(this.uGaussSigmaPx, sigmaPx);
      gl.drawArrays(gl.TRIANGLES, 0, 3);

      // Vertical pass: temp -> dst
      gl.bindFramebuffer(gl.FRAMEBUFFER, dst.fbo);
      gl.bindTexture(gl.TEXTURE_2D, temp.tex);
      gl.uniform2f(this.uGaussTexelStep, 0.0, 1.0 / height);
      gl.uniform1f(this.uGaussSigmaPx, sigmaPx);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
    };

    // 1:1 aligned to iOS 26.1 Apple Music: cascaded 2.00 / 3.00 / 4.00 pt Gaussian blurs
    // (deltas: 2.00, sqrt(9-4)=2.236068, sqrt(16-9)=2.645751)
    runSeparable(sharpTex, b1, 2.0 * atlasScale);
    runSeparable(b1.tex, b2, 2.236068 * atlasScale);
    runSeparable(b2.tex, b3, 2.645751 * atlasScale);

    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    gl.deleteFramebuffer(temp.fbo);
    gl.deleteTexture(temp.tex);
    gl.deleteFramebuffer(b1.fbo);
    gl.deleteFramebuffer(b2.fbo);
    gl.deleteFramebuffer(b3.fbo);

    return [b1.tex, b2.tex, b3.tex];
  }

  private releaseTextures(): void {
    const gl = this.gl;
    for (let i = 0; i < this.textures.length; i++) {
      if (this.textures[i]) {
        gl.deleteTexture(this.textures[i]);
        this.textures[i] = null;
      }
    }
  }

  public invalidate(): void {
    this.releaseTextures();
    this.glyphs.clear();
  }

  public destroy(): void {
    this.releaseTextures();
    this.gl.deleteProgram(this.gaussianProg);
    this.gl.deleteVertexArray(this.quadVao);
  }
}
