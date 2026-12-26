#version 300 es
precision highp float;

in vec2 vUv;
out vec4 fragColor;

uniform sampler2D uSourceArt;
uniform sampler2D uDestArt;
uniform float uTime;
uniform vec2 uResolution;
uniform vec3 uFallbackColors[4]; // sRGB fallback colors when no cover art is available
uniform float uTransitionMix;    // [0..1] crossfade between previous & current cover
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
  // Align vertical direction top-down (consistent with iOS Metal v3.0)
  float topDownY = 1.0 - vUv.y;
  vec2 p = vec2((vUv.x - 0.5) * aspect, topDownY - 0.5);
  float t = uTime;
  float bass = clamp(uAudioBands.x, 0.0, 1.0);
  float mid = clamp(uAudioBands.y, 0.0, 1.0);
  float hi = clamp(uAudioBands.z, 0.0, 1.0);

  // Full-spectrum 3-band organic color-blob breathing:
  // 90% bass + 10% mid drives quadratic geometric expansion (scale = 1 + 0.33 * m^2)
  float blobEnergy = mix(bass, mid, 0.10);
  float blobScale = 1.0 + 0.33 * (blobEnergy * blobEnergy);
  vec2 ps = p / blobScale;

  if (uHasArtwork < 0.5) {
    vec2 q = rot2d(ps, t * 0.06);
    float wTop = 1.0 - smoothstep(-0.55, 0.55, q.y);
    float wSide = smoothstep(-0.45, 0.45, q.x);
    vec3 cTop = mix(uFallbackColors[0], uFallbackColors[1], wSide);
    vec3 cBot = mix(uFallbackColors[2], uFallbackColors[3], 1.0 - wSide);
    vec3 fbCol = mix(cBot, cTop, wTop);
    fbCol = (fbCol - 0.5) * (1.0 + 0.076 * bass) + 0.5;
    float fbLuma = dot(fbCol, vec3(0.2126, 0.7152, 0.0722));
    fbCol = mix(vec3(fbLuma), fbCol, 1.0 + 0.166 * hi);
    fragColor = vec4(clamp(fbCol, 0.0, 1.0), 1.0);
    return;
  }

  float tMix = clamp(uTransitionMix, 0.0, 1.0);

  // Layer 0: Oversized base layer slowly rotating clockwise to anchor hue without black borders
  vec2 uv0 = rot2d(ps * 0.72, t * 0.065) + 0.5;
  vec3 col = sampleBlendedArtwork(uv0, tMix);

  // Layer 1: Large drifting cloud layer orbiting gently & spinning counter-clockwise
  vec2 c1 = vec2(sin(t * 0.11 + 0.4) * 0.18, cos(t * 0.09 + 1.1) * 0.24);
  vec2 d1 = ps - c1;
  vec2 uv1 = rot2d(d1 * 1.06, -t * 0.095 + 0.9) + 0.5;
  float w1 = 0.64 * (1.0 - smoothstep(0.10, 0.92, length(d1)));
  col = mix(col, sampleBlendedArtwork(uv1, tMix), w1);

  // Layer 2: Mid-scale diffused light patch drifting across upper/center viewport
  vec2 c2 = vec2(cos(t * 0.14 + 2.1) * 0.25, sin(t * 0.12 + 0.7) * 0.30 - 0.06);
  vec2 d2 = ps - c2;
  vec2 uv2 = rot2d(d2 * 1.42, t * 0.13 + 2.4) + 0.5;
  float w2 = 0.56 * (1.0 - smoothstep(0.06, 0.70, length(d2)));
  col = mix(col, sampleBlendedArtwork(uv2, tMix), w2);

  // Layer 3: Small accent glow layer orbiting lower viewport in opposite phase
  vec2 c3 = vec2(sin(t * 0.16 + 3.9) * 0.23, cos(t * 0.13 + 2.7) * 0.28 + 0.10);
  vec2 d3 = ps - c3;
  vec2 uv3 = rot2d(d3 * 1.82, -t * 0.17 + 4.2) + 0.5;
  float w3 = 0.45 * (1.0 - smoothstep(0.04, 0.56, length(d3)));
  col = mix(col, sampleBlendedArtwork(uv3, tMix), w3);

  // Pre-blur bass contrast breathing (+7.6%) and hi-frequency Rec.709 saturation shimmer (+16.6%)
  col = (col - 0.5) * (1.0 + 0.076 * bass) + 0.5;
  float preLuma = dot(col, vec3(0.2126, 0.7152, 0.0722));
  col = mix(vec3(preLuma), col, 1.0 + 0.166 * hi);

  fragColor = vec4(clamp(col, 0.0, 1.0), 1.0);
}
