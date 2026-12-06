import downSrc from './shaders/kawaseDown.frag.glsl?raw';
import vertSrc from './shaders/fullscreen.vert.glsl?raw';
import upSrc from './shaders/kawaseUp.frag.glsl?raw';

const DEFAULT_FONT_FAMILY =
  "'PingFang SC', -apple-system, 'SF Pro Display', 'Hiragino Sans GB', 'Microsoft YaHei UI', sans-serif";
const MAC_LYRIC_FONT_FAMILY =
  "'Avenir Next', 'Hiragino Sans GB', 'PingFang SC', -apple-system, sans-serif";

// iPadOS can report MacIntel in desktop mode.
const isMacDesktop = typeof navigator !== 'undefined'
  && navigator.platform.startsWith('Mac')
  && navigator.maxTouchPoints === 0;

export function getGlyphFont(fontSize: number, fontWeight: number, mobileTypography = false): string {
  const family = fontWeight < 700 ? DEFAULT_FONT_FAMILY
    : mobileTypography ? `system-ui, ${DEFAULT_FONT_FAMILY}`
    : isMacDesktop ? MAC_LYRIC_FONT_FAMILY : DEFAULT_FONT_FAMILY;
  return `${fontWeight} ${fontSize}px ${family}`;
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

function createLinearTexture(
  gl: WebGL2RenderingContext,
  width: number,
  height: number
): WebGLTexture {
  const tex = gl.createTexture()!;
  gl.bindTexture(gl.TEXTURE_2D, tex);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, width, height, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
  return tex;
}

/**
 * High-DPI GPU Glyph Atlas built ONCE per track / font-size change:
 *  - Rasterizes all unique characters at up to 2.5x oversampling with generous padding.
 *  - Uploads once to WebGL2 with LINEAR_MIPMAP_LINEAR trilinear filtering.
 *  - Pre-bakes 3 GPU Dual-Kawase blur textures (light / medium / deep DOF) once on load
 *    so per-frame Depth-of-Field rendering costs ZERO extra GPU passes!
 */
export class GlyphAtlasGL {
  private gl: WebGL2RenderingContext;
  private downProg: WebGLProgram;
  private upProg: WebGLProgram;
  private quadVao: WebGLVertexArrayObject;

  private uDownTex: WebGLUniformLocation | null;
  private uDownHalfPixel: WebGLUniformLocation | null;
  private uDownOffset: WebGLUniformLocation | null;

  private uUpTex: WebGLUniformLocation | null;
  private uUpHalfPixel: WebGLUniformLocation | null;
  private uUpOffset: WebGLUniformLocation | null;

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
    this.downProg = compileProgram(gl, vertSrc, downSrc);
    this.upProg = compileProgram(gl, vertSrc, upSrc);

    this.uDownTex = gl.getUniformLocation(this.downProg, 'uTexture');
    this.uDownHalfPixel = gl.getUniformLocation(this.downProg, 'uHalfPixel');
    this.uDownOffset = gl.getUniformLocation(this.downProg, 'uOffset');

    this.uUpTex = gl.getUniformLocation(this.upProg, 'uTexture');
    this.uUpHalfPixel = gl.getUniformLocation(this.upProg, 'uHalfPixel');
    this.uUpOffset = gl.getUniformLocation(this.upProg, 'uOffset');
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
      bearingLeft: 10,
      ascent: 10,
      inkWidth: 20,
      inkHeight: 20,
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
      // On mobile WebKit, Han fallback metrics can describe the entire advance.
      // Measure visible ink once on the atlas so animation can use real side bearings.
      if (mobileTypography && g.req && g.req.fontWeight >= 700 && /\p{Script=Han}/u.test(g.req.char)) {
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

    // Bake from the base texture so implicit mip selection cannot widen the blur kernels.
    gl.activeTexture(gl.TEXTURE0);
    const sharpTex = createLinearTexture(gl, chosenW, chosenH);
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
    try {
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE, canvas);
    } finally {
      canvas.width = 0;
      canvas.height = 0;
    }
    const offsetScale = atlasScale / 2.5;
    // Roughly 3.5, 7 and 11.5 CSS px of visible spread (two standard deviations).
    const blur1 = this.bakeKawaseBlur(sharpTex, chosenW, chosenH, [1.8], [3.5], offsetScale);
    const blur2 = this.bakeKawaseBlur(sharpTex, chosenW, chosenH, [1.8, 2], [3.3, 2.5], offsetScale);
    // At lower densities, use a shallower pyramid to keep the filter footprint inside the padding.
    const blur3 = atlasScale >= 2
      ? this.bakeKawaseBlur(sharpTex, chosenW, chosenH, [1.8, 2, 1.8], [2.6, 1.9, 1.7], offsetScale)
      : this.bakeKawaseBlur(sharpTex, chosenW, chosenH, [1.8, 2], [5.5, 3.6], offsetScale);

    gl.bindTexture(gl.TEXTURE_2D, sharpTex);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
    gl.generateMipmap(gl.TEXTURE_2D);
    this.textures = [sharpTex, blur1, blur2, blur3];
    this.mobileTypography = mobileTypography;
  }

  /**
   * Runs N-level Dual-Kawase GPU blur ONCE on the atlas texture at track load.
   */
  private bakeKawaseBlur(
    srcTex: WebGLTexture,
    fullW: number,
    fullH: number,
    downOffsets: readonly number[],
    upOffsets: readonly number[],
    offsetScale: number
  ): WebGLTexture {
    const gl = this.gl;
    const makeTarget = (w: number, h: number): TempFbo => {
      const tex = createLinearTexture(gl, w, h);
      const fbo = gl.createFramebuffer()!;
      gl.bindFramebuffer(gl.FRAMEBUFFER, fbo);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0);
      return { fbo, tex, width: w, height: h };
    };

    const downChain: TempFbo[] = [];
    let w = fullW;
    let h = fullH;
    for (let i = 0; i < downOffsets.length; i++) {
      w = Math.max(4, Math.floor(w * 0.5));
      h = Math.max(4, Math.floor(h * 0.5));
      downChain.push(makeTarget(w, h));
    }

    const upChain: TempFbo[] = [];
    // The last smoothing pass stays at half resolution, with the same UVs as the sharp atlas.
    for (let i = 0; i < upOffsets.length; i++) {
      const level = downChain[Math.max(0, downChain.length - 2 - i)];
      upChain.push(makeTarget(level.width, level.height));
    }
    const finalTarget = upChain[upChain.length - 1];

    gl.disable(gl.BLEND);
    gl.bindVertexArray(this.quadVao);

    // Downsample
    gl.useProgram(this.downProg);
    gl.uniform1i(this.uDownTex, 0);
    gl.activeTexture(gl.TEXTURE0);

    let prevTex = srcTex;
    let prevW = fullW;
    let prevH = fullH;
    for (let i = 0; i < downChain.length; i++) {
      const dst = downChain[i];
      gl.bindFramebuffer(gl.FRAMEBUFFER, dst.fbo);
      gl.viewport(0, 0, dst.width, dst.height);
      gl.bindTexture(gl.TEXTURE_2D, prevTex);
      gl.uniform2f(this.uDownHalfPixel, 0.5 / prevW, 0.5 / prevH);
      gl.uniform1f(this.uDownOffset, downOffsets[i] * offsetScale);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
      prevTex = dst.tex;
      prevW = dst.width;
      prevH = dst.height;
    }

    // Upsample
    gl.useProgram(this.upProg);
    gl.uniform1i(this.uUpTex, 0);
    for (let i = 0; i < upChain.length; i++) {
      const dst = upChain[i];
      gl.bindFramebuffer(gl.FRAMEBUFFER, dst.fbo);
      gl.viewport(0, 0, dst.width, dst.height);
      gl.bindTexture(gl.TEXTURE_2D, prevTex);
      gl.uniform2f(this.uUpHalfPixel, 0.5 / prevW, 0.5 / prevH);
      gl.uniform1f(this.uUpOffset, upOffsets[i] * offsetScale);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
      prevTex = dst.tex;
      prevW = dst.width;
      prevH = dst.height;
    }

    gl.bindFramebuffer(gl.FRAMEBUFFER, null);

    // Cleanup temporary FBOs/textures (keep only finalTarget.tex)
    for (const t of [...downChain, ...upChain]) {
      gl.deleteFramebuffer(t.fbo);
      if (t !== finalTarget) gl.deleteTexture(t.tex);
    }

    return finalTarget.tex;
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

  public destroy(): void {
    this.releaseTextures();
    this.gl.deleteProgram(this.downProg);
    this.gl.deleteProgram(this.upProg);
    this.gl.deleteVertexArray(this.quadVao);
  }
}
