#version 300 es
precision highp float;

// Unit quad vertices [0,0]..[1,1]
layout(location = 0) in vec2 aQuadPos;

// Per-instance attributes (divisor = 1)
// aRect: (x, y, w, h) in CSS logical floating-point pixels (top-left origin)
layout(location = 1) in vec4 aRect;
// aUvRect: (u0, v0, u1, v1) in glyph atlas texture space
layout(location = 2) in vec4 aUvRect;
// aAnim: (sweepEnabled + glowStrength, baseAlpha, highlightAlpha, dofLevel [0..3])
layout(location = 3) in vec4 aAnim;
// aSweep: (distance at quad left, distance at quad right, feather radius, flags + half contour radius)
layout(location = 4) in vec4 aSweep;
// (optical center x and y in CSS pixels, depth toward the camera)
layout(location = 5) in vec3 aPerspective;

uniform vec2 uViewport; // (cssWidth, cssHeight)
uniform float uPerspectiveDistance;

out vec2 vUv;
out vec2 vScreenNorm;
out vec4 vAnim;
out float vSweepDistance;
flat out vec2 vSweepParams;
flat out vec2 vContourUv;

void main() {
  vec2 posCss = aRect.xy + aQuadPos * aRect.zw;
  vec2 norm = posCss / max(uViewport, vec2(1.0));
  vec2 ndc = vec2(norm.x * 2.0 - 1.0, 1.0 - norm.y * 2.0);

  gl_Position = vec4(ndc, 0.0, 1.0);
  if (aPerspective.z > 0.0) {
    vec2 pivot = aPerspective.xy / max(uViewport, vec2(1.0));
    vec2 local = norm - pivot;
    float depth = aPerspective.z / uPerspectiveDistance;
    float clipW = 1.0 - depth;
    vec2 pivotNdc = vec2(pivot.x * 2.0 - 1.0, 1.0 - pivot.y * 2.0);
    // Project relative to the glyph's optical center, so depth never shifts its layout anchor.
    gl_Position = vec4(pivotNdc * clipW + vec2(2.0, -2.0) * local, -depth, clipW);
    norm = pivot + local / clipW;
  }
  vUv = mix(aUvRect.xy, aUvRect.zw, aQuadPos);
  vScreenNorm = norm;
  vAnim = aAnim;
  vSweepDistance = mix(aSweep.x, aSweep.y, aQuadPos.x);
  float flags = floor(aSweep.w + 0.5);
  float contourPx = (aSweep.w - flags) * 2.0;
  vSweepParams = vec2(aSweep.z, flags);
  if (flags > 2.5) {
    // flags == 3: Apple Music tap-highlight rounded pill SDF (vContourUv carries halfSize)
    vContourUv = aRect.zw * 0.5;
  } else {
    vContourUv = contourPx * (aUvRect.zw - aUvRect.xy) / max(aRect.zw, vec2(1.0e-6));
  }
}
