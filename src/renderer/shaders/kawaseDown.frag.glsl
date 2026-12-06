#version 300 es
precision mediump float;

in highp vec2 vUv;
out vec4 fragColor;

uniform mediump sampler2D uTexture;
uniform highp vec2 uHalfPixel;
uniform float uOffset;

// Dual-Kawase 5-tap Downsample in premultiplied RGB space
void main() {
  highp vec2 o = uHalfPixel * uOffset;
  vec4 sum = texture(uTexture, vUv) * 4.0;
  sum += texture(uTexture, vUv - o.xy);
  sum += texture(uTexture, vUv + o.xy);
  sum += texture(uTexture, vUv + vec2(o.x, -o.y));
  sum += texture(uTexture, vUv - vec2(o.x, -o.y));
  fragColor = sum * 0.125;
}
