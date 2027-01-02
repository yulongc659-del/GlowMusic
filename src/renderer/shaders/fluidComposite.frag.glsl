#version 300 es
precision highp float;

in vec2 vUv;
out vec4 fragColor;

uniform sampler2D uBackground;
uniform vec2 uResolution;
uniform float uTime;
uniform float uBgContrast;
uniform float uLyricsMode;
uniform float uWhiteScrimAlpha;
uniform float uWarpMix;

vec2 rot2d(vec2 v, float angle) {
  float c = cos(angle);
  float s = sin(angle);
  return vec2(v.x * c - v.y * s, v.x * s + v.y * c);
}

vec2 applyPinchSwirl(vec2 p, vec2 center, float radius, float twistRad, float pull) {
  vec2 disp = p - center;
  float dist = length(disp);
  if (dist < radius && dist > 1.0e-4) {
    float ratio = (radius - dist) / radius;
    float smoothR = ratio * ratio;
    float angle = smoothR * twistRad;
    vec2 twisted = rot2d(disp, angle);
    twisted *= (1.0 - smoothR * pull);
    return center + twisted;
  }
  return p;
}

void main() {
  float aspect = uResolution.x / max(1.0, uResolution.y);
  float sAspect = sqrt(max(0.25, aspect));
  float topDownY = 1.0 - vUv.y;
  vec2 p = vec2((vUv.x - 0.5) * sAspect, (topDownY - 0.5) / sAspect);
  float t = uTime;

  // 1) ~22s period (warpTimingSpeed = 3.5) dual-core organic Pinch mesh warp (matches iOS v4.1 Metal)
  float warpPhase = t / 3.5;
  float warpMixClamped = clamp(uWarpMix, 0.0, 1.0);
  float warpWave = (warpMixClamped - 0.5) * 2.0;
  vec2 pCenter1 = vec2(sin(warpPhase * 0.72) * 0.18, cos(warpPhase * 0.58 + 0.8) * 0.26);
  vec2 pCenter2 = vec2(cos(warpPhase * 0.64 + 2.6) * 0.20, sin(warpPhase * 0.76 + 1.9) * 0.28);
  vec2 pw = applyPinchSwirl(p, pCenter1, 0.73, warpWave * 0.44, 0.075 * (0.65 + 0.35 * warpMixClamped));
  pw = applyPinchSwirl(pw, pCenter2, 0.65, cos(warpPhase + 1.1) * 0.38, -0.055 * (0.65 + 0.35 * (1.0 - warpMixClamped)));
  vec2 warpedUv = clamp(
    vec2(pw.x / max(0.001, sAspect) + 0.5, 1.0 - (pw.y * sAspect + 0.5)),
    vec2(0.015),
    vec2(0.985)
  );

  vec3 c = clamp(texture(uBackground, warpedUv).rgb, 0.0, 1.0);

  const vec3 kLumaW = vec3(0.2126, 0.7152, 0.0722);

  // 2) Step A: Final 10% soft white veil over pre-darkened blurred backdrop (prevents dead-black covers)
  float wScrim = clamp(uWhiteScrimAlpha, 0.0, 0.25);
  c = mix(c, vec3(1.0), wScrim);

  // 3) Step B: Full-luminance linear red/blue velvet gamut convergence (identity on grey/green/yellow/cyan)
  float excessR = max(0.0, c.r - max(c.g, c.b));
  c.r -= excessR * 0.305;
  c.gb += excessR * 0.055;

  float excessB = max(0.0, c.b - max(c.r, c.g));
  c.b -= excessB * 0.290;
  c.rg += excessB * 0.035;
  c = clamp(c, 0.0, 1.0);

  // 4) Step C: Optional user contrast slider (centered at 1.04 with zero extra pull at default)
  float l2 = dot(c, kLumaW);
  float contrast = clamp(uBgContrast, 0.50, 1.55);
  float cAmt = clamp(contrast - 1.04, -0.54, 0.51) * 0.90;
  if (abs(cAmt) > 0.001) {
    float lScale = 1.0 + (l2 * (3.0 - 2.0 * l2) - 1.0) * cAmt;
    c = clamp(c * lScale, 0.0, 1.0);
  }

  // 5) Step D: Bright-cover readability guard (no intervention for luma < 0.32, protects pure-white/yellow covers) + subtle bottom shade
  float l3 = dot(c, kLumaW);
  float lMode = clamp(uLyricsMode, 0.0, 1.0);
  float brightGuard = smoothstep(0.32, 0.78, l3) * mix(0.08, 0.28, lMode);
  c *= (1.0 - brightGuard);

  float bottomShade = smoothstep(0.74, 1.0, topDownY) * 0.06;
  c *= (1.0 - bottomShade);

  // 6) Interleaved gradient noise dither (eliminates 8-bit dark banding)
  float dither = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715)))) - 0.5;
  fragColor = vec4(clamp(c + dither / 255.0, 0.0, 1.0), 1.0);
}
