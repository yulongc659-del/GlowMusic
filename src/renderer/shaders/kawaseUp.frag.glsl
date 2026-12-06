#version 300 es
precision mediump float;

in highp vec2 vUv;
out vec4 fragColor;

uniform mediump sampler2D uTexture;
uniform highp vec2 uHalfPixel;
uniform float uOffset;

// Dual-Kawase 8-tap Tent Upsample in premultiplied RGB space
void main() {
  highp vec2 o = uHalfPixel * uOffset;
  vec4 sum = vec4(0.0);
  sum += texture(uTexture, vUv + vec2(-o.x * 2.0, 0.0));
  sum += texture(uTexture, vUv + vec2(-o.x, o.y)) * 2.0;
  sum += texture(uTexture, vUv + vec2(0.0, o.y * 2.0));
  sum += texture(uTexture, vUv + vec2(o.x, o.y)) * 2.0;
  sum += texture(uTexture, vUv + vec2(o.x * 2.0, 0.0));
  sum += texture(uTexture, vUv + vec2(o.x, -o.y)) * 2.0;
  sum += texture(uTexture, vUv + vec2(0.0, -o.y * 2.0));
  sum += texture(uTexture, vUv + vec2(-o.x, -o.y)) * 2.0;
  fragColor = sum * (1.0 / 12.0);
}
