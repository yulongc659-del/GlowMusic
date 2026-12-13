#version 300 es
precision highp float;

in vec2 vUv;
out vec4 fragColor;

uniform sampler2D uGlowTex;
uniform float uIntensity;
uniform vec3 uHighlightColor;
uniform float uTintMix;
uniform vec4 uEdgeMask; // (topStart, topSolid, botSolid, botEnd) in top-down normalized Y

void main() {
  float g = texture(uGlowTex, vUv).r;

  // WebGL2 FBO orientation: vUv.y = 1 at top, 0 at bottom
  float topDownY = 1.0 - vUv.y;
  float topFade = smoothstep(uEdgeMask.x, uEdgeMask.y, topDownY);
  float botFade = 1.0 - smoothstep(uEdgeMask.z, uEdgeMask.w, topDownY);
  float energy = clamp(g * uIntensity * topFade * botFade, 0.0, 0.95);

  vec3 tint = mix(vec3(1.0), uHighlightColor, clamp(uTintMix, 0.0, 1.0));
  fragColor = vec4(tint * energy, energy);
}
