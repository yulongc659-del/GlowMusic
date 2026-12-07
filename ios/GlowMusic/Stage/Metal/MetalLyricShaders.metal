#include <metal_stdlib>
using namespace metal;

// MARK: - 共享 Uniform 与实例数据结构（16 字节对齐，与 Swift 端 1:1 对应）

struct FluidUniforms {
    float4 colors[6];     // Linear RGB in .xyz
    float2 resolution;
    float time;
    float scrimStrength;
    float bgSaturation;
    float bgContrast;
    float2 _pad;
};

struct GlyphUniforms {
    float2 viewport;
    float perspectiveDistance;
    float _pad;
    float4 edgeMask;      // (topStart, topSolid, botSolid, botEnd) in top-down normalized Y
};

struct KawaseUniforms {
    float2 halfPixel;
    float offset;
    float _pad;
};

struct GlowBlurUniforms {
    float2 stepUv;
    float2 _pad;
};

struct BloomCompositeUniforms {
    float4 edgeMask;       // (topStart, topSolid, botSolid, botEnd) in top-down normalized Y
    float4 highlightColor; // RGB in .xyz
    float intensity;
    float tintMix;
    float2 _pad;
};

struct GlyphInstance {
    float4 rect;          // (x, y, w, h) logical pt, top-left origin
    float4 uvRect;        // (u0, v0, u1, v1)
    float4 anim;          // (sweepEnabled + glowStrength, baseAlpha, highlightAlpha, dofLevel [0..3])
    float4 sweep;         // (sweepDistLeft, sweepDistRight, feather, flags + halfContour)
    float4 perspective;   // (opticalCenterX, opticalCenterY, depthPx, 0)
};

// MARK: - 1. 全屏三角形顶点着色器（Metal Top-Left UV: (0,0)=左上, (1,1)=右下）

struct FullscreenOut {
    float4 position [[position]];
    float2 uv;
};

vertex FullscreenOut fullscreenVertex(uint vid [[vertex_id]]) {
    float2 pos = float2(float((vid << 1) & 2), float(vid & 2));
    FullscreenOut out;
    out.position = float4(pos.x * 2.0 - 1.0, 1.0 - pos.y * 2.0, 0.0, 1.0);
    out.uv = pos;
    return out;
}

// MARK: - 2. 暗丝绒流光流体背景着色器 (fluid.frag.glsl)

static inline float3 mod289_3(float3 x) { return x - floor(x * (1.0 / 289.0)) * 289.0; }
static inline float2 mod289_2(float2 x) { return x - floor(x * (1.0 / 289.0)) * 289.0; }
static inline float3 permute3(float3 x) { return mod289_3(((x * 34.0) + 1.0) * x); }

static inline float snoise2d(float2 v) {
    const float4 C = float4(
        0.211324865405187,
        0.366025403784439,
        -0.577350269189626,
        0.024390243902439
    );
    float2 i = floor(v + dot(v, C.yy));
    float2 x0 = v - i + dot(i, C.xx);
    float2 i1 = (x0.x > x0.y) ? float2(1.0, 0.0) : float2(0.0, 1.0);
    float4 x12 = x0.xyxy + C.xxzz;
    x12.xy -= i1;
    i = mod289_2(i);
    float3 p = permute3(permute3(i.y + float3(0.0, i1.y, 1.0)) + i.x + float3(0.0, i1.x, 1.0));
    float3 m = max(0.5 - float3(dot(x0, x0), dot(x12.xy, x12.xy), dot(x12.zw, x12.zw)), 0.0);
    m = m * m;
    m = m * m;
    float3 x = 2.0 * fract(p * C.www) - 1.0;
    float3 h = abs(x) - 0.5;
    float3 ox = floor(x + 0.5);
    float3 a0 = x - ox;
    m *= 1.79284291400159 - 0.85373472095314 * (a0 * a0 + h * h);
    float3 g;
    g.x = a0.x * x0.x + h.x * x0.y;
    g.yz = a0.yz * x12.xz + h.yz * x12.yw;
    return 130.0 * dot(m, g);
}

static inline float anchorWeight(float distanceSquared) {
    float q = distanceSquared + 0.17;
    float inv = 1.0 / q;
    float z = max(-0.82, (1.0 - q) / (1.0 + q));
    float correction = 0.99994 + z * (0.30085 + z * (0.04463 + z * (0.08869 + z * (0.04416 + z * 0.12553))));
    return inv * inv * correction;
}

fragment float4 fluidFragment(
    FullscreenOut in [[stage_in]],
    constant FluidUniforms &u [[buffer(0)]]
) {
    float aspect = u.resolution.x / max(1.0, u.resolution.y);
    // 与 WebGL2 垂直方向完全一致（vUv.y = 0 在底部，1 在顶部）
    float2 p = float2((in.uv.x - 0.5) * aspect, (1.0 - in.uv.y) - 0.5);

    float t = u.time * 0.14;

    float n1 = snoise2d(p * 1.35 + float2(t * 0.65, -t * 0.42));
    float n2 = snoise2d(p * 2.45 + float2(-t * 0.38, t * 0.55) + n1 * 0.45);
    float2 warped = p + float2(n1 * 0.24 + n2 * 0.09, n2 * 0.22 - n1 * 0.10);

    float2 anchors[6] = {
        float2(sin(t * 0.82) * 0.34, cos(t * 0.61) * 0.42),
        float2(cos(t * 0.71 + 1.4) * 0.38, sin(t * 0.53 + 0.7) * 0.44),
        float2(sin(t * 0.58 + 2.8) * 0.32, cos(t * 0.77 + 2.1) * 0.38),
        float2(cos(t * 0.64 + 4.1) * 0.40, sin(t * 0.69 + 3.2) * 0.46),
        float2(sin(t * 0.49 + 5.2) * 0.28, cos(t * 0.46 + 4.5) * 0.36),
        float2(cos(t * 0.37 + 0.9) * 0.22, sin(t * 0.41 + 1.8) * 0.28)
    };

    float3 colLinear = float3(0.0);
    float totalW = 0.0;
    for (int i = 0; i < 6; i++) {
        float2 delta = warped - anchors[i];
        float w = anchorWeight(dot(delta, delta));
        colLinear += u.colors[i].xyz * w;
        totalW += w;
    }
    colLinear /= max(totalW, 0.0001);

    float edgeVignette = smoothstep(1.24, 0.10, length(p * float2(1.06, 0.88)));
    colLinear *= mix(0.56, 1.06, edgeVignette);

    float contrast = clamp(u.bgContrast, 0.45, 1.65);
    float pivot = 0.065;
    colLinear = pivot * pow(max(colLinear / pivot, float3(0.0001)), float3(contrast));

    float lumSat = dot(colLinear, float3(0.2126, 0.7152, 0.0722));
    colLinear = max(mix(float3(lumSat), colLinear, clamp(u.bgSaturation, 0.0, 1.6)), float3(0.0));

    float scrim = clamp(u.scrimStrength, 0.0, 0.92);
    float lum = dot(colLinear, float3(0.2126, 0.7152, 0.0722));
    float maxAllowedLum = mix(0.24, 0.025, scrim);
    float softLum = maxAllowedLum * (1.0 - exp(-lum / max(maxAllowedLum, 0.001)));
    colLinear *= softLum / max(lum, 0.0001);

    colLinear *= mix(1.00, 0.24, scrim);

    float3 srgb = pow(max(colLinear, float3(0.0)), float3(1.0 / 2.2));
    return float4(clamp(srgb, 0.0, 1.0), 1.0);
}

// MARK: - 3. 流光背景合成 + 交错梯度抖动 (fluidComposite.frag.glsl)

fragment float4 fluidCompositeFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> bgTex [[texture(0)]],
    sampler linearSampler [[sampler(0)]]
) {
    float3 srgb = bgTex.sample(linearSampler, in.uv).rgb;
    float dither = fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715)))) - 0.5;
    return float4(srgb + dither / 255.0, 1.0);
}

// MARK: - 4. Dual-Kawase 降采样与升采样 (kawaseDown / kawaseUp)

fragment float4 kawaseDownFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    sampler linearSampler [[sampler(0)]],
    constant KawaseUniforms &u [[buffer(0)]]
) {
    float2 o = u.halfPixel * u.offset;
    float4 sum = srcTex.sample(linearSampler, in.uv) * 4.0;
    sum += srcTex.sample(linearSampler, in.uv - o.xy);
    sum += srcTex.sample(linearSampler, in.uv + o.xy);
    sum += srcTex.sample(linearSampler, in.uv + float2(o.x, -o.y));
    sum += srcTex.sample(linearSampler, in.uv - float2(o.x, -o.y));
    return sum * 0.125;
}

fragment float4 kawaseUpFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    sampler linearSampler [[sampler(0)]],
    constant KawaseUniforms &u [[buffer(0)]]
) {
    float2 o = u.halfPixel * u.offset;
    float4 sum = float4(0.0);
    sum += srcTex.sample(linearSampler, in.uv + float2(-o.x * 2.0, 0.0));
    sum += srcTex.sample(linearSampler, in.uv + float2(-o.x, o.y)) * 2.0;
    sum += srcTex.sample(linearSampler, in.uv + float2(0.0, o.y * 2.0));
    sum += srcTex.sample(linearSampler, in.uv + float2(o.x, o.y)) * 2.0;
    sum += srcTex.sample(linearSampler, in.uv + float2(o.x * 2.0, 0.0));
    sum += srcTex.sample(linearSampler, in.uv + float2(o.x, -o.y)) * 2.0;
    sum += srcTex.sample(linearSampler, in.uv + float2(0.0, -o.y * 2.0));
    sum += srcTex.sample(linearSampler, in.uv + float2(-o.x, -o.y)) * 2.0;
    return sum * (1.0 / 12.0);
}

// MARK: - 5. Apple 轮廓外光可分离高斯模糊与合成 (CALayer.shadowRadius 1:1 对齐)

constant float kGlowGaussianWeights[15] = {
    0.0692782f, 0.0682677f, 0.0653237f, 0.0606964f, 0.0547637f,
    0.0479799f, 0.0408191f, 0.0337213f, 0.0270509f, 0.0210716f,
    0.0159386f, 0.0117068f, 0.0083496f, 0.0057827f, 0.0038889f
};

fragment float4 glowGaussianBlurFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    sampler linearSampler [[sampler(0)]],
    constant GlowBlurUniforms &u [[buffer(0)]]
) {
    float sum = srcTex.sample(linearSampler, in.uv).r * kGlowGaussianWeights[0];
    for (int i = 1; i <= 14; i++) {
        float2 off = u.stepUv * float(i);
        float w = kGlowGaussianWeights[i];
        sum += (srcTex.sample(linearSampler, in.uv + off).r + srcTex.sample(linearSampler, in.uv - off).r) * w;
    }
    return float4(sum, sum, sum, 1.0);
}

fragment float4 bloomCompositeFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> glowTex [[texture(0)]],
    sampler linearSampler [[sampler(0)]],
    constant BloomCompositeUniforms &u [[buffer(0)]]
) {
    float g = glowTex.sample(linearSampler, in.uv).r;

    // Metal 全屏纹理 UV.y = 0 在顶部、1 在底部，天然就是 topDownY
    float topDownY = in.uv.y;
    float topFade = smoothstep(u.edgeMask.x, u.edgeMask.y, topDownY);
    float botFade = 1.0 - smoothstep(u.edgeMask.z, u.edgeMask.w, topDownY);
    float energy = clamp(g * u.intensity * topFade * botFade, 0.0, 0.95);

    float3 tint = mix(float3(1.0), u.highlightColor.xyz, clamp(u.tintMix, 0.0, 1.0));
    return float4(tint * energy, energy);
}

// MARK: - 6. 实例化字形顶点与片元着色器 (glyph.vert.glsl / glyph.frag.glsl)

struct GlyphOut {
    float4 position [[position]];
    float2 uv;
    float2 screenNorm;
    float4 anim;
    float sweepDistance;
    float2 sweepParams [[flat]];
    float2 contourUv [[flat]];
};

constant float2 kUnitQuad[6] = {
    float2(0.0, 0.0), float2(1.0, 0.0), float2(0.0, 1.0),
    float2(1.0, 0.0), float2(1.0, 1.0), float2(0.0, 1.0)
};

vertex GlyphOut glyphVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device GlyphInstance *instances [[buffer(0)]],
    constant GlyphUniforms &u [[buffer(1)]]
) {
    float2 quadPos = kUnitQuad[vid];
    GlyphInstance inst = instances[iid];

    float2 posCss = inst.rect.xy + quadPos * inst.rect.zw;
    float2 norm = posCss / max(u.viewport, float2(1.0));
    float2 ndc = float2(norm.x * 2.0 - 1.0, 1.0 - norm.y * 2.0);

    float4 clipPos = float4(ndc, 0.0, 1.0);
    if (inst.perspective.z > 0.0) {
        float2 pivot = inst.perspective.xy / max(u.viewport, float2(1.0));
        float2 local = norm - pivot;
        float depth = inst.perspective.z / max(1.0, u.perspectiveDistance);
        float clipW = max(0.05, 1.0 - depth);
        float2 pivotNdc = float2(pivot.x * 2.0 - 1.0, 1.0 - pivot.y * 2.0);
        // Metal 裁剪空间 Z 为 [0, clipW]，设 z=0.0 避免负深度被近平面裁剪，同时保留完整 1/clipW 透视放大
        clipPos = float4(pivotNdc * clipW + float2(2.0, -2.0) * local, 0.0, clipW);
        norm = pivot + local / clipW;
    }

    GlyphOut out;
    out.position = clipPos;
    out.uv = mix(inst.uvRect.xy, inst.uvRect.zw, quadPos);
    out.screenNorm = norm;
    out.anim = inst.anim;
    out.sweepDistance = mix(inst.sweep.x, inst.sweep.y, quadPos.x);
    float flags = floor(inst.sweep.w + 0.5);
    float contourPx = (inst.sweep.w - flags) * 2.0;
    out.sweepParams = float2(inst.sweep.z, flags);
    if (flags > 2.5) {
        // flags == 3: 原版点按高亮圆角底板（16pt 圆角解析 SDF，contourUv 携带 halfSize）
        out.contourUv = inst.rect.zw * 0.5;
    } else {
        out.contourUv = contourPx * (inst.uvRect.zw - inst.uvRect.xy) / max(inst.rect.zw, float2(1.0e-6));
    }
    return out;
}

static inline float sampleGlyphMask(
    float2 uv,
    float dof,
    texture2d<float> atlas0,
    texture2d<float> atlas1,
    texture2d<float> atlas2,
    texture2d<float> atlas3,
    sampler sharpSampler,
    sampler blurSampler
) {
    if (dof <= 0.002) {
        return atlas0.sample(sharpSampler, uv).a;
    }
    float d = clamp(dof, 0.0, 3.0);
    if (d < 1.0) {
        return mix(atlas0.sample(sharpSampler, uv).a, atlas1.sample(blurSampler, uv).a, d);
    } else if (d < 2.0) {
        return mix(atlas1.sample(blurSampler, uv).a, atlas2.sample(blurSampler, uv).a, d - 1.0);
    } else {
        return mix(atlas2.sample(blurSampler, uv).a, atlas3.sample(blurSampler, uv).a, d - 2.0);
    }
}

fragment float4 glyphFragment(
    GlyphOut in [[stage_in]],
    texture2d<float> atlas0 [[texture(0)]],
    texture2d<float> atlas1 [[texture(1)]],
    texture2d<float> atlas2 [[texture(2)]],
    texture2d<float> atlas3 [[texture(3)]],
    sampler sharpSampler [[sampler(0)]],
    sampler blurSampler [[sampler(1)]],
    constant GlyphUniforms &u [[buffer(0)]]
) {
    float flags = in.sweepParams.y;
    if (flags > 2.5) {
        // 解析圆角矩形 SDF：对齐 Apple Music highlightView（白底 8%、圆角 16pt）并服从上下 edgeMask 柔化
        float2 halfSize = max(in.contourUv, float2(1.0));
        float r = min(in.sweepParams.x, min(halfSize.x, halfSize.y));
        float2 q = abs(in.uv) - (halfSize - float2(r));
        float dist = length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - r;
        float aa = max(0.5, fwidth(dist));
        float pillMask = 1.0 - smoothstep(-aa, aa, dist);
        if (pillMask <= 0.001) discard_fragment();
        float topFade = smoothstep(u.edgeMask.x, u.edgeMask.y, in.screenNorm.y);
        float botFade = 1.0 - smoothstep(u.edgeMask.z, u.edgeMask.w, in.screenNorm.y);
        float a = clamp(pillMask * in.anim.y * topFade * botFade, 0.0, 1.0);
        return float4(a, a, a, a);
    }
    bool emissive = (flags > 0.5 && flags < 1.5);
    float glowStrength = clamp(in.anim.x - 1.0, 0.0, 1.0);

    float mask = sampleGlyphMask(in.uv, in.anim.w, atlas0, atlas1, atlas2, atlas3, sharpSampler, blurSampler);
    if (in.contourUv.x > 0.0 && in.anim.w < 0.65) {
        float2 dx = float2(in.contourUv.x, 0.0);
        float2 dy = float2(0.0, in.contourUv.y);
        float side = max(atlas0.sample(sharpSampler, in.uv - dx).a, atlas0.sample(sharpSampler, in.uv + dx).a);
        float vertical = max(atlas0.sample(sharpSampler, in.uv + dy).a, atlas0.sample(sharpSampler, in.uv - 0.48 * dy).a);
        float edgeStrength = mix(0.70, 0.42, glowStrength) * (1.0 - smoothstep(0.0, 0.65, in.anim.w));
        mask = max(mask, max(side, vertical) * edgeStrength);
    }
    if (mask <= 0.001) discard_fragment();

    float edgeFade = 1.0;
    if (flags < 1.5) {
        float topFade = smoothstep(u.edgeMask.x, u.edgeMask.y, in.screenNorm.y);
        float botFade = 1.0 - smoothstep(u.edgeMask.z, u.edgeMask.w, in.screenNorm.y);
        edgeFade = topFade * botFade;
        if (edgeFade <= 0.001) discard_fragment();
    }

    float wipe = 0.0;
    float movingLight = 0.0;
    if (in.anim.x > 0.5) {
        // 对齐 Apple Music LineProgressGradientView (30pt 线性渐变 [1.0 -> 0.0])：
        // sweepDistance = pixelX - frontX，[-feather, 0] 线性过渡 1 -> 0
        float dist = in.sweepDistance / max(in.sweepParams.x, 0.001);
        wipe = clamp(-dist, 0.0, 1.0);
        if (emissive || glowStrength > 0.0) {
            movingLight = smoothstep(-1.55, -0.78, dist) * (1.0 - smoothstep(-0.78, -0.08, dist));
        }
    }

    if (emissive) {
        // 对齐 Apple Music lineView.maskView = wordsContainerView × gradientView
        float litAlpha = mix(in.anim.y, in.anim.z, wipe);
        float e = clamp(mask * litAlpha * edgeFade, 0.0, 1.0);
        return float4(e, e, e, e);
    }

    float litWipe = wipe * (1.0 - glowStrength * mix(0.065, 0.018, movingLight));
    float finalAlpha = mix(in.anim.y, in.anim.z, litWipe);
    float a = clamp(mask * finalAlpha * edgeFade, 0.0, 1.0);
    return float4(a, a, a, a);
}
