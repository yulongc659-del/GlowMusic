#version 300 es
precision highp float;

in vec2 vUv;
in vec2 vScreenNorm;
in vec4 vAnim; // (sweepEnabled, baseAlpha, highlightAlpha, dofLevel)
in float vSweepDistance;
flat in vec2 vSweepParams; // (feather radius, flags: 0=lyric, 1=emissive, 2=solidNoMask)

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
  float mask = sampleGlyphMask(vUv, vAnim.w);
  if (mask <= 0.001) discard;

  // Apple Music smooth top & bottom edge vignette so lyrics glide seamlessly behind header/dock
  float edgeFade = 1.0;
  if (flags < 1.5) {
    float topFade = smoothstep(uEdgeMask.x, uEdgeMask.y, vScreenNorm.y);
    float botFade = 1.0 - smoothstep(uEdgeMask.z, uEdgeMask.w, vScreenNorm.y);
    edgeFade = topFade * botFade;
    if (edgeFade <= 0.001) discard;
  }

  float baseAlpha = vAnim.y;
  float hiAlpha = vAnim.z;

  float finalAlpha = baseAlpha;
  if (vAnim.x > 0.5) {
    float feather = vSweepParams.x;
    float wipe = 1.0 - smoothstep(-feather, feather, vSweepDistance);
    finalAlpha = mix(baseAlpha, hiAlpha, wipe);
  }

  float a = clamp(mask * finalAlpha * edgeFade, 0.0, 1.0);
  // Output strictly premultiplied white (RGB = a, A = a) for artifact-free GL_ONE, GL_ONE_MINUS_SRC_ALPHA
  fragColor = vec4(a, a, a, a);
}
