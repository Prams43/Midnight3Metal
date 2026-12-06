#include "gpu/backend.h"
#include "gpu/metal.h"
#include "gpu/metal_shaders.h"
#include "gpu/shaders.h"
#include "gpu/texture.h"
#include "gpu/vertex.h"
#include "core/hitch_prof.h"
#include "core/input.h"
#include "core/log.h"
#include "kernel/kernel.h"

#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h>
#import <dispatch/dispatch.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace gpu {

namespace {

CAMetalLayer* g_metal_layer = nil;
std::atomic<uint32_t> g_presented_frames{0};
std::atomic<float> g_res_scale{1.0f};
std::atomic<bool> g_aniso_enabled{true};
std::atomic<bool> g_motion_blur_enabled{false};
std::atomic<uint32_t> g_target_fps{60};
std::atomic<uint32_t> g_underglow_neon{1};  // 0=Off, 1=Cyan (default), 2..10 colors/rainbow

std::mutex g_minimap_lock;
MinimapConfig g_minimap_cfg{};

struct MinimapFrameState {
    bool active = false;
    bool hidden = false;
    float orig_x = 0.0f, orig_y = 0.0f, orig_w = 0.0f, orig_h = 0.0f;
    float dx = 0.0f, dy = 0.0f;
};
MinimapFrameState g_minimap_frame{};

struct MetalVertex {
    float v[16][4];
};

static const char* kMetalPassthroughShader = R"(
#include <metal_stdlib>
using namespace metal;

struct VertexIn {
    float4 position [[attribute(0)]];
    float4 color [[attribute(3)]];
    float4 uv [[attribute(9)]];
};

struct VertexOut {
    float4 position [[position]];
    float4 color;
    float2 uv;
};

vertex VertexOut vertex_main(VertexIn in [[stage_in]]) {
    VertexOut out;
    out.position = in.position;
    out.color = in.color;
    out.uv = in.uv.xy;
    return out;
}

fragment float4 fragment_main(VertexOut in [[stage_in]],
                              texture2d<float> tex0 [[texture(0)]],
                              sampler samp0 [[sampler(0)]]) {
    return in.color * tex0.sample(samp0, in.uv);
}
)";

static const char* kMetalBlitShader = R"(
#include <metal_stdlib>
using namespace metal;

struct BlitOut {
    float4 position [[position]];
    float2 uv;
};

vertex BlitOut blit_vs(uint vid [[vertex_id]]) {
    float2 pos[3] = { float2(-1.0f, -1.0f), float2(3.0f, -1.0f), float2(-1.0f, 3.0f) };
    float2 uv[3]  = { float2(0.0f, 1.0f),   float2(2.0f, 1.0f),  float2(0.0f, -1.0f) };
    BlitOut o;
    o.position = float4(pos[vid], 0.0f, 1.0f);
    o.uv = uv[vid];
    return o;
}

fragment float4 blit_fs_opaque(BlitOut in [[stage_in]],
                               texture2d<float> tex [[texture(0)]],
                               sampler smp [[sampler(0)]]) {
    float4 c = tex.sample(smp, in.uv);
    return float4(c.rgb, 1.0f);
}

fragment float4 blit_fs_rgba(BlitOut in [[stage_in]],
                             texture2d<float> tex [[texture(0)]],
                             sampler smp [[sampler(0)]]) {
    return tex.sample(smp, in.uv);
}

fragment float4 speed_blur_fs(BlitOut in [[stage_in]],
                              texture2d<float> tex [[texture(0)]],
                              sampler smp [[sampler(0)]],
                              constant float& strength [[buffer(0)]]) {
    // Keep the road ahead and player car crisp; smoothly fade speed blur toward the outer edges.
    float2 d = (in.uv - float2(0.5f, 0.56f)) * float2(1.0f, 1.25f);
    float edge = smoothstep(0.22f, 0.72f, length(d));
    float a = clamp(strength * 0.48f * edge, 0.0f, 0.42f);
    float4 c = tex.sample(smp, in.uv);
    return float4(c.rgb, a);
}

struct ClearOut {
    float4 position [[position]];
};

vertex ClearOut clear_vs(uint vid [[vertex_id]], constant float& depth_z [[buffer(0)]]) {
    float2 pos[3] = { float2(-1.0f, -1.0f), float2(3.0f, -1.0f), float2(-1.0f, 3.0f) };
    ClearOut o;
    o.position = float4(pos[vid], depth_z, 1.0f);
    return o;
}

fragment float4 clear_fs(constant float4& col [[buffer(0)]]) {
    return col;
}

struct DepthCopyOut {
    float depth [[depth(any)]];
};

fragment DepthCopyOut depth_copy_fs(BlitOut in [[stage_in]],
                                    depth2d<float> depthTex [[texture(0)]]) {
    const uint2 srcSize = uint2(depthTex.get_width(), depthTex.get_height());
    const uint2 coord = min(uint2(in.uv * float2(srcSize)), srcSize - uint2(1u));
    DepthCopyOut o;
    o.depth = depthTex.read(coord, 0);
    return o;
}

struct HeadlightBeamData {
    float4 lp;   // xyz = world position, w = range
    float4 ld;   // xyz = normalized direction, w = cos(outer_half_angle)
    float4 col;  // rgb = warm tint, a = strength
    float4 ext;  // x = cos(inner_half_angle), yzw = 0
};

struct HeadlightBeamUniforms {
    float4 m0, m1, m2, m3;  // inverse(view * proj) rows
    float4 vp;              // viewport x, y, w, h in physical target pixels
    float4 z;               // min_z, max_z, beam_count, 0
    HeadlightBeamData beams[4];
};

fragment float4 headlight_beam_fs(BlitOut in [[stage_in]],
                                  depth2d<float> depthTex [[texture(0)]],
                                  constant HeadlightBeamUniforms& u [[buffer(0)]]) {
    const uint2 px = uint2(in.position.xy);
    const float d = depthTex.read(px, 0);
    const float2 ndc = float2((in.position.x - u.vp.x) / max(u.vp.z, 1.0f) * 2.0f - 1.0f,
                              1.0f - (in.position.y - u.vp.y) / max(u.vp.w, 1.0f) * 2.0f);
    const float zn = (d - u.z.x) / max(u.z.y - u.z.x, 1e-6f);
    const float4 w = ndc.x * u.m0 + ndc.y * u.m1 + zn * u.m2 + u.m3;
    const float3 wp = w.xyz / w.w;
    float3 nrm = cross(dfdy(wp), dfdx(wp));
    const float nlen = length(nrm);
    nrm = (nlen > 1e-9f) ? (nrm / nlen) : float3(0.0f, 1.0f, 0.0f);
    if (d >= u.z.y - 1e-5f) return float4(0.0f);

    float3 total = float3(0.0f);
    const int count = int(u.z.z);
    for (int bi = 0; bi < count && bi < 4; ++bi) {
        const HeadlightBeamData b = u.beams[bi];
        const float3 tl = b.lp.xyz - wp;
        const float3 bn = (dot(nrm, tl) < 0.0f) ? -nrm : nrm;
        const float dist = length(tl);
        if (dist > b.lp.w || dist < 0.25f) continue;
        const float3 L = tl / dist;
        const float cd = dot(-L, b.ld.xyz);
        if (cd <= b.ld.w) continue;
        const float cone = smoothstep(b.ld.w, b.ext.x, cd);
        const float ndl = clamp(0.22f + 3.0f * max(dot(bn, L), 0.0f), 0.0f, 1.0f);
        float fall = clamp(1.0f - dist / b.lp.w, 0.0f, 1.0f);
        fall *= fall;
        total += b.col.rgb * (b.col.a * cone * fall * ndl);
    }
    return float4(total, 0.0f);
}

struct UnderglowUniforms {
    float4 m0, m1, m2, m3;  // inverse(view * proj) rows
    float4 r0, r1, r2, r3;  // car axes (right, up, back) and world origin + intensity in r3.w
    float4 vp;              // viewport x, y, w, h in physical target pixels
    float4 z;               // min_z, max_z, half_w, half_l
    float4 col;             // rgb = neon color, a = spill_scale
};

fragment float4 underglow_neon_fs(BlitOut in [[stage_in]],
                                  depth2d<float> depthTex [[texture(0)]],
                                  constant UnderglowUniforms& u [[buffer(0)]]) {
    if (in.position.x < u.vp.x || in.position.x > u.vp.x + u.vp.z ||
        in.position.y < u.vp.y || in.position.y > u.vp.y + u.vp.w) return float4(0.0f);
    const uint2 px = uint2(in.position.xy);
    const float d = depthTex.read(px, 0);
    if (d >= u.z.y - 1e-5f) return float4(0.0f);
    const float2 ndc = float2((in.position.x - u.vp.x) / max(u.vp.z, 1.0f) * 2.0f - 1.0f,
                              1.0f - (in.position.y - u.vp.y) / max(u.vp.w, 1.0f) * 2.0f);
    const float zn = (d - u.z.x) / max(u.z.y - u.z.x, 1e-6f);
    const float4 w = ndc.x * u.m0 + ndc.y * u.m1 + zn * u.m2 + u.m3;
    const float3 wp = w.xyz / w.w;
    float3 nrm = cross(dfdy(wp), dfdx(wp));
    const float nlen = length(nrm);
    nrm = (nlen > 1e-9f) ? (nrm / nlen) : float3(0.0f, 1.0f, 0.0f);

    const float3 p = wp - u.r3.xyz;
    const float3 l = float3(dot(p, u.r0.xyz), dot(p, u.r1.xyz), dot(p, u.r2.xyz));

    // MC3 vehCar origin sits on the contact plane (ground = 0.0m, chassis bottom ~0.18-0.24m).
    const float h_above = 1.0f - smoothstep(0.11f, 0.28f, l.y);
    const float h_below = clamp(1.0f + l.y / 1.35f, 0.0f, 1.0f);
    const float h_mask = h_above * h_below;
    if (h_mask <= 0.001f) return float4(0.0f);

    // Rounded chassis footprint SDF: wraps cleanly around side skirts, front lip, and rear diffuser/exhaust.
    const float2 q = abs(l.xz) - float2(u.z.z, u.z.w);
    const float dist_out = length(max(q, float2(0.0f))) + min(max(q.x, q.y), 0.0f);
    const float max_spill = max(0.85f, u.col.a);

    const float core = 1.0f - smoothstep(-0.14f, 0.26f, dist_out);
    const float spill = exp(-max(dist_out + 0.04f, 0.0f) * 2.15f) *
                        (1.0f - smoothstep(max_spill * 0.52f, max_spill, dist_out));

    // Illuminate road/garage floor strongly, with a subtle graze on the lowest diffuser/exhaust underside.
    const float up_face = smoothstep(0.15f, 0.72f, abs(dot(nrm, u.r1.xyz)));
    const float body_graze = (1.0f - smoothstep(0.05f, 0.23f, l.y)) * 0.42f;
    const float surf = max(up_face, body_graze);

    const float g_core = core * h_mask * surf;
    const float g_spill = spill * h_mask * up_face;

    const float3 base_col = u.col.rgb;
    const float3 hot_col = mix(base_col, float3(1.0f), 0.36f);
    const float3 rgb = (hot_col * (g_core * 0.76f) + base_col * (g_spill * 0.88f)) * u.r3.w;
    return float4(rgb, 0.0f);
}
)";

struct HostUnderglowUniforms {
    float m[16];
    float r0[4];
    float r1[4];
    float r2[4];
    float r3[4];
    float vp[4];
    float z[4];
    float col[4];
};

struct HostBeamData {
    float lp[4];
    float ld[4];
    float col[4];
    float ext[4];
};

struct HostBeamUniforms {
    float m[16];
    float vp[4];
    float z[4];
    HostBeamData beams[4];
};

bool InvertMat4(const float* m, float* out) {
    float inv[16];
    inv[0] = m[5] * m[10] * m[15] - m[5] * m[11] * m[14] - m[9] * m[6] * m[15] + m[9] * m[7] * m[14] +
             m[13] * m[6] * m[11] - m[13] * m[7] * m[10];
    inv[4] = -m[4] * m[10] * m[15] + m[4] * m[11] * m[14] + m[8] * m[6] * m[15] - m[8] * m[7] * m[14] -
             m[12] * m[6] * m[11] + m[12] * m[7] * m[10];
    inv[8] = m[4] * m[9] * m[15] - m[4] * m[11] * m[13] - m[8] * m[5] * m[15] + m[8] * m[7] * m[13] +
             m[12] * m[5] * m[11] - m[12] * m[7] * m[9];
    inv[12] = -m[4] * m[9] * m[14] + m[4] * m[10] * m[13] + m[8] * m[5] * m[14] - m[8] * m[6] * m[13] -
              m[12] * m[5] * m[10] + m[12] * m[6] * m[9];
    inv[1] = -m[1] * m[10] * m[15] + m[1] * m[11] * m[14] + m[9] * m[2] * m[15] - m[9] * m[3] * m[14] -
             m[13] * m[2] * m[11] + m[13] * m[3] * m[10];
    inv[5] = m[0] * m[10] * m[15] - m[0] * m[11] * m[14] - m[8] * m[2] * m[15] + m[8] * m[3] * m[14] +
             m[12] * m[2] * m[11] - m[12] * m[3] * m[10];
    inv[9] = -m[0] * m[9] * m[15] + m[0] * m[11] * m[13] + m[8] * m[1] * m[15] - m[8] * m[3] * m[13] -
             m[12] * m[1] * m[11] + m[12] * m[3] * m[9];
    inv[13] = m[0] * m[9] * m[14] - m[0] * m[10] * m[13] - m[8] * m[1] * m[14] + m[8] * m[2] * m[13] +
              m[12] * m[1] * m[10] - m[12] * m[2] * m[9];
    inv[2] = m[1] * m[6] * m[15] - m[1] * m[7] * m[14] - m[5] * m[2] * m[15] + m[5] * m[3] * m[14] +
             m[13] * m[2] * m[7] - m[13] * m[3] * m[6];
    inv[6] = -m[0] * m[6] * m[15] + m[0] * m[7] * m[14] + m[4] * m[2] * m[15] - m[4] * m[3] * m[14] -
             m[12] * m[2] * m[7] + m[12] * m[3] * m[6];
    inv[10] = m[0] * m[5] * m[15] - m[0] * m[7] * m[13] - m[4] * m[1] * m[15] + m[4] * m[3] * m[13] +
              m[12] * m[1] * m[7] - m[12] * m[3] * m[5];
    inv[14] = -m[0] * m[5] * m[14] + m[0] * m[6] * m[13] + m[4] * m[1] * m[14] - m[4] * m[2] * m[13] -
              m[12] * m[1] * m[6] + m[12] * m[2] * m[5];
    inv[3] = -m[1] * m[6] * m[11] + m[1] * m[7] * m[10] + m[5] * m[2] * m[11] - m[5] * m[3] * m[10] -
             m[9] * m[2] * m[7] + m[9] * m[3] * m[6];
    inv[7] = m[0] * m[6] * m[11] - m[0] * m[7] * m[10] - m[4] * m[2] * m[11] + m[4] * m[3] * m[10] +
             m[8] * m[2] * m[7] - m[8] * m[3] * m[6];
    inv[11] = -m[0] * m[5] * m[11] + m[0] * m[7] * m[9] + m[4] * m[1] * m[11] - m[4] * m[3] * m[9] -
              m[8] * m[1] * m[7] + m[8] * m[3] * m[5];
    inv[15] = m[0] * m[5] * m[10] - m[0] * m[6] * m[9] - m[4] * m[1] * m[10] + m[4] * m[2] * m[9] +
              m[8] * m[1] * m[6] - m[8] * m[2] * m[5];
    const float det = m[0] * inv[0] + m[1] * inv[4] + m[2] * inv[8] + m[3] * inv[12];
    if (!std::isfinite(det) || std::fabs(det) < 1e-20f) return false;
    for (int i = 0; i < 16; ++i) out[i] = inv[i] / det;
    return true;
}

MTLStencilOperation ToMetalStencilOp(uint32_t nv_op) {
    switch (nv_op) {
    case 0:      return MTLStencilOperationZero;
    case 0x1E01: return MTLStencilOperationReplace;
    case 0x1E02: return MTLStencilOperationIncrementClamp;
    case 0x1E03: return MTLStencilOperationDecrementClamp;
    case 0x150A: return MTLStencilOperationInvert;
    case 0x8507: return MTLStencilOperationIncrementWrap;
    case 0x8508: return MTLStencilOperationDecrementWrap;
    default:     return MTLStencilOperationKeep;
    }
}

MTLBlendFactor ToMetalBlend(uint32_t nv_blend, bool is_alpha) {
    // Xbox NV2A uses OpenGL blend factor enums (not D3DBLEND 1..10).
    switch (nv_blend) {
    case 0:      return MTLBlendFactorZero;
    case 1:      return MTLBlendFactorOne;
    case 0x300:  return is_alpha ? MTLBlendFactorSourceAlpha : MTLBlendFactorSourceColor;
    case 0x301:  return is_alpha ? MTLBlendFactorOneMinusSourceAlpha : MTLBlendFactorOneMinusSourceColor;
    case 0x302:  return MTLBlendFactorSourceAlpha;
    case 0x303:  return MTLBlendFactorOneMinusSourceAlpha;
    case 0x304:  return MTLBlendFactorDestinationAlpha;
    case 0x305:  return MTLBlendFactorOneMinusDestinationAlpha;
    case 0x306:  return is_alpha ? MTLBlendFactorDestinationAlpha : MTLBlendFactorDestinationColor;
    case 0x307:  return is_alpha ? MTLBlendFactorOneMinusDestinationAlpha : MTLBlendFactorOneMinusDestinationColor;
    case 0x308:  return MTLBlendFactorSourceAlphaSaturated;
    case 0x8001: return is_alpha ? MTLBlendFactorBlendAlpha : MTLBlendFactorBlendColor;
    case 0x8002: return is_alpha ? MTLBlendFactorOneMinusBlendAlpha : MTLBlendFactorOneMinusBlendColor;
    case 0x8003: return MTLBlendFactorBlendAlpha;
    case 0x8004: return MTLBlendFactorOneMinusBlendAlpha;
    default:     return MTLBlendFactorOne;
    }
}

MTLBlendOperation ToMetalBlendOp(uint32_t nv_op) {
    switch (nv_op) {
    case 0x800A: return MTLBlendOperationSubtract;
    case 0x800B:
    case 0xF005: return MTLBlendOperationReverseSubtract;
    case 0x8007: return MTLBlendOperationMin;
    case 0x8008: return MTLBlendOperationMax;
    case 0:
    case 0x8006:
    case 0xF006:
    default:     return MTLBlendOperationAdd;
    }
}

MTLColorWriteMask ToMetalWriteMask(uint32_t cw) {
    // When unset (0), default to all channels only if kMColorWriteEnable was never written;
    // in D3D8, SetRenderTarget / InitDefaultState sets kMColorWriteEnable = 0x0F0F0F0F or 0x01010101.
    MTLColorWriteMask m = MTLColorWriteMaskNone;
    if ((cw >> 16) & 1) m |= MTLColorWriteMaskRed;
    if ((cw >> 8) & 1)  m |= MTLColorWriteMaskGreen;
    if (cw & 1)         m |= MTLColorWriteMaskBlue;
    if ((cw >> 24) & 1) m |= MTLColorWriteMaskAlpha;
    return m;
}

MTLCompareFunction ToMetalCompare(uint32_t d3d_cmp) {
    // D3DCMPFUNC: 1=NEVER .. 8=ALWAYS (NV2A/D3D8 uses 0x200+i or 1..8)
    const uint32_t c = (d3d_cmp >= 0x200) ? (d3d_cmp - 0x200 + 1) : d3d_cmp;
    switch (c) {
    case 1: return MTLCompareFunctionNever;
    case 2: return MTLCompareFunctionLess;
    case 3: return MTLCompareFunctionEqual;
    case 4: return MTLCompareFunctionLessEqual;
    case 5: return MTLCompareFunctionGreater;
    case 6: return MTLCompareFunctionNotEqual;
    case 7: return MTLCompareFunctionGreaterEqual;
    case 8:
    default: return MTLCompareFunctionAlways;
    }
}

void MulMat4Vec4(const float m[16], const float v[4], float out[4]) {
    for (int col = 0; col < 4; ++col) {
        out[col] = v[0] * m[0 * 4 + col] + v[1] * m[1 * 4 + col] +
                   v[2] * m[2 * 4 + col] + v[3] * m[3 * 4 + col];
    }
}

MTLPrimitiveType ToMetalPrimitive(Topology topo, bool strip) {
    switch (topo) {
    case Topology::Points: return MTLPrimitiveTypePoint;
    case Topology::Lines: return strip ? MTLPrimitiveTypeLineStrip : MTLPrimitiveTypeLine;
    case Topology::Triangles:
    default: return strip ? MTLPrimitiveTypeTriangleStrip : MTLPrimitiveTypeTriangle;
    }
}

class MetalBackend final : public Backend {
public:
    ~MetalBackend() override {
        Flush();
        if (frame_sem_) {
            for (uint32_t i = 0; i < kRingCount; ++i) {
                dispatch_semaphore_wait(frame_sem_, DISPATCH_TIME_FOREVER);
            }
            for (uint32_t i = 0; i < kRingCount; ++i) {
                dispatch_semaphore_signal(frame_sem_);
            }
        }
    }

    bool Init(uint32_t width, uint32_t height) override {
        guest_width_ = width ? width : 640;
        guest_height_ = height ? height : 480;

        layer_ = g_metal_layer;
        if (!layer_) {
            LOGE("metal: CAMetalLayer not set via gpu::SetMetalLayer");
            return false;
        }

        device_ = MTLCreateSystemDefaultDevice();
        if (!device_) {
            LOGE("metal: MTLCreateSystemDefaultDevice failed");
            return false;
        }

        queue_ = [device_ newCommandQueue];
        if (!queue_) {
            LOGE("metal: newCommandQueue failed");
            return false;
        }

        layer_.device = device_;
        layer_.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer_.framebufferOnly = YES;

        NSError* err = nil;
        id<MTLLibrary> lib = [device_ newLibraryWithSource:@(kMetalPassthroughShader) options:nil error:&err];
        if (!lib) {
            LOGE("metal: shader compile failed: %s", [[err localizedDescription] UTF8String]);
            return false;
        }

        id<MTLFunction> vs = [lib newFunctionWithName:@"vertex_main"];
        id<MTLFunction> fs = [lib newFunctionWithName:@"fragment_main"];
        if (!vs || !fs) {
            LOGE("metal: missing vertex_main or fragment_main");
            return false;
        }

        MTLVertexDescriptor* vd = [[MTLVertexDescriptor alloc] init];
        for (NSUInteger idx = 0; idx < 16; ++idx) {
            vd.attributes[idx].format = MTLVertexFormatFloat4;
            vd.attributes[idx].offset = idx * sizeof(float) * 4;
            vd.attributes[idx].bufferIndex = 0;
        }
        vd.layouts[0].stride = sizeof(MetalVertex);
        vd.layouts[0].stepFunction = MTLVertexStepFunctionPerVertex;

        vertex_desc_ = vd;
        vs_func_ = vs;
        fs_func_ = fs;

        pipeline_ = GetPipeline(0, 0, vs_func_, fs_func_, false, 1, 0, 0, MTLColorWriteMaskAll, 0xFFFFu);
        if (!pipeline_) return false;

        // Fullscreen blit and masked/sub-rect clear pipelines
        id<MTLLibrary> blitLib = [device_ newLibraryWithSource:@(kMetalBlitShader) options:nil error:&err];
        if (!blitLib) {
            LOGE("metal: blit shader compile failed: %s", [[err localizedDescription] UTF8String]);
            return false;
        }
        id<MTLFunction> blitVs = [blitLib newFunctionWithName:@"blit_vs"];
        id<MTLFunction> blitFsOpaque = [blitLib newFunctionWithName:@"blit_fs_opaque"];
        id<MTLFunction> blitFsRgba = [blitLib newFunctionWithName:@"blit_fs_rgba"];
        id<MTLFunction> speedBlurFs = [blitLib newFunctionWithName:@"speed_blur_fs"];
        id<MTLFunction> headlightBeamFs = [blitLib newFunctionWithName:@"headlight_beam_fs"];
        id<MTLFunction> underglowNeonFs = [blitLib newFunctionWithName:@"underglow_neon_fs"];
        id<MTLFunction> depthCopyFs = [blitLib newFunctionWithName:@"depth_copy_fs"];
        clear_vs_ = [blitLib newFunctionWithName:@"clear_vs"];
        clear_fs_ = [blitLib newFunctionWithName:@"clear_fs"];
        if (blitVs && blitFsOpaque && blitFsRgba) {
            MTLRenderPipelineDescriptor* bd = [[MTLRenderPipelineDescriptor alloc] init];
            bd.vertexFunction = blitVs;
            bd.fragmentFunction = blitFsOpaque;
            bd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            blit_present_pso_ = [device_ newRenderPipelineStateWithDescriptor:bd error:&err];
            bd.fragmentFunction = blitFsRgba;
            blit_copy_pso_ = [device_ newRenderPipelineStateWithDescriptor:bd error:&err];
            if (depthCopyFs) {
                MTLRenderPipelineDescriptor* dd = [[MTLRenderPipelineDescriptor alloc] init];
                dd.vertexFunction = blitVs;
                dd.fragmentFunction = depthCopyFs;
                dd.colorAttachments[0].pixelFormat = MTLPixelFormatInvalid;
                dd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
                dd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
                depth_copy_pso_ = [device_ newRenderPipelineStateWithDescriptor:dd error:&err];
                if (!depth_copy_pso_ && err) {
                    LOGE("metal: depth_copy_pso failed: %s", [[err localizedDescription] UTF8String]);
                }
            }
            if (headlightBeamFs) {
                MTLRenderPipelineDescriptor* hd = [[MTLRenderPipelineDescriptor alloc] init];
                hd.vertexFunction = blitVs;
                hd.fragmentFunction = headlightBeamFs;
                hd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                hd.colorAttachments[0].blendingEnabled = YES;
                hd.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
                hd.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
                // Multiplicative light accumulation: dst = dst + dst * light (preserves road texture & shadows).
                hd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorDestinationColor;
                hd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
                hd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
                hd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
                headlight_beam_pso_ = [device_ newRenderPipelineStateWithDescriptor:hd error:&err];
                if (!headlight_beam_pso_ && err) {
                    LOGE("metal: headlight_beam_pso failed: %s", [[err localizedDescription] UTF8String]);
                }
            }
            if (underglowNeonFs) {
                MTLRenderPipelineDescriptor* nd = [[MTLRenderPipelineDescriptor alloc] init];
                nd.vertexFunction = blitVs;
                nd.fragmentFunction = underglowNeonFs;
                nd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                nd.colorAttachments[0].blendingEnabled = YES;
                nd.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
                nd.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
                // Additive neon glow so vivid underglow lights both dark night streets and garage concrete.
                nd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
                nd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
                nd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
                nd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
                underglow_neon_pso_ = [device_ newRenderPipelineStateWithDescriptor:nd error:&err];
                if (!underglow_neon_pso_ && err) {
                    LOGE("metal: underglow_neon_pso failed: %s", [[err localizedDescription] UTF8String]);
                }
            }
            if (speedBlurFs) {
                bd.fragmentFunction = speedBlurFs;
                bd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
                bd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
                bd.colorAttachments[0].blendingEnabled = YES;
                bd.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
                bd.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
                bd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
                bd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                bd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
                bd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
                speed_blur_pso_ = [device_ newRenderPipelineStateWithDescriptor:bd error:&err];
            }
        }

        // 1x1 white fallback texture for untextured draws, 1x1 transparent black for unrendered RTs
        MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:1
                                                                                     height:1
                                                                                  mipmapped:NO];
        white_tex_ = [device_ newTextureWithDescriptor:td];
        const uint32_t white = 0xFFFFFFFFu;
        [white_tex_ replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&white bytesPerRow:4];

        black_tex_ = [device_ newTextureWithDescriptor:td];
        const uint32_t black = 0x00000000u;
        [black_tex_ replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&black bytesPerRow:4];

        MTLSamplerDescriptor* sd = [[MTLSamplerDescriptor alloc] init];
        sd.minFilter = MTLSamplerMinMagFilterLinear;
        sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sampler_ = [device_ newSamplerStateWithDescriptor:sd];
        sd.sAddressMode = MTLSamplerAddressModeRepeat;
        sd.tAddressMode = MTLSamplerAddressModeRepeat;
        wrap_sampler_ = [device_ newSamplerStateWithDescriptor:sd];

        sd.maxAnisotropy = 8;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        aniso_sampler_ = [device_ newSamplerStateWithDescriptor:sd];
        sd.sAddressMode = MTLSamplerAddressModeRepeat;
        sd.tAddressMode = MTLSamplerAddressModeRepeat;
        aniso_wrap_sampler_ = [device_ newSamplerStateWithDescriptor:sd];

        // Triple-buffered transient upload ring for vertices, indices, and constants (zero per-draw Metal allocs)
        frame_sem_ = dispatch_semaphore_create(kRingCount);
        const MTLResourceOptions ring_opts =
            MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;
        for (uint32_t i = 0; i < kRingCount; ++i) {
            ring_buf_[i] = [device_ newBufferWithLength:kRingSize options:ring_opts];
            ring_ptr_[i] = ring_buf_[i] ? static_cast<uint8_t*>([ring_buf_[i] contents]) : nullptr;
            vis_buf_[i] = [device_ newBufferWithLength:kVisQueries * sizeof(uint64_t)
                                               options:MTLResourceStorageModeShared];
            vis_ptr_[i] = vis_buf_[i] ? static_cast<uint64_t*>([vis_buf_[i] contents]) : nullptr;
            if (vis_ptr_[i]) std::memset(vis_ptr_[i], 0, kVisQueries * sizeof(uint64_t));
        }
        vsc_dummy_buf_ = [device_ newBufferWithLength:sizeof(State::vsc) options:MTLResourceStorageModeShared];
        if (vsc_dummy_buf_) {
            std::memset([vsc_dummy_buf_ contents], 0, sizeof(State::vsc));
        }
        scratch_verts_.reserve(4096);
        scratch_idx16_.reserve(8192);
        scratch_idx32_.reserve(8192);

        LOGI("metal: backend initialized (%ux%u, device=%s)", guest_width_, guest_height_,
             [device_.name UTF8String]);
        return true;
    }

    static bool IsDepthSurface(const Surface& s) {
        if (!s.header) return false;
        return Format((s.format >> 8) & 0xFF).depth;
    }

    void Clear(const State& s, uint32_t count, const uint8_t* rects, uint32_t flags, uint32_t color, float z, uint32_t stencil) override {
        const uint32_t mask = (flags & kClearTarget) >> 4;  // bit 0=R, 1=G, 2=B, 3=A
        const bool clear_c = (mask != 0) && !IsDepthSurface(s.rt);
        const bool clear_z = (flags & kClearZ) != 0;
        const bool clear_s = (flags & kClearStencil) != 0;
        if (!clear_c && !clear_z && !clear_s) return;
        @autoreleasepool {
            const uint32_t rt_va = s.rt.header ? mem::VirtualFromPhysical(s.rt.data) : 0u;
            const uint32_t zs_va = s.zs.header ? mem::VirtualFromPhysical(s.zs.data) : 0u;
            uint32_t w = 0, h = 0;
            if (s.rt.header) SurfaceSize(s.rt, w, h);
            else if (s.zs.header) SurfaceSize(s.zs, w, h);
            if (!w) w = guest_width_;
            if (!h) h = guest_height_;

            uint32_t phys_w = w, phys_h = h;
            PhysicalTargetSize(w, h, phys_w, phys_h);
            const double scale_x = double(phys_w) / double(w);
            const double scale_y = double(phys_h) / double(h);

            MinimapFrameState mm{};
            if (w == guest_width_ && h == guest_height_) {
                std::lock_guard<std::mutex> lk(g_minimap_lock);
                mm = g_minimap_frame;
            }

            std::vector<MTLScissorRect> rs;
            auto add_rect = [&](int32_t x0, int32_t y0, int32_t x1, int32_t y1) {
                const int32_t cx0 = std::clamp<int32_t>(int32_t(std::floor(x0 * scale_x)), 0, int32_t(phys_w));
                const int32_t cy0 = std::clamp<int32_t>(int32_t(std::floor(y0 * scale_y)), 0, int32_t(phys_h));
                const int32_t cx1 = std::clamp<int32_t>(int32_t(std::ceil(x1 * scale_x)), 0, int32_t(phys_w));
                const int32_t cy1 = std::clamp<int32_t>(int32_t(std::ceil(y1 * scale_y)), 0, int32_t(phys_h));
                if (cx1 > cx0 && cy1 > cy0) {
                    rs.push_back(MTLScissorRect{
                        NSUInteger(cx0), NSUInteger(cy0),
                        NSUInteger(cx1 - cx0), NSUInteger(cy1 - cy0)
                    });
                }
            };
            if (count > 0 && rects != nullptr) {
                for (uint32_t i = 0; i < count; ++i) {
                    int32_t r[4];
                    std::memcpy(r, rects + size_t(i) * sizeof(r), sizeof(r));
                    if (mm.active &&
                        r[0] >= int32_t(mm.orig_x) - 28 && r[2] <= int32_t(mm.orig_x + mm.orig_w) + 28 &&
                        r[1] >= int32_t(mm.orig_y) - 28 && r[3] <= int32_t(mm.orig_y + mm.orig_h) + 28) {
                        if (mm.hidden) continue;
                        r[0] += int32_t(std::lround(mm.dx));
                        r[2] += int32_t(std::lround(mm.dx));
                        r[1] += int32_t(std::lround(mm.dy));
                        r[3] += int32_t(std::lround(mm.dy));
                    }
                    add_rect(r[0], r[1], r[2], r[3]);
                }
            } else if (s.viewport.w && s.viewport.h) {
                add_rect(int32_t(s.viewport.x), int32_t(s.viewport.y),
                         int32_t(s.viewport.x + s.viewport.w), int32_t(s.viewport.y + s.viewport.h));
            } else if (mm.active && mm.hidden && s.viewport.w == 0 && s.viewport.h == 0) {
                return;
            } else {
                add_rect(0, 0, int32_t(w), int32_t(h));
            }
            if (rs.empty()) return;

            const bool full_rect = (rs.size() == 1 && rs[0].x == 0 && rs[0].y == 0 &&
                                    rs[0].width == phys_w && rs[0].height == phys_h);
            const float r_f = ((color >> 16) & 0xFF) / 255.0f;
            const float g_f = ((color >> 8) & 0xFF) / 255.0f;
            const float b_f = (color & 0xFF) / 255.0f;
            const float a_f = ((color >> 24) & 0xFF) / 255.0f;
            const float depth_z = std::clamp(z, 0.0f, 1.0f);
            bool handled_z = false;

            if (clear_c) {
                if (signed_rt_va_ && rt_va == signed_rt_va_ && signed_rt_clear_logs_ < 4) {
                    ++signed_rt_clear_logs_;
                    LOGR("metal: LightRT CLEAR #%u rt=%08X (%ux%u) flags=%X mask=%X col=%08X full=%d",
                         signed_rt_clear_logs_, rt_va, w, h, flags, mask, color, int(full_rect));
                }
                auto& ct = EnsureColorTarget(rt_va, w, h);
                if (full_rect && mask == 0xF) {
                    ct.clear_color = MTLClearColorMake(r_f, g_f, b_f, a_f);
                    ct.pending_clear = true;
                    ct.drawn = true;
                    ct.drawn_epoch = DirtyEpoch(rt_va);
                    if (rt_va) color_rt_by_va_[rt_va] = DepthKey(rt_va, w, h);
                    last_rt_key_ = DepthKey(rt_va, w, h);
                    if (encoder_ && active_color_tex_ == ct.tex) EndEncoder();
                } else {
                    // Masked channel clear (e.g. MC3 minimap alpha-only 0x80) or sub-rect clear:
                    // preserve existing contents outside the mask/rects instead of wiping the whole screen!
                    if (ct.pending_clear) FlushColorClear(ct);
                    const bool also_z = clear_z && zs_va != 0 && !full_rect;
                    id<MTLRenderPipelineState> pso = GetClearPipeline(mask, also_z);
                    if (pso && ct.tex) {
                        EndEncoder();
                        if (EnsureCommandBuffer()) {
                            MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
                            pass.colorAttachments[0].texture = ct.tex;
                            pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
                            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                            if (also_z) {
                                auto& dt = EnsureDepthTarget(zs_va, w, h);
                                pass.depthAttachment.texture = dt.tex;
                                pass.depthAttachment.loadAction = dt.pending_clear ? MTLLoadActionClear : MTLLoadActionLoad;
                                pass.depthAttachment.clearDepth = dt.clear_depth;
                                pass.depthAttachment.storeAction = MTLStoreActionStore;
                                pass.stencilAttachment.texture = dt.tex;
                                pass.stencilAttachment.loadAction = dt.pending_stencil_clear ? MTLLoadActionClear : MTLLoadActionLoad;
                                pass.stencilAttachment.clearStencil = dt.clear_stencil;
                                pass.stencilAttachment.storeAction = MTLStoreActionStore;
                                dt.pending_clear = false;
                                dt.pending_stencil_clear = false;
                            }
                            id<MTLRenderCommandEncoder> enc = [cmd_buf_ renderCommandEncoderWithDescriptor:pass];
                            if (enc) {
                                [enc setRenderPipelineState:pso];
                                [enc setCullMode:MTLCullModeNone];
                                [enc setDepthClipMode:MTLDepthClipModeClamp];
                                if (also_z) {
                                    id<MTLDepthStencilState> dss = GetDepthStencil(true, true, 8 /* ALWAYS */);
                                    if (dss) [enc setDepthStencilState:dss];
                                }
                                float col4[4] = {r_f, g_f, b_f, a_f};
                                [enc setVertexBytes:&depth_z length:sizeof(depth_z) atIndex:0];
                                [enc setFragmentBytes:col4 length:sizeof(col4) atIndex:0];
                                for (const auto& sc : rs) {
                                    [enc setScissorRect:sc];
                                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                                }
                                [enc endEncoding];
                            }
                            ct.drawn = true;
                            ct.drawn_epoch = DirtyEpoch(rt_va);
                            if (rt_va) color_rt_by_va_[rt_va] = DepthKey(rt_va, w, h);
                            if (also_z) handled_z = true;
                        }
                    }
                }
            }

            if (clear_s && zs_va != 0) {
                auto& dt = EnsureDepthTarget(zs_va, w, h);
                dt.clear_stencil = stencil & 0xFFu;
                dt.pending_stencil_clear = true;
                if (encoder_ && active_depth_tex_ == dt.tex) EndEncoder();
            }

            if (clear_z && zs_va != 0 && !handled_z) {
                auto& dt = EnsureDepthTarget(zs_va, w, h);
                if (full_rect) {
                    dt.clear_depth = double(depth_z);
                    dt.pending_clear = true;
                    if (encoder_ && active_depth_tex_ == dt.tex) EndEncoder();
                } else {
                    auto& ct = EnsureColorTarget(rt_va, w, h);
                    if (ct.pending_clear) FlushColorClear(ct);
                    id<MTLRenderPipelineState> pso = GetClearPipeline(0 /* no color writes */, true);
                    if (pso && ct.tex && dt.tex) {
                        EndEncoder();
                        if (EnsureCommandBuffer()) {
                            MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
                            pass.colorAttachments[0].texture = ct.tex;
                            pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
                            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                            pass.depthAttachment.texture = dt.tex;
                            pass.depthAttachment.loadAction = dt.pending_clear ? MTLLoadActionClear : MTLLoadActionLoad;
                            pass.depthAttachment.clearDepth = dt.clear_depth;
                            pass.depthAttachment.storeAction = MTLStoreActionStore;
                            pass.stencilAttachment.texture = dt.tex;
                            pass.stencilAttachment.loadAction = dt.pending_stencil_clear ? MTLLoadActionClear : MTLLoadActionLoad;
                            pass.stencilAttachment.clearStencil = dt.clear_stencil;
                            pass.stencilAttachment.storeAction = MTLStoreActionStore;
                            dt.pending_clear = false;
                            dt.pending_stencil_clear = false;
                            id<MTLRenderCommandEncoder> enc = [cmd_buf_ renderCommandEncoderWithDescriptor:pass];
                            if (enc) {
                                [enc setRenderPipelineState:pso];
                                [enc setCullMode:MTLCullModeNone];
                                [enc setDepthClipMode:MTLDepthClipModeClamp];
                                id<MTLDepthStencilState> dss = GetDepthStencil(true, true, 8 /* ALWAYS */);
                                if (dss) [enc setDepthStencilState:dss];
                                float col4[4] = {0, 0, 0, 0};
                                [enc setVertexBytes:&depth_z length:sizeof(depth_z) atIndex:0];
                                [enc setFragmentBytes:col4 length:sizeof(col4) atIndex:0];
                                for (const auto& sc : rs) {
                                    [enc setScissorRect:sc];
                                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                                }
                                [enc endEncoding];
                            }
                        }
                    }
                }
            }
        }
    }

    void Draw(const State& s, uint32_t prim, uint32_t start, uint32_t count, const uint8_t* indices) override {
        if (!pipeline_ || !layer_) return;
        // MC3 downsamples the 640x480 depth buffer into a 320x240 depth buffer by binding both
        // as color surfaces; intercept it before DrawImpl so car underglow neon light volumes
        // depth-test against real scene geometry instead of an empty depth buffer.
        if (DepthCopy(s)) return;
        DrawImpl(s, prim, start, count, indices);
    }

    struct RegSrc {
        int reg = 0;
        int slot = 0;
        const uint8_t* src = nullptr;
        uint32_t stride = 0;
        uint32_t bytes = 0;
        uint16_t offset = 0;
        uint8_t format = 0;
    };

    static inline void DefaultReg(int r, float out[4]) {
        if (r == 3) {
            out[0] = out[1] = out[2] = out[3] = 1.0f;
        } else if (r == 2) {
            out[0] = 0.0f; out[1] = 0.0f; out[2] = 1.0f; out[3] = 0.0f;
        } else if (r == 4) {
            out[0] = out[1] = out[2] = out[3] = 0.0f;
        } else {
            out[0] = 0.0f; out[1] = 0.0f; out[2] = 0.0f; out[3] = 1.0f;
        }
    }

    static inline bool ReadReg(const RegSrc& rs, uint32_t v, bool has_conv, const float* conv, int reg_count, float out[4]) {
        if (has_conv) {
            std::memcpy(out, conv + (size_t(v) * size_t(reg_count) + size_t(rs.slot)) * 4, 16);
            return true;
        }
        const size_t off = size_t(v) * rs.stride + rs.offset;
        if (off >= rs.bytes) return false;
        const uint8_t* p = rs.src + off;
        switch (rs.format) {
        case 2: // DXGI_FORMAT_R32G32B32A32_FLOAT
            std::memcpy(out, p, 16);
            return true;
        case 6: // DXGI_FORMAT_R32G32B32_FLOAT
            std::memcpy(out, p, 12);
            out[3] = 1.0f;
            return true;
        case 16: // DXGI_FORMAT_R32G32_FLOAT
            std::memcpy(out, p, 8);
            out[2] = 0.0f;
            out[3] = 1.0f;
            return true;
        case 87: // DXGI_FORMAT_B8G8R8A8_UNORM (D3DCOLOR)
            out[0] = p[2] * (1.0f / 255.0f);
            out[1] = p[1] * (1.0f / 255.0f);
            out[2] = p[0] * (1.0f / 255.0f);
            out[3] = p[3] * (1.0f / 255.0f);
            return true;
        case 28: // DXGI_FORMAT_R8G8B8A8_UNORM
            out[0] = p[0] * (1.0f / 255.0f);
            out[1] = p[1] * (1.0f / 255.0f);
            out[2] = p[2] * (1.0f / 255.0f);
            out[3] = p[3] * (1.0f / 255.0f);
            return true;
        default:
            return false;
        }
    }

    void DrawImpl(const State& s, uint32_t prim, uint32_t start, uint32_t count, const uint8_t* indices) {

        Assembled& a = assembled_;
        if (!Assemble(s, prim, start, count, indices, a)) return;
        if (a.vertex_count == 0 || (a.regs & 1u) == 0) return;

        const bool has_conv = !a.vertices.empty();
        const float* conv_ptr = has_conv ? a.vertices.data() : nullptr;
        const int reg_count = has_conv ? std::popcount(a.regs) : 0;

        auto build_reg = [&](int r, RegSrc& out) -> bool {
            if ((a.regs & (1u << r)) == 0) return false;
            out.reg = r;
            if (has_conv) {
                out.slot = std::popcount(uint16_t(a.regs & ((1u << r) - 1)));
                return true;
            }
            const auto& e = a.elements[size_t(r)];
            if (e.buffer >= a.buffer_count || !a.buffers[e.buffer].src) return false;
            const auto& buf = a.buffers[e.buffer];
            out.src = buf.src;
            out.stride = buf.stride;
            out.bytes = buf.bytes;
            out.offset = e.offset;
            out.format = e.format;
            return true;
        };

        RegSrc pos_src{};
        RegSrc active_regs[15];
        int active_count = 0;
        uint16_t active_mask = a.regs;
        if (!has_conv) {
            if (!build_reg(0, pos_src)) return;
            active_mask = 1u;
            for (int r = 1; r < 16; ++r) {
                if (build_reg(r, active_regs[active_count])) {
                    active_mask |= uint16_t(1u << r);
                    ++active_count;
                }
            }
        }

        const bool depth_only = !s.rt.header || IsDepthSurface(s.rt);
        const uint32_t rt_va = depth_only ? 0u : mem::VirtualFromPhysical(s.rt.data);
        uint32_t zs_va = s.zs.header ? mem::VirtualFromPhysical(s.zs.data)
                       : IsDepthSurface(s.rt) ? mem::VirtualFromPhysical(s.rt.data) : 0u;
        uint32_t target_w = 0, target_h = 0;
        if (!depth_only && s.rt.header) SurfaceSize(s.rt, target_w, target_h);
        else if (s.zs.header) SurfaceSize(s.zs, target_w, target_h);
        else if (s.rt.header) SurfaceSize(s.rt, target_w, target_h);
        if (!target_w) target_w = guest_width_;
        if (!target_h) target_h = guest_height_;

        bool zs_valid = (zs_va != 0);
        if (!depth_only && zs_valid && s.zs.header) {
            uint32_t zsw = 0, zsh = 0;
            SurfaceSize(s.zs, zsw, zsh);
            if (zsw && zsh && (zsw != target_w || zsh != target_h)) {
                zs_va = 0u;
                zs_valid = false;
            }
        }
        const uint64_t current_rt_key = rt_va ? DepthKey(rt_va, target_w, target_h) : 0ull;

        // Resolve textures & TexInfo for all 4 stages
        const bool use_aniso = g_aniso_enabled.load(std::memory_order_relaxed) && !a.pretransformed;
        id<MTLTexture> stage_tex[4] = { white_tex_, white_tex_, white_tex_, white_tex_ };
        id<MTLSamplerState> stage_smp[4] = { sampler_, sampler_, sampler_, sampler_ };
        TexInfo tex_info[4]{};
        float tex_dims[4][2] = {{1.0f, 1.0f}, {1.0f, 1.0f}, {1.0f, 1.0f}, {1.0f, 1.0f}};
        bool stage_is_rt[4] = {};
        uint32_t stage_rt_w[4] = {}, stage_rt_h[4] = {};
        uint32_t stage_rt_pw[4] = {}, stage_rt_ph[4] = {};
        for (int t = 0; t < 4; ++t) {
            if (s.textures[t]) {
                TextureDesc td{};
                bool is_rt = false;
                uint8_t shadow_kind = 0;
                const uint32_t simple_pal = s.simple[(0x1B20 + uint32_t(t) * 0x40) / 4];
                id<MTLTexture> mt = ResolveTexture(s.textures[t], s.palettes[t], simple_pal, current_rt_key, &td, &is_rt, &shadow_kind);
                if (mt) {
                    stage_tex[t] = mt;
                    stage_is_rt[t] = is_rt;
                    if (is_rt) {
                        stage_rt_w[t] = td.width;
                        stage_rt_h[t] = td.height;
                        stage_rt_pw[t] = uint32_t(mt.width);
                        stage_rt_ph[t] = uint32_t(mt.height);
                    }
                    tex_info[t].kind = (mt.textureType == MTLTextureTypeCube) ? kTexCube
                                     : (mt.textureType == MTLTextureType3D)   ? kTex3D
                                     : kTex2D;
                    tex_info[t].rect = td.linear ? 1 : 0;
                    tex_info[t].shadow = shadow_kind;
                    tex_dims[t][0] = td.width ? float(td.width) : 1.0f;
                    tex_dims[t][1] = td.height ? float(td.height) : 1.0f;
                    const uint32_t min_f = s.tss[size_t(t)][kTssMinFilter];
                    const uint32_t mag_f = s.tss[size_t(t)][kTssMagFilter];
                    // Match d3d12.cpp StageSampler: D3DTEXF_LINEAR=2, ANISOTROPIC=3; 0/1 are POINT.
                    // Never force bilinear on point-sampled masks (such as 360x240 1/255 alpha volumes).
                    const bool min_lin = (min_f >= 2u);
                    const bool mag_lin = (mag_f >= 2u);
                    if (shadow_kind) {
                        stage_smp[t] = GetShadowSampler(s.rs[kRsShadowFunc], min_lin || mag_lin);
                    } else {
                        const uint32_t addr_u = td.linear ? (s.tss[size_t(t)][kTssAddressU] == 4 ? 4u : 3u) : s.tss[size_t(t)][kTssAddressU];
                        const uint32_t addr_v = td.linear ? (s.tss[size_t(t)][kTssAddressV] == 4 ? 4u : 3u) : s.tss[size_t(t)][kTssAddressV];
                        const uint32_t addr_w = s.tss[size_t(t)][kTssAddressW];
                        const uint32_t border = s.tss[size_t(t)][kTssBorderColor];
                        const bool stage_aniso = use_aniso && !is_rt && tex_info[t].kind == kTex2D && !td.linear && (min_lin && mag_lin);
                        stage_smp[t] = GetStageSampler(addr_u, addr_v, addr_w, min_lin, mag_lin, stage_aniso, border);
                    }
                }
            }
        }

        const bool blend_on = s.simple[kMBlendEnable / 4] != 0;
        const uint32_t src_b = s.simple[kMSrcBlend / 4];
        const uint32_t dst_b = s.simple[kMDestBlend / 4];
        const uint32_t blend_op = s.simple[kMBlendOp / 4];

        // MC3's mcSenseOfSpeed half-resolution radial speed-blur composite:
        // - When Motion Blur is Off (default): suppress completely for razor-sharp visuals.
        // - When Motion Blur is Balanced: render through speed_blur_fs so the center road ahead
        //   stays crystal sharp while outer edges get smooth, speed-proportional peripheral blur
        //   (instead of the raw 30fps-tuned 0.86 alpha smudge across the whole windshield).
        if (a.pretransformed && prim == 6 && count == 4 &&
            s.vs_handle == 0x1C4 && !s.ps &&
            target_w == guest_width_ && target_h == guest_height_ &&
            s.viewport.x == 0 && s.viewport.y == 0 &&
            s.viewport.w == guest_width_ && s.viewport.h == guest_height_ &&
            stage_is_rt[0] && stage_rt_w[0] * 2 == target_w && stage_rt_h[0] * 2 == target_h &&
            !s.textures[1] && !s.textures[2] && !s.textures[3] &&
            blend_on && src_b == 0x302 && dst_b == 0x303) {
            if (!g_motion_blur_enabled.load(std::memory_order_relaxed)) {
                return;
            }
            if (speed_blur_pso_ && EnsureEncoderFor(rt_va, zs_va, target_w, target_h)) {
                float strength = 0.55f;
                RegSrc c3_src{};
                if (build_reg(3, c3_src)) {
                    float c3[4] = {1, 1, 1, 0.55f};
                    if (ReadReg(c3_src, 0, has_conv, conv_ptr, reg_count, c3)) {
                        strength = std::clamp(c3[3], 0.0f, 1.0f);
                    }
                }
                if (strength > 0.01f) {
                    const uint32_t pw = active_ct_ ? active_ct_->phys_w : target_w;
                    const uint32_t ph = active_ct_ ? active_ct_->phys_h : target_h;
                    MTLScissorRect full_sc{0, 0, NSUInteger(pw), NSUInteger(ph)};
                    [encoder_ setScissorRect:full_sc];
                    bound_scissor_ = full_sc;
                    bound_scissor_valid_ = true;
                    [encoder_ setCullMode:MTLCullModeNone];
                    bound_cull_valid_ = false;
                    [encoder_ setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
                    bound_bias_valid_ = false;
                    id<MTLDepthStencilState> no_z = GetDepthStencil(false, false, 8);
                    if (no_z) {
                        [encoder_ setDepthStencilState:no_z];
                        bound_dss_ = no_z;
                    }
                    [encoder_ setRenderPipelineState:speed_blur_pso_];
                    bound_pso_ = speed_blur_pso_;
                    [encoder_ setFragmentTexture:stage_tex[0] atIndex:0];
                    bound_tex_[0] = stage_tex[0];
                    [encoder_ setFragmentSamplerState:sampler_ atIndex:0];
                    bound_smp_[0] = sampler_;
                    [encoder_ setFragmentBytes:&strength length:sizeof(strength) atIndex:0];
                    [encoder_ drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    if (active_ct_) {
                        active_ct_->drawn = true;
                        active_ct_->drawn_epoch = DirtyEpoch(rt_va);
                    }
                    if (rt_va) last_rt_key_ = current_rt_key;
                }
                return;
            }
        }

        // Shift or hide 2D XYZRHW minimap frame/blip quads when the user moved or hid the minimap.
        if (a.pretransformed && has_conv && target_w == guest_width_ && target_h == guest_height_ &&
            a.vertex_count > 0 && a.vertex_count <= 128 && reg_count > 0) {
            MinimapFrameState mm{};
            {
                std::lock_guard<std::mutex> lk(g_minimap_lock);
                mm = g_minimap_frame;
            }
            if (mm.active) {
                const float min_x = mm.orig_x - 28.0f, max_x = mm.orig_x + mm.orig_w + 28.0f;
                const float min_y = mm.orig_y - 28.0f, max_y = mm.orig_y + mm.orig_h + 28.0f;
                bool all_in = true;
                float* verts_f = a.vertices.data();
                for (uint32_t i = 0; i < a.vertex_count; ++i) {
                    const float vx = verts_f[size_t(i) * size_t(reg_count) * 4 + 0];
                    const float vy = verts_f[size_t(i) * size_t(reg_count) * 4 + 1];
                    if (vx < min_x || vx > max_x || vy < min_y || vy > max_y) {
                        all_in = false;
                        break;
                    }
                }
                if (all_in) {
                    if (mm.hidden) return;
                    if (mm.dx != 0.0f || mm.dy != 0.0f) {
                        for (uint32_t i = 0; i < a.vertex_count; ++i) {
                            verts_f[size_t(i) * size_t(reg_count) * 4 + 0] += mm.dx;
                            verts_f[size_t(i) * size_t(reg_count) * 4 + 1] += mm.dy;
                        }
                    }
                }
            }
        }

        // Determine active vertex registers supplied by our full 16-register MetalVertex layout
        const uint16_t supplied_regs = active_mask | (1u << 0);
        const bool is_prog_vs = (s.vs_handle & 1) && s.vs && !s.vs->program.empty();
        const FixedKey fk = is_prog_vs ? FixedKey{} : MakeFixedKey(s);
        const uint32_t signed_op = (blend_on && (blend_op == 0xF005u || blend_op == 0xF006u) &&
                                    src_b == 1u && dst_b == 1u) ? blend_op : 0u;
        if (blend_on && (blend_op == 0xF005u || blend_op == 0xF006u) && !signed_op) {
            static int logged_signed_approx = 0;
            if (logged_signed_approx < 4) {
                ++logged_signed_approx;
                LOGR("metal: SignedBlend non-1/1 op=%X src=%X dst=%X rt=%08X (%ux%u)",
                     blend_op, src_b, dst_b, rt_va, target_w, target_h);
            }
        }
        const uint32_t eff_blend_op = signed_op ? (signed_op == 0xF006u ? 0x8006u : 0x800Bu) : blend_op;
        uint64_t vs_hash = 0, ps_hash = 0;
        id<MTLFunction> active_vs = nil;
        id<MTLFunction> active_fs = nil;
        PixelKey pk = MakePixelKey(s, tex_info);
        if (signed_op) pk.signed_half = 1;

        {
            if (is_prog_vs) {
                uint64_t prog_h = s.vs->hash ? s.vs->hash : Hash(s.vs->program.data(), s.vs->program.size() * 4);
                vs_hash = Hash(&prog_h, sizeof(prog_h), uint64_t(supplied_regs) | 0x5653505200000000ull);
            } else {
                vs_hash = Hash(&fk, sizeof(fk),
                               uint64_t(supplied_regs) | (uint64_t(a.pretransformed) << 16) | 0x5653464600000000ull);
            }
            if (signed_op) vs_hash ^= 0x5349474E45445653ull;
            if (auto it = vs_cache_.find(vs_hash); it != vs_cache_.end()) {
                active_vs = it->second;
            } else {
                std::string vs_hlsl = is_prog_vs
                    ? VertexProgramHlsl(s.vs->program, supplied_regs, 0)
                    : FixedVertexHlsl(supplied_regs, a.pretransformed, 0, fk);
                std::string vs_msl = TranslateVertexHlslToMsl(vs_hlsl, supplied_regs);
                active_vs = GetOrCompileFunction(vs_hash, vs_msl, @"vs_main", vs_cache_, signed_op != 0);
            }

            ps_hash = Hash(&pk, sizeof(pk));
            if (auto it = fs_cache_.find(ps_hash); it != fs_cache_.end()) {
                active_fs = it->second;
            } else {
                std::string ps_hlsl = PixelHlsl(pk);
                std::string ps_msl = TranslatePixelHlslToMsl(ps_hlsl, pk);
                active_fs = GetOrCompileFunction(ps_hash, ps_msl, @"fs_main", fs_cache_, pk.signed_half != 0);
            }
        }

        const bool use_translated = (active_vs != nil && active_fs != nil);
        // The untranslated passthrough shader would write opaque white into the neon light volume's alpha
        // counter (the saturated white oval); drop the draw instead when its signed shader failed to build.
        if (!use_translated && signed_op) return;
        if (!use_translated) {
            active_vs = vs_func_;
            active_fs = fs_func_;
            vs_hash = 0;
            ps_hash = 0;
        }

        // Fast zero-copy path: translated MSL shaders read tightly-packed float4[nregs] vertices
        // directly from AssembleConverted (e.g. 48 B/vert instead of 256 B/vert = ~5x less bandwidth).
        const bool direct_packed_vb = (use_translated && has_conv);
        const void* vb_src = nullptr;
        size_t vb_bytes = 0;
        if (direct_packed_vb) {
            vb_src = a.vertices.data();
            vb_bytes = a.vertices.size() * sizeof(float);
        } else {
            if (has_conv) {
                if (!build_reg(0, pos_src)) return;
                active_count = 0;
                for (int r = 1; r < 16; ++r) {
                    if (build_reg(r, active_regs[active_count])) ++active_count;
                }
            }
            scratch_verts_.resize(a.vertex_count);
            MetalVertex* verts = scratch_verts_.data();
            const float inv_w = 2.0f / float(target_w);
            const float inv_h = 2.0f / float(target_h);
            const bool need_fallback_c3 = !use_translated && ((active_mask & (1u << 3)) == 0);
            const bool need_fallback_t9 = !use_translated && ((active_mask & (1u << 9)) == 0);

            for (uint32_t i = 0; i < a.vertex_count; ++i) {
                float p[4] = {};
                if (!ReadReg(pos_src, i, has_conv, conv_ptr, reg_count, p)) return;
                MetalVertex& dst = verts[i];
                if (use_translated) {
                    dst.v[0][0] = p[0];
                    dst.v[0][1] = p[1];
                    dst.v[0][2] = p[2];
                    dst.v[0][3] = (p[3] != 0.0f) ? p[3] : 1.0f;
                } else if (a.pretransformed) {
                    dst.v[0][0] = p[0] * inv_w - 1.0f;
                    dst.v[0][1] = 1.0f - p[1] * inv_h;
                    dst.v[0][2] = p[2];
                    dst.v[0][3] = 1.0f;
                } else {
                    p[3] = (p[3] != 0.0f) ? p[3] : 1.0f;
                    float wv[4], vv[4], pv[4];
                    MulMat4Vec4(s.transforms[256].data(), p, wv);
                    MulMat4Vec4(s.transforms[2].data(), wv, vv);
                    MulMat4Vec4(s.transforms[3].data(), vv, pv);
                    dst.v[0][0] = pv[0];
                    dst.v[0][1] = pv[1];
                    dst.v[0][2] = pv[2];
                    dst.v[0][3] = pv[3];
                }

                for (int k = 0; k < active_count; ++k) {
                    const RegSrc& rs = active_regs[k];
                    if (!ReadReg(rs, i, has_conv, conv_ptr, reg_count, dst.v[rs.reg])) {
                        DefaultReg(rs.reg, dst.v[rs.reg]);
                    }
                }
                if (need_fallback_c3) DefaultReg(3, dst.v[3]);
                if (need_fallback_t9) DefaultReg(9, dst.v[9]);
            }
            vb_src = verts;
            vb_bytes = size_t(a.vertex_count) * sizeof(MetalVertex);
        }

        // Skip draws when viewport was intentionally zeroed (e.g. hidden minimap).
        if (s.viewport.w == 0 && s.viewport.h == 0) {
            MinimapFrameState mm{};
            {
                std::lock_guard<std::mutex> lk(g_minimap_lock);
                mm = g_minimap_frame;
            }
            if (mm.active && mm.hidden) return;
        }

        const bool z_en = zs_valid && (s.rs[kRsZEnable] != 0);
        const bool z_wr = zs_valid && (s.simple[kMZWriteEnable / 4] != 0);
        const uint32_t z_fn = s.simple[kMZFunc / 4];

        // Update in-game right-stick 360-degree camera orbit once per frame, and apply it to
        // main-scene 3D draws (plus half-res light volumes) without affecting minimap/reflections/HUD.
        UpdateOrbitCamera();
        const bool is_main_scene_draw = !a.pretransformed &&
            target_w == guest_width_ && target_h == guest_height_ &&
            s.viewport.x == 0 && s.viewport.y == 0 &&
            s.viewport.w == guest_width_ && s.viewport.h == guest_height_;
        const bool is_half_scene_draw = !a.pretransformed &&
            target_w * 2 == guest_width_ && target_h * 2 == guest_height_;
        const float* active_view_ptr = s.transforms[2].data();
        bool use_orbit_view = false;
        if (orbit_active_ && (is_main_scene_draw || is_half_scene_draw)) {
            if (!orbit_v_valid_ || std::memcmp(orbit_v_orig_, s.transforms[2].data(), sizeof(orbit_v_orig_)) != 0) {
                std::memcpy(orbit_v_orig_, s.transforms[2].data(), sizeof(orbit_v_orig_));
                BuildOrbitView(s, orbit_v_new_);
                orbit_v_valid_ = true;
            }
            active_view_ptr = orbit_v_new_;
            use_orbit_view = true;
        }

        // Track main 3D scene target & inject real-time car headlight beams right after opaque
        // geometry (before blended decals/smoke/glass/HUD), matching d3d12.cpp ShadowBeforeDraw.
        if (!depth_only && !a.pretransformed && target_w == guest_width_ && target_h == guest_height_) {
            const bool tests = z_en && (z_wr || (z_fn != 0x207u && z_fn != 8u));
            if (z_en && z_wr && zs_va != 0) {
                scene_rt_va_ = rt_va;
                scene_zs_va_ = zs_va;
                scene_w_ = target_w;
                scene_h_ = target_h;
                scene_viewport_ = s.viewport;
                std::memcpy(scene_view_, active_view_ptr, sizeof(scene_view_));
                std::memcpy(scene_proj_, s.transforms[3].data(), sizeof(scene_proj_));
                if (s.host[0] >= 1.0f) {
                    scene_host_ = s.host;
                    scene_has_cars_ = true;
                }
            } else if (beam_done_frame_ != frame_id_ && scene_has_cars_ && scene_rt_va_ == rt_va &&
                       (!tests || blend_on)) {
                ApplyHeadlightBeams();
            }
        }

        if (!EnsureEncoderFor(rt_va, zs_va, target_w, target_h)) return;
        if (active_ct_ && !depth_only) {
            active_ct_->drawn = true;
            active_ct_->drawn_epoch = DirtyEpoch(rt_va);
            if (rt_va) color_rt_by_va_[rt_va] = current_rt_key;
            last_rt_key_ = current_rt_key;
        }

        const uint32_t phys_w = active_ct_ ? active_ct_->phys_w : target_w;
        const uint32_t phys_h = active_ct_ ? active_ct_->phys_h : target_h;
        const double sc_scale_x = double(phys_w) / double(target_w);
        const double sc_scale_y = double(phys_h) / double(target_h);

        // Always clip to the active viewport (and any explicit scissor rect) just like
        // Xbox D3D8/NV2A, so sub-viewport draws such as the minimap never bleed outside.
        int32_t sx0 = 0, sy0 = 0, sx1 = int32_t(target_w), sy1 = int32_t(target_h);
        if (s.viewport.w && s.viewport.h) {
            sx0 = std::max<int32_t>(sx0, int32_t(s.viewport.x));
            sy0 = std::max<int32_t>(sy0, int32_t(s.viewport.y));
            sx1 = std::min<int32_t>(sx1, int32_t(s.viewport.x + s.viewport.w));
            sy1 = std::min<int32_t>(sy1, int32_t(s.viewport.y + s.viewport.h));
        }
        if (s.scissor_count > 0) {
            sx0 = std::max<int32_t>(sx0, int32_t(s.scissors[0]));
            sy0 = std::max<int32_t>(sy0, int32_t(s.scissors[1]));
            sx1 = std::min<int32_t>(sx1, int32_t(s.scissors[2]));
            sy1 = std::min<int32_t>(sy1, int32_t(s.scissors[3]));
        }
        const int32_t psx0 = std::clamp<int32_t>(int32_t(std::floor(sx0 * sc_scale_x)), 0, int32_t(phys_w));
        const int32_t psy0 = std::clamp<int32_t>(int32_t(std::floor(sy0 * sc_scale_y)), 0, int32_t(phys_h));
        const int32_t psx1 = std::clamp<int32_t>(int32_t(std::ceil(sx1 * sc_scale_x)), 0, int32_t(phys_w));
        const int32_t psy1 = std::clamp<int32_t>(int32_t(std::ceil(sy1 * sc_scale_y)), 0, int32_t(phys_h));
        if (psx1 <= psx0 || psy1 <= psy0) return;
        const MTLScissorRect sc{
            NSUInteger(psx0), NSUInteger(psy0),
            NSUInteger(psx1 - psx0), NSUInteger(psy1 - psy0)
        };
        if (!bound_scissor_valid_ ||
            sc.x != bound_scissor_.x || sc.y != bound_scissor_.y ||
            sc.width != bound_scissor_.width || sc.height != bound_scissor_.height) {
            [encoder_ setScissorRect:sc];
            bound_scissor_ = sc;
            bound_scissor_valid_ = true;
        }

        const uint32_t cw_raw = s.simple[kMColorWriteEnable / 4];
        const MTLColorWriteMask write_mask = depth_only
            ? MTLColorWriteMaskNone
            : ToMetalWriteMask(cw_raw);
        const uint16_t vd_regs = direct_packed_vb ? a.regs : 0xFFFFu;
        id<MTLRenderPipelineState> pso = GetPipeline(vs_hash, ps_hash, active_vs, active_fs,
                                                     blend_on, src_b, dst_b, eff_blend_op, write_mask, vd_regs);
        if (!pso) return;

        const bool st_en = zs_valid && (s.rs[kRsStencilEnable] != 0);
        id<MTLDepthStencilState> dss = GetDepthStencil(
            z_en, z_wr, z_fn, st_en,
            st_en ? s.simple[kMStencilFunc / 4] : 0u,
            st_en ? (s.simple[kMStencilMask / 4] & 0xFFu) : 0xFFu,
            st_en ? (s.simple[kMStencilWriteMask / 4] & 0xFFu) : 0xFFu,
            st_en ? s.rs[kRsStencilFail] : 0u,
            st_en ? s.simple[kMStencilZFail / 4] : 0u,
            st_en ? s.simple[kMStencilPass / 4] : 0u);

        id<MTLBuffer> vb = nil;
        NSUInteger vb_off = 0;
        if (!AllocateRing(vb_src, vb_bytes, 16, vb, vb_off)) return;

        if (pso != bound_pso_) {
            [encoder_ setRenderPipelineState:pso];
            bound_pso_ = pso;
        }
        if (dss && dss != bound_dss_) {
            [encoder_ setDepthStencilState:dss];
            bound_dss_ = dss;
        }
        if (st_en) {
            const uint32_t sref = s.simple[kMStencilRef / 4] & 0xFFu;
            if (!bound_stencil_ref_valid_ || bound_stencil_ref_ != sref) {
                [encoder_ setStencilReferenceValue:sref];
                bound_stencil_ref_ = sref;
                bound_stencil_ref_valid_ = true;
            }
        }

        // Apply NV2A backface culling and polygon offset (depth bias) to eliminate road/decal
        // Z-fighting (especially at 1.5x/2.0x resolution) and reduce fragment overdraw.
        {
            constexpr uint32_t kCullCw = 0x900;
            const uint32_t cull = s.rs[kRsCullMode];
            const bool cull_on = (cull != 0 && a.topology == Topology::Triangles);
            const MTLCullMode want_cull = cull_on ? MTLCullModeBack : MTLCullModeNone;
            const MTLWinding want_wind = (cull == kCullCw) ? MTLWindingCounterClockwise : MTLWindingClockwise;
            if (!bound_cull_valid_ || bound_cull_ != want_cull || bound_winding_ != want_wind) {
                [encoder_ setFrontFacingWinding:want_wind];
                [encoder_ setCullMode:want_cull];
                bound_cull_ = want_cull;
                bound_winding_ = want_wind;
                bound_cull_valid_ = true;
            }

            // Clamp depth when depth testing is disabled so pretransformed/XYZRHW fullscreen quads
            // (such as MC3's light-volume alpha doubling and color fill passes) are never depth-clipped.
            const MTLDepthClipMode want_clip = z_en ? MTLDepthClipModeClip : MTLDepthClipModeClamp;
            if (!bound_depth_clip_valid_ || bound_depth_clip_ != want_clip) {
                [encoder_ setDepthClipMode:want_clip];
                bound_depth_clip_ = want_clip;
                bound_depth_clip_valid_ = true;
            }

            float depth_bias = 0.0f;
            float depth_slope = 0.0f;
            if (a.topology == Topology::Triangles && s.simple[kMSolidOffsetEnable / 4]) {
                float raw_off = 0.0f, raw_slope = 0.0f;
                std::memcpy(&raw_off, &s.simple[kMDepthOffset / 4], 4);
                std::memcpy(&raw_slope, &s.simple[kMSlopeScale / 4], 4);
                const float zscale = (s.zscale > 0.0f) ? s.zscale : 16777215.0f;
                depth_bias = raw_off * (16777215.0f / zscale);
                depth_slope = raw_slope * (float(phys_w) / float(target_w));
            } else if (a.topology == Topology::Triangles && s.rs[kRsZBias] != 0 && !signed_op &&
                       (z_fn == 0x201u || z_fn == 0x203u || z_fn == 2u || z_fn == 4u)) {
                depth_bias = -float(std::min<uint32_t>(s.rs[kRsZBias], 16u)) * 2.0f;
            }
            if (!bound_bias_valid_ || bound_depth_bias_ != depth_bias || bound_depth_slope_ != depth_slope) {
                [encoder_ setDepthBias:depth_bias slopeScale:depth_slope clamp:0.0f];
                bound_depth_bias_ = depth_bias;
                bound_depth_slope_ = depth_slope;
                bound_bias_valid_ = true;
            }
        }
        if (blend_on) {
            const uint32_t bc = s.simple[kMBlendColor / 4];
            if (!bound_blend_color_valid_ || bc != bound_blend_color_) {
                [encoder_ setBlendColorRed:((bc >> 16) & 0xFF) * (1.0f / 255.0f)
                                     green:((bc >> 8) & 0xFF) * (1.0f / 255.0f)
                                      blue:(bc & 0xFF) * (1.0f / 255.0f)
                                     alpha:((bc >> 24) & 0xFF) * (1.0f / 255.0f)];
                bound_blend_color_ = bc;
                bound_blend_color_valid_ = true;
            }
        }
        for (int t = 0; t < 4; ++t) {
            if (stage_tex[t] != bound_tex_[t]) {
                [encoder_ setFragmentTexture:stage_tex[t] atIndex:t];
                bound_tex_[t] = stage_tex[t];
            }
            if (stage_smp[t] != bound_smp_[t]) {
                [encoder_ setFragmentSamplerState:stage_smp[t] atIndex:t];
                bound_smp_[t] = stage_smp[t];
            }
        }
        if (vb == bound_vs_buf0_) {
            [encoder_ setVertexBufferOffset:vb_off atIndex:0];
        } else {
            [encoder_ setVertexBuffer:vb offset:vb_off atIndex:0];
            bound_vs_buf0_ = vb;
        }

        if (use_translated) {
            DrawConstants dc;
            if (is_prog_vs) {
                std::memset(&dc, 0, offsetof(DrawConstants, wvp));
                std::memset(dc.ext, 0, sizeof(dc.ext) + sizeof(dc.spread));
            } else {
                std::memset(&dc, 0, sizeof(dc));
            }
            FillDrawConstants(s, fk, dc, tex_dims, stage_is_rt, stage_rt_pw, stage_rt_ph,
                              target_w, target_h, is_prog_vs, a.pretransformed, active_view_ptr);
            id<MTLBuffer> dc_buf = nil;
            NSUInteger dc_off = 0;
            if (!AllocateRing(&dc, sizeof(dc), 256, dc_buf, dc_off)) return;
            if (dc_buf == bound_vs_buf17_) {
                [encoder_ setVertexBufferOffset:dc_off atIndex:17];
            } else {
                [encoder_ setVertexBuffer:dc_buf offset:dc_off atIndex:17];
                bound_vs_buf17_ = dc_buf;
            }
            if (dc_buf == bound_fs_buf17_) {
                [encoder_ setFragmentBufferOffset:dc_off atIndex:17];
            } else {
                [encoder_ setFragmentBuffer:dc_buf offset:dc_off atIndex:17];
                bound_fs_buf17_ = dc_buf;
            }

            // Fragment shaders never read vc.c (vsc_dummy_buf_ stays bound at fragment buffer 16),
            // and fixed-function vertex shaders never read vc.c either. Only upload s.vsc for
            // programmable vertex shaders, and skip the upload when constants are unchanged.
            if (is_prog_vs) {
                const void* vsc_src = s.vsc.data();
                if (use_orbit_view && ApplyOrbitToVsc(s, orbit_v_orig_, orbit_v_new_, scratch_vsc_)) {
                    vsc_src = scratch_vsc_.data();
                }
                if (!bound_vsc_valid_ || std::memcmp(vsc_src, bound_vsc_.data(), sizeof(s.vsc)) != 0) {
                    id<MTLBuffer> vc_buf = nil;
                    NSUInteger vc_off = 0;
                    if (!AllocateRing(vsc_src, sizeof(s.vsc), 256, vc_buf, vc_off)) return;
                    if (vc_buf == bound_vs_buf16_) {
                        [encoder_ setVertexBufferOffset:vc_off atIndex:16];
                    } else {
                        [encoder_ setVertexBuffer:vc_buf offset:vc_off atIndex:16];
                        bound_vs_buf16_ = vc_buf;
                    }
                    std::memcpy(bound_vsc_.data(), vsc_src, sizeof(s.vsc));
                    bound_vsc_valid_ = true;
                }
            }
        }

        const MTLPrimitiveType mtl_prim = ToMetalPrimitive(a.topology, a.strip);
        id<MTLBuffer> draw_ib = nil;
        NSUInteger draw_ib_off = 0;
        MTLIndexType draw_idx_type = MTLIndexTypeUInt32;
        bool draw_indexed = false;
        if (a.index_count > 0 && !a.indices.empty()) {
            const uint32_t* idx_ptr = a.indices.data();
            if (a.base_vertex != 0) {
                scratch_idx32_.resize(a.index_count);
                for (uint32_t k = 0; k < a.index_count; ++k) {
                    int64_t v = int64_t(a.indices[k]) + int64_t(a.base_vertex);
                    scratch_idx32_[k] = (v >= 0 && v < int64_t(a.vertex_count)) ? uint32_t(v) : 0u;
                }
                idx_ptr = scratch_idx32_.data();
            }
            if (AllocateRing(idx_ptr, size_t(a.index_count) * sizeof(uint32_t), 16, draw_ib, draw_ib_off)) {
                draw_indexed = true;
                draw_idx_type = MTLIndexTypeUInt32;
            }
        } else if (a.index_count > 0 && a.index_src) {
            if (a.index16) {
                const auto* src16 = static_cast<const uint16_t*>(a.index_src);
                const uint16_t* idx_ptr = src16;
                if (a.base_vertex != 0) {
                    scratch_idx16_.resize(a.index_count);
                    for (uint32_t k = 0; k < a.index_count; ++k) {
                        int64_t v = int64_t(src16[k]) + int64_t(a.base_vertex);
                        scratch_idx16_[k] = (v >= 0 && v < int64_t(a.vertex_count)) ? uint16_t(v) : 0u;
                    }
                    idx_ptr = scratch_idx16_.data();
                }
                if (AllocateRing(idx_ptr, size_t(a.index_count) * sizeof(uint16_t), 16, draw_ib, draw_ib_off)) {
                    draw_indexed = true;
                    draw_idx_type = MTLIndexTypeUInt16;
                }
            } else {
                const auto* src32 = static_cast<const uint32_t*>(a.index_src);
                const uint32_t* idx_ptr = src32;
                if (a.base_vertex != 0) {
                    scratch_idx32_.resize(a.index_count);
                    for (uint32_t k = 0; k < a.index_count; ++k) {
                        int64_t v = int64_t(src32[k]) + int64_t(a.base_vertex);
                        scratch_idx32_[k] = (v >= 0 && v < int64_t(a.vertex_count)) ? uint32_t(v) : 0u;
                    }
                    idx_ptr = scratch_idx32_.data();
                }
                if (AllocateRing(idx_ptr, size_t(a.index_count) * sizeof(uint32_t), 16, draw_ib, draw_ib_off)) {
                    draw_indexed = true;
                    draw_idx_type = MTLIndexTypeUInt32;
                }
            }
        }
        auto emit_draw = [&]() {
            if (draw_indexed) {
                [encoder_ drawIndexedPrimitives:mtl_prim
                                     indexCount:a.index_count
                                      indexType:draw_idx_type
                                    indexBuffer:draw_ib
                              indexBufferOffset:draw_ib_off];
            } else if (a.draw_count > 0) {
                [encoder_ drawPrimitives:mtl_prim vertexStart:0 vertexCount:a.draw_count];
            }
        };
        const bool count_vis = (s.simple[kMCountEnable >> 2] != 0) &&
                               vis_buf_[ring_idx_] != nil && vis_next_ < kVisQueries;
        if (count_vis) {
            const uint32_t q = vis_next_++;
            [encoder_ setVisibilityResultMode:MTLVisibilityResultModeCounting
                                       offset:NSUInteger(q) * sizeof(uint64_t)];
            vis_counting_ = true;
            const float spp = (float(phys_w) * float(phys_h)) /
                              (float(std::max(target_w, 1u)) * float(std::max(target_h, 1u)));
            counted_.push_back(VisQuery{q, spp});
        } else if (vis_counting_) {
            [encoder_ setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
            vis_counting_ = false;
        }
        emit_draw();
        if (count_vis) {
            [encoder_ setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
            vis_counting_ = false;
        }

        // Two-pass signed blend (NV2A ADD_SIGNED 0xF006 / REVSUBTRACT_SIGNED 0xF005):
        // Pass 1 handled non-negative signed bytes [0..127]; Pass 2 handles negative bytes [128..255]
        // with the opposite blend equation (used by MC3's 320x240 car light volume alpha stencil).
        if (signed_op && use_translated) {
            if (!signed_rt_va_ && rt_va) signed_rt_va_ = rt_va;
            static bool logged_signed = false;
            if (!logged_signed) {
                logged_signed = true;
                LOGR("metal: SignedBlend op=%X rt=%08X (%ux%u) zs=%08X cw=%X z=%d/%d/%X cull=%X",
                     signed_op, rt_va, target_w, target_h, zs_va, cw_raw, int(z_en), int(z_wr), z_fn, s.rs[kRsCullMode]);
            }
            pk.signed_half = 2;
            const uint64_t ps_hash2 = Hash(&pk, sizeof(pk));
            id<MTLFunction> fs2 = nil;
            if (auto it = fs_cache_.find(ps_hash2); it != fs_cache_.end()) {
                fs2 = it->second;
            } else {
                std::string ps_hlsl2 = PixelHlsl(pk);
                std::string ps_msl2 = TranslatePixelHlslToMsl(ps_hlsl2, pk);
                fs2 = GetOrCompileFunction(ps_hash2, ps_msl2, @"fs_main", fs_cache_, true);
            }
            if (fs2) {
                const uint32_t eff_op2 = (signed_op == 0xF006u) ? 0x800Bu : 0x8006u;
                id<MTLRenderPipelineState> pso2 = GetPipeline(vs_hash, ps_hash2, active_vs, fs2,
                                                              true, src_b, dst_b, eff_op2, write_mask, vd_regs);
                if (pso2) {
                    [encoder_ setRenderPipelineState:pso2];
                    bound_pso_ = pso2;
                    emit_draw();
                }
            }
        }
        // One-time diagnostic trace of draws writing to or sampling the SignedBlend light-volume RT.
        if (signed_rt_va_) {
            if (rt_va == signed_rt_va_ && signed_rt_write_logs_ < 8) {
                const uint64_t sig = (uint64_t(blend_on) << 60) | (uint64_t(blend_op & 0xFFFFu) << 44) |
                                     (uint64_t(src_b & 0xFFF) << 32) | (uint64_t(dst_b & 0xFFF) << 20) |
                                     (uint64_t(cw_raw & 0x01010101u) ? (uint64_t(write_mask) << 12) : 0ull) |
                                     (uint64_t(s.ps ? 1 : 0) << 8) | uint64_t(s.rs[kRsCullMode] & 0xFF);
                if (signed_rt_write_seen_.insert(sig).second) {
                    ++signed_rt_write_logs_;
                    float p0[4] = {}, c0[4] = {1, 1, 1, 1};
                    RegSrc s0{}, s3{};
                    if (build_reg(0, s0)) ReadReg(s0, 0, has_conv, conv_ptr, reg_count, p0);
                    if (build_reg(3, s3)) ReadReg(s3, 0, has_conv, conv_ptr, reg_count, c0);
                    const auto& ts0 = s.tss[0];
                    LOGR("metal: LightRT WRITE #%u rt=%08X (%ux%u) prim=%u cnt=%u regs=%04X b=%d(%X/%X op=%X) cw=%X z=%d/%d/%X cull=%X ps=%d vs=%X tf=%08X tss0=%u/%u/%u|%u/%u/%u tex0=%08X v0=(%.1f,%.1f,%.3f,%.2f) c0=(%.2f,%.2f,%.2f,%.2f)",
                         signed_rt_write_logs_, rt_va, target_w, target_h, prim, count, unsigned(a.regs),
                         int(blend_on), src_b, dst_b, blend_op, cw_raw, int(z_en), int(z_wr), z_fn,
                         s.rs[kRsCullMode], s.ps ? 1 : 0, s.vs_handle, s.rs[kRsTextureFactor],
                         ts0[kTssColorOp], ts0[kTssColorArg1], ts0[kTssColorArg2],
                         ts0[kTssAlphaOp], ts0[kTssAlphaArg1], ts0[kTssAlphaArg2], s.textures[0],
                         p0[0], p0[1], p0[2], p0[3], c0[0], c0[1], c0[2], c0[3]);
                }
            }
            for (int t = 0; t < 4; ++t) {
                if (!s.textures[t]) continue;
                TextureDesc td{};
                if (Describe(s.textures[t], td) && td.data == signed_rt_va_ && signed_rt_read_logs_ < 8) {
                    const uint64_t sig = (uint64_t(rt_va) << 32) | (uint64_t(blend_on) << 31) |
                                         (uint64_t(src_b & 0xFFF) << 19) | (uint64_t(dst_b & 0xFFF) << 7) |
                                         (uint64_t(stage_is_rt[t]) << 6) | uint64_t(t);
                    if (signed_rt_read_seen_.insert(sig).second) {
                        ++signed_rt_read_logs_;
                        LOGR("metal: LightRT READ #%u st=%d td=%ux%u fmt=%X hit=%d -> rt=%08X (%ux%u) b=%d(%X/%X op=%X) ps=%d at=%d/%X/%u tf=%08X bc=%08X",
                             signed_rt_read_logs_, t, td.width, td.height, td.format, int(stage_is_rt[t]),
                             rt_va, target_w, target_h, int(blend_on), src_b, dst_b, blend_op, s.ps ? 1 : 0,
                             int(s.simple[kMAlphaTestEnable / 4] != 0), s.simple[kMAlphaFunc / 4],
                             s.simple[kMAlphaRef / 4] & 0xFFu, s.rs[kRsTextureFactor], s.simple[kMBlendColor / 4]);
                    }
                }
            }
        }
    }

    void Copy(const Surface& src, const Surface& dst, uint32_t count, uint32_t src_rects, uint32_t dst_points) override {
        if (!src.header || !dst.header) return;
        const uint32_t src_va = mem::VirtualFromPhysical(src.data);
        const uint32_t dst_va = mem::VirtualFromPhysical(dst.data);
        if (!src_va || !dst_va || src_va == dst_va) return;
        @autoreleasepool {
            uint32_t sw = 0, sh = 0;
            SurfaceSize(src, sw, sh);
            if (!sw) sw = guest_width_;
            if (!sh) sh = guest_height_;
            auto src_it = color_rts_.find(DepthKey(src_va, sw, sh));
            if (src_it != color_rts_.end() && src_it->second.tex && src_it->second.drawn) {
                if (src_it->second.pending_clear) FlushColorClear(src_it->second);
                uint32_t dw = 0, dh = 0;
                SurfaceSize(dst, dw, dh);
                if (!dw) dw = src_it->second.w;
                if (!dh) dh = src_it->second.h;
                auto& dst_ct = EnsureColorTarget(dst_va, dw, dh);
                EndEncoder();
                if (!EnsureCommandBuffer()) return;
                if (count == 0 && src_it->second.phys_w == dst_ct.phys_w && src_it->second.phys_h == dst_ct.phys_h) {
                    id<MTLBlitCommandEncoder> blit = [cmd_buf_ blitCommandEncoder];
                    if (blit) {
                        [blit copyFromTexture:src_it->second.tex
                                  sourceSlice:0
                                  sourceLevel:0
                                 sourceOrigin:MTLOriginMake(0, 0, 0)
                                   sourceSize:MTLSizeMake(dst_ct.phys_w, dst_ct.phys_h, 1)
                                    toTexture:dst_ct.tex
                             destinationSlice:0
                             destinationLevel:0
                            destinationOrigin:MTLOriginMake(0, 0, 0)];
                        [blit endEncoding];
                    }
                } else if (blit_copy_pso_) {
                    MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
                    pass.colorAttachments[0].texture = dst_ct.tex;
                    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLRenderCommandEncoder> enc = [cmd_buf_ renderCommandEncoderWithDescriptor:pass];
                    if (enc) {
                        [enc setRenderPipelineState:blit_copy_pso_];
                        [enc setFragmentTexture:src_it->second.tex atIndex:0];
                        [enc setFragmentSamplerState:sampler_ atIndex:0];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        [enc endEncoding];
                    }
                }
                dst_ct.pending_clear = false;
                dst_ct.drawn = true;
                dst_ct.drawn_epoch = DirtyEpoch(dst_va);
                color_rt_by_va_[dst_va] = DepthKey(dst_va, dw, dh);
                return;
            }
            // CPU-written surface copy in guest memory (e.g. video/splash surfaces)
            if (CopySurfaceMemory(src, dst, count, src_rects, dst_points)) {
                MarkDirty(dst.header);
            }
        }
    }

    void Present(const Surface& front) override {
        if (!layer_ || !queue_) return;
        @autoreleasepool {
            const uint32_t front_va = front.data ? mem::VirtualFromPhysical(front.data) : 0u;
            uint32_t fw = 0, fh = 0;
            if (front.header) SurfaceSize(front, fw, fh);
            if (!fw) fw = guest_width_;
            if (!fh) fh = guest_height_;
            const uint64_t front_key = front_va ? DepthKey(front_va, fw, fh) : 0ull;
            if (beam_done_frame_ != frame_id_ && scene_has_cars_ && scene_rt_va_ != 0 &&
                (scene_rt_va_ == front_va || DepthKey(scene_rt_va_, scene_w_, scene_h_) == last_rt_key_)) {
                ApplyHeadlightBeams();
            }
            EndEncoder();
            id<MTLTexture> src_tex = nil;
            if (auto it = color_rts_.find(front_key); it != color_rts_.end() && it->second.tex && it->second.drawn) {
                if (it->second.pending_clear) FlushColorClear(it->second);
                src_tex = it->second.tex;
            } else if (auto it2 = color_rts_.find(last_rt_key_); it2 != color_rts_.end() && it2->second.tex && it2->second.drawn) {
                if (it2->second.pending_clear) FlushColorClear(it2->second);
                src_tex = it2->second.tex;
            }

            id<CAMetalDrawable> drawable = [layer_ nextDrawable];
            if (drawable && EnsureCommandBuffer()) {
                MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
                pass.colorAttachments[0].texture = drawable.texture;
                pass.colorAttachments[0].loadAction = MTLLoadActionClear;
                pass.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
                pass.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> enc = [cmd_buf_ renderCommandEncoderWithDescriptor:pass];
                if (enc) {
                    if (src_tex && blit_present_pso_) {
                        [enc setRenderPipelineState:blit_present_pso_];
                        [enc setFragmentTexture:src_tex atIndex:0];
                        [enc setFragmentSamplerState:sampler_ atIndex:0];
                        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    }
                    [enc endEncoding];
                }
                [cmd_buf_ presentDrawable:drawable];
            }
            CommitCommandBuffer();
            ++frame_id_;
            scene_rt_va_ = 0;
            scene_has_cars_ = false;
            orbit_v_valid_ = false;
            g_presented_frames.fetch_add(1, std::memory_order_relaxed);
            {
                std::lock_guard<std::mutex> lk(g_minimap_lock);
                g_minimap_frame.active = false;
            }
        }
    }

    // Avoid stalling the CPU on GPU completion for resource-busy hints; Metal textures are
    // copied synchronously on upload and the transient ring is synchronized per frame.
    void Sync(uint32_t, uint32_t) override {}
    void SyncLate(uint32_t) override {}

    void Flush() override {
        const uint64_t t0 = hitch::NowUs();
        @autoreleasepool {
            EndEncoder();
            CommitCommandBuffer();
            if (last_cmd_buf_) {
                [last_cmd_buf_ waitUntilCompleted];
                last_cmd_buf_ = nil;
            }
        }
        hitch::AddD3dFlush(hitch::NowUs() - t0);
    }

    void SetGamma(const uint8_t*) override {}

    void ClearReport() override {
        counted_.clear();
    }

    void GetReport(uint32_t report) override {
        if (!report) return;
        if (!cmd_buf_ || counted_.empty()) {
            kernel::W32(report + 0, uint32_t(frame_id_));
            kernel::W32(report + 4, 0);
            kernel::W32(report + 8, 0);
            std::atomic_thread_fence(std::memory_order_release);
            kernel::W32(report + 12, 0);
            return;
        }
        pending_reports_.push_back(PendingReport{report, uint32_t(frame_id_), ring_idx_, counted_});
    }

private:
    struct CachedTex {
        id<MTLTexture> tex = nil;
        uint32_t format = 0;
        uint32_t w = 0, h = 0, depth = 1;
        uint64_t epoch = ~0ull;
        uint64_t pal_hash = 0;
        uint64_t frame = 0;
        uint64_t last_used_frame = 0;
    };

    static uint64_t MemSig(const uint8_t* p, uint32_t total) {
        if (!p || !total) return 0;
        uint64_t sig = total;
        if (total <= 4096) return Hash(p, total, sig);
        constexpr uint32_t kSamples = 16;
        constexpr uint32_t kBytes = 64;
        for (uint32_t i = 0; i < kSamples; ++i) {
            const uint32_t off = uint32_t(uint64_t(total - kBytes) * i / (kSamples - 1));
            sig = Hash(p + off, kBytes, sig);
        }
        return sig;
    }

    id<MTLFunction> GetOrCompileFunction(uint64_t hash, const std::string& msl, NSString* entry,
                                         std::unordered_map<uint64_t, id<MTLFunction>>& cache,
                                         bool exact_math = false) {
        if (auto it = cache.find(hash); it != cache.end()) return it->second;
        const uint64_t t0 = hitch::NowUs();
        @autoreleasepool {
            NSError* err = nil;
            MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
            opts.fastMathEnabled = exact_math ? NO : YES;
            id<MTLLibrary> lib = [device_ newLibraryWithSource:@(msl.c_str()) options:opts error:&err];
            if (!lib) {
                if (failed_shaders_.insert(hash).second) {
                    LOGE("metal: MSL compile failed (%s): %s", [entry UTF8String], [[err localizedDescription] UTF8String]);
                }
                cache[hash] = nil;
                hitch::AddMetalCompile(hitch::NowUs() - t0);
                return nil;
            }
            id<MTLFunction> fn = [lib newFunctionWithName:entry];
            cache[hash] = fn;
            hitch::AddMetalCompile(hitch::NowUs() - t0);
            return fn;
        }
    }

    static void MulMat4(const float a[16], const float b[16], float out[16]) {
        for (int r = 0; r < 4; ++r) {
            for (int c = 0; c < 4; ++c) {
                out[r * 4 + c] = a[r * 4 + 0] * b[0 * 4 + c] + a[r * 4 + 1] * b[1 * 4 + c] +
                                 a[r * 4 + 2] * b[2 * 4 + c] + a[r * 4 + 3] * b[3 * 4 + c];
            }
        }
    }

    static void TransposeMat4(const float m[16], float out[16]) {
        for (int r = 0; r < 4; ++r) {
            for (int c = 0; c < 4; ++c) {
                out[c * 4 + r] = m[r * 4 + c];
            }
        }
    }

    static void InverseTranspose3x3(const float wv[16], float n[16]) {
        const float det = wv[0] * (wv[5] * wv[10] - wv[6] * wv[9]) -
                          wv[1] * (wv[4] * wv[10] - wv[6] * wv[8]) +
                          wv[2] * (wv[4] * wv[9] - wv[5] * wv[8]);
        const float id = det != 0.0f ? (1.0f / det) : 0.0f;
        for (int r = 0; r < 3; ++r) {
            for (int col = 0; col < 3; ++col) {
                const int r1 = (r + 1) % 3, r2 = (r + 2) % 3;
                const int c1 = (col + 1) % 3, c2 = (col + 2) % 3;
                n[r * 4 + col] = (wv[r1 * 4 + c1] * wv[r2 * 4 + c2] - wv[r1 * 4 + c2] * wv[r2 * 4 + c1]) * id;
            }
        }
    }

    static uint32_t CmpIndex(uint32_t v) {
        const uint32_t c = (v >= 0x200) ? (v - 0x200 + 1) : v;
        return (c >= 1 && c <= 8) ? (c - 1) : 7;
    }

    void FillDrawConstants(const State& s, const FixedKey& fk, DrawConstants& dc, const float tex_dims[4][2],
                           const bool stage_is_rt[4], const uint32_t stage_rt_pw[4], const uint32_t stage_rt_ph[4],
                           uint32_t target_w, uint32_t target_h, bool is_prog_vs, bool pretransformed,
                           const float* view_override = nullptr) {
        const float gw = float(target_w ? target_w : guest_width_);
        const float gh = float(target_h ? target_h : guest_height_);
        dc.surf[0] = gw;
        dc.surf[1] = gh;
        dc.surf[2] = s.zscale > 0.0f ? (1.0f / s.zscale) : (1.0f / 16777215.0f);
        dc.surf[3] = 0.0f;

        auto f32 = [](uint32_t u) {
            float f;
            std::memcpy(&f, &u, 4);
            return f;
        };
        if (s.rs[kRsFogEnable]) {
            if (is_prog_vs && s.rs[kRsFogTableMode] == 0) {
                dc.fog[0] = 1.0f;
                dc.fog[1] = 0.0f;
                dc.fog[2] = 0.0f;
                dc.fog[3] = 3.0f;
            } else {
                dc.fog[0] = f32(s.rs[kRsFogStart]);
                dc.fog[1] = f32(s.rs[kRsFogEnd]);
                dc.fog[2] = f32(s.rs[kRsFogDensity]);
                dc.fog[3] = float(s.rs[kRsFogTableMode]);
            }
        }

        auto unpack_c = [](uint32_t v, float out[4]) {
            out[0] = ((v >> 16) & 0xFF) * (1.0f / 255.0f);
            out[1] = ((v >> 8) & 0xFF) * (1.0f / 255.0f);
            out[2] = (v & 0xFF) * (1.0f / 255.0f);
            out[3] = ((v >> 24) & 0xFF) * (1.0f / 255.0f);
        };
        unpack_c(s.rs[kRsFogColor], dc.fog_color);

        dc.misc[0] = float(s.simple[kMAlphaRef / 4] & 0xFF);
        dc.misc[1] = s.simple[kMAlphaTestEnable / 4] ? float(CmpIndex(s.simple[kMAlphaFunc / 4])) : 7.0f;
        dc.misc[2] = float(CmpIndex(s.rs[kRsShadowFunc]));
        dc.misc[3] = s.rs[kRsSpecularEnable] ? 1.0f : 0.0f;

        unpack_c(s.rs[kRsTextureFactor], dc.tfactor);

        for (int i = 0; i < 8; ++i) {
            unpack_c(s.simple[kMPsConstant0 / 4 + i], dc.pc[i * 2 + 0]);
            unpack_c(s.simple[kMPsConstant1 / 4 + i], dc.pc[i * 2 + 1]);
        }
        unpack_c(s.simple[kMPsFinalConstant0 / 4], dc.pc[16]);
        unpack_c(s.simple[kMPsFinalConstant1 / 4], dc.pc[17]);

        for (int t = 0; t < 4; ++t) {
            dc.texsize[t][0] = tex_dims[t][0];
            dc.texsize[t][1] = tex_dims[t][1];
            if (stage_is_rt[t] && stage_rt_pw[t] > 0 && stage_rt_ph[t] > 0) {
                // NV2A samples pixels at integer positions while Metal/D3D12 sample half a pixel on.
                dc.texsize[t][2] = -0.5f / std::max(tex_dims[t][0], 1.0f);
                dc.texsize[t][3] = -0.5f / std::max(tex_dims[t][1], 1.0f);
            }
            const auto& ts = s.tss[size_t(t)];
            dc.bump[t][0] = f32(ts[kTssBumpEnvMat00]);
            dc.bump[t][1] = f32(ts[kTssBumpEnvMat01]);
            dc.bump[t][2] = f32(ts[kTssBumpEnvMat10]);
            dc.bump[t][3] = f32(ts[kTssBumpEnvMat11]);
            dc.bumpl[t][0] = f32(ts[kTssBumpEnvLScale]);
            dc.bumpl[t][1] = f32(ts[kTssBumpEnvLOffset]);
        }

        // Programmable vertex shaders use vc.c[0..191] instead of fixed-function matrices & lights.
        if (is_prog_vs) return;

        const float* view_m = view_override ? view_override : s.transforms[2].data();
        if (!pretransformed) {
            float wv[16], wvp[16], full[16], n[16] = {};
            MulMat4(s.transforms[256].data(), view_m, wv);
            MulMat4(wv, s.transforms[3].data(), wvp);
            const auto& vp = s.viewport;
            const float vw = vp.w ? float(vp.w) : gw;
            const float vh = vp.h ? float(vp.h) : gh;
            const float sx = vw / gw;
            const float sy = vh / gh;
            const float ox = (2.0f * vp.x + vw) / gw - 1.0f;
            const float oy = 1.0f - (2.0f * vp.y + vh) / gh;
            const float vpm[16] = {
                sx, 0,  0,                  0,
                0,  sy, 0,                  0,
                0,  0,  vp.max_z - vp.min_z, 0,
                ox, oy, vp.min_z,           1
            };
            MulMat4(wvp, vpm, full);
            TransposeMat4(full, dc.wvp);
            TransposeMat4(wv, dc.wv);
            InverseTranspose3x3(wv, n);
            TransposeMat4(n, dc.wvn);
        }

        for (int t = 0; t < 4; ++t) {
            if ((fk.tex[t] >> 8) & 7u) {
                TransposeMat4(s.transforms[16 + t].data(), dc.tm[t]);
            }
        }

        if (fk.light & 1u) {
            std::memcpy(dc.mat, s.material.data(), sizeof(float) * 16);
            dc.mat[4][0] = s.material[16];
            unpack_c(s.rs[kRsAmbient], dc.amb);
            const float* vm = view_m;
            for (int i = 0; i < 8; ++i) {
                if (!((fk.types >> (i * 2)) & 3)) continue;
                float f[26];
                std::memcpy(f, s.lights[size_t(i)].data(), sizeof(f));
                for (int j = 0; j < 4; ++j) {
                    dc.lt[i][0][j] = f[1 + j];
                    dc.lt[i][1][j] = f[5 + j];
                    dc.lt[i][2][j] = f[9 + j];
                }
                const float* pos = f + 13;
                const float* dir = f + 16;
                for (int j = 0; j < 3; ++j) {
                    dc.lt[i][3][j] = pos[0] * vm[j] + pos[1] * vm[4 + j] + pos[2] * vm[8 + j] + vm[12 + j];
                    dc.lt[i][4][j] = dir[0] * vm[j] + dir[1] * vm[4 + j] + dir[2] * vm[8 + j];
                }
                dc.lt[i][3][3] = f[19];
                dc.lt[i][4][3] = f[20];
                dc.lt[i][5][0] = f[21];
                dc.lt[i][5][1] = f[22];
                dc.lt[i][5][2] = f[23];
                dc.lt[i][6][0] = std::cos(f[24] * 0.5f);
                dc.lt[i][6][1] = std::cos(f[25] * 0.5f);
            }
        }
    }

    MTLVertexDescriptor* GetVertexDescriptor(uint16_t regs) {
        if (regs == 0xFFFFu) return vertex_desc_;
        if (auto it = vd_cache_.find(regs); it != vd_cache_.end()) return it->second;
        @autoreleasepool {
            MTLVertexDescriptor* vd = [[MTLVertexDescriptor alloc] init];
            NSUInteger slot = 0;
            for (NSUInteger r = 0; r < 16; ++r) {
                if (regs & (1u << r)) {
                    vd.attributes[r].format = MTLVertexFormatFloat4;
                    vd.attributes[r].offset = slot * sizeof(float) * 4;
                    vd.attributes[r].bufferIndex = 0;
                    ++slot;
                }
            }
            vd.layouts[0].stride = slot * sizeof(float) * 4;
            vd.layouts[0].stepFunction = MTLVertexStepFunctionPerVertex;
            vd_cache_[regs] = vd;
            return vd;
        }
    }

    id<MTLRenderPipelineState> GetPipeline(uint64_t vs_hash, uint64_t ps_hash,
                                           id<MTLFunction> vs, id<MTLFunction> fs,
                                           bool blend, uint32_t src_b, uint32_t dst_b,
                                           uint32_t blend_op, MTLColorWriteMask write_mask,
                                           uint16_t vd_regs) {
        const uint64_t state_bits = (uint64_t(blend) << 56) |
                                    (uint64_t(write_mask & 0xF) << 48) |
                                    (uint64_t(blend_op & 0xFFFF) << 32) |
                                    (uint64_t(src_b & 0xFFFF) << 16) |
                                    uint64_t(dst_b & 0xFFFF);
        const uint64_t key = vs_hash ^ (ps_hash * 0x9E3779B97F4A7C15ull) ^
                             (state_bits * 0xBF58476D1CE4E5B9ull) ^
                             (uint64_t(vd_regs) * 0x94D049BB133111EBull);
        if (auto it = pso_cache_.find(key); it != pso_cache_.end()) return it->second;

        const uint64_t t0 = hitch::NowUs();
        @autoreleasepool {
            MTLRenderPipelineDescriptor* desc = [[MTLRenderPipelineDescriptor alloc] init];
            desc.vertexFunction = vs;
            desc.fragmentFunction = fs;
            desc.vertexDescriptor = GetVertexDescriptor(vd_regs);
            desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
            desc.colorAttachments[0].writeMask = write_mask;
            desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
            desc.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
            if (blend) {
                const MTLBlendOperation op = ToMetalBlendOp(blend_op);
                desc.colorAttachments[0].blendingEnabled = YES;
                desc.colorAttachments[0].rgbBlendOperation = op;
                desc.colorAttachments[0].alphaBlendOperation = op;
                desc.colorAttachments[0].sourceRGBBlendFactor = ToMetalBlend(src_b, false);
                desc.colorAttachments[0].destinationRGBBlendFactor = ToMetalBlend(dst_b, false);
                desc.colorAttachments[0].sourceAlphaBlendFactor = ToMetalBlend(src_b, true);
                desc.colorAttachments[0].destinationAlphaBlendFactor = ToMetalBlend(dst_b, true);
            }
            NSError* err = nil;
            id<MTLRenderPipelineState> pso = [device_ newRenderPipelineStateWithDescriptor:desc error:&err];
            hitch::AddMetalCompile(hitch::NowUs() - t0);
            if (!pso) {
                LOGE("metal: pipeline creation failed: %s", [[err localizedDescription] UTF8String]);
                return nil;
            }
            pso_cache_[key] = pso;
            return pso;
        }
    }

    id<MTLRenderPipelineState> GetClearPipeline(uint32_t mask, bool with_depth) {
        const uint32_t key = (mask & 0xFu) | (with_depth ? 0x10u : 0u);
        if (auto it = clear_pso_cache_.find(key); it != clear_pso_cache_.end()) return it->second;
        if (!clear_vs_ || !clear_fs_) return nil;
        MTLRenderPipelineDescriptor* desc = [[MTLRenderPipelineDescriptor alloc] init];
        desc.vertexFunction = clear_vs_;
        desc.fragmentFunction = clear_fs_;
        desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        MTLColorWriteMask wm = MTLColorWriteMaskNone;
        if (mask & 1u) wm |= MTLColorWriteMaskRed;
        if (mask & 2u) wm |= MTLColorWriteMaskGreen;
        if (mask & 4u) wm |= MTLColorWriteMaskBlue;
        if (mask & 8u) wm |= MTLColorWriteMaskAlpha;
        desc.colorAttachments[0].writeMask = wm;
        if (with_depth) {
            desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
            desc.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        }
        NSError* err = nil;
        id<MTLRenderPipelineState> pso = [device_ newRenderPipelineStateWithDescriptor:desc error:&err];
        if (!pso) {
            LOGE("metal: clear pipeline creation failed: %s", [[err localizedDescription] UTF8String]);
            return nil;
        }
        clear_pso_cache_[key] = pso;
        return pso;
    }

    id<MTLDepthStencilState> GetDepthStencil(bool z_en, bool z_wr, uint32_t z_fn,
                                             bool st_en = false, uint32_t st_fn = 0,
                                             uint32_t st_rmask = 0xFFu, uint32_t st_wmask = 0xFFu,
                                             uint32_t st_fail = 0, uint32_t st_zfail = 0, uint32_t st_pass = 0) {
        uint64_t key = (uint64_t(z_en) << 0) | (uint64_t(z_wr) << 1) | (uint64_t(st_en) << 2) |
                       (uint64_t(z_fn & 0x3FFu) << 3);
        if (st_en) {
            const uint32_t st_words[6] = {st_fn, st_rmask & 0xFFu, st_wmask & 0xFFu, st_fail, st_zfail, st_pass};
            key = Hash(st_words, sizeof(st_words), key ^ 0x5354454E00000000ull);
        }
        if (auto it = dss_cache_.find(key); it != dss_cache_.end()) return it->second;

        @autoreleasepool {
            MTLDepthStencilDescriptor* desc = [[MTLDepthStencilDescriptor alloc] init];
            desc.depthCompareFunction = z_en ? ToMetalCompare(z_fn) : MTLCompareFunctionAlways;
            desc.depthWriteEnabled = (z_en && z_wr) ? YES : NO;
            if (st_en) {
                MTLStencilDescriptor* sd = [[MTLStencilDescriptor alloc] init];
                sd.stencilCompareFunction = ToMetalCompare(st_fn);
                sd.stencilFailureOperation = ToMetalStencilOp(st_fail);
                sd.depthFailureOperation = ToMetalStencilOp(st_zfail);
                sd.depthStencilPassOperation = ToMetalStencilOp(st_pass);
                sd.readMask = st_rmask & 0xFFu;
                sd.writeMask = st_wmask & 0xFFu;
                desc.frontFaceStencil = sd;
                desc.backFaceStencil = sd;
            }
            id<MTLDepthStencilState> dss = [device_ newDepthStencilStateWithDescriptor:desc];
            dss_cache_[key] = dss;
            return dss;
        }
    }

    static void DecompressBcBlockColor(const uint8_t* blk, uint8_t c[4][4], bool bc1_alpha) {
        uint16_t c0 = uint16_t(blk[0]) | (uint16_t(blk[1]) << 8);
        uint16_t c1 = uint16_t(blk[2]) | (uint16_t(blk[3]) << 8);
        auto rgb565 = [](uint16_t v, uint8_t out[4]) {
            uint8_t r = uint8_t((v >> 11) & 31);
            uint8_t g = uint8_t((v >> 5) & 63);
            uint8_t b = uint8_t(v & 31);
            out[0] = uint8_t((b << 3) | (b >> 2));
            out[1] = uint8_t((g << 2) | (g >> 4));
            out[2] = uint8_t((r << 3) | (r >> 2));
            out[3] = 255;
        };
        rgb565(c0, c[0]);
        rgb565(c1, c[1]);
        if (c0 > c1 || !bc1_alpha) {
            for (int i = 0; i < 3; ++i) {
                c[2][i] = uint8_t((2 * c[0][i] + c[1][i] + 1) / 3);
                c[3][i] = uint8_t((c[0][i] + 2 * c[1][i] + 1) / 3);
            }
            c[2][3] = c[3][3] = 255;
        } else {
            for (int i = 0; i < 3; ++i) c[2][i] = uint8_t((c[0][i] + c[1][i]) / 2);
            c[2][3] = 255;
            c[3][0] = c[3][1] = c[3][2] = c[3][3] = 0;
        }
    }

    static void DecompressBcToBgra8(gpu::Host host, uint32_t w, uint32_t h, const uint8_t* src,
                                    std::vector<uint8_t>& out, uint32_t& pitch) {
        pitch = w * 4;
        out.resize(size_t(pitch) * h);
        const uint32_t bw = std::max(1u, (w + 3) / 4);
        const uint32_t bh = std::max(1u, (h + 3) / 4);
        const uint32_t blk_bytes = (host == gpu::Host::BC1) ? 8 : 16;
        for (uint32_t by = 0; by < bh; ++by) {
            for (uint32_t bx = 0; bx < bw; ++bx) {
                const uint8_t* blk = src + (size_t(by) * bw + bx) * blk_bytes;
                const uint8_t* cblk = (host == gpu::Host::BC1) ? blk : (blk + 8);
                uint8_t pal[4][4];
                DecompressBcBlockColor(cblk, pal, host == gpu::Host::BC1);
                uint32_t lut = uint32_t(cblk[4]) | (uint32_t(cblk[5]) << 8) |
                               (uint32_t(cblk[6]) << 16) | (uint32_t(cblk[7]) << 24);
                uint8_t a_pal[8] = {};
                uint64_t a_lut = 0;
                if (host == gpu::Host::BC3) {
                    a_pal[0] = blk[0];
                    a_pal[1] = blk[1];
                    if (a_pal[0] > a_pal[1]) {
                        for (int i = 1; i <= 6; ++i)
                            a_pal[i + 1] = uint8_t(((7 - i) * a_pal[0] + i * a_pal[1] + 3) / 7);
                    } else {
                        for (int i = 1; i <= 4; ++i)
                            a_pal[i + 1] = uint8_t(((5 - i) * a_pal[0] + i * a_pal[1] + 2) / 5);
                        a_pal[6] = 0;
                        a_pal[7] = 255;
                    }
                    for (int i = 0; i < 6; ++i) a_lut |= uint64_t(blk[2 + i]) << (i * 8);
                }
                for (uint32_t py = 0; py < 4; ++py) {
                    const uint32_t y = by * 4 + py;
                    if (y >= h) continue;
                    for (uint32_t px = 0; px < 4; ++px) {
                        const uint32_t x = bx * 4 + px;
                        if (x >= w) continue;
                        const uint32_t idx = py * 4 + px;
                        uint8_t* dst = &out[(size_t(y) * w + x) * 4];
                        const uint8_t* c = pal[(lut >> (idx * 2)) & 3];
                        dst[0] = c[0];
                        dst[1] = c[1];
                        dst[2] = c[2];
                        if (host == gpu::Host::BC1) {
                            dst[3] = c[3];
                        } else if (host == gpu::Host::BC2) {
                            const uint8_t a4 = (blk[idx >> 1] >> ((idx & 1) * 4)) & 0xF;
                            dst[3] = uint8_t((a4 << 4) | a4);
                        } else {
                            dst[3] = a_pal[(a_lut >> (idx * 3)) & 7];
                        }
                    }
                }
            }
        }
    }

    struct ColorTarget {
        id<MTLTexture> tex = nil;
        uint32_t w = 0, h = 0;
        uint32_t phys_w = 0, phys_h = 0;
        bool pending_clear = true;
        MTLClearColor clear_color = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
        bool drawn = false;
        uint64_t drawn_epoch = 0;
        uint64_t mem_sig = 0;  // guest memory signature at creation / after the last real CPU write
        bool mem_sig_valid = false;
    };

    struct DepthTarget {
        id<MTLTexture> tex = nil;
        uint32_t w = 0, h = 0;
        uint32_t phys_w = 0, phys_h = 0;
        bool pending_clear = true;
        double clear_depth = 1.0;
        bool pending_stencil_clear = true;
        uint32_t clear_stencil = 0;
    };

    void PhysicalTargetSize(uint32_t w, uint32_t h, uint32_t& pw, uint32_t& ph) const {
        const float scale = std::clamp(g_res_scale.load(std::memory_order_relaxed), 1.0f, 2.0f);
        if (scale > 1.01f && w == guest_width_ && h == guest_height_) {
            pw = uint32_t(std::lround(double(w) * double(scale)));
            ph = uint32_t(std::lround(double(h) * double(scale)));
        } else {
            pw = w;
            ph = h;
        }
    }

    ColorTarget& EnsureColorTarget(uint32_t rt_va, uint32_t w, uint32_t h) {
        if (!w) w = guest_width_;
        if (!h) h = guest_height_;
        uint32_t pw = w, ph = h;
        PhysicalTargetSize(w, h, pw, ph);
        const uint64_t key = DepthKey(rt_va, w, h);
        auto& ct = color_rts_[key];
        if (!ct.tex || ct.w != w || ct.h != h || ct.phys_w != pw || ct.phys_h != ph) {
            MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:pw
                                                                                         height:ph
                                                                                      mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            ct.tex = [device_ newTextureWithDescriptor:td];
            ct.w = w;
            ct.h = h;
            ct.phys_w = pw;
            ct.phys_h = ph;
            ct.pending_clear = true;
            ct.clear_color = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
            ct.drawn = false;
            ct.mem_sig_valid = false;
            const uint32_t bytes = w * h * 4u;
            if (rt_va && bytes >= 64 && mem::IsCommitted(rt_va) && mem::IsCommitted(rt_va + bytes - 1)) {
                ct.mem_sig = MemSig(static_cast<const uint8_t*>(kernel::HostPtr(rt_va)), bytes);
                ct.mem_sig_valid = true;
            }
        }
        return ct;
    }

    // The title's own D3D calls (BlockOnResource, Lock, BlockUntilNotBusy) bump a surface's dirty epoch even when
    // the CPU wrote nothing; the GPU never writes guest memory here, so a render target is still the GPU's
    // picture unless the bytes in guest memory really changed. Mirrors d3d12.cpp LatchCpuWrite ("a lock alone
    // proves nothing"). Without it every render target the title touched before sampling (the 320x240 neon
    // volume mask, reflection maps) fell back to empty guest memory.
    bool ColorTargetIsCurrent(ColorTarget& ct, uint32_t data_va) {
        const uint64_t e = DirtyEpoch(data_va);
        if (ct.drawn_epoch == e) return true;
        const uint32_t bytes = ct.w * ct.h * 4u;
        if (ct.mem_sig_valid && bytes >= 64 && mem::IsCommitted(data_va) && mem::IsCommitted(data_va + bytes - 1)) {
            const uint64_t sig = MemSig(static_cast<const uint8_t*>(kernel::HostPtr(data_va)), bytes);
            if (sig == ct.mem_sig) {
                ct.drawn_epoch = e;
                static bool logged = false;
                if (!logged) {
                    logged = true;
                    LOGR("metal: render target %08X (%ux%u) kept after a title lock/block with unchanged memory",
                         data_va, ct.w, ct.h);
                }
                return true;
            }
            ct.mem_sig = sig;  // a real CPU write: sampled from memory until drawn into again
            ct.drawn = false;
        }
        return false;
    }

    static uint64_t DepthKey(uint32_t zs_va, uint32_t w, uint32_t h) {
        return (uint64_t(zs_va) << 32) | (uint64_t(w & 0xFFFFu) << 16) | uint64_t(h & 0xFFFFu);
    }

    DepthTarget& EnsureDepthTarget(uint32_t zs_va, uint32_t w, uint32_t h) {
        if (!w) w = guest_width_;
        if (!h) h = guest_height_;
        uint32_t pw = w, ph = h;
        PhysicalTargetSize(w, h, pw, ph);
        // Keep unbound-ZS scratch depth textures completely separate from real guest depth
        // buffers in depth_rts_ so color render targets (car paint/vinyl, envmap, neon RT,
        // backbuffer) can never pollute depth_rts_ or get mistaken for depth surfaces by DepthCopy.
        const uint64_t key = DepthKey(zs_va, w, h);
        auto& dt = (zs_va != 0) ? depth_rts_[key] : scratch_depth_rts_[key];
        if (!dt.tex || dt.w != w || dt.h != h || dt.phys_w != pw || dt.phys_h != ph) {
            MTLTextureDescriptor* dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                          width:pw
                                                                                         height:ph
                                                                                      mipmapped:NO];
            dd.storageMode = MTLStorageModePrivate;
            dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            dt.tex = [device_ newTextureWithDescriptor:dd];
            dt.w = w;
            dt.h = h;
            dt.phys_w = pw;
            dt.phys_h = ph;
            dt.pending_clear = true;
            dt.clear_depth = 1.0;
            dt.pending_stencil_clear = true;
            dt.clear_stencil = 0;
        }
        return dt;
    }

    void FlushDepthClear(DepthTarget& dt) {
        if ((!dt.pending_clear && !dt.pending_stencil_clear) || !dt.tex) return;
        EndEncoder();
        if (!EnsureCommandBuffer()) return;
        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.depthAttachment.texture = dt.tex;
        pass.depthAttachment.loadAction = dt.pending_clear ? MTLLoadActionClear : MTLLoadActionLoad;
        pass.depthAttachment.clearDepth = dt.clear_depth;
        pass.depthAttachment.storeAction = MTLStoreActionStore;
        pass.stencilAttachment.texture = dt.tex;
        pass.stencilAttachment.loadAction = dt.pending_stencil_clear ? MTLLoadActionClear : MTLLoadActionLoad;
        pass.stencilAttachment.clearStencil = dt.clear_stencil;
        pass.stencilAttachment.storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cmd_buf_ renderCommandEncoderWithDescriptor:pass];
        if (enc) [enc endEncoding];
        dt.pending_clear = false;
        dt.pending_stencil_clear = false;
    }

    // A depth buffer drawn as colour into another depth buffer's memory: copy/downsample as depth.
    // Mirrors D3D12Backend::DepthCopy so MC3's 320x240 car underglow neon light volumes test
    // against downsampled scene depth instead of an empty buffer.
    bool DepthCopy(const State& s) {
        TextureDesc d;
        if (!s.rt.header || !s.textures[0] || !Describe(s.textures[0], d) || Format(d.format).depth ||
            d.cube || d.depth != 1 || !d.data) {
            return false;
        }
        const uint64_t src_key = DepthKey(d.data, d.width, d.height);
        auto si = depth_rts_.find(src_key);
        if (si == depth_rts_.end() || !si->second.tex) return false;

        uint32_t gw = 0, gh = 0;
        SurfaceSize(s.rt, gw, gh);
        if (!gw || !gh) return false;
        const uint32_t dst_va = mem::VirtualFromPhysical(s.rt.data);
        if (!dst_va) return false;
        const uint64_t dst_key = DepthKey(dst_va, gw, gh);
        auto di = depth_rts_.find(dst_key);
        if (di == depth_rts_.end()) {
            // Handle frame-1 640x480/720x480 -> 320x240/360x240 depth downsample before dst has been
            // cleared/bound as ZS, while never mistaking a same-size color RT for a depth buffer.
            if (dst_key == src_key || gw * 2 != d.width || gh * 2 != d.height ||
                color_rts_.find(dst_key) != color_rts_.end()) {
                return false;
            }
            EnsureDepthTarget(dst_va, gw, gh);
            di = depth_rts_.find(dst_key);
            si = depth_rts_.find(src_key);
        }
        if (di == depth_rts_.end() || si == depth_rts_.end() || di == si || !di->second.tex || !depth_copy_pso_) {
            return false;
        }

        static bool logged_dc = false;
        if (!logged_dc) {
            logged_dc = true;
            LOGR("metal: DepthCopy %08X (%ux%u) -> %08X (%ux%u)", d.data, d.width, d.height, dst_va, gw, gh);
        }

        DepthTarget& src = si->second;
        DepthTarget& dst = di->second;
        @autoreleasepool {
            EndEncoder();
            if (src.pending_clear) FlushDepthClear(src);
            if (!EnsureCommandBuffer()) return true;
            MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.depthAttachment.texture = dst.tex;
            pass.depthAttachment.loadAction = MTLLoadActionDontCare;
            pass.depthAttachment.storeAction = MTLStoreActionStore;
            pass.stencilAttachment.texture = dst.tex;
            pass.stencilAttachment.loadAction = dst.pending_stencil_clear ? MTLLoadActionClear : MTLLoadActionLoad;
            pass.stencilAttachment.clearStencil = dst.clear_stencil;
            pass.stencilAttachment.storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cmd_buf_ renderCommandEncoderWithDescriptor:pass];
            if (enc) {
                [enc setRenderPipelineState:depth_copy_pso_];
                [enc setCullMode:MTLCullModeNone];
                [enc setDepthClipMode:MTLDepthClipModeClamp];
                id<MTLDepthStencilState> dss = GetDepthStencil(true, true, 8 /* ALWAYS */);
                if (dss) [enc setDepthStencilState:dss];
                [enc setFragmentTexture:src.tex atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [enc endEncoding];
            }
            dst.pending_clear = false;
            dst.pending_stencil_clear = false;
        }
        return true;
    }

    void UpdateOrbitCamera() {
        if (orbit_updated_frame_ == frame_id_) return;
        orbit_updated_frame_ = frame_id_;
        const double now = CACurrentMediaTime();
        const float dt = (orbit_last_time_ > 0.0)
            ? std::clamp(float(now - orbit_last_time_), 0.0f, 0.05f)
            : (1.0f / 60.0f);
        orbit_last_time_ = now;

        if (input::GetUiMode() != input::UiMode::Driving) {
            orbit_yaw_ = 0.0f;
            orbit_pitch_ = 0.0f;
            orbit_active_ = false;
            return;
        }

        float rx = 0.0f, ry = 0.0f;
        input::GetRightStick(rx, ry);
        constexpr float kDead = 0.06f;
        constexpr float kPi = 3.14159265f;
        if (std::fabs(rx) > kDead || std::fabs(ry) > kDead) {
            if (std::fabs(rx) > kDead) {
                orbit_yaw_ += rx * 2.65f * dt;
                while (orbit_yaw_ > kPi) orbit_yaw_ -= 2.0f * kPi;
                while (orbit_yaw_ < -kPi) orbit_yaw_ += 2.0f * kPi;
            }
            if (std::fabs(ry) > kDead) {
                orbit_pitch_ = std::clamp(orbit_pitch_ + ry * 1.40f * dt, -0.26f, 0.52f);
            }
        } else if (orbit_active_) {
            const float decay = std::exp(-7.5f * dt);
            orbit_yaw_ *= decay;
            orbit_pitch_ *= decay;
            if (std::fabs(orbit_yaw_) < 0.002f) orbit_yaw_ = 0.0f;
            if (std::fabs(orbit_pitch_) < 0.002f) orbit_pitch_ = 0.0f;
        }
        orbit_active_ = (std::fabs(orbit_yaw_) > 1e-4f || std::fabs(orbit_pitch_) > 1e-4f);
    }

    void BuildOrbitView(const State& s, float out[16]) const {
        const float* v = s.transforms[2].data();
        const float rx = v[0], ry = v[4], rz = v[8];
        const float ux = v[1], uy = v[5], uz = v[9];
        const float c2x = v[2], c2y = v[6], c2z = v[10];
        const float ex = -(v[12] * rx + v[13] * ux + v[14] * c2x);
        const float ey = -(v[12] * ry + v[13] * uy + v[14] * c2y);
        const float ez = -(v[12] * rz + v[13] * uz + v[14] * c2z);

        // Preserve original view/projection handedness (D3D8 LH: proj[11]>0, +Z fwd; RH: proj[11]<0, -Z fwd).
        const float rh = (s.transforms[3][11] < 0.0f) ? -1.0f : 1.0f;
        const float fx = c2x * rh, fy = c2y * rh, fz = c2z * rh;

        const float aim_x = ex + fx * 5.2f;
        const float aim_y = ey + fy * 5.2f;
        const float aim_z = ez + fz * 5.2f;

        float px = aim_x, py = aim_y, pz = aim_z;
        float min_eye_y = ey - 0.8f;

        const float* host_src = (s.host[0] >= 1.0f) ? s.host.data()
                              : (scene_has_cars_ ? scene_host_.data() : nullptr);
        if (host_src) {
            const size_t n = std::min<size_t>(size_t(host_src[0]), State::kHostCars);
            float best_d2 = 18.0f * 18.0f;
            for (size_t i = 0; i < n; ++i) {
                const float* m = host_src + 4 + i * State::kHostCarStride;
                const float cx = m[9], cy = m[10], cz = m[11];
                if (!std::isfinite(cx) || !std::isfinite(cy) || !std::isfinite(cz)) continue;
                const float dx = cx - aim_x, dy = cy - aim_y, dz = cz - aim_z;
                const float d2 = dx * dx + dy * dy + dz * dz;
                if (d2 < best_d2) {
                    best_d2 = d2;
                    px = cx;
                    py = cy + 0.95f;
                    pz = cz;
                    min_eye_y = cy + 0.60f;
                }
            }
        }

        const float ox = ex - px, oy = ey - py, oz = ez - pz;
        const float dist = std::clamp(std::sqrt(ox * ox + oy * oy + oz * oz), 3.2f, 14.0f);
        const float base_yaw = std::atan2(ox, oz);
        const float base_pitch = std::asin(std::clamp(oy / dist, -0.75f, 0.75f));
        const float ny = base_yaw + orbit_yaw_;
        const float np = std::clamp(base_pitch + orbit_pitch_, 0.04f, 0.92f);

        const float cp = std::cos(np);
        const float nx = px + std::sin(ny) * cp * dist;
        const float ny_eye = std::max(py + std::sin(np) * dist, min_eye_y);
        const float nz = pz + std::cos(ny) * cp * dist;

        // Build left-handed D3D8 LookAt view matrix matching debug_tools.cpp ToView.
        float dfx = px - nx, dfy = py - ny_eye, dfz = pz - nz;
        const float flen = std::sqrt(dfx * dfx + dfy * dfy + dfz * dfz);
        if (flen > 1e-5f) { dfx /= flen; dfy /= flen; dfz /= flen; }
        else { dfx = 0.0f; dfy = 0.0f; dfz = 1.0f; }

        // Match original handedness (LH: right = up x fwd, col2 = +fwd; RH: right = fwd x up, col2 = -fwd).
        float drx = dfz * rh, dry = 0.0f, drz = -dfx * rh;
        const float rlen = std::sqrt(drx * drx + drz * drz);
        if (rlen > 1e-5f) { drx /= rlen; drz /= rlen; }
        else { drx = 1.0f; drz = 0.0f; }

        // up = (LH: fwd x right, RH: right x fwd)
        const float dux = (dfy * drz - dfz * dry) * rh;
        const float duy = (dfz * drx - dfx * drz) * rh;
        const float duz = (dfx * dry - dfy * drx) * rh;

        const float oc2x = dfx * rh, oc2y = dfy * rh, oc2z = dfz * rh;
        out[0] = drx; out[1] = dux; out[2] = oc2x; out[3] = 0.0f;
        out[4] = dry; out[5] = duy; out[6] = oc2y; out[7] = 0.0f;
        out[8] = drz; out[9] = duz; out[10] = oc2z; out[11] = 0.0f;
        out[12] = -(drx * nx + dry * ny_eye + drz * nz);
        out[13] = -(dux * nx + duy * ny_eye + duz * nz);
        out[14] = -(oc2x * nx + oc2y * ny_eye + oc2z * nz);
        out[15] = 1.0f;
    }

    static bool ApplyOrbitToVsc(const State& s, const float v_orig[16], const float v_new[16],
                                std::array<std::array<float, 4>, 192>& out_vsc) {
        const float* proj = s.transforms[3].data();
        float vp_orig[16], inv_vp[16], vp_new[16], m_clip[16];
        MulMat4(v_orig, proj, vp_orig);
        if (!InvertMat4(vp_orig, inv_vp)) return false;
        MulMat4(v_new, proj, vp_new);
        MulMat4(inv_vp, vp_new, m_clip);

        // MC3 car/ped/light-volume vertex programs store transpose(W * V * P) in c4..c7 (vsc[100..103])
        // or c0..c3 (vsc[96..99]). Verify W = wvp * inv(vp_orig) is a rigid/affine world matrix
        // before replacing it with W * V_orbit * P = wvp * m_clip.
        auto try_slot = [&](size_t base_reg) -> bool {
            float wvp[16], w[16];
            for (int r = 0; r < 4; ++r) {
                for (int c = 0; c < 4; ++c) {
                    wvp[r * 4 + c] = s.vsc[base_reg + size_t(c)][size_t(r)];
                }
            }
            MulMat4(wvp, inv_vp, w);
            for (float f : w) {
                if (!std::isfinite(f)) return false;
            }
            if (std::fabs(w[3]) > 0.02f || std::fabs(w[7]) > 0.02f ||
                std::fabs(w[11]) > 0.02f || std::fabs(w[15] - 1.0f) > 0.02f) {
                return false;
            }
            for (int r = 0; r < 3; ++r) {
                const float n = std::sqrt(w[r * 4 + 0] * w[r * 4 + 0] +
                                          w[r * 4 + 1] * w[r * 4 + 1] +
                                          w[r * 4 + 2] * w[r * 4 + 2]);
                if (n < 0.05f || n > 20.0f) return false;
            }
            float wvp_new[16];
            MulMat4(wvp, m_clip, wvp_new);
            out_vsc = s.vsc;
            for (int r = 0; r < 4; ++r) {
                for (int c = 0; c < 4; ++c) {
                    out_vsc[base_reg + size_t(c)][size_t(r)] = wvp_new[r * 4 + c];
                }
            }
            return true;
        };

        return try_slot(100) || try_slot(96);
    }

    void ApplyHeadlightBeams() {
        beam_done_frame_ = frame_id_;
        if (!headlight_beam_pso_ || !scene_has_cars_ || !scene_rt_va_) return;
        const size_t total_cars = std::isfinite(scene_host_[0]) && scene_host_[0] > 0.0f
            ? std::min<size_t>(size_t(scene_host_[0]), State::kHostCars)
            : 0u;
        if (!total_cars) return;

        auto ct_it = color_rts_.find(DepthKey(scene_rt_va_, scene_w_, scene_h_));
        if (ct_it == color_rts_.end() || !ct_it->second.tex) return;
        const uint64_t dt_key = (uint64_t(scene_zs_va_) << 32) |
                                (uint64_t(scene_w_ & 0xFFFFu) << 16) | uint64_t(scene_h_ & 0xFFFFu);
        auto dt_it = depth_rts_.find(dt_key);
        if (dt_it == depth_rts_.end() || !dt_it->second.tex) return;
        ColorTarget& ct = ct_it->second;
        DepthTarget& dt = dt_it->second;
        if (dt.phys_w != ct.phys_w || dt.phys_h != ct.phys_h) return;

        float vp[16], inv_vp[16];
        MulMat4(scene_view_, scene_proj_, vp);
        if (!InvertMat4(vp, inv_vp)) return;

        float eye[3];
        for (int j = 0; j < 3; ++j) {
            eye[j] = -(scene_view_[12] * scene_view_[j * 4] +
                       scene_view_[13] * scene_view_[j * 4 + 1] +
                       scene_view_[14] * scene_view_[j * 4 + 2]);
        }

        struct Candidate {
            float d2;
            const float* m;
        };
        std::vector<Candidate> cands;
        cands.reserve(total_cars);
        constexpr float kMaxDist = 56.0f;
        for (size_t i = 0; i < total_cars; ++i) {
            const float* m = scene_host_.data() + 4 + i * State::kHostCarStride;
            const float dx = m[9] - eye[0], dy = m[10] - eye[1], dz = m[11] - eye[2];
            const float d2 = dx * dx + dy * dy + dz * dz;
            if (!std::isfinite(d2) || d2 > kMaxDist * kMaxDist) continue;
            // Reject upside-down / non-car degenerate matrices.
            const float up_len = std::sqrt(m[3] * m[3] + m[4] * m[4] + m[5] * m[5]);
            if (up_len < 1e-4f || (m[4] / up_len) < 0.5f) continue;
            cands.push_back({d2, m});
        }
        if (cands.empty()) return;
        std::sort(cands.begin(), cands.end(), [](const Candidate& a, const Candidate& b) { return a.d2 < b.d2; });

        std::vector<const float*> chosen;
        chosen.reserve(4);
        for (const auto& c : cands) {
            bool dup = false;
            for (const float* prev : chosen) {
                const float dx = c.m[9] - prev[9], dy = c.m[10] - prev[10], dz = c.m[11] - prev[11];
                if (dx * dx + dy * dy + dz * dz < 2.2f * 2.2f) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                chosen.push_back(c.m);
                if (chosen.size() >= 4) break;
            }
        }
        if (chosen.empty()) return;

        HostBeamUniforms u{};
        std::memcpy(u.m, inv_vp, sizeof(inv_vp));
        const float sc_x = float(ct.phys_w) / float(std::max(ct.w, 1u));
        const float sc_y = float(ct.phys_h) / float(std::max(ct.h, 1u));
        const float vx = float(scene_viewport_.x) * sc_x;
        const float vy = float(scene_viewport_.y) * sc_y;
        const float vw = float(scene_viewport_.w ? scene_viewport_.w : ct.w) * sc_x;
        const float vh = float(scene_viewport_.h ? scene_viewport_.h : ct.h) * sc_y;
        u.vp[0] = vx;
        u.vp[1] = vy;
        u.vp[2] = vw;
        u.vp[3] = vh;
        u.z[0] = scene_viewport_.min_z;
        u.z[1] = scene_viewport_.max_z;
        u.z[2] = float(chosen.size());
        u.z[3] = 0.0f;

        constexpr float kPi = 3.14159265f;
        constexpr float kPitchRad = -10.0f * kPi / 180.0f;
        constexpr float kHalfFovRad = 44.0f * kPi / 180.0f;
        const float cos_outer = std::cos(kHalfFovRad);
        const float cos_inner = std::cos(kHalfFovRad * 0.45f);
        const float cos_p = std::cos(kPitchRad);
        const float sin_p = std::sin(kPitchRad);

        auto norm3 = [](float v[3]) {
            const float n = std::sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
            if (n > 1e-5f) { v[0] /= n; v[1] /= n; v[2] /= n; }
        };

        for (size_t i = 0; i < chosen.size(); ++i) {
            const float* m = chosen[i];
            float up_c[3] = {m[3], m[4], m[5]};
            float fwd[3] = {-m[6], -m[7], -m[8]};
            norm3(up_c);
            norm3(fwd);
            float dir[3] = {
                fwd[0] * cos_p + up_c[0] * sin_p,
                fwd[1] * cos_p + up_c[1] * sin_p,
                fwd[2] * cos_p + up_c[2] * sin_p
            };
            norm3(dir);

            float pos[3];
            if (m[15] >= 0.5f) {
                const float* anc = m + 12;
                for (int j = 0; j < 3; ++j) {
                    pos[j] = m[9 + j] + anc[0] * m[j] + anc[1] * m[3 + j] + anc[2] * m[6 + j];
                }
            } else {
                for (int j = 0; j < 3; ++j) {
                    pos[j] = m[9 + j] + fwd[j] * 2.35f + up_c[j] * 0.70f;
                }
            }

            HostBeamData& bd = u.beams[i];
            bd.lp[0] = pos[0]; bd.lp[1] = pos[1]; bd.lp[2] = pos[2]; bd.lp[3] = (i == 0) ? 36.0f : 28.0f;
            bd.ld[0] = dir[0]; bd.ld[1] = dir[1]; bd.ld[2] = dir[2]; bd.ld[3] = cos_outer;
            // Warm halogen/xenon headlight glow; player car slightly brighter and longer reach.
            bd.col[0] = 1.00f; bd.col[1] = 0.89f; bd.col[2] = 0.70f; bd.col[3] = (i == 0) ? 2.15f : 1.55f;
            bd.ext[0] = cos_inner; bd.ext[1] = 0.0f; bd.ext[2] = 0.0f; bd.ext[3] = 0.0f;
        }

        // Prepare real-time 3D depth-projected underglow neon uniforms for the player's vehicle (chosen[0]).
        const uint32_t neon_preset = g_underglow_neon.load(std::memory_order_relaxed);
        HostUnderglowUniforms nu{};
        bool draw_neon = false;
        if (neon_preset > 0u && underglow_neon_pso_ && !chosen.empty()) {
            const float* pm = chosen[0];
            const float dx = pm[9] - eye[0], dy = pm[10] - eye[1], dz = pm[11] - eye[2];
            const float dist = std::sqrt(dx * dx + dy * dy + dz * dz);
            const float dist_fade = std::clamp(1.0f - (dist - 28.0f) / 24.0f, 0.0f, 1.0f);
            if (dist_fade > 0.01f) {
                std::memcpy(nu.m, inv_vp, sizeof(inv_vp));
                float r0[3] = {pm[0], pm[1], pm[2]};
                float r1[3] = {pm[3], pm[4], pm[5]};
                float r2[3] = {pm[6], pm[7], pm[8]};
                norm3(r0);
                norm3(r1);
                norm3(r2);
                nu.r0[0] = r0[0]; nu.r0[1] = r0[1]; nu.r0[2] = r0[2]; nu.r0[3] = 0.0f;
                nu.r1[0] = r1[0]; nu.r1[1] = r1[1]; nu.r1[2] = r1[2]; nu.r1[3] = 0.0f;
                nu.r2[0] = r2[0]; nu.r2[1] = r2[1]; nu.r2[2] = r2[2]; nu.r2[3] = 0.0f;
                nu.r3[0] = pm[9]; nu.r3[1] = pm[10]; nu.r3[2] = pm[11]; nu.r3[3] = dist_fade;
                nu.vp[0] = vx; nu.vp[1] = vy; nu.vp[2] = vw; nu.vp[3] = vh;
                const bool is_bike = (pm[15] > 1.5f || pm[15] < -0.5f);
                nu.z[0] = scene_viewport_.min_z;
                nu.z[1] = scene_viewport_.max_z;
                nu.z[2] = is_bike ? 0.32f : 0.78f;
                nu.z[3] = is_bike ? 0.92f : 1.75f;
                nu.col[3] = is_bike ? 0.95f : 1.25f;

                static constexpr float kNeonPalette[10][3] = {
                    {0.00f, 0.00f, 0.00f},  // 0: Off
                    {0.05f, 1.00f, 0.78f},  // 1: Cyan (Tokyo StreetGlow mint-cyan)
                    {0.10f, 1.00f, 0.22f},  // 2: Green
                    {0.12f, 0.48f, 1.00f},  // 3: Blue
                    {1.00f, 0.08f, 0.14f},  // 4: Red
                    {0.68f, 0.14f, 1.00f},  // 5: Purple
                    {1.00f, 0.12f, 0.68f},  // 6: Pink
                    {1.00f, 0.90f, 0.08f},  // 7: Yellow
                    {1.00f, 0.42f, 0.04f},  // 8: Orange
                    {0.88f, 0.95f, 1.00f},  // 9: White
                };
                if (neon_preset == 10u) {
                    const double h = std::fmod(CACurrentMediaTime() * 0.28, 1.0) * 6.0;
                    const int hi = int(h) % 6;
                    const float f = float(h - std::floor(h));
                    const float qv = 1.0f - f;
                    float rr = 1.0f, gg = 0.0f, bb = 0.0f;
                    switch (hi) {
                    case 0: rr = 1.0f; gg = f;    bb = 0.08f; break;
                    case 1: rr = qv;   gg = 1.0f; bb = 0.08f; break;
                    case 2: rr = 0.08f; gg = 1.0f; bb = f;    break;
                    case 3: rr = 0.08f; gg = qv;   bb = 1.0f; break;
                    case 4: rr = f;    gg = 0.08f; bb = 1.0f; break;
                    default: rr = 1.0f; gg = 0.08f; bb = qv;  break;
                    }
                    nu.col[0] = rr; nu.col[1] = gg; nu.col[2] = bb;
                } else {
                    const uint32_t idx = std::min<uint32_t>(neon_preset, 9u);
                    nu.col[0] = kNeonPalette[idx][0];
                    nu.col[1] = kNeonPalette[idx][1];
                    nu.col[2] = kNeonPalette[idx][2];
                }
                draw_neon = true;
            }
        }

        // End current pass so dt.tex is cleanly flushed before shader read, then blend beams & neon onto ct.tex.
        EndEncoder();
        if (!EnsureCommandBuffer()) return;
        @autoreleasepool {
            MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = ct.tex;
            pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cmd_buf_ renderCommandEncoderWithDescriptor:pass];
            if (enc) {
                [enc setCullMode:MTLCullModeNone];
                [enc setDepthClipMode:MTLDepthClipModeClamp];
                [enc setRenderPipelineState:headlight_beam_pso_];
                [enc setFragmentTexture:dt.tex atIndex:0];
                [enc setFragmentBytes:&u length:sizeof(u) atIndex:0];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                if (draw_neon) {
                    [enc setRenderPipelineState:underglow_neon_pso_];
                    [enc setFragmentBytes:&nu length:sizeof(nu) atIndex:0];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }
                [enc endEncoding];
            }
        }
        ct.drawn = true;
    }

    void ResetEncoderState() {
        bound_pso_ = nil;
        bound_dss_ = nil;
        for (int t = 0; t < 4; ++t) {
            bound_tex_[t] = nil;
            bound_smp_[t] = nil;
        }
        bound_vs_buf0_ = nil;
        bound_vs_buf16_ = nil;
        bound_vs_buf17_ = nil;
        bound_fs_buf17_ = nil;
        bound_scissor_valid_ = false;
        bound_blend_color_valid_ = false;
        bound_vsc_valid_ = false;
        bound_cull_valid_ = false;
        bound_depth_clip_valid_ = false;
        bound_bias_valid_ = false;
        bound_stencil_ref_valid_ = false;
        vis_counting_ = false;
    }

    bool AllocateRing(const void* data, size_t bytes, size_t align, __strong id<MTLBuffer>& out_buf, NSUInteger& out_off) {
        if (bytes == 0) return false;
        const size_t mask = align - 1;
        const size_t aligned = (ring_off_ + mask) & ~mask;
        if (ring_buf_[ring_idx_] && ring_ptr_[ring_idx_] && aligned + bytes <= kRingSize) {
            std::memcpy(ring_ptr_[ring_idx_] + aligned, data, bytes);
            out_buf = ring_buf_[ring_idx_];
            out_off = NSUInteger(aligned);
            ring_off_ = aligned + bytes;
            return true;
        }
        out_buf = [device_ newBufferWithBytes:data length:bytes options:MTLResourceStorageModeShared];
        out_off = 0;
        return out_buf != nil;
    }

    void EndEncoder() {
        if (encoder_) {
            [encoder_ endEncoding];
            encoder_ = nil;
            active_color_tex_ = nil;
            active_depth_tex_ = nil;
            active_ct_ = nullptr;
            ResetEncoderState();
        }
    }

    bool EnsureCommandBuffer() {
        if (cmd_buf_) return true;
        if (frame_sem_) {
            dispatch_semaphore_wait(frame_sem_, DISPATCH_TIME_FOREVER);
            ring_idx_ = (ring_idx_ + 1) % kRingCount;
            ring_off_ = 0;
            vis_next_ = 0;
            if (vis_ptr_[ring_idx_]) {
                std::memset(vis_ptr_[ring_idx_], 0, kVisQueries * sizeof(uint64_t));
            }
        }
        cmd_buf_ = [queue_ commandBuffer];
        if (!cmd_buf_) {
            if (frame_sem_) dispatch_semaphore_signal(frame_sem_);
            return false;
        }
        return true;
    }

    void CommitCommandBuffer() {
        if (!cmd_buf_) return;
        dispatch_semaphore_t sem = frame_sem_;
        const uint32_t cb_ring = ring_idx_;
        id<MTLBuffer> vis_buf = vis_buf_[cb_ring];
        const uint64_t* vis_ptr = vis_ptr_[cb_ring];
        std::shared_ptr<std::vector<PendingReport>> reports;
        if (!pending_reports_.empty()) {
            reports = std::make_shared<std::vector<PendingReport>>(std::move(pending_reports_));
            pending_reports_.clear();
        }
        counted_.clear();
        [cmd_buf_ addCompletedHandler:^(__unused id<MTLCommandBuffer> cb) {
            (void)vis_buf;
            if (reports && vis_ptr) {
                static std::atomic<bool> logged_vis{false};
                for (const PendingReport& r : *reports) {
                    double pixels = 0.0;
                    for (const VisQuery& q : r.queries) {
                        if (q.index < kVisQueries && q.samples_per_pixel > 0.0f) {
                            pixels += double(vis_ptr[q.index]) / double(q.samples_per_pixel);
                        }
                    }
                    const uint32_t cnt = uint32_t(std::lround(pixels));
                    if (cnt > 0 && !logged_vis.exchange(true, std::memory_order_relaxed)) {
                        LOGR("metal: VisibilityReport first non-zero count=%u (queries=%zu va=%08X)",
                             cnt, r.queries.size(), r.va);
                    }
                    if (r.va && mem::IsCommitted(r.va) && mem::IsCommitted(r.va + 15)) {
                        kernel::W32(r.va + 0, r.frame);
                        kernel::W32(r.va + 4, 0);
                        kernel::W32(r.va + 8, cnt);
                        std::atomic_thread_fence(std::memory_order_release);
                        kernel::W32(r.va + 12, 0);
                    }
                }
            }
            if (sem) dispatch_semaphore_signal(sem);
        }];
        [cmd_buf_ commit];
        last_cmd_buf_ = cmd_buf_;
        cmd_buf_ = nil;
    }

    void FlushColorClear(ColorTarget& ct) {
        if (!ct.pending_clear || !ct.tex) return;
        EndEncoder();
        if (!EnsureCommandBuffer()) return;
        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = ct.tex;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].clearColor = ct.clear_color;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cmd_buf_ renderCommandEncoderWithDescriptor:pass];
        if (enc) [enc endEncoding];
        ct.pending_clear = false;
    }

    id<MTLTexture> CopyToFeedback(id<MTLTexture> src) {
        if (!src) return black_tex_;
        const NSUInteger w = src.width, h = src.height;
        if (!feedback_tex_ || feedback_tex_.width != w || feedback_tex_.height != h) {
            MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:w
                                                                                         height:h
                                                                                      mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageShaderRead;
            feedback_tex_ = [device_ newTextureWithDescriptor:td];
        }
        if (!feedback_tex_) return black_tex_;
        EndEncoder();
        if (!EnsureCommandBuffer()) return black_tex_;
        id<MTLBlitCommandEncoder> blit = [cmd_buf_ blitCommandEncoder];
        if (blit) {
            [blit copyFromTexture:src
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(w, h, 1)
                        toTexture:feedback_tex_
                 destinationSlice:0
                 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
        }
        return feedback_tex_;
    }

    static MTLSamplerAddressMode ToMetalAddress(uint32_t v, uint32_t border_color) {
        switch (v) {
        case 2: return MTLSamplerAddressModeMirrorRepeat;
        case 3:
        case 5: return MTLSamplerAddressModeClampToEdge;
        case 4:
            if (@available(iOS 14.0, *)) {
                return MTLSamplerAddressModeClampToBorderColor;
            }
            return (border_color == 0u) ? MTLSamplerAddressModeClampToZero : MTLSamplerAddressModeClampToEdge;
        default: return MTLSamplerAddressModeRepeat;
        }
    }

    static uint32_t BorderColorBucket(uint32_t border) {
        const uint32_t a = (border >> 24) & 0xFFu;
        if (a < 128u) return 0u;  // TransparentBlack
        const uint32_t rgb = ((border >> 16) & 0xFFu) + ((border >> 8) & 0xFFu) + (border & 0xFFu);
        return (rgb >= 384u) ? 2u : 1u;  // 2=OpaqueWhite, 1=OpaqueBlack
    }

    id<MTLSamplerState> GetStageSampler(uint32_t addr_u, uint32_t addr_v, uint32_t addr_w,
                                        bool min_lin, bool mag_lin, bool aniso, uint32_t border) {
        const MTLSamplerAddressMode au = ToMetalAddress(addr_u, border);
        const MTLSamplerAddressMode av = ToMetalAddress(addr_v, border);
        const MTLSamplerAddressMode aw = ToMetalAddress(addr_w, border);
        if (min_lin && mag_lin && au == av && aw == MTLSamplerAddressModeClampToEdge) {
            if (au == MTLSamplerAddressModeClampToEdge) return (aniso && aniso_sampler_) ? aniso_sampler_ : sampler_;
            if (au == MTLSamplerAddressModeRepeat) return (aniso && aniso_wrap_sampler_) ? aniso_wrap_sampler_ : wrap_sampler_;
        }
        const bool uses_border = (addr_u == 4u || addr_v == 4u || addr_w == 4u);
        const uint32_t b_bucket = uses_border ? BorderColorBucket(border) : 0u;
        const uint32_t key = (uint32_t(au) & 7u) | ((uint32_t(av) & 7u) << 3) | ((uint32_t(aw) & 7u) << 6) |
                             (min_lin ? 0x200u : 0u) | (mag_lin ? 0x400u : 0u) | (aniso ? 0x800u : 0u) |
                             ((b_bucket & 3u) << 12);
        if (auto it = stage_samplers_.find(key); it != stage_samplers_.end()) return it->second;
        MTLSamplerDescriptor* sd = [[MTLSamplerDescriptor alloc] init];
        sd.minFilter = min_lin ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        sd.magFilter = mag_lin ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        sd.sAddressMode = au;
        sd.tAddressMode = av;
        sd.rAddressMode = aw;
        if (uses_border) {
            if (@available(iOS 14.0, *)) {
                sd.borderColor = (b_bucket == 2u) ? MTLSamplerBorderColorOpaqueWhite
                               : (b_bucket == 1u) ? MTLSamplerBorderColorOpaqueBlack
                                                  : MTLSamplerBorderColorTransparentBlack;
            }
        }
        if (aniso) sd.maxAnisotropy = 8;
        id<MTLSamplerState> smp = [device_ newSamplerStateWithDescriptor:sd];
        stage_samplers_[key] = smp ? smp : sampler_;
        return stage_samplers_[key];
    }

    id<MTLSamplerState> GetShadowSampler(uint32_t shadow_func, bool linear) {
        // NV2A tests texel OP ref; Metal/D3D12 sample_compare tests ref OP texel (swapped).
        static const uint8_t kSwap[8] = {0, 4, 2, 6, 1, 5, 3, 7};
        const uint32_t cmp_idx = kSwap[CmpIndex(shadow_func) & 7u];
        const uint32_t key = (cmp_idx & 7u) | (linear ? 8u : 0u);
        if (auto it = shadow_samplers_.find(key); it != shadow_samplers_.end()) return it->second;
        MTLSamplerDescriptor* sd = [[MTLSamplerDescriptor alloc] init];
        sd.minFilter = linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        sd.magFilter = linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.compareFunction = ToMetalCompare(cmp_idx + 1u);
        id<MTLSamplerState> smp = [device_ newSamplerStateWithDescriptor:sd];
        shadow_samplers_[key] = smp ? smp : sampler_;
        return shadow_samplers_[key];
    }

    id<MTLTexture> ResolveTexture(uint32_t header_va, uint32_t palette_va, uint32_t simple_palette,
                                  uint64_t current_rt_key, TextureDesc* out_desc = nullptr,
                                  bool* out_is_rt = nullptr, uint8_t* out_shadow = nullptr) {
        TextureDesc d;
        if (!Describe(header_va, d) || !d.data || !d.width || !d.height) return nil;
        if (out_desc) *out_desc = d;
        if (out_is_rt) *out_is_rt = false;
        if (out_shadow) *out_shadow = 0;
        const auto& fi = Format(d.format);
        const bool is_bc = (fi.host == gpu::Host::BC1 || fi.host == gpu::Host::BC2 || fi.host == gpu::Host::BC3);
        if (fi.depth && !d.cube && d.depth <= 1) {
            if (auto it = depth_rts_.find(DepthKey(d.data, d.width, d.height));
                it != depth_rts_.end() && it->second.tex) {
                if (it->second.pending_clear) FlushDepthClear(it->second);
                if (encoder_ && active_depth_tex_ == it->second.tex) EndEncoder();
                if (out_is_rt) *out_is_rt = true;
                const uint8_t sk = (d.format == 0x2Cu || d.format == 0x30u) ? 2u : 1u;
                if (out_shadow) *out_shadow = sk;
                static bool logged_ds = false;
                if (!logged_ds) {
                    logged_ds = true;
                    LOGR("metal: DepthTexSample %08X (%ux%u) fmt=%X shadow=%u", d.data, d.width, d.height, d.format, unsigned(sk));
                }
                return it->second.tex;
            }
        }
        if (!fi.depth && !is_bc && !d.cube && d.depth <= 1 && d.format != 0x24 && d.format != 0x25 && d.format != 0x0B) {
            uint64_t rkey = DepthKey(d.data, d.width, d.height);
            auto it = color_rts_.find(rkey);
            if (it == color_rts_.end()) {
                // Match d3d12.cpp SizedTargetKey (color targets keyed by VA): fall back to the
                // most recently drawn color RT at the same guest VA if texture dimensions differ.
                if (auto vit = color_rt_by_va_.find(d.data); vit != color_rt_by_va_.end()) {
                    rkey = vit->second;
                    it = color_rts_.find(rkey);
                }
            }
            if (it != color_rts_.end() && it->second.tex && it->second.drawn &&
                ColorTargetIsCurrent(it->second, d.data)) {
                if (out_is_rt) *out_is_rt = true;
                if (it->second.pending_clear) FlushColorClear(it->second);
                if (rkey == current_rt_key) {
                    return CopyToFeedback(it->second.tex);
                }
                if (encoder_ && active_color_tex_ == it->second.tex) {
                    EndEncoder();
                }
                return it->second.tex;
            }
        }
        MTLPixelFormat mtl_fmt = MTLPixelFormatBGRA8Unorm;
        if (fi.host == gpu::Host::R32F) mtl_fmt = MTLPixelFormatR32Float;
        else if (fi.host == gpu::Host::R16Unorm) mtl_fmt = MTLPixelFormatR16Unorm;
        else if (fi.host != gpu::Host::BGRA8 && !is_bc) return nil;

        constexpr uint32_t kFmtP8 = 0x0B;
        uint32_t pal_data_va = 0;
        uint32_t pal_buf[256] = {};
        uint64_t pal_hash = 0;
        if (d.format == kFmtP8) {
            size_t pal_bytes = sizeof(pal_buf);
            if (palette_va) {
                pal_data_va = mem::VirtualFromPhysical(kernel::R32(palette_va + 4));
                const uint32_t size_code = (kernel::R32(palette_va) >> 30) & 3u;
                pal_bytes = (256u >> size_code) * sizeof(uint32_t);
            } else if (simple_palette) {
                pal_data_va = mem::VirtualFromPhysical(simple_palette & ~0x3Fu);
                const uint32_t size_code = (simple_palette >> 2) & 3u;
                pal_bytes = (256u >> size_code) * sizeof(uint32_t);
            }
            if (pal_data_va) {
                std::memcpy(pal_buf, kernel::HostPtr(pal_data_va), pal_bytes);
                pal_hash = Hash(pal_buf, sizeof(pal_buf));
            }
        }

        const MTLTextureType want_type = (d.cube && d.width == d.height) ? MTLTextureTypeCube
                                       : (d.depth > 1)                   ? MTLTextureType3D
                                       : MTLTextureType2D;
        const uint64_t cache_key = (uint64_t(pal_data_va) << 32) | d.data;
        auto& entry = tex_cache_[cache_key];
        const bool same_meta = entry.tex && entry.tex.textureType == want_type &&
                               entry.format == d.format && entry.w == d.width &&
                               entry.h == d.height && entry.depth == d.depth;
        // Fast path: already validated during this frame (skips DirtyEpoch mutex & MemSig hashing)
        if (same_meta && entry.frame == frame_id_ && entry.pal_hash == pal_hash) {
            entry.last_used_frame = frame_id_;
            return entry.tex;
        }

        const uint8_t* guest = static_cast<const uint8_t*>(kernel::HostPtr(d.data));
        const uint32_t total = d.linear ? (d.pitch * d.height) : TotalSize(d);
        const uint64_t epoch = DirtyEpoch(d.data) ^ MemSig(guest, total) ^ (pal_hash * 0xBF58476D1CE4E5B9ull);
        if (same_meta && entry.epoch == epoch) {
            entry.frame = frame_id_;
            entry.pal_hash = pal_hash;
            entry.last_used_frame = frame_id_;
            return entry.tex;
        }

        const uint64_t tex_t0 = hitch::NowUs();
        const uint32_t* pal = pal_data_va ? pal_buf : nullptr;
        const bool can_reuse = same_meta && entry.tex.pixelFormat == mtl_fmt &&
                               (entry.last_used_frame + kRingCount <= frame_id_);

        @autoreleasepool {
            if (d.cube && d.width == d.height) {
                id<MTLTexture> tex = can_reuse ? entry.tex : nil;
                if (!tex) {
                    MTLTextureDescriptor* td = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:mtl_fmt
                                                                                                     size:d.width
                                                                                                mipmapped:NO];
                    tex = [device_ newTextureWithDescriptor:td];
                    if (!tex) return nil;
                }
                for (uint32_t face = 0; face < 6; ++face) {
                    uint32_t pitch = 0;
                    DecodeLevel(d, 0, face, guest, pal, scratch_decode_, pitch);
                    if (scratch_decode_.empty() || !pitch) continue;
                    const uint8_t* src_ptr = scratch_decode_.data();
                    if (is_bc) {
                        uint32_t bgra_pitch = 0;
                        DecompressBcToBgra8(fi.host, d.width, d.height, scratch_decode_.data(), scratch_bc_, bgra_pitch);
                        src_ptr = scratch_bc_.data();
                        pitch = bgra_pitch;
                    }
                    [tex replaceRegion:MTLRegionMake2D(0, 0, d.width, d.height)
                           mipmapLevel:0
                                 slice:face
                             withBytes:src_ptr
                           bytesPerRow:pitch
                         bytesPerImage:size_t(pitch) * d.height];
                }
                entry = {tex, d.format, d.width, d.height, d.depth, epoch, pal_hash, frame_id_, frame_id_};
                return tex;
            }

            uint32_t pitch = 0;
            DecodeLevel(d, 0, 0, guest, pal, scratch_decode_, pitch);
            if (scratch_decode_.empty() || !pitch) return nil;
            const uint8_t* upload_ptr = scratch_decode_.data();
            if (is_bc) {
                if (d.depth > 1) {
                    const uint32_t bh = std::max(1u, (d.height + 3) / 4);
                    const size_t slice_in = size_t(pitch) * bh;
                    std::vector<uint8_t> vol;
                    uint32_t bgra_pitch = d.width * 4;
                    vol.reserve(size_t(bgra_pitch) * d.height * d.depth);
                    for (uint32_t z = 0; z < d.depth; ++z) {
                        DecompressBcToBgra8(fi.host, d.width, d.height, scratch_decode_.data() + z * slice_in, scratch_bc_, bgra_pitch);
                        vol.insert(vol.end(), scratch_bc_.begin(), scratch_bc_.end());
                    }
                    scratch_decode_ = std::move(vol);
                    upload_ptr = scratch_decode_.data();
                    pitch = bgra_pitch;
                } else {
                    uint32_t bgra_pitch = 0;
                    DecompressBcToBgra8(fi.host, d.width, d.height, scratch_decode_.data(), scratch_bc_, bgra_pitch);
                    upload_ptr = scratch_bc_.data();
                    pitch = bgra_pitch;
                }
            } else if (d.format == 0x24 || d.format == 0x25) {
                // Fast whole-frame blank check for uniformly filled uninitialized YUY2/UYVY buffers
                // (per-pixel BT.601 studio-range out-of-gamut sanitization already runs inside DecodeLevel).
                const uint32_t yuv_total = d.pitch * d.height;
                if (yuv_total >= 64) {
                    uint32_t dw0 = 0, dw1 = 0, dw2 = 0, dw3 = 0;
                    std::memcpy(&dw0, guest + 0, 4);
                    std::memcpy(&dw1, guest + ((yuv_total / 3) & ~3u), 4);
                    std::memcpy(&dw2, guest + ((yuv_total / 2) & ~3u), 4);
                    std::memcpy(&dw3, guest + (((yuv_total * 2) / 3) & ~3u), 4);
                    if (dw0 == dw1 && dw1 == dw2 && dw2 == dw3) {
                        const bool yuy2 = (d.format == 0x24);
                        const uint8_t b0 = dw0 & 0xFF, b1 = (dw0 >> 8) & 0xFF, b2 = (dw0 >> 16) & 0xFF, b3 = (dw0 >> 24) & 0xFF;
                        const int y0 = yuy2 ? b0 : b1, u = yuy2 ? b1 : b0, y1 = yuy2 ? b2 : b3, v = yuy2 ? b3 : b2;
                        const bool studio_black = (y0 <= 20 && y1 <= 20);
                        const bool bad_pattern = (dw0 == 0u || dw0 == 0xFFFFFFFFu || dw0 == 0xFF000000u ||
                                                  dw0 == 0x000000FFu || dw0 == 0xFF00FF00u || dw0 == 0x00FF00FFu ||
                                                  std::abs(u - 128) > 36 || std::abs(v - 128) > 36);
                        if (studio_black && bad_pattern) {
                            for (size_t i = 0; i + 3 < scratch_decode_.size(); i += 4) {
                                scratch_decode_[i + 0] = 0;
                                scratch_decode_[i + 1] = 0;
                                scratch_decode_[i + 2] = 0;
                                scratch_decode_[i + 3] = 255;
                            }
                        }
                    }
                }
            }

            id<MTLTexture> tex = can_reuse ? entry.tex : nil;
            if (d.depth > 1) {
                if (!tex) {
                    MTLTextureDescriptor* td = [[MTLTextureDescriptor alloc] init];
                    td.textureType = MTLTextureType3D;
                    td.pixelFormat = mtl_fmt;
                    td.width = d.width;
                    td.height = d.height;
                    td.depth = d.depth;
                    td.mipmapLevelCount = 1;
                    tex = [device_ newTextureWithDescriptor:td];
                    if (!tex) return nil;
                }
                [tex replaceRegion:MTLRegionMake3D(0, 0, 0, d.width, d.height, d.depth)
                       mipmapLevel:0
                             slice:0
                         withBytes:upload_ptr
                       bytesPerRow:pitch
                     bytesPerImage:size_t(pitch) * d.height];
            } else {
                if (!tex) {
                    MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:mtl_fmt
                                                                                                  width:d.width
                                                                                                 height:d.height
                                                                                              mipmapped:NO];
                    tex = [device_ newTextureWithDescriptor:td];
                    if (!tex) return nil;
                }
                [tex replaceRegion:MTLRegionMake2D(0, 0, d.width, d.height)
                       mipmapLevel:0
                         withBytes:upload_ptr
                       bytesPerRow:pitch];
            }
            entry = {tex, d.format, d.width, d.height, d.depth, epoch, pal_hash, frame_id_, frame_id_};
            hitch::AddMetalTex(hitch::NowUs() - tex_t0);
            return tex;
        }
    }

    bool EnsureEncoderFor(uint32_t rt_va, uint32_t zs_va, uint32_t w, uint32_t h) {
        auto& ct = EnsureColorTarget(rt_va, w, h);
        auto& dt = EnsureDepthTarget(zs_va, w, h);
        if (!ct.tex || !dt.tex) return false;
        if (encoder_ && active_color_tex_ == ct.tex && active_depth_tex_ == dt.tex &&
            !ct.pending_clear && !dt.pending_clear && !dt.pending_stencil_clear) {
            active_ct_ = &ct;
            if (rt_va != 0) ct.drawn_epoch = DirtyEpoch(rt_va);
            return true;
        }
        EndEncoder();
        if (!EnsureCommandBuffer()) return false;
        @autoreleasepool {
            MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = ct.tex;
            pass.colorAttachments[0].loadAction = ct.pending_clear ? MTLLoadActionClear : MTLLoadActionLoad;
            pass.colorAttachments[0].clearColor = ct.clear_color;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            pass.depthAttachment.texture = dt.tex;
            pass.depthAttachment.loadAction = dt.pending_clear ? MTLLoadActionClear : MTLLoadActionLoad;
            pass.depthAttachment.clearDepth = dt.clear_depth;
            pass.depthAttachment.storeAction = MTLStoreActionStore;
            pass.stencilAttachment.texture = dt.tex;
            pass.stencilAttachment.loadAction = dt.pending_stencil_clear ? MTLLoadActionClear : MTLLoadActionLoad;
            pass.stencilAttachment.clearStencil = dt.clear_stencil;
            pass.stencilAttachment.storeAction = MTLStoreActionStore;
            if (vis_buf_[ring_idx_]) {
                pass.visibilityResultBuffer = vis_buf_[ring_idx_];
            }
            encoder_ = [cmd_buf_ renderCommandEncoderWithDescriptor:pass];
        }
        if (!encoder_) return false;
        active_color_tex_ = ct.tex;
        active_depth_tex_ = dt.tex;
        active_ct_ = &ct;
        ct.drawn_epoch = DirtyEpoch(rt_va);
        ct.pending_clear = false;
        dt.pending_clear = false;
        dt.pending_stencil_clear = false;
        ResetEncoderState();
        if (vsc_dummy_buf_) {
            [encoder_ setVertexBuffer:vsc_dummy_buf_ offset:0 atIndex:16];
            [encoder_ setFragmentBuffer:vsc_dummy_buf_ offset:0 atIndex:16];
            bound_vs_buf16_ = vsc_dummy_buf_;
        }
        return true;
    }

    static constexpr uint32_t kRingCount = 3;
    static constexpr size_t kRingSize = 8 * 1024 * 1024;
    static constexpr uint32_t kVisQueries = 2048;

    struct VisQuery {
        uint32_t index = 0;
        float samples_per_pixel = 1.0f;
    };
    struct PendingReport {
        uint32_t va = 0;
        uint32_t frame = 0;
        uint32_t ring_idx = 0;
        std::vector<VisQuery> queries;
    };

    uint32_t guest_width_ = 640;
    uint32_t guest_height_ = 480;
    uint64_t last_rt_key_ = 0;
    std::unordered_map<uint64_t, ColorTarget> color_rts_;
    std::unordered_map<uint32_t, uint64_t> color_rt_by_va_;
    std::unordered_map<uint64_t, DepthTarget> depth_rts_;
    std::unordered_map<uint64_t, DepthTarget> scratch_depth_rts_;
    std::unordered_map<uint32_t, id<MTLSamplerState>> stage_samplers_;
    std::unordered_map<uint32_t, id<MTLSamplerState>> shadow_samplers_;
    CAMetalLayer* layer_ = nil;
    id<MTLDevice> device_ = nil;
    id<MTLCommandQueue> queue_ = nil;
    id<MTLFunction> vs_func_ = nil;
    id<MTLFunction> fs_func_ = nil;
    MTLVertexDescriptor* vertex_desc_ = nil;
    id<MTLRenderPipelineState> pipeline_ = nil;
    id<MTLRenderPipelineState> blit_present_pso_ = nil;
    id<MTLRenderPipelineState> blit_copy_pso_ = nil;
    id<MTLRenderPipelineState> speed_blur_pso_ = nil;
    id<MTLRenderPipelineState> headlight_beam_pso_ = nil;
    id<MTLRenderPipelineState> underglow_neon_pso_ = nil;
    id<MTLRenderPipelineState> depth_copy_pso_ = nil;
    id<MTLFunction> clear_vs_ = nil;
    id<MTLFunction> clear_fs_ = nil;
    std::unordered_map<uint32_t, id<MTLRenderPipelineState>> clear_pso_cache_;
    id<MTLTexture> white_tex_ = nil;
    id<MTLTexture> black_tex_ = nil;
    id<MTLTexture> feedback_tex_ = nil;
    id<MTLSamplerState> sampler_ = nil;
    id<MTLSamplerState> wrap_sampler_ = nil;
    id<MTLSamplerState> aniso_sampler_ = nil;
    id<MTLSamplerState> aniso_wrap_sampler_ = nil;
    std::unordered_map<uint64_t, id<MTLRenderPipelineState>> pso_cache_;
    std::unordered_map<uint16_t, MTLVertexDescriptor*> vd_cache_;
    std::unordered_map<uint64_t, id<MTLFunction>> vs_cache_;
    std::unordered_map<uint64_t, id<MTLFunction>> fs_cache_;
    std::unordered_set<uint64_t> failed_shaders_;
    std::unordered_map<uint64_t, id<MTLDepthStencilState>> dss_cache_;
    std::unordered_map<uint64_t, CachedTex> tex_cache_;

    dispatch_semaphore_t frame_sem_ = nil;
    id<MTLBuffer> ring_buf_[kRingCount] = {};
    uint8_t* ring_ptr_[kRingCount] = {};
    id<MTLBuffer> vis_buf_[kRingCount] = {};
    uint64_t* vis_ptr_[kRingCount] = {};
    uint32_t vis_next_ = 0;
    bool vis_counting_ = false;
    std::vector<VisQuery> counted_;
    std::vector<PendingReport> pending_reports_;
    uint32_t ring_idx_ = 0;
    size_t ring_off_ = 0;
    id<MTLBuffer> vsc_dummy_buf_ = nil;
    Assembled assembled_;
    std::vector<MetalVertex> scratch_verts_;
    std::vector<uint16_t> scratch_idx16_;
    std::vector<uint32_t> scratch_idx32_;
    std::vector<uint8_t> scratch_decode_;
    std::vector<uint8_t> scratch_bc_;
    uint64_t frame_id_ = 1;

    id<MTLRenderPipelineState> bound_pso_ = nil;
    id<MTLDepthStencilState> bound_dss_ = nil;
    id<MTLTexture> bound_tex_[4] = {};
    id<MTLSamplerState> bound_smp_[4] = {};
    id<MTLBuffer> bound_vs_buf0_ = nil;
    id<MTLBuffer> bound_vs_buf16_ = nil;
    id<MTLBuffer> bound_vs_buf17_ = nil;
    id<MTLBuffer> bound_fs_buf17_ = nil;
    MTLScissorRect bound_scissor_{0, 0, 0, 0};
    bool bound_scissor_valid_ = false;
    uint32_t bound_blend_color_ = 0;
    bool bound_blend_color_valid_ = false;
    std::array<float, 192 * 4> bound_vsc_{};
    bool bound_vsc_valid_ = false;
    MTLCullMode bound_cull_ = MTLCullModeNone;
    MTLWinding bound_winding_ = MTLWindingClockwise;
    bool bound_cull_valid_ = false;
    MTLDepthClipMode bound_depth_clip_ = MTLDepthClipModeClip;
    bool bound_depth_clip_valid_ = false;
    float bound_depth_bias_ = 0.0f;
    float bound_depth_slope_ = 0.0f;
    bool bound_bias_valid_ = false;
    uint32_t bound_stencil_ref_ = 0;
    bool bound_stencil_ref_valid_ = false;

    // Main 3D scene tracking for real-time car headlight beams
    uint32_t scene_rt_va_ = 0;
    uint32_t scene_zs_va_ = 0;
    uint32_t scene_w_ = 0, scene_h_ = 0;
    Viewport scene_viewport_{};
    float scene_view_[16] = {};
    float scene_proj_[16] = {};
    std::array<float, 4 + State::kHostCars * State::kHostCarStride> scene_host_{};
    bool scene_has_cars_ = false;
    uint64_t beam_done_frame_ = 0;

    // In-game right-stick 360-degree chase camera orbit
    float orbit_yaw_ = 0.0f;
    float orbit_pitch_ = 0.0f;
    double orbit_last_time_ = 0.0;
    uint64_t orbit_updated_frame_ = 0;
    bool orbit_active_ = false;
    float orbit_v_orig_[16] = {};
    float orbit_v_new_[16] = {};
    bool orbit_v_valid_ = false;
    std::array<std::array<float, 4>, 192> scratch_vsc_{};

    // One-time light-volume RT diagnostics
    uint32_t signed_rt_va_ = 0;
    uint32_t signed_rt_clear_logs_ = 0;
    uint32_t signed_rt_write_logs_ = 0;
    uint32_t signed_rt_read_logs_ = 0;
    std::unordered_set<uint64_t> signed_rt_write_seen_;
    std::unordered_set<uint64_t> signed_rt_read_seen_;

    id<MTLCommandBuffer> cmd_buf_ = nil;
    id<MTLRenderCommandEncoder> encoder_ = nil;
    id<MTLTexture> active_color_tex_ = nil;
    id<MTLTexture> active_depth_tex_ = nil;
    ColorTarget* active_ct_ = nullptr;
    id<MTLCommandBuffer> last_cmd_buf_ = nil;
};

}  // namespace

void SetMetalLayer(void* ca_metal_layer) {
    g_metal_layer = (__bridge CAMetalLayer*)ca_metal_layer;
}

uint32_t PresentedFrameCount() {
    return g_presented_frames.load(std::memory_order_relaxed);
}

void SetResolutionScale(float scale) {
    g_res_scale.store(std::clamp(scale, 1.0f, 2.0f), std::memory_order_relaxed);
}

float GetResolutionScale() {
    return g_res_scale.load(std::memory_order_relaxed);
}

void SetAnisotropicFiltering(bool enabled) {
    g_aniso_enabled.store(enabled, std::memory_order_relaxed);
}

bool GetAnisotropicFiltering() {
    return g_aniso_enabled.load(std::memory_order_relaxed);
}

void SetMotionBlurEnabled(bool enabled) {
    g_motion_blur_enabled.store(enabled, std::memory_order_relaxed);
}

bool GetMotionBlurEnabled() {
    return g_motion_blur_enabled.load(std::memory_order_relaxed);
}

void SetTargetFps(uint32_t fps) {
    g_target_fps.store((fps == 30) ? 30u : 60u, std::memory_order_relaxed);
}

uint32_t GetTargetFps() {
    return g_target_fps.load(std::memory_order_relaxed);
}

void SetUnderglowNeon(uint32_t preset) {
    g_underglow_neon.store((preset <= 10u) ? preset : 0u, std::memory_order_relaxed);
}

uint32_t GetUnderglowNeon() {
    return g_underglow_neon.load(std::memory_order_relaxed);
}

void SetMinimapConfig(const MinimapConfig& cfg) {
    std::lock_guard<std::mutex> lk(g_minimap_lock);
    g_minimap_cfg = cfg;
}

MinimapConfig GetMinimapConfig() {
    std::lock_guard<std::mutex> lk(g_minimap_lock);
    return g_minimap_cfg;
}

void ReportMinimapFrame(bool active, bool hidden, float orig_x, float orig_y, float orig_w, float orig_h, float dx, float dy) {
    std::lock_guard<std::mutex> lk(g_minimap_lock);
    g_minimap_frame.active = active;
    g_minimap_frame.hidden = hidden;
    g_minimap_frame.orig_x = orig_x;
    g_minimap_frame.orig_y = orig_y;
    g_minimap_frame.orig_w = orig_w;
    g_minimap_frame.orig_h = orig_h;
    g_minimap_frame.dx = dx;
    g_minimap_frame.dy = dy;
}

std::unique_ptr<Backend> CreateBackend() {
    return std::make_unique<MetalBackend>();
}

}  // namespace gpu
