#version 300 es
precision mediump float;

in highp vec2 vUv;
out vec4 fragColor;

uniform highp float uTime;
uniform highp vec2 uResolution;
uniform highp vec3 uColors[6]; // Linear RGB, precomputed on the CPU.
uniform float uScrimStrength;
uniform float uBgSaturation;
uniform float uBgContrast;

// 2D Simplex Noise (Ashima / Gustavson). The permutation exceeds FP16 range.
highp vec3 mod289(highp vec3 x) { return x - floor(x * (1.0 / 289.0)) * 289.0; }
highp vec2 mod289(highp vec2 x) { return x - floor(x * (1.0 / 289.0)) * 289.0; }
highp vec3 permute(highp vec3 x) { return mod289(((x * 34.0) + 1.0) * x); }

float snoise(highp vec2 v) {
  const highp vec4 C = vec4(
    0.211324865405187,
    0.366025403784439,
    -0.577350269189626,
    0.024390243902439
  );
  highp vec2 i = floor(v + dot(v, C.yy));
  highp vec2 x0 = v - i + dot(i, C.xx);
  vec2 i1 = (x0.x > x0.y) ? vec2(1.0, 0.0) : vec2(0.0, 1.0);
  highp vec4 x12 = x0.xyxy + C.xxzz;
  x12.xy -= i1;
  i = mod289(i);
  highp vec3 p = permute(permute(i.y + vec3(0.0, i1.y, 1.0)) + i.x + vec3(0.0, i1.x, 1.0));
  vec3 m = max(0.5 - vec3(dot(x0, x0), dot(x12.xy, x12.xy), dot(x12.zw, x12.zw)), 0.0);
  m = m * m;
  m = m * m;
  highp vec3 x = 2.0 * fract(p * C.www) - 1.0;
  vec3 h = abs(x) - 0.5;
  vec3 ox = floor(x + 0.5);
  vec3 a0 = x - ox;
  m *= 1.79284291400159 - 0.85373472095314 * (a0 * a0 + h * h);
  vec3 g;
  g.x = a0.x * x0.x + h.x * x0.y;
  g.yz = a0.yz * x12.xz + h.yz * x12.yw;
  return 130.0 * dot(m, g);
}

float anchorWeight(float distanceSquared) {
  float q = distanceSquared + 0.23;
  float inv = 1.0 / q;
  // Correct the inverse square to the original 2.15 falloff with a bounded polynomial.
  float z = max(-0.82, (1.0 - q) / (1.0 + q));
  float correction = 0.99994 + z * (0.30085 + z * (0.04463 + z * (0.08869 + z * (0.04416 + z * 0.12553))));
  return inv * inv * correction;
}

void main() {
  highp float aspect = uResolution.x / max(1.0, uResolution.y);
  highp vec2 p = vec2((vUv.x - 0.5) * aspect, vUv.y - 0.5);

  highp float t = uTime * 0.14;

  // 2-octave organic domain warping
  float n1 = snoise(p * 1.35 + vec2(t * 0.65, -t * 0.42));
  float n2 = snoise(p * 2.45 + vec2(-t * 0.38, t * 0.55) + n1 * 0.45);
  vec2 warped = p + vec2(n1 * 0.24 + n2 * 0.09, n2 * 0.22 - n1 * 0.10);

  // 6 slowly drifting Lissajous color anchors
  vec2 anchors[6];
  anchors[0] = vec2(sin(t * 0.82) * 0.34, cos(t * 0.61) * 0.42);
  anchors[1] = vec2(cos(t * 0.71 + 1.4) * 0.38, sin(t * 0.53 + 0.7) * 0.44);
  anchors[2] = vec2(sin(t * 0.58 + 2.8) * 0.32, cos(t * 0.77 + 2.1) * 0.38);
  anchors[3] = vec2(cos(t * 0.64 + 4.1) * 0.40, sin(t * 0.69 + 3.2) * 0.46);
  anchors[4] = vec2(sin(t * 0.49 + 5.2) * 0.28, cos(t * 0.46 + 4.5) * 0.36);
  anchors[5] = vec2(cos(t * 0.37 + 0.9) * 0.22, sin(t * 0.41 + 1.8) * 0.28);

  // Keep dark linear colors in range through the tone curve and sRGB conversion.
  highp vec3 colLinear = vec3(0.0);
  float totalW = 0.0;

  for (int i = 0; i < 6; i++) {
    vec2 delta = warped - anchors[i];
    float w = anchorWeight(dot(delta, delta));
    colLinear += uColors[i] * w;
    totalW += w;
  }

  colLinear /= max(totalW, 0.0001);

  // Plush dark-velvet vignette (subtle darker edges & bottom like native iOS Apple Music)
  float edgeVignette = smoothstep(1.24, 0.10, length(p * vec2(1.06, 0.88)));
  colLinear *= mix(0.56, 1.06, edgeVignette);

  // Velvet depth contrast around mid-dark linear pivot (~0.28 sRGB)
  float contrast = clamp(uBgContrast, 0.45, 1.65);
  float pivot = 0.065;
  colLinear = pivot * pow(max(colLinear / pivot, vec3(0.0001)), vec3(contrast));

  // Real-time Rec.709 saturation control (default ~0.72 yields refined Apple Music velvet restraint)
  highp float lumSat = dot(colLinear, vec3(0.2126, 0.7152, 0.0722));
  colLinear = max(mix(vec3(lumSat), colLinear, clamp(uBgSaturation, 0.0, 1.6)), vec3(0.0));

  // Smooth soft-knee luminance ceiling + velvet darkness scrim so bright covers never wash out lyrics
  float scrim = clamp(uScrimStrength, 0.0, 0.92);
  highp float lum = dot(colLinear, vec3(0.2126, 0.7152, 0.0722));
  float maxAllowedLum = mix(0.32, 0.030, scrim);
  highp float softLum = maxAllowedLum * (1.0 - exp(-lum / max(maxAllowedLum, 0.001)));
  colLinear *= softLum / max(lum, 0.0001);

  // Smooth overall velvet exposure scaling across manual scrim slider (0% bright -> 56% Apple velvet -> 85% obsidian)
  colLinear *= mix(1.16, 0.26, scrim);

  // Back to sRGB
  highp vec3 srgb = pow(max(colLinear, vec3(0.0)), vec3(1.0 / 2.2));

  fragColor = vec4(clamp(srgb, 0.0, 1.0), 1.0);
}
