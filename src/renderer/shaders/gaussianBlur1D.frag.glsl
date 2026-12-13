#version 300 es
precision highp float;

in vec2 vUv;
out vec4 fragColor;

uniform sampler2D uTexture;
uniform vec2 uTexelStep; // (1/w, 0) for horizontal or (0, 1/h) for vertical
uniform float uSigmaPx;  // Gaussian standard deviation in texels

void main() {
  float sigma = max(0.35, uSigmaPx);
  int radius = min(28, int(ceil(sigma * 2.6)));
  float invTwoSigmaSq = 0.5 / (sigma * sigma);

  float sum = texture(uTexture, vUv).r;
  float weightSum = 1.0;

  for (int i = 1; i <= 28; i++) {
    if (i > radius) break;
    float fi = float(i);
    float w = exp(-fi * fi * invTwoSigmaSq);
    vec2 off = uTexelStep * fi;
    vec2 uvPos = vUv + off;
    vec2 uvNeg = vUv - off;
    // Edge-zero clamp matching MPSImageGaussianBlur.edgeMode = .zero
    float sPos = (uvPos.x >= 0.0 && uvPos.x <= 1.0 && uvPos.y >= 0.0 && uvPos.y <= 1.0)
      ? texture(uTexture, uvPos).r : 0.0;
    float sNeg = (uvNeg.x >= 0.0 && uvNeg.x <= 1.0 && uvNeg.y >= 0.0 && uvNeg.y <= 1.0)
      ? texture(uTexture, uvNeg).r : 0.0;
    sum += (sPos + sNeg) * w;
    weightSum += 2.0 * w;
  }

  float v = sum / max(weightSum, 1.0e-5);
  fragColor = vec4(v, v, v, 1.0);
}
