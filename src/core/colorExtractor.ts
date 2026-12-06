import type { ExtractedPalette, RGBColor } from './lyrics/types';

function rgbToHsl(r: number, g: number, b: number): [number, number, number] {
  const max = Math.max(r, g, b);
  const min = Math.min(r, g, b);
  const l = (max + min) * 0.5;
  if (max === min) return [0, 0, l];
  const d = max - min;
  const s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
  let h = 0;
  switch (max) {
    case r:
      h = (g - b) / d + (g < b ? 6 : 0);
      break;
    case g:
      h = (b - r) / d + 2;
      break;
    default:
      h = (r - g) / d + 4;
      break;
  }
  return [h / 6, s, l];
}

function hslToRgb(h: number, s: number, l: number): RGBColor {
  if (s === 0) return [l, l, l];
  const hue2rgb = (p: number, q: number, t: number) => {
    let tt = t;
    if (tt < 0) tt += 1;
    if (tt > 1) tt -= 1;
    if (tt < 1 / 6) return p + (q - p) * 6 * tt;
    if (tt < 1 / 2) return q;
    if (tt < 2 / 3) return p + (q - p) * (2 / 3 - tt) * 6;
    return p;
  };
  const q = l < 0.5 ? l * (1 + s) : l + s - l * s;
  const p = 2 * l - q;
  return [
    hue2rgb(p, q, h + 1 / 3),
    hue2rgb(p, q, h),
    hue2rgb(p, q, h - 1 / 3),
  ];
}

function gradeVelvetColor(
  rgb: RGBColor,
  minL = 0.12,
  maxL = 0.40,
  maxS = 0.58
): RGBColor {
  const [h, s, l] = rgbToHsl(rgb[0], rgb[1], rgb[2]);
  // Softly compress overly vivid cover colors into refined Apple Music dark-velvet tones,
  // while keeping near-neutral covers clean and subtle instead of forcing artificial saturation.
  const compressedS = s / (1 + s * 0.42);
  const refinedS = Math.min(maxS, s < 0.08 ? s * 1.05 : Math.max(compressedS * 1.08, Math.min(s, 0.18)));
  const clampedL = Math.min(maxL, Math.max(minL, l * 0.86));
  return hslToRgb(h, refinedS, clampedL);
}

function buildHighlight(rgb: RGBColor): RGBColor {
  const [h, s] = rgbToHsl(rgb[0], rgb[1], rgb[2]);
  return hslToRgb(h, Math.min(0.68, Math.max(s * 0.85, 0.28)), 0.84);
}

export const FALLBACK_PALETTE: ExtractedPalette = {
  colors: [
    [0.14, 0.19, 0.30],
    [0.24, 0.14, 0.24],
    [0.11, 0.24, 0.30],
    [0.16, 0.12, 0.22],
    [0.19, 0.12, 0.17],
    [0.07, 0.10, 0.16],
  ],
  highlightColor: [0.80, 0.88, 0.96],
};

/**
 * Extracts 6 vivid, saturated colors from an album cover via deterministic
 * saturation-weighted k-means clustering for WebGL2 fluid mesh shading.
 */
export async function extractPaletteFromImage(imageUrl: string): Promise<ExtractedPalette> {
  if (!imageUrl) return FALLBACK_PALETTE;

  const img = await new Promise<HTMLImageElement>((resolve, reject) => {
    const el = new Image();
    el.crossOrigin = 'anonymous';
    el.onload = () => resolve(el);
    el.onerror = reject;
    el.src = imageUrl;
  }).catch(() => null);

  if (!img) return FALLBACK_PALETTE;

  const size = 48;
  const canvas = document.createElement('canvas');
  canvas.width = size;
  canvas.height = size;
  let data: Uint8ClampedArray;
  try {
    const ctx = canvas.getContext('2d', { willReadFrequently: true });
    if (!ctx) return FALLBACK_PALETTE;
    ctx.drawImage(img, 0, 0, size, size);
    data = ctx.getImageData(0, 0, size, size).data;
  } finally {
    canvas.width = 0;
    canvas.height = 0;
  }

  interface Sample {
    rgb: RGBColor;
    weight: number;
    sat: number;
    lum: number;
  }

  const samples: Sample[] = [];
  for (let i = 0; i < data.length; i += 4) {
    if (data[i + 3] < 180) continue;
    const r = data[i] / 255;
    const g = data[i + 1] / 255;
    const b = data[i + 2] / 255;
    const [, s, l] = rgbToHsl(r, g, b);
    // Balance true cover tonal mass (including rich dark shadows) with chromatic accents
    const midWeight = 1 - Math.abs(l - 0.34) * 1.15;
    const weight = Math.max(0.16, (0.45 + s * 1.15) * Math.max(0.28, midWeight));
    samples.push({ rgb: [r, g, b], weight, sat: s, lum: l });
  }

  if (samples.length < 12) return FALLBACK_PALETTE;

  const K = 6;
  // Deterministic farthest-point seeding starting from highest weighted pixel
  const centroids: RGBColor[] = [];
  let bestIdx = 0;
  for (let i = 1; i < samples.length; i++) {
    if (samples[i].weight > samples[bestIdx].weight) bestIdx = i;
  }
  centroids.push([...samples[bestIdx].rgb]);

  while (centroids.length < K) {
    let farthestIdx = 0;
    let maxScore = -1;
    for (let i = 0; i < samples.length; i++) {
      const s = samples[i];
      let minDist = Infinity;
      for (const c of centroids) {
        const dr = s.rgb[0] - c[0];
        const dg = s.rgb[1] - c[1];
        const db = s.rgb[2] - c[2];
        const d = dr * dr + dg * dg + db * db;
        if (d < minDist) minDist = d;
      }
      const score = minDist * (0.4 + s.weight);
      if (score > maxScore) {
        maxScore = score;
        farthestIdx = i;
      }
    }
    centroids.push([...samples[farthestIdx].rgb]);
  }

  // 8 iterations of weighted k-means
  for (let iter = 0; iter < 8; iter++) {
    const sumR = new Float64Array(K);
    const sumG = new Float64Array(K);
    const sumB = new Float64Array(K);
    const sumW = new Float64Array(K);

    for (const s of samples) {
      let nearest = 0;
      let bestDist = Infinity;
      for (let k = 0; k < K; k++) {
        const c = centroids[k];
        const dr = s.rgb[0] - c[0];
        const dg = s.rgb[1] - c[1];
        const db = s.rgb[2] - c[2];
        const d = dr * dr + dg * dg + db * db;
        if (d < bestDist) {
          bestDist = d;
          nearest = k;
        }
      }
      sumR[nearest] += s.rgb[0] * s.weight;
      sumG[nearest] += s.rgb[1] * s.weight;
      sumB[nearest] += s.rgb[2] * s.weight;
      sumW[nearest] += s.weight;
    }

    for (let k = 0; k < K; k++) {
      if (sumW[k] > 0) {
        centroids[k] = [sumR[k] / sumW[k], sumG[k] / sumW[k], sumB[k] / sumW[k]];
      }
    }
  }

  // Sort by balanced chromatic presence so anchors 0..2 carry subtle mist hues and 4..5 anchor deep velvet shadows
  centroids.sort((a, b) => {
    const [, sa, la] = rgbToHsl(a[0], a[1], a[2]);
    const [, sb, lb] = rgbToHsl(b[0], b[1], b[2]);
    return sb * (1 - Math.abs(lb - 0.42)) - sa * (1 - Math.abs(la - 0.42));
  });

  const styled = centroids.map((c, idx) => {
    if (idx >= 4) return gradeVelvetColor(c, 0.06, 0.20, 0.42);
    if (idx === 3) return gradeVelvetColor(c, 0.11, 0.30, 0.50);
    return gradeVelvetColor(c, 0.15, 0.40, 0.58);
  }) as ExtractedPalette['colors'];

  const highlightColor = buildHighlight(styled[0]);
  return { colors: styled, highlightColor };
}
