#version 300 es
precision highp float;

in vec2 vUv;
out vec4 fragColor;

uniform sampler2D uTexture;
uniform vec2 uStepUv;

// 15-tap separable Gaussian weights matching iOS v3.0 CALayer.shadowRadius 1:1
const float kWeights[15] = float[15](
  0.0692782, 0.0682677, 0.0653237, 0.0606964, 0.0547637,
  0.0479799, 0.0408191, 0.0337213, 0.0270509, 0.0210716,
  0.0159386, 0.0117068, 0.0083496, 0.0057827, 0.0038889
);

void main() {
  float sum = texture(uTexture, vUv).r * kWeights[0];
  for (int i = 1; i <= 14; i++) {
    vec2 off = uStepUv * float(i);
    float w = kWeights[i];
    sum += (texture(uTexture, vUv + off).r + texture(uTexture, vUv - off).r) * w;
  }
  fragColor = vec4(sum, sum, sum, 1.0);
}
