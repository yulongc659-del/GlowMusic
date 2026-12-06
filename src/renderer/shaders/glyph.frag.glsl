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
    return texture(uAtlas0, uv).a;
  }
  float d = clamp(dof, 0.0, 3.0);
  if (d < 1.0) {
    return mix(texture(uAtlas0, uv).a, texture(uAtlas1, uv).a, d);
  } else if (d < 2.0) {
    return mix(texture(uAtlas1, uv).a, texture(uAtlas2, uv).a, d - 1.0);
  } else {
    return mix(texture(uAtlas2, uv).a, texture(uAtlas3, uv).a, d - 2.0);
  }
}

void main() {
  float flags = vSweepParams.y;
  bool emissive = flags > 0.5 && flags < 1.5;
  float glowStrength = clamp(vAnim.x - 1.0, 0.0, 1.0);
  float mask = sampleGlyphMask(vUv, vAnim.w);
  if (vContourUv.x > 0.0 && vAnim.w < 0.65) {
    // Extend the same silhouette from nearby ink. Max-compositing preserves one solid fill.
    vec2 dx = vec2(vContourUv.x, 0.0);
    vec2 dy = vec2(0.0, vContourUv.y);
    float side = max(texture(uAtlas0, vUv - dx).a, texture(uAtlas0, vUv + dx).a);
    float vertical = max(texture(uAtlas0, vUv + dy).a, texture(uAtlas0, vUv - 0.48 * dy).a);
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
    float distance = vSweepDistance / max(vSweepParams.x, 0.001);
    wipe = 1.0 - smoothstep(-1.0, 1.0, distance);
    if (emissive || glowStrength > 0.0) {
      movingLight = smoothstep(-2.1, -0.55, distance) * (1.0 - smoothstep(-0.55, 0.85, distance));
    }
  }

  if (emissive) {
    float covered = mask * edgeFade * wipe;
    // The broad veil lingers while the tighter light follows the moving sweep.
    vec2 emission = vAnim.yz * covered * mix(vec2(0.86, 0.64), vec2(1.0), movingLight);
    fragColor = vec4(emission, 0.0, emission.x + emission.y);
    return;
  }

  // Retain a bright ink edge over the soft bloom.
  float litWipe = wipe * (1.0 - glowStrength * mix(0.065, 0.018, movingLight));
  float finalAlpha = mix(vAnim.y, vAnim.z, litWipe);
  float a = clamp(mask * finalAlpha * edgeFade, 0.0, 1.0);
  // Output strictly premultiplied white (RGB = a, A = a) for artifact-free GL_ONE, GL_ONE_MINUS_SRC_ALPHA
  fragColor = vec4(a, a, a, a);
}
