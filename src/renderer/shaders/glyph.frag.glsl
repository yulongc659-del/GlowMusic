#version 300 es
precision highp float;

in vec2 vUv;
in vec2 vScreenNorm;
in vec4 vAnim; // (sweepEnabled + glowStrength, baseAlpha, highlightAlpha, dofLevel)
in float vSweepDistance;
flat in vec2 vSweepParams; // (feather radius, flags: 0=lyric, 1=emissive, 2=solidNoMask)
flat in vec2 vContourUv;

uniform sampler2D uAtlas0; // Sharp High-DPI glyph atlas (LINEAR_MIPMAP_LINEAR)
uniform sampler2D uAtlas1; // Pre-baked light DOF blur atlas
uniform sampler2D uAtlas2; // Pre-baked medium DOF blur atlas
uniform sampler2D uAtlas3; // Pre-baked deep DOF blur atlas
uniform vec4 uEdgeMask;    // (topStart, topSolid, botSolid, botEnd) in normalized viewport Y

out vec4 fragColor;

float sampleGlyphMask(vec2 uv, float dof) {
  if (dof <= 0.002) {
    return texture(uAtlas0, uv).r;
  }
  float d = clamp(dof, 0.0, 3.0);
  if (d < 1.0) {
    return mix(texture(uAtlas0, uv).r, texture(uAtlas1, uv).r, d);
  } else if (d < 2.0) {
    return mix(texture(uAtlas1, uv).r, texture(uAtlas2, uv).r, d - 1.0);
  } else {
    return mix(texture(uAtlas2, uv).r, texture(uAtlas3, uv).r, d - 2.0);
  }
}

void main() {
  float flags = vSweepParams.y;
  if (flags > 2.5) {
    // Analytic rounded-rectangle SDF: matches Apple Music / iOS v3.0 tap-feedback pill (16pt radius, 8% white)
    vec2 halfSize = max(vContourUv, vec2(1.0));
    float r = min(vSweepParams.x, min(halfSize.x, halfSize.y));
    vec2 q = abs(vUv) - (halfSize - vec2(r));
    float dist = length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - r;
    float aa = max(0.5, fwidth(dist));
    float pillMask = 1.0 - smoothstep(-aa, aa, dist);
    if (pillMask <= 0.001) discard;
    float topFade = smoothstep(uEdgeMask.x, uEdgeMask.y, vScreenNorm.y);
    float botFade = 1.0 - smoothstep(uEdgeMask.z, uEdgeMask.w, vScreenNorm.y);
    float a = clamp(pillMask * vAnim.y * topFade * botFade, 0.0, 1.0);
    fragColor = vec4(a, a, a, a);
    return;
  }
  bool emissive = flags > 0.5 && flags < 1.5;
  float glowStrength = clamp(vAnim.x - 1.0, 0.0, 1.0);
  float mask = sampleGlyphMask(vUv, vAnim.w);
  if (vContourUv.x > 0.0 && vAnim.w < 0.65) {
    vec2 dx = vec2(vContourUv.x, 0.0);
    vec2 dy = vec2(0.0, vContourUv.y);
    float side = max(texture(uAtlas0, vUv - dx).r, texture(uAtlas0, vUv + dx).r);
    float vertical = max(texture(uAtlas0, vUv + dy).r, texture(uAtlas0, vUv - 0.48 * dy).r);
    float edgeStrength = mix(0.70, 0.42, glowStrength) * (1.0 - smoothstep(0.0, 0.65, vAnim.w));
    mask = max(mask, max(side, vertical) * edgeStrength);
  }
  if (mask <= 0.001) discard;

  // Apple Music smooth top & bottom edge vignette so lyrics glide seamlessly behind header/dock
  float edgeFade = 1.0;
  if (flags < 1.5) {
    float topFade = smoothstep(uEdgeMask.x, uEdgeMask.y, vScreenNorm.y);
    float botFade = 1.0 - smoothstep(uEdgeMask.z, uEdgeMask.w, vScreenNorm.y);
    edgeFade = topFade * botFade;
    if (edgeFade <= 0.001) discard;
  }

  float wipe = 0.0;
  float movingLight = 0.0;
  if (vAnim.x > 0.5) {
    // 对齐 Apple Music LineProgressGradientView (线性渐变 [1.0 -> 0.0])：
    // sweepDistance = pixelX - frontX，[-feather, 0] 线性过渡 1 -> 0
    float distance = vSweepDistance / max(vSweepParams.x, 0.001);
    wipe = clamp(-distance, 0.0, 1.0);
    if (emissive || glowStrength > 0.0) {
      movingLight = smoothstep(-1.55, -0.78, distance) * (1.0 - smoothstep(-0.78, -0.08, distance));
    }
  }

  if (emissive) {
    // 严格跟随扫光进度（未唱部分 baseAlpha=0 -> 绝不提前给灰字套白光框）
    float alpha = mix(vAnim.y, vAnim.z, wipe);
    float e = clamp(mask * alpha * edgeFade, 0.0, 1.0);
    fragColor = vec4(e, e, e, 1.0);
    return;
  }

  float litWipe = wipe * (1.0 - glowStrength * mix(0.065, 0.018, movingLight));
  float finalAlpha = mix(vAnim.y, vAnim.z, litWipe);
  float a = clamp(mask * finalAlpha * edgeFade, 0.0, 1.0);
  // Output strictly premultiplied white (RGB = a, A = a) for artifact-free GL_ONE, GL_ONE_MINUS_SRC_ALPHA
  fragColor = vec4(a, a, a, a);
}
