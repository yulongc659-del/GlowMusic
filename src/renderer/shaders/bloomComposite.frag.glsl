#version 300 es
precision highp float;

in vec2 vUv;
out vec4 fragColor;

uniform sampler2D uBloomTight;
uniform sampler2D uBloomWide;
uniform float uIntensity;
uniform vec3 uHighlightColor;
uniform float uTintMix;
uniform vec4 uEdgeMask; // (topStart, topSolid, botSolid, botEnd) in top-down normalized Y

void main() {
  // Unified WebGL2 FBO orientation: vUv.y = 1 at top, 0 at bottom
  vec3 tight = texture(uBloomTight, vUv).rgb;
  vec3 wide = texture(uBloomWide, vUv).rgb;
  vec3 energy = (tight * 0.72 + wide * 0.92) * uIntensity;

  // Match vertical header/footer fade mask so bloom vanishes smoothly beneath top header
  float topDownY = 1.0 - vUv.y;
  float topFade = smoothstep(uEdgeMask.x, uEdgeMask.y, topDownY);
  float botFade = 1.0 - smoothstep(uEdgeMask.z, uEdgeMask.w, topDownY);
  energy *= (topFade * botFade);

  // Blend pure optical white with album highlight color
  vec3 tint = mix(vec3(1.0), uHighlightColor, clamp(uTintMix, 0.0, 1.0));
  vec3 colored = energy * tint;

  // Luminous soft shoulder curve matching original bright Apple-style radiance
  vec3 soft = vec3(1.0) - exp(-colored * 1.4);

  // Additive composite directly onto main WebGL2 framebuffer (GL_ONE, GL_ONE)
  fragColor = vec4(soft, 1.0);
}
