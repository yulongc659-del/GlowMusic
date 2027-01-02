#version 300 es
precision highp float;

in vec2 vUv;
out vec4 fragColor;

uniform sampler2D uSourceArt;
uniform sampler2D uDestArt;
uniform float uTime;
uniform vec2 uResolution;
uniform vec3 uFallbackColors[4]; // sRGB fallback colors when no cover art is available
uniform float uTransitionMix;    // [0..1] ease-out crossfade between previous & current cover
uniform float uScrimStrength;    // [0..0.85] pre-blur dark scrim strength
uniform float uBgSaturation;     // 2x2 environment saturation multiplier * user slider
uniform float uHasArtwork;       // 1.0 = sample real album artwork, 0.0 = fallback gradient
uniform vec3 uAudioBands;        // x = bass (20-300Hz), y = mid (300-3500Hz), z = hi (3500-24000Hz)

vec2 rot2d(vec2 v, float angle) {
  float c = cos(angle);
  float s = sin(angle);
  return vec2(v.x * c - v.y * s, v.x * s + v.y * c);
}

vec3 sampleBlendedArtwork(vec2 uv, float mixVal) {
  // Slightly inset UV to prevent white/black border pixels on album art from bleeding in
  vec2 safeUv = clamp(uv, vec2(0.03), vec2(0.97));
  if (mixVal >= 0.999) {
    return texture(uDestArt, safeUv).rgb;
  }
  if (mixVal <= 0.001) {
    return texture(uSourceArt, safeUv).rgb;
  }
  vec3 a = texture(uSourceArt, safeUv).rgb;
  vec3 b = texture(uDestArt, safeUv).rgb;
  return mix(a, b, mixVal);
}

void main() {
  float aspect = uResolution.x / max(1.0, uResolution.y);
  float sAspect = sqrt(max(0.25, aspect));
  // Align vertical direction top-down (consistent with iOS Metal v4.1)
  float topDownY = 1.0 - vUv.y;
  vec2 p = vec2((vUv.x - 0.5) * sAspect, (topDownY - 0.5) / sAspect);
  float t = uTime;
  float bass = clamp(uAudioBands.x, 0.0, 1.0);
  float mid = clamp(uAudioBands.y, 0.0, 1.0);
  float hi = clamp(uAudioBands.z, 0.0, 1.0);

  // Full-spectrum 3-band organic color-blob breathing:
  // 90% bass + 10% mid drives quadratic geometric expansion (scale = 1 + 0.33 * m^2)
  float blobEnergy = mix(bass, mid, 0.10);
  float blobScale = 1.0 + 0.33 * (blobEnergy * blobEnergy);
  vec2 ps = p / blobScale;

  // Pre-blur saturation (2.4 / 2.0 / 2.9 / 2.4 * user slider) and dark scrim (default 0.50),
  // preserving wide dynamic range in RGBA16F for the 4-level Dual-Kawase blur to blend silkily
  float blackScrim = clamp(0.50 + (clamp(uScrimStrength, 0.0, 0.85) - 0.22) * 0.85, 0.12, 0.88);
  float satMul = clamp(uBgSaturation, 0.15, 4.5) * (1.0 + 0.166 * hi);

  if (uHasArtwork < 0.5) {
    vec2 q = rot2d(ps, t * 0.06);
    float wTop = 1.0 - smoothstep(-0.55, 0.55, q.y);
    float wSide = smoothstep(-0.45, 0.45, q.x);
    vec3 cTop = mix(uFallbackColors[0], uFallbackColors[1], wSide);
    vec3 cBot = mix(uFallbackColors[2], uFallbackColors[3], 1.0 - wSide);
    vec3 fbCol = mix(cBot, cTop, wTop);
    fbCol = (fbCol - 0.5) * (1.0 + 0.076 * bass) + 0.5;
    float fbLuma = dot(fbCol, vec3(0.2126, 0.7152, 0.0722));
    fbCol = mix(vec3(fbLuma), fbCol, min(satMul, 1.8));
    fbCol *= (1.0 - blackScrim * 0.65);
    fragColor = vec4(clamp(fbCol, -0.35, 2.0), 1.0);
    return;
  }

  float tMix = clamp(uTransitionMix, 0.0, 1.0);
  const float kTwoPi = 6.28318530718;

  // Layer 0: Full-bleed base layer (scale 1.4, parent=-1, timeScale=120s)
  float angle0 = t * (kTwoPi / 120.0);
  vec2 p0 = rot2d(ps / 1.4, -angle0);
  vec2 uv0 = p0 + 0.5;
  vec3 col = sampleBlendedArtwork(uv0, tMix);

  // Layer 1: Independent eccentric counter-rotating cloud (scale 0.7, parent=-1, timeScale=70s)
  vec2 c1 = vec2(-0.125 * max(1.0, aspect * 0.85), 0.075);
  vec2 d1 = ps - c1;
  float angle1 = -t * (kTwoPi / 70.0);
  vec2 uv1 = rot2d(d1 / 0.7, -angle1) + 0.5;
  float w1 = 0.66 * (1.0 - smoothstep(0.08, 0.78, length(d1)));
  col = mix(col, sampleBlendedArtwork(uv1, tMix), w1);

  // Layer 2: Parent-child nested orbital layer mounted inside Layer 0 (parent=0, scale 0.7, timeScale=90s)
  vec2 d2Local = p0 - vec2(0.24, 0.24);
  float angle2 = t * (kTwoPi / 90.0);
  vec2 uv2 = rot2d(d2Local / 0.7, -angle2) + 0.5;
  float w2 = 0.62 * (1.0 - smoothstep(0.06, 0.58, length(d2Local)));
  col = mix(col, sampleBlendedArtwork(uv2, tMix), w2);

  // Pre-blur bass contrast breathing (+7.6%), 2x2 environment saturation * hi shimmer (+16.6%), and dark scrim
  col = (col - 0.5) * (1.0 + 0.076 * bass) + 0.5;
  float preLuma = dot(col, vec3(0.2126, 0.7152, 0.0722));
  col = mix(vec3(preLuma), col, satMul);
  col *= (1.0 - blackScrim);

  fragColor = vec4(clamp(col, -0.35, 2.0), 1.0);
}
