#version 300 es
precision mediump float;

in highp vec2 vUv;
out vec4 fragColor;

uniform mediump sampler2D uBackground;

void main() {
  vec3 srgb = texture(uBackground, vUv).rgb;
  // Interleaved gradient noise, one output LSB peak-to-peak.
  highp float dither = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715)))) - 0.5;
  fragColor = vec4(srgb + dither / 255.0, 1.0);
}
