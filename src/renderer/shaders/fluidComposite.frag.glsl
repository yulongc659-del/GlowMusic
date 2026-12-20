#version 300 es
precision highp float;

in vec2 vUv;
out vec4 fragColor;

uniform sampler2D uBackground;
uniform vec2 uResolution;
uniform float uTime;
uniform float uScrimStrength;
uniform float uBgSaturation;
uniform float uBgContrast;
uniform float uLyricsMode;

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
  float topDownY = 1.0 - vUv.y;
  vec2 p = vec2((vUv.x - 0.5) * aspect, topDownY - 0.5);
  float t = uTime;

  // Percussive 4-beat kick drum fallback pulse (matches Metal AudioBeatAnalyzer fallback)
  float beatPos = max(0.0, t) * (104.0 / 60.0);
  float phase = fract(beatPos);
  float barSlot = mod(floor(beatPos), 4.0);
  float barAccent = barSlot < 0.5 ? 1.00 : (barSlot < 1.5 ? 0.56 : (barSlot < 2.5 ? 0.86 : 0.50));
  float attack = smoothstep(0.0, 0.085, phase);
  float kickEnv = attack * exp(-max(0.0, phase - 0.065) * 4.9);
  float phraseWave = 0.88 + 0.12 * sin(beatPos * 0.39269908);
  float bass = clamp(0.03 + 0.77 * kickEnv * barAccent * phraseWave, 0.0, 0.94);

  // 1) Dual-core organic Pinch swirl driven strictly by low-end drum pulse
  vec2 pCenter1 = vec2(sin(t * 0.15) * 0.18, cos(t * 0.12 + 0.8) * 0.26);
  vec2 pCenter2 = vec2(cos(t * 0.13 + 2.6) * 0.20, sin(t * 0.16 + 1.9) * 0.28);
  vec2 pw = applyPinchSwirl(p, pCenter1, 0.73, sin(t * 0.18) * (0.42 + 0.28 * bass), 0.07 + 0.125 * bass);
  pw = applyPinchSwirl(pw, pCenter2, 0.65, cos(t * 0.15 + 1.4) * (0.36 + 0.15 * bass), -(0.05 + 0.065 * bass));
  vec2 warpedUv = vec2(pw.x / max(0.001, aspect) + 0.5, 1.0 - (pw.y + 0.5));

  // Four-corner radial low-end drum beat pulse (strictly zero in center reading zone)
  vec2 cornerDelta = vec2(vUv.x - 0.5, topDownY - 0.5) * 2.0;
  float radialCorner = smoothstep(0.45, 1.20, length(cornerDelta));
  float quadCorner = smoothstep(0.20, 0.84, abs(cornerDelta.x) * abs(cornerDelta.y));
  float cornerMask = clamp(radialCorner * 0.70 + quadCorner * 0.44, 0.0, 1.0);
  float cornerDiag = 0.5 + 0.5 * sin(t * 0.42 + (cornerDelta.x * cornerDelta.y) * 2.2);
  float cornerBeat = cornerMask * bass * (0.72 + 0.28 * cornerDiag);
  warpedUv -= vec2(cornerDelta.x, -cornerDelta.y) * (cornerBeat * 0.046);
  warpedUv = clamp(warpedUv, vec2(0.015), vec2(0.985));

  vec3 c = texture(uBackground, warpedUv).rgb;

  // 2) Step A: Vibrance-guarded saturation compensation (protects white/grey covers from muddiness)
  float luma = dot(c, vec3(0.2126, 0.7152, 0.0722));
  float maxC = max(c.r, max(c.g, c.b));
  float minC = min(c.r, min(c.g, c.b));
  float chroma = maxC - minC;
  float lowGate = smoothstep(0.008, 0.068, chroma);
  float highCalm = 1.0 - smoothstep(0.45, 0.88, chroma);
  float baseSatBoost = mix(1.04, mix(1.10, 1.72, highCalm), lowGate);
  float satFactor = clamp(uBgSaturation, 0.15, 1.80) * baseSatBoost;
  c = clamp(mix(vec3(luma), c, satFactor), 0.0, 1.0);

  // 3) Step B: BackdropLUT-equivalent mathematical curve (identity on greys, velvety pullback on pure red/blue)
  float excessR = max(0.0, c.r - max(c.g, c.b));
  float redPull = excessR * excessR * 0.30;
  c.r -= redPull;
  c.gb += redPull * 0.20;

  float excessB = max(0.0, c.b - max(c.r, c.g));
  float bluePull = excessB * excessB * 0.28;
  c.b -= bluePull;
  c.rg += bluePull * 0.16;
  c = clamp(c, 0.0, 1.0);

  // 4) Step C: Hue-preserving gentle luminance contrast (division-free C∞ S-curve, zero dark-cliff black blobs)
  float l2 = dot(c, vec3(0.2126, 0.7152, 0.0722));
  float contrast = clamp(uBgContrast, 0.50, 1.55);
  float cAmt = clamp(contrast - 1.0, -0.50, 0.55) * 1.15;
  float lScale = 1.0 + (l2 * (3.0 - 2.0 * l2) - 1.0) * cAmt;
  c = clamp(c * lScale, 0.0, 1.0);

  // 5) Step D: Adaptive linear black scrim (matching Apple Music blackScrim ~0.35 default)
  float l3 = dot(c, vec3(0.2126, 0.7152, 0.0722));
  float userScrim = clamp(uScrimStrength, 0.0, 0.85);
  float baseScrim = clamp(userScrim * 0.90 + 0.16, 0.04, 0.86);
  float lyricsM = clamp(uLyricsMode, 0.0, 1.0);
  float brightGuard = smoothstep(0.45, 0.95, l3) * mix(0.10, 0.17, lyricsM);
  float totalBlackScrim = clamp(baseScrim + brightGuard + 0.02 * lyricsM, 0.04, 0.88);
  c *= (1.0 - totalBlackScrim);

  // Smooth atmospheric swell & gentle vibrance breath in the 4 corners
  float cornerLuma = dot(c, vec3(0.2126, 0.7152, 0.0722));
  c = clamp(mix(vec3(cornerLuma), c, 1.0 + cornerBeat * 0.20), 0.0, 1.0);
  float cornerLift = cornerBeat * 0.38;
  vec3 cornerGlow = max(c, vec3(0.045)) * (cornerBeat * 0.145);
  c = clamp(c * (1.0 + cornerLift) + cornerGlow, 0.0, 1.0);

  // Gentle bottom dock shade without darkening top/side luminous bands
  float bottomShade = smoothstep(0.70, 1.0, topDownY) * 0.08;
  c *= (1.0 - bottomShade);

  // 6) Interleaved gradient noise dither (eliminates 8-bit banding)
  float dither = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715)))) - 0.5;
  fragColor = vec4(clamp(c + dither / 255.0, 0.0, 1.0), 1.0);
}
