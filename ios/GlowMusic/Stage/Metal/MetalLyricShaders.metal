#include <metal_stdlib>
using namespace metal;

// MARK: - 共享 Uniform 与实例数据结构（16 字节对齐，与 Swift 端 1:1 对应）

struct FluidUniforms {
    float4 fallbackColors[4]; // 无封面时的优雅回退暗色（sRGB in .xyz）
    float2 resolution;        // 视口分辨率 (fbW, fbH)
    float time;               // 流动时间（秒）
    float transitionMix;      // 切歌封面 crossfade 进度 [0..1]
    float scrimStrength;      // 暗化遮罩强度 [0..0.85]
    float bgSaturation;       // 背景饱和度倍率（含横竖屏/模式 2×2 分级）
    float bgContrast;         // 深度对比度 [0.50..1.50]
    float hasArtwork;         // 1.0=采样真实专辑封面纹理，0.0=回退渐变
    float lyricsMode;         // 0.0=封面模式，1.0=歌词模式（0.8s easeInOut 平滑过渡）
    float audioBass;          // 20-300Hz 低频（底鼓/贝斯/钢琴低音）能量 [0..1]
    float audioMid;           // 300-3500Hz 中频（人声/吉他/主旋律）能量 [0..1]
    float audioHi;            // 3500-24000Hz 高频（镲片/空气感/明亮度）能量 [0..1]
    float whiteScrimAlpha;    // 暗部丝绒防死黑兜底提亮（默认 0.10）
    float warpMix;            // 形态扭曲正弦节拍 (sin(t / 3.5) + 1) * 0.5
    float isLandscape;        // 1.0=横屏宽画幅，0.0=竖屏
    float _pad0;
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

// MARK: - 2. 原版 Apple Music 风格多层真实封面旋转渲染器 (RotatingArtworkRenderer)

static inline float2 rot2d(float2 v, float angle) {
    float c = cos(angle);
    float s = sin(angle);
    return float2(v.x * c - v.y * s, v.x * s + v.y * c);
}

static inline float3 sampleBlendedArtwork(
    texture2d<float> srcTex,
    texture2d<float> dstTex,
    sampler samp,
    float2 uv,
    float mixVal
) {
    // 略微内缩采样区，避免部分专辑封面外缘 1-2px 白边/黑框渗入流动背景
    float2 safeUv = clamp(uv, float2(0.03), float2(0.97));
    if (mixVal >= 0.999) {
        return dstTex.sample(samp, safeUv).rgb;
    }
    if (mixVal <= 0.001) {
        return srcTex.sample(samp, safeUv).rgb;
    }
    float3 a = srcTex.sample(samp, safeUv).rgb;
    float3 b = dstTex.sample(samp, safeUv).rgb;
    return mix(a, b, mixVal);
}

fragment float4 fluidFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> sourceArtTex [[texture(0)]],
    texture2d<float> destArtTex [[texture(1)]],
    sampler linearSampler [[sampler(0)]],
    constant FluidUniforms &u [[buffer(0)]]
) {
    float aspect = u.resolution.x / max(1.0, u.resolution.y);
    float sAspect = sqrt(max(0.25, aspect));
    float2 p = float2((in.uv.x - 0.5) * sAspect, (in.uv.y - 0.5) / sAspect);
    float t = u.time;
    float bass = clamp(u.audioBass, 0.0, 1.0);
    float mid = clamp(u.audioMid, 0.0, 1.0);
    float hi = clamp(u.audioHi, 0.0, 1.0);

    // 全频谱三段色块律动（对齐 MediaCoreUI rotation_vertex / rotation_fragment）：
    // 用 90% 低频 + 10% 中频混合能量的平方驱动中心向外几何缩放 scale = 1 + 0.33 * m^2，
    // 解除 bassGate，让抒情钢琴、贝斯线与人声段落同样带动色块自然呼吸
    float blobEnergy = mix(bass, mid, 0.10);
    float blobScale = 1.0 + 0.33 * (blobEnergy * blobEnergy);
    float2 ps = p / blobScale;

    // 模糊前先做饱和度（2.4 / 2.0 / 2.9 / 2.4 × 用户倍率）与暗幕压暗（默认 0.50），
    // 在 RGBA16Float 管线保留宽动态范围交给后级大核模糊充分中和，杜绝模糊后二次拉爆霓虹色
    float blackScrim = clamp(0.50 + (clamp(u.scrimStrength, 0.0, 0.85) - 0.22) * 0.85, 0.12, 0.88);
    float satMul = clamp(u.bgSaturation, 0.15, 4.5) * (1.0 + 0.166 * hi);

    if (u.hasArtwork < 0.5) {
        // 无封面曲目的优雅深丝绒回退渐变
        float2 q = rot2d(ps, t * 0.06);
        float wTop = 1.0 - smoothstep(-0.55, 0.55, q.y);
        float wSide = smoothstep(-0.45, 0.45, q.x);
        float3 cTop = mix(u.fallbackColors[0].xyz, u.fallbackColors[1].xyz, wSide);
        float3 cBot = mix(u.fallbackColors[2].xyz, u.fallbackColors[3].xyz, 1.0 - wSide);
        float3 fbCol = mix(cBot, cTop, wTop);
        fbCol = (fbCol - 0.5) * (1.0 + 0.076 * bass) + 0.5;
        float fbLuma = dot(fbCol, float3(0.2126, 0.7152, 0.0722));
        fbCol = mix(float3(fbLuma), fbCol, min(satMul, 1.8));
        fbCol *= (1.0 - blackScrim * 0.65);
        return float4(clamp(fbCol, -0.35, 2.0), 1.0);
    }

    float tMix = clamp(u.transitionMix, 0.0, 1.0);
    const float kTwoPi = 6.28318530718;

    // Layer 0: 全屏底图（scale 1.4, parent=-1, timeScale=120s），零黑边铺底旋转
    float angle0 = t * (kTwoPi / 120.0);
    float2 p0 = rot2d(ps / 1.4, -angle0);
    float2 uv0 = p0 + 0.5;
    float3 col = sampleBlendedArtwork(sourceArtTex, destArtTex, linearSampler, uv0, tMix);

    // Layer 1: 独立偏心反向旋转流云层（translate(-0.25, +0.15) * scale 0.7, parent=-1, timeScale=70s）
    float2 c1 = float2(-0.125 * max(1.0, aspect * 0.85), 0.075);
    float2 d1 = ps - c1;
    float angle1 = -t * (kTwoPi / 70.0);
    float2 uv1 = rot2d(d1 / 0.7, -angle1) + 0.5;
    float w1 = 0.66 * (1.0 - smoothstep(0.08, 0.78, length(d1)));
    float3 s1 = sampleBlendedArtwork(sourceArtTex, destArtTex, linearSampler, uv1, tMix);
    col = mix(col, s1, w1);

    // Layer 2: 挂载在 Layer 0 坐标系下的父子嵌套公转层（parent=0, scale 0.7, timeScale=90s），随底图公转并独立自转
    float2 d2Local = p0 - float2(0.24, 0.24);
    float angle2 = t * (kTwoPi / 90.0);
    float2 uv2 = rot2d(d2Local / 0.7, -angle2) + 0.5;
    float w2 = 0.62 * (1.0 - smoothstep(0.06, 0.58, length(d2Local)));
    float3 s2 = sampleBlendedArtwork(sourceArtTex, destArtTex, linearSampler, uv2, tMix);
    col = mix(col, s2, w2);

    // 模糊前色块低频对比 (+7.6%) + 2×2 环境饱和度 × 高频呼吸 (+16.6%) + 暗幕压暗（RGBA16Float 不硬截断）
    col = (col - 0.5) * (1.0 + 0.076 * bass) + 0.5;
    float preLuma = dot(col, float3(0.2126, 0.7152, 0.0722));
    col = mix(float3(preLuma), col, satMul);
    col *= (1.0 - blackScrim);

    return float4(clamp(col, -0.35, 2.0), 1.0);
}

// MARK: - 3. 原版 Apple Music Pinch 网格扭曲 + 3 步色彩控制 + 梯度抖动 (PinchRenderer)

static inline float2 applyPinchSwirl(float2 p, float2 center, float radius, float twistRad, float pull) {
    float2 disp = p - center;
    float dist = length(disp);
    if (dist < radius && dist > 1e-4) {
        float ratio = (radius - dist) / radius;
        float smoothR = ratio * ratio;
        float angle = smoothR * twistRad;
        float2 twisted = rot2d(disp, angle);
        // 轻微径向拉伸/收缩，模拟网格节点呼吸起伏
        twisted *= (1.0 - smoothR * pull);
        return center + twisted;
    }
    return p;
}

fragment float4 fluidCompositeFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> bgTex [[texture(0)]],
    sampler linearSampler [[sampler(0)]],
    constant FluidUniforms &u [[buffer(0)]]
) {
    float aspect = u.resolution.x / max(1.0, u.resolution.y);
    float sAspect = sqrt(max(0.25, aspect));
    float2 p = float2((in.uv.x - 0.5) * sAspect, (in.uv.y - 0.5) / sAspect);
    float t = u.time;

    // 1) 周期 ≈ 22s (warpTimingSpeed = 3.5) 的双核心有机 Pinch 网格扭曲
    float warpPhase = t / 3.5;
    float warpWave = (clamp(u.warpMix, 0.0, 1.0) - 0.5) * 2.0;
    float2 pCenter1 = float2(sin(warpPhase * 0.72) * 0.18, cos(warpPhase * 0.58 + 0.8) * 0.26);
    float2 pCenter2 = float2(cos(warpPhase * 0.64 + 2.6) * 0.20, sin(warpPhase * 0.76 + 1.9) * 0.28);
    float2 pw = applyPinchSwirl(p, pCenter1, 0.73, warpWave * 0.44, 0.075 * (0.65 + 0.35 * u.warpMix));
    pw = applyPinchSwirl(pw, pCenter2, 0.65, cos(warpPhase + 1.1) * 0.38, -0.055 * (0.65 + 0.35 * (1.0 - u.warpMix)));
    float2 warpedUv = clamp(float2(pw.x / max(0.001, sAspect) + 0.5, pw.y * sAspect + 0.5), float2(0.015), float2(0.985));

    half3 c = clamp(half3(bgTex.sample(linearSampler, warpedUv).rgb), 0.0h, 1.0h);

    const half3 kLumaW = half3(0.2126h, 0.7152h, 0.0722h);

    // 2) Step A: 末级叠 10% 奶白柔雾（叠在已压暗的模糊底图之上，形成克制烟熏丝绒感并防纯黑封面死黑）
    half wScrim = half(clamp(u.whiteScrimAlpha, 0.0, 0.25));
    c = mix(c, half3(1.0h), wScrim);

    // 3) Step B: 全亮度线性红/蓝丝绒色域收敛（红 -36%、蓝 -32%，灰阶与绿/黄/青 100% 恒等保真）
    half excessR = max(0.0h, c.r - max(c.g, c.b));
    c.r -= excessR * 0.305h;
    c.gb += excessR * 0.055h;

    half excessB = max(0.0h, c.b - max(c.r, c.g));
    c.b -= excessB * 0.290h;
    c.rg += excessB * 0.035h;
    c = clamp(c, 0.0h, 1.0h);

    // 4) Step C: 可选用户对比度滑块（默认 1.04 居中零附加拉艳，手调时平滑响应）
    half l2 = dot(c, kLumaW);
    half contrast = half(clamp(u.bgContrast, 0.50, 1.55));
    half cAmt = clamp(contrast - 1.04h, -0.54h, 0.51h) * 0.90h;
    if (abs(cAmt) > 0.001h) {
        half lScale = 1.0h + (l2 * (3.0h - 2.0h * l2) - 1.0h) * cAmt;
        c = clamp(c * lScale, 0.0h, 1.0h);
    }

    // 5) Step D: 纯白高亮封面可读性护眼兜底（常规封面 luma < 0.50 零干预）+ 极轻柔底部压暗
    half l3 = dot(c, kLumaW);
    half lMode = half(clamp(u.lyricsMode, 0.0, 1.0));
    half brightGuard = smoothstep(0.50h, 0.92h, l3) * mix(0.04h, 0.14h, lMode);
    c *= (1.0h - brightGuard);

    half bottomShade = smoothstep(0.74h, 1.0h, half(in.uv.y)) * 0.06h;
    c *= (1.0h - bottomShade);

    // 6) 交错梯度抖动，消除 8-bit 屏幕暗部渐变色带
    float dither = fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715)))) - 0.5;
    return float4(clamp(float3(c) + dither / 255.0, 0.0, 1.0), 1.0);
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

// 硬件双线性采样合并后的 15-tap 无损等价权重（原 29 taps 两两合并为 7 对偏移+权重，画质数学等价、带宽直降 48%）
constant float kGlowCenterWeight = 0.0692782f;
constant float kGlowBilinearOffsets[7] = {
    1.4889813f, 3.4743084f, 5.4596797f, 7.4451196f,
    9.4306543f, 11.4163060f, 13.4020948f
};
constant float kGlowBilinearWeights[7] = {
    0.1335914f, 0.1154601f, 0.0887990f, 0.0607722f,
    0.0370102f, 0.0200564f, 0.0096716f
};

fragment float4 glowGaussianBlurFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    sampler linearSampler [[sampler(0)]],
    constant GlowBlurUniforms &u [[buffer(0)]]
) {
    float sum = srcTex.sample(linearSampler, in.uv).r * kGlowCenterWeight;
    for (int i = 0; i < 7; i++) {
        float2 off = u.stepUv * kGlowBilinearOffsets[i];
        float w = kGlowBilinearWeights[i];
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
        return atlas0.sample(sharpSampler, uv).r;
    }
    float d = clamp(dof, 0.0, 3.0);
    if (d < 1.0) {
        return mix(atlas0.sample(sharpSampler, uv).r, atlas1.sample(blurSampler, uv).r, d);
    } else if (d < 2.0) {
        return mix(atlas1.sample(blurSampler, uv).r, atlas2.sample(blurSampler, uv).r, d - 1.0);
    } else {
        return mix(atlas2.sample(blurSampler, uv).r, atlas3.sample(blurSampler, uv).r, d - 2.0);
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
        float side = max(atlas0.sample(sharpSampler, in.uv - dx).r, atlas0.sample(sharpSampler, in.uv + dx).r);
        float vertical = max(atlas0.sample(sharpSampler, in.uv + dy).r, atlas0.sample(sharpSampler, in.uv - 0.48 * dy).r);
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
